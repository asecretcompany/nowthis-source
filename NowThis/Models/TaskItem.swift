import Foundation
import SwiftData

/// Represents a single task synchronized with a Nextcloud CalDAV VTODO component.
///
/// This is the core data model of the application. It maps 1:1 to an iCalendar
/// VTODO component (RFC-5545 §3.6.2) and supports infinite nesting via the
/// self-referential `parentTask` / `subtasks` relationship.
///
/// The SwiftData store is the Single Source of Truth (SSOT). The UI reads/writes
/// this model exclusively; the Sync Engine independently reconciles it with the
/// remote CalDAV server.
@Model
final class TaskItem {
    static let maxTitleLength = 500
    static let maxNotesLength = 20_000
    static let maxTitleBytes = 64_000
    static let maxNotesBytes = 1_000_000
    static let maxQuickAddBytes = 64_000


    // MARK: - Identity

    /// Local unique identifier (UUID string). Used as the SwiftData primary key.
    @Attribute(.unique) var id: String

    /// RFC-5545 UID — globally unique iCalendar identifier.
    /// Persisted to the VTODO `UID` property and used for cross-device identity.
    var uid: String

    /// Server ETag for conflict detection. Populated on every fetch from the server.
    /// Used in `If-Match` headers during PUT/DELETE requests.
    var etag: String?

    // MARK: - Core Properties

    /// VTODO SUMMARY — the task's display title.
    var title: String

    /// VTODO DESCRIPTION — supports Markdown formatting.
    var descriptionText: String?

    /// VTODO STATUS — mapped via `TaskStatus` enum.
    var status: TaskStatus

    /// VTODO PRIORITY — mapped via `TaskPriority` enum (0-9 → 4-tier).
    var priority: TaskPriority

    /// VTODO PERCENT-COMPLETE — integer 0-100.
    var percentComplete: Int

    /// VTODO COMPLETED — UTC timestamp when the task was marked done.
    var completedDate: Date?

    // MARK: - Dates

    /// VTODO CREATED — UTC timestamp of initial creation.
    var createdDate: Date

    /// VTODO LAST-MODIFIED — UTC timestamp of most recent modification.
    var lastModifiedDate: Date?

    /// VTODO DUE — optional due date/time.
    var dueDate: Date?

    /// True when `dueDate` was parsed from a date-only iCalendar value
    /// (`DUE;VALUE=DATE:YYYYMMDD`). Date-only tasks are due at the end of
    /// the local day, not at midnight UTC.
    var isDueDateOnly: Bool = false

    /// VTODO DTSTART — optional start date/time.
    var startDate: Date?

    /// True when `startDate` was parsed from a date-only iCalendar value.
    var isStartDateOnly: Bool = false

    // MARK: - Recurrence

    /// VTODO RRULE — stored as the raw iCalendar string for future expansion.
    var recurrenceRule: String?

    /// UID of the parent task on the server. Used for RELATED-TO;RELTYPE=PARENT.
    /// After sync, this is resolved into the `parentTask` relationship.
    var parentUID: String?

    // MARK: - Hierarchy (Infinite Nesting)

    /// The parent task in the hierarchy. Maps to `RELATED-TO;RELTYPE=PARENT`.
    var parentTask: TaskItem?

    /// Child tasks. Cascade-deletes when the parent is removed.
    @Relationship(deleteRule: .cascade, inverse: \TaskItem.parentTask)
    var subtasks: [TaskItem] = []

    // MARK: - Relationships

    /// The task list (CalDAV collection) this task belongs to.
    var taskList: TaskList?

    /// VTODO CATEGORIES — many-to-many relationship with tags.
    @Relationship(inverse: \Tag.tasks) var tags: [Tag] = []

    /// VJOURNAL association — many-to-many with journal entries.
    @Relationship(inverse: \JournalEntry.associatedTasks)
    var associatedJournals: [JournalEntry] = []

    @Relationship(deleteRule: .cascade, inverse: \TaskPhoto.task)
    var photos: [TaskPhoto] = []

    /// Unsupported ATTACH properties retained verbatim when editing the task.
    var opaqueAttachmentLines: [String]?
    /// nil identifies a task imported before this release learned about ATTACH.
    var attachmentStateKnown: Bool?

    var opaqueAttachments: [String] {
        get { opaqueAttachmentLines ?? [] }
        set { opaqueAttachmentLines = newValue }
    }

    // MARK: - Extended Properties

    /// VTODO LOCATION — free text location name.
    var locationName: String?

    /// VTODO GEO latitude component.
    var latitude: Double?

    /// VTODO GEO longitude component.
    var longitude: Double?

    /// Geofence trigger radius in meters (app-specific, not iCal standard).
    var geofenceRadius: Double?

    /// URL associated with this task (VTODO URL property).
    var url: String?

    /// VTODO X-APPLE-SORT-ORDER — manual sort position. Lower values sort first.
    /// Kept on Nextcloud's scale (seconds since the 2001 reference epoch) so
    /// manual ordering round-trips with Nextcloud Tasks. `0` marks an "unseeded"
    /// legacy row; see `effectiveSortOrder`.
    var manualSortOrder: Int = 0

