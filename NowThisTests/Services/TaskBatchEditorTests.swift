import Foundation
import SwiftData
import Testing
@testable import NowThis

@MainActor
struct TaskBatchEditorTests {
    @Test func duplicateIDsProduceOneReceiptAndUndoRestoresMembership() throws {
        let container = try ModelContainer(for: TaskItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let task = TaskItem(title: "Follow up")
        context.insert(task)
        try context.save()
        let editor = TaskBatchEditor(context: context)
        let receipt = try #require(try editor.apply(taskIDs: [task.id, task.id], edit: .init(tagName: "waiting")))
        #expect(receipt.count == 1)
        #expect(try editor.apply(taskIDs: [task.id], edit: .init(tagName: "WAITING")) == nil)
        try editor.undo(receipt)
        let reader = ModelContext(container)
        #expect(try reader.fetch(FetchDescriptor<TaskItem>()).first?.tags.isEmpty == true)
    }
}

extension TaskBatchEditorTests {
    @Test func missingTargetAndFailedSaveAreAtomic() throws {
        let container = try ModelContainer(for: TaskItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let task = TaskItem(title: "Keep")
        context.insert(task)
        try context.save()
        let edit = TaskBatchEdit(dueDay: Date(), tagName: "pending")
        #expect(throws: TaskBatchError.self) {
            try TaskBatchEditor(context: context).apply(taskIDs: [task.id, "gone"], edit: edit)
        }
        struct SaveFailure: Error {}
        #expect(throws: SaveFailure.self) {
            try TaskBatchEditor(context: context, save: { _ in throw SaveFailure() })
                .apply(taskIDs: [task.id], edit: edit)
        }
        let reader = ModelContext(container)
        let stored = try #require(try reader.fetch(FetchDescriptor<TaskItem>()).first)
        #expect(stored.dueDate == nil && stored.tags.isEmpty)
        #expect(try reader.fetchCount(FetchDescriptor<NowThis.Tag>()) == 0)
    }

    @Test func conflictOnOneTaskKeepsWholeBatchAndLaterTitle() throws {
        let container = try ModelContainer(for: TaskItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let tasks = [TaskItem(title: "One"), TaskItem(title: "Two")]
        for task in tasks { context.insert(task) }
        try context.save()
        let editor = TaskBatchEditor(context: context)
        let receipt = try #require(try editor.apply(taskIDs: tasks.map(\.id), edit: .init(dueDay: Date(), tagName: "work")))
        let concurrent = ModelContext(container)
        let row = try #require(try concurrent.fetch(FetchDescriptor<TaskItem>()).first)
        row.title = "Edited elsewhere"
        row.dueDate = nil
        try concurrent.save()
        #expect(throws: TaskBatchError.self) { try editor.undo(receipt) }
        let reader = ModelContext(container)
        let stored = try reader.fetch(FetchDescriptor<TaskItem>())
        #expect(stored.allSatisfy { $0.tags.first?.name == "work" })
        #expect(stored.contains { $0.title == "Edited elsewhere" })
    }
}

extension TaskBatchEditorTests {
    @Test func dateChangePreservesLocalClockAndDateOnlyAcrossDSTAndLeapDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour)))
        }
        let container = try ModelContainer(for: TaskItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let timed = TaskItem(title: "Timed")
        timed.dueDate = try date(2024, 2, 29, 23)
        timed.isDueDateOnly = false
        let undated = TaskItem(title: "Undated")
        context.insert(timed)
        context.insert(undated)
        try context.save()
        let target = try date(2024, 3, 10, 22)
        let editor = TaskBatchEditor(context: context, calendar: calendar)
        let receipt = try #require(try editor.apply(taskIDs: [timed.id, undated.id], edit: .init(dueDay: target)))
        let reader = ModelContext(container)
        let rows = try reader.fetch(FetchDescriptor<TaskItem>())
        // Keeping the same civil day must preserve the second 01:30 after fallback.
        let laterFold = try #require(ISO8601DateFormatter().date(from: "2026-11-01T09:30:00Z"))
        let sameDay = try date(2026, 11, 1, 12)
        #expect(DueDateHelper.replacingDay(of: laterFold, with: sameDay, calendar: calendar) == laterFold)
        let expectedTimed = try date(2024, 3, 10, 23)
        #expect(rows.first { $0.id == timed.id }?.dueDate == expectedTimed)
        let day = try #require(rows.first { $0.id == undated.id })
        #expect(day.isDueDateOnly && day.dueDate == DueDateHelper.dateOnlyValue(for: target, calendar: calendar))
        try editor.undo(receipt)
        let restored = try ModelContext(container).fetch(FetchDescriptor<TaskItem>())
        #expect(restored.first { $0.id == undated.id }?.dueDate == nil)
    }

    @Test func permissionLossAfterApplyRefusesUndo() throws {
        let container = try ModelContainer(for: TaskItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        let list = TaskList(serverURL: "", name: "Shared", colorHex: "#FFFFFF")
        let task = TaskItem(title: "Shared task")
        context.insert(list)
        context.insert(task)
        task.taskList = list
        try context.save()
        let editor = TaskBatchEditor(context: context)
        let receipt = try #require(try editor.apply(taskIDs: [task.id], edit: .init(tagName: "waiting")))
        list.isReadOnly = true
        try context.save()
        #expect(throws: TaskWriteEligibility.Refusal.readOnly) { try editor.undo(receipt) }
        #expect(throws: TaskWriteEligibility.Refusal.readOnly) {
            try editor.apply(taskIDs: [task.id], edit: .init(tagName: "more"))
        }
    }
}

