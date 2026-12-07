import Foundation
import SwiftData
import CryptoKit

/// Reuses the shipped SyncMetadata schema. Old path-only rows are deliberately not adopted:
/// a token is valid only for this account, list, server identity and history baseline.
enum SyncImportCheckpoint {
    static func identity(accountID: String, listID: String, baseURL: String, username: String, months: Int) -> String {
        accountPrefix(accountID) + hash(listID) + ":" + hash([baseURL, username, String(months)].map { "\($0.utf8.count):\($0)" }.joined())
    }

    static func holdIdentity(accountID: String, listID: String, baseURL: String, username: String) -> String {
        accountPrefix(accountID) + hash(listID) + ":hold-v1:" + hash([baseURL, username].map { "\($0.utf8.count):\($0)" }.joined())
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func accountPrefix(_ id: String) -> String { "collection-v1:" + hash(id) + ":" }
    static func removeAccount(_ accountID: String, in context: ModelContext) throws {
        let prefix = accountPrefix(accountID)
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id.starts(with: prefix) }))
        rows.forEach(context.delete)
    }
    static func removeList(accountID: String, listID: String, in context: ModelContext) throws {
        let prefix = accountPrefix(accountID) + hash(listID) + ":"
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id.starts(with: prefix) }))
        rows.forEach(context.delete)
    }
    static func pruneOtherScopes(accountID: String, listID: String, keeping id: String, container: ModelContainer) throws {
        let context = ModelContext(container); context.autosaveEnabled = false
        let prefix = accountPrefix(accountID) + hash(listID) + ":"
        let retained = id
        let holdPrefix = prefix + "hold-v1:"
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate {
            $0.id.starts(with: prefix) && !$0.id.starts(with: retained) && !$0.id.starts(with: holdPrefix)
        }))
        PerformanceTrace.record(.otherScopePrune, rows: rows.count)
        guard !rows.isEmpty else { return }
        // The caller already holds a critical section when running on a BGTask.
        let section = try BackgroundRunBudget.current == nil ? SyncStoreWriteAdmission.begin() : nil
        defer { section?.end() }
        rows.forEach(context.delete)
        try context.save()
    }

    static func hierarchyPending(id: String, in context: ModelContext) throws -> Bool {
        let key = id + ":hierarchy-pending"
        return try context.fetchCount(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id == key })) > 0
    }

    /// Written in the same transaction as raw parent UID changes, before resource receipts.
    static func markHierarchyPending(id: String, in context: ModelContext) throws {
        guard try !hierarchyPending(id: id, in: context) else { return }
        context.insert(SyncMetadata(id: id + ":hierarchy-pending", collectionPath: ""))
    }

    static func clearHierarchyPending(id: String, in context: ModelContext) throws {
        let key = id + ":hierarchy-pending"
        for row in try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id == key })) {
            context.delete(row)
        }
    }

    static func read(id: String, scope: SyncCollectionPuller.Scope, in context: ModelContext) throws -> SyncCollectionPuller.Checkpoint? {
        let key = id
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id == key }))
        PerformanceTrace.record(.checkpointRead, rows: rows.count, keys: 1)
        guard let metadata = rows.first else { return nil }
        return SyncCollectionPuller.Checkpoint(scope: scope, token: metadata.syncToken,
            ctag: metadata.lastCTag, lastIntegrity: metadata.lastFullSync,
            hasCompletedBaseline: metadata.lastFullSync != nil)
    }

    /// Durable resource receipts include bodies deliberately excluded by history policy.
    /// Receipt rows use the existing schema and a reserved scoped ID; they are never TaskItems.
    static func accountedETags(id: String, container: ModelContainer) throws -> [String: String] {
        let context = ModelContext(container)
        let prefix = id + ":resource:"
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id.starts(with: prefix) }))
        PerformanceTrace.record(.receiptInventory, rows: rows.count)
        return Dictionary(rows.compactMap { row in row.lastCTag.map { (row.collectionPath, $0) } }, uniquingKeysWith: { _, last in last })
    }

    static func accountedETags(id: String, hrefs: [String], in context: ModelContext) throws -> [String: String] {
        guard !hrefs.isEmpty else { return [:] }
        let hrefsByID = Dictionary(hrefs.map { (receiptID(scope: id, href: $0), $0) },
                                   uniquingKeysWith: { first, _ in first })
        let keys = Array(hrefsByID.keys)
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { keys.contains($0.id) }))
        PerformanceTrace.record(.matchingReceiptLookup, rows: rows.count, keys: keys.count)
        return Dictionary(rows.compactMap { row in
            guard let href = hrefsByID[row.id], row.collectionPath == href, let etag = row.lastCTag else { return nil }
            return (href, etag)
        }, uniquingKeysWith: { first, _ in first })
    }
    /// Keep the revision and reason in the same transaction as its write-blocking proof.
    /// A successful re-read removes the old hold, including when an earlier revision returns.
    static func updateHolds(_ resources: [ParsedRemoteTask], id: String, in context: ModelContext) throws {
        guard !resources.isEmpty else { return }
        let keys = resources.map { receiptID(scope: id, href: $0.href) }
        let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { keys.contains($0.id) }))
        let existing = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        for (resource, key) in zip(resources, keys) {
            guard let shape = resource.shape else { continue }
            guard shape == .malformed || shape == .unsupported else {
                if let row = existing[key] { context.delete(row) }
                continue
            }
            guard !resource.etag.isEmpty else { continue }
            let row = existing[key] ?? SyncMetadata(id: key, collectionPath: resource.href)
            let prior = row.lastCTag == resource.etag ? holdState(row.syncToken) : nil
            let failedReads = SyncResourceState.ReadBackoff.nextAttempt(after: prior?.failedReads ?? 0)
            if row.modelContext == nil { context.insert(row) }
            row.lastCTag = resource.etag
            row.syncToken = encodeHold(shape: shape, failedReads: failedReads)
            row.lastFullSync = Date()
        }
    }

    private static func encodeHold(shape: SyncResourceState.Shape, failedReads: Int) -> String {
        let classifier = shape == .unsupported ? "|series-v1" : ""
        return "\(shape.rawValue)|\(failedReads)\(classifier)"
    }

    private static func holdState(_ token: String?) -> (shape: SyncResourceState.Shape, failedReads: Int, needsReclassification: Bool)? {
        guard let token else { return nil }
        let parts = token.split(separator: "|", omittingEmptySubsequences: false)
        guard let rawShape = parts.first, let shape = SyncResourceState.Shape(rawValue: String(rawShape)),
              shape == .unsupported || shape == .malformed else { return nil }
        // Rows written before the retry budget store only the shape. Treat that
        // existing weak-ETag hold as its first failed body read.
        let count = parts.count > 1 ? Int(parts[1]) : nil
        // The first release that understands task series revisits older unsupported bodies.
        let needsReclassification = shape == .unsupported && parts.count < 3
        return (shape, max(1, count ?? 1), needsReclassification)
    }

    struct HeldResource {
        let etag: String
        let reason: SyncFailure.TaskImportIssue.Reason
        let observed: Date
        let failedReads: Int
        let needsReclassification: Bool

        var requiresIntegrityPull: Bool {
            needsReclassification || SyncResourceState.ReadBackoff.isUserRequested || etag.hasPrefix("W/")
        }
        var isCached: Bool {
            if needsReclassification || SyncResourceState.ReadBackoff.isUserRequested { return false }
            guard etag.hasPrefix("W/") else { return true }
            guard failedReads < SyncResourceState.ReadBackoff.maximumAttempts else { return true }
            let elapsed = Date().timeIntervalSince(observed)
            return elapsed >= 0 && elapsed < 600
        }
    }

    static func heldResources(id: String, hrefs: [String]? = nil, in context: ModelContext) throws -> [String: HeldResource] {
        let descriptor: FetchDescriptor<SyncMetadata>
        if let hrefs {
            guard !hrefs.isEmpty else { return [:] }
            let keys = hrefs.map { receiptID(scope: id, href: $0) }
            descriptor = FetchDescriptor(predicate: #Predicate { keys.contains($0.id) })
        } else {
            let prefix = id + ":resource:"
            descriptor = FetchDescriptor(predicate: #Predicate { $0.id.starts(with: prefix) })
        }
        return Dictionary(try context.fetch(descriptor).compactMap { row in
            guard let etag = row.lastCTag, let observed = row.lastFullSync,
                  let hold = holdState(row.syncToken) else { return nil }
            let shape = hold.shape
            let reason: SyncFailure.TaskImportIssue.Reason = shape == .malformed ? .heldMalformedResource : .heldUnsupportedResource
            return (row.collectionPath, HeldResource(etag: etag, reason: reason, observed: observed,
                failedReads: hold.failedReads, needsReclassification: hold.needsReclassification))
        }, uniquingKeysWith: { _, last in last })
    }

    static func markAccounted(_ resources: [CalDAVClient.RemoteTask], id: String, container: ModelContainer) throws {
        let context = ModelContext(container); context.autosaveEnabled = false
        try updateReceiptRows(
            resources,
            receiptID: { (resource: CalDAVClient.RemoteTask) -> String in
                receiptID(scope: id, href: resource.href)
            },
            fetchExisting: { (ids: [String]) throws -> [String: SyncMetadata] in
                let rows = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { ids.contains($0.id) }))
                PerformanceTrace.record(.receiptWriteLookup, rows: rows.count, keys: ids.count)
                return Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            },
            makeRow: { (resource: CalDAVClient.RemoteTask, key: String) -> SyncMetadata in
                let row = SyncMetadata(id: key, collectionPath: resource.href)
                context.insert(row)
                return row
            },
            updateRow: { (row: SyncMetadata, resource: CalDAVClient.RemoteTask) in row.lastCTag = resource.etag; row.syncToken = nil }
        )
        if context.hasChanges { try context.save() }
    }

    /// Applies receipt updates after looking up the IDs needed by one bounded resource batch.
    /// Keeping the fetch boundary injectable lets tests count actual batch lookups without
    /// adding instrumentation that is only used by tests.
    static func updateReceiptRows<Resource, Row>(
        _ resources: [Resource],
        receiptID: (Resource) -> String,
        fetchExisting: ([String]) throws -> [String: Row],
        makeRow: (Resource, String) -> Row,
        updateRow: (Row, Resource) -> Void
    ) throws {
        guard !resources.isEmpty else { return }
        let ids = Array(Set(resources.map(receiptID))).sorted()
        var rowsByID = try fetchExisting(ids)
        for resource in resources {
            let key = receiptID(resource)
            let row: Row
            if let existing = rowsByID[key] {
                row = existing
            } else {
                row = makeRow(resource, key)
                rowsByID[key] = row
            }
            updateRow(row, resource)
        }
    }

    static func removeAccounted(_ hrefs: [String], id: String, container: ModelContainer) throws {
        let context = ModelContext(container); context.autosaveEnabled = false
        for href in hrefs {
            let key = receiptID(scope: id, href: href)
            if let row = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id == key })).first { context.delete(row) }
        }
        if context.hasChanges { try context.save() }
    }
    private static func receiptID(scope: String, href: String) -> String {
        scope + ":resource:" + SHA256.hash(data: Data(href.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Invoked only after all associated model transactions have succeeded. If this save
    /// fails, the previous token remains the retry boundary and those changes can replay.
    static func commit(_ checkpoint: SyncCollectionPuller.Checkpoint, id: String, collectionPath: String,
                       container: ModelContainer) throws {
        let context = ModelContext(container); context.autosaveEnabled = false
        let key = id
        let metadata = try context.fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id == key })).first
            ?? SyncMetadata(id: id, collectionPath: collectionPath)
        if metadata.modelContext == nil { context.insert(metadata) }
        metadata.syncToken = checkpoint.token
        metadata.lastCTag = checkpoint.ctag
        metadata.lastFullSync = checkpoint.lastIntegrity
        try context.save()
        PerformanceTrace.record(.checkpointCommit, rows: 1, keys: 1)
    }
}
