#if !os(tvOS)
import SwiftUI
#if os(iOS)
import VisionKit
#endif

enum SyncDestination: String, Identifiable {
    case settings, accounts, join, options, recovery, advanced, privacy, leaving, profiles, requests, directSignIn, lost
    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .accounts: .siloSyncAccounts
        case .join: .siloSyncJoin
        case .options: .siloSyncMoreOptions
        case .recovery: .siloSyncSecurity
        case .advanced: .siloSyncManageAdvanced
        case .privacy: .siloSyncManagePrivacy
        case .leaving: .siloSyncManageLeaving
        case .profiles: .accountProfiles
        case .requests: .siloSyncPendingSignIns
        case .directSignIn: .siloSyncDirectSignIn
        case .lost: .siloSyncManageSecure
        default: .siloSyncTitle
        }
    }
}

/// One page on the sheet's stack. Every pushed page is a value here, so the
/// path alone says what is showing and code can change it safely.
enum SyncRoute: Hashable {
    case page(SyncDestination)
    case account(String)
    case server(String)
    case details(String, String, UUID)
    case match, pairDevice, passkeys, kit
}

struct SyncAccountEntries: View {
    @State private var target: SyncDestination?
    @State private var enrolling = false
    @State private var restoring = false
    @State private var store = SyncStore.shared
    @State private var logins = [Account]()

    var body: some View {
        Section {
            if !store.enabled, store.vault != nil, !logins.isEmpty,
               SyncSettings.canCreate(at: SyncServices.selected.store),
               CurrentProfileStore.shared.profile?.isChild == false {
                VStack(alignment: .leading, spacing: 10) {
                    Text(.siloSyncSetupTitle).font(.headline)
                    Text(.siloSyncIntro)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        enrolling = true
                    } label: {
                        Text(.siloSyncTurnOnSync)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 24)
                    }
                    .siloPrimaryButton()
                    .controlSize(.regular)
                    Button(.siloSyncExisting) {
                        restoring = true
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
            }
            Button { target = .settings } label: {
                LabeledContent {
                    Text(store.settingsStatus)
                } label: {
                    Label(.siloSyncTitle, systemImage: "lock.icloud")
                }
            }
        }
        .onAppear(perform: refresh)
        .sheet(item: $target, onDismiss: refresh) { destination in
            SyncSettings(destination: destination)
        }
        .sheet(isPresented: $enrolling, onDismiss: refresh) {
            SyncEnrollmentView(entry: .existingAccounts)
        }
        .sheet(isPresented: $restoring, onDismiss: refresh) {
            SyncRestoreView()
        }
    }

    private func refresh() {
        try? store.load()
        logins = (try? SyncSettings.personalLogins()) ?? []
    }
}

struct SyncLinks: ViewModifier {
    @State private var store = SyncStore.shared
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { store.incomingLink != nil }, set: { if !$0 { store.incomingLink = nil } })) {
                SyncSettings(link: store.incomingLink ?? "")
            }
            .sheet(item: $store.renewedLogin) { login in
                SyncEnrollmentView(entry: .resume(login))
            }
            .onChange(of: phase) { _, phase in
                if phase == .background { store.endRestore() }
            }
            .task(id: phase) {
                guard phase == .active else { return }
                var foreground = true
                var retry: Data?
                while !Task.isCancelled {
                    if !store.busy, foreground || (retry != nil && retry == store.vault?.remote?.record) || store.hasRetryableSyncWork {
                        retry = nil
                        await store.run {
                            do { try await store.reconcile() }
                            catch {
                                // Allow one retry for a transient foreground failure even with no local edits.
                                if foreground, SyncStore.storeUnavailable(error) { retry = store.vault?.remote?.record }
                                throw error
                            }
                        }
                        foreground = false
                    }
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                }
            }
            #if os(iOS)
            .modifier(SyncTabletInboxLifecycle())
            #endif
    }
}

