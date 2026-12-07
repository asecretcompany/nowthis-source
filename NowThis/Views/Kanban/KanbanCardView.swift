import SwiftUI
import SwiftData

/// An immutable snapshot of the fields a `KanbanCardView` renders.
///
/// The board hands each card a plain value type — never a live `TaskItem`. A
/// card sits inside a `LazyVStack`, so SwiftUI retains it across updates and
/// can re-evaluate its `body` during a deferred layout/preference pass. If the
/// card held the model directly, that pass could dereference a `TaskItem` a
/// background sync had already hard-deleted, tripping SwiftData's
/// `BackingData.getValue` assertion (`TaskItem.priority.getter` crash).
/// Snapshotting to a value at build time removes that window entirely.
struct KanbanCardData {
    let title: String
    let status: TaskStatus
    let priority: TaskPriority
    let dueDate: Date?
    let isDueDateOnly: Bool
    let firstTagName: String?
    let isCalDAVSeriesReadOnly: Bool

    /// Builds a snapshot from a live task, or `nil` if the task's backing row
    /// has been invalidated (deleted from the store). Reading a property of an
    /// invalidated `PersistentModel` traps in SwiftData, so we refuse to read
    /// one whose `modelContext` is gone. Callers treat `nil` as "row is gone —
    /// render nothing".
    init?(task: TaskItem) {
        guard task.modelContext != nil else { return nil }
        self.title = task.title
        self.status = task.status
        self.priority = task.priority
        self.dueDate = task.dueDate
        self.isDueDateOnly = task.isDueDateOnly
        self.firstTagName = task.tags.first?.name
        self.isCalDAVSeriesReadOnly = task.isCalDAVSeriesReadOnly
    }

    func dueDateLabel(timeZone: TimeZone = .current) -> String? {
        dueDate.map {
            DueDateFormatter.format($0, isDateOnly: isDueDateOnly, timeZone: timeZone,
                                    timedStyle: .dateTime.month(.abbreviated).day())
        }
    }

    func spokenDueDate(now: Date = Date(), timeZone: TimeZone = .current) -> String? {
        guard let dueDate else { return nil }
        if isDueDateOnly {
            return DueDateFormatter.accessibilityLabel(dueDate, isDateOnly: isDueDateOnly, timeZone: timeZone)
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        var calendar = Calendar.current
        calendar.timeZone = timeZone
        formatter.calendar = calendar
        return formatter.localizedString(for: dueDate, relativeTo: now)
    }

    func isOverdue(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard let dueDate else { return false }
        return now >= DueDateHelper.effectiveDeadline(for: dueDate, isDateOnly: isDueDateOnly,
                                                       regionCalendar: calendar)
    }
}

/// A compact task card for the Kanban board.
///
/// Displays the task title (2-line max), a priority-colored dot,
/// optional due date, and an optional tag strip. Tapping navigates
/// to the full `TaskDetailView`. Supports drag-and-drop via
/// `Transferable` for cross-column reordering.
struct KanbanCardView: View {

    let data: KanbanCardData

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Priority dot + title
            HStack(alignment: .top, spacing: 8) {
                Circle()
                    .fill(priorityColor)
                    .frame(width: 8, height: 8)
                    .padding(.top, 5)
                    .accessibilityHidden(true)

                Text(data.title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(
                        data.status == .completed ? .secondary : .primary
                    )
                    .strikethrough(data.status == .completed)
            }

            // Bottom row: due date + tag
            HStack(spacing: 6) {
                if let dueLabel = data.dueDateLabel() {
                    Label {
                        Text(dueLabel)
                            .font(.caption2)
                    } icon: {
                        Image(systemName: "calendar")
                            .font(.system(size: 9))
                    }
                    .foregroundStyle(data.isOverdue() ? .red : .secondary)
                }

                Spacer()

                if let firstTag = data.firstTagName {
                    Text(firstTag)
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.1), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.06), radius: 3, x: 0, y: 1)
        .shadow(color: .black.opacity(0.03), radius: 8, x: 0, y: 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(cardAccessibilityLabel)
        .accessibilityHint("Double tap to open task details")
    }

    // MARK: - Priority Color

    private var priorityColor: Color {
        data.priority == .none ? .gray.opacity(0.4) : data.priority.color
    }

    // MARK: - Accessibility

    private var cardAccessibilityLabel: String {
        var parts = [data.title]
        if data.priority != .none {
            parts.append(String(localized: "kanban.card.a11y.priority", defaultValue: "\(data.priority.displayName) priority",
                                 comment: "Kanban card accessibility label fragment appended after the task title, stating its priority; the interpolated value is the already-localized priority name (e.g. High, Medium, Low)."))
        }
        if let dueLabel = data.spokenDueDate() {
            parts.append(String(localized: "kanban.card.a11y.due", defaultValue: "due \(dueLabel)",
                                 comment: "Kanban card accessibility label fragment appended mid-label (lowercase, not sentence-initial), stating the due date; the placeholder is a localized due date, e.g. 'in 3 days' or 'Nov 10, All day'."))
        }
        if data.status == .completed {
            parts.append(String(localized: "kanban.card.a11y.completed", defaultValue: "completed",
                                 comment: "Kanban card accessibility label fragment appended mid-label to mark the task complete; lowercase because it is appended mid-label, not sentence-initial."))
        }
        return parts.joined(separator: ", ")
    }
}
