import Foundation
import SwiftData
import Testing
@testable import NowThis

@Suite("Upload acknowledgement races", .serialized)
@MainActor
struct SyncUploadRaceTests {
    @Test("A rejected write survives restart without retrying until the payload changes", arguments: [413, 415])
    func rejectedWriteRetry(status: Int) async throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        let host = UUID().uuidString.lowercased() + ".invalid"
        let accountID = try DAVSyncScenario.account(in: container, host: host)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account
        context.insert(list)
        let task = TaskItem(uid: "new-task", title: "First edit")
        task.isLocalOnly = true
        task.isDirty = true
        task.taskList = list
        context.insert(task)
        try context.save()
        SyncEngine.markCategoriesCaughtUp(listID: list.id)
        try DAVSyncScenario.seedRecentCheckpoint(for: list, in: container)
        let start = Date()
        func sync(putStatus: Int, after seconds: TimeInterval = 0) async throws -> [ScriptedDAVProtocol.RecordedRequest] {
            let date = start.addingTimeInterval(seconds)
            try DAVSyncScenario.seedRecentCheckpoint(for: list, in: container, at: date)
            let config = ScriptedDAVProtocol.install(host: host, responses: DAVSyncScenario.discovery(paths: ["/one/"])
                + [.init(status: putStatus, body: "", headers: ["ETag": "\"server\""])])
            let engine = SyncEngine(calDAVClient: CalDAVClient(configuration: config), now: { date })
            _ = await engine.performFullSyncOutcome(accountID: accountID, serverBaseURL: "https://" + host,
                credentials: .init(username: "fixture", password: "fixture"), modelContainer: container, reconcileNotifications: false)
            return ScriptedDAVProtocol.requests(host: host).filter { $0.method == "PUT" }
        }
        #expect(try await sync(putStatus: status).count == 1)
        #expect(try await sync(putStatus: status).isEmpty)
        #expect(try await sync(putStatus: status, after: 600).count == 1)
        #expect(try await sync(putStatus: status, after: 4_200).count == 1)
        #expect(try await sync(putStatus: status, after: 100_000).isEmpty)
        let explicitRetry = try await SyncResourceState.ReadBackoff.$isUserRequested.withValue(true) {
            try await sync(putStatus: status, after: 100_001)
        }
        #expect(explicitRetry.count == 1)
        #expect(try await sync(putStatus: status, after: 200_000).isEmpty)
        #expect(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first?.isDirty == true)
        task.title = "Corrected edit"
        try context.save()
        #expect(try await sync(putStatus: 201, after: 200_001).count == 1)
        #expect(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first?.isDirty == false)
    }

    @Test("A 413 Retry-After counts actual PUTs and survives a manual retry after relaunch")
    func retryAfterWriteBudget() async throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        let host = UUID().uuidString.lowercased() + ".invalid"
        _ = try DAVSyncScenario.account(in: container, host: host)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account; context.insert(list)
        let task = TaskItem(uid: "new-task", title: "Pending edit")
        task.isLocalOnly = true; task.isDirty = true; task.taskList = list; context.insert(task)
        try context.save()
        let scope = try #require(TaskPhotoOwnership.Scope(list: list))
        let start = Date(timeIntervalSince1970: 10_000)
        let snapshot = try SyncPushSnapshot(task: task, calendarPath: "/one/", stamp: start)
        func attempt(_ seconds: TimeInterval, manual: Bool = false, gate: Bool = false) async throws -> Int {
            let date = start.addingTimeInterval(seconds)
            let config = ScriptedDAVProtocol.install(host: host, responses: [.init(status: 413, body: "", headers: ["Retry-After": "120"])])
            let client = CalDAVClient(configuration: config, retryPolicy: .init(maxAttempts: 1, baseDelay: 0), now: { date })
            let admission = ServerRetryAdmission(accountID: account.id, checkDeadline: { _ in
                if gate { throw RetryDeferredError(deadline: date.addingTimeInterval(60), httpStatusCode: 413) }
            }, recordDeadline: { _, _ in })
            await SyncResourceState.ReadBackoff.$isUserRequested.withValue(manual) {
                await ServerRetryAdmission.$current.withValue(admission) {
                    do {
                        _ = try await SyncPushAcknowledgement.send(snapshot, with: client, baseURL: "https://" + host,
                            credentials: .init(username: "fixture", password: "fixture"), scope: scope, now: { date }, container: container)
                        Issue.record("Expected rejection")
                    } catch { }
                }
            }
            return ScriptedDAVProtocol.requests(host: host).filter { $0.method == "PUT" }.count
        }
        #expect(try await attempt(0) == 1)
        #expect(try await attempt(30, manual: true) == 0)
        #expect(try await attempt(600, gate: true) == 0)
        #expect(try await attempt(600) == 1)
        #expect(try await attempt(4_200) == 1)
        #expect(try await attempt(100_000) == 0)
    }

    @Test("Oversized mutation acknowledgement preserves pending state and conditional retry", arguments: [false, true])
    func oversizedAcknowledgement(deleting: Bool) async throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        let host = "oversize-ack-" + UUID().uuidString.lowercased() + ".invalid"
        let accountID = try DAVSyncScenario.account(in: container, host: host)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account; context.insert(list)
        SyncEngine.markCategoriesCaughtUp(listID: list.id)
        let local = TaskItem(uid: "fixture-0", title: "Pending edit")
        local.taskList = list; local.isDirty = true; local.isLocalOnly = false
        local.remoteHref = "/one/0.ics"; local.etag = "e0"
        local.isDeletedLocally = deleting; local.attachmentStateKnown = true
        context.insert(local)
        try VTODOOpaqueState.empty.store(taskID: local.id, in: context)
        try SyncResourceFixture.prove(local, in: context)
        try context.save()
        let config = ScriptedDAVProtocol.install(host: host,
            responses: DAVSyncScenario.discovery(paths: ["/one/"]) + [
                .init(body: DAVSyncScenario.manifest(count: 1)),
                .init(status: 200, body: String(repeating: "x", count: 4097),
                      headers: ["ETag": "committed-e1"])
            ])
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration: config,
            retryPolicy: .init(maxAttempts: 3, baseDelay: 0), maxResponseBytes: 4096))
        _ = await engine.performFullSyncOutcome(accountID: accountID,
            serverBaseURL: "https://" + host, credentials: .init(username: "fixture", password: "fixture"), modelContainer: container)
        let persisted = try #require(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first)
        #expect(persisted.isDirty)
        #expect(persisted.isDeletedLocally == deleting)
        #expect(persisted.etag == "e0", "An indeterminate reply cannot acknowledge server state")
        let mutations = ScriptedDAVProtocol.requests(host: host).filter { $0.method == "PUT" || $0.method == "DELETE" }
        #expect(mutations.count == 1, "Requests: \(ScriptedDAVProtocol.requests(host: host).map(\.method))")
        #expect(mutations.first?.ifMatch == "\"e0\"")
        if !deleting {
            // The next pull reports the original ETag, then the conditional write
            // discovers the server already committed. Reconciliation must retain
            // the local edit rather than blindly overwriting with no condition.
            _ = ScriptedDAVProtocol.install(host: host,
                responses: DAVSyncScenario.discovery(paths: ["/one/"]).map { response in
                    var changed = response
                    changed.body = changed.body.replacingOccurrences(of: "<cs:getctag>c1</cs:getctag>", with: "<cs:getctag>c2</cs:getctag>")
                    return changed
                } + [
                    .init(body: DAVSyncScenario.manifest(count: 1)),
                    .init(status: 412, body: "", headers: ["ETag": "committed-e1"]),
                    .init(status: 503, body: "reconciliation unavailable")
                ])
            _ = await engine.performFullSyncOutcome(accountID: accountID,
                serverBaseURL: "https://" + host, credentials: .init(username: "fixture", password: "fixture"), modelContainer: container)
            let retriedWrites = ScriptedDAVProtocol.requests(host: host).filter { $0.method == "PUT" }
            #expect(retriedWrites.count == 1)
            #expect(retriedWrites.first?.ifMatch == "\"e0\"")
            #expect(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first?.isDirty == true)
        }
        withExtendedLifetime(container) {}
    }

    @Test("A successful old upload keeps a newer saved or unsaved edit pending", arguments: [true, false])
    func newerEditSurvives(saveEdit: Bool) async throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        let host = "ack-" + UUID().uuidString.lowercased() + ".invalid"
        let accountID = try DAVSyncScenario.account(in: container, host: host)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account; context.insert(list)
        let local = TaskItem(uid: "local", title: "Before")
        local.taskList = list; local.isDirty = true
        context.insert(local); try context.save()
        let gate = ScriptedDAVProtocol.Gate()
        defer { gate.release() }
        let responses = DAVSyncScenario.discovery(paths: ["/one/"]) + [
            .init(body: DAVSyncScenario.manifest(count: 0)),
            .init(status: 201, body: "", headers: ["ETag": "accepted-before"], gate: gate)]
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration:
            ScriptedDAVProtocol.install(host: host, responses: responses),
            retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
        let run = Task { await engine.performFullSyncOutcome(accountID: accountID,
            serverBaseURL: "https://" + host, credentials: .init(username: "fixture", password: "fixture"), modelContainer: container) }
        for _ in 0..<500 where ScriptedDAVProtocol.requests(host: host).last?.method != "PUT" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ScriptedDAVProtocol.requests(host: host).last?.method == "PUT")
        #expect(String(decoding: ScriptedDAVProtocol.requests(host: host).last!.body, as: UTF8.self).contains("SUMMARY:Before"))
        local.title = "After"; local.isDirty = true; local.lastModifiedDate = Date()
        if saveEdit { try context.save() }
        gate.release(); _ = await run.value
        let refreshed = try #require(try context.fetch(FetchDescriptor<TaskItem>()).first)
        #expect(refreshed.title == "After")
        #expect(refreshed.isDirty, "An acknowledgement may only clear the exact bytes sent")
        if saveEdit {
            let persisted = try #require(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first)
            #expect(persisted.title == "After")
            #expect(persisted.isDirty)
        }
        withExtendedLifetime(container) {}
    }
    @Test("Moving or deleting during an accepted PUT never acknowledges the new destination", arguments: [true, false])
    func moveOrDeleteDuringUpload(move: Bool) async throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        let accountID = try DAVSyncScenario.account(in: container)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let source = TaskList(serverURL: "/one/", name: "Source", colorHex: "#007AFF")
        let destination = TaskList(serverURL: "/two/", name: "Destination", colorHex: "#007AFF")
        source.account = account; destination.account = account
        context.insert(source); context.insert(destination)
        let local = TaskItem(uid: "moving", title: "Rocket inspection")
        local.taskList = source; local.isDirty = true
        context.insert(local)
        let host = "move-ack-" + UUID().uuidString.lowercased() + ".invalid"
        account.serverBaseURL = "https://" + host; try context.save()
        let gate = ScriptedDAVProtocol.Gate(); defer { gate.release() }
        let responses = DAVSyncScenario.discovery(paths: ["/one/"]) + [
            .init(body: DAVSyncScenario.manifest(count: 0)),
            .init(status: 201, body: "", headers: ["ETag": "accepted"], gate: gate),
            .init(status: 204, body: "")]
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration:
            ScriptedDAVProtocol.install(host: host, responses: responses),
            retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
        let run = Task { await engine.performFullSyncOutcome(accountID: accountID,
            serverBaseURL: "https://" + host, credentials: .init(username: "fixture", password: "fixture"), modelContainer: container) }
        for _ in 0..<500 where ScriptedDAVProtocol.requests(host: host).last?.method != "PUT" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ScriptedDAVProtocol.requests(host: host).last?.method == "PUT")
        if move { local.taskList = destination; local.remoteHref = nil; local.etag = nil }
        else { local.isDeletedLocally = true }
        local.lastModifiedDate = Date(); local.isDirty = true; try context.save()
        gate.release(); _ = await run.value
        let live = try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).filter { !$0.isDeletedLocally }
        if move {
            #expect(live.count == 1)
            #expect(live.first?.taskList?.id == destination.id)
            #expect(live.first?.isDirty == true)
            #expect(live.first?.remoteHref == nil)
        } else { #expect(live.isEmpty) }
        #expect(ScriptedDAVProtocol.requests(host: host).contains { $0.method == "DELETE" }, "The accepted old copy must be queued for cleanup")
        withExtendedLifetime(container) {}
    }

    @Test("Cancelling a server-accepted PUT leaves the edit pending and a retry converges")
    func acceptedThenCancelledRetries() async throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        let host = "cancel-ack-" + UUID().uuidString.lowercased() + ".invalid"
        let accountID = try DAVSyncScenario.account(in: container, host: host)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account; context.insert(list)
        let local = TaskItem(uid: "retry", title: "Train moon pigeons")
        local.taskList = list; local.isDirty = true; context.insert(local); try context.save()
        let gate = ScriptedDAVProtocol.Gate(); defer { gate.release() }
        let config = ScriptedDAVProtocol.install(host: host, responses: DAVSyncScenario.discovery(paths: ["/one/"]) + [
            .init(body: DAVSyncScenario.manifest(count: 0)), .init(status: 201, body: "", gate: gate)])
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration: config, retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
        let run = Task { await engine.performFullSyncOutcome(accountID: accountID,
            serverBaseURL: "https://" + host, credentials: .init(username: "fixture", password: "fixture"), modelContainer: container) }
        for _ in 0..<500 where ScriptedDAVProtocol.requests(host: host).last?.method != "PUT" { try await Task.sleep(for: .milliseconds(10)) }
        run.cancel(); let cancelled = await run.value
        #expect(cancelled.status == .cancelled)
        #expect(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first?.isDirty == true)
        gate.release()
        _ = ScriptedDAVProtocol.install(host: host, responses: DAVSyncScenario.discovery(paths: ["/one/"]) + [
            .init(body: DAVSyncScenario.manifest(count: 0)), .init(status: 201, body: "", headers: ["ETag": "retry-accepted"])])
        let retried = await engine.performFullSyncOutcome(accountID: accountID,
            serverBaseURL: "https://" + host, credentials: .init(username: "fixture", password: "fixture"), modelContainer: container)
        #expect(retried.status == .completed)
        let saved = try ModelContext(container).fetch(FetchDescriptor<TaskItem>())
        #expect(saved.count == 1)
        #expect(saved.first?.isDirty == false)
        withExtendedLifetime(container) {}
    }

    @Test("Restoring a task while DELETE is suspended preserves the newer task")
    func undoDeleteDuringRequest() async throws {
        let container = try DAVSyncScenario.container(); let context = container.mainContext
        let host = "undo-delete-" + UUID().uuidString.lowercased() + ".invalid"
        let accountID = try DAVSyncScenario.account(in: container, host: host)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account; context.insert(list)
        let local = TaskItem(uid: "undo", title: "Before")
        local.taskList = list; local.remoteHref = "/one/undo.ics"; local.etag = "before"
        local.isLocalOnly = false; local.isDeletedLocally = true; local.attachmentStateKnown = true
        context.insert(local)
        try VTODOOpaqueState.empty.store(taskID: local.id, in: context)
        try SyncResourceFixture.prove(local, in: context)
        try context.save()
        let gate = ScriptedDAVProtocol.Gate(); defer { gate.release() }
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration: ScriptedDAVProtocol.install(host: host,
            responses: DAVSyncScenario.discovery(paths: ["/one/"]) + [
                .init(body: DAVSyncScenario.manifest(count: 0)), .init(status: 204, body: "", gate: gate)]),
            retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
        let run = Task { await engine.performFullSyncOutcome(accountID: accountID, serverBaseURL: "https://" + host,
            credentials: .init(username: "fixture", password: "fixture"), modelContainer: container) }
        for _ in 0..<500 where ScriptedDAVProtocol.requests(host: host).last?.method != "DELETE" {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ScriptedDAVProtocol.requests(host: host).last?.method == "DELETE")
        local.isDeletedLocally = false; local.title = "Restored newer edit"; local.isDirty = true
        try context.save(); gate.release(); _ = await run.value
        let saved = try ModelContext(container).fetch(FetchDescriptor<TaskItem>())
        #expect(saved.count == 1)
        #expect(saved.first?.title == "Restored newer edit")
        #expect(saved.first?.isDirty == true)
        withExtendedLifetime(container) {}
    }

}
