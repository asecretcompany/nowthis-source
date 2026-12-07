import Foundation

/// Bespoke iCalendar parser for VTODO and VJOURNAL components (RFC-5545).
///
/// Parses raw `.ics` text into structured `VTODOData` records without
/// any third-party dependencies. Handles line unfolding, property parameters,
/// and multi-valued properties (e.g., CATEGORIES).
///
/// **Supported VTODO properties:**
/// UID, SUMMARY, DESCRIPTION, STATUS, PRIORITY, PERCENT-COMPLETE,
/// DUE, DTSTART, COMPLETED, CREATED, LAST-MODIFIED, CATEGORIES,
/// LOCATION, GEO, URL, RELATED-TO, RRULE, X-APPLE-SORT-ORDER
struct ICalendarParser {

    /// Admission policy per VTODO. Test probes may explicitly inject larger budgets.
    struct WorkLimits: Sendable {
        var maxContentLines = 4_096
        var maxOpaqueBytes = 1_048_576
        var maxCategoryValues = 256
        var maxCategoryNameBytes = 1_024
        var maxCategoryBytes = 65_536
        static let `default` = WorkLimits()
    }

    struct WorkLimitExceeded: Error, Equatable, Sendable {
        enum Kind: Sendable { case contentLines, opaqueBytes, categoryValues, categoryNameBytes, categoryBytes }
        let kind: Kind

    }

    /// A parser-worker-owned cache of formatters for named timezone date-times.
    /// Formatting access is serialized; formatter instances never escape.
    final class FormatterCache: @unchecked Sendable {
        static let capacity = 32

        private let lock = NSLock()
        private var formatters: [String: DateFormatter] = [:]
        private var leastRecentlyUsedFirst: [String] = []
        private var creationCount = 0

        var cachedNamedTimeZoneFormatterCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return formatters.count
        }

        var namedTimeZoneFormatterCreationCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return creationCount
        }

        fileprivate func date(from value: String, in timeZone: TimeZone) -> Date? {
            lock.lock()
            defer { lock.unlock() }

            let identifier = timeZone.identifier
            let formatter: DateFormatter
            if let cached = formatters[identifier] {
                formatter = cached
                leastRecentlyUsedFirst.removeAll { $0 == identifier }
                leastRecentlyUsedFirst.append(identifier)
            } else {
                if formatters.count == Self.capacity,
                   let evictedIdentifier = leastRecentlyUsedFirst.first {
                    leastRecentlyUsedFirst.removeFirst()
                    formatters.removeValue(forKey: evictedIdentifier)
                }

                formatter = DateFormatter()
                formatter.dateFormat = "yyyyMMdd'T'HHmmss"
                formatter.timeZone = timeZone
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatters[identifier] = formatter
                leastRecentlyUsedFirst.append(identifier)
                creationCount += 1
            }

            return formatter.date(from: value)
        }
    }

    // MARK: - Data Structures

    /// Parsed VTODO data extracted from an iCalendar component.
    struct VTODOData: Sendable {
        var uid: String = ""
        var summary: String = ""
        var description: String?
        var photos: [TaskPhotoAttachment] = []
        var opaqueAttachments: [String] = []
        var opaqueProperties: [String] = []
        var parameterizedTextLines: [String: [String]] = [:]
        var hasUnsupportedTextParameters = false
        var alarmBlocks: [[String]] = []
        var status: String?
        var priority: Int = 0
        var percentComplete: Int = 0
        var dueDate: Date?
        var startDate: Date?
        var dueLine: String?
        var startLine: String?
        var timeZoneBlocks: [[String]] = []
        var calendarProperties: [String] = []
        var completedDate: Date?
        var createdDate: Date?
        var lastModifiedDate: Date?
        /// `nil` when the VTODO carried no `CATEGORIES` property at all, `[]`
        /// when it carried an empty one. The distinction is load-bearing:
        /// silence is not a claim that the task has no categories, and treating
        /// it as one deletes the user's tags and then pushes the deletion.
        var categories: [String]?
        var location: String?
        var latitude: Double?
        var longitude: Double?
        var url: String?
        var parentUID: String?
        var recurrenceRule: String?
        var alarmTriggerSeconds: Int?
        var isDueDateOnly: Bool = false
        var isStartDateOnly: Bool = false
        /// X-APPLE-SORT-ORDER — manual sort position. Nil when the property
        /// is absent, so round-trips can avoid clobbering the server's order.
        var manualSortOrder: Int?
    }

    // MARK: - Public API

    /// Parses an iCalendar string and extracts all VTODO components.
    ///
    /// - Parameter icsString: Raw iCalendar text content.
    /// - Returns: An array of parsed `VTODOData` records.
    /// - Throws: `ParserError.invalidFormat` if the content is not valid iCalendar.
    static func parseVTODOs(from icsString: String, limits: WorkLimits = .default) throws -> [VTODOData] {
        try parseVTODOs(from: icsString, using: FormatterCache(), limits: limits)
    }

    /// Parses VTODOs using a cache owned by the calling parser worker.
    /// Reuse `formatterCache` across resources handled by that worker.
    static func parseVTODOs(from icsString: String, using formatterCache: FormatterCache, limits: WorkLimits = .default,
                            preservesNextcloudOriginalsAsOpaque: Bool = false) throws -> [VTODOData] {
        var todos: [VTODOData] = []
        var currentTodo = VTODOData()
        var inVTODO = false
        var inVALARM = false
        var alarmTrigger: String?
        var alarmParsed = false
        var alarmBlock: [String] = []

        var contentLines = 0
        var opaqueBytes = 0
        var categoryBytes = 0
        var seenSingletonText = Set<String>()
        var seenPhotoIDs = Set<String>()
        func chargeOpaque(_ count: Int) throws {
            guard count <= limits.maxOpaqueBytes - opaqueBytes else {
                throw WorkLimitExceeded(kind: .opaqueBytes)
            }
            opaqueBytes += count
        }
        try forEachUnfoldedLine(icsString, limits: limits, opaqueBytes: { opaqueBytes }, inAlarm: { inVALARM }, inTodo: { inVTODO }) { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            let marker = trimmed.uppercased()
            if inVTODO, marker != "END:VTODO" {
                guard contentLines < limits.maxContentLines else { throw WorkLimitExceeded(kind: .contentLines) }
                contentLines += 1
            }

            if marker == "BEGIN:VTODO" {
                guard !inVTODO else { throw VTODOOpaqueState.StateError.malformed }
                inVTODO = true
                inVALARM = false
                alarmParsed = false
                alarmTrigger = nil
                currentTodo = VTODOData()
                contentLines = 0
                opaqueBytes = 0
                categoryBytes = 0
                seenSingletonText.removeAll(keepingCapacity: true)
                seenPhotoIDs.removeAll(keepingCapacity: true)
                return
            }

            if marker == "END:VTODO" {
                guard !inVALARM else { throw VTODOOpaqueState.StateError.malformed }
                if !currentTodo.uid.isEmpty {
                    todos.append(currentTodo)
                }
                inVTODO = false
                inVALARM = false
                currentTodo = VTODOData()
                return
            }

            // Handle nested VALARM component
            if inVTODO && marker == "BEGIN:VALARM" {
                guard !inVALARM else { throw VTODOOpaqueState.StateError.malformed }
                try chargeOpaque("BEGIN:VALARM".utf8.count)
                alarmBlock = ["BEGIN:VALARM"]
                inVALARM = true
                alarmTrigger = nil
                return
            }

            if inVALARM && marker == "END:VALARM" {
                try chargeOpaque("END:VALARM".utf8.count)
                alarmBlock.append("END:VALARM")
                guard VTODOOpaqueState.safeAlarm(alarmBlock) else { throw VTODOOpaqueState.StateError.malformed }
                currentTodo.alarmBlocks.append(alarmBlock)
                // Keep the first usable alarm. Malformed or unsupported triggers
                // must not suppress a later reminder we can actually schedule.
                if !alarmParsed, let trigger = alarmTrigger,
                   let seconds = parseDurationToSeconds(trigger) {
                    currentTodo.alarmTriggerSeconds = seconds
                    alarmParsed = true
                }
                inVALARM = false
                return
            }

            if inVALARM {
                try chargeOpaque(line.utf8.count)
                alarmBlock.append(line)
                // Parse VALARM properties (only TRIGGER needed)
                let (name, value) = splitProperty(trimmed)
                if name == "TRIGGER" {
                    alarmTrigger = value
                }
                return
            }

            if inVTODO {
                if splitProperty(trimmed).name == "ATTACH" {
                    if let photo = try TaskPhotoAttachment.decode(trimmed) {
                        guard seenPhotoIDs.insert(photo.id).inserted else {
                            throw TaskPhotoAttachmentError.duplicateIdentity
                        }
                        guard seenPhotoIDs.count <= 5 else { throw TaskPhotoAttachmentError.invalid }
                        if preservesNextcloudOriginalsAsOpaque && photo.referencesNextcloudOriginal {
                            // Keep the bounded wire attachment without creating a local Nextcloud file binding.
                            currentTodo.opaqueAttachments.append(trimmed)
                        } else {
                            currentTodo.photos.append(photo)
                        }
                    } else {
                        try chargeOpaque(trimmed.utf8.count)
                        currentTodo.opaqueAttachments.append(trimmed)
                    }
                }
                let name = splitProperty(line).name
                guard name != "BEGIN", name != "END",
                      !(name == "DUE" && currentTodo.dueLine != nil),
                      !(name == "DTSTART" && currentTodo.startLine != nil) else { throw VTODOOpaqueState.StateError.malformed }
                if modeledTextNames.contains(name) {
                    let duplicate = name != "CATEGORIES" && !seenSingletonText.insert(name).inserted
                    if let separator = line.firstIndex(where: { $0 == ";" || $0 == ":" }), line[separator] == ";" {
                        if !duplicate, textParameters(in: line, name: name) != nil {
                            try chargeOpaque(line.utf8.count)
                            currentTodo.parameterizedTextLines[name, default: []].append(line)
                        } else {
                            currentTodo.hasUnsupportedTextParameters = true
                        }
                    } else if duplicate, currentTodo.parameterizedTextLines[name] != nil {
                        currentTodo.hasUnsupportedTextParameters = true
                    }
                }
                if name == "CATEGORIES" {
                    if currentTodo.categories == nil { currentTodo.categories = [] }
                    try appendCategories(splitProperty(line).value, to: &currentTodo.categories!, limits: limits, totalBytes: &categoryBytes)
                } else {
                    if isOpaqueProperty(line) { try chargeOpaque(line.utf8.count) }
                    try parseTodoProperty(line: line, into: &currentTodo, formatterCache: formatterCache)
                }
            }
        }

        guard !inVTODO && !inVALARM else { throw VTODOOpaqueState.StateError.malformed }
        let blocks = try timeZoneComponents(from: icsString, limits: limits)
        for index in todos.indices {
            todos[index].timeZoneBlocks = blocks
            for (line, isDue) in [(todos[index].dueLine, true), (todos[index].startLine, false)] {
                guard let line, let tzid = parseTZID(from: line), TimeZone(identifier: tzid) == nil else { continue }
                guard let zone = fixedTimeZone(tzid: tzid, blocks: blocks) else {
                    throw VTODOOpaqueState.StateError.unsupportedTimeZone
                }
                guard let date = formatterCache.date(from: splitProperty(line).value, in: zone) else {
                    throw VTODOOpaqueState.StateError.malformed
                }
                if isDue { todos[index].dueDate = date } else { todos[index].startDate = date }
            }
            guard (todos[index].dueLine == nil || todos[index].dueDate != nil),
                  (todos[index].startLine == nil || todos[index].startDate != nil) else {
                throw VTODOOpaqueState.StateError.malformed
            }
        }
        return todos
    }

    /// Convenience: parse a single VTODO from an .ics file.
    ///
    /// - Parameter icsString: Raw iCalendar text containing exactly one VTODO.
    /// - Returns: The parsed `VTODOData`, or `nil` if none found.
    static func parseSingleVTODO(from icsString: String, limits: WorkLimits = .default) throws -> VTODOData? {
        try parseSingleVTODO(from: icsString, using: FormatterCache(), limits: limits)
    }

    /// Parses one VTODO using a cache owned by the calling parser worker.
    static func parseSingleVTODO(from icsString: String, using formatterCache: FormatterCache, limits: WorkLimits = .default,
                                 preservesNextcloudOriginalsAsOpaque: Bool = false) throws -> VTODOData? {
        let todos = try parseVTODOs(from: icsString, using: formatterCache, limits: limits,
            preservesNextcloudOriginalsAsOpaque: preservesNextcloudOriginalsAsOpaque)
        return todos.first
    }

    /// Enumerate slices of the original text; only the current unfolded line is copied.
    /// Admission runs before a slice/continuation is materialized into that line.
    private static func forEachUnfoldedLine(
        _ input: String, limits: WorkLimits, opaqueBytes: () -> Int,
        inAlarm: () -> Bool, inTodo: () -> Bool,
        consume: (String) throws -> Void
    ) throws {
        var pending = ""
        var hasPending = false
        var index = input.startIndex
        var physicalLines = 0
        var canFold = false
        while index < input.endIndex {
            if physicalLines % 256 == 0 { try Task.checkCancellation() }
            physicalLines += 1
            let end = input[index...].firstIndex(where: { $0.isNewline }) ?? input.endIndex
            let part = input[index..<end]
            let continuation = hasPending && canFold && (part.first == " " || part.first == "\t")
            if !continuation, hasPending {
                try consume(pending)
                pending = ""
            }
            let piece = continuation ? part.dropFirst() : part[...]
            // Known scalar fields are bounded by the enclosing transport. Unknown
            // fields and complete alarms have a stricter retention budget.
            let prefix = String(pending.prefix(64)) + String(piece.prefix(64))
            // Admission needs only the property name, not a colon after an arbitrarily
            // long parameter list. A folded short name may still be incomplete.
            let separator = prefix.firstIndex { $0 == ";" || $0 == ":" }
            let name = String(separator.map { prefix[..<$0] } ?? prefix[...])
                .trimmingCharacters(in: .whitespaces).uppercased()
            let classified = name + ":"
            let knownName = separator != nil || prefix.count >= 64
            if inTodo(), (inAlarm() || (knownName && name != "RELATED-TO" && isOpaqueProperty(classified))) {
                let remaining = limits.maxOpaqueBytes - opaqueBytes()
                guard pending.utf8.count <= remaining,
                      piece.utf8.count <= remaining - pending.utf8.count else {
                    throw WorkLimitExceeded(kind: .opaqueBytes)
                }
            }
            pending.append(contentsOf: piece)
            hasPending = true
            if end != input.endIndex {
                canFold = input[end] == "\n" || input[end] == "\r" || input[end] == "\r\n"
            }
            index = end == input.endIndex ? end : input.index(after: end)
        }
        if hasPending { try consume(pending) }
        try Task.checkCancellation()
    }

    private static func isOpaqueProperty(_ line: String) -> Bool {
        let name = splitProperty(line).name
        switch name {
        case "UID", "SUMMARY", "DESCRIPTION", "STATUS", "PRIORITY", "PERCENT-COMPLETE",
             "DUE", "DTSTART", "COMPLETED", "CREATED", "LAST-MODIFIED", "CATEGORIES",
             "LOCATION", "GEO", "URL", "RRULE", "X-APPLE-SORT-ORDER", "DTSTAMP", "ATTACH",
             "BEGIN", "END": return false
        case "RELATED-TO": return !VTODOOpaqueState.isParentRelationship(line)
        default: return true
        }
    }

    /// Decode and append one value at a time, without an intermediate category
    /// array. Delay whitespace until a following non-whitespace scalar proves it
    /// is internal, allowing arbitrarily padded empty values without retaining it.
    private static func appendCategories(
        _ value: String, to categories: inout [String], limits: WorkLimits,
        totalBytes: inout Int, checkCancellation: Bool = true
    ) throws {
        var decoded = ""
        var decodedBytes = 0
        var whitespace = ""
        var whitespaceBytes = 0
        var escaping = false
        var visited = 0
        func append(_ scalar: Unicode.Scalar) throws {
            if CharacterSet.whitespaces.contains(scalar) {
                guard !decoded.isEmpty else { return }
                // Count all pending whitespace but only retain a bounded prefix.
                whitespaceBytes += scalar.utf8.count
                if whitespaceBytes <= limits.maxCategoryNameBytes { whitespace.unicodeScalars.append(scalar) }
                return
            }
            let bytes = scalar.utf8.count
            guard whitespaceBytes <= limits.maxCategoryNameBytes - decodedBytes,
                  bytes <= limits.maxCategoryNameBytes - decodedBytes - whitespaceBytes else {
                throw WorkLimitExceeded(kind: .categoryNameBytes)
            }
            decoded += whitespace
            decoded.unicodeScalars.append(scalar)
            decodedBytes += whitespaceBytes + bytes
            whitespace = ""
            whitespaceBytes = 0
        }
        func finish() throws {
            if !decoded.isEmpty {
                guard categories.count < limits.maxCategoryValues else { throw WorkLimitExceeded(kind: .categoryValues) }
                guard decodedBytes <= limits.maxCategoryBytes - totalBytes else { throw WorkLimitExceeded(kind: .categoryBytes) }
                totalBytes += decodedBytes
                categories.append(decoded)
            }
            decoded = ""
            decodedBytes = 0
            whitespace = ""
            whitespaceBytes = 0
        }
        for scalar in value.unicodeScalars {
            if checkCancellation, visited % 256 == 0 { try Task.checkCancellation() }
            visited += 1
            if escaping {
                switch scalar {
                case "n", "N": try append("\n")
                case ",", ";", "\\": try append(scalar)
                default: try append("\\"); try append(scalar)
                }
                escaping = false
            } else if scalar == "\\" {
                escaping = true
            } else if scalar == "," {
                try finish()
            } else {
                try append(scalar)
            }
        }
        if escaping { try append("\\") }
        try finish()
    }

    // MARK: - VJOURNAL Parsing

    /// Parsed VJOURNAL data extracted from an iCalendar component.
    struct VJOURNALData {
        var uid: String = ""
        var summary: String = ""
        var description: String?
        var createdDate: Date?
        var lastModifiedDate: Date?
        var relatedUIDs: [String] = []
    }

    /// Parses an iCalendar string and extracts all VJOURNAL components.
    ///
    /// - Parameter icsString: Raw iCalendar text content.
    /// - Returns: An array of parsed `VJOURNALData` records.
    static func parseVJOURNALs(from icsString: String) -> [VJOURNALData] {
        let unfolded = unfoldLines(icsString)
        let lines = unfolded.components(separatedBy: .newlines)

        var journals: [VJOURNALData] = []
        var current: VJOURNALData?
        var inJournal = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "BEGIN:VJOURNAL" {
                inJournal = true
                current = VJOURNALData()
            } else if trimmed == "END:VJOURNAL" {
                if let journal = current {
                    journals.append(journal)
                }
                inJournal = false
                current = nil
            } else if inJournal, current != nil {
                parseJournalProperty(line: trimmed, into: &current!)
            }
        }
        return journals
    }

    /// Parses a single VJOURNAL property line into a `VJOURNALData` record.
    private static func parseJournalProperty(line: String, into journal: inout VJOURNALData) {
        guard let colonIndex = line.firstIndex(of: ":") else { return }
        let propertyPart = String(line[line.startIndex..<colonIndex]).uppercased()
        let value = String(line[line.index(after: colonIndex)...])
        let unescaped = unescapeText(value)

        // Strip parameters (e.g., "RELATED-TO;RELTYPE=PARENT" → "RELATED-TO")
        let property = propertyPart.components(separatedBy: ";").first ?? propertyPart

        switch property {
        case "UID": journal.uid = unescaped
        case "SUMMARY": journal.summary = unescaped
        case "DESCRIPTION": journal.description = unescaped
        case "CREATED": journal.createdDate = parseDate(value)
        case "LAST-MODIFIED": journal.lastModifiedDate = parseDate(value)
        case "RELATED-TO": journal.relatedUIDs.append(unescaped)
        default: break
        }
    }

    // MARK: - Line Unfolding (RFC-5545 §3.1)

    /// Unfolds long lines per RFC-5545.
    ///
    /// iCalendar allows lines to be folded by inserting a CRLF followed by
    /// a single whitespace character (space or tab). This function reverses that.
    static func unfoldLines(_ input: String) -> String {
        // Normalize line endings to \n first
        let normalized = input
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Unfold: a newline followed by a space or tab is a continuation
        return normalized
            .replacingOccurrences(of: "\n ", with: "")
            .replacingOccurrences(of: "\n\t", with: "")
    }

    // MARK: - Property Parsing

    /// Parses a single property line and updates the VTODO data.
    private static func parseTodoProperty(
        line: String,
        into todo: inout VTODOData,
        formatterCache: FormatterCache
    ) throws {
        let (name, value) = splitProperty(line)

        switch name {
        case "UID":
            todo.uid = value
        case "SUMMARY":
            todo.summary = unescapeText(value)
        case "DESCRIPTION":
            todo.description = unescapeText(value)
        case "STATUS":
            todo.status = value.uppercased()
        case "PRIORITY":
            todo.priority = Int(value) ?? 0
        case "PERCENT-COMPLETE":
            todo.percentComplete = min(100, max(0, Int(value) ?? 0))
        case "DUE":
            todo.dueLine = line
            todo.dueDate = parseDate(value, tzid: parseTZID(from: line), formatterCache: formatterCache)
            todo.isDueDateOnly = !value.contains("T")
        case "DTSTART":
            todo.startLine = line
            todo.startDate = parseDate(value, tzid: parseTZID(from: line), formatterCache: formatterCache)
            todo.isStartDateOnly = !value.contains("T")
        case "COMPLETED":
            todo.completedDate = parseDate(value, tzid: parseTZID(from: line), formatterCache: formatterCache)
        case "CREATED":
            todo.createdDate = parseDate(value)
        case "LAST-MODIFIED":
            todo.lastModifiedDate = parseDate(value)
        case "LOCATION":
            todo.location = unescapeText(value)
        case "GEO":
            let parts = value.components(separatedBy: ";")
            if parts.count == 2 {
                todo.latitude = Double(parts[0])
                todo.longitude = Double(parts[1])
            }
        case "URL":
            todo.url = value
        case "RELATED-TO":
            // Check for RELTYPE=PARENT parameter
            if VTODOOpaqueState.isParentRelationship(line) {
                todo.parentUID = value
            } else { todo.opaqueProperties.append(line) }
        case "RRULE":
            try validateRecurrenceMonthDays(value)
            todo.recurrenceRule = value
        case "X-APPLE-SORT-ORDER":
            todo.manualSortOrder = Int(value.trimmingCharacters(in: .whitespaces))
        case "DTSTAMP", "ATTACH":
            break
        default:
            todo.opaqueProperties.append(line)
        }
    }

    /// Check the list syntax defined by RFC 5545 §3.3.10 and preserve the whole rule verbatim.
    private static func validateRecurrenceMonthDays(_ rule: String) throws {
        for part in rule.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.first?.uppercased() == "BYMONTHDAY" else { continue }
            guard pair.count == 2, !pair[1].isEmpty else { throw VTODOOpaqueState.StateError.malformed }
            let days = pair[1].split(separator: ",", omittingEmptySubsequences: false)
            for day in days {
                let digits = day.first == "+" || day.first == "-" ? day.utf8.dropFirst() : day.utf8[...]
                guard (1...2).contains(digits.count), digits.allSatisfy({ (48...57).contains($0) }),
                      let value = Int(day), (1...31).contains(abs(value)) else {
                    throw VTODOOpaqueState.StateError.malformed
                }
            }
        }
    }

    /// Splits a property line into name and value, handling parameters.
    ///
    /// Example: `DTSTART;VALUE=DATE:20240101` → name="DTSTART", value="20240101"
    ///          `SUMMARY:My Task` → name="SUMMARY", value="My Task"
    static func splitProperty(_ line: String) -> (name: String, value: String) {
        // Find the first colon that isn't inside a quoted parameter value
        guard let colonIndex = findPropertyColon(in: line) else {
            return ("", line)
        }

        let namePart = String(line[line.startIndex..<colonIndex])
        let value = String(line[line.index(after: colonIndex)...])

        // Extract just the property name (before any ;parameters)
        let name: String
        if let semicolonIndex = namePart.firstIndex(of: ";") {
            name = String(namePart[namePart.startIndex..<semicolonIndex])
        } else {
            name = namePart
        }

        return (name.uppercased(), value)
    }

    /// Finds the colon that separates the property name/params from the value.
    private static func findPropertyColon(in line: String) -> String.Index? {
        var inQuotes = false
        for index in line.indices {
            let char = line[index]
            if char == "\"" {
                inQuotes.toggle()
            } else if char == ":" && !inQuotes {
                return index
            }
        }
        return nil
    }

    static let modeledTextNames: Set<String> = ["SUMMARY", "DESCRIPTION", "LOCATION", "CATEGORIES"]

    /// Returns only the parameter combinations this client can write back safely.
    static func textParameters(in line: String, name: String) -> (language: Substring?, value: Substring)? {
        guard modeledTextNames.contains(name), let colon = findPropertyColon(in: line),
              let separator = line[..<colon].firstIndex(of: ";") else { return nil }
        let header = line[line.index(after: separator)..<colon]
        var language: Substring?
        var hasAlternate = false
        var quoted = false
        var start = header.startIndex
        func admit(_ parameter: Substring) -> Bool {
            let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return false }
            let value = pair[1]
            switch pair[0].uppercased() {
            case "LANGUAGE":
                let subtags = value.split(separator: "-", omittingEmptySubsequences: false)
                guard language == nil, !subtags.isEmpty, subtags.allSatisfy({ subtag in
                    !subtag.isEmpty && subtag.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) }
                }) else { return false }
                language = parameter
                return true
            case "ALTREP":
                guard name != "CATEGORIES", !hasAlternate, value.count > 2,
                      value.first == "\"", value.last == "\"" else { return false }
                let uri = value.dropFirst().dropLast()
                guard !uri.contains(where: { $0.isWhitespace || $0 == "\"" }),
                      URLComponents(string: String(uri))?.scheme != nil else { return false }
                hasAlternate = true
                return true
            default:
                return false
            }
        }
        for index in header.indices {
            if header[index] == "\"" { quoted.toggle() }
            if header[index] == ";", !quoted {
                guard admit(header[start..<index]) else { return nil }
                start = header.index(after: index)
            }
        }
        guard !quoted, admit(header[start...]) else { return nil }
        return (language, line[line.index(after: colon)...])
    }

    static func categoryValues(_ value: Substring) throws -> [String] {
        var names: [String] = []
        var totalBytes = 0
        try appendCategories(String(value), to: &names, limits: .default, totalBytes: &totalBytes, checkCancellation: false)
        return names
    }

    // MARK: - Date Parsing

    /// Parses an iCalendar date or date-time string.
    ///
    /// Supports:
    /// - `YYYYMMDD` (DATE)
    /// - `YYYYMMDDTHHmmss` (DATE-TIME local / floating)
    /// - `YYYYMMDDTHHmmssZ` (DATE-TIME UTC)
    /// - `YYYYMMDDTHHmmss` with a `tzid` (DATE-TIME in a named timezone)
    ///
    /// - Parameters:
    ///   - value: The raw value portion (after the colon).
    ///   - tzid: The IANA timezone identifier from a `TZID=` parameter, if present.
    ///     When supplied, a date-time without a `Z` suffix is interpreted in that
    ///     zone rather than as floating local time.
    static func parseDate(_ value: String, tzid: String? = nil) -> Date? {
        parseDate(value, tzid: tzid, formatterCache: nil)
    }

    private static func parseDate(
        _ value: String,
        tzid: String?,
        formatterCache: FormatterCache?
    ) -> Date? {
        let cleanValue = value.trimmingCharacters(in: .whitespaces)

        // Try UTC format first: 20240115T120000Z
        if cleanValue.hasSuffix("Z") {
            let stripped = String(cleanValue.dropLast())
            return dateTimeFormatter.date(from: stripped)
        }

        // Date-time with an explicit TZID parameter → interpret in that zone.
        if cleanValue.contains("T"),
           let tzid = tzid,
           let timeZone = TimeZone(identifier: tzid) {
            return (formatterCache ?? FormatterCache()).date(from: cleanValue, in: timeZone)
        }

        // Floating local date-time: 20240115T120000
        // Per RFC-5545, date-times without Z or TZID are in local time.
        if cleanValue.contains("T") {
            return localDateTimeFormatter.date(from: cleanValue)
        }

        // Date-only: 20240115 — stored as midnight UTC representing a whole
        // calendar day (interpreted to the local day via DueDateHelper).
        return dateFormatter.date(from: cleanValue)
    }

    /// Retain timezone components needed by unchanged external date properties.
    private static func timeZoneComponents(from text: String, limits: WorkLimits) throws -> [[String]] {
        var blocks: [[String]] = []
        var current: [String] = []
        var depth = 0
        var bytes = 0
        for line in unfoldLines(text).components(separatedBy: .newlines) where !line.isEmpty {
            if depth == 0 {
                if line.uppercased() == "BEGIN:VTIMEZONE" { current = [line]; depth = 1 }
                continue
            }
            bytes += line.utf8.count
            guard bytes <= limits.maxOpaqueBytes else { throw WorkLimitExceeded(kind: .opaqueBytes) }
            current.append(line)
            if line.uppercased().hasPrefix("BEGIN:") { depth += 1 }
            if line.uppercased().hasPrefix("END:") { depth -= 1 }
            if depth == 0 {
                guard VTODOOpaqueState.safeTimeZone(current) else { throw VTODOOpaqueState.StateError.malformed }
                blocks.append(current); current = []
            }
        }
        guard depth == 0 else { throw VTODOOpaqueState.StateError.malformed }
        return blocks
    }

    /// Custom zones with one constant offset can be interpreted without assuming
    /// the device timezone. Other custom definitions require a full timezone engine.
    private static func fixedTimeZone(tzid: String, blocks: [[String]]) -> TimeZone? {
        guard let block = blocks.first(where: { $0.contains(where: { splitProperty($0).name == "TZID" && splitProperty($0).value == tzid }) }) else { return nil }
        let offsets = block.compactMap { line -> String? in
            let (name, value) = splitProperty(line)
            return name == "TZOFFSETTO" || name == "TZOFFSETFROM" ? value : nil
        }
        guard !offsets.isEmpty, Set(offsets).count == 1, let value = offsets.first,
              value.count == 5 || value.count == 7, let sign = value.first,
              sign == "+" || sign == "-" else { return nil }
        let digits = Array(value.dropFirst())
        guard let hours = Int(String(digits[0...1])), let minutes = Int(String(digits[2...3])),
              hours <= 23, minutes <= 59 else { return nil }
        let seconds = digits.count == 6 ? Int(String(digits[4...5])) : 0
        guard let seconds, seconds <= 59 else { return nil }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60 + seconds))
    }

    /// Extracts the `TZID` parameter from a property line, if present.
    ///
    /// Example: `DTSTART;TZID=Europe/Berlin:20240115T140000` → `"Europe/Berlin"`.
    /// The parameter name is matched case-insensitively and a quoted value is unquoted.
    static func parseTZID(from line: String) -> String? {
        guard let colonIndex = findPropertyColon(in: line) else { return nil }
        let namePart = line[line.startIndex..<colonIndex]

        // Skip the property name; inspect each ';'-separated parameter.
        for param in namePart.split(separator: ";").dropFirst() {
            guard let eqIndex = param.firstIndex(of: "=") else { continue }
            let key = param[param.startIndex..<eqIndex].trimmingCharacters(in: .whitespaces)
            guard key.uppercased() == "TZID" else { continue }

            var value = String(param[param.index(after: eqIndex)...])
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            return value.isEmpty ? nil : value
        }
        return nil
    }

    // MARK: - Text Escaping (RFC-5545 §3.3.11)

    /// Unescapes iCalendar text values.
    ///
    /// Reverses the escaping rules:
    /// - `\\n` or `\\N` → newline
    /// - `\\,` → comma
    /// - `\\;` → semicolon
    /// - `\\\\` → backslash
    static func unescapeText(_ text: String) -> String {
        var result = ""
        var iterator = text.makeIterator()

        while let char = iterator.next() {
            if char == "\\" {
                if let next = iterator.next() {
                    switch next {
                    case "n", "N":
                        result.append("\n")
                    case ",":
                        result.append(",")
                    case ";":
                        result.append(";")
                    case "\\":
                        result.append("\\")
                    default:
                        result.append(char)
                        result.append(next)
                    }
                } else {
                    result.append(char)
                }
            } else {
                result.append(char)
            }
        }

        return result
    }

    // MARK: - Formatters

    /// UTC date-time formatter — for values with Z suffix.
    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Local date-time formatter — for values without Z suffix.
    /// Per RFC-5545 §3.3.5, date-times without a Z suffix or TZID
    /// parameter represent "floating" local time.
    private static let localDateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        f.timeZone = .current
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    // MARK: - Duration Parsing

    /// Parses an iCalendar duration string (RFC-5545 §3.3.6) to seconds.
    ///
    /// Examples:
    /// - `-PT15M` → 900
    /// - `-PT1H` → 3600
    /// - `-P1D` → 86400
    /// - `PT0S` → 0
    ///
    /// The sign is stripped — all values are returned as positive seconds
    /// representing "time before the due date".
    static func parseDurationToSeconds(_ duration: String) -> Int? {
        var input = duration.trimmingCharacters(in: .whitespaces)
        // RFC 5545 duration grammar: weeks stand alone, days can precede a
        // time part, and time components occur once in descending order.
        // Validate before conversion so a partial duration cannot become zero.
        let pattern = #"^[+-]?P(?:(?:[0-9]+D)?T(?:[0-9]+H(?:[0-9]+M(?:[0-9]+S)?)?|[0-9]+M(?:[0-9]+S)?|[0-9]+S)|[0-9]+[DW])$"#
        guard input.range(of: pattern, options: .regularExpression) != nil else { return nil }

        // Strip optional sign
        if input.hasPrefix("-") || input.hasPrefix("+") {
            input = String(input.dropFirst())
        }

        // Must start with P
        guard input.hasPrefix("P") else { return nil }
        input = String(input.dropFirst())

        var total = 0
        var inTimePart = false
        var numberBuffer = ""

        for char in input {
            if char == "T" {
                inTimePart = true
                continue
            }

            if char.isNumber {
                numberBuffer.append(char)
                continue
            }

            guard let value = Int(numberBuffer), !numberBuffer.isEmpty else {
                return nil
            }
            numberBuffer = ""

            let multiplier: Int
            switch (char, inTimePart) {
            case ("D", false): multiplier = 86400
            case ("W", false): multiplier = 604800
            case ("H", true):  multiplier = 3600
            case ("M", true):  multiplier = 60
            case ("S", true):  multiplier = 1
            default: return nil
            }
            // Calendar data is untrusted. A large component or combined
            // duration must fail parsing rather than trap the entire sync.
            let component = value.multipliedReportingOverflow(by: multiplier)
            guard !component.overflow else { return nil }
            let sum = total.addingReportingOverflow(component.partialValue)
            guard !sum.overflow else { return nil }
            total = sum.partialValue
        }

        return total
    }
}
