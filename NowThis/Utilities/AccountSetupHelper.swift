import Foundation

/// Testable helper for AccountSetupView section visibility logic.
///
/// Extracts the "should we show the Login Flow / Manual Entry sections?"
/// decision out of the SwiftUI view so it can be unit tested.
enum AccountSetupHelper {

    /// Returns `true` when the server URL is valid enough to show login sections.
    static func shouldShowLoginSections(serverURL: String) -> Bool {
        ServerURLValidator.validate(serverURL).isValid
    }

    static func canConnectCalDAV(serverURL: String, username: String, password: String, isConnecting: Bool) -> Bool {
        guard !isConnecting,
              (try? CalDAVServerAddress.parse(serverURL)) != nil else { return false }
        return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
    }

    static func calDAVDraftMatches(
        serverURL: String, username: String, password: String,
        verifiedServerURL: String, verifiedUsername: String, verifiedPassword: String
    ) -> Bool {
        sameUTF8Bytes(serverURL, verifiedServerURL)
            && sameUTF8Bytes(username, verifiedUsername)
            && sameUTF8Bytes(password, verifiedPassword)
    }

    static func sameCalDAVPasswordBytes(_ password: String, verifiedBytes: Data) -> Bool {
        Data(password.utf8).elementsEqual(verifiedBytes)
    }

    private static func sameUTF8Bytes(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }
}

/// Routes the completed account write to the owning form.
@MainActor
enum AccountLoginSave {
    static func perform(
        save: @MainActor () async throws -> Void,
        onSuccess: () -> Void,
        onFailure: (String) -> Void
    ) async {
        do {
            try Task.checkCancellation()
            try await save()
            guard !Task.isCancelled else { return }
            onSuccess()
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), !(error is AccountCredentialDeferral) else { return }
            onFailure(error.localizedDescription)
        }
    }
}
