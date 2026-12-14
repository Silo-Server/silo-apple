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
    @State private var store = SyncStore.shared
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { store.incomingLink != nil }, set: { if !$0 { store.incomingLink = nil } })) {
                SyncSettings(link: store.incomingLink ?? "")
            }
            .task(id: phase) {
                guard phase == .active, !store.busy else { return }
                try? store.load()
                guard store.enabled else { return }
                await store.run {
                    try await store.refresh()
                    try await store.flushPending()
                    try await store.settleDepartures()
                    try await store.settleRemovedDevices()
                    try await store.deliverTVUpdates()
                    try await store.syncProfiles()
                }
            }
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
    @State private var deleting = false
    @State private var turningOff = false
    @State private var stopping = false
    @State private var unlocked = false
    @State private var saved = [Account]()
    @State private var verifying: Account?
    @State private var renewAccount: Account?
    @State private var mainPIN = ""
    @State private var profileChoice: SyncAccount?
    @State private var removing: SyncAccount?
    @State private var replace = false
    @State private var preview: SyncStore.RecoveryDraft?
    @State private var scanning = false
    @State private var access: SyncGrantRequest?
    @State private var page: SyncPageLink?
    @State private var pairing = ""
    @State private var accountToPair: String = ""

    init(link: String = "") {
        _link = State(initialValue: link)
    }

    private var join: SyncJoin? { try? SyncJoin(link) }

    var body: some View {
        NavigationStack {
            Form {
                if unlocked {
                    syncSection
                    joinSection
                    accountsSection
                    if store.enabled { recoverySection }
                    SyncDevicesSection(store: store, base: base)
                    if store.enabled {
                        Section {
                            Button(.siloSyncTurnOff) { turningOff = true }
                            Button(.siloSyncStop) { stopping = true }
                            Button(.siloSyncDelete, role: .destructive) { deleting = true }
                        }
                    }
                } else {
                    Button(.siloSyncUnlock) { Task { await unlock() } }
                }
            }
            .formStyle(.grouped)
            .disabled(store.busy)
            .navigationTitle(.siloSyncTitle)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(.commonDone) { dismiss() } }
                if store.busy { ToolbarItem(placement: .primaryAction) { ProgressView() } }
            }
            .sheet(isPresented: $stopping) { SyncExitView(store: store) }
            .confirmationDialog(.siloSyncTurnOff, isPresented: $turningOff, titleVisibility: .visible) {
                Button(.siloSyncTurnOff) { perform { try store.turnOffHere() } }
                Button(.commonCancel, role: .cancel) {}
            } message: { Text(.siloSyncTurnOffWarning) }
            .confirmationDialog(.siloSyncDelete, isPresented: $deleting, titleVisibility: .visible) {
                Button(.siloSyncDeleteConfirm, role: .destructive) { perform { try await store.delete() } }
                Button(.commonCancel, role: .cancel) {}
            } message: { Text(.siloSyncDeletePrompt) }
            .confirmationDialog(.siloSyncRemoveAccount, isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing) { account in
                Button(.siloSyncRemoveAccount, role: .destructive) {
                    perform { try await store.removeFromSync(account) }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { _ in Text(.siloSyncRemovePrompt) }
            .sheet(isPresented: $services) { SyncServiceEditor { base = $0.store } }
            .sheet(item: $page) { target in
                SyncPageSession(store: store, code: target.code)
            }
            .sheet(item: $access) { request in
                SyncGrantView(request: request, store: store)
            }
            .sheet(item: $profileChoice) { account in
                SyncProfilesView(store: store, account: account)
            }
            .confirmationDialog(.siloSyncNewRecovery, isPresented: $replace, titleVisibility: .visible) {
                Button(.siloSyncNewRecovery, role: .destructive) {
                    if let preview { commitCode(preview, replacing: true) }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { Text(.siloSyncReplaceWarning) }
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
                    Text(verbatim: AppLanguage.string(Self.error(store.failure)) + "\n" + code)
                } else {
                    Text(Self.error(store.failure))
                }
                #else
                Text(Self.error(store.failure))
                #endif
            }
            #if os(iOS)
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    SyncScanner { value in
                        if value.hasPrefix(SyncRelay.prefix) || (try? SyncGrantRequest(value)) != nil ||
                            (try? SyncJoin(scan: value)) != nil {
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
        }
        #if os(macOS)
        .frame(minWidth: 470, minHeight: 570)
        #endif
        .interactiveDismissDisabled(store.busy)
        .syncAccountReview(store: store, unlocked: unlocked)
        .task { await unlock() }
        .onDisappear { store.recoveryCode = nil; store.acceptImport = false }
        .onChange(of: phase) { _, value in
            if value == .background {
                unlocked = false
                mainPIN = ""
                verifying = nil
                password = ""
                kit = ""
                store.recoveryCode = nil
                preview = nil
            }
        }
    }

    private var syncSection: some View {
        Section {
            Text(.siloSyncIntro).foregroundStyle(.secondary)
            if store.enabled {
                Button(.siloSyncRefresh) {
                    perform {
                        try await store.refresh(force: true)
                        try await store.flushPending()
                        try await store.settleDepartures()
                        try await store.settleRemovedDevices()
                        try await store.deliverTVUpdates()
                        try await store.syncProfiles()
                    }
                }
                Button(.siloSyncAddPasskey) { perform { try await store.addPasskey() } }
                if store.vault?.departures?.isEmpty == false { Label(.siloSyncRemovalPending, systemImage: "clock") }
                if !store.pendingNotices.isEmpty { Label(.siloSyncPendingTV, systemImage: "clock") }
                else if store.succeeded { Label(.siloSyncReady, systemImage: "checkmark.circle").foregroundStyle(.secondary) }
            } else {
                Button(.siloSyncEnable) { perform { try await store.enable(at: base) } }
                Button(.siloSyncServices) { services = true }
                if store.hasLocalData {
                    Toggle(isOn: $store.acceptImport) { Text(.siloSyncImportLocal) }
                    Text(.siloSyncImportWarning).foregroundStyle(.secondary)
                }
                if store.canReceiveDevice {
                    Button(.siloSyncUsePasskey) { perform { try await store.usePasskey(store: base) } }
                    DisclosureGroup(.siloSyncRestore) {
                        Text(.siloSyncRecoverInfo).foregroundStyle(.secondary)
                        SecureField(AppLanguage.string(.siloSyncRecoveryCode), text: $kit)
                        SecureField(AppLanguage.string(.siloSyncRecoveryPassword), text: $password)
                        Button(.siloSyncRestore) {
                            perform {
                                try await store.recover(item: kit, password: password)
                                kit = ""
                                password = ""
                            }
                        }
                        .disabled(kit.isEmpty)
                    }
                }
            }
        }
    }

    private func commitCode(_ draft: SyncStore.RecoveryDraft, replacing: Bool) {
        perform {
            try await store.addRecovery(password: password, replacing: replacing, draft: draft)
            password = ""
            preview = nil
        }
    }

    private func previewCode() {
        do { preview = try store.prepareRecovery(password: password) }
        catch { store.failure = .malformed }
    }

    private var recoverySection: some View {
        Section(.siloSyncRecoveryCode) {
            if let code = store.recoveryCode {
                Text(.siloSyncRecoveryWarning)
                Text(verbatim: code).font(.callout.monospaced()).textSelection(.enabled).privacySensitive()
            } else if let preview {
                Text(.siloSyncRecoveryWarning)
                Text(verbatim: preview.item).font(.callout.monospaced()).textSelection(.enabled).privacySensitive()
                Button(.siloSyncSavedCode) {
                    if store.hasRecovery { replace = true } else { commitCode(preview, replacing: false) }
                }
                Button(.commonCancel, role: .cancel) { self.preview = nil; password = "" }
            } else if !store.hasRecovery {
                Text(.siloSyncRecoveryWarning).foregroundStyle(.secondary)
                SecureField(AppLanguage.string(.siloSyncRecoveryPassword), text: $password)
                Button(.siloSyncMakeCode) { previewCode() }
            } else {
                DisclosureGroup(.siloSyncNewRecovery) {
                    SecureField(AppLanguage.string(.siloSyncRecoveryPassword), text: $password)
                    Button(.siloSyncNewRecovery) { previewCode() }
                }
            }
        }
    }

    private var joinSection: some View {
        Section {
            TextField(AppLanguage.string(.siloSyncJoinField), text: $link)
                .autocorrectionDisabled()
                .privacySensitive()
            #if os(iOS)
            if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                Button(.siloSyncScan, systemImage: "qrcode.viewfinder") { scanning = true }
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
                Text(verbatim: join.address).textSelection(.enabled)
                Button(.siloSyncJoin) {
                    perform {
                        let previous = Set(store.accounts.map(\.id))
                        try await store.newSession(link: join)
                        link = ""
                        profileChoice = store.accounts.first { !previous.contains($0.id) && $0.consent == nil }
                    }
                }
            }
        } header: { Text(.siloSyncJoin) } footer: { Text(.siloSyncJoinHelp) }
    }

    @ViewBuilder private var accountsSection: some View {
        SyncProfilesPicker(store: store)
        if !store.accounts.isEmpty {
            #if os(iOS)
            Section(.siloSyncPairTV) {
                TextField(AppLanguage.string(.siloSyncPairCode), text: $pairing)
                    .autocorrectionDisabled()
                    .privacySensitive()
                Picker(.siloSyncChooseAccount, selection: $accountToPair) {
                    Text(.siloSyncChooseAccount).tag("")
                    ForEach(store.verifiedAccounts) { account in
                        Text(verbatim: account.displayLabel).tag(account.id)
                    }
                }
                Button(.siloSyncPairTV) {
                    guard let account = store.verifiedAccounts.first(where: { $0.id == accountToPair }) else { return }
                    perform {
                        try await store.setupTV(link: pairing, account: account)
                        pairing = ""
                    }
                }
                .disabled(pairing.isEmpty || accountToPair.isEmpty)
            }
            #endif
            Section(.siloSyncAccounts) {
                ForEach(store.accounts) { account in
                    let needsSignIn = store.vault?.unverified?[account.id] == account.join
                    DisclosureGroup {
                        Text(verbatim: account.address).foregroundStyle(.secondary)
                        Button(.siloSyncDirectSignIn) { directSignIn(account) }
                        if !needsSignIn {
                            Button(.siloSyncConnect) { perform { try await store.newSession(synced: account) } }
                            if saved.contains(where: { $0.serverUserId == account.account && account.contains($0.origin) }) {
                                NavigationLink {
                                    SyncApprovalView(store: store, account: account)
                                } label: {
                                    Label(.siloSyncPendingSignIns, systemImage: "person.badge.clock")
                                }
                            }
                            Button(.siloSyncProfileChoice) { profileChoice = account }
                            #if os(iOS)
                            if !store.pairedTVs.isEmpty {
                                Menu(.siloSyncInviteTV) {
                                    ForEach(store.pairedTVs) { tv in
                                        Button { perform { try await store.invite(tv, account: account) } }
                                            label: { Text(verbatim: tv.name) }
                                    }
                                }
                            }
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
            }
        }
        if !saved.isEmpty {
            Section(.siloSyncLocalAccounts) {
                ForEach(saved) { local in
                    if verifying?.id == local.id {
                        SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $mainPIN)
                    }
                    Button {
                        perform {
                            let pin = verifying?.id == local.id ? mainPIN : ""
                            mainPIN = ""
                            verifying = nil
                            renewAccount = nil
                            do {
                                try await store.newSession(local: local, pin: pin)
                            } catch let failure as SyncFailure where failure == .sessionCannotManageKeys || failure == .renewSignIn {
                                renewAccount = local
                                throw failure
                            } catch SyncFailure.profilePINRequired {
                                verifying = local
                                throw SyncFailure.profilePINRequired
                            }
                            profileChoice = store.accounts.first {
                                $0.account == local.serverUserId && $0.contains(local.origin) && $0.consent == nil
                            }
                        }
                    } label: {
                        Label { Text(verbatim: SyncAccount.label(username: local.username, server: local.origin)) }
                            icon: { Image(systemName: "person.badge.plus") }
                    }
                }
            }
        }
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
            unlocked = true
        } catch { store.failure = .storage }
    }

    private func directSignIn(_ account: SyncAccount) {
        let registry = ServerRegistry.shared
        do {
            let local = try AccountStore.shared.accounts().first {
                $0.serverUserId == account.account && account.contains($0.origin) &&
                registry.entry(matching: $0.serverId)?.verifiedServerId == account.server
            }
            let url = local?.origin ?? account.address
            let id = local?.serverId ?? ServerRegistry.serverId(for: url)
            guard let entry = registry.entry(matching: id), entry.url == url, let verified = entry.verifiedServerId else {
                router.prefillServerSetup(with: url)
                router.resetToServerSetup()
                dismiss()
                return
            }
            guard verified == account.server else { store.failure = .identity; return }
            dismiss()
            router.beginSignIn(onServer: entry.id, renewing: local?.localAccountId)
        } catch { store.failure = .storage }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            await store.run {
                try await action()
                saved = try AccountStore.shared.accounts().filter { $0.isSignedIn && $0.serverUserId != nil && (try? SyncWireAddress.typed($0.origin)) != nil }
            }
        }
    }

    static func error(_ failure: SyncFailure?) -> LocalizedStringResource {
        switch failure {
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
