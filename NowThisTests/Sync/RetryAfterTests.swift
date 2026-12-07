import Foundation
import Synchronization
import Testing
@testable import NowThis

@Suite("Retry After deadlines")
struct RetryAfterTests {
    private let instant = Date(timeIntervalSince1970: 1_445_412_470)

    @Test("Retry After accepts seconds and HTTP dates without capping a server wait")
    func headerForms() {
        #expect(RetryPolicy.retryAfter("120", now: instant) == 120)
        #expect(RetryPolicy.retryAfter("Wed, 21 Oct 2015 07:28:00 GMT", now: instant) == 10)
        #expect(RetryPolicy.retryAfter("Wed, 21 Oct 2015 07:27:00 GMT", now: instant) == 0)
        #expect(RetryPolicy.retryAfter("-10", now: instant) == nil)
        #expect(RetryPolicy.retryAfter("NaN", now: instant) == nil)
        #expect(RetryPolicy.retryAfter("not a date", now: instant) == nil)
    }

    @Test("A server wait exceeding the run budget defers at the full deadline")
    func budgetDefers() async {
        let recorder = RetryAfterRecorder()
        do {
            _ = try await withRetry(policy: .init(maxAttempts: 3, baseDelay: 0), deadline: instant.addingTimeInterval(5), now: { instant }, sleep: { await recorder.record($0) }) { () -> String in
                await recorder.attempt()
                throw CalDAVError.rateLimited(retryAfter: 120)
            }
            Issue.record("Expected deferred retry")
        } catch let error as RetryDeferredError {
            #expect(error.deadline == instant.addingTimeInterval(120))
        } catch { Issue.record("Unexpected error: \(error)") }
        #expect(await recorder.attempts == 1)
        #expect(await recorder.sleeps.isEmpty)
    }

    @Test("The final transport attempt preserves the service unavailable deadline")
    func lastAttemptRetainsServiceUnavailableWait() async {
        let recorder = RetryAfterRecorder()
        do {
            _ = try await withRetry(policy: .init(maxAttempts: 2, baseDelay: 1), now: { instant },
                sleep: { await recorder.record($0) }) { () -> String in
                if await recorder.attempt() == 1 { throw CalDAVError.serverError(statusCode: 503) }
                throw HTTPRetryError(statusCode: 503, retryAfter: 1800)
            }
            Issue.record("Expected the final response's server deadline")
        } catch let error as RetryDeferredError {
            #expect(error.deadline == instant.addingTimeInterval(1800))
        } catch {
            Issue.record("Expected the final response's server deadline, received \(type(of: error))")
        }
        #expect(await recorder.attempts == 2)
        #expect(await recorder.sleeps == [1])
    }

    @Test("Server delays bypass jitter while client backoff can be jittered")
    func serverWaitNeverShortened() async throws {
        let recorder = RetryAfterRecorder()
        let value = try await withRetry(policy: .init(maxAttempts: 3, baseDelay: 2), now: { instant }, jitter: { $0 * 0.5 }, sleep: { await recorder.record($0) }) { () -> String in
            let attempt = await recorder.attempt()
            if attempt == 1 { throw CalDAVError.rateLimited(retryAfter: 120) }
            if attempt == 2 { throw CalDAVError.serverError(statusCode: 500) }
            return "done"
        }
        #expect(value == "done")
        #expect(await recorder.sleeps == [120, 2])
    }