extension TaskBatchEditorTests {
    @Test func offlineBatchSurvivesReopenAndUndoAfterPartialAcknowledgement() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try autoreleasepool {
            let schema = Schema(SchemaV2.models)
            let config = ModelConfiguration(schema: schema, url: directory.appending(path: "Tasks.store"),
                                            cloudKitDatabase: .none)
            func open() throws -> ModelContainer { try ModelContainer(for: schema, configurations: [config]) }
            let day = Date()
            let receipt: TaskBatchReceipt
            do {
                let container = try open()
                let writer = ModelContext(container)
                let parent = TaskItem(uid: "p", title: "Parent")
                let child = TaskItem(uid: "c", title: "Child")
                writer.insert(parent)
                writer.insert(child)
                child.parentTask = parent
                child.parentUID = parent.uid
                child.dueDate = day
                child.isDueDateOnly = false
                try writer.save()
                let editor = TaskBatchEditor(context: writer)
                let nextDay = try #require(Calendar.current.date(byAdding: .day, value: 1, to: day))
                receipt = try #require(try editor.apply(taskIDs: [parent.id, child.id], edit: .init(dueDay: nextDay, tagName: "waiting")))
            }
            let reopened = try open()
            let writer = ModelContext(reopened)
            let tasks = try writer.fetch(FetchDescriptor<TaskItem>())
            #expect(Set(tasks.map(\.uid)) == ["p", "c"])
            let parent = try #require(tasks.first { $0.uid == "p" })
            let child = try #require(tasks.first { $0.uid == "c" })
            let parentWire = try SyncPushSnapshot.serialize(parent, stamp: day)
            let childWire = try SyncPushSnapshot.serialize(child, stamp: day)
            #expect(parentWire.contains("DUE;VALUE=DATE:"))
            #expect(childWire.contains("DUE:"))
            #expect(childWire.contains("RELATED-TO;RELTYPE=PARENT:p"))
            #expect(child.parentTask?.uid == parent.uid)
            #expect(parentWire.contains("CATEGORIES:waiting") && childWire.contains("CATEGORIES:waiting"))
            // An acknowledged task is clean; its sibling still awaits retry.
            parent.isDirty = false
            parent.title = "A later title"
            try writer.save()
            let editor = TaskBatchEditor(context: writer)
            try editor.undo(receipt)
            let reader = ModelContext(reopened)
            let restored = try reader.fetch(FetchDescriptor<TaskItem>())
            #expect(restored.count == 2 && restored.allSatisfy { $0.isDirty && $0.tags.isEmpty })
            #expect(restored.first { $0.uid == "p" }?.title == "A later title")
            #expect(restored.first { $0.uid == "p" }?.dueDate == nil)
            #expect(restored.first { $0.uid == "c" }?.parentTask?.uid == "p")
        }
    }
}

