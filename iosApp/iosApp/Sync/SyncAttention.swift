#if !os(tvOS)
import SwiftUI

/// The parent count and the row below it must use the same verified memberships.
/// In particular, enrolling another recovery method does not finish a sign-in.
struct SyncOverview {
    enum State: Equatable {
        case ready, address, renew, publishing, restore(SyncRestoreResult.Status)

        var label: LocalizedStringResource {
            switch self {
            case .ready: .siloSyncRestoreReady
            case .address: .siloSyncAddressSaved
            case .renew: .accountSignInAgain
            case .publishing: .siloSyncPendingChanges
            case .restore(let status): status.title
            }
        }
    }

    struct Server: Identifiable {
        let group: SyncServerGroup
        let states: [String: State]

        var id: String { group.id }
        var readyCount: Int { states.values.filter { $0 == .ready }.count }
        var ready: Bool { !states.isEmpty && readyCount == states.count }
        var label: LocalizedStringResource {
            if ready { return .siloSyncRestoreReady }
            if states.isEmpty { return .siloSyncAddressSaved }
            if states.count == 1, let state = states.values.first { return state.label }
            return .siloSyncManageAccountsReady(count: states.count, readyCount)
        }
    }

    let servers: [Server]
    let local: [Account]
    var readyCount: Int { servers.filter(\.ready).count }
    let localAttention: Bool
    let profileAttention: Bool
    var needsAttention: Bool { localAttention || profileAttention || servers.contains { !$0.ready } }

    @MainActor
    init(store: SyncStore, saved: [Account], verifiedServer: (Account) -> String?) {
        let accounts = store.accounts
        let logins = saved.filter { $0.isSignedIn && $0.tvOwner == nil }
        let byServer = Dictionary(grouping: logins, by: verifiedServer)
        let vault = store.vault
        var included = Set<String>()
        var result = [Server]()
        for row in store.servers {
            guard let group = SyncServerGroup(row, accounts: accounts), included.insert(group.id).inserted else { continue }
            var states = [String: State]()
            for member in group.accounts {
                let id = member.id
                if let status = store.restoreStatus(for: member), status != .connected {
                    states[id] = .restore(status)
                } else if vault?.unverified?[id] == member.join || vault?.keyChecks?[id] == member.join {
                    states[id] = .renew
                } else if vault?.pending[id] != nil || vault?.publication != nil {
                    states[id] = .publishing
                } else if group.password {
                    states[id] = .address
                } else if let epoch = vault?.sessionEpochs?[id], byServer[group.id]?.contains(where: {
                    $0.serverUserId == member.account && $0.epoch == epoch && member.contains($0.origin)
                }) == true {
                    states[id] = .ready
                } else {
                    states[id] = .renew
                }
            }
            result.append(Server(group: group, states: states))
        }
        servers = result
        // Exclude paired logins, already-linked aliases and ambiguous identities.
        var seen = Set<[String]>()
        local = logins.filter { login in
            guard let user = login.serverUserId, !user.isEmpty, let server = verifiedServer(login),
                  !accounts.contains(where: { $0.server == server && $0.account == user }) else { return false }
            return seen.insert([server, user]).inserted
        }
        localAttention = local.contains { store.enrollmentIssue(for: $0) != nil }
        profileAttention = accounts.contains { SyncProfileAttention.shared.contains($0) }
    }
}

struct SyncPrivacySection: View {
    let store: SyncStore

    var body: some View {
        let address = store.vault?.remote?.store ?? SyncServices.selected.store
        Section {
            if address == SyncPlatform.hosted || address == SyncPlatform.store {
                Text(.siloSyncManageHosted)
            }
            LabeledContent { Text(verbatim: address).textSelection(.enabled) } label: { Text(.siloSyncStore) }
        }
        Section {
            Label(.siloSyncManagePrivate, systemImage: "lock.fill")
            Label(.siloSyncManageServiceInfo, systemImage: "icloud")
            Label(.siloSyncManageTrustedBrowser, systemImage: "safari")
        }
    }
}

