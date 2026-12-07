import Foundation
import Testing
@testable import NowThis

@Suite("Sync resource body validation")
struct SyncBodyValidationTests {
    private func resource(_ body: String) -> CalDAVClient.RemoteTask {
        .init(href: "/tasks/resource.ics", etag: "revision", icsData: body)
    }

    @Test("A recurrence series imports its main task regardless of component order or active repetition",
          arguments: [false, true], [false, true])
    func seriesMasterIsSelectedIndependentlyOfOrder(exceptionFirst: Bool, repeats: Bool) throws {
        let master = ["BEGIN:VTODO", "UID:series", "SUMMARY:Main task"]
            + (repeats ? ["RRULE:FREQ=DAILY"] : []) + ["END:VTODO"]
        let exception = ["BEGIN:VTODO", "UID:series", "RECURRENCE-ID:20261111T120000Z",
                         "SUMMARY:Previous occurrence", "END:VTODO"]
        let tasks = exceptionFirst ? exception + master : master + exception
        let body = (["BEGIN:VCALENDAR", "VERSION:2.0"] + tasks + ["END:VCALENDAR", ""]).joined(separator: "\r\n")

        let parsed = try SyncBodyValidation.parse(resource(body), using: .init())
        #expect(parsed.shape?.rawValue == "recurringSeries")
        #expect(parsed.todo?.uid == "series")
        #expect(parsed.todo?.summary == "Main task")
        #expect(parsed.todo?.recurrenceRule == (repeats ? "FREQ=DAILY" : nil))
        #expect(parsed.originalBody == body)
    }

    @Test("Ambiguous recurrence components stay held", arguments: [
        ["UID:other", "RECURRENCE-ID:20261111T120000Z"],
        ["UID:series"],
        ["UID:series", "RECURRENCE-ID:20260230T120000Z"],
        ["UID:series", "RECURRENCE-ID:20261111T120000Z", "RECURRENCE-ID:20261112T120000Z"]
    ])
    func ambiguousRecurrenceStaysHeld(exceptionProperties: [String]) throws {
        let body = (["BEGIN:VCALENDAR", "BEGIN:VTODO", "UID:series", "SUMMARY:Main task", "END:VTODO", "BEGIN:VTODO"]
            + exceptionProperties + ["END:VTODO", "END:VCALENDAR"]).joined(separator: "\n")
        let parsed = try SyncBodyValidation.parse(resource(body), using: .init())
        #expect(parsed.shape == .unsupported)
        #expect(parsed.todo == nil)
    }

    @Test("Series text edits preserve calendar lines, nested alarms, and detached occurrences byte for byte")
    func seriesTextEditRoundTrips() throws {
        let lines = [
            "BEGIN:VCALENDAR",
            "VERSION:2.0",
            "X-SERVER-CALENDAR:keep this ",
            "BEGIN:VTIMEZONE",
            "TZID:America/New_York",
            "BEGIN:STANDARD",
            "DTSTART:19701101T020000",
            "TZOFFSETFROM:-0400",
            "TZOFFSETTO:-0500",
            "END:STANDARD",
            "END:VTIMEZONE",
            "BEGIN:VTODO",
            "UID:series",
            "RECURRENCE-ID;TZID=America/New_York:20261111T120000",
            "SUMMARY;X-SERVER=KEEP:Previous occurrence",
            "DESCRIPTION:Untouched",
            "END:VTODO",
            "BEGIN:VTODO",
            "UID:series",
            "SUMMARY;LANGUAGE=en;ALTREP=\"https://example.test/task\":Main",
            "\t task",
            "DESCRIPTION:Previous notes",
            "X-SERVER-TASK;X-ARG=\"x:y\":Keep",
            "BEGIN:VALARM",
            "ACTION:DISPLAY",
            "TRIGGER:-PT5M",
            "DESCRIPTION:Reminder",
            "END:VALARM",
            "END:VTODO",
            "END:VCALENDAR",
            ""
        ]
        let body = lines.joined(separator: "\r\n")
        let series = try #require(CalDAVTaskSeries.parse(body))
        #expect(series.masterBody == (Array(lines[..<11]) + Array(lines[17...])).joined(separator: "\r\n"))
        #expect(series.editing(title: "Main task", notes: "Previous notes") == body)
        let updated = series.editing(title: "Title; with, commas", notes: "First\nSecond \\ line")
        let expected = body
            .replacingOccurrences(of: "SUMMARY;LANGUAGE=en;ALTREP=\"https://example.test/task\":Main\r\n\t task",
                                  with: "SUMMARY;LANGUAGE=en:Title\\; with\\, commas")
            .replacingOccurrences(of: "DESCRIPTION:Previous notes", with: "DESCRIPTION:First\\nSecond \\\\ line")
        #expect(Array(updated.utf8) == Array(expected.utf8))
        let parsed = try SyncBodyValidation.classify(resource(updated), using: .init())
        #expect(parsed.todo?.summary == "Title; with, commas")
        #expect(parsed.todo?.description == "First\nSecond \\ line")
    }

