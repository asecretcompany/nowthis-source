import Foundation
import SwiftData

/// The only writer for a series with detached occurrences. Ordinary task writes
/// continue to require single-task resource proof.
@MainActor
enum CalDAVSeriesEditor {
    /// Returns whether the accepted server edit has also reached the local projection.
    @discardableResult
    static func save(task: TaskItem, title: String, notes: String, expectedETag: String?,
                     in context: ModelContext, client: CalDAVClient = CalDAVClient(),
                     keychain: KeychainManager = KeychainManager()) async throws -> Bool {
        guard context === context.container.mainContext, task.modelContext === context, let list = task.taskList,
              let account = list.account, let scope = TaskPhotoOwnership.Scope(list: list),
              let href = task.remoteHref, let etag = expectedETag,
              CalendarStrongETag(storedTaskValue: etag) != nil else {
            throw SyncResourceState.Hold.needsRevalidation
        }
        let target = Target(taskID: task.id, taskPersistentID: task.persistentModelID, uid: task.uid,
            listPersistentID: list.persistentModelID, scope: scope, account: AccountCredentialScope(account),
            href: try SyncResourceState.canonical(href, scope: scope), etag: etag)
        let container = context.container
        let baseline = try target.requireCurrent(in: container)
        let validatedTitle = title == baseline.title ? baseline.title : try TaskTextValidation.title(title)
        if notes != baseline.notes { try TaskTextValidation.notes(notes) }
        let credentials: CalDAVClient.Credentials
        switch try await AccountManager.admitCredentials(accountID: scope.accountID, expected: target.account,
                                                        container: container, keychainManager: keychain) {
        case .available(let admitted): credentials = admitted.davCredentials
        case .missing: throw CalDAVError.unauthorized
        case .deferred: throw SyncResourceState.Hold.needsRevalidation
        }
        let validate: @Sendable () async throws -> Void = {
            _ = try await target.requireCurrent(in: container)
        }
        let current = try await fetch(client, target: target, credentials: credentials, validate: validate)
        guard current.etag.utf8.elementsEqual(etag.utf8),
              comparableBody(current.icsData) == comparableBody(baseline.body) else {
            throw CalDAVError.conflict(etag: nil)
        }
        guard let series = CalDAVTaskSeries.parse(current.icsData) else {
            throw SyncResourceState.Hold.needsRevalidation
        }
        let updated = series.editing(title: validatedTitle, notes: notes)
        if updated.utf8.elementsEqual(current.icsData.utf8) { return true }
        _ = try await client.putTask(baseURL: scope.serverBaseURL, taskPath: target.href,
            icsData: updated, etag: current.etag, credentials: credentials, validateAttempt: validate)

        // A successful PUT is authoritative. If a later GET or local save
        // fails, normal pull will reconcile it without resubmitting the edit.
        do {
            let confirmed = try await fetch(client, target: target, credentials: credentials, validate: validate)
            _ = try target.requireCurrent(in: container)
            guard confirmed.etag != target.etag,
                  comparableBody(confirmed.icsData) == comparableBody(updated) else {
                return false
            }
            let parsed = try SyncBodyValidation.parse(confirmed, using: .init(),
                preservesNextcloudOriginalsAsOpaque: target.account.mode != .nextcloud)
            guard parsed.shape == .recurringSeries,
                  parsed.todo?.uid.utf8.elementsEqual(target.uid.utf8) == true else { return false }
            let writer = SyncInboundBatchWriter(container: container, listID: scope.listID,
                expectedAccountID: scope.accountID, photoScope: scope)
            return try writer.apply([parsed]) != nil
        } catch {
            return false
        }
    }

    private static func comparableBody(_ body: String) -> Data {
        // REPORT's XML text reader removes surrounding whitespace. Keep GET's
        // original bytes for the write and ignore framing in the comparison.
        SyncResourceState.unfoldedUTF8(body.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func fetch(_ client: CalDAVClient, target: Target, credentials: CalDAVClient.Credentials,
                              validate: @escaping @Sendable () async throws -> Void) async throws -> CalDAVClient.RemoteTask {
        do {
            return try await client.fetchTask(baseURL: target.scope.serverBaseURL, taskPath: target.href,
                credentials: credentials, requireStrongETag: true, validateAttempt: validate)
        } catch is SyncFailure.DeletionRecoveryIssue {
            throw SyncResourceState.Hold.needsRevalidation
        }
    }

    private struct Target: Sendable {
        struct Baseline {
            let body: String
            let title: String
            let notes: String
        }

        let taskID: String
        let taskPersistentID: PersistentIdentifier
        let uid: String
        let listPersistentID: PersistentIdentifier
        let scope: TaskPhotoOwnership.Scope
        let account: AccountCredentialScope
        let href: String
        let etag: String

        @MainActor
        func requireCurrent(in container: ModelContainer) throws -> Baseline {
            let main = container.mainContext
            let list: TaskList?
            do {
                list = try TaskWriteEligibility(writingIn: main).destination(
                    .list(id: scope.listID, expectedPersistentID: listPersistentID))
            } catch TaskWriteEligibility.Refusal.readOnly {
                throw CalDAVError.forbidden
            } catch {
                throw SyncResourceState.Hold.needsRevalidation
            }
            guard let list, scope.matches(list), let currentAccount = list.account,
                  AccountCredentialScope(currentAccount) == account else {
                throw SyncResourceState.Hold.needsRevalidation
            }
            let pending = main.insertedModelsArray + main.changedModelsArray + main.deletedModelsArray
            guard !pending.contains(where: { $0.persistentModelID == taskPersistentID
                || $0.persistentModelID == listPersistentID || $0.persistentModelID == currentAccount.persistentModelID }) else {
                throw SyncResourceState.Hold.needsRevalidation
            }
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let id = taskID
            guard let task = try context.fetch(FetchDescriptor<TaskItem>(predicate: #Predicate { $0.id == id })).first,
                  task.persistentModelID == taskPersistentID, scope.matches(task.taskList),
                  task.isCalDAVSeriesReadOnly, !task.isDirty, !task.isDeletedLocally, !task.isLocalOnly,
                  task.pendingMoveFromHref == nil, task.uid.utf8.elementsEqual(uid.utf8),
                  let taskHref = task.remoteHref, try SyncResourceState.canonical(taskHref, scope: scope) == href,
                  let proof = try SyncResourceState.read(scope: scope, href: href, in: context),
                  proof.shape == .recurringSeries, proof.uid?.utf8.elementsEqual(uid.utf8) == true,
                  let original = proof.originalBody else {
                throw SyncResourceState.Hold.needsRevalidation
            }
            guard task.etag?.utf8.elementsEqual(etag.utf8) == true, proof.etag.utf8.elementsEqual(etag.utf8) else {
                throw CalDAVError.conflict(etag: nil)
            }
            return Baseline(body: original, title: task.title, notes: task.notes)
        }
    }
}