extension TaskBatchEditorTests {
    @Test func twoOccurrencesOfParentEditOnlyTheSeries() throws {
        let container = try DAVSyncScenario.container()
        let writer = ModelContext(container)
        let parent = TaskItem(title: "Recurring parent")
        let child = TaskItem(title: "Independent child")
        parent.recurrenceRule = "FREQ=WEEKLY"
        writer.insert(parent)
        writer.insert(child)
        child.parentTask = parent
        try writer.save()
        let occurrences = [TaskOccurrence(task: parent, occurrenceDate: .now),
                           TaskOccurrence(task: parent, occurrenceDate: .now.addingTimeInterval(604_800))]
        #expect(occurrences[0].id != occurrences[1].id)
        let receipt = try #require(try TaskBatchEditor(context: writer)
            .apply(taskIDs: occurrences.map { $0.task.id }, edit: .init(tagName: "waiting")))
        #expect(receipt.count == 1)
        let reader = ModelContext(container)
        let tasks = try reader.fetch(FetchDescriptor<TaskItem>())
        #expect(tasks.first { $0.id == child.id }?.tags.isEmpty == true)
        #expect(tasks.first { $0.id == parent.id }?.recurrenceRule == "FREQ=WEEKLY")
    }
}

extension TaskBatchEditorTests {
    @Test func partialDAVUploadRetriesOnlyThePendingTaskThenUndoCompensatesBoth() async throws {
        let container = try DAVSyncScenario.container()
        let writer = container.mainContext
        let host = "batch-" + UUID().uuidString.lowercased() + ".invalid"
        let accountID = try DAVSyncScenario.account(in: container, host: host)
        let account = try #require(try writer.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account
        writer.insert(list)
        let parent = TaskItem(uid: "parent", title: "Parent")
        let child = TaskItem(uid: "child", title: "Child")
        for task in [parent, child] {
            writer.insert(task)
            task.taskList = list
        }
        child.parentUID = parent.uid
        child.parentTask = parent
        try writer.save()
        SyncEngine.markCategoriesCaughtUp(listID: list.id)
        try DAVSyncScenario.seedRecentCheckpoint(for: list, in: container)
        let editor = TaskBatchEditor(context: writer)
        let receipt = try #require(try editor.apply(taskIDs: [parent.id, child.id], edit: .init(tagName: "waiting")))
        func sync(_ replies: [ScriptedDAVProtocol.Response]) async -> [ScriptedDAVProtocol.RecordedRequest] {
            let config = ScriptedDAVProtocol.install(host: host,
                responses: DAVSyncScenario.discovery(paths: ["/one/"]) + replies)
            let engine = SyncEngine(calDAVClient: CalDAVClient(configuration: config,
                retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
            _ = await engine.performFullSyncOutcome(accountID: accountID, serverBaseURL: "https://" + host,
                credentials: .init(username: "fixture", password: "fixture"), modelContainer: container,
                reconcileNotifications: false)
            return ScriptedDAVProtocol.requests(host: host).filter { $0.method == "PUT" }
        }
        let first = await sync([.init(status: 201, body: "", headers: ["ETag": "a"]),
                                .init(status: 503, body: "")])
        #expect(Set(first.map(\.path)) == ["/one/parent.ics", "/one/child.ics"])
        let pending = try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).filter(\.isDirty)
        let retryID = try #require(pending.count == 1 ? pending.first?.uid : nil)
        let second = await sync([.init(status: 201, body: "", headers: ["ETag": "b"])])
        #expect(second.map(\.path) == ["/one/\(retryID).ics"])
        try editor.undo(receipt)
        let compensation = await sync([.init(status: 204, body: "", headers: ["ETag": "c"]),
                                       .init(status: 204, body: "", headers: ["ETag": "d"])])
        #expect(Set(compensation.map(\.path)) == Set(first.map(\.path)))
        #expect(compensation.allSatisfy {
            $0.ifMatch != nil && !String(decoding: $0.body, as: UTF8.self).contains("CATEGORIES:waiting")
        })
    }
}

