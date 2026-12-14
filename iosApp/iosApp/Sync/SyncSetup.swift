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

    func connected(_ local: Account) throws {
        guard var state = vault, let matched = restoringAccounts.first(where: {
            $0.account == local.serverUserId && $0.contains(local.origin)
        }) else { return }
        state.restoration?[matched.id] = .init(join: matched.join, status: .connected)
        try save(state)
    }
}

struct SyncSetup: View {
    let store: SyncStore
    let available: [Account]
    let verifying: Account?
    @Binding var pin: String
    let confirm: ([Account]) -> Void
    let cancel: () -> Void
    @State private var chosen = Set<String>()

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
            if count == 0 { Text(.siloSyncSetupEmpty).foregroundStyle(.secondary) }
            Button(count == 0 ? LocalizedStringResource.siloSyncSetupSaveEmpty : .siloSyncEnable) { confirm(selected) }
            Button(.commonCancel, role: .cancel, action: cancel)
        } header: { Text(.siloSyncSetupReview) } footer: { Text(.siloSyncSetupDetails) }
    }
}

struct SyncRestoreSection: View {
    let store: SyncStore
    let direct: (SyncAccount) -> Void

    var body: some View {
        let outstanding = store.restoringAccounts.filter { store.vault?.restoration?[$0.id]?.status != .connected }
        if !outstanding.isEmpty {
            Section(.siloSyncRestoreAccounts) {
                ForEach(outstanding) { account in
                    let status = store.vault?.restoration?[account.id]?.status ?? .pending
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: account.displayLabel)
                        Text(message(status)).foregroundStyle(.secondary)
                        if status != .manual && status != .provider {
                            Button(.siloSyncConnect) { Task { await store.run { _ = try await store.introduce(account) } } }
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
    static func completed() {
        let settings = UserDefaults.standard
        if !settings.bool(forKey: watched) { settings.set(true, forKey: watched) }
    }
}
#endif
