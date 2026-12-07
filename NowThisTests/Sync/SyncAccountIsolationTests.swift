import Foundation
import SwiftData
import Testing
@testable import NowThis

@Suite("Sync request ownership", .serialized)
struct SyncAccountIsolationTests {
    @Test("Simultaneous manual starts share one run")
    @MainActor
    func simultaneousStarts() async throws {
        let container = try DAVSyncScenario.container()
        var reloads = 0
        let scheduler = SyncScheduler(onWidgetReload: { reloads += 1 })
        let first = Task { @MainActor in await scheduler.syncNow(modelContext: container.mainContext) }
        let second = Task { @MainActor in await scheduler.syncNow(modelContext: container.mainContext) }
        await first.value; await second.value
        #expect(reloads == 1)
        #expect(!scheduler.isSyncing)
    }

    @Test("A failed account does not prevent the next account from importing")
    @MainActor
    func failedAccountDoesNotBlockNext() async throws {
        let container = try DAVSyncScenario.container()
        let host1 = "failure-" + UUID().uuidString.lowercased() + ".invalid"
        let host2 = "success-" + UUID().uuidString.lowercased() + ".invalid"
        let first = ServerAccount(id: "a", displayName: "First", serverBaseURL: "https://" + host1, username: "fixture")
        let second = ServerAccount(id: "b", displayName: "Second", serverBaseURL: "https://" + host2, username: "fixture")
        container.mainContext.insert(first); container.mainContext.insert(second); try container.mainContext.save()
        let ordered = try container.mainContext.fetch(FetchDescriptor<ServerAccount>())
        ordered[0].serverBaseURL = "https://" + host1
        ordered[1].serverBaseURL = "https://" + host2
        try container.mainContext.save()
        let keychain = KeychainManager(service: "nowthis.performance-tests." + UUID().uuidString)
        try await keychain.save(password: "fixture", for: first.id)
        try await keychain.save(password: "fixture", for: second.id)
        let config = ScriptedDAVProtocol.install(host: host1, responses: [.init(status: 503, body: "unavailable")])
        _ = ScriptedDAVProtocol.install(host: host2, responses:
            DAVSyncScenario.discovery(paths: ["/one/"]) + [.init(body: DAVSyncScenario.manifest(count: 3)), .init(body: DAVSyncScenario.tasks(count: 3, startIndex: 0))])
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration: config,
            retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
        let scheduler = SyncScheduler(syncEngine: engine, keychainManager: keychain, onWidgetReload: {})
        await scheduler.syncNow(modelContext: container.mainContext)
        try await keychain.delete(for: first.id); try await keychain.delete(for: second.id)
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<TaskItem>()) == 3)
        #expect(scheduler.lastSyncDate == nil, "A partial run must not advance overall success")
        #expect(scheduler.lastSyncFailure?.category == .server)
    }
    @Test("The scheduler uses a CalDAV account's saved credential to upload tasks", arguments: [false, true])
    @MainActor
    func genericAccountUsesSavedCredentials(readOnly: Bool) async throws {
        let container = try DAVSyncScenario.container()
        let host = "generic-dav-" + UUID().uuidString.lowercased() + ".invalid"
        let origin = "https://" + host
        let account = ServerAccount(displayName: "Personal DAV", serverBaseURL: origin + "/dav/",
            username: "fixture", mode: .caldav)
        account.calDAVIdentityURL = origin + "/principal/"
        container.mainContext.insert(account)
        let list = TaskList(serverURL: origin + "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account
        container.mainContext.insert(list)
        let task = TaskItem(uid: "pending", title: "Write this task")
        task.taskList = list
        task.isDirty = true
        container.mainContext.insert(task)
        try container.mainContext.save()

        var discovery = DAVSyncScenario.discovery(paths: ["/one/"])
        discovery[0].body = discovery[0].body.replacingOccurrences(of: "/remote.php/dav/", with: "/dav/")
        if readOnly {
            discovery[2].body = discovery[2].body.replacingOccurrences(of: "<cs:getctag>c1</cs:getctag>", with:
                "<cs:getctag>c1</cs:getctag><d:current-user-privilege-set><d:privilege><d:read/></d:privilege></d:current-user-privilege-set>")
        }
        var responses = discovery + [.init(body: DAVSyncScenario.manifest(count: 0))]
        if !readOnly {
            responses.append(.init(status: 201, body: "", headers: ["ETag": "\"uploaded\""]))
        }
        let encodedAuth = Data("fixture:app-password".utf8).base64EncodedString()
        let configuration = ScriptedDAVProtocol.install(host: host, responses: responses,
            authorizationLabels: ["Basic " + encodedAuth: "expected"])
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration: configuration,
            retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
        let scheduler = SyncScheduler(syncEngine: engine,
            keychainManager: DAVSyncScenario.keychain(accountID: account.id, password: "app-password"),
            onWidgetReload: {})

        await scheduler.syncNow(modelContext: container.mainContext)

        let requests = ScriptedDAVProtocol.requests(host: host)
        #expect(requests.prefix(3).map(\.method) == ["PROPFIND", "PROPFIND", "PROPFIND"])
        #expect(requests.allSatisfy { $0.authorizationLabel == "expected" })
        let stored = try #require(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first)
        #expect(stored.taskList?.isReadOnly == readOnly)
        #expect(stored.isDirty == readOnly)
        #expect(requests.filter { $0.method == "PUT" }.count == (readOnly ? 0 : 1))
        #expect(requests.dropFirst(3).allSatisfy { $0.path == "/one" || $0.path.hasPrefix("/one/") })
    }

    @Test("Edits during a paused upload queue one follow-up run")
    @MainActor
    func editedDuringSyncQueuesDrain() async throws {
        let container = try DAVSyncScenario.container()
        let accountID = try DAVSyncScenario.account(in: container)
        let list = TaskList(serverURL: "/one/", name: "Tasks", colorHex: "#007AFF")
        list.account = try container.mainContext.fetch(FetchDescriptor<ServerAccount>()).first
        container.mainContext.insert(list)
        let local = TaskItem(uid: "local", title: "Before")
        local.taskList = list; local.isDirty = true
        container.mainContext.insert(local); try container.mainContext.save()
        let host = "queue-" + UUID().uuidString.lowercased() + ".invalid"
        let gate = ScriptedDAVProtocol.Gate()
        let responses = DAVSyncScenario.discovery(paths: ["/one/"])
            + [.init(body: DAVSyncScenario.manifest(count: 0)),
               .init(status: 201, body: "", headers: ["ETag": "pushed"], gate: gate)]
            + DAVSyncScenario.discovery(paths: ["/one/"]).map { response in
                // The first upload changes the server CTag, so the next pass pulls
                // the manifest before pushing the edit saved during that upload.
                var updated = response
                updated.body = updated.body.replacingOccurrences(of: "<cs:getctag>c1</cs:getctag>",
                    with: "<cs:getctag>c2</cs:getctag>")
                return updated
            }
            + [.init(body: DAVSyncScenario.manifest(count: 0)),
               .init(status: 204, body: "", headers: ["ETag": "newer-pushed"])]
        let engine = SyncEngine(calDAVClient: CalDAVClient(configuration:
            ScriptedDAVProtocol.install(host: host, responses: responses),
            retryPolicy: .init(maxAttempts: 1, baseDelay: 0)))
        let keychain = KeychainManager(service: "nowthis.performance-tests." + UUID().uuidString)
        try await keychain.save(password: "fixture", for: accountID)
        let account = try #require(try container.mainContext.fetch(FetchDescriptor<ServerAccount>()).first)
        account.serverBaseURL = "https://" + host; try container.mainContext.save()
        let clock = SchedulerDebounceClock()
        let followupEntered = ScriptedDAVProtocol.Gate()
        let followupResume = ScriptedDAVProtocol.Gate()
        var passes = 0
        let scheduler = SyncScheduler(syncEngine: engine, keychainManager: keychain,
            onWidgetReload: {}, onNotificationFlush: { _ in
                passes += 1
                if passes == 2 { followupEntered.release(); await followupResume.wait() }
            }, changeDebounceSleep: { try await clock.sleep(for: $0) })
        let run = Task { @MainActor in await scheduler.syncNow(modelContext: container.mainContext) }
        defer { run.cancel(); gate.release(); followupResume.release(); scheduler.cancelInflightSync() }
        for _ in 0..<500 where ScriptedDAVProtocol.requests(host: host).count < 5 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ScriptedDAVProtocol.requests(host: host).last?.method == "PUT")
        local.title = "After"; local.isDirty = true; try container.mainContext.save()
        scheduler.syncAfterChange(modelContext: container.mainContext)
        scheduler.syncAfterChange(modelContext: container.mainContext)
        gate.release(); await run.value
        #expect(!scheduler.isSyncing)
        #expect(ScriptedDAVProtocol.requests(host: host).filter { $0.method == "PUT" }.count == 1)
        await clock.waitForSleeps(1)
        clock.advance(by: .seconds(2))
        await followupEntered.wait()
        let release = Task { followupResume.release() }
        await scheduler.syncNow(modelContext: container.mainContext)
        await release.value
        try await keychain.delete(for: accountID)
        let requests = ScriptedDAVProtocol.requests(host: host)
        #expect(requests.filter { $0.method == "PROPFIND" }.count == 6)
        let uploads = requests.filter { $0.method == "PUT" }
        #expect(uploads.count == 2)
        #expect(uploads.last?.ifMatch == "\"pushed\"")
        #expect(String(decoding: uploads.last!.body, as: UTF8.self).contains("SUMMARY:After"))
        #expect(!scheduler.isSyncing)
        #expect(scheduler.lastSyncFailure == nil)
        let saved = try #require(try ModelContext(container).fetch(FetchDescriptor<TaskItem>()).first)
        #expect(!saved.isDirty)
        #expect(saved.etag == "newer-pushed")
    }

}
