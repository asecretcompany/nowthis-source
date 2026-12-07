import Foundation
import SwiftData

/// Pins the selection while a date picker or tag editor is open.
struct TaskBatchSelectionSnapshot {
    let ids: Set<String>
    let scope: String

    func validatedIDs(currentIDs: Set<String>, currentScope: String) throws -> [String] {
        guard scope == currentScope, ids == currentIDs else { throw TaskBatchError.changed }
        return Array(ids)
    }
}

struct TaskBatchEdit {
    var dueDay: Date? = nil
    var tagName: String? = nil
}

struct TaskBatchReceipt {
    fileprivate struct Deadline: Equatable {
        let date: Date?
        let dateOnly: Bool

        init(_ task: TaskItem) {
            date = task.dueDate
            dateOnly = task.isDueDateOnly
        }

        init(day: Date, replacing task: TaskItem, calendar: Calendar) {
            if let old = task.dueDate, !task.isDueDateOnly {
                date = DueDateHelper.replacingDay(of: old, with: day, calendar: calendar)
                dateOnly = false
            } else {
                date = DueDateHelper.dateOnlyValue(for: day, calendar: calendar)
                dateOnly = true
            }
        }

        func preservesStart(of task: TaskItem) -> Bool {
            !ICalendarSerializer.omitsStart(startDate: task.startDate, dueDate: date,
                                           isDueDateOnly: dateOnly, isStartDateOnly: task.isStartDateOnly)
        }

        func write(to task: TaskItem) {
            task.dueDate = date
            task.isDueDateOnly = dateOnly
        }
    }

    fileprivate struct Delta {
        let id: String
        let uid: String
        let before: Deadline?
        let after: Deadline?
        let addedTagID: String?
    }

    fileprivate let changes: [Delta]
    var count: Int { changes.count }
}

enum TaskBatchError: LocalizedError {
    case changed, invalidDeadline
    var errorDescription: String? {
        switch self {
        case .changed: String(localized: "The selected tasks changed. Refresh the list and try again.")
        case .invalidDeadline: String(localized: "Choose a due date after the task’s start date.")
        }
    }
}

@MainActor
struct TaskBatchEditor {
    private typealias Deadline = TaskBatchReceipt.Deadline
    private let container: ModelContainer
    private let calendar: Calendar
    private let save: @MainActor (ModelContext) throws -> Void
    private let didCommit: ([TaskItem], ModelContext) -> Void

    init(context: ModelContext, calendar: Calendar = .current,
         save: @escaping @MainActor (ModelContext) throws -> Void = TaskBatchEditor.saveTaskChanges,
         didCommit: @escaping ([TaskItem], ModelContext) -> Void = { _, _ in }) {
        self.container = context.container
        self.calendar = DueDateHelper.localCalendar(in: calendar)
        self.save = save
        self.didCommit = didCommit
    }

    private static func saveTaskChanges(in context: ModelContext) throws {
        try ReminderSchedulingJournal.saveTaskChanges(in: context, save: {
            #if NOWTHIS_PERFORMANCE_FIXTURES && targetEnvironment(simulator)
            try PerformanceLaunchFixture.checkBatchSave()
            #endif
            try context.save()
        })
    }

    init(context: ModelContext, commands: SyncCommands, errorState: ErrorState?) {
        self.init(context: context, didCommit: { tasks, writer in
            commands.publishLocalTaskCommit()
            if tasks.contains(where: { $0.taskList?.account?.mode.usesCalDAVSync == true }) {
                commands.syncAfterChange(context)
            }
            for task in tasks {
                let account = task.taskList?.account
                CalendarAutoSync.syncTaskIfEnabled(task, accounts: account.map { [$0] } ?? [],
                                                   onCommit: commands.publishLocalTaskCommit)
            }
            ViewPersistence.recoverRemindersAfterCommit(errorState: errorState) {
                try ReminderScheduler.requestReconcileOrThrow(modelContext: writer)
            }
        })
    }

    static func report(_ error: Error, to errorState: ErrorState?) {
        if let refusal = error as? TaskWriteEligibility.Refusal, refusal == .readOnly || refusal == .seriesReadOnly {
            ViewPersistence.reportTaskWriteRefusal(refusal, to: errorState)
        } else if error is TaskBatchError || error is TaskWriteEligibility.Refusal {
            (errorState ?? .shared).show((error as? TaskBatchError ?? .changed).localizedDescription)
        } else {
            ViewPersistence.report(error, to: errorState)
        }
    }

    private func load(_ ids: [String], in context: ModelContext) throws -> [TaskItem] {
        let unique = Set(ids)
        let tasks = try context.fetch(EntityQueryLookup.taskDescriptor(for: Array(unique)))
        guard tasks.count == unique.count else { throw TaskBatchError.changed }
        try TaskWriteEligibility(writingIn: context).tasks(tasks)
        return tasks
    }

    func apply(taskIDs: [String], edit: TaskBatchEdit) throws -> TaskBatchReceipt? {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let tasks = try load(taskIDs, in: writer)
        let name = edit.tagName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tag = try Tag.resolve(name.isEmpty ? [] : [name], in: writer).first
        var changes: [TaskBatchReceipt.Delta] = []
        for task in tasks {
            let before = Deadline(task)
            let proposed = edit.dueDay.map { Deadline(day: $0, replacing: task, calendar: calendar) }
            let after = proposed == before ? nil : proposed
            if let after {
                guard after.date != nil, after.preservesStart(of: task) else {
                    throw TaskBatchError.invalidDeadline
                }
                after.write(to: task)
            }
            var addedTagID: String?
            if let tag, Tag.matching(tag.name, in: task.tags) == nil {
                if tag.modelContext == nil { writer.insert(tag) }
                task.tags.append(tag)
                addedTagID = tag.id
            }
            guard after != nil || addedTagID != nil else { continue }
            changes.append(.init(id: task.id, uid: task.uid,
                                 before: after == nil ? nil : before, after: after, addedTagID: addedTagID))
            TaskListHelpers.markTagsChanged(on: task)
        }
        guard !changes.isEmpty else { return nil }
        try save(writer)
        let changedIDs = Set(changes.map(\.id))
        didCommit(tasks.filter { changedIDs.contains($0.id) }, writer)
        return TaskBatchReceipt(changes: changes)
    }

    func undo(_ receipt: TaskBatchReceipt) throws {
        let writer = ModelContext(container)
        writer.autosaveEnabled = false
        let tasks = try load(receipt.changes.map(\.id), in: writer)
        let byID = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0) })
        for change in receipt.changes {
            guard let task = byID[change.id], task.uid == change.uid,
                  change.after.map({ Deadline(task) == $0 }) ?? true,
                  change.before?.preservesStart(of: task) ?? true else { throw TaskBatchError.changed }
            if let tagID = change.addedTagID {
                guard let index = task.tags.firstIndex(where: { $0.id == tagID }) else { throw TaskBatchError.changed }
                task.tags.remove(at: index)
            }
            change.before?.write(to: task)
            TaskListHelpers.markTagsChanged(on: task)
        }
        try save(writer)
        didCommit(tasks, writer)
    }
}
