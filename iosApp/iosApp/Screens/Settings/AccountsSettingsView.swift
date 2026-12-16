import SwiftUI

#if !os(tvOS)
/// Settings › Accounts (spec §4.5): every saved server with its accounts,
/// where accounts are added, signed in again, or signed out, and servers are
/// added or removed. Replaces the server list as the management surface;
/// switching happens in Change Account.
struct AccountsSettingsView: View {
    var originScene: AccountAlertScene = .main
    @Environment(AppRouter.self) private var router
    @State private var registry = ServerRegistry.shared
    @State private var directory = AccountDirectory.shared
    @State private var downloads = AccountDownloadSummaries()
    @State private var syncStore = SyncStore.shared
    @State private var savedLogins = [Account]()
    @State private var syncEnrollment: SyncEnrollmentPresentation?

    private struct SyncEnrollmentPresentation: Identifiable {
        let id = UUID()
        let entry: SyncEnrollmentCoordinator.Entry
    }

    var body: some View {
        List {
            SyncAccountEntries()
                .listRowBackground(Color.siloGroupedCell)

            ForEach(registry.sortedEntries) { server in
                serverSection(server)
            }

            Section {
                Button {
                    router.resetToServerSetup()
                } label: {
                    Label(.accountsAddAServer, systemImage: "plus")
                        .foregroundColor(.siloOnSurface)
                }
            }
            .listRowBackground(Color.siloGroupedCell)
        }
        .settingsListChrome()
        .settingsPage(title: .accountsTitle)
        .siloNavigationTitleDisplayMode(.inline)
        .task(id: directory.accounts.map(\.id)) {
            directory.reload()
            reloadSyncState()
            await downloads.load(directory.accounts)
        }
        .onChange(of: syncStore.enabled) { _, _ in
            directory.reload()
            reloadSyncState()
        }
        .sheet(item: $syncEnrollment, onDismiss: reloadSyncState) { active in
            SyncEnrollmentView(entry: active.entry)
        }
    }

    private func reloadSyncState() {
        try? syncStore.load()
        savedLogins = (try? AccountStore.shared.accounts()) ?? []
    }

    private func login(for account: SavedAccountSummary) -> Account? {
        savedLogins.first { $0.id == account.localAccountId && $0.serverId == account.serverId }
    }

    private func syncStatus(for account: SavedAccountSummary, on server: ServerEntry) -> SyncAccountMembershipStatus? {
        guard let login = login(for: account) else { return nil }
        let verified = server.url == login.origin ? server.verifiedServerId : nil
        return SyncEnrollmentPlan.membershipStatus(for: login, in: syncStore, verifiedServer: verified)
    }

    private func serverSection(_ server: ServerEntry) -> some View {
        Section {
            ForEach(directory.accounts(onServer: server.id)) { account in
                let status = syncStatus(for: account, on: server)
                let savedLogin = login(for: account)
                let addToSyncLogin: Account? = (status == .notSynced && syncStore.enabled) ? savedLogin : nil
                NavigationLink {
                    AccountDetailView(serverId: server.id, localAccountId: account.localAccountId,
                                      downloads: downloads, originScene: originScene)
                } label: {
                    AccountRow(
                        account: account,
                        isInUse: isInUse(account),
                        downloads: downloads[account.localAccountId],
                        syncStatus: syncStore.enabled ? status : nil
                    )
                }
                .modifier(OptionalSyncAccessibilityAction(login: addToSyncLogin) { login in
                    syncEnrollment = SyncEnrollmentPresentation(entry: .addAccount(SyncLoginSelection(login)))
                })
                // Not `.destructive`: that removes the row at once, and it
                // would stay gone after Cancel in the confirmation.
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(.settingsAccountsSignOut) { signOut(account) }
                        .tint(.red)
                }
                .contextMenu {
                    if status == .notSynced, let savedLogin {
                        if syncStore.enabled {
                            Button(.siloSyncAddLoginAction, systemImage: "icloud.and.arrow.up") {
                                syncEnrollment = SyncEnrollmentPresentation(entry: .addAccount(SyncLoginSelection(savedLogin)))
                            }
                        } else if SyncSettings.canCreate(at: SyncServices.selected.store) {
                            Button(.siloSyncEnable, systemImage: "lock.icloud") {
                                syncEnrollment = SyncEnrollmentPresentation(entry: .firstLogin(SyncLoginSelection(savedLogin)))
                            }
                        }
                    }
                    if account.needsSignIn {
                        Button(.settingsAccountsSignInAgain, systemImage: "person.crop.circle.badge.exclamationmark") {
                            router.beginSignIn(onServer: server.id, renewing: account.localAccountId)
                        }
                    }
                    Button(.settingsAccountsSignOut, systemImage: "rectangle.portrait.and.arrow.forward", role: .destructive) {
                        signOut(account)
                    }
                }
            }

            Button {
                router.beginAddAccount(onServer: server.id)
            } label: {
                Label(.accountsAddAccountOnServer(server.displayName), systemImage: "person.badge.plus")
                    .foregroundColor(.siloOnSurface)
            }

            Button(role: .destructive) {
                Task { await router.confirmRemoveServer(server.id, originScene: originScene) }
            } label: {
                Label(.accountsRemoveServer, systemImage: "trash")
            }
        } header: {
            ServerSectionHeader(server: server)
        }
        .listRowBackground(Color.siloGroupedCell)
    }

    /// Asks first, through the app's shared sign-out confirmation.
    private func signOut(_ account: SavedAccountSummary) {
        Task { await router.confirmSignOut(account: account.localAccountId, onServer: account.serverId, originScene: originScene) }
    }

    private func isInUse(_ account: SavedAccountSummary) -> Bool {
        account.serverId == registry.activeServerId
            && AccountScope.localAccountId(onServer: account.serverId) == account.localAccountId
    }
}

