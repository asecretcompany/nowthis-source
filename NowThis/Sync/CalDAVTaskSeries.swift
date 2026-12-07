import Foundation

/// An editable master and detached occurrences that share one CalDAV resource.
/// Keep the original bytes so a text edit never serializes the series from app data.
struct CalDAVTaskSeries {
    let masterBody: String

    private let bytes: [UInt8]
    private let title: TextLine?
    private let notes: TextLine?
    private let endLine: Line

    private struct Line {
        let range: Range<Int>
        let next: Int
        let content: String
    }

    private struct TextLine {
        let line: Line
        let value: String
        let language: String?

        init?(_ line: Line, name: String, value: String) {
            self.line = line
            self.value = ICalendarParser.unescapeText(value)
            let header = line.content.dropLast(value.count + 1)
            if header.contains(";") {
                guard let parameters = ICalendarParser.textParameters(in: line.content, name: name) else { return nil }
                language = parameters.language.map(String.init)
            } else {
                language = nil
            }
        }
    }

    private struct Component {
        let start: Int
        var uid: String?
        var recurrence: RecurrenceID?
        var title: TextLine?
        var notes: TextLine?
        var invalidText = false

        mutating func read(_ line: Line, name: String, value: String) -> Bool {
            switch name {
            case "UID":
                guard uid == nil, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
                uid = value
            case "RECURRENCE-ID":
                guard recurrence == nil, let id = RecurrenceID(line: line.content, value: value) else { return false }
                recurrence = id
            case "SUMMARY":
                invalidText = invalidText || title != nil
                title = TextLine(line, name: name, value: value)
                invalidText = invalidText || title == nil
            case "DESCRIPTION":
                invalidText = invalidText || notes != nil
                notes = TextLine(line, name: name, value: value)
                invalidText = invalidText || notes == nil
            default:
                break
            }
            return true
        }
    }

    private struct RecurrenceID {
        enum Kind: Equatable {
            case date, utc, floating, local(String)
        }

        let value: String
        let kind: Kind

        init?(line: String, value: String) {
            let value = value.uppercased()
            let digits = Array(value.utf8)
            let isDate = digits.count == 8
            let isUTC = digits.count == 16 && digits.last == 90
            guard isDate || ((digits.count == 15 || isUTC) && digits[8] == 84),
                  digits.prefix(8).allSatisfy({ (48...57).contains($0) }),
                  isDate || digits[9..<15].allSatisfy({ (48...57).contains($0) }) else { return nil }
            func number(_ range: Range<Int>) -> Int {
                digits[range].reduce(0) { $0 * 10 + Int($1 - 48) }
            }
            let year = number(0..<4)
            let month = number(4..<6)
            let day = number(6..<8)
            let leapYear = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
            let daysPerMonth = [31, leapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            guard year > 0, (1...12).contains(month), (1...daysPerMonth[month - 1]).contains(day),
                  isDate || (number(9..<11) < 24 && number(11..<13) < 60 && number(13..<15) <= 60) else { return nil }

            let header = line.dropLast(value.count + 1)
            var zone: String?
            var parameters = Set<String>()
            for parameter in header.split(separator: ";", omittingEmptySubsequences: false).dropFirst() {
                let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2 else { return nil }
                let name = pair[0].uppercased()
                guard parameters.insert(name).inserted else { return nil }
                switch name {
                case "VALUE":
                    guard pair[1].uppercased() == (isDate ? "DATE" : "DATE-TIME") else { return nil }
                case "RANGE":
                    guard pair[1].uppercased() == "THISANDFUTURE" else { return nil }
                case "TZID":
                    guard !isDate, !isUTC else { return nil }
                    let raw = pair[1]
                    let quoted = raw.first == "\"" && raw.last == "\""
                    let identifier = quoted ? raw.dropFirst().dropLast() : raw
                    guard !identifier.trimmingCharacters(in: .whitespaces).isEmpty,
                          !identifier.contains(where: { $0.isNewline || $0 == "\"" || (!quoted && $0 == ",") }) else {
                        return nil
                    }
                    zone = String(identifier)
                default:
                    return nil
                }
            }
            // DATE is the only form that must explicitly override the default DATE-TIME.
            guard !isDate || parameters.contains("VALUE") else { return nil }
            self.value = value
            if isDate { kind = .date }
            else if isUTC { kind = .utc }
            else if let zone { kind = .local(zone) }
            else { kind = .floating }
        }
    }

