import SwiftUI
import SwiftData

/// Presents the available account modes during onboarding or Settings account creation.
///
/// Each option is displayed as a prominent card with an icon, title, and description.
/// Vault Mode creates a local account immediately; Nextcloud navigates to the
/// server setup form.
struct AccountTypeChooserView: View {

    @Environment(\.modelContext) private var modelContext
    let showsVaultOption: Bool
    @State private var vaultCreated = false
    @State private var showNextcloudSetup = false
    @State private var showCalDAVSetup = false
    @State private var cardsAppeared = false

    init(showsVaultOption: Bool = true) {
        self.showsVaultOption = showsVaultOption
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 24) {
                    HeaderSection(showsVaultOption: showsVaultOption)

                    VStack(spacing: 16) {
                        if showsVaultOption {
                            VaultCard(appeared: cardsAppeared) {
                                createVaultAccount()
                            }
                        }

                        NextcloudCard(appeared: cardsAppeared) {
                            showNextcloudSetup = true
                        }

                        CalDAVCard(appeared: cardsAppeared) {
                            showCalDAVSetup = true
                        }
                    }
                    .padding(.horizontal, 20)

                    Spacer(minLength: 0)

                    FooterNote()
                }
                .padding(.top, 20)
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
        }
        .navigationTitle("Choose Mode")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showNextcloudSetup) {
            AccountSetupView()
        }
        .navigationDestination(isPresented: $showCalDAVSetup) {
            CalDAVAccountSetupView()
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.5).delay(0.2)) {
                cardsAppeared = true
            }
        }
    }

    private func createVaultAccount() {
        let manager = AccountManager(modelContext: modelContext)
        do {
            try manager.createVaultAccount()
            vaultCreated = true
        } catch {
            // Error handling will be enhanced in Phase 5
        }
    }
}

// MARK: - Sub-views

private struct HeaderSection: View {
    let showsVaultOption: Bool

    var body: some View {
        VStack(spacing: 8) {
            Text("How would you like to use NowThis?")
                .font(.title3)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)

            Text(showsVaultOption
                ? "You can add an online account later in Settings."
                : "Choose an account type to add.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
    }
}

private struct VaultCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let appeared: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                : AnyLayout(HStackLayout(spacing: 16))
            layout {
                IconBadge(
                    systemName: "lock.shield.fill",
                    gradient: [.purple, .indigo]
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text("Vault Mode")
                        .font(.headline)
                        .foregroundStyle(.primary)

                    Text("Store tasks on this device. No account needed.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }

                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .glassCard(cornerRadius: 16)
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Vault Mode. Store tasks on this device. No account needed.")
        .accessibilityAddTraits(.isButton)
    }
}

private struct NextcloudCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let appeared: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                : AnyLayout(HStackLayout(spacing: 16))
            layout {
                IconBadge(
                    systemName: "cloud.fill",
                    gradient: [.blue, .cyan]
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text("Nextcloud")
                        .font(.headline)
                        .foregroundStyle(.primary)

                    Text("Sync your tasks across devices with your Nextcloud server.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }

                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .glassCard(cornerRadius: 16)
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Nextcloud. Sync your tasks across devices with your Nextcloud server.")
        .accessibilityAddTraits(.isButton)
    }
}

private struct CalDAVCard: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let appeared: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                : AnyLayout(HStackLayout(spacing: 16))
            layout {
                IconBadge(systemName: "server.rack", gradient: [.teal, .green])
                VStack(alignment: .leading, spacing: 4) {
                    Text("Radicale / CalDAV")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("Sync tasks with a Radicale or other CalDAV server using a password or app password.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .glassCard(cornerRadius: 16)
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Radicale / CalDAV. Sync tasks with a server using a password or app password.")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("accountChoice.caldav")
    }
}

private struct IconBadge: View {
    let systemName: String
    let gradient: [Color]

    var body: some View {
        Image(systemName: systemName)
            .font(.title2)
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(
                LinearGradient(
                    colors: gradient,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 12)
            )
            .accessibilityHidden(true)
    }
}

private struct FooterNote: View {
    var body: some View {
        Label {
            Text("If you send tasks to Apple Calendar, your calendar provider may sync the resulting events.",
                 comment: "Privacy note about optional Calendar integration. The calendar account may sync events created from tasks.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "hand.raised.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }
}

#Preview {
    NavigationStack {
        AccountTypeChooserView()
    }
    .modelContainer(for: ServerAccount.self, inMemory: true)
}