/// Download counts per account, read once per visit (no network).
@Observable
@MainActor
final class AccountDownloadSummaries {
    private(set) var byAccount: [String: DownloadAccountSummary] = [:]

    subscript(localAccountId: String) -> DownloadAccountSummary? { byAccount[localAccountId] }

    func load(_ accounts: [SavedAccountSummary]) async {
        var loaded: [String: DownloadAccountSummary] = [:]
        for account in accounts {
            loaded[account.localAccountId] = await AccountSessions.downloadSummary(
                account: account.localAccountId, onServer: account.serverId)
        }
        byAccount = loaded
    }
}

private struct ServerSectionHeader: View {
    let server: ServerEntry

    var body: some View {
        HStack(spacing: 8) {
            MarqueeServerMark(server: server, size: 20)
            Text(server.displayName)
                .lineLimit(1)
        }
        .foregroundColor(.siloSecondaryText)
        .accessibilityElement(children: .combine)
    }
}

private struct AccountRow: View {
    let account: SavedAccountSummary
    let isInUse: Bool
    let downloads: DownloadAccountSummary?
    let syncStatus: SyncAccountMembershipStatus?
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isInUse ? "checkmark.circle.fill" : "person.crop.circle")
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.siloOnSurface)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.username.map { LocalizedStringResource.verbatim($0) } ?? .settingsAccountsAccount)
                    .font(.siloSubheadline)
                    .foregroundColor(.siloOnSurface)
                    .lineLimit(1)
                Text(details)
                    .font(.siloCaption)
                    .foregroundColor(account.needsSignIn ? .siloOnSurface : .siloSecondaryText)
                    .lineLimit(1)
            }
            if let syncBadge {
                Spacer(minLength: 8)
                Image(systemName: syncBadge.symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(syncBadge.color)
                    .accessibilityLabel(Text(syncBadge.label))
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isInUse ? Text(.settingsAccountsInUse) : Text(verbatim: ""))
    }

    private var syncBadge: (symbol: String, color: Color, label: LocalizedStringResource)? {
        switch syncStatus {
        case .synced: ("lock.icloud.fill", .secondary, .siloSyncTitle)
        case .needsAttention: ("exclamationmark.icloud.fill", .orange, .siloSyncAttention)
        case .notSynced: ("icloud", .secondary.opacity(0.45), .siloSyncAddLoginAction)
        default: nil
        }
    }

    /// "3 profiles · 12 downloads", or why the account can't be used yet.
    private var details: String {
        var resources: [LocalizedStringResource] = []
        if account.needsSignIn { resources.append(.accountsBadgeSignInAgain) }
        if let profiles = ChangeAccountList.profileCount(account.cachedProfiles.count) { resources.append(profiles) }
        if let count = downloads?.count, count > 0 {
            resources.append(.accountsDownloadCount(count: count, LocaleFormat.integer(count)))
        }
        let parts = resources.map { AppLanguage.string($0, locale: locale) }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}