    @Test("Transport date header uses injected clock and sleep", arguments: [429, 503])
    func transportDateHeader(code: Int) async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(status: code, body: "", headers: ["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"]),
            .init(body: "<d:multistatus xmlns:d=\"DAV:\"/>")
        ])
        let recorder = RetryAfterRecorder()
        let client = CalDAVClient(configuration: config, retryPolicy: .init(maxAttempts: 2, baseDelay: 0), now: { instant }, sleep: { await recorder.record($0) })
        let resources = try await client.fetchTaskManifest(baseURL: "https://" + host, calendarPath: "/tasks/", credentials: .init(username: "fixture", password: "fixture"))
        #expect(resources.isEmpty)
        #expect(await recorder.sleeps == [10])
    }
    @Test("A 413 Retry-After defers REPORT and PUT without fallback requests", arguments: ["singleton", "batch", "put"], ["120", "Wed, 21 Oct 2015 07:28:00 GMT"])
    func payloadTooLargeWithServerDelay(operation: String, header: String) async throws {
        let host = "private-413-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(status: 413, body: "private malformed response", headers: ["Retry-After": header]),
            .init(status: 200, body: "unexpected")
        ])
        let deferral = Mutex<RetryDeferredError?>(nil)
        let admission = ServerRetryAdmission(accountID: "fixture", checkDeadline: { _ in
            if let retained = deferral.withLock({ $0 }), retained.deadline > instant { throw retained }
        }, recordDeadline: { _, retained in deferral.withLock { $0 = retained } })
        let log = SyncLog()
        let client = CalDAVClient(configuration: config, now: { instant })
        let base = "https://" + host
        let credentials = CalDAVClient.Credentials(username: "private-user", password: "private-password")
        await SyncLog.$current.withValue(log) {
            await ServerRetryAdmission.$current.withValue(admission) {
                do {
                    if operation == "put" {
                        _ = try await client.putTask(baseURL: base, taskPath: "/tasks/private.ics", icsData: "private task", etag: nil, credentials: credentials)
                    } else {
                        let hrefs = operation == "singleton" ? ["/tasks/private.ics"] : ["/tasks/private.ics", "/tasks/other.ics"]
                        _ = try await client.fetchTaskBatch(baseURL: base, calendarPath: "/tasks/", hrefs: hrefs, credentials: credentials)
                    }
                    Issue.record("Expected a server deferral")
                } catch let error as RetryDeferredError {
                    #expect(error.deadline == instant.addingTimeInterval(header == "120" ? 120 : 10))
                    #expect(error.httpStatusCode == 413)
                } catch { Issue.record("Expected a server deferral, got \(type(of: error))") }
                await #expect(throws: RetryDeferredError.self) {
                    _ = try await client.fetchTask(baseURL: base, taskPath: "/tasks/private.ics", credentials: credentials)
                }
                await #expect(throws: RetryDeferredError.self) {
                    _ = try await client.putTask(baseURL: base, taskPath: "/tasks/private.ics", icsData: "private task", etag: nil, credentials: credentials)
                }
            }
        }
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.method) == [operation == "put" ? "PUT" : "REPORT"])
        let report = log.report()
        for secret in [host, "private.ics", "private task", "private-user", "private-password", "private malformed response"] {
            #expect(!report.contains(secret))
        }
    }

    @Test("Expired or invalid 413 Retry-After leaves singleton GET fallback available",
          arguments: ["0", "invalid", "Wed, 21 Oct 2015 07:27:00 GMT"])
    func expiredPayloadDelayAllowsFallback(header: String) async throws {
        let host = "expired-413-" + UUID().uuidString.lowercased() + ".invalid"
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(status: 413, body: "", headers: ["Retry-After": header]),
            .init(status: 200, body: "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n", headers: ["ETag": "fixture-etag"])
        ])
        let client = CalDAVClient(configuration: config, now: { instant })
        let tasks = try await client.fetchTaskBatch(baseURL: "https://" + host, calendarPath: "/tasks/",
            hrefs: ["/tasks/one.ics"], credentials: .init(username: "fixture", password: "fixture"))
        #expect(tasks.count == 1)
        #expect(ScriptedDAVProtocol.requests(host: host).map(\.method) == ["REPORT", "GET"])
    }

    @Test("All write operations respect service unavailable Retry After", arguments: ["put", "delete", "patch", "create"])
    func writeRetryAfter(operation: String) async throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        let accepted: ScriptedDAVProtocol.Response
        switch operation {
        case "create": accepted = .init(status: 201, body: "")
        case "patch":
            let properties = "<d:displayname/><x:calendar-color xmlns:x=\"http://apple.com/ns/ical/\"/>"
            accepted = .init(body: DAVSyncScenario.multistatus(DAVSyncScenario.prop("/tasks/", properties)))
        default: accepted = .init(status: 204, body: "")
        }
        let config = ScriptedDAVProtocol.install(host: host, responses: [
            .init(status: 503, body: "", headers: ["Retry-After": "60"]), accepted
        ])
        let recorder = RetryAfterRecorder()
        let client = CalDAVClient(configuration: config, retryPolicy: .init(maxAttempts: 2, baseDelay: 0), now: { instant }, sleep: { await recorder.record($0) })
        let credentials = CalDAVClient.Credentials(username: "fixture", password: "fixture")
        let base = "https://" + host
        switch operation {
        case "put": _ = try await client.putTask(baseURL: base, taskPath: "/tasks/a.ics", icsData: "BEGIN:VCALENDAR", etag: nil, credentials: credentials)
        case "delete": try await client.deleteTask(baseURL: base, taskPath: "/tasks/a.ics", etag: nil, credentials: credentials)
        case "patch": try await client.updateCalendarProperties(baseURL: base, calendarPath: "/tasks/", name: "Tasks", colorHex: "FF0000", credentials: credentials)
        default: _ = try await client.createCalendar(baseURL: base, calendarHomePath: "/home/", listID: "fixture", name: "Tasks", color: nil, credentials: credentials)
        }
        #expect(await recorder.sleeps == [60])
    }

}

private actor RetryAfterRecorder {
    private(set) var attempts = 0
    private(set) var sleeps: [TimeInterval] = []
    @discardableResult func attempt() -> Int { attempts += 1; return attempts }
    func record(_ delay: TimeInterval) { sleeps.append(delay) }
}
