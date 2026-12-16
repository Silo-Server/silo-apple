#if !os(tvOS)
import SwiftUI
#if os(iOS)
import VisionKit
#endif

struct SyncRestoreView: View {
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @State private var store: SyncStore
    @State private var base: String
    @State private var unlocked = false
    @State private var restoring = false
    @State private var receiving = false
    @State private var received = false
    @State private var services = false
    @State private var recovery = false
    @State private var kit = ""
    @State private var password = ""
    @State private var scanning = false
    @State private var alternative = false
    @State private var transferred: SyncPlatformTransfer.Item?
    @State private var running: Task<Void, Never>?
    @State private var attemptedOpen = false
    private let onConnectServer: (() -> Void)?

    init(store: SyncStore? = nil, base: String = SyncServices.selected.store,
         onConnectServer: (() -> Void)? = nil) {
        _store = State(initialValue: store ?? .shared)
        _base = State(initialValue: base)
        self.onConnectServer = onConnectServer
    }

    private var needsUnlock: Bool { !unlocked && (store.hasLocalData || store.enabled) }

    var body: some View {
        NavigationStack {
            Form {
                if store.vault == nil {
                    ProgressView()
                } else if needsUnlock && !restoring {
                    Button(.siloSyncUnlock) { perform { try await prepare() } }
                } else if restoring {
                    results
                } else {
                    options
                }
                if store.busy { ProgressView() }
            }
            .formStyle(.grouped)
            .disabled(store.busy)
            .navigationTitle(restoring ? LocalizedStringResource.siloSyncRestoreAccounts : .siloSyncSignIn)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, role: .cancel) { dismiss() }
                        .disabled(store.busy)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(width: 500, height: 570)
        #endif
        .privacySensitive()
        .interactiveDismissDisabled(store.busy)
        .syncAccountReview(store: store, unlocked: unlocked || restoring)
        .task {
            await store.runWhenIdle {
                try await prepare()
            }
        }
        .onChange(of: shouldOpen, initial: true) { _, ready in
            if ready {
                attemptedOpen = true
                perform { try await openConnected(automatic: true) }
            }
        }
        .sheet(isPresented: $services) {
            SyncServiceEditor {
                base = $0.store
                alternative = false
                transferred = try? SyncPlatformTransfer.read()
            }
        }
        .sheet(isPresented: $receiving, onDismiss: {
            if received {
                received = false
                perform { try await finishRestore() }
            }
        }) {
            VStack {
                SyncDeviceReceiver(completed: { received = true }, store: store, base: base)
                if !store.restoringAccounts.isEmpty {
                    ScrollView { progress.disabled(true) }.padding()
                }
            }
        }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                SyncScanner { code in
                    if Self.isKit(code) { kit = code } else { store.failure = .malformed }
                    scanning = false
                }
                .navigationTitle(.siloSyncScanRecovery)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { scanning = false } } }
            }
        }
        #endif
        .alert(.siloSyncTitle, isPresented: Binding(get: { store.failure != nil }, set: { if !$0 { store.failure = nil } })) {
            Button(.commonDone) { store.failure = nil }
        } message: { Text(SyncSettings.error(store.failure)) }
        .onChange(of: phase) { _, phase in
            if phase == .background { clear(); dismiss() }
        }
        .onDisappear { clear() }
    }

    @ViewBuilder private var options: some View {
        if let transferred {
            Section {
                if transferred.store == base {
                    Button(.siloSyncOpenTransferred) {
                        perform {
                            guard store.canReceiveDevice else { throw SyncFailure.changed }
                            try await unlock()
                            try await store.openTransferred(transferred)
                            try await finishRestore()
                        }
                    }
                } else {
                    Text(.siloSyncServiceMismatch)
                }
            }
            .disabled(!store.canReceiveDevice)
        }
        Section {
            Button {
                perform {
                    guard store.canReceiveDevice else { throw SyncFailure.changed }
                    if !SyncAuthPolicy.canBypassDeviceUnlockForFreshPasskey(store: store) { try await unlock() }
                    do { try await store.usePasskey(store: base) }
                    catch SyncFailure.unsupported {
                        alternative = true
                        recovery = true
                        return
                    }
                    try await finishRestore()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.key")
                    Text(.siloSyncUsePasskey).font(.headline)
                }
                .frame(maxWidth: .infinity, minHeight: 28)
            }
            .siloPrimaryButton()
            .controlSize(.large)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
        } footer: {
            if alternative { Text(.siloSyncPasskeyAlternative) }
        }
        .disabled(!store.canReceiveDevice)
        Section {
            Button(.siloSyncUseAnotherDevice, systemImage: "qrcode") {
                perform {
                    try await unlock()
                    guard store.canReceiveDevice else { throw SyncFailure.changed }
                    receiving = true
                }
            }
        }
        .disabled(!store.canReceiveDevice)
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad { SyncSharedTablet() }
        #endif
        Section {
            DisclosureGroup(.siloSyncRestore, isExpanded: $recovery) {
                Text(.siloSyncRecoverInfo).foregroundStyle(.secondary)
                SecureField(AppLanguage.string(.siloSyncRecoveryCode, locale: locale), text: $kit).autocorrectionDisabled()
                #if os(iOS)
                if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                    Button(.siloSyncScanRecovery, systemImage: "qrcode.viewfinder") { scanning = true }
                }
                #endif
                SecureField(AppLanguage.string(.siloSyncRecoveryPassword, locale: locale), text: $password)
                Button(.siloSyncRestore) {
                    perform {
                        defer { kit = ""; password = "" }
                        try await unlock()
                        let code = kit.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard Self.isKit(code) else { throw SyncFailure.malformed }
                        try await store.recover(item: code, password: password)
                        try await finishRestore()
                    }
                }
                .disabled(kit.isEmpty)
            }
            .disabled(!store.canReceiveDevice)
            Button(.siloSyncServices) { perform { try await unlock(); services = true } }
        }
    }

    @ViewBuilder private var results: some View {
        if store.restoringAccounts.isEmpty {
            Section {
                Label {
                    Text(.siloSyncReady).font(.headline)
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                if store.accounts.isEmpty {
                    Text(.siloSyncSetupEmpty)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                if let onConnectServer, store.accounts.isEmpty {
                    Button {
                        dismiss()
                        onConnectServer()
                    } label: {
                        Text(.siloSyncConnectServer)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                } else {
                    Button {
                        dismiss()
                    } label: {
                        Text(.commonDone)
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .siloPrimaryButton()
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }
        } else {
            Section { progress }
            Section {
                Button {
                    if router.canResumeSyncSetup && !store.connectedRestorations.isEmpty {
                        perform { try await openConnected(automatic: false) }
                    } else { dismiss() }
                } label: {
                    Text(.setupContinue)
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 28)
                }
                .siloPrimaryButton()
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                .listRowBackground(Color.clear)
            }
        }
    }

    private var progress: some View {
        ForEach(store.restoringAccounts) { account in
            let status = store.vault?.restoration?[account.id]?.status ?? .pending
            VStack(alignment: .leading, spacing: 8) {
                SyncAccountLine(identity: .init(member: account),
                    symbol: status == .connected ? "checkmark.circle.fill" : "person.crop.circle",
                    color: status == .connected ? .green : .secondary)
                if status == .pending { ProgressView() }
                Text(message(status)).font(.subheadline).foregroundStyle(.secondary)
                if status == .connected && !router.canResumeSyncSetup && router.canOpenSyncAccount {
                    Button(.siloSyncConnect) {
                        perform { try await openRestored([account]) }
                    }
                    .buttonStyle(.borderless)
                } else if status == .manual || status == .provider {
                    Button(.siloSyncDirectSignIn) { directSignIn(account) }
                        .buttonStyle(.borderless)
                        .disabled(!router.canOpenSyncAccount)
                } else if status != .connected && status != .pending {
                    Button(.commonRetry) { perform { try await store.introduce(account) } }
                        .buttonStyle(.borderless)
                }
            }
        }
    }

    private func message(_ status: SyncRestoreResult.Status) -> LocalizedStringResource {
        switch status {
        case .pending: .siloSyncRestorePending
        case .connected: .siloSyncAccountAdded
        case .approval: .siloSyncApproval
        case .offline: .siloSyncRestoreLater
        case .manual: .siloSyncRestoreManual
        case .provider: .siloSyncProviderRenewal
        case .denied: .signInTvErrorDeclined
        }
    }

    private static func isKit(_ value: String) -> Bool {
        value.hasPrefix("silo-recovery-v1.") || value.hasPrefix("silo-recovery-v2.")
    }

    private func prepare() async throws {
        if needsUnlock { try await unlock() }
        transferred = try? SyncPlatformTransfer.read()
        if store.enabled || !store.restoringAccounts.isEmpty {
            try store.reconcileRestoreSignIns(SyncSettings.personalLogins(), verifiedServer: verifiedServer)
            try await finishRestore()
        }
    }

    private func unlock() async throws {
        if !unlocked { try await SyncAuthPolicy.unlock(locale: locale) }
        guard phase != .background, !Task.isCancelled else { throw CancellationError() }
        unlocked = true
    }

    private func finishRestore() async throws {
        try Task.checkCancellation()
        guard phase != .background else { throw CancellationError() }
        restoring = true
        UserDefaults.standard.set(true, forKey: SyncFirstWatch.offered)
        UserDefaults.standard.set(true, forKey: SyncLaunchOffer.offered)
        try await store.introducePending()
    }

    private var allConnected: Bool {
        !store.restoringAccounts.isEmpty && store.restoringAccounts.allSatisfy {
            store.vault?.restoration?[$0.id]?.status == .connected
        }
    }

    private var shouldOpen: Bool {
        restoring && !attemptedOpen && !store.busy && phase == .active && allConnected &&
            router.canResumeSyncSetup && router.canOpenSyncAccount
    }

    private func verifiedServer(_ login: Account) -> String? {
        guard let entry = ServerRegistry.shared.entry(matching: login.serverId), entry.url == login.origin else { return nil }
        return entry.verifiedServerId
    }

    private func openConnected(automatic: Bool) async throws {
        guard phase == .active, router.canResumeSyncSetup, router.canOpenSyncAccount,
              !automatic || allConnected, !Task.isCancelled else { return }
        try await openRestored(store.connectedRestorations)
    }

    private func openRestored(_ candidates: [SyncAccount]) async throws {
        guard phase == .active, router.canOpenSyncAccount, !Task.isCancelled else { return }
        guard let local = store.firstRestoredLogin(candidates,
                saved: try SyncSettings.personalLogins(), verifiedServer: verifiedServer) else { throw SyncFailure.changed }
        router.isReceivingCompanionSetup = true
        defer { router.isReceivingCompanionSetup = false }
        try await router.openAccount(local.id, onServer: local.serverId)
        guard AuthService.shared.openAccount?.epoch == local.epoch else { throw SyncFailure.changed }
        dismiss()
    }

    private func directSignIn(_ account: SyncAccount) {
        guard router.canOpenSyncAccount else { return }
        do {
            let logins = try AccountStore.shared.accounts()
            let local = logins.first {
                $0.tvOwner == nil && $0.serverUserId == account.account && account.contains($0.origin) &&
                    verifiedServer($0) == account.server
            }
            let url = local?.origin ?? account.address
            let id = local?.serverId ?? ServerRegistry.serverId(for: url)
            let entry = ServerRegistry.shared.entry(matching: id)
            if let entry, entry.url != url || (entry.verifiedServerId != nil && entry.verifiedServerId != account.server) {
                throw SyncFailure.identity
            }
            try store.beginRestoreSignIn(account, address: url, saved: logins)
            dismiss()
            if let entry, entry.verifiedServerId == account.server {
                router.beginSignIn(onServer: entry.id, renewing: local?.localAccountId)
            } else {
                router.prefillServerSetup(with: url)
                router.resetToServerSetup()
            }
        } catch { store.failure = error as? SyncFailure ?? .storage }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        running = Task {
            await store.runWhenIdle {
                guard phase != .background else { throw CancellationError() }
                try await action()
            }
        }
    }

    private func clear() {
        running?.cancel()
        kit = ""
        password = ""
        scanning = false
        transferred = nil
        unlocked = false
    }
}
#endif
