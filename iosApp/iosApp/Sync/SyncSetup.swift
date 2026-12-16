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
        let batch = restoringAccounts
        guard !batch.contains(where: { vault?.restoration?[$0.id]?.status == .pending }) else { return [] }
        return batch.filter { vault?.restoration?[$0.id]?.status == .connected }
    }

    var hasAutomaticRestoration: Bool {
        restoringAccounts.contains {
            let status = vault?.restoration?[$0.id]?.status
            return status == .pending || status == .connected
        }
    }

    func availableLogins(_ saved: [Account]) -> [Account] {
        let existing = accounts
        return saved.filter { local in
            !existing.contains { remote in
                local.serverUserId == remote.account && remote.contains(local.origin)
                    && vault?.unverified?[remote.id] != remote.join
                    && vault?.keyChecks?[remote.id] != remote.join
                    && !(vault?.restoration?[remote.id]?.join == remote.join &&
                         vault?.restoration?[remote.id]?.status == .manual)
            }
        }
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
        }) else { return }
        state.restoration?[matched.id] = .init(join: matched.join, status: .connected)
        try save(state)
    }
}

/// A retry may outlive sign-in. Keep only the identity of the login
/// the person selected, and require a current session after unlock.
struct SyncLoginSelection: Identifiable, Equatable, Sendable {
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

struct SyncEnrollmentFailure {
    let label: String
    let renewal: SyncLoginSelection?

    init(_ login: Account, error: Error) {
        label = SyncAccount.label(username: login.username, server: login.origin)
        switch error as? SyncFailure {
        case .sessionCannotManageKeys, .renewSignIn: renewal = SyncLoginSelection(login)
        default: renewal = nil
        }
    }
}

/// Renewal leaves the settings sheet. Carry only identities through sign-in,
/// including the membership version of each outstanding profile decision or
/// failed profile delivery.
struct SyncEnrollmentResume: Identifiable, Equatable {
    struct PendingDelivery: Equatable {
        let join: String
        let outcome: SyncEnrollmentProfileOutcome
    }

    let login: SyncLoginSelection
    let remaining: [SyncLoginSelection]
    let profiles: [String: String]
    let deliveries: [String: PendingDelivery]
    let syncProfiles: Bool
    let enabledHere: Bool
    var id: String { login.id }

    init(login: SyncLoginSelection, remaining: [SyncLoginSelection], profiles: [String: String],
         deliveries: [String: PendingDelivery] = [:], syncProfiles: Bool = true, enabledHere: Bool = false) {
        self.login = login
        self.remaining = remaining
        self.profiles = profiles
        self.deliveries = deliveries
        self.syncProfiles = syncProfiles
        self.enabledHere = enabledHere
    }

    func renewed(with signedIn: Account) -> Self? {
        guard login.acceptsRenewal(signedIn) else { return nil }
        return Self(login: SyncLoginSelection(signedIn), remaining: remaining, profiles: profiles,
                    deliveries: deliveries, syncProfiles: syncProfiles, enabledHere: enabledHere)
    }

    func choices(in available: [Account]) -> Set<String> {
        let selected = [login] + remaining
        return Set(available.filter { account in selected.contains { $0.matches(account) } }.map(\.id))
    }

    func pendingProfiles(in accounts: [SyncAccount]) -> [SyncAccount] {
        accounts.filter { profiles[$0.id] == $0.join && $0.consent == nil }
    }

    func pendingDeliveries(in accounts: [SyncAccount]) -> [(SyncAccount, SyncEnrollmentProfileOutcome)] {
        accounts.compactMap { member in
            guard let entry = deliveries[member.id], entry.join == member.join, member.consent == true else { return nil }
            return (member, entry.outcome)
        }
    }
}

struct SyncSetup: View {
    let store: SyncStore
    let available: [Account]
    let verifying: Account?
    @Binding var pin: String
    @Binding var chosen: Set<String>
    let confirm: ([Account]) -> Void
    let cancel: () -> Void

    var body: some View {
        Section {
            ForEach(store.accounts) { account in
                Label { Text(verbatim: account.displayLabel) } icon: { Image(systemName: "checkmark.circle.fill") }
            }
            ForEach(available) { login in
                Toggle(isOn: Binding(get: { chosen.contains(login.id) }, set: { include in
                    if include { chosen.insert(login.id) } else { chosen.remove(login.id) }
                })) { Text(verbatim: SyncAccount.label(username: login.username, server: login.origin)) }
                if verifying?.id == login.id && chosen.contains(login.id) {
                    SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: $pin)
                }
            }
            let selected = available.filter { chosen.contains($0.id) }
            let count = store.accounts.count + selected.count
            LabeledContent { Text(verbatim: String(count)) } label: { Text(.siloSyncSetupIncluded) }
            if count == 0 && available.isEmpty {
                Text(.siloSyncSetupEmpty).foregroundStyle(.secondary)
                Button(.siloSyncSetupSaveEmpty) { confirm([]) }
            } else {
                Button(.siloSyncEnable) { confirm(selected) }.disabled(count == 0)
            }
            Button(.commonCancel, role: .cancel, action: cancel)
        } header: { Text(.siloSyncSetupReview) } footer: { Text(.siloSyncSetupDetails) }
        .onChange(of: verifying?.id, initial: true) { _, id in
            if let id { chosen.insert(id) }
        }
    }
}

struct SyncRestoreSection: View {
    let store: SyncStore
    var members: [SyncAccount]? = nil
    let direct: (SyncAccount) -> Void
    let retry: (SyncAccount) -> Void

    var body: some View {
        let outstanding = (members ?? store.restoringAccounts).filter { store.vault?.restoration?[$0.id]?.status != .connected }
        if !outstanding.isEmpty {
            Section(.siloSyncRestoreAccounts) {
                ForEach(outstanding) { account in
                    let status = store.vault?.restoration?[account.id]?.status ?? .pending
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: account.displayLabel)
                        Text(message(status)).foregroundStyle(.secondary)
                        if status != .manual && status != .provider {
                            Button(.siloSyncConnect) { retry(account) }
                                .buttonStyle(.borderless)
                        }
                        if status != .pending { Button(.siloSyncDirectSignIn) { direct(account) }.buttonStyle(.borderless) }
                    }
                }
            }
        }
    }

    private func message(_ status: SyncRestoreResult.Status) -> LocalizedStringResource {
        switch status {
        case .pending: .siloSyncRestorePending
        case .connected: .siloSyncAccountAdded
        case .approval: .siloSyncApproval
        case .denied: .signInTvErrorDeclined
        case .provider: .siloSyncProviderRenewal
        case .manual: .siloSyncRestoreManual
        case .offline: .siloSyncRestoreLater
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