    // MARK: - Sync Metadata

    /// Full URL of this .ics resource on the CalDAV server.
    var calendarURL: String?

    /// The CalDAV resource includes saved occurrences alongside the series master.
    var calDAVSeriesReadOnly: Bool?

    var isCalDAVSeriesReadOnly: Bool { calDAVSeriesReadOnly == true }

    /// True if this task has never been pushed to the server.
    var isLocalOnly: Bool

    /// Flags that this task has local modifications awaiting upstream push.
    var isDirty: Bool = false

    /// Soft-delete flag for offline sync queueing.
    /// When true, the sync engine will issue a DELETE on next push,
    /// then hard-delete from SwiftData on server confirmation.
    var isDeletedLocally: Bool = false

    /// The CalDAV href this task occupied before it was moved to another list.
    /// Non-nil means the server still holds a stale copy at that path, awaiting
    /// its DELETE. See `TaskMover`.
    var pendingMoveFromHref: String?

    /// `TaskList.id` of the collection `pendingMoveFromHref` lives in. The DELETE
    /// needs the *source* account's server and credentials, which need not be the
    /// destination's.
    var pendingMoveFromListID: String?

    /// Timestamp of the last successful sync for this item.
    var lastSyncDate: Date?

    /// Apple Calendar `EKEvent.eventIdentifier` for EventKit sync tracking.
    var calendarEventID: String?

    /// Nextcloud Calendar VEVENT href for CalDAV calendar sync tracking.
    var calendarEventHref: String?

    /// Seconds before the due date to fire a reminder notification.
    /// 0 = at due time, 300 = 5 min before, 900 = 15 min before, etc.
    /// Nil = no reminder. Only meaningful when dueDate is non-nil.
    var reminderOffset: Int?

    /// When true, the reminder repeats hourly until the task is completed or deleted.
    /// Uses a single `UNTimeIntervalNotificationTrigger(repeats: true)` slot.
    var isNaggingReminder: Bool = false

    // MARK: - Sync Aliases (Computed)

    /// Alias for `descriptionText` used by the SyncEngine.
    var notes: String {
        get { descriptionText ?? "" }
        set { descriptionText = newValue.isEmpty ? nil : newValue }
    }

    /// Alias for `locationName` used by the SyncEngine.
    var location: String? {
        get { locationName }
        set { locationName = newValue }
    }

    /// Alias for `calendarURL` used by the SyncEngine.
    var remoteHref: String? {
        get { calendarURL }
        set { calendarURL = newValue }
    }

    /// Alias for `isDeletedLocally` used by the SyncEngine.
    var isDeleted: Bool {
        get { isDeletedLocally }
        set { isDeletedLocally = newValue }
    }

    /// The `X-APPLE-SORT-ORDER` value to serialize for this task. Falls back to
    /// the value Nextcloud Tasks itself computes for an unordered task — the
    /// number of seconds between creation and the 2001 reference epoch — when no
    /// explicit manual order has been assigned (legacy rows stored as `0`), so a
    /// push never overwrites the server's order with a meaningless `0`.
    var effectiveSortOrder: Int {
        manualSortOrder != 0 ? manualSortOrder : Int(createdDate.timeIntervalSinceReferenceDate)
    }

    /// Raw integer priority (0-9) for iCalendar serialization.
    ///
    /// The setter maps the server's full RFC-5545 range through
    /// `TaskPriority.fromRFC5545`, which is what collapses 1–4 to `.high` and
    /// 6–9 to `.low`. `TaskPriority(rawValue:)` accepts only the four tier
    /// values themselves (0/1/5/9), so an inbound `PRIORITY:3` — Nextcloud's
    /// picker writes the whole 1–9 range, as does any other CalDAV client —
    /// fell through to `.none` and the server's priority appeared to vanish.
    var priorityRaw: Int {
        get { priority.rawValue }
        set { priority = TaskPriority.fromRFC5545(newValue) }
    }

    // MARK: - Initializer

    init(
        id: String = UUID().uuidString,
        uid: String = UUID().uuidString,
        title: String,
        descriptionText: String? = nil,
        priority: TaskPriority = .none,
        status: TaskStatus = .needsAction
    ) {
        self.id = id
        self.attachmentStateKnown = true
        self.uid = uid
        self.title = title
        self.descriptionText = descriptionText
        let createdDate = Date()
        self.createdDate = createdDate
        self.lastModifiedDate = Date()
        // Seed manual sort order on Nextcloud's X-APPLE-SORT-ORDER scale
        // (seconds since the 2001 reference epoch) so app order round-trips with
        // Nextcloud Tasks instead of being clobbered by tiny 0/1/2 integers.
        self.manualSortOrder = Int(createdDate.timeIntervalSinceReferenceDate)
        self.priority = priority
        self.status = status
        self.percentComplete = 0
        self.isLocalOnly = true
    }
    var photoAttachments: [TaskPhotoAttachment] {
        photos.filter { $0.pendingOperation != "remove" }
            .sorted { $0.sortOrder == $1.sortOrder ? $0.photoID < $1.photoID : $0.sortOrder < $1.sortOrder }
            .map(\.attachment)
    }

}
