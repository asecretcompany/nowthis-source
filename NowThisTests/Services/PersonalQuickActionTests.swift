import Foundation
import Testing
@testable import NowThis

struct PersonalQuickActionTests {
    @Test func fridayOnFridayAdvancesAcrossDST() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let friday = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 6, hour: 12)))
        let target = try #require(QuickActionDay.nextWeekday(6).resolve(from: friday, calendar: calendar))
        #expect(calendar.component(.day, from: target) == 13)
        #expect(calendar.component(.weekday, from: target) == 6)
    }

    @Test func orderedLibraryRoundTripsAndRejectsUnreadableStorage() throws {
        let action = PersonalQuickAction(name: "  Follow up ", day: .nextWeekday(6), tag: " waiting ")
        let second = PersonalQuickAction(name: "Tomorrow", day: .tomorrow, tag: "")
        let data = try PersonalQuickActionStore.encode([second, action])
        let saved = try PersonalQuickActionStore.decode(data)
        #expect(saved.map(\.id) == [second.id, action.id])
        #expect(saved.last?.name == "Follow up")
        #expect(saved.last?.tag == "waiting")
        #expect(throws: (any Error).self) { try PersonalQuickActionStore.decode(Data([0xFF])) }
        #expect(throws: (any Error).self) { try PersonalQuickActionStore.encode([action, action]) }
        #expect(throws: (any Error).self) { try PersonalQuickActionStore.encode([PersonalQuickAction(name: "Blank", day: nil, tag: " ")]) }
        #expect(try PersonalQuickActionStore.decode(nil).isEmpty)
    }
}


extension PersonalQuickActionTests {
    @Test @MainActor func persistedEditsAndReorderingSurviveReopen() throws {
        let suite = "quick-actions-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PersonalQuickActionStore(defaults: defaults)
        let first = PersonalQuickAction(name: "Tomorrow", day: .tomorrow, tag: "")
        var second = PersonalQuickAction(name: "Weekly", day: .inSevenDays, tag: "team")
        try store.replace(with: [first, second])
        second.name = "Team follow-up"
        try store.replace(with: [second, first])
        let reopened = PersonalQuickActionStore(defaults: defaults)
        #expect(reopened.actions == [second, first])
        try reopened.replace(with: [first])
        #expect(PersonalQuickActionStore(defaults: defaults).actions == [first])
        #expect(throws: PersonalQuickActionStore.StorageError.self) {
            try reopened.save(second, replacing: second)
        }
        #expect(reopened.actions == [first])
    }

    @Test @MainActor func corruptArchiveSurvivesAttemptedWrite() throws {
        let suite = "quick-actions-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let broken = Data("unknown format".utf8)
        defaults.set(broken, forKey: "personalQuickActions.v1")
        let store = PersonalQuickActionStore(defaults: defaults)
        #expect(!store.isReadable)
        #expect(throws: PersonalQuickActionStore.StorageError.self) { try store.replace(with: []) }
        #expect(defaults.data(forKey: "personalQuickActions.v1") == broken)
    }
}
