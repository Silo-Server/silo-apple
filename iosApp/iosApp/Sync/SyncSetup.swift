#if !os(tvOS)
import SwiftUI

struct SyncServerGroup: Identifiable {
    let id: String
    let name: String
    let routes: [SyncAddress]
    let accounts: [SyncAccount]
    let password: Bool

    init?(_ row: SyncJSON, accounts: [SyncAccount]) {
        guard let server = row["server_id"] as? String else { return nil }
        id = server
        name = ServerIdentity.usable(row["name"] as? String) ?? server
        routes = row.mergeRows("addresses").compactMap { try? SyncAddress($0) }
        self.accounts = accounts.filter { $0.server == server }
        password = row["sign_in"] as? String == "password"
    }
}

extension SyncJoin {
    init(server: String, appCode: String) throws {
        let address = try SyncWireAddress.typed(server)
        let token = appCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bytes = try? Data(syncEncoded: token, length: 32) else { throw SyncFailure.malformed }
        // Raw app codes are entered directly and never turned into a shareable URL.
        self.address = address
        self.code = bytes.syncEncoded
    }
}

extension SyncStore {
    var connectedRestorations: [SyncAccount] {
        restoringAccounts.filter { restoreStatus(for: $0) == .connected }
    }

    func firstRestoredLogin(_ candidates: [SyncAccount], saved: [Account],
                            verifiedServer: (Account) -> String?) -> Account? {
        for account in candidates {
            if let login = restoredLogin(account, saved: saved, verifiedServer: verifiedServer) { return login }
        }
        return nil
    }

    func restoredLogin(_ account: SyncAccount, saved: [Account], verifiedServer: (Account) -> String?) -> Account? {
        guard let current = verifiedAccounts.first(where: { $0.id == account.id && $0.join == account.join }),
              let epoch = vault?.sessionEpochs?[current.id], vault?.keyChecks?[current.id] != current.join
        else { return nil }
        return saved.first { login in
            login.isSignedIn && login.tvOwner == nil && login.epoch == epoch &&
                login.serverUserId == current.account && current.contains(login.origin) &&
                verifiedServer(login) == current.server
        }
    }

    func connected(_ local: Account) throws {
        guard var state = vault, let matched = restoringAccounts.first(where: {
            $0.account == local.serverUserId && $0.contains(local.origin)
        }), local.isSignedIn, local.tvOwner == nil, let epoch = local.epoch,
            state.sessionEpochs?[matched.id] == epoch else { return }
        state.restoration?[matched.id] = .init(join: matched.join, status: .connected)
        try save(state)
    }

    /// Settings and first launch must agree on the identity being renewed.
    /// Never redirect to a different server, reuse a paired session, or
    /// resolve a pending device request just because sign-in started.
    func beginDirectSignIn(_ selected: SyncAccount, localID: String? = nil, router: AppRouter,
                           dismiss: () -> Void) throws {
        guard router.canOpenSyncAccount, !router.isSigningOut,
              let account = accounts.first(where: { $0.id == selected.id && $0.join == selected.join }),
              account.address == selected.address, account.created == selected.created else { throw SyncFailure.changed }
        let status = restoreStatus(for: account)
        guard status == nil || status == .connected || status?.canSignInDirectly == true else {
            throw SyncFailure.changed
        }
        let logins = try AccountStore.shared.accounts()
        let matches = logins.filter {
            $0.serverUserId == account.account && (account.contains($0.origin) || Self.matchServer($0) == account.server)
        }
        guard !matches.contains(where: { $0.tvOwner != nil }) else { throw SyncFailure.changed }
        let local = matches.first {
            (localID == nil || $0.id == localID) && account.contains($0.origin) &&
                Self.matchServer($0) == account.server
        }
        guard localID == nil || local != nil else { throw SyncFailure.changed }
        let url = local?.origin ?? account.address
        let id = local?.serverId ?? ServerRegistry.serverId(for: url)
        let entry = ServerRegistry.shared.entry(matching: id)
        if let entry, entry.url != url || (entry.verifiedServerId != nil && entry.verifiedServerId != account.server) {
            throw SyncFailure.identity
        }
        if status?.canSignInDirectly == true {
            try beginRestoreSignIn(account, address: url, saved: logins)
        }
        dismiss()
        if let entry, entry.verifiedServerId == account.server {
            router.beginSignIn(onServer: entry.id, renewing: local?.localAccountId)
        } else {
            router.prefillServerSetup(with: url)
            router.resetToServerSetup()
        }
    }
}

