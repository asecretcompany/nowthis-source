import Foundation
import SwiftData
import Testing
@testable import NowThis

private struct ReceiptResourceFixture {
    let href: String
    let receiptID: String
    let etag: String
}

private final class ReceiptRowFixture {
    let id: String
    let href: String
    var etag: String

    init(id: String, href: String, etag: String) {
        self.id = id
        self.href = href
        self.etag = etag
    }
}

@Suite("Scoped durable sync checkpoints")
@MainActor
struct SyncImportCheckpointTests {
    @Test("Malformed holds survive history changes and remain account and server scoped")
    func malformedHoldSurvivesHistoryChange() throws {
        let container = try DAVSyncScenario.container()
        let hold = SyncImportCheckpoint.holdIdentity(accountID: "a", listID: "l", baseURL: "https://fixture.invalid", username: "u")
        let other = SyncImportCheckpoint.holdIdentity(accountID: "b", listID: "l", baseURL: "https://fixture.invalid", username: "u")
        let differentServer = SyncImportCheckpoint.holdIdentity(accountID: "a", listID: "l", baseURL: "https://other.invalid", username: "u")
        #expect(hold != other && hold != differentServer)
        let context = ModelContext(container)
        try SyncImportCheckpoint.updateHolds([ParsedRemoteTask(href: "/one/item.ics", etag: "e1", todo: nil, shape: .malformed)], id: hold, in: context)
        try context.save()
        let newHistory = SyncImportCheckpoint.identity(accountID: "a", listID: "l", baseURL: "https://fixture.invalid", username: "u", months: 3)
        try SyncImportCheckpoint.pruneOtherScopes(accountID: "a", listID: "l", keeping: newHistory, container: container)
        #expect(try SyncImportCheckpoint.heldResources(id: hold, in: ModelContext(container)).mapValues(\.etag) == ["/one/item.ics": "e1"])
        #expect(try SyncImportCheckpoint.heldResources(id: other, in: ModelContext(container)).isEmpty)
    }

    @Test("A manual retry makes a strong ETag hold eligible for another body read")
    func manualRetryBypassesStrongHoldCache() async throws {
        let container = try DAVSyncScenario.container()
        let holdID = SyncImportCheckpoint.holdIdentity(accountID: "a", listID: "l",
            baseURL: "https://fixture.invalid", username: "u")
        let context = ModelContext(container)
        try SyncImportCheckpoint.updateHolds([
            ParsedRemoteTask(href: "/one/item.ics", etag: "strong-e1", todo: nil, shape: .malformed)
        ], id: holdID, in: context)
        try context.save()
        let held = try #require(try SyncImportCheckpoint.heldResources(id: holdID, in: ModelContext(container))["/one/item.ics"])
        #expect(held.isCached)
        let manuallyEligible = SyncResourceState.ReadBackoff.$isUserRequested.withValue(true) {
            !held.isCached
        }
        #expect(manuallyEligible)
    }

