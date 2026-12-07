import SwiftUI
import SwiftData

/// Manual setup for Radicale and other task-capable CalDAV servers.
struct CalDAVAccountSetupView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.syncCommands) private var syncCommands
    @Environment(\.openURL) private var openURL

    @State private var serverURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var portalURL = ""
    @State private var showPassword = false
    @State private var isTesting = false
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var discoveryResult: CalDAVDiscoveryResult?
    @State private var verifiedDraft: VerifiedDraft?

    private struct VerifiedDraft {
        let serverURL: String
        let username: String
        let password: String
    }

    private var canTest: Bool {
        AccountSetupHelper.canConnectCalDAV(
            serverURL: serverURL, username: username, password: password, isConnecting: isTesting || isSaving
        )
    }

    private var isTrustedPortal: Bool {
        (try? CalDAVServerAddress.parse(portalURL)) != nil
    }

    private var hasCurrentVerification: Bool {
        guard let verifiedDraft else { return false }
        return AccountSetupHelper.calDAVDraftMatches(
            serverURL: serverURL, username: username, password: password,
            verifiedServerURL: verifiedDraft.serverURL,
            verifiedUsername: verifiedDraft.username,
            verifiedPassword: verifiedDraft.password
        )
    }

    var body: some View {
        Form {
            Section {
                TextField("HTTPS server or DAV URL", text: $serverURL)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("caldav.serverURL")
                Text("Enter the HTTPS address for your Radicale server. A path prefix is OK.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Server")
            }

            Section {
                TextField("Username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("caldav.username")
                HStack {
                    Group {
                        if showPassword {
                            TextField("Password or app password", text: $password)
                                .textContentType(.password)
                                .textInputAutocapitalization(.never)
                        } else {
                            SecureField("Password or app password", text: $password)
                                .textContentType(.password)
                        }
                    }
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                }
                .accessibilityIdentifier("caldav.password")
                Text("Use a password or a server-generated app password. Credentials are stored in Keychain after the connection is verified.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Sign In")
            }

            Section {
                TextField("Password portal URL (optional)", text: $portalURL)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("caldav.portalURL")
                    .accessibilityLabel("Password portal URL, optional")
                Button("Open password portal") {
                    guard let address = try? CalDAVServerAddress.parse(portalURL) else { return }
                    openURL(address.url)
                }
                .disabled(!isTrustedPortal)
                .accessibilityHint("Opens the HTTPS portal you entered. Return here to finish setup.")
            } header: {
                Text("App Password Help")
            } footer: {
                Text("If your server offers app passwords, enter its HTTPS settings page above. Your entries stay here when you return.")
            }

            Section {
                Button {
                    Task { await testConnection() }
                } label: {
                    if isTesting {
                        ProgressView("Testing connection…")
                    } else {
                        Label("Test Connection", systemImage: "checkmark.icloud")
                    }
                }
                .disabled(!canTest)
                .accessibilityIdentifier("caldav.testConnection")

                if let discoveryResult {
                    discoverySummary(discoveryResult)
                    Button {
                        Task { await saveAccount(discovery: discoveryResult) }
                    } label: {
                        if isSaving { ProgressView("Saving account…") }
                        else { Label("Save Account", systemImage: "person.badge.plus") }
                    }
                    .disabled(isSaving || !hasCurrentVerification)
                    .accessibilityIdentifier("caldav.saveAccount")
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("caldav.error")
                }
            }
        }
        .navigationTitle("Radicale / CalDAV")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(isSaving || isTesting)
        .onChange(of: serverURL) { _, _ in clearDiscoveryVerification() }
        .onChange(of: username) { _, _ in clearDiscoveryVerification() }
        .onChange(of: password) { _, _ in clearDiscoveryVerification() }
    }

    @ViewBuilder
    private func discoverySummary(_ discovery: CalDAVDiscoveryResult) -> some View {
        let calendars = discovery.calendars.live
        if calendars.isEmpty {
            Label("Connected, but no lists were found. Create a writable list on your server, then test again.", systemImage: "list.bullet")
                .font(.subheadline)
                .accessibilityIdentifier("caldav.emptyResults")
        } else {
            let writableCount = calendars.filter { !$0.isReadOnly }.count
            Label("Connection verified", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            if writableCount < calendars.count {
                Label(writableCount == 0
                    ? "These lists are read-only. You can sync them, but you cannot edit tasks on this server."
                    : "Some lists are read-only. You can sync those lists, but cannot edit tasks in them.", systemImage: "lock.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("caldav.readOnlyResults")
            }
        }
    }

    private func testConnection() async {
        isTesting = true
        errorMessage = nil
        discoveryResult = nil
        verifiedDraft = nil
        defer { isTesting = false }
        do {
            let testedServerURL = serverURL
            let testedUsernameDraft = username
            let testedUsername = testedUsernameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let testedPassword = password
            let address = try CalDAVServerAddress.parse(testedServerURL)
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 45
            let client = CalDAVClient(configuration: config, retryPolicy: .connectionSetup)
            let credentials = CalDAVClient.Credentials(
                username: testedUsername, password: testedPassword
            )
            let verifiedDiscovery = try await CalDAVDiscovery(client: client).discover(address: address, credentials: credentials)
            guard AccountSetupHelper.calDAVDraftMatches(
                serverURL: serverURL, username: username, password: password,
                verifiedServerURL: testedServerURL,
                verifiedUsername: testedUsernameDraft,
                verifiedPassword: testedPassword
            ) else { return }
            discoveryResult = verifiedDiscovery
            verifiedDraft = VerifiedDraft(
                serverURL: testedServerURL, username: testedUsernameDraft, password: testedPassword
            )
        } catch {
            errorMessage = SyncFailure.connectionGuidance(for: error) ?? error.localizedDescription
        }
    }

    private func saveAccount(discovery: CalDAVDiscoveryResult) async {
        guard hasCurrentVerification else { return }
        guard let address = try? CalDAVServerAddress.parse(serverURL) else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        do {
            let manager = AccountManager(modelContext: modelContext)
            try await manager.addCalDAVAccount(
                displayName: username.trimmingCharacters(in: .whitespacesAndNewlines),
                serverURL: address.url,
                username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                password: password,
                discovery: discovery
            )
            password = ""
            verifiedDraft = nil
            discoveryResult = nil
            syncCommands.syncAfterAccountAdded(modelContext)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func clearDiscoveryVerification() {
        discoveryResult = nil
        verifiedDraft = nil
    }
}
