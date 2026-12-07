import Foundation
import Synchronization

/// An in-memory trace scoped to one opted-in manual sync. Only typed diagnostic
/// events enter the buffer, so request URLs, raw errors and payloads stay out.
final class SyncLog: Sendable {
    @TaskLocal static var current: SyncLog?

    enum Method: String, Sendable {
        case propfind = "PROPFIND", report = "REPORT", proppatch = "PROPPATCH"
        case get = "GET", put = "PUT", delete = "DELETE", mkcalendar = "MKCALENDAR"
        case mkcol = "MKCOL", move = "MOVE", copy = "COPY", head = "HEAD", options = "OPTIONS"
    }

    enum Report: String, Sendable {
        case inventory = "calendar-query", download = "calendar-multiget", delta = "sync-collection"
    }

    enum DAVPrecondition: String, Sendable {
        case supportedCalendarData = "supported-calendar-data"
        case validCalendarData = "valid-calendar-data"
        case validCalendarObjectResource = "valid-calendar-object-resource"
        case supportedCalendarComponent = "supported-calendar-component"
        case noUIDConflict = "no-uid-conflict"
        case maxResourceSize = "max-resource-size"
        case minDateTime = "min-date-time"
        case maxDateTime = "max-date-time"
        case maxInstances = "max-instances"
        case maxAttendeesPerInstance = "max-attendees-per-instance"
        case needPrivileges = "need-privileges"
        case noConflictingLock = "no-conflicting-lock"
        case lockTokenSubmitted = "lock-token-submitted"
    }

    enum SabreError: String, Sendable {
        case unsupportedMediaType = "sabre-unsupported-media-type"
    }

    enum SabreValidation: String, Sendable {
        case dueStartValueTypeMismatch = "due-dtstart-value-type-mismatch"
    }

    struct SabreDetail: Sendable {
        let error: SabreError
        let validation: SabreValidation?
    }

    enum Result: String, Sendable {
        case completed, partial, cancelled
    }

    enum Event: Sendable {
        case started
        case account(Int)
        case phase(SyncProgress.Stage, completed: Int, total: Int?)
        case report(Report)
        case request(Method)
        case response(Method, status: Int)
        case readDeferred(previousHTTP: Int)
        case readDeferredLocalLimit
        case automaticRetryLimit
        case putDeferred(previousHTTP: Int)
        case unsupportedCalendarMediaType(precondition: DAVPrecondition?)
        case sabreRejection(SabreDetail)
        case bodyReceived(Method, bytes: Int)
        case requestFailed(Method, urlErrorCode: Int?)
        case multistatus(items: Int, itemStatuses: [Int: Int], propertyStatuses: [Int: Int])
        case retry(attempt: Int, wait: TimeInterval)
        case decoding(Int)
        case saving(Int)
        case saved(Int)
        case failure(SyncFailure.Category, reason: SyncFailure.DiagnosticReason?)
        case finished(Result)

        var message: String {
            switch self {
            case .started:
                "sync-start"
            case .account(let ordinal):
                "account-start index=\(ordinal)"
            case .phase(let stage, let completed, let total):
                "phase name=\(stage.rawValue) completed=\(completed)" + (total.map { " total=\($0)" } ?? "")
            case .report(let report):
                "report type=\(report.rawValue)"
            case .request(let method):
                "request method=\(method.rawValue)"
            case .response(let method, let status):
                "response method=\(method.rawValue) http=\(status)"
            case .readDeferred(let status):
                "read-deferred previous-http=\(status)"
            case .readDeferredLocalLimit:
                "read-deferred previous-local-response-limit"
            case .automaticRetryLimit:
                "automatic-retry-limit-reached"
            case .putDeferred(let status):
                "put-deferred previous-http=\(status)"
            case .unsupportedCalendarMediaType(let precondition):
                "put-rejected method=PUT http=415 request-content-type=text/calendar" + (precondition.map { " precondition=\($0.rawValue)" } ?? "")
            case .sabreRejection(let detail):
                "put-rejected server-error=\(detail.error.rawValue)" + (detail.validation.map { " validation=\($0.rawValue)" } ?? "")
            case .bodyReceived(let method, let bytes):
                "response-body method=\(method.rawValue) bytes=\(bytes)"
            case .requestFailed(let method, let code):
                "request-failed method=\(method.rawValue)" + (code.map { " url-error=\($0)" } ?? "")
            case .multistatus(let items, let itemStatuses, let propertyStatuses):
                "multistatus items=\(items)" + Self.statuses(itemStatuses, field: "item-http")
                    + Self.statuses(propertyStatuses, field: "property-http")
            case .retry(let attempt, let wait):
                "retry attempt=\(attempt) delay-seconds=\(wait)"
            case .decoding(let count):
                "decode-tasks count=\(count)"
            case .saving(let count):
                "save-tasks count=\(count)"
            case .saved(let count):
                "save-complete count=\(count)"
            case .failure(let category, let reason):
                "sync-error category=\(category.rawValue)" + (reason.map { " reason=\($0.code)" } ?? "")
            case .finished(let result):
                "sync-finish result=\(result.rawValue)"
            }
        }

