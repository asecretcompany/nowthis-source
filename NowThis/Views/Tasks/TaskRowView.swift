import SwiftUI
import SwiftData
import WidgetKit

/// An immutable snapshot of the fields a `TaskRowView` renders.
///
/// The row is handed a plain value — never a live `TaskItem` to read from.
/// Deleting an account cascades `ServerAccount` → `TaskList` → `TaskItem` on the
/// **main** context (`AccountManager.removeAccount`), invalidating every task a
/// retained row still holds. SwiftUI keeps realized rows alive across updates,
/// so a later layout pass could read `task.status` on an invalidated model and
/// trip SwiftData's assertion:
///
///     SwiftData/BackingData.swift:249: Fatal error: This backing data was
///     detached from a context without resolving attribute faults: … \TaskItem.status
///
/// Snapshotting at row-build time — while the parent's `@Query` still
/// guarantees validity — removes that window entirely.
struct TaskRowData: Equatable {
    let id: String
    let title: String
    let descriptionText: String?
    let status: TaskStatus
    let priority: TaskPriority
    let dueDate: Date?
    let isDueDateOnly: Bool
    let firstTagName: String?
    let firstTagColorHex: String?
    /// Immediate children, counted exactly as the row did before: unfiltered,
    /// so the VoiceOver subtask count and the ring's visibility are unchanged.
    let directSubtaskCount: Int
    let subtasksCompleted: Int
    let subtasksTotal: Int
    let hasRecurrence: Bool
    let isCalDAVSeriesReadOnly: Bool

    /// Builds a snapshot from a live task, or `nil` if the task's backing row
    /// has been invalidated (deleted from the store, directly or by cascade).
    /// Reading a property of an invalidated `PersistentModel` traps in
    /// SwiftData, so we refuse to read one whose `modelContext` is gone.
    /// Callers treat `nil` as "row is gone — render nothing".
    init?(task: TaskItem, progress: TaskHierarchyProgress? = nil, displayedDueDate: Date? = nil) {
        guard task.modelContext != nil else { return nil }
        self.id = task.id
        self.title = task.title
        self.descriptionText = task.descriptionText
        self.status = task.status
        self.priority = task.priority
        self.dueDate = displayedDueDate ?? task.dueDate
        self.isDueDateOnly = task.isDueDateOnly
        let firstTag = task.tags.first
        self.firstTagName = firstTag?.name
        self.firstTagColorHex = firstTag?.color
        self.directSubtaskCount = task.subtasks.count
        let descendantProgress = progress ?? Self.aggregatedProgress(of: task)
        self.subtasksCompleted = descendantProgress.completed
        self.subtasksTotal = descendantProgress.total
        self.isCalDAVSeriesReadOnly = task.isCalDAVSeriesReadOnly
        self.hasRecurrence = task.recurrenceRule != nil || isCalDAVSeriesReadOnly
    }

    init(previewTitle: String, notes: String? = nil, dueDate: Date? = nil, tag: String? = nil) {
        id = previewTitle
        title = previewTitle
        descriptionText = notes
        status = .needsAction
        priority = dueDate == nil ? .none : .high
        self.dueDate = dueDate
        isDueDateOnly = false
        firstTagName = tag
        firstTagColorHex = nil
        directSubtaskCount = dueDate == nil ? 0 : 2
        subtasksCompleted = dueDate == nil ? 0 : 1
        subtasksTotal = directSubtaskCount
        hasRecurrence = dueDate != nil
        isCalDAVSeriesReadOnly = false
    }

    var isOverdue: Bool {
        guard status != .completed, let dueDate else { return false }
        return DueDateHelper.isOverdue(dueDate: dueDate, isDateOnly: isDueDateOnly)
    }

    func spokenDueDate(_ due: Date) -> String {
        String(localized: "tasks.row.a11y.due",
               defaultValue: "Due \(DueDateFormatter.accessibilityLabel(due, isDateOnly: isDueDateOnly))",
               comment: "Appended after the task title into the task row's VoiceOver label; the interpolated value is the already-localized due-date accessibility text.")
    }

    var spokenPriority: String {
        String(localized: "tasks.row.a11y.priority",
               defaultValue: "Priority \(priority.displayName)",
               comment: "Appended after the task title into the task row's VoiceOver label; the interpolated value is the already-localized priority name.")
    }

