import Synchronization
import UIKit

/// A foreground sync can lose execution time between a network response and its
/// store commit. Each synchronous write takes its own assertion on its owning
/// executor. Refresh tasks already have an OS assertion and use their run budget.
enum SyncStoreWriteAdmission {
    struct Operations: Sendable {
        typealias Expiration = @MainActor @Sendable () -> Void
        let begin: @Sendable (@escaping Expiration) -> UIBackgroundTaskIdentifier
        let end: @Sendable (UIBackgroundTaskIdentifier) -> Void

        @MainActor
        static func system() -> Self {
            let application = UIApplication.shared
            return Self(
                begin: { application.beginBackgroundTask(withName: "sync-store-write", expirationHandler: $0) },
                end: { application.endBackgroundTask($0) }
            )
        }
    }

    final class ForegroundRun: Sendable {
        private let closed = Mutex(false)
        private let assertions: Operations

        init(assertions: Operations) { self.assertions = assertions }

        func checkAdmission() throws {
            try Task.checkCancellation()
            if closed.withLock({ $0 }) { throw CancellationError() }
        }

        fileprivate func beginWrite() throws -> Section {
            try checkAdmission()
            let identifier = assertions.begin { [self] in closed.withLock { $0 = true } }
            guard identifier != .invalid else {
                closed.withLock { $0 = true }
                throw CancellationError()
            }
            do {
                // Expiration can race acquisition. Once admitted, the transaction
                // owns the assertion until its synchronous work has drained.
                try checkAdmission()
            } catch {
                assertions.end(identifier)
                throw error
            }
            return .foreground(identifier, assertions)
        }
    }

    enum Section {
        case background(BackgroundRunBudget.CriticalSection)
        case foreground(UIBackgroundTaskIdentifier, Operations)

        func end() {
            switch self {
            case .background(let section): section.end()
            case .foreground(let identifier, let operations): operations.end(identifier)
            }
        }
    }

    @TaskLocal static var foreground: ForegroundRun?

    static func begin() throws -> Section? {
        if let budget = BackgroundRunBudget.current { return try .background(budget.beginCriticalSection()) }
        return try foreground?.beginWrite()
    }

    static func protecting<Value>(isolation: isolated (any Actor)? = #isolation,
                                  _ write: () throws -> Value) throws -> Value {
        let section = try begin()
        defer { section?.end() }
        try Task.checkCancellation()
        return try write()
    }
}