    @Test("Absent master text is inserted with the existing line endings and safe folds",
          arguments: ["\r\n", "\n", "\r"])
    func insertsAndFoldsMissingText(separator: String) throws {
        let body = [
            "BEGIN:VCALENDAR", "BEGIN:VTODO", "UID:series", "END:VTODO",
            "BEGIN:VTODO", "UID:series", "RECURRENCE-ID;VALUE=DATE:20261204",
            "SUMMARY:Stored exception", "END:VTODO", "END:VCALENDAR"
        ].joined(separator: separator)
        let title = String(repeating: "香港", count: 45)
        let series = try #require(CalDAVTaskSeries.parse(body))
        let updated = series.editing(title: title, notes: "New notes")
        let boundedLines = updated.components(separatedBy: separator)
        #expect(boundedLines.allSatisfy { $0.utf8.count <= 75 })
        #expect(boundedLines.contains { $0.hasPrefix(" ") })
        let imported = try SyncBodyValidation.classify(resource(updated), using: .init())
        #expect(imported.todo?.summary == title)
        #expect(imported.todo?.description == "New notes")
        #expect(updated.hasSuffix(["BEGIN:VTODO", "UID:series", "RECURRENCE-ID;VALUE=DATE:20261204",
                                   "SUMMARY:Stored exception", "END:VTODO", "END:VCALENDAR"].joined(separator: separator)))
    }

    @Test("Pasted separators in series notes stay within the master description",
          arguments: ["\r", "\r\n", "\u{0085}", "\u{2028}", "\u{2029}"])
    func escapesPastedSeparators(separator: String) throws {
        let body = [
            "BEGIN:VCALENDAR", "BEGIN:VTODO", "UID:series", "SUMMARY:Master", "END:VTODO",
            "BEGIN:VTODO", "UID:series", "RECURRENCE-ID:20261111T120000Z", "END:VTODO", "END:VCALENDAR"
        ].joined(separator: "\r\n")
        let series = try #require(CalDAVTaskSeries.parse(body))
        let updated = series.editing(title: "Master", notes: "First\(separator)UID:notes-only")
        let imported = try SyncBodyValidation.classify(resource(updated), using: .init())
        #expect(imported.todo?.uid == "series")
        #expect(imported.todo?.description == "First\nUID:notes-only")
    }

    @Test("Series require a unique recurrence identifier and supported master text")
    func rejectsUnsafeEditingTargets() {
        let exception = ["BEGIN:VTODO", "UID:series", "RECURRENCE-ID:20261111T120000Z", "END:VTODO"]
        let master = ["BEGIN:VTODO", "UID:series", "SUMMARY:Series", "END:VTODO"]
        for components in [master + exception + exception, exception + exception,
                           ["BEGIN:VTODO", "UID:series", "SUMMARY;X-ALT=NAME:Series", "END:VTODO"] + exception,
                           master + exception + ["BEGIN:VEVENT", "UID:event", "END:VEVENT"]] {
            let body = (["BEGIN:VCALENDAR"] + components + ["END:VCALENDAR"]).joined(separator: "\n")
            #expect(CalDAVTaskSeries.parse(body) == nil)
        }
    }

    @Test("Invalid BYMONTHDAY lists are malformed", arguments: [
        "", ",24", "24,", "1,,24", "0", "-0", "32", "-32", "1.5", "FR", " 24", "001"
    ])
    func rejectsMalformedMonthDays(_ days: String) throws {
        let body = "BEGIN:VTODO\nUID:task\nRRULE:FREQ=MONTHLY;BYMONTHDAY=\(days);UNTIL=20261225T020000Z\nEND:VTODO"
        let parsed = try SyncBodyValidation.classify(resource(body), using: ICalendarParser.FormatterCache())
        #expect(parsed.shape == .malformed)
        #expect(parsed.todo == nil)
    }

    @Test("Valid BYMONTHDAY rules keep their full original value")
    func preservesValidMonthDays() throws {
        let rule = "FREQ=MONTHLY;bymonthday=-31,+01,24,31;BYSETPOS=-1;UNTIL=20261225T020000Z"
        let body = "BEGIN:VTODO\nUID:task\nRRULE:\(rule)\nEND:VTODO"
        let parsed = try SyncBodyValidation.classify(resource(body), using: ICalendarParser.FormatterCache())
        #expect(parsed.shape == .singleTask)
        #expect(parsed.todo?.recurrenceRule == rule)
    }

    @Test("Malformed task bodies fail instead of being accounted as non-tasks", arguments: [
        "BEGIN:VTODO\nSUMMARY:Missing UID\nEND:VTODO",
        "BEGIN:VTODO\nUID:\nEND:VTODO",
        "BEGIN:VTODO\nUID:task",
        "BEGIN:VCALENDAR\nBEGIN:VTODO\nUID:task\nEND:VCALENDAR",
        "BEGIN:VCALENDAR\nBEGIN:VTODO\nSUMMARY:Missing UID\nEND:VTODO\nEND:VCALENDAR",
        "BEGIN:VTODO\nUID:task\nBEGIN:VALARM\nTRIGGER:-PT5M\nEND:VTODO",
        "BEGIN:VTODO\nUID:task\nEND:VEVENT",
        "END:VTODO\nBEGIN:VTODO\nUID:task\nEND:VTODO",
        "BEGIN:VCALENDAR\nBEGIN:VEVENT\nBEGIN:VTODO\nUID:task\nEND:VTODO\nEND:VEVENT\nEND:VCALENDAR"
    ])
    func rejectsMalformedTask(body: String) {
        do {
            _ = try SyncBodyValidation.parse(resource(body), using: ICalendarParser.FormatterCache())
            Issue.record("Expected invalidResponse for malformed resource")
        } catch CalDAVError.invalidResponse {
            // This resource must not reach import accounting.
        } catch {
            Issue.record("Expected invalidResponse, got \(error)")
        }
    }

    @Test("Incomplete and garbage calendar bodies fail", arguments: [
        "", "not an iCalendar resource", "UID:task",
        "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:event\nEND:VEVENT",
        "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:event\nEND:VTODO\nEND:VCALENDAR",
        "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:event\nEND:VEVENT\nEND:VCALENDAR\ngarbage",
        "BEGIN:VCALENDAR\nBEGIN:VEVENT\ngarbage\nEND:VEVENT\nEND:VCALENDAR",
        "BEGIN:VCALENDAR\nEND:VCALENDAR",
        "BEGIN:WHATEVER\nUID:unknown\nEND:WHATEVER",
        "BEGIN:VCALENDAR\nBEGIN:VCALENDAR\nEND:VCALENDAR\nEND:VCALENDAR"
    ])
    func rejectsInvalidCalendar(body: String) {
        do {
            _ = try SyncBodyValidation.parse(resource(body), using: ICalendarParser.FormatterCache())
            Issue.record("Expected invalidResponse for malformed resource")
        } catch CalDAVError.invalidResponse {
            // This resource must not reach import accounting.
        } catch {
            Issue.record("Expected invalidResponse, got \(error)")
        }
    }

    @Test("Balanced bare VTODO fixtures and complete calendars remain valid", arguments: [
        "BEGIN:VTODO\nUID:task\nSUMMARY:Task\nEND:VTODO",
        "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//NowThis//EN\nBEGIN:VTODO\nUID:task\nSUMMARY:Task\nEND:VTODO\nEND:VCALENDAR"
    ])
    func acceptsTask(body: String) throws {
        let parsed = try SyncBodyValidation.parse(resource(body), using: ICalendarParser.FormatterCache())
        #expect(parsed.todo?.uid == "task")
        #expect(parsed.todo?.summary == "Task")
        #expect(parsed.href == "/tasks/resource.ics")
        #expect(parsed.etag == "revision")
    }

    @Test("Well-formed non-task components keep resource accounting", arguments: ["VEVENT", "VJOURNAL", "VFREEBUSY"])
    func acceptsNonTask(component: String) throws {
        let body = "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//NowThis//EN\nBEGIN:\(component)\nUID:event\nDESCRIPTION:BEGIN:VTODO is just text\nEND:\(component)\nEND:VCALENDAR"
        let parsed = try SyncBodyValidation.parse(resource(body), using: ICalendarParser.FormatterCache())
        #expect(parsed.todo == nil)
        #expect(parsed.href == "/tasks/resource.ics")
        #expect(parsed.etag == "revision")
    }

    @Test("Folded lines, nested alarms and timezones reuse the caller's formatter cache")
    func acceptsFoldedTaskWithAlarm() throws {
        let cache = ICalendarParser.FormatterCache()
        let body = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTIMEZONE\r\nTZID:America/New_York\r\nBEGIN:STANDARD\r\nDTSTART:19701101T020000\r\nTZOFFSETFROM:-0400\r\nTZOFFSETTO:-0500\r\nEND:STANDARD\r\nEND:VTIMEZONE\r\nBEGIN:VTO\r\n DO\r\nUID:folded-\r\n\tuid\r\nSUMMARY;LANGUAGE=en:Folded \r\n title\r\nDUE;TZID=America/New_York:20261008T120000\r\nBEGIN:VALARM\r\nACTION:DISPLAY\r\nTRIGGER:-PT5M\r\nDESCRIPTION:Reminder\r\nEND:VALARM\r\nEND:VTODO\r\nEND:VCALENDAR"
        for _ in 0..<2 {
            let parsed = try SyncBodyValidation.parse(resource(body), using: cache)
            #expect(parsed.todo?.uid == "folded-uid")
            #expect(parsed.todo?.summary == "Folded title")
            #expect(parsed.todo?.alarmTriggerSeconds == 300)
            #expect(parsed.todo?.dueDate != nil)
        }
        #expect(cache.namedTimeZoneFormatterCreationCount == 1)
    }
}