    func compactAccessibilityLabel(settings: CompactTaskRows.Settings, includeCompleted: Bool) -> String {
        var details = [title]
        if includeCompleted && status == .completed {
            details.append(String(localized: "Completed"))
        }
        for field in settings.enabledFields {
            switch field {
            case .dueDate:
                if let dueDate {
                    details.append(spokenDueDate(dueDate))
                    if isOverdue { details.append(String(localized: "Overdue")) }
                }
            case .note:
                break
            case .tag:
                if let firstTagName { details.append(String(localized: "Tag \(firstTagName)")) }
            case .priority:
                if priority != .none { details.append(spokenPriority) }
            case .recurrence:
                if hasRecurrence { details.append(String(localized: "Repeats")) }
            case .subtaskProgress:
                if subtasksTotal > 0 {
                    details.append(SubtaskProgressRing.spokenProgress(completed: subtasksCompleted, total: subtasksTotal))
                }
            }
        }
        if settings.enabled.contains(.note), let descriptionText, !descriptionText.isEmpty {
            details.append(descriptionText)
        }
        return details.joined(separator: ", ")
    }

    /// A guarded iterative walk tolerates malformed cycles and very deep server hierarchies.
    private static func aggregatedProgress(of task: TaskItem) -> TaskHierarchyProgress {
        let descendants = TaskHierarchyTraversal.entries(from: task).dropFirst()
        return TaskHierarchyProgress(
            completed: descendants.filter { $0.task.status == .completed }.count,
            total: descendants.count
        )
    }

}

/// Supplied only by a task list that can display a durable result and Undo.
struct BatchRowActions {
    var selected: Set<String>?
    var toggle: (String) -> Void
    var run: (String, TaskBatchEdit) -> Void
    var manage: () -> Void
}

extension EnvironmentValues {
    @Entry var taskBatchReceipt: Binding<TaskBatchReceipt?> = .constant(nil)
    @Entry var batchRowActions: BatchRowActions? = nil
    @Entry var compactTaskRows: CompactTaskRows.Settings? = nil
}

/// A single task row with checkbox, title, metadata badges, and swipe actions.
///
/// Renders exclusively from a `TaskRowData` snapshot; the live `task` is kept
/// only to mutate on user action, never to read during a layout pass.
///
/// Supports:
/// - Tap checkbox to toggle completion (with haptic feedback)
/// - Priority dot indicator
/// - Due date badge (red if overdue)
/// - Subtask count badge
/// - Swipe-right to complete
/// - Swipe-left to delete
/// - Context menu for quick actions
struct TaskRowView: View {

    @Environment(\.batchRowActions) private var batchActions
    @Environment(\.compactTaskRows) private var compactRows
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let data: TaskRowData
    let task: TaskItem
    @Environment(\.modelContext) private var modelContext
    @Environment(\.saveErrorState) private var errorState
    @Environment(\.syncCommands) private var syncCommands
    @StateObject private var completionCoordinator = TaskCompletionCoordinator()
    @State private var moveRequest: MoveToListRequest?
    @State private var deletionCoordinator = TaskDeletionCoordinator()
    @State private var showDeleteConfirmation = false
    @State private var showSubtasksChangedError = false
    let onTap: () -> Void

    /// True when the completion animation is playing or the task is already completed.
    private var showCompletedVisuals: Bool {
        completionCoordinator.isAnimating || data.status == .completed
    }

    var body: some View {
        if data.isCalDAVSeriesReadOnly {
            seriesRow
        } else if let actions = batchActions, let selected = actions.selected {
            let isSelected = selected.contains(data.id)
            Button { actions.toggle(data.id) } label: {
                if let compactRows {
                    HStack(spacing: 4) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .frame(width: 44, height: 44)
                            .accessibilityHidden(true)
                        CompactTaskRowContent(data: data, settings: compactRows)
                    }
                    .padding(.vertical, compactRows.taskSpacing.padding)
                    .contentShape(Rectangle())
                } else {
                    HStack(spacing: 12) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        TaskInfoColumn(data: data, isCompletingAnimation: false)
                        Spacer()
                        MetadataBadges(data: data)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 4)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(compactRows.map { data.compactAccessibilityLabel(settings: $0, includeCompleted: true) }
                                ?? taskAccessibilityLabel)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            ordinaryRow
        }
    }

