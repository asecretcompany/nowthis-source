import Foundation
import Testing
@testable import NowThis

@Suite("Injected CalDAV transport", .serialized)
struct CalDAVTransportTests {
    @Test("Task DELETE bypasses cached validators and keeps its explicit If-Match")
    func taskDeletionBypassesCachedValidators() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let configuration = ScriptedDAVProtocol.install(host: host, responses: [.init(status: 204, body: "")])
        let client = CalDAVClient(configuration: configuration)

        try await client.deleteTask(baseURL: "https://" + host, taskPath: "/tasks/item.ics", etag: "revision",
                                    credentials: .init(username: "fixture", password: "fixture"))

        let request = try #require(ScriptedDAVProtocol.requests(host: host).first)
        #expect(request.method == "DELETE")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.ifMatch == "\"revision\"")
        #expect(request.ifNoneMatch == nil)
    }

    @Test("A weak task validator cannot authorize a conditional write or deletion")
    func weakTaskValidator() async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let configuration = ScriptedDAVProtocol.install(host: host, responses: [
            .init(status: 204, body: ""), .init(status: 204, body: "")])
        let client = CalDAVClient(configuration: configuration)
        let base = "https://" + host
        let credentials = CalDAVClient.Credentials(username: "fixture", password: "fixture")
        // Older stores remove the quotes from the wire ETag W/"r1".
        await #expect(throws: (any Error).self) {
            try await client.putTask(baseURL: base, taskPath: "/tasks/item.ics", icsData: "calendar",
                                     etag: "W/r1", credentials: credentials)
        }
        await #expect(throws: (any Error).self) {
            try await client.deleteTask(baseURL: base, taskPath: "/tasks/item.ics",
                                        etag: "W/r1", credentials: credentials)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).isEmpty)
    }

    @Test("A strong tag with W/ inside its quotes retains the original conditional header")
    func strongTaskValidatorWithWeakLookingValue() async throws {
        let header = "\"W/r1\""
        let xml = DAVSyncScenario.multistatus(DAVSyncScenario.prop("/tasks/item.ics", "<d:getetag>&quot;W/r1&quot;</d:getetag>"))
        let host = UUID().uuidString.lowercased() + ".invalid"
        let configuration = ScriptedDAVProtocol.install(host: host, responses: [.init(body: xml), .init(status: 204, body: "")])
        let client = CalDAVClient(configuration: configuration)
        let base = "https://" + host
        let credentials = CalDAVClient.Credentials(username: "fixture", password: "fixture")
        let manifest = try await client.fetchTaskManifest(baseURL: base, calendarPath: "/tasks/", credentials: credentials)
        let item = try #require(manifest.first)
        try await client.deleteTask(baseURL: base, taskPath: item.href, etag: item.etag, credentials: credentials)
        #expect(ScriptedDAVProtocol.requests(host: host).last?.ifMatch == header)
    }

    @Test("A paused REPORT imports the released response using the configured session")
    func pausedReport() async throws {
        let host = "report-" + UUID().uuidString.lowercased() + ".invalid"
        let gate = ScriptedDAVProtocol.Gate()
        let xml = """
        <d:multistatus xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:response><d:href>/tasks/a.ics</d:href><d:propstat><d:prop>
        <d:getetag>etag-a</d:getetag><c:calendar-data>BEGIN:VCALENDAR
        BEGIN:VTODO
        UID:a
        SUMMARY:Launch the moon bakery
        END:VTODO
        END:VCALENDAR</c:calendar-data></d:prop><d:status>HTTP/1.1 200 OK</d:status>
        </d:propstat></d:response></d:multistatus>
        """
        let config = ScriptedDAVProtocol.install(host: host, responses: [.init(body: xml, gate: gate)])
        let client = CalDAVClient(configuration: config, retryPolicy: .init(maxAttempts: 1, baseDelay: 0))
        let request = Task {
            try await client.fetchAllTasks(baseURL: "https://" + host, calendarPath: "/tasks/",
                credentials: .init(username: "fixture", password: "fixture"))
        }
        for _ in 0..<100 where ScriptedDAVProtocol.requests(host: host).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let recorded = ScriptedDAVProtocol.requests(host: host)
        #expect(recorded.count == 1)
        #expect(recorded.first?.method == "REPORT")
        #expect(recorded.first?.path == "/tasks")
        #expect((recorded.first?.bodyBytes ?? 0) > 100)
        gate.release()
        let tasks = try await request.value
        #expect(tasks.map(\.href) == ["/tasks/a.ics"])
        #expect(tasks.first?.etag == "etag-a")
    }
    @Test("Nextcloud discovery preserves the deployment prefix, including its fallback", arguments: ["", "/cloud", "/cloud/"])
    func installationPath(prefix: String) async throws {
        let host = "prefix-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(body: DAVSyncScenario.multistatus("")), .init(body: DAVSyncScenario.multistatus(""))])
        let client = CalDAVClient(configuration: config, retryPolicy: .init(maxAttempts: 1, baseDelay: 0))
        let base = "https://" + host + prefix
        let credentials = CalDAVClient.Credentials(username: "fixture", password: "fixture")
        let principal = try await client.discoverPrincipal(baseURL: base, credentials: credentials)
        let home = try await client.discoverCalendarHome(baseURL: base, principalPath: principal, credentials: credentials)
        let cleanPrefix = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        #expect(ScriptedDAVProtocol.requests(host: host).first?.path == cleanPrefix + "/remote.php/dav/principals/users/fixture")
        #expect(home == cleanPrefix + "/remote.php/dav/calendars/fixture/")
    }

    @Test("Connection test does not report success when list discovery returns 404")
    func connectionRequiresListDiscovery() async throws {
        let host = "check-" + UUID().uuidString.lowercased() + ".invalid"
        let responses = DAVSyncScenario.discovery(paths: ["/tasks/"])
        let config = ScriptedDAVProtocol.install(host: host, responses: [responses[0], responses[1], .init(status: 404, body: "missing")])
        var succeeded = false
        do {
            succeeded = try await ServerURLValidator.testConnection(baseURL: "https://" + host,
                username: "fixture", password: "fixture", configuration: config)
        } catch {}
        #expect(!succeeded)
        #expect(ScriptedDAVProtocol.requests(host: host).count == 3)
    }

    @Test("Connection test accepts a reachable empty calendar home")
    func connectionWithNoLists() async throws {
        let host = "empty-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: DAVSyncScenario.discovery(paths: []))
        let succeeded = try await ServerURLValidator.testConnection(baseURL: "https://" + host,
            username: "fixture", password: "fixture", configuration: config)
        #expect(succeeded)
        #expect(ScriptedDAVProtocol.requests(host: host).count == 3)
    }

}