extension SyncStore {
    /// Only a summary belongs on the locked parent settings screen.
    var settingsStatus: LocalizedStringResource {
        if !attention.isEmpty { return .siloSyncAttention }
        guard enabled else { return .settingsOff }
        guard let saved = try? SyncSettings.personalLogins() else { return .siloSyncAttention }
        let overview = SyncOverview(store: self, saved: saved, verifiedServer: Self.matchServer)
        if overview.needsAttention || recoveryNeedsAttention || lostReview != nil ||
            hasUnboundAdminPasskeys || passkeyApprovalIncomplete { return .siloSyncAttention }
        return .settingsOn
    }
}

/// One piece of work Sync still owes. The hub lists them together so nobody
/// has to look for them on the screen where each began.
struct SyncAttentionItem: Identifiable {
    let id: String
    let title: LocalizedStringResource
    var subject: String?
    var note: LocalizedStringResource?
    let systemImage: String
}

extension SyncStore {
    var pendingAppRemovals: [String] {
        guard let state = vault, let work = try? SyncPage.pending(state) else { return [] }
        return work.filter { $0["kind"] as? String == "app" }.map { row in
            ["account", "server", "name"].compactMap { row[$0] as? String }.joined(separator: " · ")
        }
    }

    /// Everything one reconcile can retry, in the order a person should read it.
    var attention: [SyncAttentionItem] {
        var items = [SyncAttentionItem]()
        if vault?.uncertainDelete != nil {
            items.append(.init(id: "delete", title: .siloSyncDeleteUncertain, systemImage: "exclamationmark.triangle"))
        }
        if hasUnpublishedChanges {
            items.append(.init(id: "changes", title: .siloSyncPendingChanges, systemImage: "arrow.triangle.2.circlepath"))
        }
        if !pendingNotices.isEmpty || vault?.tvReservations?.isEmpty == false ||
            vault?.tvPendingReaders?.isEmpty == false {
            items.append(.init(id: "notices", title: .siloSyncPendingTV, systemImage: "tv"))
        }
        for account in pendingPasskeyRemovals {
            items.append(.init(id: "passkey/" + account.id, title: .siloSyncPasskeyRemovalFailed,
                               subject: account.displayLabel,
                               note: vault?.sessionEpochs?[account.id] == nil ? .accountSignInAgain : nil,
                               systemImage: "person.badge.key"))
        }
        for account in pendingSignOuts {
            items.append(.init(id: "sign-out/" + account.id, title: .siloSyncSignOutPending, subject: account.displayLabel,
                               note: needsServerCleanup(account) ? .siloSyncManualCleanup : nil,
                               systemImage: "person.crop.circle.badge.clock"))
        }
        for tv in pendingTVRemovals {
            let destinations = servers.compactMap { row -> String? in
                guard tv.servers[row.mergeText("server_id")] != nil else { return nil }
                return ServerIdentity.usable(row["name"] as? String) ?? row.mergeText("server_id")
            }
            let subject = ([tv.name] + destinations).joined(separator: " · ")
            items.append(.init(id: "tv/" + tv.id, title: .siloSyncRemovalPending, subject: subject,
                               note: legacyReviewNeeded(tv.id) ? .siloSyncManualCleanup : nil, systemImage: "tv"))
        }
        for account in pendingDeviceAccounts {
            items.append(.init(id: "device/" + account.id, title: .siloSyncRemovalPending, subject: account.displayLabel,
                               systemImage: "desktopcomputer"))
        }
        for (index, app) in pendingAppRemovals.enumerated() {
            items.append(.init(id: "app/\(index)", title: .siloSyncRemovalPending, subject: app, systemImage: "app.badge"))
        }
        return items
    }
}

struct SyncAttentionSection: View {
    let store: SyncStore
    let retry: () -> Void

    var body: some View {
        let items = store.attention
        if !items.isEmpty {
            Section(.siloSyncAttention) {
                ForEach(items) { item in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                            if let subject = item.subject {
                                Text(verbatim: subject).foregroundStyle(.secondary)
                            }
                            if let note = item.note {
                                Text(note).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } icon: { Image(systemName: item.systemImage) }
                }
                Button(.commonTryAgain, action: retry)
            }
        }
    }
}
#endif
