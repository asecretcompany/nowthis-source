import Foundation

/// User preferences that control how a new task is defaulted — its due date and
/// whether it gets a reminder — plus the time-of-day all-day reminders fire.
///
/// Backed by `UserDefaults` so both the SwiftUI settings screens and the
/// non-SwiftUI ``NewTaskDefaults`` / ``ReminderScheduler`` read the same values.
/// Per-list overrides live on `TaskList`; these are the global fallbacks.
struct TaskDefaultsPreferences {

    enum DueDateType: String {
        case timed
        case allDay
    }

    // MARK: - Keys

    static let dueDateRuleKey = "defaultDueDateRule"
    static let dueDateTypeKey = "defaultDueDateType"
    static let reminderEnabledKey = "defaultReminderEnabled"
    static let allDayReminderMinutesKey = "allDayReminderMinutes"
    static let dueTimeMinutesKey = "defaultDueTimeMinutes"

    /// The list new tasks go into when the user isn't already viewing one.
    static let defaultListIDKey = "defaultNewTaskListID"

    /// What ``defaultListIDKey`` was called when it only governed Siri. Read once
    /// per install by ``defaultListID`` and copied forward; never written.
    static let legacySiriListIDKey = "defaultSiriListID"

    /// Default all-day reminder time: 9:00 AM, expressed as minutes since local
    /// midnight. Matches the platform convention (Apple Reminders defaults to 9 AM).
    static let defaultAllDayReminderMinutes = 540

    /// Default due time stamped onto a new task's due date when a quick due-date
    /// rule (Today/Tomorrow/Next Week) is applied: 9:00 AM, expressed as minutes
    /// since local midnight. Kept separate from the all-day *reminder* time so the
    /// due time and the reminder fire time can be configured independently.
    static let defaultDueTimeMinutes = 540

    // MARK: - Read

    /// Global default due-date rule for new tasks. Defaults to `.none` so the
    /// app's out-of-the-box behavior (no due date unless specified) is unchanged.
    static var globalDueDateRule: DefaultDueDateRule {
        let raw = UserDefaults.standard.string(forKey: dueDateRuleKey)
        return raw.flatMap(DefaultDueDateRule.init(rawValue:)) ?? .none
    }

    static var dueDateType: DueDateType {
        UserDefaults.standard.string(forKey: dueDateTypeKey).flatMap(DueDateType.init(rawValue:)) ?? .timed
    }

    /// Whether new tasks that get a due date also get a default reminder.
    /// Defaults to `false` (reminders stay opt-in — no notification spam).
    static var isDefaultReminderEnabled: Bool {
        UserDefaults.standard.bool(forKey: reminderEnabledKey)
    }

    /// Time-of-day, in minutes since local midnight, that all-day (date-only)
    /// reminders fire. Defaults to 9:00 AM.
    static var allDayReminderMinutes: Int {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: allDayReminderMinutesKey) == nil {
            return defaultAllDayReminderMinutes
        }
        return defaults.integer(forKey: allDayReminderMinutesKey)
    }

    /// The stored default-list ID, or `nil` when the user has never chosen one.
    ///
    /// Migrates ``legacySiriListIDKey`` forward on first read, so a user who set a
    /// Siri list before this preference was widened keeps it.
    ///
    /// Empty strings count as absent on both keys, and that is not defensiveness:
    /// the picker this replaced tagged its "First List" row with `""`, so a user who
    /// deliberately chose the abstract option has an empty string stored rather than
    /// a missing key. A `nil` check alone cannot tell "opted out" from "never set",
    /// and both have to mean "pick one for me".
    static var defaultListID: String? {
        let preference = ListPreference()
        if preference.currentID == nil, let legacy = preference.legacyID {
            preference.commit(legacy)
        }
        return preference.selectedID
    }

    struct ListPreference: Sendable {
        private let current = UserDefaults.standard.string(forKey: defaultListIDKey)
        private let legacy = UserDefaults.standard.string(forKey: legacySiriListIDKey)

        var currentID: String? { current.flatMap { $0.isEmpty ? nil : $0 } }
        var legacyID: String? { legacy.flatMap { $0.isEmpty ? nil : $0 } }
        var selectedID: String? { currentID ?? legacyID }

        func commit(_ id: String) {
            let defaults = UserDefaults.standard
            guard defaults.string(forKey: defaultListIDKey) == current,
                  defaults.string(forKey: legacySiriListIDKey) == legacy else { return }
            setDefaultListID(id)
        }
    }

    /// Stores the default-list ID. `nil` clears it, returning the app to "adopt one".
    static func setDefaultListID(_ id: String?) {
        let defaults = UserDefaults.standard
        if let id, !id.isEmpty {
            defaults.set(id, forKey: defaultListIDKey)
        } else {
            defaults.removeObject(forKey: defaultListIDKey)
        }
    }

    /// Time-of-day, in minutes since local midnight, stamped onto a new task's due
    /// date when a quick due-date rule is applied. Defaults to 9:00 AM. Because the
    /// value is baked into the due date, the resulting task is a real timed task
    /// (not date-only), so its row shows a clock time rather than "All day".
    static var dueTimeMinutes: Int {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: dueTimeMinutesKey) == nil {
            return defaultDueTimeMinutes
        }
        return defaults.integer(forKey: dueTimeMinutesKey)
    }
}
