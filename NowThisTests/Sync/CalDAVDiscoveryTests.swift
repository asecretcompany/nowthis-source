import Foundation
import Testing
@testable import NowThis

struct CalDAVDiscoveryTests {
    private let credentials = CalDAVClient.Credentials(username: "person@example.com", password: "secret")
    private func prop(_ href: String, _ content: String) -> String { DAVSyncScenario.prop(href, content) }
    private func multi(_ body: String) -> String { DAVSyncScenario.multistatus(body) }
    private func client(_ host: String, _ responses: [ScriptedDAVProtocol.Response]) -> CalDAVClient {
        CalDAVClient(configuration: ScriptedDAVProtocol.install(host: host, responses: responses), retryPolicy: .init(maxAttempts: 1, baseDelay: 0))
    }

    @Test func genericEndpointFindsAdvertisedPrincipalAndTaskCollections() async throws {
        let host = "generic-" + UUID().uuidString.lowercased() + ".invalid"
        let endpoint = "https://\(host):8443/dav%20prefix/"
        let home = "/dav%20prefix/calendars/a1b2/"
        let calendar = "<d:resourcetype><d:collection/><c:calendar/></d:resourcetype>"
        let read = "<d:current-user-privilege-set><d:privilege><d:read/></d:privilege></d:current-user-privilege-set>"
        let missing = """
            <d:response><d:href>trashbin/</d:href>
              <d:propstat><d:prop>\(calendar)\(read)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
              <d:propstat><d:prop><c:supported-calendar-component-set/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
            </d:response>
            """
        let dav = client(host, [
            .init(body: multi(prop("/dav%20prefix/", "<d:current-user-principal><d:href>principals/a1b2/</d:href></d:current-user-principal>"))),
            .init(body: multi(prop("/dav%20prefix/principals/a1b2/", "<c:calendar-home-set><d:href>../../calendars/a1b2/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop(home, "<d:resourcetype><d:collection/></d:resourcetype>") + missing
                + prop("events/", calendar + "<c:supported-calendar-component-set><c:comp name=\"VEVENT\"/></c:supported-calendar-component-set>")
                + prop("ordinary/", "<d:resourcetype><d:collection/></d:resourcetype>")))
        ])
        let result = try await CalDAVDiscovery(client: dav).discover(
            address: CalDAVServerAddress.parse(endpoint), credentials: credentials)
        #expect(result.identityURL.absoluteString == "https://\(host):8443/dav%20prefix/principals/a1b2/")
        #expect(result.calendars.live.map(\.href) == ["https://\(host):8443" + home + "trashbin/"])
        #expect(result.calendars.live.first?.isReadOnly == true)
        #expect(result.calendars.trashed.isEmpty)
        let requests = ScriptedDAVProtocol.requests(host: host)
        #expect(requests.map(\.url.absoluteString) ==
            [endpoint, "https://\(host):8443/dav%20prefix/principals/a1b2/", "https://\(host):8443" + home])
        #expect(requests.allSatisfy { !String(decoding: $0.body, as: UTF8.self).contains("nextcloud.com") })
    }

