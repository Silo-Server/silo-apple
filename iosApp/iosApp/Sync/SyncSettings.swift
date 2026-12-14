#if !os(tvOS)
import LocalAuthentication
import SwiftUI
#if os(iOS)
import VisionKit
#endif

struct SyncEntryButton: View {
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Label(.siloSyncTitle, systemImage: "lock.icloud")
        }
        .sheet(isPresented: $showing) { SyncSettings() }
    }
}

struct SyncLinks: ViewModifier {
    @AppStorage(SyncFirstWatch.watched) private var watched = false
    @AppStorage(SyncFirstWatch.offered) private var offered = false
    @Environment(AppRouter.self) private var router
    @State private var offer = false
    @State private var setup = false
    @State private var store = SyncStore.shared
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { store.incomingLink != nil }, set: { if !$0 { store.incomingLink = nil } })) {
                SyncSettings(link: store.incomingLink ?? "")
            }
            .sheet(isPresented: $setup) { SyncSettings() }
            .alert(.siloSyncSetupOffer, isPresented: $offer) {
                Button(.siloSyncTitle) { setup = true }
                Button(.siloSyncSetupLater, role: .cancel) {}
            } message: { Text(.siloSyncIntro) }
            .task(id: watched && !offered && router.presentedPlayer == nil && phase == .active && store.incomingLink == nil) {
                guard watched, !offered, router.presentedPlayer == nil, phase == .active, store.incomingLink == nil else { return }
                do { try store.load() } catch { return }
                if !store.enabled {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    offer = true
                }
                offered = true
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
    @State private var store = SyncStore.shared
    @State private var base = SyncServices.selected.store
    @State private var services = false
    @State private var link: String
    @State private var password = ""
    @State private var kit = ""
    @State private var deletionVersion: Int?
    @State private var replacedLogin: Account?
    @State private var setup = false
    @State private var offeredKit = false
    @State private var confirmSkip = false
    @State private var appCode = ""
    @State private var typedAddress = ""
    @State private var scanKit = false
    @State private var transferred: SyncPlatformTransfer.Item?
    @State private var serviceMismatch = false
    @State private var offerTV: SyncAccount?
    @State private var profileQueue = [SyncAccount]()
    @State private var passkeyProblem = false
    @State private var turningOff = false
    @State private var stopping = false
    @State private var unlocked = false
    @State private var saved = [Account]()
    @State private var verifying: Account?
    @State private var renewAccount: Account?
    @State private var mainPIN = ""
    @State private var profileChoice: SyncAccount?
    @State private var removing: SyncAccount?
    @State private var removingServer: SyncServerGroup?
    @State private var scanning = false
    @State private var access: SyncGrantRequest?
    @State private var page: SyncPageLink?
    @State private var pairing = ""

    init(link: String = "") {
        _link = State(initialValue: link)
    }

    private var join: SyncJoin? { try? SyncJoin(link) }

    var body: some View {
        NavigationStack {
            alerts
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
                        } else if value.hasPrefix(SyncRelay.prefix) || (try? SyncGrantRequest(value)) != nil ||
                            (try? SyncJoin(value)) != nil {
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
        }
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 570)
        #endif
        .interactiveDismissDisabled(store.busy || offeredKit)
        .onChange(of: store.enabled) { _, enabled in
            if !enabled { offeredKit = false; transferred = try? SyncPlatformTransfer.read() }
        }
        .syncAccountReview(store: store, unlocked: unlocked)
        .task { await unlock() }
        #if os(iOS)
        .task(id: unlocked) {
            if unlocked && UIDevice.current.userInterfaceIdiom == .pad {
                await SyncTVInboxes.shared.refresh()
            }
        }
        #endif
        .onDisappear { store.recoveryCode = nil; store.acceptImport = false }
        .onChange(of: phase) { _, value in
            if value == .background {
                unlocked = false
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

    private var form: some View {
        Form {
            if unlocked {
                Group {
                    syncSection
                    if offeredKit && store.enabled { SyncRecoverySection(store: store, offered: $offeredKit) }
                    SyncRestoreSection(store: store, direct: directSignIn)
                    joinSection
                    SyncProfilesPicker(store: store)
                }
                .disabled(store.busy)
                #if os(iOS)
                // Pairing owns its task. Cancel must stay available while awaiting the TV.
                if !store.accounts.isEmpty { SyncTVPairSection(store: store, pairing: $pairing) }
                #endif
                Group {
                    accountsSection
                    if store.enabled && !offeredKit { SyncRecoverySection(store: store, offered: $offeredKit) }
                    SyncDevicesSection(store: store, base: base)
                    if store.enabled {
                        Section {
                            Button(.siloSyncTurnOff) { turningOff = true }
                            Button(.siloSyncStop) { stopping = true }
                                .disabled(store.vault?.uncertainDelete != nil)
                            Button(.siloSyncDelete, role: .destructive) { deletionVersion = store.vault?.remote?.version }
                                .disabled(store.vault?.uncertainDelete != nil)
                        }
                        .disabled(!store.canTurnOffSync)
                    }
                }
                .disabled(store.busy)
            } else {
                Button(.siloSyncUnlock) { Task { await unlock() } }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(.siloSyncTitle)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(.commonDone) { if offeredKit { confirmSkip = true } else { dismiss() } }
            }
            if store.busy { ToolbarItem(placement: .primaryAction) { ProgressView() } }
        }
    }

    private var exitActions: some View {
        form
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
            } message: { _ in Text(.siloSyncDeletePrompt) }
    }

    private var removals: some View {
        exitActions
            .confirmationDialog(.siloSyncRemoveAccount, isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing) { account in
                Button(.siloSyncRemoveAccount, role: .destructive) {
                    perform { try await store.removeFromSync(account) }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { _ in Text(.siloSyncRemovePrompt) }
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

    private var destinations: some View {
        removals
            .sheet(isPresented: $services) { SyncServiceEditor { base = $0.store; serviceMismatch = false } }
            .sheet(item: $page) { target in
                SyncPageSession(store: store, code: target.code)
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

    private var alerts: some View {
        destinations
            .alert(.siloSyncTitle, isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
                if let local = renewAccount, store.failure == .sessionCannotManageKeys || store.failure == .renewSignIn {
                    Button(.accountSignInAgain) {
                        store.failure = nil
                        renewAccount = nil
                        dismiss()
                        router.beginSignIn(onServer: local.serverId, renewing: local.localAccountId)
                    }
                    Button(.commonCancel, role: .cancel) { renewAccount = nil; store.failure = nil }
                } else {
                    Button(.commonDone) { store.failure = nil }
                }
            } message: {
                #if DEBUG
                if let code = store.activationDiagnostic {
                    Text(verbatim: AppLanguage.string(errorMessage) + "\n" + code)
                } else {
                    Text(errorMessage)
                }
                #else
                Text(errorMessage)
                #endif
            }
    }

    private var errorMessage: LocalizedStringResource {
        if store.vault?.uncertainDelete != nil { return .siloSyncDeleteUncertain }
        if store.vault?.pendingRecovery != nil { return .siloSyncRecoveryUnknown }
        if serviceMismatch { return .siloSyncServiceMismatch }
        if passkeyProblem { return .siloSyncPasskeyAlternative }
        if store.failure == .changed { return .siloSyncReviewAgain }
        return Self.error(store.failure)
    }

    private var available: [Account] { store.availableLogins(saved) }

    @ViewBuilder private var syncSection: some View {
        Section {
            Text(.siloSyncIntro).foregroundStyle(.secondary)
            if store.enabled {
                Button(.siloSyncRefresh) { perform { try await store.reconcile() } }
                Button(.siloSyncAddPasskey) {
                    perform {
                        do { try await store.addPasskey() }
                        catch { passkeyProblem = true; throw error }
                    }
                }
                if store.vault?.uncertainDelete != nil { Text(.siloSyncDeleteUncertain) }
                if store.hasUnpublishedChanges { Text(.siloSyncPendingChanges) }
                if !store.pendingNotices.isEmpty { Label(.siloSyncPendingTV, systemImage: "clock") }
                if store.succeeded && !store.accounts.isEmpty && !store.hasUnpublishedChanges &&
                    !store.restoringAccounts.contains(where: { store.vault?.restoration?[$0.id]?.status != .connected }) &&
                    store.pendingNotices.isEmpty && store.pendingSignOuts.isEmpty {
                    Label(.siloSyncReady, systemImage: "checkmark.circle")
                }
                if store.usesKeychain, let remote = store.vault?.remote, remote.appSecret != nil,
                   transferred?.record != remote.record {
                    Text(.siloSyncTransferUnavailable)
                    Button(.commonTryAgain) { perform {
                        try SyncPlatformTransfer.store(remote)
                        transferred = try SyncPlatformTransfer.read()
                    } }
                }
            } else if !setup {
                #if os(macOS)
                if base == SyncPlatform.hosted { Text(.siloSyncSetupMac) }
                #endif
                if canCreate { Button(.siloSyncEnable) { setup = true } }
                Button(.siloSyncServices) { services = true }
                if store.hasLocalData {
                    Toggle(isOn: $store.acceptImport) { Text(.siloSyncImportLocal) }
                    Text(.siloSyncImportWarning).foregroundStyle(.secondary)
                }
                if store.canReceiveDevice { openingChoices }
            }
        }
        if setup && !store.enabled {
            SyncSetup(store: store, available: available, verifying: verifying, pin: $mainPIN, confirm: enable) {
                setup = false
                verifying = nil
                mainPIN = ""
                showNextProfile()
            }
        }
        if !store.pendingSignOuts.isEmpty {
            Section(.siloSyncSignOutPending) {
                ForEach(store.pendingSignOuts) { account in
                    Text(verbatim: account.displayLabel)
                    if store.needsServerCleanup(account) { Text(.siloSyncManualCleanup) }
                }
                Button(.commonTryAgain) { perform { try await store.reconcile() } }
            }
        }
    }

    private var canCreate: Bool {
        #if os(macOS)
        base != SyncPlatform.hosted
        #else
        true
        #endif
    }

    private func enable(_ choices: [Account]) {
        perform {
            for login in choices { try await enroll(login, queueChoice: true) }
            verifying = nil
            mainPIN = ""
            try await store.enable(at: base)
            transferred = try? SyncPlatformTransfer.read()
            setup = false
            offeredKit = true
            UserDefaults.standard.set(true, forKey: SyncFirstWatch.offered)
            showNextProfile()
        }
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
                    do { try await store.recover(item: value, password: password) }
                    catch SyncFailure.identity { serviceMismatch = true; throw SyncFailure.identity }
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
        try await store.introducePending()
    }

    private var joinSection: some View {
        Section {
            TextField(AppLanguage.string(.siloSyncJoinField), text: $link)
                .autocorrectionDisabled()
                .privacySensitive()
            #if os(iOS)
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                Button(.siloSyncScan, systemImage: "qrcode.viewfinder") { scanKit = false; scanning = true }
            }
            #endif
            if link.hasPrefix(SyncRelay.prefix) {
                let site = SyncServices.selected.page
                Button {
                    page = SyncPageLink(code: link)
                    link = ""
                } label: { Label { Text(verbatim: site) } icon: { Image(systemName: "safari") } }
                #if os(iOS)
                if !store.accounts.isEmpty {
                    Button(.siloSyncPairTV) {
                        pairing = link
                        link = ""
                    }
                }
                #endif
            } else if let app = try? SyncGrantRequest(link) {
                Label(.siloSyncThirdParty, systemImage: "app.badge")
                Text(verbatim: app.name)
                Button(.siloSyncAllowApp) { access = app }
            } else if let join {
                joinButton(join)
            }
            DisclosureGroup(.siloSyncManualCode) {
                TextField(AppLanguage.string(.siloSyncServerAddress), text: $typedAddress)
                    .autocorrectionDisabled()
                SecureField(AppLanguage.string(.siloSyncAppCode), text: $appCode).autocorrectionDisabled()
                if let entered = try? SyncJoin(server: typedAddress, appCode: appCode) {
                    joinButton(entered)
                } else if !appCode.isEmpty && !typedAddress.isEmpty { Text(.siloSyncInvalid) }
            }
        } header: { Text(.siloSyncJoin) } footer: { Text(.siloSyncJoinHelp) }
    }

    @ViewBuilder private var accountsSection: some View {
        if !store.servers.isEmpty {
            ForEach(store.servers.compactMap { SyncServerGroup($0, accounts: store.accounts) }) { group in
                Section {
                    DisclosureGroup {
                        ForEach(group.routes, id: \.url) { address in
                            Text(verbatim: address.url).font(.callout).textSelection(.enabled)
                        }
                    } label: { Label { Text(verbatim: group.name) } icon: { Image(systemName: "server.rack") } }
                    ForEach(group.accounts) { serverAccount($0, password: group.password) }
                    Button(.accountsRemoveServer, role: .destructive) { removingServer = group }
                } header: { Text(.siloSyncAccounts) }
            }
        }
        if !setup && !available.isEmpty {
            Section(.siloSyncLocalAccounts) {
                ForEach(available) { local in
                    if verifying?.id == local.id {
                        SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $mainPIN)
                    }
                    Button { perform { try await enroll(local) } } label: {
                        Label { Text(verbatim: SyncAccount.label(username: local.username, server: local.origin)) }
                            icon: { Image(systemName: "person.badge.plus") }
                    }
                }
            }
        }
        #if os(iOS)
        if let account = offerTV, !store.pairedTVs.isEmpty, store.accounts.contains(where: {
            $0.id == account.id && $0.join == account.join
        }) {
            Section(.siloSyncAlsoInvite) {
                Text(verbatim: account.displayLabel)
                SyncTVInviteMenu(store: store, account: account)
                Button(.siloSyncSetupLater) { offerTV = nil }
            }
        }
        #endif
    }

    private func serverAccount(_ account: SyncAccount, password: Bool) -> some View {
        let needsSignIn = store.vault?.unverified?[account.id] == account.join
        return DisclosureGroup {
            Button(.siloSyncDirectSignIn) { directSignIn(account) }
            if !needsSignIn {
                if !password {
                    Button(.siloSyncConnect) {
                        perform {
                            if store.vault?.restoration?[account.id]?.join == account.join {
                                if let failure = try await store.introduce(account) { throw failure }
                            } else { try await store.newSession(synced: account) }
                        }
                    }
                    if saved.contains(where: { $0.serverUserId == account.account && account.contains($0.origin) }) {
                        NavigationLink { SyncApprovalView(store: store, account: account) } label: {
                            Label(.siloSyncPendingSignIns, systemImage: "person.badge.clock")
                        }
                    }
                }
                Button(.siloSyncProfileChoice) { profileChoice = account }
                #if os(iOS)
                if !store.pairedTVs.isEmpty { SyncTVInviteMenu(store: store, account: account) }
                #endif
            }
            Button(.siloSyncRemoveAccount, role: .destructive) { removing = account }
        } label: {
            VStack(alignment: .leading) {
                Text(verbatim: account.displayLabel)
                if needsSignIn {
                    Label(.accountSignInAgain, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private func joinButton(_ join: SyncJoin) -> some View {
        Text(verbatim: join.address).textSelection(.enabled)
        Button(.siloSyncJoin) {
            perform {
                let previous = Set(store.accounts.map(\.id))
                try await store.newSession(link: join)
                link = ""
                appCode = ""
                typedAddress = ""
                guard let account = store.accounts.first(where: { !previous.contains($0.id) && $0.contains(join.address) })
                else { return }
                offerTV = account
                if account.consent == nil { profileChoice = account }
            }
        }
    }

    private func enroll(_ local: Account, replacing: Bool = false, queueChoice: Bool = false) async throws {
        let pin = verifying?.id == local.id ? mainPIN : ""
        mainPIN = ""
        verifying = nil
        renewAccount = nil
        do {
            try await store.newSession(local: local, pin: pin, replacePersonKey: replacing)
            try store.connected(local)
        } catch let failure as SyncFailure where failure == .sessionCannotManageKeys || failure == .renewSignIn {
            renewAccount = local
            throw failure
        } catch SyncFailure.profilePINRequired {
            verifying = local
            throw SyncFailure.profilePINRequired
        } catch SyncFailure.personKeyConflict {
            verifying = local
            mainPIN = pin
            replacedLogin = local
            throw CancellationError()
        }
        guard let account = store.accounts.first(where: {
            $0.account == local.serverUserId && $0.contains(local.origin) && $0.consent == nil
        }) else { return }
        if queueChoice { profileQueue.append(account) }
        else { profileChoice = account }
    }

    private func showNextProfile() {
        guard !profileQueue.isEmpty else { return }
        profileChoice = profileQueue.removeFirst()
    }

    private func unlock() async {
        let context = LAContext()
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
            guard (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                      localizedReason: AppLanguage.string(.siloSyncUnlock))) == true else { return }
        } else {
            #if !targetEnvironment(simulator)
            store.failure = .unavailable
            return
            #endif
        }
        do {
            try store.load()
            saved = try AccountStore.shared.accounts().filter { $0.isSignedIn && $0.serverUserId != nil && (try? SyncWireAddress.typed($0.origin)) != nil }
            try store.reconcileRestoreSignIns(saved) { login in
                guard let entry = ServerRegistry.shared.entry(matching: login.serverId),
                      entry.url == login.origin else { return nil }
                return entry.verifiedServerId
            }
            transferred = try? SyncPlatformTransfer.read()
            unlocked = true
            if store.restoringAccounts.contains(where: { store.vault?.restoration?[$0.id]?.status == .pending }) {
                perform { try await finishRestore() }
            } else if store.shouldReadOnOpen, link.isEmpty, !store.busy {
                perform { try await store.reconcile() }
            }
        } catch { store.failure = .storage }
    }

    private func directSignIn(_ account: SyncAccount) {
        let registry = ServerRegistry.shared
        do {
            let logins = try AccountStore.shared.accounts()
            let local = logins.first {
                $0.serverUserId == account.account && account.contains($0.origin) &&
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
        serviceMismatch = false
        Task {
            await store.run {
                try await action()
                saved = try AccountStore.shared.accounts().filter { $0.isSignedIn && $0.serverUserId != nil && (try? SyncWireAddress.typed($0.origin)) != nil }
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
        case .pairExpired: .siloSyncPairExpired
        case .approvalRequired: .siloSyncApproval
        case .providerUnavailable: .signInProviderReasonUnavailable
        case .providerDenied: .signInProviderReasonNotPermitted
        case .approvalDenied: .signInTvErrorDeclined
        case .providerRenewal: .siloSyncProviderRenewal
        case .renewSignIn: .accountSignInAgain
        case .serverKeyChanged: .siloSyncServerKeyChanged
        case .signatureInvalid: .siloSyncIdentityError
        case .appCheckRequired: .siloSyncAppCheckRequired
        case .unsupported: .siloSyncUnsupported
        default: .siloSyncError
        }
    }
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