    private var seriesRow: some View {
        Button(action: onTap) {
            HStack(spacing: 4) {
                Image(systemName: "lock")
                    .foregroundStyle(.secondary)
                    .frame(width: 44)
                    .accessibilityHidden(true)
                if let compactRows {
                    CompactTaskRowContent(data: data, settings: compactRows)
                } else {
                    TaskInfoColumn(data: data, isCompletingAnimation: false)
                    Spacer(minLength: 4)
                    MetadataBadges(data: data)
                }
            }
            .frame(minHeight: 44)
            .padding(.vertical, compactRows?.taskSpacing.padding ?? 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(seriesAccessibilityLabel)
    }

    private var seriesAccessibilityLabel: String {
        let label = compactRows.map { data.compactAccessibilityLabel(settings: $0, includeCompleted: true) }
            ?? taskAccessibilityLabel
        let series = String(localized: "task.series.label", defaultValue: "Read-only series",
                            comment: "Label for an imported repeating task with saved occurrences.")
        return [label, series].joined(separator: ", ")
    }

    private var ordinaryRow: some View {
        Group {
            if let compactRows {
                HStack(spacing: 4) {
                    // The completion and detail buttons are siblings with separate hit regions.
                    // VoiceOver can complete from the combined row’s custom actions.
                    checkbox(compact: true).accessibilityHidden(true)
                    detailButton {
                        CompactTaskRowContent(data: data, settings: compactRows,
                                              isCompletingAnimation: completionCoordinator.isAnimating)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
                .padding(.vertical, compactRows.taskSpacing.padding)
            } else {
                HStack(spacing: 4) {
                    checkbox(compact: false).accessibilityHidden(true)
                    detailButton {
                        HStack(spacing: 12) {
                            TaskInfoColumn(data: data, isCompletingAnimation: completionCoordinator.isAnimating)
                            Spacer(minLength: 4)
                            MetadataBadges(data: data)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .opacity(completionCoordinator.isAnimating ? 0.4 : 1.0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: completionCoordinator.isAnimating)
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                toggleCompletion()
            } label: {
                Label(
                    swipeToggleTitle,
                    systemImage: data.status == .completed
                        ? "arrow.uturn.backward" : "checkmark"
                )
            }
            .tint(.green)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            // A destructive swipe optimistically removes the row before its dialog.
            Button {
                deleteTask()
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
        }
        .contextMenu {
            if let actions = batchActions {
                PersonalQuickActionMenu(run: { actions.run(data.id, $0) }, manage: actions.manage)
            }
            TaskContextMenu(
                data: data,
                task: task,
                onToggle: toggleCompletion,
                onMove: { moveRequest = MoveToListRequest(task: task) },
                onDelete: deleteTask
            )
        }
        .confirmationDialog(
            Text(deleteConfirmationTitle),
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if deletionCoordinator.confirm(in: modelContext, errorState: errorState,
                                               delete: performDeletion) == .subtasksChanged {
                    showSubtasksChangedError = true
                }
            }
            Button("Cancel", role: .cancel) { deletionCoordinator.cancel() }
        }
        .onChange(of: showDeleteConfirmation) { _, isPresented in
            if !isPresented { deletionCoordinator.cancel() }
        }
        .alert("Delete", isPresented: $showSubtasksChangedError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The subtasks changed. Try deleting this task again.",
                 comment: "Task deletion was safely stopped because the number of active subtasks changed while the confirmation dialog was open. Ask the user to start deletion again to review the new count.")
        }
        .sheet(item: $moveRequest) { request in
            MoveToListSheet(request: request) { destination, errors in
                moveTask(request, to: destination, errorState: errors)
            }
        }

        .alert("Repeat", isPresented: Binding(
            get: { completionCoordinator.completionError != nil }, set: { if !$0 { completionCoordinator.completionError = nil } }
        )) {
            Button("OK", role: .cancel) { completionCoordinator.completionError = nil }
        } message: {
            if let error = completionCoordinator.completionError { Text(error.localizedStringResource) }
        }
    }

    private func detailButton<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Button(action: onTap, label: content)
            .accessibilityElement(children: compactRows == nil ? .combine : .ignore)
            .accessibilityLabel(compactRows.map { data.compactAccessibilityLabel(settings: $0, includeCompleted: false) }
                                ?? taskAccessibilityLabel)
            .accessibilityValue(data.status == .completed ? "Completed" : "Incomplete")
            .accessibilityHint("Double tap to view details")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) { onTap() }
            .accessibilityAction(named: data.status == .completed
                                 ? String(localized: "tasks.row.a11y.markIncomplete",
                                          defaultValue: "Mark incomplete",
                                          comment: "VoiceOver rotor action that reopens a completed task. Spoken, not shown — sentence case, unlike the visible 'Reopen' swipe action and the 'Mark Incomplete' context-menu item, which are three renderings of one action.")
                                 : String(localized: "tasks.row.a11y.markComplete",
                                          defaultValue: "Mark complete",
                                          comment: "VoiceOver rotor action that completes a task. Spoken, not shown — sentence case, unlike the visible 'Complete' swipe action and the 'Mark Complete' context-menu item, which are three renderings of one action.")) {
                toggleCompletion()
            }
            .accessibilityAction(named: "Delete") {
                deleteTask()
            }
            // The menu's Move to List…, which the combined row otherwise hides from VoiceOver.
            .accessibilityActions {
                if let actions = batchActions {
                    PersonalQuickActionButtons(run: { actions.run(data.id, $0) }, manage: actions.manage)
                }
                if MoveDestinations.canMove(task) {
                    Button {
                        moveRequest = MoveToListRequest(task: task)
                    } label: {
                        Text("Move to List…", comment: "Context-menu item on a task that opens a picker to move the task, with its subtasks, to a different list.")
                    }
                }
            }
    }

    // MARK: - Actions

    /// Title for the leading swipe action. Hoisted out of the `Label` because
    /// two `String(localized:)` calls inside a ternary inside an initialiser
    /// pushed the expression past the type-checker's budget.
    private var swipeToggleTitle: String {
        data.status == .completed
            ? String(localized: "tasks.swipe.reopen", defaultValue: "Reopen",
                     comment: "Swipe-action button that un-completes a task and puts it back on the list. A VERB, in this language's usual mood for an action button. NOT the system undo, and NOT cancel — this app has a real Cancelled status and the two must not read the same. Swipe buttons are narrow: keep it to one short word.")
            : String(localized: "tasks.swipe.complete", defaultValue: "Complete",
                     comment: "Swipe-action button that marks a task completed. A VERB, in this language's usual mood for an action button — not the adjective for the completed state, and not plural: it acts on the one task being swiped. Swipe buttons are narrow: keep it to one short word.")
    }

    private func toggleCompletion() {
        completionCoordinator.toggle(task, reduceMotion: reduceMotion, save: {
            try ReminderSchedulingJournal.saveTaskChanges(in: modelContext)
        }, errorState: errorState, requestReconcile: {
            try ReminderScheduler.requestReconcileOrThrow(modelContext: modelContext)
        }) { [modelContext, syncCommands, task] in
            HapticManager.checkbox()
            if task.modelContext != nil, task.status == .completed {
                ReminderScheduler.cancelReminder(for: task.id)
            }
            syncCommands.syncAfterChange(modelContext)
        }
    }

    private func moveTask(_ request: MoveToListRequest, to destination: MoveDestinations.Destination,
                          errorState: ErrorState) -> Bool {
        guard MoveDestinations.perform(request, to: destination, in: modelContext, errorState: errorState,
            revalidate: { syncCommands.syncAfterChange(modelContext) }) else { return false }
        HapticManager.softImpact()
        syncCommands.publishLocalTaskCommit()
        syncCommands.syncAfterChange(modelContext)
        return true
    }

    private var deleteConfirmationTitle: LocalizedStringResource {
        LocalizedStringResource(
            "tasks.row.deleteConfirmation",
            defaultValue: "Delete this task and \(deletionCoordinator.subtaskCount ?? 0) subtasks?",
            comment: "Destructive task deletion confirmation. The number is all active descendants, including nested subtasks, that will be deleted together with this task. Plural forms are in the catalog."
        )
    }

    private func deleteTask() {
        deletionCoordinator.request(task, in: modelContext, errorState: errorState,
                                    delete: performDeletion)
        showDeleteConfirmation = deletionCoordinator.subtaskCount != nil
    }

    private func performDeletion(_ task: TaskItem, confirmedScope: TaskWriteEligibility.DeletionScope) {
        // Same guard the context-menu actions carry: a swipe can land on a row
        // whose task an account delete has already cascaded away, and writing to
        // an invalidated model traps exactly like reading one.
        guard task.modelContext != nil, !task.isDeletedLocally else { return }
        // Restore this operation's tombstones on failure so the row can be retried.
        let result = MotionManager.withAccessibleAnimation {
            TaskDeletionPersistence.perform(task, in: modelContext, errorState: errorState,
                                            confirmed: confirmedScope)
        }
        guard let deletedIDs = result else { return }
        HapticManager.softImpact()
        // Every row that just went, not only the one that was swiped: a subtask's
        // reminders outlive it otherwise and fire for a task that is not there.
        for id in deletedIDs {
            ReminderScheduler.cancelReminder(for: id)
        }
        guard ReminderScheduler.requestReconcile(modelContext: modelContext, onSaveFailure: {
            ViewPersistence.report($0, to: errorState)
        }) else { return }
        syncCommands.syncAfterChange(modelContext)
        WidgetCenter.shared.reloadAllTimelines()
    }

    private var taskAccessibilityLabel: String {
        var parts = [data.title]
        if data.status == .completed {
            parts.append(String(
                localized: "tasks.row.a11y.completed",
                defaultValue: "Completed",
                comment: "Appended after the task title into the task row's VoiceOver label when the task is completed."))
        }
        if let due = data.dueDate {
            parts.append(data.spokenDueDate(due))
        }
        if data.priority != TaskPriority.none {
            parts.append(data.spokenPriority)
        }
        let subtaskCount = data.directSubtaskCount
        if subtaskCount > 0 {
            parts.append(String(
                localized: "tasks.row.a11y.subtaskCount",
                defaultValue: "\(subtaskCount) subtasks",
                comment: "Appended after the task title into the task row's VoiceOver label, stating how many subtasks the task has. The plural forms are in the catalog."))
        }
        return parts.joined(separator: ", ")
    }

    private func checkbox(compact: Bool) -> some View {
        CheckboxButton(isCompleted: showCompletedVisuals, isAnimatingCompletion: completionCoordinator.isAnimating,
                       priority: compact ? .none : data.priority, action: toggleCompletion)
    }

}

// MARK: - Checkbox

private struct CheckboxButton: View {
    let isCompleted: Bool
    var isAnimatingCompletion: Bool = false
    let priority: TaskPriority
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var checkScale: CGFloat = 1.0

    var body: some View {
        Button(action: {
            action()
            if !isCompleted && !reduceMotion {
                // Trigger scale-pop on completion
                withAnimation(.spring(response: 0.25, dampingFraction: 0.5)) {
                    checkScale = 1.3
                }
                withAnimation(.spring(response: 0.2, dampingFraction: 0.6).delay(0.15)) {
                    checkScale = 1.0
                }
            }
        }) {
            ZStack {
                Circle()
                    .strokeBorder(borderColor, lineWidth: 2)
                    .frame(width: 24, height: 24)

                if isCompleted {
                    Circle()
                        .fill(.green)
                        .frame(width: 24, height: 24)
                        .transition(.scale.combined(with: .opacity))

                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .scaleEffect(checkScale)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isCompleted)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isCompleted ? "Completed" : "Not completed")
        .accessibilityAddTraits(.isButton)
    }

    private var borderColor: Color {
        if isCompleted { return .green }
        // Preserve the deliberately faint border for no-priority tasks;
        // delegate the priority hues to the shared TaskPriority.color.
        return priority == .none ? .secondary.opacity(0.5) : priority.color
    }
}

// MARK: - Task Info

private struct TaskInfoColumn: View {
    let data: TaskRowData
    var isCompletingAnimation: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            TaskRowTitle(data: data, isCompletingAnimation: isCompletingAnimation)
                .lineLimit(2)

            if let notes = data.descriptionText, !notes.isEmpty {
                Text(verbatim: notes)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }
}

struct TaskRowTitle: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let data: TaskRowData
    let isCompletingAnimation: Bool

    var body: some View {
        let completed = isCompletingAnimation || data.status == .completed
        Text(verbatim: data.title)
            .font(.body)
            .strikethrough(completed)
            .foregroundStyle(completed ? .secondary : .primary)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: completed)
    }
}

// MARK: - Metadata Badges

private struct MetadataBadges: View {
    let data: TaskRowData

    var body: some View {
        HStack(spacing: 8) {
            TaskRowMetadataBadge(data: data, field: .tag)
            TaskRowMetadataBadge(data: data, field: .subtaskProgress)
            TaskRowMetadataBadge(data: data, field: .dueDate)
            TaskRowMetadataBadge(data: data, field: .priority)
            TaskRowMetadataBadge(data: data, field: .recurrence)
        }
    }
}

struct TaskRowMetadataBadge: View {
    let data: TaskRowData
    let field: CompactTaskRows.Field
    var compact = false

    var body: some View {
        switch field {
        case .tag:
            if let tagName = data.firstTagName {
                Text(verbatim: tagName)
                    .font(compact ? .caption2.weight(.medium) : .system(size: 10, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tagColor.opacity(0.1), in: Capsule())
                    .foregroundStyle(tagColor)
            }

        case .subtaskProgress:
            if compact ? data.subtasksTotal > 0 : data.directSubtaskCount > 0 {
                SubtaskProgressRing(
                    completed: data.subtasksCompleted,
                    total: data.subtasksTotal
                )
            }

        case .dueDate:
            if let due = data.dueDate {
                DueDateBadge(
                    date: due,
                    isDateOnly: data.isDueDateOnly,
                    isOverdue: data.isOverdue
                )
            }

        case .priority:
            if compact ? data.priority != .none : data.priority == .high {
                Image(systemName: compact ? data.priority.icon : "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(compact ? data.priority.color : .red)
            }

        case .recurrence:
            if data.hasRecurrence {
                Image(systemName: "repeat")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .note:
            EmptyView()
        }
    }

    private var tagColor: Color {
        if let hex = data.firstTagColorHex {
            return Color(hex: hex) ?? .purple
        }
        return .purple
    }
}

struct DueDateBadge: View {
    let date: Date
    var isDateOnly: Bool = false
    let isOverdue: Bool

    func label(timeZone: TimeZone = .current) -> String {
        DueDateFormatter.format(date, isDateOnly: isDateOnly, timeZone: timeZone)
    }

    var body: some View {
        Text(label())
            .font(.caption2)
            .fontWeight(.medium)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(isOverdue ? .red.opacity(0.12) : .blue.opacity(0.08))
            )
            .foregroundStyle(isOverdue ? .red : .blue)
    }
}

// MARK: - Context Menu

private struct TaskContextMenu: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.saveErrorState) private var errorState
    let data: TaskRowData
    let task: TaskItem
    let onToggle: () -> Void
    let onMove: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onToggle) {
            Label(
                data.status == .completed ? "Mark Incomplete" : "Mark Complete",
                systemImage: data.status == .completed ? "circle" : "checkmark.circle"
            )
        }

        Menu("Priority") {
            ForEach([TaskPriority.high, .medium, .low, TaskPriority.none], id: \.self) { pri in
                Button {
                    do {
                        _ = try TaskWriteEligibility(writingIn: modelContext).task(.retained(task))
                    } catch {
                        ViewPersistence.reportTaskWriteRefusal(error, to: errorState)
                        return
                    }
                    guard task.priority != pri else { return }
                    task.priority = pri
                    task.lastModifiedDate = Date()
                    task.isDirty = true
                    HapticManager.softImpact()
                } label: {
                    HStack {
                        Label(pri.displayName, systemImage: pri.icon)
                        if data.priority == pri {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }

        // Hosted by the row: this menu is stateless and cannot present a sheet.
        Button(action: onMove) {
            Label {
                Text("Move to List…", comment: "Context-menu item on a task that opens a picker to move the task, with its subtasks, to a different list.")
            } icon: {
                Image(systemName: "folder")
            }
        }
        .disabled(!MoveDestinations.canMove(task))

        Divider()

        Button(role: .destructive, action: onDelete) {
            Label("Delete", systemImage: "trash")
        }
    }
}

// MARK: - TaskPriority UI Alias

extension TaskPriority {
    /// Alias for `systemImageName` used in UI labels.
    var icon: String { systemImageName }
}