/// A retry may outlive sign-in. Keep only the identity of the login
/// the person selected, and require a current session after unlock.
struct SyncLoginSelection: Identifiable, Equatable, Sendable, Codable {
    let id: String
    let server: String
    let user: String?
    let epoch: UUID?

    init(_ login: Account) {
        id = login.localAccountId
        server = login.serverId
        user = login.serverUserId
        epoch = login.epoch
    }

    func matches(_ login: Account) -> Bool { sameAccount(login) && login.isSignedIn && login.epoch == epoch }

    // A rejected refresh can clear the original credentials before the
    // person taps Sign In Again. The saved identity must still match.
    func canBeginRenewal(_ login: Account) -> Bool {
        matches(login) || (sameAccount(login) && login.needsSignIn && login.epoch == nil)
    }

    func acceptsRenewal(_ login: Account) -> Bool { sameAccount(login) && login.isSignedIn && login.epoch != epoch }

    private func sameAccount(_ login: Account) -> Bool {
        login.localAccountId == id && login.serverId == server && user != nil && login.serverUserId == user &&
            login.tvOwner == nil
    }
}

/// Keep the result visible after profile review, but never offer a TV
/// invitation for a removed or replaced membership.
struct SyncJoinReview {
    let id: String
    let join: String

    init(_ account: SyncAccount) {
        id = account.id
        join = account.join
    }

    func current(in verified: [SyncAccount]) -> SyncAccount? {
        verified.first { $0.id == id && $0.join == join }
    }
}

/// A server login can outlive the sheet. Resume only the account the
/// person chose to renew, on the same server and the same Sync record.
/// Other rows keep their individual next actions in the encrypted vault.
struct SyncEnrollmentResume: Identifiable, Equatable {
    let login: SyncLoginSelection
    let deployment: String
    let record: Data?
    let base: String
    let enabledHere: Bool
    var id: String { login.id }

    func renewed(with signedIn: Account) -> Self? {
        guard login.acceptsRenewal(signedIn) else { return nil }
        return Self(login: SyncLoginSelection(signedIn), deployment: deployment, record: record,
                    base: base, enabledHere: enabledHere)
    }
}

extension SyncRestoreResult.Status {
    var title: LocalizedStringResource {
        switch self {
        case .pending: .siloSyncRestorePending
        case .connected: .siloSyncRestoreReady
        case .approval: .siloSyncRestoreApproval
        case .offline: .siloSyncRestoreOffline
        case .provider, .manual: .accountSignInAgain
        case .denied: .siloSyncAccessDeclined
        case .pin: .siloSyncNeedsPIN
        case .review: .siloSyncReviewSignIn
        case .address: .siloSyncAddressSaved
        }
    }

    var message: LocalizedStringResource {
        switch self {
        case .approval: .siloSyncRestoreApprovalHelp
        case .denied: .siloSyncRestoreDeniedHelp
        case .provider: .siloSyncProviderRenewal
        case .manual, .address: .siloSyncRestoreManual
        case .pin: .siloSyncRequestPIN
        case .review: .siloSyncIdentityError
        default: title
        }
    }
}

struct SyncRestoreSection: View {
    let store: SyncStore
    var members: [SyncAccount]? = nil
    let direct: (SyncAccount) -> Void
    let retry: (SyncAccount) -> Void

    var body: some View {
        let outstanding = (members ?? store.restoringAccounts).filter {
            if let status = store.restoreStatus(for: $0) { return status != .connected }
            return false
        }
        if !outstanding.isEmpty {
            Section(.siloSyncRestoreAccounts) {
                ForEach(outstanding) { account in
                    let status = store.restoreStatus(for: account) ?? .review
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: account.displayLabel)
                        Text(status.message).foregroundStyle(.secondary)
                        if status.canRetry {
                            Button(.commonRetry) { retry(account) }
                                .buttonStyle(.borderless)
                        }
                        if status.canSignInDirectly {
                            Button(.siloSyncDirectSignIn) { direct(account) }.buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
    }
}

enum SyncFirstWatch {
    static let watched = "silo.sync.finishedPlayback"
    static let offered = "silo.sync.offered"
    static func shouldOffer(watched: Bool, offered: Bool, enabled: Bool, child: Bool?) -> Bool {
        watched && !offered && !enabled && child == false
    }

    static func completed() {
        let settings = UserDefaults.standard
        if !settings.bool(forKey: watched) { settings.set(true, forKey: watched) }
    }
}
#endif
