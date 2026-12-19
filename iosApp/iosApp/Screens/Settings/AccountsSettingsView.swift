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
    @State private var adding = SyncAddAction()
    @Environment(\.locale) private var locale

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
        .modifier(SyncAddPresenter(action: adding))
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
                let eligible = status == .notSynced && server.verifiedServerId != nil && server.url == savedLogin?.origin
                let addToSyncLogin = eligible && syncStore.enabled ? savedLogin : nil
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
                    adding.start(login, locale: locale)
                })
                // Not `.destructive`: that removes the row at once, and it
                // would stay gone after Cancel in the confirmation.
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(.settingsAccountsSignOut) { signOut(account) }
                        .tint(.red)
                }
                .contextMenu {
                    if eligible, let savedLogin {
                        if syncStore.enabled {
                            Button(.siloSyncAddLoginAction, systemImage: "icloud.and.arrow.up") {
                                adding.start(savedLogin, locale: locale)
                            }
                        } else if SyncSettings.canCreate(at: SyncServices.selected.store) {
                            Button(.siloSyncTurnOnSync, systemImage: "lock.icloud") {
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
                if let addToSyncLogin {
                    SyncAddControl(login: addToSyncLogin, action: adding)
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
                if syncStatus == .synced || syncStatus == .addressOnly {
                    Text(syncBadge.label)
                        .font(.siloCaption)
                        .foregroundStyle(syncBadge.color)
                        .multilineTextAlignment(.trailing)
                } else {
                    Image(systemName: syncBadge.symbol)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(syncBadge.color)
                        .accessibilityLabel(Text(syncBadge.label))
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(isInUse ? Text(.settingsAccountsInUse) : Text(verbatim: ""))
    }

    private var syncBadge: (symbol: String, color: Color, label: LocalizedStringResource)? {
        switch syncStatus {
        case .synced: ("lock.icloud.fill", .green, .siloSyncRestoreReady)
        case .addressOnly: ("checkmark.circle", .green, .settingsAccountSignedIn)
        case .publishing: ("arrow.triangle.2.circlepath.icloud", .orange, .siloSyncPendingChanges)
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
struct AccountDetailView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    let serverId: String
    let localAccountId: String
    let downloads: AccountDownloadSummaries
    let originScene: AccountAlertScene
    var openedFromSync = false
    @Environment(\.scenePhase) private var phase
    @State private var signOutReview: AccountRemovalRequest?
    @State private var directory = AccountDirectory.shared
    @State private var syncStore = SyncStore.shared
    @State private var savedLogin: Account?
    @State private var sync: SyncDestination?
    @State private var enrollment: EnrollmentPresentation?

    init(serverId: String, localAccountId: String, downloads: AccountDownloadSummaries,
         originScene: AccountAlertScene, openedFromSync: Bool = false) {
        self.serverId = serverId
        self.localAccountId = localAccountId
        self.downloads = downloads
        self.originScene = originScene
        self.openedFromSync = openedFromSync
    }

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
                    let member = accountForSyncActions
                    if !openedFromSync || member != nil {
                        Section {
                            if !openedFromSync { syncEntry }
                            if let member {
                                Button(.siloSyncDirectSignIn) { sync = .directSignIn }
                                if canReviewRequests(for: member) {
                                    Button(.siloSyncPendingSignIns) { sync = .requests }
                                }
                            }
                        }
                        .listRowBackground(Color.siloGroupedCell)
                    }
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
                        Task {
                            if openedFromSync {
                                let request = await router.signOutRequest(account: localAccountId, onServer: serverId,
                                                                          originScene: originScene)
                                if phase == .active { signOutReview = request }
                            } else {
                                await router.confirmSignOut(account: localAccountId, onServer: serverId, originScene: originScene)
                            }
                        }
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
        .sheet(item: $sync, onDismiss: reloadSyncState) { destination in
            SyncSettings(destination: destination, localID: localAccountId)
        }
        .sheet(item: $enrollment, onDismiss: reloadSyncState) { active in
            SyncEnrollmentView(entry: active.entry)
        }
        .alert(signOutReview?.title ?? "", isPresented: Binding(
            get: { signOutReview != nil }, set: { if !$0 { signOutReview = nil } }
        ), presenting: signOutReview) { request in
            Button(request.confirmTitle, role: .destructive) {
                guard phase == .active, !router.isSigningOut, router.pendingRemoval == nil,
                      let savedLogin, let current = try? AccountStore.shared.account(localAccountId, onServer: serverId),
                      SyncLoginSelection(savedLogin).matches(current) else { return }
                router.perform(request)
            }
            Button(request.cancelTitle, role: .cancel) {}
        } message: { request in
            if let message = request.message { Text(verbatim: message) }
        }
        .onChange(of: phase) { _, phase in if phase == .background { signOutReview = nil } }
        .onAppear(perform: reloadSyncState)
        .onChange(of: account == nil) { _, gone in
            // Signed out from here: nothing left to show.
            if gone && !openedFromSync { dismiss() }
        }
    }

    private var accountForSyncActions: SyncAccount? {
        guard let login = savedLogin, login.isSignedIn, login.tvOwner == nil,
              let server = ServerRegistry.shared.entry(with: serverId), server.url == login.origin,
              let deployment = server.verifiedServerId,
              let member = syncStore.accounts.first(where: {
                  $0.server == deployment && $0.account == login.serverUserId && $0.contains(login.origin)
              }),
              !syncStore.passwordOnly(member), syncStore.restoreStatus(for: member) != .denied
        else { return nil }
        return member
    }

    private func canReviewRequests(for member: SyncAccount) -> Bool {
        guard syncStore.vault?.unverified?[member.id] != member.join,
              syncStore.vault?.keyChecks?[member.id] != member.join,
              syncStore.vault?.departures?.values.contains(where: {
                  $0.account.id == member.id && $0.account.join == member.join
              }) != true, member.person != nil,
              let server = syncStore.servers.first(where: { $0["server_id"] as? String == member.server }),
              let login = server.mergeRows("accounts").first(where: { $0["account_id"] as? String == member.account })
        else { return false }
        return login.syncAccountRole == .admin
    }

    @ViewBuilder private var syncEntry: some View {
        if syncStatus == .notSynced, let savedLogin,
           let entry = ServerRegistry.shared.entry(with: serverId),
           entry.url == savedLogin.origin, entry.verifiedServerId != nil {
            if syncStore.enabled {
                SyncAddLoginButton(login: savedLogin)
            } else if SyncSettings.canCreate(at: SyncServices.selected.store) {
                Button {
                    enrollment = EnrollmentPresentation(entry: .firstLogin(SyncLoginSelection(savedLogin)))
                } label: {
                    Label(.siloSyncTurnOnSync, systemImage: "lock.icloud")
                }
            } else {
                Button { sync = .accounts } label: {
                    Label(.siloSyncTitle, systemImage: "lock.icloud")
                }
            }
        } else {
            Button { sync = .accounts } label: {
                LabeledContent {
                    switch syncStatus {
                    case .publishing: Text(.siloSyncPendingChanges).foregroundStyle(.orange)
                    case .addressOnly: Text(.settingsAccountSignedIn).foregroundStyle(.secondary)
                    case .needsAttention: Text(.siloSyncAttention).foregroundStyle(.orange)
                    case .synced: Text(.siloSyncRestoreReady).foregroundStyle(.secondary)
                    default: EmptyView()
                    }
                } label: {
                    Label(.siloSyncTitle, systemImage: syncStatus == .synced ? "lock.icloud.fill" : "lock.icloud")
                }
            }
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

/// Own the operation above the list row. A completed write can remove the
/// Add button while the server reply is still being checked.
@MainActor @Observable
private final class SyncAddAction {
    private(set) var selection: SyncLoginSelection?
    private(set) var presentingReview = false
    var resolution: SyncEnrollmentCoordinator?
    var failure: SyncFailure?
    let presenterID = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var submitting = false

    func start(_ login: Account, locale: Locale, unlocked: Bool = false) {
        let store = SyncStore.shared
        guard task == nil, resolution == nil, let record = store.vault?.remote?.record,
              let server = ServerRegistry.shared.entry(with: login.serverId), server.url == login.origin,
              let deployment = server.verifiedServerId else { return }
        let chosen = SyncLoginSelection(login)
        selection = chosen
        failure = nil
        task = Task {
            defer {
                selection = nil
                task = nil
            }
            await store.runWhenIdle {
                if !unlocked {
                    try await SyncAuthPolicy.unlock(locale: locale)
                    presentingReview = true
                    store.setAccountReviewPresenter(presenterID, active: true)
                }
                defer {
                    if !unlocked {
                        presentingReview = false
                        store.setAccountReviewPresenter(presenterID, active: false)
                    }
                }
                try Task.checkCancellation()
                guard record == store.vault?.remote?.record,
                      ServerRegistry.shared.entry(with: chosen.server)?.verifiedServerId == deployment else {
                    throw SyncFailure.changed
                }
                let coordinator = SyncEnrollmentCoordinator(entry: .addAccount(chosen), store: store)
                try coordinator.prepare(accounts: AccountStore.shared.accounts(), servers: ServerRegistry.shared.entries,
                                        activeID: AccountScope.current?.localAccountId)
                submitting = true
                defer { submitting = false }
                await coordinator.enroll()
                try Task.checkCancellation()
                if coordinator.step == .resolving, coordinator.memberships[chosen.id] != .publishing,
                   coordinator.memberships[chosen.id] != .skipped {
                    resolution = coordinator
                }
            }
            if !Task.isCancelled, !unlocked, resolution == nil { failure = store.failure }
        }
    }

    func cancel(background: Bool = false) {
        // A successful enrollment removes the local row as soon as the
        // credential is staged. Allow that write to finish publishing.
        if !submitting || background || SyncStore.shared.identityReview != nil { task?.cancel() }
        presentingReview = false
        SyncStore.shared.setAccountReviewPresenter(presenterID, active: false)
    }
}

private struct SyncAddPresenter: ViewModifier {
    @Bindable var action: SyncAddAction
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .syncAccountReview(store: .shared, unlocked: action.presentingReview,
                               active: action.presentingReview, presenterID: action.presenterID)
            .sheet(item: $action.resolution) { coordinator in
                SyncEnrollmentView(coordinator: coordinator)
            }
            .alert(.siloSyncTitle, isPresented: Binding(
                get: { action.failure != nil }, set: { if !$0 { action.failure = nil } }
            )) { Button(.commonDone) { action.failure = nil } }
            message: { Text(SyncSettings.error(action.failure)) }
            .onChange(of: phase) { _, phase in
                if phase == .background { action.cancel(background: true) }
            }
            .onDisappear { action.cancel() }
    }
}

private struct SyncAddControl: View {
    let login: Account
    let action: SyncAddAction
    var unlocked = false
    @Environment(\.locale) private var locale

    var body: some View {
        let issue = SyncStore.shared.enrollmentIssue(for: login)
        if action.selection?.matches(login) == true {
            HStack {
                ProgressView().controlSize(.small)
                Text(.siloSyncAddingLogin)
            }
            .accessibilityElement(children: .combine)
        } else {
            Button {
                action.start(login, locale: locale, unlocked: unlocked)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if let issue {
                        Text(issue).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Label(issue == nil ? LocalizedStringResource.siloSyncAddLoginAction : .commonRetry,
                          systemImage: "icloud.and.arrow.up")
                }
            }
            .disabled(action.selection != nil)
            .accessibilityHint(Text(verbatim: SyncAccountLabel(login: login).description))
        }
    }
}

/// The Settings row uses the same command as the menu, account details and
/// the accessible action. A previously unlocked Sync page owns its review.
struct SyncAddLoginButton: View {
    let login: Account
    var unlocked = false
    @State private var action = SyncAddAction()

    var body: some View {
        SyncAddControl(login: login, action: action, unlocked: unlocked)
            .modifier(SyncAddPresenter(action: action))
    }
}
#endif
