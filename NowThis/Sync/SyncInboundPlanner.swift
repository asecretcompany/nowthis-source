import Foundation
import SwiftData

/// Reads committed list state on its own executor and returns values for bounded commits.
/// The committer must recheck current state and pending edits before applying each action.
actor SyncInboundPlanner {
    struct ParentEdit: Sendable, Equatable {
        let taskID: String
        let uid: String
        let expectedRawParentUID: String?
        let expectedParentID: String?
        let parentID: String?
    }

    typealias ConfirmMissing = @Sendable ([String]) async throws -> Set<String>

    struct DeleteCandidate: Sendable, Equatable {
        let taskID: String
        let uid: String
        let expectedHref: String?
        let expectedListID: String
        let expectedETag: String?
    }

    private struct TaskValue: Sendable {
        let id: String
        let uid: String
        let rawParentUID: String?
        let parentID: String?
        let href: String?
        let etag: String?
        let isDirty: Bool
        let isLocalOnly: Bool
        let isDeletedLocally: Bool

        var canDelete: Bool {
            href?.isEmpty == false && !isDirty && !isDeletedLocally && !(isLocalOnly && etag == nil)
        }
    }

    private let container: ModelContainer
    private let listID: String

    init(container: ModelContainer, listID: String) {
        self.container = container
        self.listID = listID
    }

    /// Resolve retained server UIDs without changing models or saving the list.
    func parentEdits(includeDirty: Bool = false) async throws -> [ParentEdit] {
        let tasks = try values(for: .hierarchyScan).filter { !$0.isDeletedLocally }
        let byUID = Dictionary(tasks.map { ($0.uid, $0) }, uniquingKeysWith: { first, _ in first })
        let rawParents = Dictionary(tasks.map { ($0.uid, $0.rawParentUID) },
            uniquingKeysWith: { first, _ in first })
        let resolved = HierarchyResolver.resolvedParents(rawParents)
        return tasks.compactMap { task in
            guard includeDirty || !task.isDirty else { return nil }
            let parentID = resolved[task.uid].flatMap { byUID[$0]?.id }
            guard parentID != task.parentID else { return nil }
            return ParentEdit(taskID: task.id, uid: task.uid, expectedRawParentUID: task.rawParentUID,
                expectedParentID: task.parentID, parentID: parentID)
        }.sorted { $0.taskID < $1.taskID }
    }

    /// Snapshot absence is conservative; authenticated explicit hrefs can remove the final leaf.
    /// Every retained descendant protects its complete ancestor chain from cascade deletion.
    func deletionCandidates(manifest: [CalDAVClient.RemoteResource]?, explicitHrefs: [String]?,
                            protectedUIDs: Set<String>,
                            resourceScope: TaskPhotoOwnership.Scope? = nil,
                            confirmMissing: ConfirmMissing? = nil) async throws -> [DeleteCandidate] {
        let tombstones = Set(explicitHrefs ?? [])
        guard manifest?.isEmpty == false || !tombstones.isEmpty || (manifest != nil && confirmMissing != nil) else { return [] }
        let tasks = try values(for: .deletionScan)
        let manifestHrefs = Set((manifest ?? []).map(\.href))
        // Resource filenames are not UIDs, and a manifest may also contain VEVENT/VJOURNAL.
        let manifestUIDs = Set(tasks.lazy.filter { task in
            task.href.map { manifestHrefs.contains($0) } ?? false
        }.map(\.uid))
        // Exact matches establish snapshot evidence. Other rows can be retained
        // by canonical membership inside the same authenticated collection.
        let collection: DAVCollectionScope?
        if let resourceScope {
            collection = try DAVCollectionScope(baseURL: resourceScope.serverBaseURL,
                calendarPath: resourceScope.collectionPath)
        } else {
            collection = nil
        }
        let explicit: Set<String>
        if manifest != nil, manifestUIDs.isEmpty, let collection, let confirmMissing {
            let missing = try await verifyAbsentHrefs(tasks: tasks, manifest: manifestHrefs, collection: collection,
                protectedUIDs: protectedUIDs, confirmMissing: confirmMissing)
            explicit = tombstones.union(missing)
        } else {
            explicit = tombstones
        }
        // Preserve the existing UID policy, including duplicate UIDs at different hrefs.
        let explicitSurvivors = Set(tasks.lazy.filter { task in
            !explicit.contains(task.href ?? "")
        }.map(\.uid))
        var candidateIDs = Set<String>()
        var parentIDs: [String: String] = [:]
        for task in tasks {
            if let parentID = task.parentID { parentIDs[task.id] = parentID }
            // Older imported rows can retain isLocalOnly despite a confirmed server ETag.
            guard let href = task.href, task.canDelete,
                  !protectedUIDs.contains(task.uid) else { continue }
            // No matched task UIDs means no reliable evidence for snapshot absence.
            let absent = !manifestUIDs.isEmpty && !manifestUIDs.contains(task.uid)
            let tombstoned = explicit.contains(href) && !explicitSurvivors.contains(task.uid)
            if tombstoned {
                candidateIDs.insert(task.id)
            } else if absent {
                if let collection, let canonical = try? collection.href(href), manifestHrefs.contains(canonical) {
                    continue
                }
                candidateIDs.insert(task.id)
            }
        }

        // Seed every retained task, including server survivors, pending overlays and tasks
        // with no href. Each parent enters the frontier once, even for shared paths/cycles.
        var retainedIDs = Set(tasks.lazy.filter { !candidateIDs.contains($0.id) }.map(\.id))
        var frontier = Array(retainedIDs)
        while let id = frontier.popLast() {
            guard let parentID = parentIDs[id], retainedIDs.insert(parentID).inserted else { continue }
            frontier.append(parentID)
        }
        candidateIDs.subtract(retainedIDs)
        guard !candidateIDs.isEmpty else { return [] }

        let depths = Self.deletionDepths(parentIDs: parentIDs, taskIDs: tasks.map(\.id))
        return tasks.filter { candidateIDs.contains($0.id) }.sorted { first, second in
            let firstDepth = depths[first.id] ?? 0
            let secondDepth = depths[second.id] ?? 0
            return firstDepth == secondDepth ? first.id < second.id : firstDepth > secondDepth
        }.map { task in
            DeleteCandidate(taskID: task.id, uid: task.uid, expectedHref: task.href, expectedListID: listID, expectedETag: task.etag)
        }
    }

    /// Only a successful resource-level check can confirm an omission from a manifest
    /// without a local match. Return saved spellings for the usual UID and cascade checks.
    private func verifyAbsentHrefs(tasks: [TaskValue], manifest: Set<String>, collection: DAVCollectionScope,
        protectedUIDs: Set<String>, confirmMissing: ConfirmMissing) async throws -> Set<String> {
        var spellings: [String: Set<String>] = [:]
        for task in tasks where task.canDelete && !protectedUIDs.contains(task.uid) {
            guard let href = task.href, let canonical = try? collection.href(href),
                  !manifest.contains(canonical) else { continue }
            spellings[canonical, default: []].insert(href)
        }
        var confirmed = Set<String>()
        let hrefs = spellings.keys.sorted()
        for start in stride(from: 0, to: hrefs.count, by: 100) {
            try Task.checkCancellation()
            let batch = Array(hrefs[start..<min(start + 100, hrefs.count)])
            let missing = try await confirmMissing(batch)
            for href in batch where missing.contains(href) {
                confirmed.formUnion(spellings[href] ?? [])
            }
        }
        return confirmed
    }

    /// O(n) iterative depth calculation. Cycle members share depth zero; tails retain their
    /// relative depths. Sorting consumes these cached values rather than walking every chain.
    nonisolated static func deletionDepths(parentIDs: [String: String], taskIDs: [String]) -> [String: Int] {
        let ids = Set(taskIDs)
        var depths: [String: Int] = [:]
        // Completed nodes are checked in depths first, so their old positions need no reset.
        var positions: [String: Int] = [:]
        for start in taskIDs where depths[start] == nil {
            var path: [String] = []
            var current: String? = start
            var depth = -1
            while let id = current {
                if let known = depths[id] {
                    depth = known
                    break
                }
                if let cycleStart = positions[id] {
                    for member in path[cycleStart...] { depths[member] = 0 }
                    path.removeSubrange(cycleStart...)
                    depth = 0
                    break
                }
                positions[id] = path.count
                path.append(id)
                current = parentIDs[id].flatMap { ids.contains($0) ? $0 : nil }
            }
            for id in path.reversed() {
                depth += 1
                depths[id] = depth
            }
        }
        return depths
    }

    /// Context creation and model reads occur only on the planner's actor. A new context
    /// sees the latest committed state; no registered models survive into another call.
    private func values(for operation: PerformanceTrace.Operation) throws -> [TaskValue] {
        let section = try BackgroundRunBudget.current?.beginCriticalSection()
        defer { section?.end() }
        try Task.checkCancellation()
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let id = listID
        let predicate = #Predicate<TaskItem> { $0.taskList?.id == id }
        let rows = try context.fetch(FetchDescriptor(predicate: predicate))
        PerformanceTrace.record(operation, rows: rows.count)
        return rows.map { task in
            TaskValue(id: task.id, uid: task.uid, rawParentUID: task.parentUID,
                parentID: task.parentTask?.id, href: task.remoteHref, etag: task.etag, isDirty: task.isDirty,
                isLocalOnly: task.isLocalOnly, isDeletedLocally: task.isDeletedLocally)
        }
    }
}
