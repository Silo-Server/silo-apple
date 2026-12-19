#if !os(tvOS)
import SwiftUI
#if os(iOS)
import VisionKit
#endif

/// A setup address is a suggestion. A login on a selected server is scoped
/// to that server and a renewal also has a specific account to restore.
struct ServerCodeSource {
    let address: String
    let server: String?
    let account: String?

    static func setup(_ address: String) -> Self {
        Self(address: address, server: nil, account: nil)
    }

    @MainActor
    static func available(for url: String, request: AccountSignInRequest?) async -> Self? {
        guard let entry = ServerRegistry.shared.activeServer, entry.url == url,
              request == nil || request?.serverId == entry.id,
              request?.pairedRenewal == nil, request?.syncSelection == nil,
              let address = try? SyncWireAddress.typed(url) else { return nil }
        var expectedUser: String?
        if let id = request?.renewingAccountId {
            guard let saved = try? AccountStore.shared.account(id, onServer: entry.id), saved.tvOwner == nil,
                  saved.origin == url, let user = saved.serverUserId else { return nil }
            expectedUser = user
        }
        do {
            let transport = try SyncTransport(serverAddress: address, reached: true)
            let info = try await transport.request("GET", "/api/v2/auth/keys/capability")
            let server = try info.syncString("server_id")
            try SyncSignIn.requireCapability(info, server: server, purpose: "redeem")
            guard !Task.isCancelled, ServerRegistry.shared.activeServer?.id == entry.id,
                  entry.verifiedServerId == nil || entry.verifiedServerId == server else { return nil }
            return Self(address: address, server: server, account: expectedUser)
        } catch { return nil }
    }

    func read(_ input: String, address entered: String) throws -> SyncJoin {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix(SyncRelay.prefix) || (try? SyncGrantRequest(value)) != nil {
            throw SyncFailure.accessCodeInSignIn
        }
        let join: SyncJoin
        if let complete = try? SyncJoin(value) {
            join = complete
        } else {
            let host = entered.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty, !host.contains("?"), !host.contains("#") else { throw SyncFailure.malformed }
            join = try SyncJoin(server: host.contains("://") ? host : "https://" + host, appCode: value)
        }
        guard server == nil || join.address == address else { throw SyncFailure.codeServerMismatch }
        return join
    }

    @MainActor static func message(_ failure: SyncFailure?) -> LocalizedStringResource {
        switch failure {
        case .codeInvalid: .errorAppCodeInvalid
        case .codeUnavailable, .unsupported: .siloSyncCodeUnsupported
        case .codeNameTaken: .siloSyncCodeNameTaken
        case .codeServerMismatch: .siloSyncCodeWrongServer
        case .codeAccountMismatch: .siloSyncCodeWrongAccount
        case .codeTrust, .serverKeyChanged: .siloSyncCodeSecure
        case .accessCodeInSignIn: .siloSyncCodeUseAccess
        case .malformed: .siloSyncCodeFormat
        case .changed: .siloSyncReviewAgain
        case .server(401), .server(404): .siloSyncCodeUnsupported
        default: SyncSettings.error(failure)
        }
    }
}

/// A fresh server login can be used locally even when Sync still needs to
/// reconcile its person key. This receipt grants no restore or approval rights.
struct ServerCodeReceipt {
    let login: SyncLoginSelection
    let deployment: String
    let origin: String
    let label: String

    init(member: SyncAccount, epoch: UUID, saved: [Account], verified: (Account) -> String?) throws {
        guard let local = saved.first(where: {
            $0.epoch == epoch && $0.isSignedIn && $0.tvOwner == nil && $0.serverUserId == member.account &&
                member.contains($0.origin) && verified($0) == member.server
        }) else { throw SyncFailure.changed }
        login = SyncLoginSelection(local)
        deployment = member.server
        origin = local.origin
        label = member.displayLabel
    }

    func matches(_ local: Account, server: String?) -> Bool {
        server == deployment && local.origin == origin && login.matches(local)
    }
}

extension SyncStore {
    func redeemCode(_ join: SyncJoin, source: ServerCodeSource) async throws -> ServerCodeReceipt {
        let scope: String?
        do {
            scope = try await newSession(link: join, codeSource: source)
        } catch SyncFailure.codeKeyConflict {
            // Only this explicit refusal leaves the code unspent and asks
            // for a new key. Never resubmit after a lost response.
            try Task.checkCancellation()
            scope = try await newSession(link: join, codeSource: source)
        }
        guard let scope, let member = verifiedAccounts.first(where: { $0.id == scope && $0.contains(join.address) }),
              let epoch = vault?.sessionEpochs?[scope] else { throw SyncFailure.changed }
        return try ServerCodeReceipt(member: member, epoch: epoch, saved: AccountStore.shared.accounts(),
                                     verified: Self.matchServer)
    }
}