    @Test func genericDiscoveryResolvesRelativeLinksAgainstCanonicalHome() async throws {
        let host = "generic-relative-home-" + UUID().uuidString.lowercased() + ".invalid"
        let base = "https://" + host
        let dav = client(host, [
            .init(body: multi(prop("/dav/", "<c:calendar-home-set><d:href>/home</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("home/", "<d:resourcetype><d:collection/></d:resourcetype>") + prop("tasks/", """
                <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
                <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set>
                """)))
        ])
        let result = try await CalDAVDiscovery(client: dav).discover(
            address: CalDAVServerAddress.parse(base + "/dav/"), credentials: credentials)
        #expect(result.identityURL.absoluteString == base + "/home/")
        #expect(result.calendars.live.map(\.href) == [base + "/home/tasks/"])
    }

    @Test func directGenericCollectionVerifiesIdentityAndReadPrivileges() async throws {
        let host = "direct-" + UUID().uuidString.lowercased() + ".invalid"
        let target = "/dav%20prefix/owner/Inbox%2FOne"
        let dav = client(host, [.init(body: multi(prop(target + "/", """
            <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
            <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set>
            <d:current-user-privilege-set><d:privilege><d:read/></d:privilege></d:current-user-privilege-set>
            """)))])
        let result = try await CalDAVDiscovery(client: dav).discover(
            address: CalDAVServerAddress.parse("https://\(host)" + target), credentials: credentials)
        #expect(result.isDirectCollection)
        #expect(result.identityURL.absoluteString == "https://\(host)" + target + "/")
        #expect(result.calendars.live.map(\.href) == ["https://\(host)" + target + "/"])
        #expect(result.calendars.live.first?.isReadOnly == true)
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.url.absoluteString) == ["https://\(host)" + target])
    }

    @Test func directGenericCollectionKeepsAdvertisedPrincipalWithoutWideningScope() async throws {
        let host = "direct-principal-" + UUID().uuidString.lowercased() + ".invalid"
        let base = "https://" + host
        let target = "/home/shared/"
        let dav = client(host, [.init(body: multi(prop(target, """
            <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
            <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set>
            <d:current-user-privilege-set><d:privilege><d:read/></d:privilege></d:current-user-privilege-set>
            <d:current-user-principal><d:href>/principals/reader/</d:href></d:current-user-principal>
            <c:calendar-home-set><d:href>/other-home/</d:href></c:calendar-home-set>
            """)))])
        let result = try await CalDAVDiscovery(client: dav).discover(
            address: CalDAVServerAddress.parse(base + target), credentials: credentials)
        #expect(result.isDirectCollection)
        #expect(result.identityURL.absoluteString == base + "/principals/reader/")
        #expect(result.calendarHomeURL.absoluteString == base + target)
        #expect(result.calendars.live.map(\.href) == [base + target])
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.url.absoluteString) == [base + target])
    }

    @Test func genericEndpointTriesOnlySameOriginWellKnownAfter404() async throws {
        let host = "generic-well-known-" + UUID().uuidString.lowercased() + ".invalid"
        let dav = client(host, [
            .init(status: 404, body: ""),
            .init(body: multi(prop("/.well-known/caldav", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/home/", "<d:resourcetype><d:collection/></d:resourcetype>")))
        ])
        let result = try await CalDAVDiscovery(client: dav).discover(
            address: CalDAVServerAddress.parse("https://\(host):9443/prefix"), credentials: credentials)
        #expect(!result.isDirectCollection)
        #expect(result.identityURL.absoluteString == "https://\(host):9443/home/")
        #expect(result.calendars.live.isEmpty)
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.url.absoluteString) ==
            ["https://\(host):9443/prefix", "https://\(host):9443/.well-known/caldav", "https://\(host):9443/home/"])
    }

    @Test func genericWellKnownFollowsSameOriginRedirect() async throws {
        let host = "generic-redirect-" + UUID().uuidString.lowercased() + ".invalid"
        let base = "https://" + host
        let dav = client(host, [
            .init(status: 404, body: ""),
            .init(status: 301, body: "", headers: ["Location": base + "/dav/"],
                redirectURL: URL(string: base + "/dav/")),
            .init(body: multi(prop("/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/home/", "<d:resourcetype><d:collection/></d:resourcetype>")))
        ])
        let result = try await CalDAVDiscovery(client: dav).discover(
            address: CalDAVServerAddress.parse(base + "/"), credentials: credentials)
        #expect(result.calendarHomeURL.absoluteString == base + "/home/")
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.path) == ["/", "/.well-known/caldav", "/dav", "/home"])
    }

    @Test func genericDiscoveryNeverAuthorizesCrossOriginRedirect() async throws {
        let host = "generic-origin-" + UUID().uuidString.lowercased() + ".invalid"
        let other = "generic-other-" + UUID().uuidString.lowercased() + ".invalid"
        _ = ScriptedDAVProtocol.install(host: other, responses: [.init(body: "private")])
        let dav = client(host, [
            .init(status: 302, body: "", redirectURL: URL(string: "https://\(other)/dav/"))
        ])
        do {
            _ = try await CalDAVDiscovery(client: dav).discover(
                address: CalDAVServerAddress.parse("https://\(host)/dav/"), credentials: credentials)
            Issue.record("Expected cross-origin redirect rejection")
        } catch let failure as DAVDiscoveryFailure {
            #expect(failure.reason == .untrustedAddress)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
        #expect(ScriptedDAVProtocol.requests(host: other).isEmpty)
    }

    @Test(arguments: [401, 403])
    func genericDiscoveryStopsOnRejectedCredentials(_ status: Int) async throws {
        let host = "generic-denied-" + UUID().uuidString.lowercased() + ".invalid"
        let dav = client(host, [.init(status: status, body: "")])
        await #expect(throws: CalDAVError.self) {
            try await CalDAVDiscovery(client: dav).discover(
                address: CalDAVServerAddress.parse("https://\(host)/dav/"), credentials: credentials)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test func genericDiscoveryRejectsHTMLLogin() async throws {
        let host = "generic-html-" + UUID().uuidString.lowercased() + ".invalid"
        let dav = client(host, [.init(status: 200, body: "<html><body>Sign in</body></html>")])
        do {
            _ = try await CalDAVDiscovery(client: dav).discover(
                address: CalDAVServerAddress.parse("https://\(host)/dav/"), credentials: credentials)
            Issue.record("Accepted HTML as a DAV endpoint")
        } catch let failure as DAVDiscoveryFailure {
            #expect(failure.reason == .unsupportedResponse)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test(arguments: ["/home/other/", "/home/task%2Ffolder/", "/home/Tasks/"])
    func genericDirectDiscoveryRejectsDifferentCollection(_ returnedHref: String) async throws {
        let host = "generic-wrong-collection-" + UUID().uuidString.lowercased() + ".invalid"
        let dav = client(host, [.init(body: multi(prop(returnedHref, """
            <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
            <c:supported-calendar-component-set><c:comp name="VTODO"/></c:supported-calendar-component-set>
            <d:current-user-privilege-set><d:privilege><d:read/></d:privilege></d:current-user-privilege-set>
            """)))])
        await #expect(throws: DAVDiscoveryFailure.self) {
            try await CalDAVDiscovery(client: dav).discover(
                address: CalDAVServerAddress.parse("https://\(host)/home/tasks/"), credentials: credentials)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test(arguments: [("VEVENT", "read"), ("VTODO", "write")])
    func genericDirectDiscoveryRequiresTaskSupportAndReadAccess(component: String, privilege: String) async throws {
        let host = "generic-direct-ineligible-" + UUID().uuidString.lowercased() + ".invalid"
        let dav = client(host, [.init(body: multi(prop("/home/list/", """
            <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
            <c:supported-calendar-component-set><c:comp name="\(component)"/></c:supported-calendar-component-set>
            <d:current-user-privilege-set><d:privilege><d:\(privilege)/></d:privilege></d:current-user-privilege-set>
            """)))])
        await #expect(throws: (any Error).self) {
            try await CalDAVDiscovery(client: dav).discover(
                address: CalDAVServerAddress.parse("https://\(host)/home/list/"), credentials: credentials)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test(arguments: [
        "/home/tasks/",
        "/other/",
        "/home/"
    ])
    func genericDiscoveryRejectsIncompleteOrMalformedHome(_ returnedHref: String) async throws {
        let host = "generic-incomplete-" + UUID().uuidString.lowercased() + ".invalid"
        let dav = client(host, [
            .init(body: multi(prop("/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop(returnedHref, "<d:resourcetype/>")))
        ])
        do {
            _ = try await CalDAVDiscovery(client: dav).discover(
                address: CalDAVServerAddress.parse("https://\(host)/dav/"), credentials: credentials)
            Issue.record("Expected an incomplete listing to fail")
        } catch let failure as DAVDiscoveryFailure {
            #expect(failure.stage == .collections)
            #expect(failure.reason == .incompleteListing)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.depth) == ["0", "1"])
    }

    @Test func emailLoginUsesAdvertisedPrincipal() async throws {
        let host = "discovery-" + UUID().uuidString.lowercased() + ".invalid"
        let root = "/remote.php/dav/"
        let principal = "/principals/a1b2/"
        let home = "/calendars/a1b2/"
        let client = client(host, [
            .init(body: multi(prop(root, "<d:current-user-principal><d:href>\(principal)</d:href></d:current-user-principal>"))),
            .init(body: multi(prop(principal, "<c:calendar-home-set><d:href>\(home)</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop(home, "<d:resourcetype/>")))
        ])
        let address = try NextcloudServerAddress.parse("https://\(host)")
        let result = try await CalDAVDiscovery(client: client).discover(address: address, credentials: credentials)
        #expect(result.principalURL?.absoluteString == "https://\(host)\(principal)")
        #expect(result.calendarHomeURL.absoluteString == "https://\(host)\(home)")
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.path) == ["/remote.php/dav", "/principals/a1b2", "/calendars/a1b2"])
    }

    @Test func ignoresUnrelatedPrincipal() async throws {
        let host = "binding-" + UUID().uuidString.lowercased() + ".invalid"
        let body = multi(prop("/unrelated/", "<d:current-user-principal><d:href>/wrong/</d:href></d:current-user-principal>"))
        let client = client(host, [.init(body: body), .init(status: 404, body: ""), .init(status: 404, body: "")])
        let address = try NextcloudServerAddress.parse("https://\(host)")
        do { _ = try await CalDAVDiscovery(client: client).discover(address: address, credentials: credentials); Issue.record("Unexpected discovery success") } catch { }
        #expect(!ScriptedDAVProtocol.requests(host: host).map(\.path).contains("/wrong/"))
    }

    @Test func resourceLevelNotFoundTriesWellKnownDiscovery() async throws {
        let host = "multistatus-not-found-" + UUID().uuidString.lowercased() + ".invalid"
        let missing = """
            <d:response><d:href>/remote.php/dav/</d:href>
            <d:status>HTTP/1.1 404 Not Found</d:status></d:response>
            """
        let dav = client(host, [
            .init(body: multi(missing)),
            .init(body: multi(prop("/.well-known/caldav", "<d:current-user-principal><d:href>/user/</d:href></d:current-user-principal>"))),
            .init(body: multi(prop("/user/", "<c:calendar-home-set><d:href>/user/calendars/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/user/calendars/", "<d:resourcetype><d:collection/></d:resourcetype>")))
        ])
        let address = try NextcloudServerAddress.parse("https://\(host)")
        let result = try await CalDAVDiscovery(client: dav).discover(address: address, credentials: credentials)
        #expect(result.calendarHomeURL.absoluteString == "https://\(host)/user/calendars/")
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.path) == [
            "/remote.php/dav", "/.well-known/caldav", "/user", "/user/calendars"
        ])
    }

    @Test func directHomeWithEmptyListingIsAuthoritative() async throws {
        let host = "empty-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [
            .init(body: multi(prop("/remote.php/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/home/", "<d:resourcetype/>")))
        ])
        let result = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
        #expect(result.principalURL == nil)
        #expect(result.calendars.live.isEmpty)
    }

    @Test(arguments: [401, 403, 429, 500])
    func deniedPrincipalPropertyStopsTraversal(_ status: Int) async throws {
        let host = "denied-" + UUID().uuidString.lowercased() + ".invalid"
        let body = multi("<d:response><d:href>/remote.php/dav/</d:href><d:propstat><d:prop><d:current-user-principal/></d:prop><d:status>HTTP/1.1 \(status) Denied</d:status></d:propstat></d:response>")
        let client = client(host, [.init(body: body)])
        do { _ = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials); Issue.record("Unexpected discovery success") } catch { }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test func missingHomeResourceFailsClosed() async throws {
        let host = "incomplete-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [
            .init(body: multi(prop("/remote.php/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/home/tasks/", "<d:resourcetype><c:calendar/></d:resourcetype><c:supported-calendar-component-set><c:comp name=\"VTODO\"/></c:supported-calendar-component-set>")))
        ])
        do { _ = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials); Issue.record("Incomplete listing succeeded") } catch { }
    }

    private func runListing(_ listing: String, host: String) async throws -> CalDAVDiscoveryResult {
        let client = client(host, [
            .init(body: multi(prop("/remote.php/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(listing))
        ])
        return try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
    }

    @Test(arguments: ["/other-user/tasks/", "../outside/", "/home/nested/tasks/", "/home//tasks/", "/home/%2e%2e/"])
    func rejectsOutOfScopeCollection(_ href: String) async throws {
        let host = "scope-" + UUID().uuidString.lowercased() + ".invalid"
        let collection = prop(href, "<d:resourcetype><c:calendar/></d:resourcetype><c:supported-calendar-component-set><c:comp name=\"VTODO\"/></c:supported-calendar-component-set>")
        do { _ = try await runListing(prop("/home/", "<d:resourcetype/>") + collection, host: host); Issue.record("Out-of-scope collection accepted") } catch { }
    }

    @Test(arguments: ["current-user-privilege-set", "sync-token", "deleted-at"])
    func deniedOptionalPropertyFailsClosed(_ name: String) async throws {
        let host = "optional-" + UUID().uuidString.lowercased() + ".invalid"
        let prefix = name == "deleted-at" ? "nc" : "d"
        let denied = "<d:propstat><d:prop><\(prefix):\(name) xmlns:nc=\"http://nextcloud.com/ns\"/></d:prop><d:status>HTTP/1.1 403 Forbidden</d:status></d:propstat>"
        let home = "<d:response><d:href>/home/</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>\(denied)</d:response>"
        do { _ = try await runListing(home, host: host); Issue.record("Denied optional property accepted") } catch { }
    }

    @Test func optional404AllowsCollection() async throws {
        let host = "optional404-" + UUID().uuidString.lowercased() + ".invalid"
        let child = "<d:response><d:href>/home/tasks/</d:href><d:propstat><d:prop><d:resourcetype><c:calendar/></d:resourcetype><c:supported-calendar-component-set><c:comp name=\"VTODO\"/></c:supported-calendar-component-set></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat><d:propstat><d:prop><d:current-user-privilege-set/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
        let result = try await runListing(prop("/home/", "<d:resourcetype/>") + child, host: host)
        #expect(result.calendars.live.count == 1)
    }

    @Test func undefinedComponentSetAllowsTasksOnlyOnCalendarResources() async throws {
        let host = "default-components-" + UUID().uuidString.lowercased() + ".invalid"
        func withoutComponentSet(_ href: String, type: String) -> String {
            """
            <d:response><d:href>\(href)</d:href>
              <d:propstat><d:prop><d:resourcetype><d:collection/>\(type)</d:resourcetype></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat>
              <d:propstat><d:prop><c:supported-calendar-component-set/></d:prop>
                <d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
            </d:response>
            """
        }
        let events = prop("/home/events/", """
            <d:resourcetype><d:collection/><c:calendar/></d:resourcetype>
            <c:supported-calendar-component-set><c:comp name="VEVENT"/></c:supported-calendar-component-set>
            """)
        let listing = prop("/home/", "<d:resourcetype><d:collection/></d:resourcetype>")
            + withoutComponentSet("/home/mixed/", type: "<c:calendar/>")
            + withoutComponentSet("/home/files/", type: "") + events

        let result = try await runListing(listing, host: host)
        #expect(result.calendars.live.map(\.href) == ["https://\(host)/home/mixed/"])
    }

    @Test(arguments: ["", "<d:propstat><d:prop><c:supported-calendar-component-set/></d:prop><d:status>HTTP/1.1 403 Forbidden</d:status></d:propstat>"])
    func incompleteOrDeniedComponentEvidenceCannotAuthorizeAnEmptyListing(_ componentEvidence: String) async {
        let host = "uncertain-components-" + UUID().uuidString.lowercased() + ".invalid"
        let child = """
            <d:response><d:href>/home/tasks/</d:href>
              <d:propstat><d:prop><d:resourcetype><d:collection/><c:calendar/></d:resourcetype></d:prop>
                <d:status>HTTP/1.1 200 OK</d:status></d:propstat>
              \(componentEvidence)
            </d:response>
            """
        await #expect(throws: (any Error).self) {
            try await runListing(prop("/home/", "<d:resourcetype/>") + child, host: host)
        }
    }

    @Test func htmlStopsCandidateTraversal() async throws {
        let host = "html-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [.init(body: "<html>Not DAV</html>")])
        do { _ = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials); Issue.record("HTML accepted") } catch { }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test func boundedFallbackOrder() async throws {
        let host = "fallback-" + UUID().uuidString.lowercased() + ".invalid"
        let fallback = "/cloud/remote.php/dav/principals/users/person%40example.com/"
        let client = client(host, [
            .init(status: 404, body: ""), .init(status: 405, body: ""), .init(status: 404, body: ""),
            .init(body: multi(prop(fallback, "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/home/", "<d:resourcetype/>")))
        ])
        let address = try NextcloudServerAddress.parse("https://\(host)/cloud/remote.php/dav/principals/users/seed/")
        let result = try await CalDAVDiscovery(client: client).discover(address: address, credentials: credentials)
        #expect(result.calendarHomeURL.absoluteString == "https://\(host)/home/")
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.path) == ["/cloud/remote.php/dav/principals/users/seed", "/cloud/remote.php/dav", "/.well-known/caldav", "/cloud/remote.php/dav/principals/users/person@example.com", "/home"])
    }

    @Test func expiredOuterDeadlinePreventsRequests() async throws {
        let host = "expired-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [.init(body: "")])
        let address = try NextcloudServerAddress.parse("https://\(host)")
        do {
            _ = try await DAVDiscoveryContext.$deadline.withValue(ContinuousClock.now.advanced(by: .seconds(-1))) {
                try await CalDAVDiscovery(client: client).discover(address: address, credentials: credentials)
            }
            Issue.record("Expired deadline accepted")
        } catch { }
        #expect(ScriptedDAVProtocol.requests(host: host).isEmpty)
    }

    @Test func missingPropertiesAdvanceToNextCandidate() async throws {
        let host = "missing-properties-" + UUID().uuidString.lowercased() + ".invalid"
        let missing = "<d:response><d:href>/remote.php/dav/</d:href><d:propstat><d:prop><d:current-user-principal/><c:calendar-home-set/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
        let client = client(host, [
            .init(body: multi(missing)),
            .init(body: multi(prop("/.well-known/caldav", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/home/", "<d:resourcetype><d:collection/></d:resourcetype>")))
        ])
        let result = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
        #expect(result.calendarHomeURL.absoluteString == "https://\(host)/home/")
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.path) == ["/remote.php/dav", "/.well-known/caldav", "/home"])
    }

    @Test func homeRedirectSetsCreateCalendarDestination() async throws {
        let host = "redirect-home-" + UUID().uuidString.lowercased() + ".invalid"
        let effective = URL(string: "https://\(host)/dav/home/")!
        let client = client(host, [
            .init(body: multi(prop("/remote.php/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/dav/home/", "<d:resourcetype><d:collection/></d:resourcetype>")), responseURL: effective),
            .init(status: 201, body: "")
        ])
        let result = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
        _ = try await client.createCalendar(baseURL: "https://\(host)", calendarHomePath: result.calendarHomeURL.absoluteString, listID: "fixture", name: "New list", color: nil, credentials: credentials)
        let create = try #require(ScriptedDAVProtocol.requests(host: host).last)
        #expect(create.method == "MKCALENDAR")
        #expect(create.url.deletingLastPathComponent().path == "/dav/home")
        #expect(create.url.lastPathComponent.hasPrefix("nowthis-"))
    }

    @Test func homeWithoutSuccessfulResourceTypeIsIncomplete() async throws {
        let host = "empty-home-" + UUID().uuidString.lowercased() + ".invalid"
        let bare = "<d:response><d:href>/home/</d:href><d:propstat><d:prop><d:displayname>Home</d:displayname></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>"
        do { _ = try await runListing(bare, host: host); Issue.record("Incomplete home accepted") } catch { }
    }

    @Test func escapedSlashInHomePrefixRemainsOpaque() async throws {
        let host = "escaped-home-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [
            .init(body: multi(prop("/remote.php/dav/", "<c:calendar-home-set><d:href>/cloud/a%2Fb/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/cloud/a%2Fb/", "<d:resourcetype><d:collection/></d:resourcetype>") + prop("/cloud/a%2Fb/tasks/", "<d:resourcetype><c:calendar/></d:resourcetype><c:supported-calendar-component-set><c:comp name=\"VTODO\"/></c:supported-calendar-component-set>")))
        ])
        let result = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
        #expect(result.calendars.live.count == 1)
    }

    @Test func equivalentAuthorityBindsMetadataAndHome() async throws {
        let host = "authority-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [
            .init(body: multi(prop("https://\(host.uppercased()):443/remote.php/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("https://\(host.uppercased()):443/home/", "<d:resourcetype><d:collection/></d:resourcetype>")))
        ])
        let result = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
        #expect(result.calendars.live.isEmpty)
    }

    @Test func duplicateEquivalentAuthoritiesFailClosed() async throws {
        let host = "duplicate-authority-" + UUID().uuidString.lowercased() + ".invalid"
        let properties = "<d:resourcetype><c:calendar/></d:resourcetype><c:supported-calendar-component-set><c:comp name=\"VTODO\"/></c:supported-calendar-component-set>"
        let listing = prop("/home/", "<d:resourcetype><d:collection/></d:resourcetype>") + prop("/home/tasks/", properties) + prop("https://\(host.uppercased()):443/home/tasks/", properties)
        do { _ = try await runListing(listing, host: host); Issue.record("Duplicate aliases accepted") } catch { }
    }

    @Test func exhaustedPrincipalHomeLookupReportsHomePhase() async throws {
        let host = "home-phase-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [
            .init(body: multi(prop("/remote.php/dav/", "<d:current-user-principal><d:href>/principal/</d:href></d:current-user-principal>"))),
            .init(status: 404, body: ""), .init(status: 404, body: ""), .init(status: 404, body: "")
        ])
        do {
            _ = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
            Issue.record("Expected home discovery failure")
        } catch let error as DAVDiscoveryFailure {
            #expect(error.stage == .home)
            #expect(error.httpStatus == 404)
        }
    }

    @Test func foreignCollectionReportsCollectionPhase() async throws {
        let host = "foreign-collection-" + UUID().uuidString.lowercased() + ".invalid"
        let listing = prop("/home/", "<d:resourcetype><d:collection/></d:resourcetype>") + prop("https://other.invalid/tasks/", "<d:resourcetype/>")
        do { _ = try await runListing(listing, host: host); Issue.record("Expected foreign collection failure") }
        catch let error as DAVDiscoveryFailure { #expect(error.stage == .collections) }
    }

    @Test func foreignPrincipalReportsPrincipalPhase() async throws {
        let host = "foreign-principal-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [.init(body: multi(prop("/remote.php/dav/", "<d:current-user-principal><d:href>https://other.invalid/principal/</d:href></d:current-user-principal>")))])
        do {
            _ = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://\(host)"), credentials: credentials)
            Issue.record("Expected foreign principal failure")
        } catch let error as DAVDiscoveryFailure { #expect(error.stage == .principal) }
    }

    @Test func rejectsCrossOriginReference() {
        #expect(throws: (any Error).self) {
            try CalDAVDiscovery.resolveHref("//other.example/path", responseURL: URL(string: "https://example.com/dav/")!, allowedOrigin: URL(string: "https://example.com")!)
        }
    }
    @Test(arguments: [404, 405])
    func exhaustedDiscoveryKeepsHTTPStatus(_ status: Int) async throws {
        let host = "exhausted-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, Array(repeating: .init(status: status, body: ""), count: 3))
        do {
            _ = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://" + host), credentials: credentials)
            Issue.record("Expected discovery failure")
        } catch let error as DAVDiscoveryFailure {
            #expect(error.httpStatus == status)
            #expect(error.reason == (status == 405 ? .methodNotAllowed : .metadataMissing))
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 3)
    }

    @Test func missingCollectionHomeReportsItsPhase() async throws {
        let host = "home404-" + UUID().uuidString.lowercased() + ".invalid"
        let client = client(host, [
            .init(body: multi(prop("/remote.php/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(status: 404, body: "")])
        do {
            _ = try await CalDAVDiscovery(client: client).discover(address: NextcloudServerAddress.parse("https://" + host), credentials: credentials)
            Issue.record("Expected collection discovery failure")
        } catch let error as DAVDiscoveryFailure {
            #expect(error.httpStatus == 404)
            #expect(error.stage == .collections)
        }
    }

    @Test func discoveryPROPFINDUsesStreamingBodyLimit() async throws {
        let host = "cap-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: [.init(body: String(repeating: "x", count: 64))])
        let limited = CalDAVClient(configuration: config, retryPolicy: .init(maxAttempts: 1, baseDelay: 0), maxResponseBytes: 8)
        await #expect(throws: DAVResponseLimitError.self) {
            try await CalDAVDiscovery(client: limited).discover(address: NextcloudServerAddress.parse("https://" + host), credentials: credentials)
        }
    }

    @Test(arguments: [URLError.cannotFindHost, .dnsLookupFailed, .cannotConnectToHost])
    func connectionProbeRecoversFromVPNStartup(code: URLError.Code) async throws {
        let host = "vpn-start-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(body: "", errorCode: code),
            .init(body: multi(prop("/cloud/remote.php/dav/", "<c:calendar-home-set><d:href>/cloud/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/cloud/home/", "<d:resourcetype/>")))
        ])
        #expect(try await ServerURLValidator.testConnection(baseURL: "https://\(host):8443/cloud",
            username: "fixture", password: "secret", configuration: config))
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.url.absoluteString) ==
            ["https://\(host):8443/cloud/remote.php/dav/", "https://\(host):8443/cloud/remote.php/dav/", "https://\(host):8443/cloud/home/"])
    }

    @Test func connectionProbeBoundsPersistentDNSFailure() async throws {
        let host = "vpn-fail-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host,
            responses: Array(repeating: .init(body: "", errorCode: .dnsLookupFailed), count: 4))
        await #expect(throws: URLError.self) {
            try await ServerURLValidator.testConnection(baseURL: "https://\(host)",
                username: "fixture", password: "secret", configuration: config)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 3)
    }

    @Test(arguments: [URLError.serverCertificateUntrusted, .serverCertificateHasBadDate,
                      .secureConnectionFailed, .cancelled])
    func connectionProbeDoesNotRetryTrustOrCancellation(code: URLError.Code) async throws {
        let host = "vpn-no-retry-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host,
            responses: Array(repeating: .init(body: "", errorCode: code), count: 4))
        do {
            _ = try await ServerURLValidator.testConnection(baseURL: "https://\(host)",
                username: "fixture", password: "secret", configuration: config)
            Issue.record("Expected connection rejection")
        } catch is CancellationError { #expect(code == .cancelled) }
        catch let error as URLError { #expect(error.code == code) }
        catch { Issue.record("Unexpected error: \(error)") }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test func rejectedRedirectReportsAddressMismatch() async throws {
        let host = "vpn-redirect-" + UUID().uuidString.lowercased() + ".invalid"
        let target = "lan-" + UUID().uuidString.lowercased() + ".invalid"
        _ = ScriptedDAVProtocol.install(host: target, responses: [.init(body: "private")])
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(status: 302, body: "", redirectURL: URL(string: "https://\(target)/internal"))
        ])
        do {
            _ = try await ServerURLValidator.testConnection(baseURL: "https://\(host)",
                username: "fixture", password: "secret", configuration: config)
            Issue.record("Cross-origin redirect accepted")
        } catch let error as DAVDiscoveryFailure {
            #expect(error.reason == .untrustedAddress)
            #expect(error.httpStatus == 302)
            #expect(error.stage == .principal)
        } catch { Issue.record("Expected address guidance, received \(error)") }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
        #expect(ScriptedDAVProtocol.requests(host: target).isEmpty)
    }

    @Test(arguments: [401, 403])
    func connectionProbeDoesNotRetryRejectedCredentials(status: Int) async throws {
        let host = "vpn-auth-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host,
            responses: Array(repeating: .init(status: status, body: ""), count: 4))
        await #expect(throws: CalDAVError.self) {
            try await ServerURLValidator.testConnection(baseURL: "https://\(host)",
                username: "fixture", password: "secret", configuration: config)
        }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

    @Test func sameOriginRedirectStillDiscoversLists() async throws {
        let host = "vpn-safe-redirect-" + UUID().uuidString.lowercased() + ".invalid"
        let location = "https://\(host)/dav/"
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(status: 301, body: "", headers: ["Location": location], redirectURL: URL(string: location)),
            .init(body: multi(prop("/dav/", "<c:calendar-home-set><d:href>/home/</d:href></c:calendar-home-set>"))),
            .init(body: multi(prop("/home/", "<d:resourcetype/>")))
        ])
        #expect(try await ServerURLValidator.testConnection(baseURL: "https://\(host)",
            username: "fixture", password: "secret", configuration: config))
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.method) == ["PROPFIND", "PROPFIND", "PROPFIND"])
    }

    @Test func longRedirectChainStopsAtHopLimit() async throws {
        let host = "vpn-loop-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: (1...8).map {
            let location = "https://\(host)/hop/\($0)/"
            return .init(status: 302, body: "", headers: ["Location": location], redirectURL: URL(string: location))
        })
        do {
            _ = try await ServerURLValidator.testConnection(baseURL: "https://\(host)",
                username: "fixture", password: "secret", configuration: config)
            Issue.record("Redirect chain exceeded the hop limit")
        } catch let error as URLError {
            #expect(error.code == .httpTooManyRedirects)
        } catch { Issue.record("Expected redirect limit error, received \(error)") }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 6)
    }

    @Test func setupRetryAllowanceExhaustionHasDeadlineGuidance() async throws {
        let host = "vpn-deadline-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: [.init(body: "", errorCode: .dnsLookupFailed)])
        do {
            _ = try await DAVDiscoveryContext.$deadline.withValue(ContinuousClock.now.advanced(by: .milliseconds(100))) {
                try await ServerURLValidator.testConnection(baseURL: "https://\(host)",
                    username: "fixture", password: "secret", configuration: config)
            }
            Issue.record("Expected setup deadline failure")
        } catch let error as DAVDiscoveryFailure {
            #expect(error.reason == .deadlineExceeded)
            #expect(error.stage == .principal)
        } catch { Issue.record("Expected deadline guidance, received \(error)") }
        #expect(ScriptedDAVProtocol.requests(host: host).count == 1)
    }

}