struct SyncSettings: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var store = SyncStore.shared
    @State private var base = SyncServices.selected.store
    @State private var services = false
    @State private var enrollingSheet = false
    @State private var restoreEntry: SyncRestoreView.Entry?
    @State private var deviceAuthenticated = false
    @State private var link: String
    @State private var deletion: SyncDeleteReview?
    @State private var removal: SyncRemovalReview?
    @State private var localSignOut: SyncLocalSignOut?
    @State private var downloads = AccountDownloadSummaries()
    @State private var path = [SyncRoute]()
    @State private var automaticAction = true
    @State private var unlockAttempt: UUID? = UUID()
    private let root: SyncDestination
    private let localID: String?
    @State private var matchReview: SyncDeviceMatch?
    @State private var matchLoaded = false
    @State private var appCode = ""
    @State private var typedAddress = ""
    @State private var transferred: SyncPlatformTransfer.Item?
    @State private var turnOffReview: SyncExitAccess?
    @State private var stopping = false
    @State private var unlocked = false
    @State private var saved = [Account]()
    @State private var logins = [Account]()
    @State private var matchCleanupOwed = false
    @State private var approvalPIN = SyncPasskeyPINPrompt()
    @State private var profileChoice: SyncAccount?
    @State private var scanning = false
    @State private var access: SyncGrantRequest?
    @State private var relay: SyncPageLink?
    @State private var reviewingRelay = false
    @State private var joined: SyncJoinReview?

    init(link: String = "", destination: SyncDestination = .settings, localID: String? = nil) {
        self.localID = localID
        _link = State(initialValue: link)
        root = link.isEmpty ? destination : .join
    }

    private var join: SyncJoin? { try? SyncJoin(link) }

    /// The page on top of the stack. Setting it shows that page directly over
    /// the root, so Back always returns to where the sheet opened.
    private var destination: SyncDestination {
        get {
            for route in path.reversed() { if case .page(let page) = route { return page } }
            return root
        }
        nonmutating set { path = newValue == root ? [] : [.page(newValue)] }
    }

    private func chrome(_ route: SyncRoute) -> SyncPageChrome {
        let hide = store.busy || !unlocked || (path.first == route && root == .join)
        return SyncPageChrome(hidesBack: hide, busy: store.busy) { dismiss() }
    }

    private var navigation: some View {
        destinations(NavigationStack(path: $path) {
            form(root)
                .navigationDestination(for: SyncRoute.self) { route in
                    switch route {
                    case .page(let page): form(page)
                    case .account(let id): accountPage(id)
                    case .server(let id): serverPage(id)
                    case .details(let server, let login, let epoch): detailsPage(server, login, epoch)
                    case .match: matchPage
                    case .pairDevice where unlocked: SyncPairingView(store: store, code: "", expected: .device)
                    case .passkeys where unlocked: SyncPasskeyManager(store: store)
                    case .kit where unlocked: SyncKitManager(store: store)
                    case .pairDevice, .passkeys, .kit: unlockForm.modifier(chrome(route))
                    }
                }
        })
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                SyncScanner { value in
                    if (try? SyncJoin(value)) != nil {
                        link = value
                    } else {
                        link = ""
                        store.failure = .malformed
                    }
                    scanning = false
                }
                .navigationTitle(.siloSyncScan)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { scanning = false } } }
            }
        }
        #endif
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 570)
        #endif
        .interactiveDismissDisabled(store.busy)
        .privacySensitive()
        .onChange(of: Set(store.accounts.map(\.id))) { _, present in
            if let first = path.firstIndex(where: { route in
                switch route {
                case .account(let id): !present.contains(id)
                case .server(let id): !store.servers.contains { $0.mergeText("server_id") == id }
                case .details, .page, .match, .pairDevice, .passkeys, .kit: false
                }
            }) {
                path.removeSubrange(first...)
            }
        }
        .onChange(of: path) { _, updated in
            if !updated.isEmpty && !deviceAuthenticated {
                unlocked = false
                unlockAttempt = UUID()
            }
        }
        .onChange(of: store.busy) { _, busy in
            if !busy && unlocked { try? reloadLogins() }
        }
        .onChange(of: AccountDirectory.shared.accounts.map(\.id)) { _, _ in
            if unlocked { try? reloadLogins() }
        }
        .onChange(of: store.enabled) { _, enabled in
            if !enabled {
                destination = .settings
                transferred = try? SyncPlatformTransfer.read()
            }
        }
        .syncAccountReview(store: store, unlocked: unlocked, active: !enrollingSheet && restoreEntry == nil)
        .task(id: unlockAttempt) { if unlockAttempt != nil { await unlock() } }
        #if os(iOS)
        .task(id: unlocked) {
            if unlocked && UIDevice.current.userInterfaceIdiom == .pad {
                await SyncTVInboxes.shared.refresh()
            }
        }
        #endif
        .onDisappear {
            automaticAction = false
            store.recoveryCode = nil
        }
        .onChange(of: phase) { _, value in
            if value == .background {
                matchReview = nil
                matchLoaded = false
                automaticAction = false
                unlockAttempt = nil
                unlocked = false
                deviceAuthenticated = false
                deletion = nil
                removal = nil
                localSignOut = nil
                path.removeAll { $0 == .pairDevice || $0 == .passkeys || $0 == .kit }
                turnOffReview = nil
                stopping = false
                relay = nil
                store.recoveryCode = nil
                appCode = ""
                link = ""
                transferred = nil
            }
        }
    }

    @ViewBuilder private func form(_ shown: SyncDestination) -> some View {
        Group {
            if !unlocked {
                unlockForm
            } else if shown == .profiles {
                SyncProfilesOverview(store: store)
            } else if shown == .requests, let member = linkedAccount, !needsSignIn(member),
                      store.vault?.keyChecks?[member.id] != member.join, !passwordOnly(member) {
                SyncApprovalView(store: store, account: member)
            } else {
                Form {
                    sections(shown).disabled(store.busy)
                    #if DEBUG
                    if let code = store.activationDiagnostic {
                        DisclosureGroup(.setupAdvancedShow) {
                            Text(verbatim: code).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                    #endif
                }
            }
        }
        .navigationTitle(shown.title)
        .modifier(chrome(.page(shown)))
    }

    private var unlockForm: some View {
        Form { Button(.siloSyncUnlock) { unlockAttempt = UUID() } }
    }

    private var overview: SyncOverview {
        SyncOverview(store: store, saved: saved, verifiedServer: SyncStore.matchServer)
    }

    private var linkedAccount: SyncAccount? {
        guard let login = saved.first(where: { $0.id == localID }),
              let server = SyncStore.matchServer(login) else { return nil }
        return store.accounts.first {
            $0.server == server && $0.account == login.serverUserId && $0.contains(login.origin)
        }
    }

    @ViewBuilder private func detailsPage(_ server: String, _ login: String, _ epoch: UUID) -> some View {
        if !unlocked {
            unlockForm.modifier(chrome(.details(server, login, epoch)))
        } else if let current = try? AccountStore.shared.account(login, onServer: server),
                  current.epoch == epoch, current.isSignedIn, current.tvOwner == nil {
            AccountDetailView(serverId: server, localAccountId: login, downloads: downloads,
                              originScene: .main, openedFromSync: true)
                .task { await downloads.load(AccountDirectory.shared.accounts) }
        } else {
            Text(.siloSyncReviewAgain)
        }
    }

    private func serverPage(_ id: String) -> some View {
        let summary = overview.servers.first { $0.id == id }
        return Form {
            if !unlocked {
                Button(.siloSyncUnlock) { unlockAttempt = UUID() }
            } else if let summary {
                let group = summary.group
                Section(.siloSyncServerAddress) {
                    ForEach(group.routes, id: \.url) { address in
                        Text(verbatim: address.url).font(.callout).textSelection(.enabled)
                    }
                }
                Section(.accountsTitle) {
                    ForEach(group.accounts) { member in
                        accountRow(member, state: summary.states[member.id] ?? .renew)
                    }
                }
                Button(.siloSyncManageAllLogins(group.name), role: .destructive) {
                    removal = SyncRemovalReview(store: store, members: group.accounts, server: group.id)
                }
                .disabled(store.busy)
            }
        }
        .navigationTitle(unlocked ? Text(verbatim: summary?.group.name ?? "") : Text(.siloSyncManageServers))
        .modifier(chrome(.server(id)))
    }

    /// One account, pushed from the list.
    private func accountPage(_ id: String) -> some View {
        let account = store.accounts.first { $0.id == id }
        return Form {
            if !unlocked {
                Button(.siloSyncUnlock) { unlockAttempt = UUID() }
            } else if let account {
                accountSections(account).disabled(store.busy)
            }
        }
        // A locked sheet names no account, in its title either.
        .navigationTitle(unlocked ? Text(verbatim: account?.username ?? "") : Text(.siloSyncAccounts))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .modifier(chrome(.account(id)))
    }

    private func linkRow(_ to: SyncDestination, _ icon: String) -> some View {
        NavigationLink(value: SyncRoute.page(to)) { Label(to.title, systemImage: icon) }
    }

    @ViewBuilder private func sections(_ shown: SyncDestination) -> some View {
        switch shown {
        case .settings:
            if store.enabled {
                overviewSections(overview)
            } else {
                SyncAttentionSection(store: store, retry: retry)
                previousLogins
                Section {
                    let upgrading = store.vault?.previousLogins != nil
                    if !upgrading {
                        Text(.siloSyncIntro).foregroundStyle(.secondary)
                    } else if !saved.isEmpty {
                        Text(.siloSyncSetupSeparateProfiles).foregroundStyle(.secondary)
                    }
                    if canCreate && (!upgrading || !saved.isEmpty || !store.verifiedAccounts.isEmpty) {
                        Button(.siloSyncTurnOnSync) { enrollingSheet = true }
                    } else if !canCreate {
                        Text(.siloSyncSetupMac)
                    }
                    if store.canReceiveDevice { Button(.siloSyncSignInWithSync) { restoreEntry = .passkey } }
                }
                if !store.accounts.isEmpty {
                    Section { linkRow(.accounts, "person.2") }
                }
                devices
                Section {
                    linkRow(.privacy, "lock")
                    linkRow(.advanced, "gearshape")
                }
            }
        case .advanced:
            advancedSections
        case .privacy:
            SyncPrivacySection(store: store)
        case .leaving:
            exitSections
        case .lost:
            SyncLostDeviceSection(store: store)
        case .accounts:
            if let localID {
                localAccount(localID)
            } else {
                joinedSection
                serverSections(overview)
            }
        case .recovery:
            SyncBackupView(store: store)
        case .join:
            joinSection
        case .options:
            if store.enabled || !store.restoringAccounts.isEmpty { serverSections(overview) }
            if !store.enabled {
                Section {
                    if store.canReceiveDevice { Button(.siloSyncSignInWithSync) { restoreEntry = .passkey } }
                    Button(.siloSyncServices) { services = true }
                }
            }
            #if os(iOS)
            SyncSharedTablet()
            #endif
        case .directSignIn, .requests, .profiles:
            Text(.siloSyncReviewAgain)
        }
    }

    private var devices: some View {
        SyncDevicesSection(store: store, pairTV: { relay = SyncPageLink(code: "", expected: .tv) },
                           receive: { restoreEntry = .pair }, protect: { path.append(.page(.lost)) })
    }

    @ViewBuilder private var previousLogins: some View {
        let missing = (store.vault?.previousLogins ?? []).filter { prior in
            !saved.contains { $0.serverUserId == prior.account && SyncStore.matchServer($0) == prior.server }
        }
        if !missing.isEmpty {
            Section(.siloSyncRestoreReviewTitle) {
                ForEach(missing) { prior in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: prior.label)
                        if let address = prior.address {
                            Text(verbatim: address).font(.caption).foregroundStyle(.secondary)
                        }
                        Button(.accountSignInAgain) { resumePreviousLogin(prior) }
                            .disabled(!router.canOpenSyncAccount)
                    }
                }
            }
        }
    }

    private func resumePreviousLogin(_ prior: SyncPreviousLogin) {
        do {
            guard deviceAuthenticated, router.canOpenSyncAccount, !router.isSigningOut,
                  store.vault?.previousLogins?.contains(prior) == true else { throw SyncFailure.changed }
            let matches = try AccountStore.shared.accounts().filter {
                $0.serverUserId == prior.account && SyncStore.matchServer($0) == prior.server
            }
            guard matches.allSatisfy({ $0.tvOwner == nil && !$0.isSignedIn }) else { throw SyncFailure.changed }
            if let login = matches.first {
                dismiss()
                router.beginSignIn(onServer: login.serverId, renewing: login.id)
            } else {
                // Only prefill an address the person previously reached.
                // The normal setup flow verifies the server before sign-in.
                if let address = prior.address {
                    let entry = ServerRegistry.shared.entry(matching: ServerRegistry.serverId(for: address))
                    if let entry, entry.url != address || (entry.verifiedServerId != nil && entry.verifiedServerId != prior.server) {
                        throw SyncFailure.identity
                    }
                    router.prefillServerSetup(with: address)
                }
                dismiss()
                router.resetToServerSetup()
            }
        } catch { store.failure = error as? SyncFailure ?? .storage }
    }

    @ViewBuilder private func overviewSections(_ summary: SyncOverview) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label(.siloSyncBackupOn, systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                if summary.serverCount > 0 {
                    Text(.siloSyncManageServersReady(count: summary.serverCount, summary.readyCount))
                } else if !summary.servers.isEmpty {
                    Text(.siloSyncManageServerCount(summary.servers.count))
                } else { Text(.siloSyncSetupEmpty) }
            }
            .accessibilityElement(children: .combine)
            if transferNeedsRetry, let remote = store.vault?.remote {
                Text(.siloSyncTransferUnavailable)
                Button(.commonTryAgain) { perform {
                    try SyncPlatformTransfer.store(remote)
                    transferred = try SyncPlatformTransfer.read()
                } }
            }
        }
        SyncAttentionSection(store: store, actions: summary.actions, retry: retry)
        previousLogins
        serverSections(summary)
        devices
        SyncBackupView(store: store)
        Section(.siloSyncManageOptions) {
            linkRow(.profiles, "person.2")
            linkRow(.privacy, "lock")
            linkRow(.advanced, "gearshape")
            linkRow(.leaving, "power")
        }
    }

    @ViewBuilder private var advancedSections: some View {
        SyncConnectedAppsSection(store: store)
        Section(.siloSyncManageBrowser) {
            Button(.siloSyncScanOther, systemImage: "qrcode.viewfinder") { relay = SyncPageLink(code: "") }
            Text(.siloSyncManageTrustedBrowser).foregroundStyle(.secondary)
        }
        Section {
            Button(.siloSyncServices, systemImage: "icloud") { services = true }
            Button(.siloSyncJoin, systemImage: "qrcode.viewfinder") { path.append(.page(.join)) }
            if store.enabled, matchCleanupOwed || (try? store.deviceMatch(saved: logins))?.needsReview == true {
                SyncMatchLink(value: SyncRoute.match).disabled(!router.canOpenSyncAccount)
            }
            if store.enabled { Button(.siloSyncRefresh, action: retry) }
        }
        SyncAttentionSection(store: store, retry: retry)
    }

    private func retry() {
        perform { try await approvalPIN.perform { try await store.reconcile() } }
    }

    @ViewBuilder private var exitSections: some View {
        let access = SyncExitAccess(store: store)
        if !store.canDeleteSync {
            Text(.siloSyncManageCleanup)
            SyncAttentionSection(store: store, retry: retry)
        }
        Section {
            if !access.hasOtherDevice {
                Text(access.canRecover ? LocalizedStringResource.siloSyncManageLastDevice : .siloSyncManageNoBackup)
            }
            if access.canRecover || store.vault?.uncertainDelete != nil {
                Button(.siloSyncTurnOff) { turnOffReview = access }
                    .disabled(!store.canTurnOffSync)
            } else { linkRow(.recovery, "key") }
        } footer: { Text(.siloSyncTurnOffWarning) }
        Section {
            Button(.siloSyncStop) { stopping = true }
            Button(.siloSyncDelete, role: .destructive) { deletion = SyncDeleteReview(store: store) }
        } footer: { Text(.siloSyncManageDeleteScope) }
        .disabled(!store.canDeleteSync || store.vault?.uncertainDelete != nil)
    }

    private func exitActions(_ content: some View) -> some View {
        content
            .alert(localSignOut?.request.title ?? "", isPresented: Binding(
                get: { localSignOut != nil }, set: { if !$0 { localSignOut = nil } }
            ), presenting: localSignOut) { review in
                Button(review.request.confirmTitle, role: .destructive) { signOut(review) }
                Button(review.request.cancelTitle, role: .cancel) {}
            } message: { review in
                if let message = review.request.message { Text(verbatim: message) }
            }
            .sheet(isPresented: $stopping) { SyncExitView(store: store) }
            .confirmationDialog(.siloSyncTurnOff, isPresented: Binding(
                get: { turnOffReview != nil }, set: { if !$0 { turnOffReview = nil } }
            ), titleVisibility: .visible, presenting: turnOffReview) { reviewed in
                Button(.siloSyncTurnOff) {
                    perform {
                        try await SyncAuthPolicy.unlock(locale: locale)
                        if store.vault?.uncertainDelete == nil { try await store.refreshIfAvailable() }
                        guard unlocked, phase != .background, SyncExitAccess(store: store) == reviewed,
                              reviewed.canRecover || store.vault?.uncertainDelete != nil else { throw SyncFailure.changed }
                        try store.turnOffHere()
                    }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { reviewed in
                Text(.siloSyncTurnOffWarning)
                if store.vault?.uncertainDelete != nil { Text(.siloSyncDeleteUncertain) }
                else { Text(reviewed.message(locale: locale)) }
            }
            .sheet(item: $deletion) { review in
                SyncDeleteView(store: store, review: review)
            }
            .sheet(item: $removal) { review in
                SyncRemovalView(store: store, review: review) {
                    removal = nil
                    perform {
                        try await store.refreshIfAvailable()
                        guard unlocked, phase != .background, review.matches(store) else { throw SyncFailure.changed }
                        try await store.removeFromSync(review.members, server: review.server)
                        destination = .settings
                    }
                }
            }
    }

    private func destinations(_ content: some View) -> some View {
        exitActions(content)
            .sheet(isPresented: $services) { SyncServiceEditor { base = $0.store } }
            .sheet(isPresented: $enrollingSheet, onDismiss: {
                try? reloadLogins()
                transferred = try? SyncPlatformTransfer.read()
            }) {
                SyncEnrollmentView(entry: .existingAccounts, store: store, base: base)
            }
            .sheet(item: $restoreEntry, onDismiss: {
                try? reloadLogins()
                transferred = try? SyncPlatformTransfer.read()
            }) { entry in
                SyncRestoreView(store: store, base: base, entry: entry, onReviewAccounts: { destination = .settings })
            }
            .sheet(item: $relay, onDismiss: {
                if reviewingRelay { dismiss() }
            }) { target in
                SyncPairingView(store: store, code: target.code, expected: target.expected)
            }
            .sheet(item: $access) { request in
                SyncGrantView(request: request, store: store)
            }
            .sheet(item: $profileChoice) { account in
                SyncProfilesView(store: store, account: account)
            }
    }

    var body: some View {
        navigation
            .syncPasskeyPINPrompt(approvalPIN)
            .alert(.siloSyncTitle, isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
                Button(.commonDone) { store.failure = nil }
            } message: { Text(errorMessage) }
    }

    private var errorMessage: LocalizedStringResource {
        if store.vault?.uncertainDelete != nil { return .siloSyncDeleteUncertain }
        if store.vault?.pendingRecovery != nil { return .siloSyncRecoveryUnknown }
        if store.failure == .serviceMismatch { return .siloSyncServiceMismatch }
        if store.failure == .changed { return .siloSyncReviewAgain }
        return Self.error(store.failure)
    }

    private var transferNeedsRetry: Bool {
        guard store.usesKeychain, let remote = store.vault?.remote, remote.appSecret != nil else { return false }
        return transferred?.record != remote.record
    }

    private var canCreate: Bool { Self.canCreate(at: base) }

    static func canCreate(at base: String) -> Bool {
        #if os(macOS)
        base != SyncPlatform.hosted
        #else
        true
        #endif
    }

    private var matchPage: some View {
        Form {
            if unlocked {
                matchSection.disabled(store.busy)
            } else {
                Button(.siloSyncUnlock) { unlockAttempt = UUID() }
            }
        }
        .navigationTitle(Text(.accountsTitle))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .modifier(chrome(.match))
        .task(id: unlocked) {
            guard unlocked else { return }
            await store.runWhenIdle {
                try await AccountSessions.resumeMatchCleanup()
                try reloadLogins()
                matchReview = try await store.readDeviceMatch()
            }
            if unlocked && !Task.isCancelled { matchLoaded = true }
        }
        .onDisappear {
            matchReview = nil
            matchLoaded = false
        }
    }

    @ViewBuilder private var matchSection: some View {
        if let review = matchReview {
            let remaining = store.restoringAccounts.filter { member in
                review.add.contains { $0.id == member.id && $0.join == member.join } &&
                    store.vault?.restoration?[member.id]?.status != .connected
            }
            let needsSignIn = !review.blocked && !remaining.isEmpty && remaining.count == review.add.count
            if needsSignIn {
                signInForMatch(remaining)
            }
            SyncMatchSummary(review: review, needsSignIn: needsSignIn) {
                matchReview = nil
                perform {
                    guard router.canOpenSyncAccount else { throw SyncFailure.changed }
                    try await store.restoreForMatch(review)
                    matchReview = try await store.readDeviceMatch()
                }
            } remove: {
                confirmRemoval(review)
            }
            .disabled(!router.canOpenSyncAccount)
        } else if !matchLoaded || store.busy {
            ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
        }
        if matchLoaded && !store.busy && (matchReview == nil || matchReview?.blocked == true) {
            Button(.commonTryAgain) {
                matchReview = nil
                perform {
                    try await AccountSessions.resumeMatchCleanup()
                    try reloadLogins()
                    matchReview = try await store.readDeviceMatch()
                }
            }
        }
    }

    private func signInForMatch(_ accounts: [SyncAccount]) -> some View {
        SyncRestoreSection(store: store, members: accounts, direct: directSignIn) { account in
            matchReview = nil
            perform {
                try await store.introduce(account)
                matchReview = try await store.readDeviceMatch()
            }
        }
        .disabled(!router.canOpenSyncAccount)
    }

    private func confirmRemoval(_ review: SyncDeviceMatch) {
        matchReview = nil
        perform {
            guard review.canRemove, router.canOpenSyncAccount, !router.isSigningOut,
                  try await store.readDeviceMatch() == review, unlocked, phase == .active,
                  router.canOpenSyncAccount else { throw SyncFailure.changed }
            let snapshot = try AccountStore.shared.accounts()
            let ids = Set(review.remove.map(\.id))
            let active = AuthService.shared.openAccount
            let kept = snapshot.filter { login in review.keep.contains { $0.id == login.id && $0.epoch == login.epoch } }
            guard let login = kept.first(where: { $0.id == active?.id }) ?? kept.first,
                  try store.deviceMatch(saved: snapshot) == review else { throw SyncFailure.changed }
            let switching = active?.id != login.id
            if switching {
                router.isReceivingCompanionSetup = true
                defer { router.isReceivingCompanionSetup = false }
                try await router.openAccount(login.id, onServer: login.serverId)
            }
            try await AccountSessions.matchSync(ids, snapshot: snapshot, keeping: login) {
                guard try await store.readDeviceMatch() == review else { throw SyncFailure.changed }
                guard unlocked, phase == .active, router.canOpenSyncAccount, !router.isSigningOut,
                      AuthService.shared.openAccount?.epoch == login.epoch,
                      try store.deviceMatch(saved: AccountStore.shared.accounts()) == review else {
                    throw SyncFailure.changed
                }
            }
            matchReview = try store.deviceMatch(saved: AccountStore.shared.accounts())
            if switching { dismiss() }
        }
    }

    private var joinSection: some View {
        Section {
            if let app = try? SyncGrantRequest(link) {
                Label(.siloSyncThirdParty, systemImage: "app.badge")
                Text(verbatim: app.name)
                Button(.siloSyncAllowApp) { access = app }
            } else if let join {
                joinButton(join)
            } else {
                TextField(AppLanguage.string(.siloSyncJoinField), text: $link)
                    .autocorrectionDisabled()
                    .privacySensitive()
                #if os(iOS)
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    Button(.siloSyncScan, systemImage: "qrcode.viewfinder") { scanning = true }
                }
                #endif
                if !link.isEmpty { Text(.siloSyncInvalid).foregroundStyle(.secondary) }
                DisclosureGroup(.siloSyncManualCode) {
                    TextField(AppLanguage.string(.siloSyncServerAddress), text: $typedAddress)
                        .autocorrectionDisabled()
                    SecureField(AppLanguage.string(.siloSyncAppCode), text: $appCode).autocorrectionDisabled()
                    if let entered = try? SyncJoin(server: typedAddress, appCode: appCode) {
                        joinButton(entered)
                    } else if !appCode.isEmpty && !typedAddress.isEmpty { Text(.siloSyncInvalid) }
                }
            }
        } header: { Text(.siloSyncJoin) } footer: {
            if join == nil && link.isEmpty { Text(.siloSyncJoinHelp) }
        }
    }

    @ViewBuilder private func localAccount(_ id: String) -> some View {
        if let login = saved.first(where: { $0.id == id }) {
            if let member = linkedAccount {
                accountSections(member)
            } else if store.enabled {
                Section(.siloSyncLocalAccounts) { addLogin(login) }
            } else {
                Text(verbatim: SyncAccount.label(username: login.username, server: login.origin))
                Text(.siloSyncIntro).foregroundStyle(.secondary)
                if canCreate { Button(.siloSyncTurnOnSync) { enrollingSheet = true } }
                else { Button(.siloSyncServices) { services = true } }
            }
        } else { Text(.accountSignInAgain) }
    }

    private func addLogin(_ local: Account, canSignOut: Bool = false) -> some View {
        let name = ServerRegistry.shared.entry(matching: local.serverId)?.displayName ?? local.origin
        let actions = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 16))
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: SyncAccount.label(username: local.username, server: name))
            if let server = SyncStore.matchServer(local), let user = local.serverUserId,
               store.vault?.pending[server + "/" + user] != nil {
                Text(.siloSyncPendingChanges).font(.callout).foregroundStyle(.secondary)
            } else if canSignOut, let server = SyncStore.matchServer(local) {
                actions {
                    SyncAddLoginButton(login: local, unlocked: deviceAuthenticated)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    Button(role: .destructive) {
                        reviewSignOut(SyncLoginSelection(local), server: server)
                    } label: {
                        Text(.settingsAccountsSignOut).frame(minHeight: 44)
                    }
                    .disabled(!router.canOpenSyncAccount)
                    .accessibilityHint(Text(verbatim: SyncAccountLabel(login: local).description))
                }
                .buttonStyle(.borderless)
            } else {
                SyncAddLoginButton(login: local, unlocked: deviceAuthenticated)
            }
        }
    }

    private func reviewSignOut(_ login: SyncLoginSelection, server: String) {
        perform {
            let request = await router.signOutRequest(account: login.id, onServer: login.server,
                                                     originScene: router.settingsScene ?? .main)
            let review = SyncLocalSignOut(login: login, deployment: server, request: request)
            guard canSignOut(review) else { throw SyncFailure.changed }
            localSignOut = review
        }
    }

    private func canSignOut(_ review: SyncLocalSignOut) -> Bool {
        guard unlocked, deviceAuthenticated, phase == .active, router.canOpenSyncAccount,
              !router.isSigningOut, router.pendingRemoval == nil,
              let login = try? AccountStore.shared.account(review.login.id, onServer: review.login.server)
        else { return false }
        return review.matches(login, store: store, verifiedServer: SyncStore.matchServer(login))
    }

    private func signOut(_ review: SyncLocalSignOut) {
        guard !store.busy, canSignOut(review) else { store.failure = .changed; return }
        router.perform(review.request)
    }

    @ViewBuilder private func serverSections(_ summary: SyncOverview) -> some View {
        if !summary.servers.isEmpty {
            Section(.siloSyncManageServers) {
                ForEach(summary.servers) { item in
                    NavigationLink(value: SyncRoute.server(item.id)) {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.group.name).font(.headline)
                                if summary.servers.contains(where: { $0.id != item.id && $0.group.name == item.group.name }),
                                   let first = item.group.routes.first {
                                    Text(verbatim: first.url).font(.caption).foregroundStyle(.secondary)
                                }
                                if !item.group.accounts.isEmpty {
                                    Text(verbatim: item.group.accounts.map(\.username).formatted(.list(type: .and)))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                Text(item.label).font(.caption)
                                    .foregroundStyle(item.states.isEmpty ? Color.secondary : item.ready ? .green : .orange)
                            }
                        } icon: { Image(systemName: "server.rack") }
                    }
                }
            }
        }
        if store.enabled && !summary.local.isEmpty {
            Section(.siloSyncManageOnlyHere(DeviceNoun.current)) {
                ForEach(summary.local) { addLogin($0, canSignOut: true) }
            }
        }
    }

    @ViewBuilder private var joinedSection: some View {
        if let account = joined?.current(in: store.verifiedAccounts) {
            Section(.siloSyncAccountAdded) {
                Text(verbatim: account.displayLabel)
                #if os(iOS)
                if !store.pairedTVs.isEmpty { SyncTVInviteMenu(store: store, account: account) }
                #endif
                Button(.siloSyncConnect) { perform { try await open([account]) } }
                    .disabled(!router.canOpenSyncAccount)
                Button(.siloSyncSetupLater) { self.joined = nil }
            }
        }
    }

    private func needsSignIn(_ account: SyncAccount) -> Bool {
        store.vault?.unverified?[account.id] == account.join
    }

    private func accountRow(_ account: SyncAccount, state: SyncOverview.State) -> some View {
        NavigationLink(value: SyncRoute.account(account.id)) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: account.username)
                Text(state.label).font(.caption).foregroundStyle(state.usableHere ? Color.green : Color.orange)
            }
        }
    }

    private func passwordOnly(_ account: SyncAccount) -> Bool {
        store.servers.first { $0.mergeText("server_id") == account.server }?.mergeText("sign_in") == "password"
    }

    @ViewBuilder private func accountSections(_ account: SyncAccount) -> some View {
        let valid = !needsSignIn(account) && store.vault?.keyChecks?[account.id] != account.join
        let login = saved.first {
            $0.serverUserId == account.account && account.contains($0.origin) && SyncStore.matchServer($0) == account.server
        }
        let status = store.restoreStatus(for: account)
        let unfinished = status != nil && status != .connected
        let state = overview.servers.first { $0.id == account.server }?.states[account.id]
        let direct = state?.requiresDirectSignIn == true
        Section {
            if state == .signedInHere {
                Label(.siloSyncManageSignedInHere(DeviceNoun.current), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(.siloSyncManageAddressSignIn).foregroundStyle(.secondary)
            } else if let status, unfinished {
                Text(status.message).foregroundStyle(.secondary)
            } else if direct {
                Text(.siloSyncRestoreManual).foregroundStyle(.secondary)
            }
            if valid && !passwordOnly(account) && (!unfinished || status?.canRetry == true) {
                Button(unfinished ? .commonTryAgain : .siloSyncConnect) {
                    perform {
                        guard status == store.restoreStatus(for: account) else { throw SyncFailure.changed }
                        if status?.canRetry == true {
                            if let failure = try await store.introduce(account) { throw failure }
                        } else {
                            if store.restoredLogin(account, saved: saved, verifiedServer: SyncStore.matchServer) == nil {
                                try await store.newSession(synced: account)
                            }
                            try await open([account])
                        }
                    }
                }
                .disabled(!router.canOpenSyncAccount)
                if store.canRetryWithPasskey(account) {
                    SyncPasskeyRetryButtons { key in
                        perform {
                            if let failure = try await store.retryWithPasskey(account, securityKey: key) { throw failure }
                        }
                    }
                    .disabled(!router.canOpenSyncAccount)
                }
            }
            if direct || (login == nil && (status == nil || status?.canSignInDirectly == true || status == .connected)) {
                Button(.siloSyncDirectSignIn) { directSignIn(account) }.disabled(!router.canOpenSyncAccount)
            }
            if let login, let epoch = login.epoch, localID == nil {
                NavigationLink(value: SyncRoute.details(login.serverId, login.id, epoch)) {
                    Label(.siloSyncManageDetails, systemImage: "person.crop.circle")
                }
            }
            if let login, !valid, status != .denied && status != .approval {
                SyncAddLoginButton(login: login, unlocked: deviceAuthenticated)
            }
        } header: { Text(verbatim: account.displayLabel) }
        SyncAccountAccessSection(store: store, members: [account])
        if valid && (state?.usableHere == true || account.consent == true || SyncProfileAttention.shared.contains(account)) {
            Section {
                Button { profileChoice = account } label: {
                    LabeledContent {
                        Text(account.consent == true ? .siloSyncProfilesShared : .siloSyncProfilesSeparate)
                    } label: { Text(.accountProfiles) }
                }
            } footer: {
                if account.consent != true { Text(.siloSyncManageProfilesOptional) }
            }
        }
        #if os(iOS)
        if valid && !store.pairedTVs.isEmpty {
            Section { SyncTVInviteMenu(store: store, account: account) }
        }
        #endif
        Section {
            Button(.siloSyncRemoveAccount, role: .destructive) {
                removal = SyncRemovalReview(store: store, members: [account], server: nil)
            }
        }
    }

    @ViewBuilder private func joinButton(_ join: SyncJoin) -> some View {
        Text(verbatim: join.address).textSelection(.enabled)
        Button(.siloSyncJoin) {
            perform {
                guard let scope = try await store.newSession(link: join),
                      let account = store.accounts.first(where: { $0.id == scope && $0.contains(join.address) })
                else { throw SyncFailure.changed }
                link = ""
                appCode = ""
                typedAddress = ""
                joined = SyncJoinReview(account)
                destination = .accounts
            }
        }
    }

    private func open(_ accounts: [SyncAccount]) async throws {
        guard unlocked, phase == .active, router.canOpenSyncAccount, !Task.isCancelled else { return }
        let logins = try Self.personalLogins()
        guard !accounts.isEmpty else { return }
        guard let local = store.firstRestoredLogin(accounts, saved: logins, verifiedServer: {
            guard let entry = ServerRegistry.shared.entry(matching: $0.serverId),
                  entry.url == $0.origin else { return nil }
            return entry.verifiedServerId
        }) else { throw SyncFailure.changed }
        router.isReceivingCompanionSetup = true
        defer { router.isReceivingCompanionSetup = false }
        try await router.openAccount(local.localAccountId, onServer: local.serverId)
        guard AuthService.shared.openAccount?.epoch == local.epoch else { throw SyncFailure.changed }
        dismiss()
    }

    static func personalLogins() throws -> [Account] {
        try AccountStore.shared.accounts().filter {
            $0.isSignedIn && $0.tvOwner == nil && $0.serverUserId != nil && (try? SyncWireAddress.typed($0.origin)) != nil
        }
    }

    private func reloadLogins() throws {
        logins = try AccountStore.shared.accounts()
        saved = try Self.personalLogins()
        matchCleanupOwed = try AccountStore.shared.loadIndex()?.pendingMatchCleanup?.isEmpty == false
    }

    private func routeRelay() {
        reviewingRelay = true
        relay = SyncPageLink(code: link)
        link = ""
    }

    private func unlock() async {
        do { try store.load() }
        catch { store.failure = error as? SyncFailure ?? .storage; return }
        let bypass = SyncAuthPolicy.canBypassSettingsUnlock(
            root: root,
            pathEmpty: path.isEmpty,
            isRelayLink: link.hasPrefix(SyncRelay.prefix),
            hasResume: false,
            hasSelection: false,
            store: store
        )
        if bypass {
            unlocked = true
        } else {
            do { try await SyncAuthPolicy.unlock(locale: locale) }
            catch is CancellationError { return }
            catch { store.failure = error as? SyncFailure ?? .unavailable; return }
            guard !Task.isCancelled, phase != .background else { return }
            deviceAuthenticated = true
        }
        guard !Task.isCancelled, phase != .background else { return }
        await store.runWhenIdle {
            guard phase != .background else { throw CancellationError() }
            try reloadLogins()
            try store.reconcileRestoreSignIns(saved, verifiedServer: SyncStore.matchServer)
            transferred = try? SyncPlatformTransfer.read()
            unlocked = true
            let initial = automaticAction
            automaticAction = false
            if link.hasPrefix(SyncRelay.prefix) {
                routeRelay()
            } else if initial, destination == .directSignIn {
                guard let member = linkedAccount else { throw SyncFailure.changed }
                directSignIn(member)
            } else if store.shouldReadOnOpen, destination == .settings {
                try await store.reconcile()
            }
            try reloadLogins()
        }
    }

    private func directSignIn(_ account: SyncAccount) {
        do {
            try store.beginDirectSignIn(account, localID: localID, router: router, dismiss: { dismiss() })
        } catch { store.failure = error as? SyncFailure ?? .storage }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            await store.run {
                guard unlocked else { throw CancellationError() }
                if !deviceAuthenticated {
                    let bypassAction = SyncAuthPolicy.canBypassDeviceUnlockForInitialEnrollment(store: store) ||
                        (destination == .join && !store.enabled && !link.hasPrefix(SyncRelay.prefix))
                    if !bypassAction {
                        try await SyncAuthPolicy.unlock(locale: locale)
                        guard unlocked, phase != .background else { throw CancellationError() }
                        deviceAuthenticated = true
                    }
                }
                try await action()
                try reloadLogins()
            }
        }
    }

    static func error(_ failure: SyncFailure?) -> LocalizedStringResource {
        switch failure {
        case .personKeyConflict: .siloSyncReplacePersonKeyTitle
        case .identity, .changed: .siloSyncIdentityError
        case .malformed, .server(401), .server(404): .siloSyncInvalid
        case .sessionCannotManageKeys: .settingsSignInSessionCannotChange
        case .primaryRequired: .menuSwitchProfile
        case .profilePINRequired: .siloSyncRequestPIN
        case .server(403): .errorPermissionDenied
        case .tooLarge: .siloSyncFull
        case .storage: .siloSyncStorageError
        case .diagnosticsCleanup: .diagnosticsNoticeDeleteFailed
        case .pairExpired: .siloSyncPairExpired
        case .approvalRequired: .siloSyncApproval
        case .providerUnavailable: .signInProviderReasonUnavailable
        case .providerDenied: .signInProviderReasonNotPermitted
        case .approvalDenied: .signInTvErrorDeclined
        case .providerRenewal: .siloSyncProviderRenewal
        case .renewSignIn: .accountSignInAgain
        case .serverKeyChanged: .siloSyncServerKeyChanged
        case .serviceMismatch: .siloSyncServiceMismatch
        case .signatureInvalid: .siloSyncIdentityError
        case .appCheckRequired: .siloSyncAppCheckRequired
        case .legacySync: .siloSyncPreviousSetup
        case .unsupported: .siloSyncUnsupported
        default: .siloSyncError
        }
    }
}

private struct SyncPageChrome: ViewModifier {
    let hidesBack: Bool
    let busy: Bool
    let done: () -> Void

    func body(content: Content) -> some View {
        content
            .formStyle(.grouped)
            .navigationBarBackButtonHidden(hidesBack)
            .toolbar {
                ToolbarItem(placement: Self.donePlacement) {
                    Button(.commonDone, action: done).disabled(busy)
                }
                if busy { ToolbarItem(placement: .primaryAction) { ProgressView() } }
            }
    }

    // On a Mac sheet the confirmation action answers Return, which would close
    // a form someone is typing in. On iOS the leading side belongs to Back.
    #if os(macOS)
    private static let donePlacement = ToolbarItemPlacement.cancellationAction
    #else
    private static let donePlacement = ToolbarItemPlacement.confirmationAction
    #endif
}

#if os(iOS)
struct SyncScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCode) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                 isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private var onCode: ((String) -> Void)?
        init(_ onCode: @escaping (String) -> Void) { self.onCode = onCode }
        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                if case .barcode(let barcode) = item, let code = barcode.payloadStringValue {
                    onCode?(code)
                    onCode = nil
                }
            }
        }
    }
}
#endif
#endif
