#if !os(tvOS)
import SwiftUI

/// A one-time comparison. Keep the confirmation free of credentials and bind
/// it to both the remote version and the exact local sessions under review.
struct SyncDeviceMatch: Equatable {
    struct Row: Identifiable, Equatable {
        let id: String
        let identity: SyncAccountLabel
        let server: String
        let user: String?
        let epoch: UUID?
        let join: String?
    }

    let record: Data
    let version: Int
    let keep: [Row]
    let add: [Row]
    let remove: [Row]
    let shared: Bool
    let blocked: Bool

    var empty: Bool { keep.isEmpty && add.isEmpty }
    var canRemove: Bool { !blocked && !keep.isEmpty && add.isEmpty && !remove.isEmpty }
    var matched: Bool { !blocked && !empty && add.isEmpty && remove.isEmpty }
    /// The device and the list differ in a way the match page can act on.
    var needsReview: Bool { !matched && !empty }

    init(state: SyncVault, saved: [Account], verifiedServer: (Account) -> String?) throws {
        guard let remote = state.remote, state.uncertainDelete == nil, state.pendingRecovery == nil,
              state.publication == nil, state.pending.isEmpty else { throw SyncFailure.changed }
        record = remote.record
        version = remote.version
        let members = try SyncAccount.all(state.list.syncObjects("servers"))
        var unresolved = state.departures?.isEmpty == false
        var kept = [Row]()
        var missing = [Row]()
        var extras = [Row]()
        let personal = saved.filter { $0.tvOwner == nil }
        let paired = saved.filter { $0.tvOwner != nil }
        shared = !paired.isEmpty
        for member in members {
            let matches = personal.filter {
                verifiedServer($0) == member.server && $0.serverUserId == member.account
            }
            // A shared iPad may already have this identity. A manual sign-in
            // would replace the paired owner, so don't offer it as a repair.
            if matches.count > 1 || paired.contains(where: {
                $0.serverUserId == member.account &&
                    (verifiedServer($0) == member.server || member.contains($0.origin))
            }) { unresolved = true }
            let known = state.unverified?[member.id] != member.join && state.keyChecks?[member.id] != member.join
            if known, let login = matches.first, login.isSignedIn,
               member.contains(login.origin), state.sessionEpochs?[member.id] == login.epoch {
                kept.append(Row(id: login.id, identity: SyncAccountLabel(member: member), server: login.serverId,
                                user: login.serverUserId, epoch: login.epoch, join: member.join))
            } else {
                missing.append(Row(id: member.id, identity: SyncAccountLabel(member: member), server: member.server,
                                   user: member.account, epoch: nil, join: member.join))
            }
        }
        for login in personal {
            let verified = verifiedServer(login)
            if members.contains(where: { $0.server == verified && $0.account == login.serverUserId }) { continue }
            // Never guess whether a migrated account or a moved address is
            // already on the list. A matching name alone proves nothing.
            if login.serverUserId == nil || (verified == nil && members.contains(where: {
                $0.contains(login.origin) || $0.account == login.serverUserId
            })) || members.contains(where: { state.sessionEpochs?[$0.id] == login.epoch && login.epoch != nil }) {
                unresolved = true
                continue
            }
            // The same user may also be paired at a different address of
            // this server. Resolve ownership before offering either removal.
            if paired.contains(where: { other in
                guard other.serverUserId == login.serverUserId else { return false }
                return other.serverId == login.serverId || other.origin == login.origin ||
                    (verified != nil && (verifiedServer(other) == verified || other.tvOwner?.server == verified))
            }) {
                unresolved = true
                continue
            }
            extras.append(Row(id: login.id,
                              identity: SyncAccountLabel(login: login),
                              server: login.serverId, user: login.serverUserId, epoch: login.epoch, join: nil))
        }
        keep = kept
        add = missing
        remove = extras.sorted { $0.id < $1.id }
        blocked = unresolved
    }
}

extension SyncStore {
    static func matchServer(_ login: Account) -> String? {
        guard let entry = ServerRegistry.shared.entry(matching: login.serverId),
              entry.url == login.origin else { return nil }
        return entry.verifiedServerId
    }

    func deviceMatch(saved: [Account]) throws -> SyncDeviceMatch {
        guard let state = vault else { throw SyncFailure.storage }
        return try SyncDeviceMatch(state: state, saved: saved, verifiedServer: Self.matchServer)
    }

