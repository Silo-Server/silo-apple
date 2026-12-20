#if !os(tvOS)
import SwiftUI
#if os(iOS)
import VisionKit
#endif

/// A single entry action can start one system prompt. Any cancellation
/// returns to the alternatives, including when SwiftUI appears again.
struct SyncRestoreView: View {
    enum Entry: String, Identifiable {
        case passkey, options, pair, kit, transfer, service
        var id: Self { self }

        var offersPasskey: Bool { self == .kit || self == .pair }
    }

    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var store: SyncStore
    @State private var base: String
    @State private var initial: Entry?
    @State private var unlocked = false
    @State private var restoring = false
    @State private var receiving = false
    @State private var received = false
    @State private var services = false
    @State private var recovery = false
    @State private var kit = ""
    @State private var password = ""
    @State private var scanning = false
    @State private var unsupportedPasskey = false
    @State private var running: Task<Void, Never>?
    @State private var leavingForAccounts = false
    @State private var attemptedOpen = false
    @State private var offerPasskey = false
    @State private var savingFor: [SyncAccount]?
    @State private var savedKey = false
    @State private var reviewing: SyncAccount?
    @State private var prompt = SyncImportPrompt()
    private let onConnectServer: (() -> Void)?
    private let onReviewAccounts: (() -> Void)?

    init(store: SyncStore? = nil, base: String = SyncServices.selected.store,
         entry: Entry = .passkey, onConnectServer: (() -> Void)? = nil,
         onReviewAccounts: (() -> Void)? = nil) {
        _store = State(initialValue: store ?? .shared)
        _base = State(initialValue: base)
        _initial = State(initialValue: entry)
        self.onConnectServer = onConnectServer
        self.onReviewAccounts = onReviewAccounts
    }

    private var needsUnlock: Bool { !unlocked && (store.hasPrivateData || store.enabled) }
    private var protectedKit: Bool {
        kit.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("silo-recovery-v2.")
    }

