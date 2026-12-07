import Foundation

/// Serializes `TaskItem` models to RFC-5545 VTODO iCalendar format.
///
/// Generates `.ics` file content suitable for PUT to a CalDAV server.
/// New date-time values are emitted in UTC; unchanged external dates retain
/// their original representation and timezone definitions.
struct ICalendarSerializer {

    // MARK: - Public API

    /// Serializes a set of VTODO properties to a complete `.ics` string.
    ///
    /// - Parameters:
    ///   - uid: The globally unique iCalendar UID.
    ///   - summary: VTODO SUMMARY (task title).
    ///   - description: VTODO DESCRIPTION (optional).
    ///   - status: VTODO STATUS string (e.g., "NEEDS-ACTION").
    ///   - priority: VTODO PRIORITY (0-9).
    ///   - percentComplete: VTODO PERCENT-COMPLETE (0-100).
    ///   - dueDate: VTODO DUE (optional).
    ///   - startDate: VTODO DTSTART (optional).
    ///   - completedDate: VTODO COMPLETED (optional).
    ///   - createdDate: VTODO CREATED.
    ///   - lastModifiedDate: VTODO LAST-MODIFIED.
    ///   - categories: VTODO CATEGORIES. Pass `[]` to clear all tags or `nil` to omit the property.
    ///   - location: VTODO LOCATION (optional).
    ///   - latitude: GEO latitude component (optional).
    ///   - longitude: GEO longitude component (optional).
    ///   - url: VTODO URL (optional).
    ///   - parentUID: RELATED-TO;RELTYPE=PARENT UID (optional).
    ///   - recurrenceRule: VTODO RRULE (optional).
    /// - Returns: A complete `.ics` file string.
    static func serialize(
        uid: String,
        summary: String,
        description: String? = nil,
        status: String = "NEEDS-ACTION",
        priority: Int = 0,
        percentComplete: Int = 0,
        dueDate: Date? = nil,
        startDate: Date? = nil,
        completedDate: Date? = nil,
        createdDate: Date = Date(),
        lastModifiedDate: Date = Date(),
        categories: [String]? = nil,
        location: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        url: String? = nil,
        parentUID: String? = nil,
        recurrenceRule: String? = nil,
        alarmTriggerSeconds: Int? = nil,
        isDueDateOnly: Bool = false,
        isStartDateOnly: Bool = false,
        manualSortOrder: Int? = nil,
        dtStamp: Date = Date(),
        photos: [TaskPhotoAttachment] = [],
        opaqueAttachments: [String] = [],
        opaqueState: VTODOOpaqueState = .empty
    ) -> String {
        var lines: [String] = []

        lines.append("BEGIN:VCALENDAR")
        lines.append("VERSION:2.0")
        lines.append("PRODID:-//NowThis//NowThis iOS//EN")
        lines.append(contentsOf: opaqueState.calendarProperties ?? [])
        let baseline = opaqueState.dateBaseline
        let dueLine = baseline.flatMap { $0.dueDate == dueDate && $0.dueDateOnly == isDueDateOnly ? $0.dueLine : nil }
        let startLine = baseline.flatMap { $0.startDate == startDate && $0.startDateOnly == isStartDateOnly ? $0.startLine : nil }
        if dueLine != nil || startLine != nil { lines.append(contentsOf: baseline?.timeZoneBlocks.flatMap { $0 } ?? []) }
        lines.append("BEGIN:VTODO")

        lines.append("UID:\(uid)")
        lines.append("DTSTAMP:\(formatDate(dtStamp))")
        lines.append("CREATED:\(formatDate(createdDate))")
        lines.append("LAST-MODIFIED:\(formatDate(lastModifiedDate))")
        let retainedText = opaqueState.parameterizedTextLines ?? [:]
        if let line = textLine("SUMMARY", value: summary, retained: retainedText["SUMMARY"]?.first) {
            lines.append(line)
        }
        if let line = textLine("DESCRIPTION", value: description, retained: retainedText["DESCRIPTION"]?.first) {
            lines.append(line)
        }

        lines.append("STATUS:\(status)")

        if priority != 0 {
            lines.append("PRIORITY:\(priority)")
        }

        if percentComplete > 0 {
            lines.append("PERCENT-COMPLETE:\(percentComplete)")
        }

        if let due = dueDate {
            if let dueLine { lines.append(dueLine) }
            else if isDueDateOnly {
                lines.append("DUE;VALUE=DATE:\(formatDateOnly(due))")
            } else {
                lines.append("DUE:\(formatDate(due))")
            }
        }

        if let start = startDate {
            if !omitsStart(startDate: start, dueDate: dueDate,
                           isDueDateOnly: isDueDateOnly, isStartDateOnly: isStartDateOnly,
                           opaqueState: opaqueState) {
                if let startLine { lines.append(startLine) }
                else if isStartDateOnly {
                    lines.append("DTSTART;VALUE=DATE:\(formatDateOnly(start))")
                } else {
                    lines.append("DTSTART:\(formatDate(start))")
                }
            }
        }


        if let completed = completedDate {
            lines.append("COMPLETED:\(formatDate(completed))")
        }

        if let categories {
            lines.append(contentsOf: categoryLines(categories, retained: retainedText["CATEGORIES"] ?? []))
        }

        if let line = textLine("LOCATION", value: location, retained: retainedText["LOCATION"]?.first) {
            lines.append(line)
        }

        if let lat = latitude, let lon = longitude {
            lines.append("GEO:\(lat);\(lon)")
        }

        if let urlString = url, !urlString.isEmpty {
            lines.append("URL:\(urlString)")
        }

        if let parentUID = parentUID, !parentUID.isEmpty {
            lines.append("RELATED-TO;RELTYPE=PARENT:\(parentUID)")
        }

        if let rrule = recurrenceRule, !rrule.isEmpty {
            lines.append("RRULE:\(rrule)")
        }

        // X-APPLE-SORT-ORDER mirrors Nextcloud Tasks' manual ordering so
        // drag-reordering round-trips. Only emitted when a value is known,
        // to avoid overwriting the server's order on tasks we never reordered.
        if let manualSortOrder = manualSortOrder {
            lines.append("X-APPLE-SORT-ORDER:\(manualSortOrder)")
        }

        let emitted = emittedOpaqueState(opaqueState, alarmTriggerSeconds: alarmTriggerSeconds)
        lines.append(contentsOf: emitted.opaqueProperties.filter(VTODOOpaqueState.safeProperty))
        lines.append(contentsOf: emitted.alarmBlocks.filter(VTODOOpaqueState.safeAlarm).flatMap { $0 })

        lines.append(contentsOf: photos.compactMap(\.contentLine))
        lines.append(contentsOf: opaqueAttachments.filter(TaskPhotoAttachment.safeOpaque))

        lines.append("END:VTODO")
        lines.append("END:VCALENDAR")

        // Apply line folding (RFC-5545 §3.1): lines > 75 octets
        let folded = lines.map { foldLine($0) }
        return folded.joined(separator: "\r\n") + "\r\n"
    }

