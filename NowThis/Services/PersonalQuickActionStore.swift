import Foundation
import Observation

enum QuickActionDay: Codable, Hashable {
    case tomorrow, inSevenDays, nextWeekday(Int)

    func resolve(from date: Date, calendar: Calendar) -> Date? {
        let days: Int
        switch self {
        case .tomorrow: days = 1
        case .inSevenDays: days = 7
        case .nextWeekday(let weekday):
            guard (1...7).contains(weekday) else { return nil }
            let current = calendar.component(.weekday, from: date)
            days = (weekday - current + 6) % 7 + 1
        }
        return calendar.date(byAdding: .day, value: days, to: calendar.startOfDay(for: date))
    }
}

struct PersonalQuickAction: Identifiable, Equatable, Codable {
    var id = UUID()
    var name: String
    var day: QuickActionDay?
    var tag: String

    var normalized: Self {
        var copy = self
        copy.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }

    var isValid: Bool {
        if case .nextWeekday(let weekday) = day, !(1...7).contains(weekday) { return false }
        let trimmed = normalized
        return !trimmed.name.isEmpty && (day != nil || !trimmed.tag.isEmpty)
    }
}

@Observable @MainActor
final class PersonalQuickActionStore {
    static let shared = PersonalQuickActionStore(defaults: .standard)
    private static let key = "personalQuickActions.v1"
    private let defaults: UserDefaults
    private(set) var actions = [PersonalQuickAction]()
    private(set) var isReadable = true

    private struct Archive: Codable {
        let version: Int
        let actions: [PersonalQuickAction]
    }

    enum StorageError: Error { case invalidLibrary }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let stored = defaults.object(forKey: Self.key) else { return }
        guard let data = stored as? Data, let decoded = try? Self.decode(data) else {
            isReadable = false
            return
        }
        actions = decoded
    }

    private nonisolated static func validate(_ actions: [PersonalQuickAction]) throws {
        guard Set(actions.map(\.id)).count == actions.count, actions.allSatisfy(\.isValid) else {
            throw StorageError.invalidLibrary
        }
    }

    nonisolated static func decode(_ data: Data?) throws -> [PersonalQuickAction] {
        guard let data else { return [] }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        guard archive.version == 1 else { throw StorageError.invalidLibrary }
        try validate(archive.actions)
        return archive.actions.map(\.normalized)
    }

    nonisolated static func encode(_ actions: [PersonalQuickAction]) throws -> Data {
        try validate(actions)
        return try JSONEncoder().encode(Archive(version: 1, actions: actions.map(\.normalized)))
    }

    /// Rejects a stale editor if another window changed or removed the same action.
    func save(_ edited: PersonalQuickAction, replacing original: PersonalQuickAction?) throws {
        var updated = actions
        if let original {
            guard let index = updated.firstIndex(where: { $0.id == edited.id }),
                  updated[index] == original else { throw StorageError.invalidLibrary }
            updated[index] = edited
        } else {
            updated.append(edited)
        }
        try replace(with: updated)
    }

    func replace(with updated: [PersonalQuickAction]) throws {
        guard isReadable else { throw StorageError.invalidLibrary }
        let data = try Self.encode(updated)
        defaults.set(data, forKey: Self.key)
        actions = updated.map(\.normalized)
    }
}
