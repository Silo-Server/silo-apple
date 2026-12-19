#if !os(tvOS)
import SwiftUI

/// The parent count and the row below it must use the same verified memberships.
/// In particular, enrolling another recovery method does not finish a sign-in.
struct SyncOverview {
    enum State: Equatable {
        case ready, signedInHere, signIn, renew, publishing, restore(SyncRestoreResult.Status)

        var usableHere: Bool { self == .ready || self == .signedInHere }

        var requiresDirectSignIn: Bool {
            switch self {
            case .signIn, .restore(.address), .restore(.manual), .restore(.provider), .restore(.pin), .restore(.review): true
            default: false
            }
        }

        var label: LocalizedStringResource {
            switch self {
            case .ready: .siloSyncRestoreReady
            case .signedInHere: .settingsAccountSignedIn
            case .signIn: .commonSignIn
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
        var readyCount: Int { states.values.filter(\.usableHere).count }
        var ready: Bool { !states.isEmpty && readyCount == states.count }
        var label: LocalizedStringResource {
            if ready { return group.password ? .settingsAccountSignedIn : .siloSyncRestoreReady }
            if states.isEmpty { return .siloSyncAddressSaved }
            if states.count == 1, let state = states.values.first { return state.label }
            return .siloSyncManageAccountsReady(count: states.count, readyCount)
        }
    }

    let servers: [Server]
    let local: [Account]
    var readyCount: Int { servers.filter(\.ready).count }
    var summaryLabel: LocalizedStringResource {
        if servers.isEmpty { return .siloSyncSetupEmpty }
        // A saved address without a login is useful, but has no sign-in
        // to finish. Keep the total consistent with the visible rows.
        if servers.contains(where: { $0.states.isEmpty }) { return .siloSyncManageServerCount(servers.count) }
        return .siloSyncManageServersReady(count: servers.count, readyCount)
    }

    /// Keep the locked parent status and the actions on the unlocked page in sync.
    let actions: [SyncAttentionItem]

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
                let hasLogin = byServer[group.id]?.contains { login in
                    login.serverUserId == member.account && member.contains(login.origin) &&
                        (group.password || (login.epoch != nil && login.epoch == vault?.sessionEpochs?[id]))
                } == true
                if let status = store.outstandingSignIn(for: member, verifiedLocalLogin: hasLogin) {
                    states[id] = .restore(status)
                } else if vault?.unverified?[id] == member.join || vault?.keyChecks?[id] == member.join {
                    states[id] = .renew
                } else if vault?.pending[id] != nil || vault?.publication != nil {
                    states[id] = .publishing
                } else if group.password {
                    states[id] = hasLogin ? .signedInHere : .signIn
                } else {
                    states[id] = hasLogin ? .ready : .renew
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
        var issues = [SyncAttentionItem]()
        if store.lostReview != nil {
            issues.append(.init(id: "lost", title: .siloSyncManageSecure, systemImage: "lock.shield", route: .page(.lost)))
        }
        if let pending = vault?.pendingRecovery {
            issues.append(.init(id: "kit", title: .siloSyncRecoveryKit,
                                note: pending.id == nil ? .siloSyncKitCheckAgain : pending.explanation,
                                systemImage: "doc.badge.clock", route: .kit))
        } else if store.recoveryNeedsAttention {
            issues.append(.init(id: "backup", title: .siloSyncBackupReminder, systemImage: "key",
                                route: .page(.recovery)))
        }
        if store.hasUnboundAdminPasskeys || store.passkeyApprovalIncomplete {
            issues.append(.init(id: "verify", title: .siloSyncVerifyPasskey, note: .siloSyncPasskeyApprovalIncomplete,
                                systemImage: "person.badge.key", route: .passkeys))
        }
        for server in servers {
            for member in server.group.accounts {
                guard let state = server.states[member.id], !state.usableHere, state != .publishing else { continue }
                issues.append(.init(id: "login/" + member.id, title: state.label, subject: member.displayLabel,
                                    systemImage: "person.crop.circle", route: .account(member.id)))
            }
        }
        for login in local {
            guard let issue = store.enrollmentIssue(for: login) else { continue }
            issues.append(.init(id: "local/" + login.id, title: issue, subject: SyncAccountLabel(login: login).description,
                                systemImage: "person.crop.circle", route: .page(.accounts)))
        }
        if accounts.contains(where: { store.profileNeedsAttention($0) }) {
            issues.append(.init(id: "profiles", title: .siloSyncSharingPending, note: .siloSyncProfilePending,
                                systemImage: "person.2", route: .page(.profiles)))
        }
        actions = issues
    }
}

/// Recheck the exact local session when the user confirms. A new sign-in,
/// a new server at this address, or an Add to Sync invalidates the review.
struct SyncLocalSignOut {
    let login: SyncLoginSelection
    let deployment: String
    let request: AccountRemovalRequest

    @MainActor
    func matches(_ current: Account, store: SyncStore, verifiedServer: String?) -> Bool {
        store.enabled && login.matches(current) && verifiedServer == deployment &&
            request.serverId == login.server && request.action == .signOut(localAccountId: login.id) &&
            SyncEnrollmentPlan.membershipStatus(for: current, in: store, verifiedServer: deployment) == .notSynced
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
        return overview.actions.isEmpty ? .settingsOn : .siloSyncAttention
    }
}

/// Only actions that require a person have a route. Reconcile handles the rest.
struct SyncAttentionItem: Identifiable {
    let id: String
    let title: LocalizedStringResource
    var subject: String?
    var note: LocalizedStringResource?
    let systemImage: String
    var route: SyncRoute?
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
    var actions: [SyncAttentionItem] = []
    let retry: () -> Void

    var body: some View {
        let items = store.attention
        if !actions.isEmpty || !items.isEmpty {
            Section {
                ForEach(actions + items) { item in
                    if let route = item.route {
                        NavigationLink(value: route) { label(item) }
                    } else {
                        label(item)
                    }
                }
                if !items.isEmpty { Button(.commonTryAgain, action: retry) }
            } header: {
                Label(.siloSyncAttention, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    private func label(_ item: SyncAttentionItem) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                if let subject = item.subject { Text(verbatim: subject).foregroundStyle(.secondary) }
                if let note = item.note { Text(note).font(.subheadline).foregroundStyle(.secondary) }
            }
        } icon: { Image(systemName: item.systemImage) }
    }
}
#endif