    static func parse(_ body: String) -> CalDAVTaskSeries? {
        let limits = ICalendarParser.WorkLimits.default
        guard body.utf8.count <= limits.maxOpaqueBytes else { return nil }
        let bytes = Array(body.utf8)
        var stack: [String] = []
        var hasCalendar = false
        var current: Component?
        var master: (component: Component, end: Line)?
        var detached: [Range<Int>] = []
        var seriesUID: String?
        var identifiers = Set<String>()
        var timeBasis: RecurrenceID.Kind?
        var offset = 0
        var lineCount = 0
        while offset < bytes.count {
            guard lineCount < limits.maxContentLines else { return nil }
            let line = readLine(in: bytes, startingAt: offset)
            offset = line.next
            lineCount += 1
            let marker = line.content.trimmingCharacters(in: .whitespaces)
            guard !marker.isEmpty else { continue }
            let (name, value) = ICalendarParser.splitProperty(marker)
            guard isPropertyName(name) else { return nil }
            switch name {
            case "BEGIN":
                let component = value.uppercased()
                guard marker.uppercased() == "BEGIN:" + component else { return nil }
                switch (stack.last, component) {
                case (nil, "VCALENDAR"):
                    guard !hasCalendar else { return nil }
                    hasCalendar = true
                case ("VCALENDAR", "VTODO"):
                    current = Component(start: line.range.lowerBound)
                case ("VCALENDAR", "VTIMEZONE"), ("VTIMEZONE", "STANDARD"),
                     ("VTIMEZONE", "DAYLIGHT"), ("VTODO", "VALARM"):
                    break
                default:
                    return nil
                }
                stack.append(component)
            case "END":
                let component = value.uppercased()
                guard marker.uppercased() == "END:" + component, stack.last == component else { return nil }
                if component == "VTODO" {
                    guard let task = current, let uid = task.uid else { return nil }
                    if let seriesUID, !seriesUID.utf8.elementsEqual(uid.utf8) { return nil }
                    seriesUID = uid
                    if let recurrence = task.recurrence {
                        // Compare occurrences within a single time basis.
                        guard timeBasis == nil || timeBasis == recurrence.kind,
                              identifiers.insert(recurrence.value).inserted else { return nil }
                        timeBasis = recurrence.kind
                        detached.append(task.start..<line.next)
                    } else {
                        guard master == nil, !task.invalidText else { return nil }
                        master = (task, line)
                    }
                    current = nil
                }
                stack.removeLast()
            default:
                guard let component = stack.last else { return nil }
                if component == "VTODO" {
                    let property = ICalendarParser.splitProperty(line.content)
                    guard property.name == name, current?.read(line, name: name, value: property.value) == true else { return nil }
                } else if component == "VCALENDAR" {
                    guard name == "VERSION" || name == "PRODID" || name.hasPrefix("X-")
                            || (name == "CALSCALE" && value.uppercased() == "GREGORIAN") else { return nil }
                }
            }
        }
        guard stack.isEmpty, let master, !detached.isEmpty else { return nil }
        let masterBody = replacing(bytes, ranges: detached.map { ($0, "") })
        return CalDAVTaskSeries(masterBody: masterBody, bytes: bytes, title: master.component.title,
                                notes: master.component.notes, endLine: master.end)
    }

    /// Replace changed master text only. An alternate representation may now be stale.
    func editing(title: String, notes: String) -> String {
        let endSeparator = separator(after: endLine)
        var changes: [(Range<Int>, String)] = []
        var insertions = ""
        for (name, text, original) in [("SUMMARY", title, self.title), ("DESCRIPTION", notes, self.notes)] {
            // Normalize pasted line separators before escaping so each edit stays one property.
            let value = String(text.map { $0.isNewline ? "\n" : $0 })
            guard (original?.value ?? "") != value else { continue }
            let parameter = original?.language.map { ";" + $0 } ?? ""
            let updated = ICalendarSerializer.foldLine("\(name)\(parameter):\(ICalendarSerializer.escapeText(value))")
            if let original {
                let ending = separator(after: original.line)
                changes.append((original.line.range, updated.replacingOccurrences(of: "\r\n", with: ending)))
            } else {
                insertions += updated.replacingOccurrences(of: "\r\n", with: endSeparator) + endSeparator
            }
        }
        if !insertions.isEmpty {
            let insertion = endLine.range.lowerBound
            changes.append((insertion..<insertion, insertions))
        }
        return Self.replacing(bytes, ranges: changes.sorted { $0.0.lowerBound < $1.0.lowerBound })
    }

    private func separator(after line: Line) -> String {
        String(decoding: bytes[line.range.upperBound..<line.next], as: UTF8.self)
    }

    /// The range covers the original physical lines, excluding the last line ending.
    private static func readLine(in bytes: [UInt8], startingAt start: Int) -> Line {
        var content: [UInt8] = []
        var pieceStart = start
        while true {
            var end = pieceStart
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 { end += 1 }
            content.append(contentsOf: bytes[pieceStart..<end])
            var next = end
            if next < bytes.count {
                next += 1
                if bytes[end] == 13, next < bytes.count, bytes[next] == 10 { next += 1 }
            }
            guard next < bytes.count, bytes[next] == 32 || bytes[next] == 9 else {
                return Line(range: start..<end, next: next, content: String(decoding: content, as: UTF8.self))
            }
            pieceStart = next + 1
        }
    }

    private static func replacing(_ bytes: [UInt8], ranges: [(Range<Int>, String)]) -> String {
        var output = Data()
        output.reserveCapacity(bytes.count)
        var offset = 0
        for (range, value) in ranges {
            output.append(contentsOf: bytes[offset..<range.lowerBound])
            output.append(contentsOf: value.utf8)
            offset = range.upperBound
        }
        output.append(contentsOf: bytes[offset...])
        return String(decoding: output, as: UTF8.self)
    }

    private static func isPropertyName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.allSatisfy { (65...90).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
}
