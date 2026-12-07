import Foundation
import Testing
@testable import NowThis

struct CalendarAgendaReaderTests {
    @Test func localDayIncludesOverlapsAndKeepsDistinctOccurrences() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let day = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let next = day.addingTimeInterval(23 * 3600)
        func event(_ item: String, _ start: Date, _ end: Date, allDay: Bool = false) -> CalendarAppointment {
            .init(id: .init(item: item, calendar: "chosen", occurrence: start), title: "Meeting", start: start, end: end, allDay: allDay)
        }
        let earlier = day.addingTimeInterval(-3600)
        let first = day.addingTimeInterval(3600)
        let second = day.addingTimeInterval(7200)
        let reader = CalendarAgendaReader { interval, selection in
            #expect(interval == DateInterval(start: day, end: next))
            #expect(selection == ["chosen"])
            return [event("endsAtMidnight", earlier, day), event("tomorrow", next, next.addingTimeInterval(10)),
                    event("series", second, next), event("other", first, second), event("series", first, second),
                    event("multi", earlier, next.addingTimeInterval(20), allDay: true)]
        }
        let rows = reader.appointments(on: day, calendar: calendar, selected: ["chosen"])
        #expect(rows.map(\.id.item) == ["multi", "other", "series", "series"])
        #expect(Set(rows.map(\.id)).count == 4)
    }

    @Test func appleMirrorRequiresTheCompleteDeviceIdentity() {
        let start = Date.now
        var row = CalendarAppointment(id: .init(item: "item", calendar: "calendar", occurrence: start),
                                     title: "Meeting", start: start, end: start.addingTimeInterval(60), allDay: false,
                                     eventID: "event", sourceID: "source", sourceType: 1)
        let proof = AppleEventIdentity(id: "event", itemID: "item", calendar: .init(id: "calendar", sourceID: "source", sourceType: 1))
        #expect(row.matches(proof))
        row.sourceID = "other account"
        #expect(!row.matches(proof))
        row.sourceID = "source"
        row.recurring = true
        #expect(!row.matches(proof))
        row.recurring = false
        row.eventID = "replacement"
        #expect(!row.matches(proof))
    }

    @Test func lateResponseForPreviousDayOrRevokedSelectionIsNeverDisplayed() {
        let day = Date.now
        let old = CalendarAgendaRequest(date: day, calendar: .current, selection: ["chosen"], revision: 1, tasks: [])
        let appointment = CalendarAppointment(id: .init(item: "meeting", calendar: "chosen", occurrence: day),
                                              title: "Meeting", start: day, end: day.addingTimeInterval(60), allDay: false)
        let response = CalendarAgendaResult(request: old, rows: [appointment])
        #expect(response.appointments(for: old).count == 1)
        var current = old
        current.date = day.addingTimeInterval(86_400)
        #expect(response.appointments(for: current).isEmpty)
        current = old
        current.selection = []
        #expect(response.appointments(for: current).isEmpty)
        current = old
        current.revision += 1
        #expect(response.appointments(for: current).isEmpty)
    }

    @Test func emptySelectionNeverReadsCalendarData() {
        let reader = CalendarAgendaReader { _, _ in
            Issue.record("Queried device calendars without a selection")
            return []
        }
        #expect(reader.appointments(on: .now, calendar: .current, selected: []).isEmpty)
    }
}