extension TaskBatchEditorTests {
    @Test func invalidDeadlineAndMixedPermissionsLeaveEveryTaskUnchanged() throws {
        let container = try DAVSyncScenario.container()
        let writer = ModelContext(container)
        let first = TaskItem(title: "Free time")
        let constrained = TaskItem(title: "Future start")
        let shared = TaskList(serverURL: "", name: "Shared", colorHex: "#FFFFFF")
        writer.insert(shared)
        writer.insert(first)
        writer.insert(constrained)
        constrained.taskList = shared
        constrained.startDate = .distantFuture
        try writer.save()
        let editor = TaskBatchEditor(context: writer)
        let ids = [first.id, constrained.id]
        #expect(throws: TaskBatchError.self) {
            try editor.apply(taskIDs: ids, edit: .init(dueDay: Date(), tagName: "waiting"))
        }
        shared.isReadOnly = true
        try writer.save()
        #expect(throws: TaskWriteEligibility.Refusal.readOnly) {
            try editor.apply(taskIDs: ids, edit: .init(tagName: "waiting"))
        }
        let reader = ModelContext(container)
        #expect(try reader.fetch(FetchDescriptor<TaskItem>()).allSatisfy { $0.tags.isEmpty && $0.dueDate == nil })
    }
}

extension TaskBatchEditorTests {
    @Test func dueEditAndUndoEachCommitOneReminderTicket() throws {
        let container = try DAVSyncScenario.container()
        let writer = container.mainContext
        let task = TaskItem(title: "Remember me")
        writer.insert(task)
        try writer.save()
        let editor = TaskBatchEditor(context: writer)
        let receipt = try #require(try editor.apply(taskIDs: [task.id], edit: .init(dueDay: Date())))
        let applied = try ReminderSchedulingJournal.capture(in: ModelContext(container))
        #expect(applied.count == 1)
        try editor.undo(receipt)
        let undone = try ReminderSchedulingJournal.capture(in: ModelContext(container))
        #expect(undone.count == 2 && applied.isSubset(of: undone))
    }
}

extension TaskBatchEditorTests {
    @Test func undoPreservesLaterStartThatWouldInvalidatePreviousDeadline() throws {
        let container = try DAVSyncScenario.container()
        let writer = ModelContext(container)
        let now = Date()
        let task = TaskItem(title: "Original due date")
        task.dueDate = now
        writer.insert(task)
        let sibling = TaskItem(title: "Unrelated sibling")
        writer.insert(sibling)
        try writer.save()
        let editor = TaskBatchEditor(context: writer)
        let future = try #require(Calendar.current.date(byAdding: .day, value: 5, to: now))
        let receipt = try #require(try editor.apply(taskIDs: [task.id, sibling.id], edit: .init(dueDay: future, tagName: "work")))
        let other = ModelContext(container)
        let stored = try TaskWriteEligibility(writingIn: other).task(.id(task.id))
        let later = try #require(Calendar.current.date(byAdding: .day, value: 2, to: now))
        stored.startDate = later
        try other.save()
        #expect(throws: TaskBatchError.self) { try editor.undo(receipt) }
        let read = ModelContext(container)
        let rows = try read.fetch(FetchDescriptor<TaskItem>())
        #expect(rows.allSatisfy { $0.tags.first?.name == "work" })
        #expect(rows.first { $0.id == task.id }?.startDate == later)
    }
}

extension TaskBatchEditorTests {
    @Test func presentedBatchCannotSilentlyShrinkOrChangeScope() throws {
        let snapshot = TaskBatchSelectionSnapshot(ids: ["first", "second"], scope: "smart:Today")
        #expect(throws: TaskBatchError.self) {
            try snapshot.validatedIDs(currentIDs: ["first"], currentScope: "smart:Today")
        }
        #expect(throws: TaskBatchError.self) {
            try snapshot.validatedIDs(currentIDs: ["first", "second"], currentScope: "list:other")
        }
        #expect(try Set(snapshot.validatedIDs(currentIDs: ["second", "first"], currentScope: "smart:Today")) == ["first", "second"])
    }
}