    /// The exact opaque state represented by a write, shared with its acknowledgement.
    /// Once a reminder edit is accepted, later edits must not resurrect the replaced alarms.
    static func emittedOpaqueState(_ state: VTODOOpaqueState, alarmTriggerSeconds: Int?) -> VTODOOpaqueState {
        if !state.alarmBlocks.isEmpty, alarmTriggerSeconds == state.baselineReminderOffset { return state }
        var emitted = state
        emitted.baselineReminderOffset = alarmTriggerSeconds
        emitted.alarmBlocks = alarmTriggerSeconds.map { seconds in
            [["BEGIN:VALARM", "TRIGGER;VALUE=DURATION:\(formatDuration(seconds: seconds))",
              "ACTION:DISPLAY", "DESCRIPTION:Reminder", "END:VALARM"]]
        } ?? []
        return emitted
    }

    // MARK: - Date Formatting

    /// Formats a Date to iCalendar UTC date-time: `YYYYMMDDTHHmmssZ`.
    static func formatDate(_ date: Date) -> String {
        return utcFormatter.string(from: date) + "Z"
    }

    // MARK: - Text Escaping (RFC-5545 §3.3.11)

    private static func textLine(_ name: String, value: String?, retained: String?) -> String? {
        var language: Substring?
        if let retained, VTODOOpaqueState.safeParameterizedText(retained, name: name),
           let original = ICalendarParser.textParameters(in: retained, name: name) {
            if ICalendarParser.unescapeText(String(original.value)) == (value ?? "") { return retained }
            language = original.language
        }
        guard let value, !value.isEmpty || name == "SUMMARY" else { return nil }
        let parameter = language.map { ";" + $0 } ?? ""
        return "\(name)\(parameter):\(escapeText(value))"
    }

    private static func categoryLines(_ categories: [String], retained: [String]) -> [String] {
        var lines: [String] = []
        var represented = Set<Int>()
        for line in retained {
            guard VTODOOpaqueState.safeParameterizedText(line, name: "CATEGORIES"),
                  let property = ICalendarParser.textParameters(in: line, name: "CATEGORIES"),
                  let names = try? ICalendarParser.categoryValues(property.value) else { continue }
            let kept = names.filter { name in
                guard let index = categories.firstIndex(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                    return false
                }
                represented.insert(index)
                return true
            }
            if kept.count == names.count { lines.append(line) }
            else if !kept.isEmpty {
                let header = line[..<property.value.startIndex]
                lines.append(header + kept.map(escapeText).joined(separator: ","))
            }
        }
        let plain = categories.indices.filter { !represented.contains($0) }.map { escapeText(categories[$0]) }
        if !plain.isEmpty || lines.isEmpty {
            lines.append("CATEGORIES:" + plain.joined(separator: ","))
        }
        return lines
    }