struct ServerCodeButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(.siloSyncCodeTitle, systemImage: "qrcode.viewfinder")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
                .frame(minHeight: 44)
        }
        .buttonStyle(.marqueePressable)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ServerCodeForm: View {
    let store: SyncStore
    let source: ServerCodeSource
    @Binding var incoming: String
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    // Keep the address while returning to the website to copy the code.
    @Binding var address: String
    @State private var code = ""
    @State private var review: SyncJoin?
    @State private var result: ServerCodeReceipt?
    @State private var scanning = false
    @State private var problem: LocalizedStringResource?
    @FocusState private var focused: Field?
    private enum Field { case address, code }

    var body: some View {
        Section {
            if let result {
                Label(.siloSyncAccountAdded, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text(verbatim: result.label)
                if store.hasUnpublishedChanges { Text(.siloSyncPendingChanges).foregroundStyle(.secondary) }
                if router.canOpenSyncAccount {
                    Button(.siloSyncCodeOpen) { Task { await store.run { try await open(result) } } }
                } else { Text(.siloSyncCodeLater).foregroundStyle(.secondary) }
            } else if let review {
                Text(.siloSyncCodeCheck).font(.headline)
                Text(verbatim: review.address).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(store.enabled ? .siloSyncCodeSync : .siloSyncCodeLocal).foregroundStyle(.secondary)
                Button(.siloSyncCodeUse) { redeem(review) }
                Button(.commonBack) { self.review = nil }
            } else {
                entry
            }
        }
        .onAppear {
            if !incoming.isEmpty {
                prepare(incoming)
                incoming = ""
            }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { code = ""; review = nil; scanning = false }
        }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                SyncScanner { value in
                    scanning = false
                    prepare(value)
                }
                .navigationTitle(.siloSyncCodeScan)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { scanning = false } } }
            }
        }
        #endif
    }

    @ViewBuilder private var entry: some View {
        Text(.siloSyncCodeHelp).foregroundStyle(.secondary)
        #if os(iOS)
        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            Button(.siloSyncCodeScan, systemImage: "qrcode.viewfinder") { focused = nil; scanning = true }
        }
        #endif
        if source.server == nil {
            TextField(AppLanguage.string(.siloSyncServerAddress, locale: locale), text: $address)
                .focused($focused, equals: .address)
                .autocorrectionDisabled()
                #if os(iOS)
                .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never)
                #endif
                .submitLabel(.next)
                .onSubmit { focused = .code }
                .onChange(of: address) { _, _ in problem = nil }
        } else {
            Text(verbatim: source.address).textSelection(.enabled)
        }
        HStack {
            SecureField(AppLanguage.string(.siloSyncCodeField, locale: locale), text: $code)
                .focused($focused, equals: .code)
                .autocorrectionDisabled()
                .textContentType(.oneTimeCode)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onChange(of: code) { _, _ in problem = nil }
                .onSubmit { prepare(code) }
            PasteButton(payloadType: String.self) { strings in
                if let first = strings.first { code = first.trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            .controlSize(.small)
        }
        if let problem { Text(problem).foregroundStyle(.red) }
        Button(.setupContinue) { prepare(code) }.disabled(code.isEmpty)
    }

    private func prepare(_ input: String) {
        do {
            review = try source.read(input, address: address)
            focused = nil
            problem = nil
        } catch {
            problem = ServerCodeSource.message(error as? SyncFailure ?? .malformed)
        }
    }

    private func redeem(_ join: SyncJoin) {
        let record = store.vault?.remote?.record
        let first = router.canResumeSyncSetup
        Task {
            await store.run {
                guard phase == .active, review == join, store.vault?.remote?.record == record else {
                    throw SyncFailure.changed
                }
                let receipt: ServerCodeReceipt
                do {
                    receipt = try await store.redeemCode(join, source: source)
                } catch let failure as SyncFailure {
                    switch failure {
                    case .codeInvalid, .codeAccountMismatch, .codeServerMismatch, .codeNameTaken, .codeUnavailable:
                        review = nil
                        code = ""
                    default: break
                    }
                    throw failure
                }
                review = nil
                code = ""
                result = receipt
                if first && router.canResumeSyncSetup && phase == .active {
                    try await open(receipt)
                }
            }
        }
    }

    private func open(_ receipt: ServerCodeReceipt) async throws {
        guard phase == .active, router.canOpenSyncAccount, !Task.isCancelled else { return }
        let login = receipt.login
        guard let account = try AccountStore.shared.account(login.id, onServer: login.server),
              receipt.matches(account, server: SyncStore.matchServer(account)) else { throw SyncFailure.changed }
        router.isReceivingCompanionSetup = true
        defer { router.isReceivingCompanionSetup = false }
        try await router.openAccount(login.id, onServer: login.server)
        guard AuthService.shared.openAccount?.epoch == login.epoch else { throw SyncFailure.changed }
        dismiss()
    }
}
#endif