    var body: some View {
        NavigationStack {
            Form {
                if let review = prompt.review {
                    SyncImportReviewSection(review: review, prompt: prompt)
                } else if initial != nil || store.vault == nil {
                    if running != nil { ProgressView() }
                    else { Button(.commonRetry) { start() } }
                } else if needsUnlock && !restoring {
                    Button(.siloSyncUnlock) { perform { try await prepare(.options) } }
                } else if let savingFor {
                    passkeyOffer(savingFor)
                } else if restoring {
                    results
                } else if running != nil {
                    ProgressView()
                } else {
                    options
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel, role: .cancel) { clear(); dismiss() }
                        .disabled(savingFor != nil && store.busy)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(width: 500, height: 570)
        #endif
        .privacySensitive()
        .interactiveDismissDisabled(running != nil || (savingFor != nil && store.busy))
        .syncAccountReview(store: store, unlocked: unlocked || restoring)
        .onAppear { start() }
        .onChange(of: shouldOpen, initial: true) { _, ready in
            if ready {
                attemptedOpen = true
                proceed(store.connectedRestorations, automatic: true)
            }
        }
        .sheet(isPresented: $services) {
            SyncServiceEditor {
                base = $0.store
                unsupportedPasskey = false
                kit = ""
                password = ""
            }
        }
        .sheet(isPresented: $receiving, onDismiss: {
            if received {
                received = false
                perform { try finishRestore(.pair) }
            }
        }) {
            SyncDeviceReceiver(completed: { received = true }, store: store, base: base)
        }
        .sheet(item: $reviewing) { account in
            NavigationStack {
                SyncApprovalView(store: store, account: account)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(.commonDone) { reviewing = nil }.disabled(store.busy)
                        }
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
            if phase == .background { leavingForAccounts = false; clear(); dismiss() }
        }
        .onDisappear { clear() }
    }

    private var title: LocalizedStringResource {
        if prompt.review != nil { return .siloSyncRestoreReviewTitle }
        if restoring || running != nil { return .siloSyncTitle }
        return .siloSyncOtherWays
    }

    @ViewBuilder private var options: some View {
        if unsupportedPasskey {
            Text(.siloSyncPasskeyAlternative).foregroundStyle(.secondary)
        }
        Section {
            if SyncPlatformTransfer.available {
                Button(.siloSyncOpenTransferred, systemImage: "iphone.gen3") {
                    perform { try await openTransfer() }
                }
            }
            Button(.siloSyncUseAnotherDevice, systemImage: "qrcode") {
                perform { try await startPairing() }
            }
            DisclosureGroup(.siloSyncUseRecoveryKit, isExpanded: $recovery) { kitFields }
                .onChange(of: recovery) { _, expanded in
                    if !expanded { kit = ""; password = "" }
                }
            if SyncPasskeys.supportsSecurityKeys {
                Button(.siloSyncUseSecurityKey, systemImage: "key") {
                    perform { try await usePasskey(securityKey: true) }
                }
            }
            Button(.siloSyncTryPasskeyAgain, systemImage: "person.badge.key") {
                perform { try await usePasskey() }
            }
        }
        .disabled(!store.canReceiveDevice || store.busy)
        Section {
            if let onConnectServer {
                Button(.siloSyncConnectServer) { dismiss(); onConnectServer() }
            }
            Button(.siloSyncServices) { perform { try await unlock(); services = true } }
                .disabled(store.busy)
        }
    }

    @ViewBuilder private var kitFields: some View {
        Text(.siloSyncRecoverInfo).foregroundStyle(.secondary)
        #if os(iOS)
        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            Button(.siloSyncScanRecovery, systemImage: "qrcode.viewfinder") { scanning = true }
        }
        #endif
        SecureField(AppLanguage.string(.siloSyncRecoveryCode, locale: locale), text: $kit)
            .autocorrectionDisabled()
            .onChange(of: kit) { _, _ in password = "" }
        if protectedKit {
            SecureField(AppLanguage.string(.siloSyncKitPassword, locale: locale), text: $password)
        }
        Button(.siloSyncUseRecoveryKit) {
            perform {
                defer { kit = ""; password = "" }
                try await unlock()
                let code = kit.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isKit(code) else { throw SyncFailure.malformed }
                try await store.recover(item: code, password: protectedKit ? password : "")
                try finishRestore(.kit)
            }
        }
        .disabled(kit.isEmpty || (protectedKit && password.isEmpty))
    }

    @ViewBuilder private var results: some View {
        let ready = store.connectedRestorations
        let batch = store.restoringAccounts
        let canWatch = !ready.isEmpty && router.canResumeSyncSetup
        Section {
            VStack(spacing: 10) {
                if !ready.isEmpty {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
                Text(.siloSyncWelcomeBack).font(.title2.bold())
                if batch.isEmpty {
                    Text(store.accounts.isEmpty ? LocalizedStringResource.siloSyncSetupEmpty : .siloSyncAccounts)
                        .foregroundStyle(.secondary)
                } else if ready.isEmpty {
                    Text(.siloSyncRestoreNoneReady).foregroundStyle(.secondary)
                } else {
                    Text(.siloSyncManageAccountsReady(count: batch.count, ready.count))
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
        }
        .listRowBackground(Color.clear)
        if !batch.isEmpty {
            Section {
                ForEach(batch) { account in
                    row(account, status: store.restoreStatus(for: account) ?? .review)
                }
            } footer: {
                if !ready.isEmpty && ready.count < batch.count { Text(.siloSyncRestoreLaterHelp) }
            }
        }
        Section {
            if running != nil { ProgressView() }
            if canWatch {
                primary(.siloSyncStartWatching) { proceed(ready) }
            } else if let onConnectServer, ready.isEmpty {
                primary(.siloSyncConnectServer) { dismiss(); onConnectServer() }
            } else {
                primary(.commonDone) { dismiss() }
            }
            if let onReviewAccounts {
                Button(.siloSyncReviewAccounts) {
                    perform {
                        leavingForAccounts = true
                        store.resumeIntroductions(keepForRetry: false)
                        onReviewAccounts()
                        dismiss()
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .disabled(running != nil)
    }

    @ViewBuilder private func row(_ account: SyncAccount, status: SyncRestoreResult.Status) -> some View {
        let ready = status == .connected
        VStack(alignment: .leading, spacing: 8) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            layout {
                SyncAccountLine(identity: .init(member: account), symbol: "server.rack",
                                color: ready ? .green : .secondary)
                if status == .pending && store.activeRestore != nil {
                    ProgressView().accessibilityLabel(Text(.companionSigninProgressTitle))
                } else {
                    Text(status.title)
                        .font(.subheadline)
                        .foregroundStyle(ready ? Color.green : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if ready && !router.canResumeSyncSetup && router.canOpenSyncAccount {
                Button(.siloSyncConnect) { proceed([account]) }
            } else if status == .approval || status == .denied || status == .review {
                DisclosureGroup(.detailDetails) {
                    Text(status.message).font(.subheadline).foregroundStyle(.secondary)
                    if status == .approval, store.vault?.sessionEpochs?[account.id] != nil {
                        Button(.siloSyncPendingSignIns) { reviewing = account }
                            .disabled(store.busy)
                    }
                    actions(account, status: status)
                }
            } else if !ready {
                if status == .provider || status == .pin || status == .address { Text(status.message).font(.subheadline) }
                actions(account, status: status)
            }
        }
        .buttonStyle(.borderless)
        .disabled(running != nil)
    }

    @ViewBuilder private func actions(_ account: SyncAccount, status: SyncRestoreResult.Status) -> some View {
        if status.canRetry && (status != .pending || store.activeRestore == nil) {
            Button(.commonRetry) {
                perform { if let failure = try await store.introduce(account) { throw failure } }
            }
        }
        if store.canRetryWithPasskey(account) {
            SyncPasskeyRetryButtons { key in
                perform {
                    if let failure = try await store.retryWithPasskey(account, securityKey: key) { throw failure }
                }
            }
        }
        if status.canSignInDirectly {
            Button(.siloSyncDirectSignIn) {
                perform {
                    guard phase == .active else { return }
                    try store.beginDirectSignIn(account, router: router) { dismiss() }
                }
            }
            .disabled(!router.canOpenSyncAccount)
        }
    }

    private func primary(_ title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.headline).frame(maxWidth: .infinity, minHeight: 28)
        }
        .siloPrimaryButton()
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
    }

    @ViewBuilder private func passkeyOffer(_ candidates: [SyncAccount]) -> some View {
        Section {
            if savedKey {
                Label(.siloSyncPasskeySaved, systemImage: "checkmark.circle.fill")
                if store.passkeyApprovalIncomplete { Text(.siloSyncPasskeyApprovalIncomplete) }
            } else {
                Text(.siloSyncRestoreOfferPasskey)
            }
            if store.busy || running != nil { ProgressView() }
        }
        Section {
            if savedKey {
                primary(.commonDone) { proceed(candidates) }
            } else {
                SyncPasskeyRegistration(store: store, created: { _ in savedKey = true })
                Button(.siloSyncSetupLater) { proceed(candidates) }
            }
        }
        .disabled(store.busy || running != nil)
    }

    private static func isKit(_ value: String) -> Bool {
        value.hasPrefix("silo-recovery-v1.") || value.hasPrefix("silo-recovery-v2.")
    }

    private func start() {
        guard let entry = initial else { return }
        perform {
            initial = nil
            try await prepare(entry)
        }
    }

    private func prepare(_ entry: Entry) async throws {
        if needsUnlock { try await unlock() }
        if store.enabled || !store.restoringAccounts.isEmpty {
            try store.reconcileRestoreSignIns(SyncSettings.personalLogins(), verifiedServer: SyncStore.matchServer)
            try finishRestore(.options)
            return
        }
        switch entry {
        case .passkey: try await usePasskey(immediatelyAvailable: true)
        case .transfer: try await openTransfer()
        case .pair: try await startPairing()
        case .kit: recovery = true
        case .service:
            try await unlock()
            services = true
        case .options: break
        }
    }

    private func unlock() async throws {
        if !unlocked { try await SyncAuthPolicy.unlock(locale: locale) }
        guard phase != .background, !Task.isCancelled else { throw CancellationError() }
        unlocked = true
    }

    private func usePasskey(securityKey: Bool = false, immediatelyAvailable: Bool = false) async throws {
        guard store.canReceiveDevice else { throw SyncFailure.changed }
        if !SyncAuthPolicy.canBypassDeviceUnlockForFreshPasskey(store: store) { try await unlock() }
        unsupportedPasskey = false
        do {
            try await store.usePasskey(store: base, securityKey: securityKey, immediatelyAvailable: immediatelyAvailable)
        } catch SyncFailure.unsupported {
            unsupportedPasskey = true
            return
        } catch is CancellationError {
            // A dismissed request is an explicit choice to see other ways in.
            try Task.checkCancellation()
            return
        }
        try finishRestore(.passkey)
    }

    private func openTransfer() async throws {
        guard store.canReceiveDevice else { throw SyncFailure.changed }
        try await unlock()
        guard let item = try SyncPlatformTransfer.read() else { throw SyncFailure.changed }
        guard item.store == base else { throw SyncFailure.serviceMismatch }
        try await store.openTransferred(item)
        try finishRestore(.transfer)
    }

    private func startPairing() async throws {
        try await unlock()
        guard store.canReceiveDevice else { throw SyncFailure.changed }
        receiving = true
    }

    private func finishRestore(_ source: Entry) throws {
        try Task.checkCancellation()
        guard phase != .background else { throw CancellationError() }
        restoring = true
        offerPasskey = source.offersPasskey && store.enabled
        UserDefaults.standard.set(true, forKey: SyncFirstWatch.offered)
        UserDefaults.standard.set(true, forKey: SyncLaunchOffer.offered)
    }

    private var shouldOpen: Bool {
        guard restoring, !attemptedOpen, running == nil, store.activeRestore == nil, phase == .active,
              store.failure == nil, router.canResumeSyncSetup, !store.restoringAccounts.isEmpty else { return false }
        return store.restoringAccounts.count == store.connectedRestorations.count
    }

    private func proceed(_ candidates: [SyncAccount], automatic: Bool = false) {
        guard phase == .active, router.canOpenSyncAccount, !candidates.isEmpty else { return }
        attemptedOpen = true
        perform {
            guard !automatic || router.canResumeSyncSetup else { return }
            if offerPasskey {
                offerPasskey = false
                savingFor = candidates
            } else {
                try await openRestored(candidates)
            }
        }
    }

    private func openRestored(_ candidates: [SyncAccount]) async throws {
        guard phase == .active, router.canOpenSyncAccount, !Task.isCancelled else { return }
        let logins = try SyncSettings.personalLogins()
        try store.reconcileRestoreSignIns(logins, verifiedServer: SyncStore.matchServer)
        let current = candidates.filter { store.restoreStatus(for: $0) == .connected }
        guard let local = store.firstRestoredLogin(current, saved: logins, verifiedServer: SyncStore.matchServer) else {
            savingFor = nil
            throw SyncFailure.changed
        }
        router.isReceivingCompanionSetup = true
        defer { router.isReceivingCompanionSetup = false }
        // Changing the router can dismiss this view before openAccount
        // returns. Hand remaining work to the store only after verifying
        // that the requested login really opened.
        leavingForAccounts = true
        do {
            try await router.openAccount(local.id, onServer: local.serverId)
            guard AuthService.shared.openAccount?.epoch == local.epoch, !Task.isCancelled,
                  phase != .background else { throw SyncFailure.changed }
            store.resumeIntroductions(keepForRetry: false)
            dismiss()
        } catch {
            leavingForAccounts = false
            store.endRestore()
            throw error
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard running == nil else { return }
        // A user action, including Start Watching, takes priority over
        // an outstanding connection. The vault still owns unfinished rows.
        running = Task {
            await store.pauseIntroductions()
            await SyncImportPrompt.$current.withValue(prompt) {
                await store.runWhenIdle {
                    guard phase != .background else { throw CancellationError() }
                    try await action()
                }
            }
            guard !Task.isCancelled else { return }
            running = nil
            if restoring && !leavingForAccounts && store.failure == nil && savingFor == nil {
                store.resumeIntroductions()
            }
        }
    }

    private func clear() {
        if !leavingForAccounts {
            running?.cancel()
            store.endRestore()
        }
        prompt.resolve(false)
        kit = ""
        password = ""
        scanning = false
        unlocked = false
    }
}

struct SyncPasskeyRetryButtons: View {
    let retry: (Bool) -> Void

    var body: some View {
        Button(.siloSyncTryPasskeyAgain) { retry(false) }
        if SyncPasskeys.supportsSecurityKeys {
            Button(.siloSyncUseSecurityKey) { retry(true) }
        }
    }
}

struct SyncImportReviewSection: View {
    let review: SyncImportReview
    let prompt: SyncImportPrompt

    var body: some View {
        if !review.local.isEmpty {
            Section(.siloSyncRestoreLocalSection) {
                rows(review.local, icon: "person.crop.circle")
            }
        }
        Section(.siloSyncAccounts) {
            rows(review.incoming, icon: "arrow.triangle.2.circlepath")
        }
        Section {
            Text(review.combinesLists ? LocalizedStringResource.siloSyncImportWarning : .siloSyncRestoreLocalHelp)
            Button(review.combinesLists ? LocalizedStringResource.siloSyncImportLocal : .siloSyncRestoreKeepLocal) {
                prompt.resolve(true)
            }
            Button(.commonCancel, role: .cancel) { prompt.resolve(false) }
        }
    }

    private func rows(_ logins: [SyncAccountLabel], icon: String) -> some View {
        ForEach(logins.indices, id: \.self) { index in
            SyncAccountLine(identity: logins[index], symbol: icon, color: .secondary)
        }
    }
}
#endif