/// One account: its server, profiles and downloads, with Sign in again and
/// Sign out.
private struct AccountDetailView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    let serverId: String
    let localAccountId: String
    let downloads: AccountDownloadSummaries
    let originScene: AccountAlertScene
    @State private var directory = AccountDirectory.shared
    @State private var syncStore = SyncStore.shared
    @State private var savedLogin: Account?
    @State private var sync = false
    @State private var enrollment: EnrollmentPresentation?

    private struct EnrollmentPresentation: Identifiable {
        let id = UUID()
        let entry: SyncEnrollmentCoordinator.Entry
    }

    private var account: SavedAccountSummary? { directory.account(localAccountId) }

    private var syncStatus: SyncAccountMembershipStatus? {
        guard let savedLogin else { return nil }
        let server = ServerRegistry.shared.entry(with: serverId)
        let verified = server?.url == savedLogin.origin ? server?.verifiedServerId : nil
        return SyncEnrollmentPlan.membershipStatus(for: savedLogin, in: syncStore, verifiedServer: verified)
    }

    var body: some View {
        List {
            if let account {
                Section {
                    LabeledContent {
                        Text(account.username.map { LocalizedStringResource.verbatim($0) } ?? .settingsAccountsPageUsernameUnknown)
                    } label: {
                        Text(.settingsAccountsPageAccount)
                    }
                    .accessibilityElement(children: .combine)
                    LabeledContent {
                        Text(verbatim: ServerRegistry.shared.entry(with: serverId)?.displayName ?? "")
                    } label: {
                        Text(.accountServer)
                    }
                    .accessibilityElement(children: .combine)
                    LabeledContent {
                        Text(downloadsText)
                    } label: {
                        Text(.accountDownloads)
                    }
                    .accessibilityElement(children: .combine)
                }
                .listRowBackground(Color.siloGroupedCell)

                if account.pairedRenewal == nil && !account.needsSignIn {
                    Section {
                        if syncStatus == .notSynced, let savedLogin {
                            if syncStore.enabled {
                                Button {
                                    enrollment = EnrollmentPresentation(entry: .addAccount(SyncLoginSelection(savedLogin)))
                                } label: {
                                    Label(.siloSyncAddLoginAction, systemImage: "icloud.and.arrow.up")
                                }
                            } else if SyncSettings.canCreate(at: SyncServices.selected.store) {
                                Button {
                                    enrollment = EnrollmentPresentation(entry: .firstLogin(SyncLoginSelection(savedLogin)))
                                } label: {
                                    Label(.siloSyncEnable, systemImage: "lock.icloud")
                                }
                            } else {
                                Button { sync = true } label: {
                                    Label(.siloSyncTitle, systemImage: "lock.icloud")
                                }
                            }
                        } else {
                            Button { sync = true } label: {
                                LabeledContent {
                                    if syncStatus == .needsAttention {
                                        Text(.siloSyncAttention).foregroundStyle(.orange)
                                    } else if syncStatus == .synced {
                                        Text(.settingsOn).foregroundStyle(.secondary)
                                    }
                                } label: {
                                    Label(.siloSyncTitle, systemImage: syncStatus == .synced ? "lock.icloud.fill" : "lock.icloud")
                                }
                            }
                        }
                    }
                    .listRowBackground(Color.siloGroupedCell)
                }

                if !account.cachedProfiles.isEmpty {
                    Section {
                        ForEach(account.cachedProfiles) { profile in
                            Text(profile.name)
                        }
                    } header: {
                        Text(.accountProfiles)
                    }
                    .listRowBackground(Color.siloGroupedCell)
                }

                Section {
                    if account.needsSignIn {
                        Button(.accountSignInAgain) {
                            router.beginSignIn(onServer: serverId, renewing: localAccountId)
                        }
                    }
                    Button(.commonSignOut, role: .destructive) {
                        Task { await router.confirmSignOut(account: localAccountId, onServer: serverId, originScene: originScene) }
                    }
                } footer: {
                    Text(.settingsAccountsPageSignOutFooter)
                }
                .listRowBackground(Color.siloGroupedCell)
            }
        }
        .settingsListChrome()
        .settingsPage(title: account?.username.map { LocalizedStringResource.verbatim($0) } ?? .settingsAccountsAccount)
        .siloNavigationTitleDisplayMode(.inline)
        .sheet(isPresented: $sync, onDismiss: reloadSyncState) {
            SyncSettings(destination: .accounts, localID: localAccountId)
        }
        .sheet(item: $enrollment, onDismiss: reloadSyncState) { active in
            SyncEnrollmentView(entry: active.entry)
        }
        .onAppear(perform: reloadSyncState)
        .onChange(of: account == nil) { _, gone in
            // Signed out from here: nothing left to show.
            if gone { dismiss() }
        }
    }

    private func reloadSyncState() {
        try? syncStore.load()
        savedLogin = try? AccountStore.shared.account(localAccountId, onServer: serverId)
    }

    private var downloadsText: LocalizedStringResource {
        guard let summary = downloads[localAccountId], summary.count > 0 else { return .accountDownloadsNone }
        let size = LocaleFormat.bytes(summary.bytes)
        return .verbatim("\(LocaleFormat.integer(summary.count)) · \(size)")
    }
}

private struct OptionalSyncAccessibilityAction: ViewModifier {
    let login: Account?
    let action: (Account) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if let login {
            content.accessibilityAction(named: Text(.siloSyncAddLoginAction)) {
                action(login)
            }
        } else {
            content
        }
    }
}
#endif