    /// Escapes text for iCalendar property values.
    ///
    /// - Backslash → `\\`
    /// - Semicolon → `\;`
    /// - Comma → `\,`
    /// - Newline → `\n`
    static func escapeText(_ text: String) -> String {
        // Order matters: escape backslashes first, then semicolons, commas and
        // newlines, then strip CR so CRLF text cannot create a new property.
        var result = text
        result = result.replacingOccurrences(of: "\\", with: "\\\\")
        result = result.replacingOccurrences(of: ";", with: "\\;")
        result = result.replacingOccurrences(of: ",", with: "\\,")
        result = result.replacingOccurrences(of: "\n", with: "\\n")
        result = result.replacingOccurrences(of: "\r", with: "")
        return result
    }

    // MARK: - Line Folding (RFC-5545 §3.1)

    /// Folds a line to comply with the 75-octet limit.
    ///
    /// Lines longer than 75 bytes are split with CRLF + space.
    static func foldLine(_ line: String) -> String {
        let maxOctets = 75
        let data = Data(line.utf8)

        guard data.count > maxOctets else { return line }
        // Binary ATTACH payloads are ASCII. Chunk bytes instead of visiting every Character.
        if line.hasPrefix("ATTACH;"), data.allSatisfy({ $0 < 128 }) {
            var folded = Data(); folded.reserveCapacity(data.count + data.count / 74 * 3)
            var offset = 0
            while offset < data.count {
                if offset > 0 { folded.append(contentsOf: [13, 10, 32]) }
                let end = min(data.count, offset + (offset == 0 ? 75 : 74))
                folded.append(data[offset..<end]); offset = end
            }
            return String(decoding: folded, as: UTF8.self)
        }

        var result = ""
        var currentByteCount = 0
        var isFirstLine = true

        for char in line {
            let charBytes = String(char).utf8.count
            let limit = isFirstLine ? maxOctets : (maxOctets - 1) // continuation lines have leading space

            if currentByteCount + charBytes > limit {
                result += "\r\n "
                currentByteCount = 1 // the leading space
                isFirstLine = false
            }

            result.append(char)
            currentByteCount += charBytes
        }

        return result
    }

    // MARK: - Formatter

    private static let utcFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let dateOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Formats a Date to iCalendar date-only: `YYYYMMDD`.
    static func formatDateOnly(_ date: Date) -> String {
        return dateOnlyFormatter.string(from: date)
    }

    // MARK: - DTSTART Suppression

    /// Whether DTSTART must stay on-device because the emitted pair would
    /// violate ordering, value-type, or floating-time constraints. The importer
    /// uses the same decision when interpreting a missing server DTSTART.
    static func omitsStart(startDate: Date?,
                           dueDate: Date?,
                           isDueDateOnly: Bool,
                           isStartDateOnly: Bool,
                           opaqueState: VTODOOpaqueState = .empty) -> Bool {
        guard let start = startDate, let due = dueDate else { return false }
        guard isDueDateOnly == isStartDateOnly else { return true }
        guard start < due else { return true }
        guard !isDueDateOnly, let baseline = opaqueState.dateBaseline else { return false }
        let dueLine = baseline.dueDate == dueDate && baseline.dueDateOnly == isDueDateOnly ? baseline.dueLine : nil
        let startLine = baseline.startDate == startDate && baseline.startDateOnly == isStartDateOnly ? baseline.startLine : nil
        func floating(_ line: String?) -> Bool {
            guard let line else { return false } // New timed values are emitted in UTC.
            return ICalendarParser.parseTZID(from: line) == nil && !ICalendarParser.splitProperty(line).value.hasSuffix("Z")
        }
        return floating(dueLine) != floating(startLine)
    }

    // MARK: - Duration Formatting

    /// Formats seconds to an iCalendar duration string (RFC-5545 §3.3.6).
    ///
    /// - 0 → `PT0S` (at due time)
    /// - 900 → `-PT15M`
    /// - 3600 → `-PT1H`
    /// - 86400 → `-P1D`
    /// - 5400 → `-PT1H30M`
    static func formatDuration(seconds: Int) -> String {
        if seconds == 0 { return "PT0S" }

        var remaining = seconds
        var parts = ""
        var hasDatePart = false

        let days = remaining / 86400
        if days > 0 {
            parts += "\(days)D"
            remaining %= 86400
            hasDatePart = true
        }

        var timeParts = ""
        let hours = remaining / 3600
        if hours > 0 {
            timeParts += "\(hours)H"
            remaining %= 3600
        }

        let minutes = remaining / 60
        if minutes > 0 {
            timeParts += "\(minutes)M"
            remaining %= 60
        }

        if remaining > 0 {
            timeParts += "\(remaining)S"
        }

        var result = "-P"
        if hasDatePart {
            result += parts
        }
        if !timeParts.isEmpty {
            result += "T\(timeParts)"
        }

        return result
    }
}
