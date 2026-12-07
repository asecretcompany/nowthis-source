import Foundation

/// The existing client provides transport completeness and canonical collection hrefs.
protocol SyncCollectionPullTransport: Sendable {
    func fetchTaskManifest(baseURL: String, calendarPath: String,
                           credentials: CalDAVClient.Credentials) async throws -> [CalDAVClient.RemoteResource]
    func fetchTaskBatch(baseURL: String, calendarPath: String, hrefs: [String],
                        credentials: CalDAVClient.Credentials) async throws -> [CalDAVClient.RemoteTask]
    func fetchSyncDelta(baseURL: String, calendarPath: String, syncToken: String,
                        credentials: CalDAVClient.Credentials) async throws -> CalDAVClient.SyncDeltaPage
}

extension CalDAVClient: SyncCollectionPullTransport {}

/// Network orchestration only. All persistence and history filtering belong to the caller.
actor SyncCollectionPuller {
    struct Scope: Sendable, Equatable {
        let accountID: String
        let listID: String
        /// The parent changes this identity when the eligible completed-history window changes.
        var historyScope: String? = nil
    }

    struct Checkpoint: Sendable, Equatable {
        let scope: Scope
        var token: String? = nil
        var ctag: String? = nil
        var lastIntegrity: Date? = nil
        var hasCompletedBaseline = false
    }

    struct Result: Sendable {
        let checkpoint: Checkpoint?
        let didPull: Bool
    }

    struct MemberRetry: Sendable {
        let status: Int?
        let isWaiting: Bool
        var isExhausted = false
        var reportResponseStatus: Int? = 207
    }

    struct Inventory: Sendable {
        var knownETags: [String: String]
        var accountedETags: [String: String] = [:]
        var invalidatedHrefs: Set<String> = []
        var heldETags: [String: String] = [:]
    }

    /// Each callback must return only after its changes are durable. It may throw
    /// on cancellation/save failure; imported href/ETags then allow a later resume.
    struct Callbacks: Sendable {
        var progress: (@Sendable (SyncProgress.Stage, Int, Int?) async -> Void)? = nil
        var deferSizeRetry: @Sendable (CalDAVClient.RemoteResource, Bool, Date?) async throws -> Void = { _, _, _ in }
        var readBackoffs: @Sendable ([CalDAVClient.RemoteResource]) async throws -> [String: MemberRetry] = { _ in [:] }
        var deferMemberRetry: @Sendable (CalDAVClient.RemoteResource, Int, Int?) async throws -> Void = { _, _, _ in }
        let manifestInventory: @Sendable () async throws -> Inventory
        let deltaInventory: @Sendable ([String]) async throws -> Inventory
        let applyBodies: @Sendable ([CalDAVClient.RemoteTask]) async throws -> Void
        let deleteExplicit: @Sendable ([String]) async throws -> Void
        let reconcileCompleteManifest: @Sendable ([CalDAVClient.RemoteResource], Set<String>) async throws -> Void
        let commitCheckpoint: @Sendable (Checkpoint) async throws -> Void
    }

    enum PullError: Error, Equatable {
        case sizeLimitedMember
        case localSizeLimitedMember
        case unavailableMember(status: Int, reportResponseStatus: Int?)
        case alreadyRunning
        case incompleteBatch
        case etagChanged(href: String)
        case invalidContinuation
    }

    private let transport: any SyncCollectionPullTransport
    private let now: @Sendable () -> Date
    private var isRunning = false
    private var deferredMemberError: PullError?
    private var deferredLocalSizeLimit = false
    private static let batchSize = 100
    private static let integrityInterval: TimeInterval = 600

    init(client: CalDAVClient, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = client
        self.now = now
    }

    init(transport: any SyncCollectionPullTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport
        self.now = now
    }

    /// Inventory callbacks provide durable matching state only for the selected branch.
    /// The parent supplies canonical hrefs and preserves dirty edits/history inside callbacks.
    /// `checkpointEligible = false` forces manifest accounting without persisting a cursor.
    /// `forceBodies` also forces a manifest, for a category/history catch-up pass.
    /// Concurrent calls on this coordinator are rejected to keep callbacks serial.
    @discardableResult
    func pull(baseURL: String, calendar: CalDAVClient.RemoteCalendar,
              credentials: CalDAVClient.Credentials, scope: Scope, checkpoint: Checkpoint?,
              checkpointEligible: Bool = true,
              forceIntegrity: Bool = false, forceBodies: Bool = false,
              callbacks: Callbacks) async throws -> Result {
        guard !isRunning else { throw PullError.alreadyRunning }
        isRunning = true
        deferredMemberError = nil
        deferredLocalSizeLimit = false
        defer { isRunning = false }
        try Task.checkCancellation()

        var cursor = checkpointEligible && checkpoint?.scope == scope
            ? checkpoint! : Checkpoint(scope: scope)
        let startedAt = now()
        let integrityDue = cursor.lastIntegrity.map {
            startedAt.timeIntervalSince($0) >= Self.integrityInterval || $0 > startedAt
        } ?? true
        let requiresManifest = forceIntegrity || forceBodies || integrityDue || !cursor.hasCompletedBaseline

        // Only advertised capability loss and valid-sync-token failure invalidate
        // a token. Ordinary 403, 401, malformed/limited responses propagate unchanged.
        if checkpointEligible && !calendar.supportsSyncCollection && cursor.token != nil {
            cursor.token = nil
            try await commit(cursor, callbacks: callbacks)
        }

        if checkpointEligible, cursor.hasCompletedBaseline, !requiresManifest,
           calendar.supportsSyncCollection, let token = cursor.token, !token.isEmpty {
            do {
                let checkpoint = try await pullDelta(baseURL: baseURL, calendar: calendar, credentials: credentials,
                    cursor: cursor, callbacks: callbacks)
                return Result(checkpoint: checkpoint, didPull: true)
            } catch CalDAVSyncError.invalidSyncToken {
                cursor.token = nil
                cursor.ctag = nil
                cursor.lastIntegrity = nil
                try await commit(cursor, callbacks: callbacks)
            }
        } else if checkpointEligible, !requiresManifest, !calendar.ctag.isEmpty,
                  cursor.ctag == calendar.ctag {
            return Result(checkpoint: cursor, didPull: false)
        }

        // Capture the discovery token BEFORE fetching the inventory. A token
        // discovered after the scan could skip concurrent changes absent from it.
        let baselineToken = calendar.supportsSyncCollection && !calendar.syncToken.isEmpty
            ? calendar.syncToken : nil
        try Task.checkCancellation()
        await callbacks.progress?(.inventory, 0, nil)
        let manifest: [CalDAVClient.RemoteResource]
        do {
            manifest = try await transport.fetchTaskManifest(baseURL: baseURL,
                calendarPath: calendar.href, credentials: credentials)
        } catch CalDAVError.invalidResponse {
            throw SyncFailure.TaskImportIssue(stage: .inventory, reason: .invalidDAVResponse)
        }
        try Task.checkCancellation()
        try validateResources(manifest)
        let inventory = try await callbacks.manifestInventory()
        try await applyResources(manifest, baseURL: baseURL, calendarPath: calendar.href,
            credentials: credentials, knownETags: inventory.knownETags, heldETags: inventory.heldETags, forceBodies: forceBodies, callbacks: callbacks)
        try Task.checkCancellation()
        await callbacks.progress?(.finishing, manifest.count, manifest.count)
        try await callbacks.reconcileCompleteManifest(manifest, Set(inventory.knownETags.keys))
        try Task.checkCancellation()

        guard checkpointEligible else { return Result(checkpoint: nil, didPull: true) }
        cursor = Checkpoint(scope: scope, token: baselineToken, ctag: calendar.ctag,
            lastIntegrity: startedAt, hasCompletedBaseline: true)
        try await commit(cursor, callbacks: callbacks)
        return Result(checkpoint: cursor, didPull: true)
    }

    private func pullDelta(baseURL: String, calendar: CalDAVClient.RemoteCalendar,
                           credentials: CalDAVClient.Credentials, cursor initial: Checkpoint,
                           callbacks: Callbacks) async throws -> Checkpoint {
        var cursor = initial
        var previousPageETags: [String: String] = [:]
        var earlierDeletions: Set<String> = []
        var seenTokens: Set<String> = []
        while let token = cursor.token {
            try Task.checkCancellation()
            seenTokens.insert(token)
            let page: CalDAVClient.SyncDeltaPage
            do {
                page = try await transport.fetchSyncDelta(baseURL: baseURL, calendarPath: calendar.href,
                    syncToken: token, credentials: credentials)
            } catch CalDAVError.invalidResponse {
                throw SyncFailure.TaskImportIssue(stage: .inventory, reason: .invalidDAVResponse)
            }
            try Task.checkCancellation()
            guard !page.nextToken.isEmpty,
                  !page.hasMore || !seenTokens.contains(page.nextToken) else {
                throw PullError.invalidContinuation
            }
            try validateResources(page.resources)
            let deleted = Set(page.deletedHrefs)
            guard deleted.count == page.deletedHrefs.count, !deleted.contains(""),
                  deleted.isDisjoint(with: page.resources.map(\.href)) else {
                throw PullError.incompleteBatch
            }
            var known: [String: String] = [:]
            var held: [String: String] = [:]
            for start in stride(from: 0, to: page.resources.count, by: Self.batchSize) {
                try Task.checkCancellation()
                let batch = page.resources[start..<min(start + Self.batchSize, page.resources.count)]
                let inventory = try await callbacks.deltaInventory(batch.map(\.href))
                held.merge(inventory.heldETags) { _, new in new }
                for resource in batch {
                    let href = resource.href
                    guard !earlierDeletions.contains(href), !inventory.invalidatedHrefs.contains(href) else { continue }
                    if let previous = previousPageETags[href], inventory.accountedETags[href] == previous {
                        known[href] = previous
                    } else {
                        known[href] = inventory.knownETags[href]
                    }
                }
            }
            try await applyResources(page.resources, baseURL: baseURL, calendarPath: calendar.href,
                credentials: credentials, knownETags: known, heldETags: held, forceBodies: false, callbacks: callbacks)
            if !page.deletedHrefs.isEmpty {
                try Task.checkCancellation()
                try await callbacks.deleteExplicit(page.deletedHrefs)
                try Task.checkCancellation()
            }
            // A page may be replayed if its commit fails. The caller's operations
            // must be idempotent and their durable href/ETags remain authoritative.
            for resource in page.resources { previousPageETags[resource.href] = resource.etag }
            for href in page.deletedHrefs { previousPageETags.removeValue(forKey: href) }
            earlierDeletions.formUnion(deleted)
            earlierDeletions.subtract(page.resources.map(\.href))
            cursor.token = page.nextToken
            if !page.hasMore { cursor.ctag = calendar.ctag }
            try await commit(cursor, callbacks: callbacks)
            if !page.hasMore { return cursor }
        }
        throw PullError.invalidContinuation
    }

    private func validateResources(_ resources: [CalDAVClient.RemoteResource]) throws {
        var seen: Set<String> = []
        for resource in resources {
            guard !resource.href.isEmpty, !resource.etag.isEmpty,
                  seen.insert(resource.href).inserted else { throw PullError.incompleteBatch }
        }
    }

    private func applyResources(_ resources: [CalDAVClient.RemoteResource], baseURL: String,
                                calendarPath: String, credentials: CalDAVClient.Credentials,
                                knownETags: [String: String], heldETags: [String: String], forceBodies: Bool,
                                callbacks: Callbacks) async throws {
        // Inventory entries are small values. Keep only one body request/application
        // in flight; neither this layer nor the inventory claims a total byte cap.
        var deferred = false
        var completed = 0
        let total = resources.filter { heldETags[$0.href] != $0.etag && (forceBodies || knownETags[$0.href] != $0.etag) }.count
        await callbacks.progress?(.downloading, 0, total)
        for start in stride(from: 0, to: resources.count, by: Self.batchSize) {
            try Task.checkCancellation()
            let end = min(start + Self.batchSize, resources.count)
            let batch = Array(resources[start..<end])
            let memberRetries = try await callbacks.readBackoffs(batch)
            let candidates = batch.filter { resource in
                heldETags[resource.href] != resource.etag &&
                (forceBodies || knownETags[resource.href] != resource.etag || heldETags[resource.href] != nil || memberRetries[resource.href] != nil)
            }
            let eligible = candidates.filter { memberRetries[$0.href]?.isWaiting != true }
            for retry in memberRetries.values where retry.isWaiting {
                deferred = true
                if retry.isExhausted { SyncLog.current?.record(.automaticRetryLimit) }
                if let status = retry.status {
                    if status != 413 {
                        deferredMemberError = .unavailableMember(status: status, reportResponseStatus: retry.reportResponseStatus)
                    }
                    SyncLog.current?.record(.readDeferred(previousHTTP: status))
                } else {
                    deferredLocalSizeLimit = true
                    SyncLog.current?.record(.readDeferredLocalLimit)
                }
            }
            if !eligible.isEmpty {
                let complete = try await applyBatch(eligible, baseURL: baseURL, calendarPath: calendarPath,
                    credentials: credentials, callbacks: callbacks)
                if !complete { deferred = true }
            }
            completed += candidates.count
            if !candidates.isEmpty { await callbacks.progress?(.downloading, completed, max(total, completed)) }
        }
        if let deferredMemberError { throw deferredMemberError }
        if deferredLocalSizeLimit { throw PullError.localSizeLimitedMember }
        if deferred { throw PullError.sizeLimitedMember }
    }

    /// False means an individual member was refused even after the scoped GET.
    /// Its siblings can still be applied before the caller withholds the cursor.
    private func applyBatch(_ resources: [CalDAVClient.RemoteResource], baseURL: String,
                            calendarPath: String, credentials: CalDAVClient.Credentials,
                            callbacks: Callbacks) async throws -> Bool {
        try Task.checkCancellation()
        let bodies: [CalDAVClient.RemoteTask]
        do {
            bodies = try await transport.fetchTaskBatch(baseURL: baseURL, calendarPath: calendarPath,
                hrefs: resources.map(\.href), credentials: credentials)
        } catch let partial as DAVPartialTaskBatch {
            try Task.checkCancellation()
            let expected = Dictionary(uniqueKeysWithValues: resources.map { ($0.href, $0) })
            var seen: Set<String> = []
            for body in partial.bodies {
                guard let resource = expected[body.href], seen.insert(body.href).inserted,
                      !body.icsData.isEmpty else { throw PullError.incompleteBatch }
                guard body.etag == resource.etag else { throw PullError.etagChanged(href: body.href) }
            }
            for (href, status) in partial.failed {
                guard expected[href] != nil, seen.insert(href).inserted, [403, 404, 410].contains(status) else { throw PullError.incompleteBatch }
            }
            guard seen.count == resources.count else { throw PullError.incompleteBatch }
            for (href, status) in partial.failed {
                try await callbacks.deferMemberRetry(expected[href]!, status, partial.reportResponseStatus)
                deferredMemberError = .unavailableMember(status: status, reportResponseStatus: partial.reportResponseStatus)
            }
            try await callbacks.applyBodies(partial.bodies)
            try Task.checkCancellation()
            return false
        } catch CalDAVError.invalidResponse {
            throw SyncFailure.TaskImportIssue(stage: .download, reason: .invalidDAVResponse)
        } catch let error as RetryDeferredError where resources.count == 1 && error.httpStatusCode == 413 && error.receivedResponse {
            try await callbacks.deferSizeRetry(resources[0], false, error.deadline)
            throw error
        } catch {
            try Task.checkCancellation()
            if resources.count == 1 {
                let localLimit = error is DAVResponseLimitError
                let serverLimit: Bool
                if case CalDAVError.serverError(statusCode: 413) = error { serverLimit = true }
                else { serverLimit = false }
                if localLimit || serverLimit {
                    try await callbacks.deferSizeRetry(resources[0], localLimit, nil)
                    deferredLocalSizeLimit = deferredLocalSizeLimit || localLimit
                    return false
                }
            }
            guard resources.count > 1, Self.isBatchLimit(error) else { throw error }
            let middle = resources.count / 2
            let firstComplete = try await applyBatch(Array(resources[..<middle]), baseURL: baseURL, calendarPath: calendarPath,
                credentials: credentials, callbacks: callbacks)
            let lastComplete = try await applyBatch(Array(resources[middle...]), baseURL: baseURL, calendarPath: calendarPath,
                credentials: credentials, callbacks: callbacks)
            return firstComplete && lastComplete
        }
        try Task.checkCancellation()
        let expected = Dictionary(uniqueKeysWithValues: resources.map { ($0.href, $0.etag) })
        var seen: Set<String> = []
        guard bodies.count == resources.count else { throw PullError.incompleteBatch }
        for body in bodies {
            guard let etag = expected[body.href], seen.insert(body.href).inserted,
                  !body.icsData.isEmpty else { throw PullError.incompleteBatch }
            // A race is not a complete scan, even if every href was returned.
            // Revalidate next run before any snapshot-absence reconciliation.
            guard body.etag == etag else { throw PullError.etagChanged(href: body.href) }
        }
        try await callbacks.applyBodies(bodies)
        try Task.checkCancellation()
        return true
    }

    private static func isBatchLimit(_ error: any Error) -> Bool {
        if error is DAVResponseLimitError { return true }
        if case let CalDAVError.serverError(status) = error { return status == 413 || status == 507 }
        if let error = error as? HTTPRetryError { return error.statusCode == 507 }
        return false
    }

    private func commit(_ cursor: Checkpoint, callbacks: Callbacks) async throws {
        try Task.checkCancellation()
        try await callbacks.commitCheckpoint(cursor)
        try Task.checkCancellation()
    }
}