    @Test("A changed revision bypasses an old read hold even when it matches a local receipt", arguments: [false, true])
    func changedReadHoldIsImmediatelyEligible(memberFailure: Bool) throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        _ = try DAVSyncScenario.account(in: container)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account
        context.insert(list)
        try context.save()
        let scope = try #require(TaskPhotoOwnership.Scope(list: list))
        let failed = CalDAVClient.RemoteResource(href: "/one/item.ics", etag: "e2")
        let restored = CalDAVClient.RemoteResource(href: failed.href, etag: "e1")
        let now = Date(timeIntervalSince1970: 1_000)
        if memberFailure {
            try SyncResourceState.recordUnavailable(failed, status: 404, in: scope, now: now, container: container)
        } else {
            try SyncResourceState.recordSizeLimit(failed, in: scope, now: now, container: container)
        }
        let retry = try #require(try SyncResourceState.readBackoffs([restored], in: scope, now: now, container: container)[restored.href])
        #expect(!retry.isWaiting)
        #expect(retry.status == (memberFailure ? 404 : 413))
    }

    @Test("A singleton transport refusal backs off by member and resets on a new ETag")
    func sizeLimitBackoff() throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        _ = try DAVSyncScenario.account(in: container)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account
        context.insert(list)
        try context.save()
        let scope = try #require(TaskPhotoOwnership.Scope(list: list))
        let old = CalDAVClient.RemoteResource(href: "/one/item.ics", etag: "a")
        let new = CalDAVClient.RemoteResource(href: old.href, etag: "b")
        let sibling = CalDAVClient.RemoteResource(href: "/one/other.ics", etag: old.etag)
        let epoch = Date(timeIntervalSince1970: 1000)
        for (attempt, wait) in [(0, 600), (600, 3600), (4200, 86400)] {
            let date = epoch.addingTimeInterval(Double(attempt))
            try SyncResourceState.recordSizeLimit(old, in: scope, now: date, container: container)
            let waiting = try SyncResourceState.readBackoffs([old, sibling], in: scope,
                now: date.addingTimeInterval(Double(wait - 1)), container: container)
            #expect(waiting[old.href]?.isWaiting == true && waiting[sibling.href] == nil)
            let expired = try SyncResourceState.readBackoffs([old], in: scope,
                now: date.addingTimeInterval(Double(wait)), container: container)
            #expect(expired[old.href]?.isWaiting == (attempt == 4200))
            let manual = try SyncResourceState.ReadBackoff.$isUserRequested.withValue(true) {
                try SyncResourceState.readBackoffs([old], in: scope, now: date, container: container)
            }
            #expect(manual[old.href]?.isWaiting == false)
            #expect(try SyncResourceState.readBackoffs([new], in: scope, now: date, container: container)[new.href]?.isWaiting == false)
        }
        let last = epoch.addingTimeInterval(4300)
        try SyncResourceState.recordSizeLimit(new, in: scope, now: last, container: container)
        #expect(try SyncResourceState.readBackoffs([new], in: scope,
            now: last.addingTimeInterval(600), container: container)[new.href]?.isWaiting == false)
        let proof = try #require(try SyncResourceState.read(scope: scope, href: new.href, in: ModelContext(container)))
        #expect(proof.shape == .sizeLimited)
        #expect(throws: SyncResourceState.Hold.self) { try proof.requireSupported() }
    }

    @Test("Local response limits persist without inventing an HTTP status")
    func localSizeLimitBackoff() throws {
        let container = try DAVSyncScenario.container()
        let context = container.mainContext
        _ = try DAVSyncScenario.account(in: container)
        let account = try #require(try context.fetch(FetchDescriptor<ServerAccount>()).first)
        let list = TaskList(serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        list.account = account
        context.insert(list)
        try context.save()
        let scope = try #require(TaskPhotoOwnership.Scope(list: list))
        let member = CalDAVClient.RemoteResource(href: "/one/item.ics", etag: "a")
        let now = Date(timeIntervalSince1970: 1_000)
        try SyncResourceState.recordSizeLimit(member, in: scope, now: now, container: container, localLimit: true)
        let retry = try #require(try SyncResourceState.readBackoffs([member], in: scope, now: now, container: container)[member.href])
        #expect(retry.status == nil)
        #expect(retry.isWaiting)
        let changed = CalDAVClient.RemoteResource(href: member.href, etag: "b")
        #expect(try SyncResourceState.readBackoffs([changed], in: scope, now: now, container: container)[member.href]?.isWaiting == false)
    }

    @Test("Scopes cannot share a path-only token and identity changes invalidate the baseline")
    func scopeIdentity() throws {
        let baseline = SyncImportCheckpoint.identity(accountID: "a", listID: "l", baseURL: "https://fixture.invalid", username: "u", months: 3)
        #expect(baseline != SyncImportCheckpoint.identity(accountID: "b", listID: "l", baseURL: "https://fixture.invalid", username: "u", months: 3))
        #expect(baseline != SyncImportCheckpoint.identity(accountID: "a", listID: "l", baseURL: "https://other.invalid", username: "u", months: 3))
        #expect(baseline != SyncImportCheckpoint.identity(accountID: "a", listID: "l", baseURL: "https://fixture.invalid", username: "u", months: 0))
        let container = try DAVSyncScenario.container()
        let legacy = SyncMetadata(collectionPath: "/one/"); legacy.syncToken = "legacy"
        container.mainContext.insert(legacy); try container.mainContext.save()
        let scope = SyncCollectionPuller.Scope(accountID: "a", listID: "l", historyScope: "3")
        #expect(try SyncImportCheckpoint.read(id: baseline, scope: scope, in: ModelContext(container)) == nil)
        let complete = SyncCollectionPuller.Checkpoint(scope: scope, token: "durable", ctag: "c1", lastIntegrity: Date(timeIntervalSince1970: 10), hasCompletedBaseline: true)
        try SyncImportCheckpoint.commit(complete, id: baseline, collectionPath: "/one/", container: container)
        #expect(try SyncImportCheckpoint.read(id: baseline, scope: scope, in: ModelContext(container)) == complete)
        #expect(try container.mainContext.fetch(FetchDescriptor<SyncMetadata>()).first { $0.id == legacy.id }?.syncToken == "legacy")
        withExtendedLifetime(container) {}
    }
    @Test("Body accounting survives a restart, including history excluded from the visible window")
    func accountedBodiesAreDurableAndScoped() throws {
        let container = try DAVSyncScenario.container()
        let body = CalDAVClient.RemoteTask(href: "/one/old.ics", etag: "e1", icsData: "BEGIN:VTODO\nUID:old\nSTATUS:COMPLETED\nCOMPLETED:20000101T120000Z\nEND:VTODO")
        try SyncImportCheckpoint.markAccounted([body], id: "scope-a", container: container)
        #expect(try SyncImportCheckpoint.accountedETags(id: "scope-a", container: container) == [body.href: body.etag])
        #expect(try SyncImportCheckpoint.accountedETags(id: "scope-b", container: container).isEmpty)
        #expect(try container.mainContext.fetchCount(FetchDescriptor<TaskItem>()) == 0)
        try SyncImportCheckpoint.removeAccounted([body.href], id: "scope-a", container: container)
        #expect(try SyncImportCheckpoint.accountedETags(id: "scope-a", container: container).isEmpty)
        withExtendedLifetime(container) {}
    }

    @Test("Replaying a duplicate href updates one durable receipt and keeps its original path")
    func duplicateHrefReplayUpdatesExistingReceipt() throws {
        let container = try DAVSyncScenario.container()
        let first = CalDAVClient.RemoteTask(href: "/one/replayed.ics", etag: "e1", icsData: "first")
        let replay = CalDAVClient.RemoteTask(href: "/one/replayed.ics", etag: "e2", icsData: "replay")
        let finalReplay = CalDAVClient.RemoteTask(href: "/one/replayed.ics", etag: "e3", icsData: "final")

        try SyncImportCheckpoint.markAccounted([first], id: "scope-replay", container: container)
        try SyncImportCheckpoint.markAccounted([replay, finalReplay], id: "scope-replay", container: container)

        let prefix = "scope-replay:resource:"
        let rows = try ModelContext(container).fetch(FetchDescriptor<SyncMetadata>(predicate: #Predicate { $0.id.starts(with: prefix) }))
        #expect(rows.count == 1)
        #expect(rows.first?.collectionPath == "/one/replayed.ics")
        #expect(rows.first?.lastCTag == "e3")
        #expect(try SyncImportCheckpoint.accountedETags(id: "scope-replay", container: container) == ["/one/replayed.ics": "e3"])
        withExtendedLifetime(container) {}
    }

    @Test("A bounded receipt batch prefetches distinct IDs once and reuses collision rows")
    func receiptBatchPrefetchesOnceAndPreservesReceiptIDCollisions() throws {
        let existing = ReceiptRowFixture(id: "receipt-existing", href: "/old.ics", etag: "old")
        let resources = [
            ReceiptResourceFixture(href: "/old.ics", receiptID: "receipt-existing", etag: "updated"),
            ReceiptResourceFixture(href: "/first.ics", receiptID: "receipt-collision", etag: "first"),
            ReceiptResourceFixture(href: "/second.ics", receiptID: "receipt-collision", etag: "last")
        ]
        var fetches: [[String]] = []
        var rows = [existing.id: existing]
        var inserted: [ReceiptRowFixture] = []

        try SyncImportCheckpoint.updateReceiptRows(
            resources,
            receiptID: \.receiptID,
            fetchExisting: { ids in
                fetches.append(ids)
                return rows.filter { ids.contains($0.key) }
            },
            makeRow: { resource, id in
                let row = ReceiptRowFixture(id: id, href: resource.href, etag: "")
                inserted.append(row)
                rows[id] = row
                return row
            },
            updateRow: { row, resource in row.etag = resource.etag }
        )
        try SyncImportCheckpoint.updateReceiptRows(
            [ReceiptResourceFixture](),
            receiptID: \.receiptID,
            fetchExisting: { ids in
                fetches.append(ids)
                return [:]
            },
            makeRow: { resource, id in ReceiptRowFixture(id: id, href: resource.href, etag: resource.etag) },
            updateRow: { row, resource in row.etag = resource.etag }
        )

        #expect(fetches == [["receipt-collision", "receipt-existing"]])
        #expect(existing.etag == "updated")
        #expect(inserted.count == 1)
        #expect(inserted.first?.href == "/first.ics")
        #expect(inserted.first?.etag == "last")
    }

    @Test("Changing history scope prunes old receipts and account removal clears only its metadata")
    func receiptsAreBoundedByActiveScopeAndAccount() throws {
        let container = try DAVSyncScenario.container()
        let three = SyncImportCheckpoint.identity(accountID: "a", listID: "l", baseURL: "https://fixture.invalid", username: "u", months: 3)
        let all = SyncImportCheckpoint.identity(accountID: "a", listID: "l", baseURL: "https://fixture.invalid", username: "u", months: 0)
        let other = SyncImportCheckpoint.identity(accountID: "b", listID: "l", baseURL: "https://fixture.invalid", username: "u", months: 0)
        let body = CalDAVClient.RemoteTask(href: "/one/old.ics", etag: "e", icsData: "fixture")
        for key in [three, all, other] { try SyncImportCheckpoint.markAccounted([body], id: key, container: container) }
        try SyncImportCheckpoint.pruneOtherScopes(accountID: "a", listID: "l", keeping: all, container: container)
        #expect(try SyncImportCheckpoint.accountedETags(id: three, container: container).isEmpty)
        #expect(try SyncImportCheckpoint.accountedETags(id: all, container: container).count == 1)
        let owner = ModelContext(container)
        try SyncImportCheckpoint.removeAccount("a", in: owner); try owner.save()
        #expect(try SyncImportCheckpoint.accountedETags(id: all, container: container).isEmpty)
        #expect(try SyncImportCheckpoint.accountedETags(id: other, container: container).count == 1)
        withExtendedLifetime(container) {}
    }

    @Test("A new writer repairs a durably pending hierarchy even with an existing baseline")
    func durableParentWorkSurvivesWriterReplacement() async throws {
        let container = try DAVSyncScenario.container(); let main = container.mainContext
        let list = TaskList(id: "list", serverURL: "/one/", name: "Fixture", colorHex: "#007AFF")
        main.insert(list); try main.save()
        let key = "collection-fixture"
        let scope = SyncCollectionPuller.Scope(accountID: "a", listID: list.id, historyScope: "0")
        try SyncImportCheckpoint.commit(.init(scope: scope, token: "old-token", ctag: "c1",
            lastIntegrity: Date(), hasCompletedBaseline: true), id: key, collectionPath: "/one/", container: container)
        let first = SyncInboundBatchWriter(container: container, listID: list.id, checkpointID: key)
        let child = ParsedRemoteTask(href: "/one/child.ics", etag: "c", todo: try ICalendarParser.parseSingleVTODO(from: "BEGIN:VTODO\nUID:child\nRELATED-TO:parent\nEND:VTODO"))
        let parent = ParsedRemoteTask(href: "/one/parent.ics", etag: "p", todo: try ICalendarParser.parseSingleVTODO(from: "BEGIN:VTODO\nUID:parent\nEND:VTODO"))
        _ = try first.apply([child, parent])
        #expect(try SyncImportCheckpoint.hierarchyPending(id: key, in: ModelContext(container)))
        let resumed = SyncInboundBatchWriter(container: container, listID: list.id, checkpointID: key)
        _ = try await resumed.resolveParents()
        let tasks = try ModelContext(container).fetch(FetchDescriptor<TaskItem>())
        #expect(tasks.first { $0.uid == "child" }?.parentTask?.uid == "parent")
        #expect(try !SyncImportCheckpoint.hierarchyPending(id: key, in: ModelContext(container)))
        #expect(try SyncImportCheckpoint.read(id: key, scope: scope, in: ModelContext(container))?.token == "old-token")
        withExtendedLifetime(container) {}
    }

}