        private static func statuses(_ counts: [Int: Int], field: String) -> String {
            guard !counts.isEmpty else { return "" }
            let values = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            return " \(field)=\(values.joined(separator: ","))"
        }
    }

    static func davPrecondition(from data: Data) -> DAVPrecondition? {
        DAVPreconditionParser.parse(data)
    }

    static func sabreDetail(from data: Data) -> SabreDetail? {
        SabreErrorParser.parse(data)
    }

    private struct State: Sendable {
        var isRecording = true
        var events: [(Date, Event)] = []
        var omitted = 0
    }

    private let state = Mutex(State())
    private let capacity: Int

    init(capacity: Int = 300) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func record(_ event: Event) {
        state.withLock { state in
            guard state.isRecording else { return }
            if state.events.count == capacity {
                state.events.removeFirst()
                state.omitted += 1
            }
            state.events.append((Date(), event))
        }
    }

    func discard() {
        state.withLock { state in
            state = State(isRecording: false)
        }
    }

    func report() -> String {
        let capture = state.withLock { $0 }
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var lines = ["NowThis sync log v1", "app=\(version) build=\(build)"]
        if capture.omitted > 0 { lines.append("earlier-events-omitted=\(capture.omitted)") }
        lines += capture.events.map { "\($0.0.formatted(format)) \($0.1.message)" }
        return lines.joined(separator: "\n")
    }
}

/// Extract only standardized direct children of DAV:error; never retain response text.
private final class DAVPreconditionParser: NSObject, XMLParserDelegate {
    private var depth = 0
    private var isErrorRoot = false
    private var found: SyncLog.DAVPrecondition?
    private var rejectedEntity = false

    static func parse(_ data: Data) -> SyncLog.DAVPrecondition? {
        guard data.count <= 16 * 1024 else { return nil }
        let delegate = DAVPreconditionParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.rejectedEntity else { return nil }
        return delegate.found
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        depth += 1
        if depth == 1 { isErrorRoot = namespaceURI == "DAV:" && elementName == "error" }
        guard depth == 2, isErrorRoot, found == nil,
              let candidate = SyncLog.DAVPrecondition(rawValue: elementName) else { return }
        switch candidate {
        case .needPrivileges, .noConflictingLock, .lockTokenSubmitted:
            if namespaceURI == "DAV:" { found = candidate }
        default:
            if namespaceURI == "urn:ietf:params:xml:ns:caldav" { found = candidate }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) { depth -= 1 }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        rejectedEntity = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
                publicID: String?, systemID: String?) {
        rejectedEntity = true
        parser.abortParsing()
    }
}

/// Compare only direct Sabre error fields to exact fixed values. Never emit their text.
private final class SabreErrorParser: NSObject, XMLParserDelegate {
    private var depth = 0
    private var isErrorRoot = false
    private var field: String?
    private var text = ""
    private var exception: String?
    private var message: String?
    private var invalid = false

    static func parse(_ data: Data) -> SyncLog.SabreDetail? {
        guard data.count <= 16 * 1024 else { return nil }
        let delegate = SabreErrorParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.invalid,
              delegate.exception == "Sabre\\DAV\\Exception\\UnsupportedMediaType" else { return nil }
        let mismatch = "Validation error in iCalendar: The value type (DATE or DATE-TIME) must be identical for DUE and DTSTART"
        return SyncLog.SabreDetail(error: .unsupportedMediaType,
            validation: delegate.message == mismatch ? .dueStartValueTypeMismatch : nil)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        depth += 1
        if depth == 1 { isErrorRoot = namespaceURI == "DAV:" && elementName == "error" }
        if depth > 2, field != nil { invalid = true }
        if depth == 2, isErrorRoot, namespaceURI == "http://sabredav.org/ns",
           elementName == "exception" || elementName == "message" {
            if (elementName == "exception" && exception != nil) || (elementName == "message" && message != nil) {
                invalid = true
            }
            field = elementName
            text = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if depth == 2, field != nil { text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        guard let value = String(data: data, encoding: .utf8) else { invalid = true; return }
        self.parser(parser, foundCharacters: value)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        if depth == 2, let field {
            if field == "exception" { exception = text } else { message = text }
            self.field = nil
            text = ""
        }
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        invalid = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String,
                publicID: String?, systemID: String?) {
        invalid = true
        parser.abortParsing()
    }
}
