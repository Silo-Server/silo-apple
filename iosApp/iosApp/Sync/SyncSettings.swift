#if !os(tvOS)
import LocalAuthentication
import SwiftUI
#if os(iOS)
import VisionKit
#endif

enum SyncDestination: String, Identifiable {
    case settings, accounts, devices, join, options, receive, transfer, enroll, recovery, advanced
    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .accounts: .siloSyncAccounts
        case .devices: .siloSyncDevicesTitle
        case .join: .siloSyncJoin
        case .options: .siloSyncMoreOptions
        case .receive: .siloSyncUseAnotherDevice
        case .transfer: .siloSyncOpenTransferred
        case .recovery: .siloSyncRecoveryKit
        case .enroll: .siloSyncSetupReview
        case .advanced: .siloSyncTurnOffTitle
        default: .siloSyncTitle
        }
    }
}

/// One page on the sheet's stack. Every pushed page is a value here, so the
/// path alone says what is showing and code can change it safely.
enum SyncRoute: Hashable {
    case page(SyncDestination)
    case account(String)
    case approvals(String)
    case match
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
                    Text(.siloSyncSetupOffer).font(.headline)
                    Text(.siloSyncIntro)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        enrolling = true
                    } label: {
                        Text(.siloSyncEnable)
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
                    if !store.attention.isEmpty {
                        Text(.siloSyncAttention)
                    } else {
                        Text(store.enabled ? LocalizedStringResource.settingsOn : .settingsOff)
                    }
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
    @State private var store = SyncStore.shared
    @State private var base = SyncServices.selected.store
    @State private var services = false
    @State private var enrollingSheet = false
    @State private var restoringSheet = false
    @State private var deviceAuthenticated = false
    @State private var link: String
    @State private var password = ""
    @State private var kit = ""
    @State private var deletionVersion: Int?
    @State private var replacedLogin: Account?
    @State private var path = [SyncRoute]()
    @State private var receiving = false
    @State private var received = false
    @State private var automaticAction = true
    @State private var unlockAttempt: UUID? = UUID()
    @State private var chosen = Set<String>()
    @State private var enrollmentFailure: SyncEnrollmentFailure?
    private let resume: SyncEnrollmentResume?
    private let selected: SyncLoginSelection?
    private let root: SyncDestination
    private let localID: String?
    @State private var offeredKit = false
    @State private var confirmSkip = false
    @State private var matchReview: SyncDeviceMatch?
    @State private var matchLoaded = false
    @State private var appCode = ""
    @State private var typedAddress = ""
    @State private var scanKit = false
    @State private var transferred: SyncPlatformTransfer.Item?
    @State private var profileQueue = [SyncAccount]()
    @State private var passkeyProblem = false
    @State private var turningOff = false
    @State private var stopping = false
    @State private var unlocked = false
    @State private var saved = [Account]()
    @State private var logins = [Account]()
    @State private var matchCleanupOwed = false
    @State private var verifying: Account?
    @State private var mainPIN = ""
    @State private var profileChoice: SyncAccount?
    @State private var removing: SyncAccount?
    @State private var removingServer: SyncServerGroup?
    @State private var scanning = false
    @State private var access: SyncGrantRequest?
    @State private var relay: SyncPageLink?
    @State private var reviewingRelay = false
    @State private var joined: SyncJoinReview?

    init(link: String = "", destination: SyncDestination = .settings,
         selected: SyncLoginSelection? = nil, resume: SyncEnrollmentResume? = nil, localID: String? = nil) {
        self.resume = resume
        self.localID = localID
        _link = State(initialValue: link)
        self.selected = selected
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

    /// Back is hidden while a page can't be left. A join or setup form is done
    /// once passed, so the first page over one hides it too; deeper pages don't.
    private func hidesBack(_ route: SyncRoute) -> Bool {
        offeredKit || store.busy || !unlocked || (path.first == route && (root == .join || root == .enroll))
    }

    private func chrome(_ route: SyncRoute) -> SyncPageChrome {
        SyncPageChrome(hidesBack: hidesBack(route), busy: store.busy) {
            if offeredKit {
                if store.hasPasskey || store.hasRecovery { offeredKit = false; dismiss() }
                else { confirmSkip = true }
            } else { dismiss() }
        }
    }

    private func title(_ shown: SyncDestination) -> LocalizedStringResource {
        if shown == .recovery && !offeredKit { return .siloSyncSecurity }
        if shown == .options && root == .settings { return .siloSyncExisting }
        return shown.title
    }

    private var navigation: some View {
        destinations(NavigationStack(path: $path) {
            form(root)
                .navigationDestination(for: SyncRoute.self) { route in
                    switch route {
                    case .page(let page): form(page)
                    case .account(let id): accountPage(id)
                    case .approvals(let id): approvalsPage(id)
                    case .match: matchPage
                    }
                }
        })
        .confirmationDialog(.siloSyncSkipKit, isPresented: $confirmSkip, titleVisibility: .visible) {
            Button(.siloSyncSetupLater) { offeredKit = false; dismiss() }
            Button(.commonCancel, role: .cancel) {}
        } message: { Text(.siloSyncSkipWarning) }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                SyncScanner { value in
                    if scanKit {
                        if Self.isKit(value) { kit = value } else { store.failure = .malformed }
                    } else if (try? SyncJoin(value)) != nil {
                        link = value
                    } else {
                        link = ""
                        store.failure = .malformed
                    }
                    scanning = false
                }
                .navigationTitle(scanKit ? LocalizedStringResource.siloSyncScanRecovery : .siloSyncScan)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { scanning = false } } }
            }
        }
        #endif
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 570)
        #endif
        .interactiveDismissDisabled(store.busy || offeredKit)
        .onChange(of: store.failure) { _, failure in
            if failure == nil { enrollmentFailure = nil }
        }
        // An account's pages leave with it, whichever page the sheet opened on.
        .onChange(of: Set(store.accounts.map(\.id))) { _, present in
            path.removeAll { route in
                switch route {
                case .account(let id), .approvals(let id): !present.contains(id)
                case .page, .match: false
                }
            }
        }
        .onChange(of: path) { _, updated in
            mainPIN = ""
            verifying = nil
            if !updated.isEmpty && !deviceAuthenticated {
                unlocked = false
                unlockAttempt = UUID()
            }
        }
        .onChange(of: store.enabled) { _, enabled in
            if !enabled {
                offeredKit = false
                destination = .settings
                transferred = try? SyncPlatformTransfer.read()
            }
        }
        .onChange(of: store.vault?.remote?.appSecret) { _, _ in
            if unlocked && store.usesKeychain { transferred = try? SyncPlatformTransfer.read() }
        }
        .syncAccountReview(store: store, unlocked: unlocked, active: !enrollingSheet && !restoringSheet)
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
                mainPIN = ""
                verifying = nil
                password = ""
                kit = ""
                store.recoveryCode = nil
                appCode = ""
                link = ""
                transferred = nil
                replacedLogin = nil
            }
        }
    }

    private func form(_ shown: SyncDestination) -> some View {
        Form {
            if unlocked {
                sections(shown).disabled(store.busy)
                #if DEBUG
                if let code = store.activationDiagnostic {
                    DisclosureGroup(.setupAdvancedShow) {
                        Text(verbatim: code).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                #endif
            } else {
                Button(.siloSyncUnlock) { unlockAttempt = UUID() }
            }
        }
        .navigationTitle(title(shown))
        .modifier(chrome(.page(shown)))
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

    /// Sign-in requests can be approved here, so a locked sheet shows none of them.
    @ViewBuilder private func approvalsPage(_ id: String) -> some View {
        if !unlocked {
            Form { Button(.siloSyncUnlock) { unlockAttempt = UUID() } }
                .modifier(chrome(.approvals(id)))
        } else if let account = store.accounts.first(where: { $0.id == id }) {
            SyncApprovalView(store: store, account: account)
        }
    }

    private func hubRow(_ title: LocalizedStringResource, systemImage: String, count: Int = 0,
                        to target: SyncDestination) -> some View {
        NavigationLink(value: SyncRoute.page(target)) {
            LabeledContent {
                if count > 0 { Text(count, format: .number) }
            } label: {
                Label(title, systemImage: systemImage)
            }
        }
    }

    @ViewBuilder private func sections(_ shown: SyncDestination) -> some View {
        switch shown {
        case .settings:
            syncSection
            Section {
                hubRow(.accountsTitle, systemImage: "person.2", count: store.accounts.count, to: .accounts)
                hubRow(.siloSyncDevicesTitle, systemImage: "desktopcomputer", count: store.devices.count, to: .devices)
                if store.enabled { hubRow(.siloSyncSecurity, systemImage: "key", to: .recovery) }
            }
            if store.enabled {
                Section { NavigationLink(value: SyncRoute.page(.advanced)) { Text(.siloSyncTurnOffTitle) } }
            }
        case .advanced:
            Group {
                Section {
                    Button(.siloSyncTurnOff) { turningOff = true }
                } footer: { Text(.siloSyncTurnOffWarning) }
                Section {
                    Button(.siloSyncStop) { stopping = true }.disabled(store.vault?.uncertainDelete != nil)
                } footer: { Text(.siloSyncStopWarning) }
                Section {
                    Button(.siloSyncDelete, role: .destructive) { deletionVersion = store.vault?.remote?.version }
                        .disabled(store.vault?.uncertainDelete != nil)
                }
            }
            .disabled(!store.canTurnOffSync)
        case .accounts:
            if let localID {
                localAccount(localID)
            } else {
                joinedSection
                // Opening the match page retries a cleanup an earlier match still owes.
                if store.enabled, matchCleanupOwed || (try? store.deviceMatch(saved: logins))?.needsReview == true {
                    Section {
                        SyncMatchLink(value: SyncRoute.match)
                            .disabled(!router.canOpenSyncAccount)
                    }
                }
                restoreSection
                accountsSection
                SyncProfilesPicker(store: store)
            }
            Section {
                if localID == nil { Button(.siloSyncJoin) { destination = .join } }
                if !store.enabled && canCreate && (localID == nil || saved.contains(where: { $0.id == localID })) {
                    Button(.siloSyncEnable) { destination = .enroll }
                }
            }
        case .devices:
            SyncAddDeviceSection(store: store) { relay = SyncPageLink(code: "") }
            SyncDevicesSection(store: store) { receiving = true }
        case .recovery:
            SyncBackupView(store: store)
        case .join:
            joinSection
        case .options, .transfer, .receive:
            if store.enabled || !store.restoringAccounts.isEmpty {
                restoreSection
                accountsSection
            }
            if !store.enabled {
                Section {
                    if store.canReceiveDevice {
                        Button(.siloSyncReceiveDevice) { receiving = true }
                        if shown != .receive { openingChoices }
                    }
                    Button(.siloSyncServices) { services = true }
                }
            }
            #if os(iOS)
            SyncSharedTablet()
            #endif
        case .enroll:
            Text(.siloSyncIntro).foregroundStyle(.secondary)
            if canCreate {
                SyncSetup(store: store, available: available, verifying: verifying, pin: $mainPIN, chosen: $chosen, confirm: enable) {
                    destination = root == .accounts ? .accounts : .settings
                    verifying = nil
                    mainPIN = ""
                }
            } else { Text(.siloSyncSetupMac) }
            Button(.siloSyncServices) { services = true }
        }
    }

    private func exitActions(_ content: some View) -> some View {
        content
            .sheet(isPresented: $stopping) { SyncExitView(store: store) }
            .confirmationDialog(.siloSyncTurnOff, isPresented: $turningOff, titleVisibility: .visible) {
                Button(.siloSyncTurnOff) { perform { try store.turnOffHere() } }
                Button(.commonCancel, role: .cancel) {}
            } message: { Text(.siloSyncTurnOffWarning) }
            .confirmationDialog(.siloSyncDelete, isPresented: Binding(
                get: { deletionVersion != nil }, set: { if !$0 { deletionVersion = nil } }),
                titleVisibility: .visible, presenting: deletionVersion) { version in
                Button(.siloSyncDeleteConfirm, role: .destructive) {
                    perform { try await store.delete(expectedVersion: version) }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { _ in
                Text(verbatim: store.accounts.map(\.displayLabel).joined(separator: "\n"))
                Text(.siloSyncDeletePrompt)
            }
    }

    private func removals(_ content: some View) -> some View {
        exitActions(content)
            .confirmationDialog(.siloSyncRemoveAccount, isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing) { account in
                Button(.siloSyncRemoveAccount, role: .destructive) {
                    perform { try await store.removeFromSync(account) }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { account in
                Text(verbatim: account.displayLabel)
                Text(.siloSyncRemovePrompt)
            }
            .confirmationDialog(.accountsRemoveServer, isPresented: Binding(
                get: { removingServer != nil }, set: { if !$0 { removingServer = nil } }),
                titleVisibility: .visible, presenting: removingServer) { group in
                Button(.accountsRemoveServer, role: .destructive) {
                    perform { try await store.removeFromSync(group.accounts, server: group.id) }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { group in
                Text(verbatim: ([group.name] + group.accounts.map(\.displayLabel)).joined(separator: "\n"))
                Text(.siloSyncRemoveServerWarning)
            }
    }

    private func destinations(_ content: some View) -> some View {
        removals(content)
            .sheet(isPresented: $services) { SyncServiceEditor { base = $0.store } }
            .sheet(isPresented: $enrollingSheet, onDismiss: {
                try? reloadLogins()
                transferred = try? SyncPlatformTransfer.read()
            }) {
                SyncEnrollmentView(entry: .existingAccounts, store: store, base: base)
            }
            .sheet(isPresented: $restoringSheet, onDismiss: {
                try? reloadLogins()
                transferred = try? SyncPlatformTransfer.read()
            }) {
                SyncRestoreView(store: store, base: base)
            }
            .sheet(item: $relay, onDismiss: {
                if reviewingRelay { dismiss() }
            }) { target in
                SyncPairingView(store: store, code: target.code, expected: nil)
            }
            .sheet(isPresented: $receiving, onDismiss: {
                if received {
                    received = false
                    Task { await store.runWhenIdle {
                        guard unlocked, phase != .background else { throw CancellationError() }
                        try await finishRestore()
                        try reloadLogins()
                    } }
                }
            }) {
                SyncDeviceReceiver(completed: { received = true }, store: store, base: base)
            }
            .sheet(item: $access) { request in
                SyncGrantView(request: request, store: store)
            }
            .sheet(item: $profileChoice, onDismiss: showNextProfile) { account in
                SyncProfilesView(store: store, account: account)
            }
            .confirmationDialog(.siloSyncReplacePersonKeyTitle, isPresented: Binding(
                get: { replacedLogin != nil }, set: { if !$0 { replacedLogin = nil } }),
                titleVisibility: .visible, presenting: replacedLogin) { login in
                Button(.siloSyncReplacePersonKeyTitle, role: .destructive) {
                    perform { try await enroll(login, replacing: true) }
                }
                Button(.commonCancel, role: .cancel) { mainPIN = "" }
            } message: { login in
                Text(verbatim: SyncAccount.label(username: login.username, server: login.origin))
                Text(.siloSyncReplacePersonKeyPrompt)
            }
    }

    var body: some View {
        navigation
            .alert(.siloSyncTitle, isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
                if let local = enrollmentFailure?.renewal {
                    Button(.accountSignInAgain) {
                        store.failure = nil
                        enrollmentFailure = nil
                        dismiss()
                        let remaining = available.filter { chosen.contains($0.id) && $0.id != local.id }
                        let profiles = Dictionary(profileQueue.map { ($0.id, $0.join) }, uniquingKeysWith: { _, last in last })
                        router.beginSyncRenewal(.init(login: local,
                            remaining: remaining.map(SyncLoginSelection.init), profiles: profiles))
                    }
                    .disabled(!router.canOpenSyncAccount)
                    Button(.commonCancel, role: .cancel) { enrollmentFailure = nil; store.failure = nil }
                } else {
                    Button(.commonDone) { store.failure = nil }
                }
            } message: {
                if let enrollmentFailure {
                    Text(verbatim: enrollmentFailure.label + "\n" + AppLanguage.string(errorMessage))
                } else { Text(errorMessage) }
            }
    }

    private var errorMessage: LocalizedStringResource {
        if store.vault?.uncertainDelete != nil { return .siloSyncDeleteUncertain }
        if store.vault?.pendingRecovery != nil { return .siloSyncRecoveryUnknown }
        if store.failure == .serviceMismatch { return .siloSyncServiceMismatch }
        if passkeyProblem { return .siloSyncPasskeyAlternative }
        if store.failure == .changed { return .siloSyncReviewAgain }
        return Self.error(store.failure)
    }

    private var available: [Account] {
        let logins = store.availableLogins(saved)
        guard let localID else { return logins }
        return logins.filter { $0.id == localID }
    }

    private var upToDate: Bool {
        store.succeeded && !store.accounts.isEmpty && store.attention.isEmpty &&
            !store.restoringAccounts.contains { store.vault?.restoration?[$0.id]?.status != .connected }
    }

    @ViewBuilder private var syncSection: some View {
        let transfer = store.usesKeychain ? store.vault.map { SyncPlatformTransfer.status(in: $0, saved: transferred) } ?? .none : .none
        let retry = transfer == .needsWrite || transfer == .rotating
        let unavailable = retry || transfer == .unavailable
        SyncAttentionSection(store: store) { perform { try await store.reconcile() } }
        if !store.enabled {
            Section {
                Text(.siloSyncIntro).foregroundStyle(.secondary)
                #if os(macOS)
                if base == SyncPlatform.hosted { Text(.siloSyncSetupMac) }
                #endif
                if canCreate {
                    Button(.siloSyncEnable) {
                        if available.isEmpty { destination = .enroll }
                        else { enrollingSheet = true }
                    }
                }
                Button(.siloSyncExisting) { restoringSheet = true }
                // A Mac on the hosted service can't start a list. Its own service can.
                if !canCreate { Button(.siloSyncServices) { perform { services = true } } }
            }
        } else if store.attention.isEmpty || unavailable {
            Section {
                if unavailable {
                    Text(.siloSyncTransferUnavailable)
                } else if upToDate {
                    Label(.siloSyncReady, systemImage: "checkmark.circle")
                } else if store.attention.isEmpty {
                    Text(.siloSyncIntro).foregroundStyle(.secondary)
                }
                if retry, let remote = store.vault?.remote {
                    Button(.commonTryAgain) { perform {
                        try await store.retryTransfer(for: remote)
                        transferred = try SyncPlatformTransfer.read()
                    } }
                }
            }
        }
    }

    private var canCreate: Bool { Self.canCreate(at: base) }

    static func canCreate(at base: String) -> Bool {
        #if os(macOS)
        base != SyncPlatform.hosted
        #else
        true
        #endif
    }

    private func enable(_ choices: [Account]) {
        perform { try await enableSync(choices) }
    }

    private func enableSync(_ choices: [Account]) async throws {
        for login in choices { try await enroll(login, queueChoice: true) }
        verifying = nil
        mainPIN = ""
        try await store.enable(at: base)
        transferred = try? SyncPlatformTransfer.read()
        destination = .recovery
        offeredKit = true
        UserDefaults.standard.set(true, forKey: SyncFirstWatch.offered)
        UserDefaults.standard.set(true, forKey: SyncLaunchOffer.offered)
        showNextProfile()
    }

    @ViewBuilder private var openingChoices: some View {
        if let transferred {
            if transferred.store == base {
                Button(.siloSyncOpenTransferred) {
                    perform { try await store.openTransferred(transferred); try await finishRestore() }
                }
            } else { Text(.siloSyncServiceMismatch) }
        }
        Button(.siloSyncUsePasskey) {
            perform {
                do { try await store.usePasskey(store: base) }
                catch { passkeyProblem = true; throw error }
                try await finishRestore()
            }
        }
        DisclosureGroup(.siloSyncRestore) {
            Text(.siloSyncRecoverInfo).foregroundStyle(.secondary)
            SecureField(AppLanguage.string(.siloSyncRecoveryCode), text: $kit).autocorrectionDisabled()
            #if os(iOS)
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                Button(.siloSyncScanRecovery, systemImage: "qrcode.viewfinder") { scanKit = true; scanning = true }
            }
            #endif
            SecureField(AppLanguage.string(.siloSyncRecoveryPassword), text: $password)
            Button(.siloSyncRestore) {
                perform {
                    defer { kit = ""; password = "" }
                    let value = kit.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard Self.isKit(value) else { throw SyncFailure.malformed }
                    try await store.recover(item: value, password: password)
                    try await finishRestore()
                }
            }
            .disabled(kit.isEmpty)
        }
    }

    private static func isKit(_ value: String) -> Bool {
        value.hasPrefix("silo-recovery-v1.") || value.hasPrefix("silo-recovery-v2.")
    }

    private func finishRestore() async throws {
        UserDefaults.standard.set(true, forKey: SyncFirstWatch.offered)
        UserDefaults.standard.set(true, forKey: SyncLaunchOffer.offered)
        let setup = router.canResumeSyncSetup
        try await store.introducePending()
        destination = .accounts
        if setup && router.canResumeSyncSetup { try await open(store.connectedRestorations) }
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

    private var restoreSection: some View {
        SyncRestoreSection(store: store, direct: directSignIn) { account in
            perform {
                if try await store.introduce(account) == nil { try await open([account]) }
            }
        }
        .disabled(!router.canOpenSyncAccount)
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
                    Button(.siloSyncScan, systemImage: "qrcode.viewfinder") { scanKit = false; scanning = true }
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
            let server = ServerRegistry.shared.entry(matching: login.serverId)?.verifiedServerId
            if let member = store.accounts.first(where: {
                $0.server == server && $0.account == login.serverUserId && $0.contains(login.origin)
            }) {
                accountSections(member)
            }
            if store.enabled && available.contains(where: { $0.id == id }) {
                Section(.siloSyncLocalAccounts) { addLogin(login) }
            } else if !store.enabled {
                Text(verbatim: SyncAccount.label(username: login.username, server: login.origin))
                Text(.siloSyncIntro).foregroundStyle(.secondary)
                if !canCreate { Button(.siloSyncServices) { services = true } }
            }
        } else { Text(.accountSignInAgain) }
    }

    @ViewBuilder private func addLogin(_ local: Account) -> some View {
        if verifying?.id == local.id {
            SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $mainPIN)
        }
        Button { perform { try await enroll(local) } } label: {
            Label {
                Text(verbatim: SyncAccount.label(username: local.username, server: local.origin))
            } icon: { Image(systemName: "person.badge.plus") }
        }
    }

    @ViewBuilder private var accountsSection: some View {
        if !store.servers.isEmpty {
            ForEach(store.servers.compactMap { SyncServerGroup($0, accounts: store.accounts) }) { group in
                Section {
                    DisclosureGroup {
                        ForEach(group.routes, id: \.url) { address in
                            Text(verbatim: address.url).font(.callout).textSelection(.enabled)
                        }
                        Button(.accountsRemoveServer, role: .destructive) { removingServer = group }
                    } label: { Label { Text(verbatim: group.name) } icon: { Image(systemName: "server.rack") } }
                    ForEach(group.accounts) { accountRow($0) }
                }
            }
        }
        if store.enabled && !available.isEmpty {
            Section(.siloSyncLocalAccounts) {
                ForEach(available) { local in addLogin(local) }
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

    private func accountRow(_ account: SyncAccount) -> some View {
        NavigationLink(value: SyncRoute.account(account.id)) {
            VStack(alignment: .leading) {
                Text(verbatim: account.displayLabel)
                if needsSignIn(account) {
                    Label(.accountSignInAgain, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                } else if account.consent == nil {
                    Label(.siloSyncProfileChoice, systemImage: "person.2")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func profilesValue(_ account: SyncAccount) -> LocalizedStringResource {
        switch account.consent {
        case true: .siloSyncProfilesShared
        case false: .siloSyncProfilesSeparate
        default: .siloSyncProfilesUndecided
        }
    }

    @ViewBuilder private func accountSections(_ account: SyncAccount) -> some View {
        let needsSignIn = needsSignIn(account)
        let password = store.servers.first { $0["server_id"] as? String == account.server }?["sign_in"] as? String == "password"
        Section {
            if needsSignIn { Label(.accountSignInAgain, systemImage: "exclamationmark.triangle") }
            if !needsSignIn && !password {
                Button(.siloSyncConnect) {
                    perform {
                        if store.vault?.restoration?[account.id]?.join == account.join {
                            if let failure = try await store.introduce(account) { throw failure }
                        } else { try await store.newSession(synced: account) }
                        try await open([account])
                    }
                }
                .disabled(!router.canOpenSyncAccount)
            }
            Button(.siloSyncDirectSignIn) { directSignIn(account) }
                .disabled(!router.canOpenSyncAccount)
            if !needsSignIn && !password,
               saved.contains(where: { $0.serverUserId == account.account && account.contains($0.origin) }) {
                NavigationLink(value: SyncRoute.approvals(account.id)) {
                    Label(.siloSyncPendingSignIns, systemImage: "person.badge.clock")
                }
            }
        } header: { Text(verbatim: account.displayLabel) }
        if !needsSignIn {
            Section {
                Button { profileChoice = account } label: {
                    LabeledContent { Text(profilesValue(account)) } label: { Text(.accountProfiles) }
                }
                #if os(iOS)
                if !store.pairedTVs.isEmpty { SyncTVInviteMenu(store: store, account: account) }
                #endif
            }
        }
        Section {
            Button(.siloSyncRemoveAccount, role: .destructive) { removing = account }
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
                if account.consent == nil && hasProfiles { profileChoice = account }
            }
        }
    }

    private func enroll(_ local: Account, replacing: Bool = false, queueChoice: Bool = false) async throws {
        let pin = verifying?.id == local.id ? mainPIN : ""
        mainPIN = ""
        verifying = nil
        enrollmentFailure = nil
        do {
            try await store.newSession(local: local, pin: pin, replacePersonKey: replacing)
            try store.connected(local)
        } catch SyncFailure.personKeyConflict {
            verifying = local
            mainPIN = pin
            replacedLogin = local
            throw CancellationError()
        } catch {
            enrollmentFailure = SyncEnrollmentFailure(local, error: error)
            if error as? SyncFailure == .profilePINRequired { verifying = local }
            throw error
        }
        guard let account = store.accounts.first(where: {
            $0.account == local.serverUserId && $0.contains(local.origin) && $0.consent == nil
        }) else { return }
        guard hasProfiles else { return }
        if queueChoice { profileQueue.append(account) }
        else { profileChoice = account }
    }

    private func showNextProfile() {
        guard !profileQueue.isEmpty else { return }
        profileChoice = profileQueue.removeFirst()
    }

    private var hasProfiles: Bool {
        guard let list = try? store.vault?.list else { return false }
        return !list.mergeMap("profiles").mergeRows("items").isEmpty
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
        try? store.load()
        let bypass = SyncAuthPolicy.canBypassSettingsUnlock(
            root: root,
            pathEmpty: path.isEmpty,
            isRelayLink: link.hasPrefix(SyncRelay.prefix),
            hasResume: resume != nil,
            hasSelection: selected != nil,
            store: store
        )
        if bypass {
            unlocked = true
        } else {
            let context = LAContext()
            if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
                guard (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                          localizedReason: AppLanguage.string(.siloSyncUnlock, locale: locale))) == true else { return }
            } else {
                #if !targetEnvironment(simulator)
                store.failure = .unavailable
                return
                #endif
            }
            guard !Task.isCancelled, phase != .background else { return }
            deviceAuthenticated = true
        }
        guard !Task.isCancelled, phase != .background else { return }
        await store.runWhenIdle {
            guard phase != .background else { throw CancellationError() }
            try reloadLogins()
            try store.reconcileRestoreSignIns(saved) { login in
                guard let entry = ServerRegistry.shared.entry(matching: login.serverId),
                      entry.url == login.origin else { return nil }
                return entry.verifiedServerId
            }
            transferred = try? SyncPlatformTransfer.read()
            unlocked = true
            let initial = automaticAction
            automaticAction = false
            if link.hasPrefix(SyncRelay.prefix) {
                routeRelay()
            } else if initial, destination == .transfer, store.canReceiveDevice, let transferred, transferred.store == base {
                try await store.openTransferred(transferred)
                try await finishRestore()
            } else if initial, destination == .receive, store.canReceiveDevice {
                receiving = true
            } else if initial, let resume {
                chosen = resume.choices(in: available)
                profileQueue = resume.pendingProfiles(in: store.verifiedAccounts)
                guard let login = available.first(where: resume.login.matches) else { throw SyncFailure.changed }
                if destination == .accounts && store.enabled {
                    try await enroll(login)
                } else if destination == .enroll && canCreate && !store.hasLocalData && available.count == 1 &&
                            resume.remaining.isEmpty {
                    try await enableSync([login])
                }
            } else if initial, let selected {
                guard let login = available.first(where: selected.matches) else { throw SyncFailure.changed }
                if localID != nil {
                    guard let current = AuthService.shared.openAccount, selected.matches(current),
                          CurrentProfileStore.shared.profile?.isChild == false else { throw SyncFailure.changed }
                }
                chosen = [login.id]
                if destination == .accounts && store.enabled {
                    try await enroll(login)
                } else if destination == .enroll && canCreate && !store.hasLocalData && available.count == 1 {
                    try await enableSync([login])
                }
            } else if initial, destination == .accounts, localID == nil, router.canResumeSyncSetup,
                      store.hasAutomaticRestoration {
                try await finishRestore()
            } else if store.shouldReadOnOpen, destination == .settings {
                try await store.reconcile()
            }
            try reloadLogins()
        }
    }

    private func directSignIn(_ account: SyncAccount) {
        guard router.canOpenSyncAccount else { return }
        let registry = ServerRegistry.shared
        do {
            let logins = try AccountStore.shared.accounts()
            let local = logins.first {
                $0.tvOwner == nil && $0.serverUserId == account.account && account.contains($0.origin) &&
                registry.entry(matching: $0.serverId)?.verifiedServerId == account.server
            }
            let url = local?.origin ?? account.address
            let id = local?.serverId ?? ServerRegistry.serverId(for: url)
            guard let entry = registry.entry(matching: id), entry.url == url, let verified = entry.verifiedServerId else {
                try store.beginRestoreSignIn(account, address: url, saved: logins)
                router.prefillServerSetup(with: url)
                router.resetToServerSetup()
                dismiss()
                return
            }
            guard verified == account.server else { store.failure = .identity; return }
            try store.beginRestoreSignIn(account, address: url, saved: logins)
            dismiss()
            router.beginSignIn(onServer: entry.id, renewing: local?.localAccountId)
        } catch { store.failure = .storage }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        passkeyProblem = false
        enrollmentFailure = nil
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