    func readDeviceMatch() async throws -> SyncDeviceMatch {
        guard !hasUnpublishedChanges, vault?.uncertainDelete == nil else { throw SyncFailure.changed }
        // Require an online read even if opening Settings just refreshed the cache.
        try await refresh(force: true, settle: false, requireRecord: true)
        try Task.checkCancellation()
        return try deviceMatch(saved: AccountStore.shared.accounts())
    }

    func restoreForMatch(_ review: SyncDeviceMatch) async throws {
        guard !review.blocked, !review.add.isEmpty, try await readDeviceMatch() == review, var state = vault else { throw SyncFailure.changed }
        let saved = try AccountStore.shared.accounts()
        var queue = state.restoration ?? [:]
        for row in review.add {
            guard let member = accounts.first(where: { $0.id == row.id && $0.join == row.join }) else {
                throw SyncFailure.changed
            }
            // An existing manual session is never silently replaced. Route it
            // through explicit sign-in before it can count as restored.
            let manual = member.person == nil || state.unverified?[member.id] == member.join ||
                state.keyChecks?[member.id] == member.join || saved.contains {
                    $0.serverUserId == member.account && (member.contains($0.origin) || Self.matchServer($0) == member.server)
                }
            queue[row.id] = .init(join: member.join, status: manual ? .manual : .pending)
        }
        state.restoration = queue
        try save(state)
        for row in review.add {
            try Task.checkCancellation()
            guard let member = restoringAccounts.first(where: { $0.id == row.id && $0.join == row.join }) else {
                throw SyncFailure.changed
            }
            if vault?.restoration?[row.id]?.status == .pending { try await introduce(member) }
        }
    }
}

struct SyncMatchLink<Destination: View>: View {
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink(destination: destination) {
            Label(.siloSyncMatchDevice, systemImage: "arrow.down.circle")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SyncMatchSummary: View {
    let review: SyncDeviceMatch
    var needsSignIn = false
    let restore: () -> Void
    let remove: () -> Void
    @State private var confirming = false

    var body: some View {
        if review.empty {
            status(.siloSyncMatchEmpty, symbol: "person.crop.circle.badge.plus", color: .secondary)
        } else {
            if review.matched {
                status(.siloSyncMatchComplete, symbol: "checkmark.circle.fill", color: .green)
            }
            if !needsSignIn && !review.add.isEmpty {
                Section {
                    accounts(review.add, symbol: "arrow.down.circle.fill", color: .accentColor)
                    if !review.blocked {
                        Button(.siloSyncMatchRestore, action: restore)
                    }
                } header: {
                    Text(.siloSyncMatchAdd)
                } footer: {
                    if !review.blocked { Text(.siloSyncMatchIntro) }
                }
            }
            if !review.keep.isEmpty {
                Section(.siloSyncMatchKeep) {
                    accounts(review.keep, symbol: "checkmark.circle.fill", color: .green)
                }
            }
            if !review.remove.isEmpty {
                Section {
                    accounts(review.remove, symbol: "minus.circle.fill", color: .red)
                    if review.canRemove {
                        Button(.siloSyncMatchConfirm, role: .destructive) { confirming = true }
                            .confirmationDialog(.siloSyncMatchDevice, isPresented: $confirming,
                                                titleVisibility: .visible) {
                                Button(.siloSyncMatchConfirm, role: .destructive, action: remove)
                                Button(.commonCancel, role: .cancel) {}
                            } message: {
                                Text(verbatim: review.remove.map(\.identity.description).joined(separator: "\n") +
                                    "\n\n" + AppLanguage.string(.siloSyncMatchWarning))
                            }
                    }
                } header: {
                    Text(.siloSyncMatchRemove)
                } footer: {
                    if review.canRemove { Text(.siloSyncMatchWarning) }
                }
            }
            if review.shared {
                Label(.siloSyncMatchShared, systemImage: "person.2")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if review.blocked {
                Label(.siloSyncMatchBlocked, systemImage: "exclamationmark.triangle")
            }
        }
    }

    private func accounts(_ rows: [SyncDeviceMatch.Row], symbol: String, color: Color) -> some View {
        ForEach(rows) { row in
            SyncAccountLine(identity: row.identity, symbol: symbol, color: color)
                .padding(.vertical, 3)
        }
    }

    private func status(_ message: LocalizedStringResource, symbol: String, color: Color) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(color).accessibilityHidden(true)
            Text(message).font(.headline).multilineTextAlignment(.center)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .accessibilityElement(children: .combine)
    }
}
#endif
