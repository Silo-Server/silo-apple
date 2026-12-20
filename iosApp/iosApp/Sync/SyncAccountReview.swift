#if !os(tvOS)
import SwiftUI

struct SyncAccountReview: Identifiable {
    enum Reason: Equatable {
        case reused, uncertain

        static func check(saved: String?, incoming: String?, unverified: Bool) throws -> Self? {
            if let saved = try SyncSignIn.accountTime(saved), let incoming = try SyncSignIn.accountTime(incoming) {
                return saved == incoming ? nil : .reused
            }
            return unverified ? .uncertain : nil
        }
    }

    enum Decision { case same, replace, cancel }

    let id: UUID
    let reason: Reason
    let label: String
    let answer: CheckedContinuation<Decision, Never>
}

extension SyncStore {
    var verifiedAccounts: [SyncAccount] { accounts.filter { vault?.unverified?[$0.id] != $0.join } }

    func reviewLogin(_ prior: SyncAccount, created: String?, username: String, unverified: Bool) async throws -> Bool {
        guard let reason = try SyncAccountReview.Reason.check(saved: prior.created, incoming: created, unverified: unverified)
        else { return false }
        guard canReviewAccount, identityReview == nil else { throw CancellationError() }
        try Task.checkCancellation()
        let id = UUID()
        let decision = await withTaskCancellationHandler {
            await withCheckedContinuation { (answer: CheckedContinuation<SyncAccountReview.Decision, Never>) in
                let label = "\(prior.address)\n\(prior.username) → \(username)"
                identityReview = SyncAccountReview(id: id, reason: reason, label: label, answer: answer)
            }
        } onCancel: {
            Task { @MainActor in
                if self.identityReview?.id == id { self.resolveReview(.cancel) }
            }
        }
        try Task.checkCancellation()
        switch decision {
        case .cancel: throw CancellationError()
        case .same:
            guard reason == .uncertain else { throw SyncFailure.identity }
            return false
        case .replace: return true
        }
    }

    func resolveReview(_ decision: SyncAccountReview.Decision) {
        guard let review = identityReview else { return }
        identityReview = nil
        review.answer.resume(returning: decision)
    }

    static func replaceMembership(_ prior: SyncAccount, in list: inout SyncJSON, at now: String) throws {
        // A removal wins ties. Give the new join a distinct, later timestamp,
        // including when replaying the pending edit after a network failure.
        let format = SyncDeviceWork.formatter
        guard let date = format.date(from: now) else { throw SyncFailure.malformed }
        let cutoff = format.string(from: date.addingTimeInterval(-0.001))
        guard prior.join <= cutoff, cutoff < now else { throw SyncFailure.changed }
        try recordRemoval(prior, in: &list, at: cutoff)
        var servers = try list.syncObjects("servers")
        guard let i = servers.firstIndex(where: { $0["server_id"] as? String == prior.server })
        else { throw SyncFailure.changed }
        var accounts = try servers[i].syncObjects("accounts")
        let retired = list.mergeMap("removed").mergeRows("accounts").first { $0["id"] as? String == prior.id }
        var member: SyncJSON = [
            "account_id": prior.account, "added_at": now,
            "server_joined_at": servers[i]["added_at"] as? String ?? SyncMerge.earliest
        ]
        member["retired_person_key_ids"] = retired?["person_key_ids"]
        accounts.append(member)
        servers[i]["accounts"] = accounts
        list["servers"] = servers
    }

    static func refreshMembership(_ prior: SyncAccount, in list: inout SyncJSON, at now: String) throws {
        var servers = try list.syncObjects("servers")
        guard let i = servers.firstIndex(where: { $0["server_id"] as? String == prior.server })
        else { throw SyncFailure.changed }
        var entries = try servers[i].syncObjects("accounts")
        guard let j = entries.firstIndex(where: {
            $0["account_id"] as? String == prior.account && $0["added_at"] as? String == prior.join
        }) else { throw SyncFailure.changed }
        var removed = list.mergeMap("removed")
        let retired = Set(SyncMerge.personIDs(entries[j]))
        if !retired.isEmpty {
            entries[j]["retired_person_key_ids"] = retired.sorted()
            var marks = try removed.syncObjects("accounts")
            if let index = marks.firstIndex(where: { $0["id"] as? String == prior.id }) {
                marks[index]["person_key_ids"] = retired.union(marks[index].mergeStrings("person_key_ids")).sorted()
            } else {
                marks.append(["id": prior.id, "at": SyncMerge.earliest, "person_key_ids": retired.sorted()])
            }
            removed["accounts"] = marks
        }
        var changes = entries[j].mergeMap("changed")
        let latest = removed.mergeRows("devices").map { $0.mergeText("at") }.max() ?? ""
        let previous = max(latest, entries[j].stamp("person_key"))
        changes["person_key"] = try SyncConnection.after(max(now, prior.join), previous)
        changes["person_public_key"] = nil
        entries[j]["person_key"] = nil
        entries[j]["person_public_key"] = nil
        entries[j]["changed"] = changes
        list["removed"] = removed
        servers[i]["accounts"] = entries
        list["servers"] = servers
    }
}

extension SyncVault {
    mutating func forgetHoldings(_ prior: SyncAccount) {
        keys[prior.id] = nil
        clearPendingApprovalKey(prior.id)
        pending[prior.id] = nil
        pendingPersonKeys?[prior.id] = nil
        sessionEpochs?[prior.id] = nil
        tvOffers = tvOffers?.filter { _, offer in
            offer.server != prior.server || offer.account != prior.account
        }
        UserDefaults.standard.removeObject(forKey: prior.skippedSettingsKey)
    }
}

struct SyncAccountReviewView: View {
    let store: SyncStore
    let review: SyncAccountReview
    @State private var replacing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: review.label).privacySensitive()
            if review.reason == .uncertain && !replacing {
                Text(.siloSyncSameAccount).font(.headline)
                Text(.siloSyncAccountUncertain)
                Button(.downloadsManagerKeep) { store.resolveReview(.same) }
                Button(.signInDifferentAccount) { replacing = true }
            } else {
                Text(.siloSyncReplaceAccount).font(.headline)
                if review.reason == .reused { Text(.siloSyncAccountReused) }
                Button(.loginReplaceConfirm, role: .destructive) { store.resolveReview(.replace) }
            }
            Button(.commonCancel, role: .cancel) { store.resolveReview(.cancel) }
        }
        .padding(24)
        .syncScrollIfNeeded()
        .frame(maxWidth: 440)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }
}

private struct SyncAccountReviewModifier: ViewModifier {
    let store: SyncStore
    let unlocked: Bool
    let active: Bool
    @State private var presenterID: UUID

    init(store: SyncStore, unlocked: Bool, active: Bool, presenterID: UUID?) {
        self.store = store
        self.unlocked = unlocked
        self.active = active
        _presenterID = State(initialValue: presenterID ?? UUID())
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(
                get: { active && unlocked ? store.identityReview : nil },
                set: { if $0 == nil && active { store.resolveReview(.cancel) } }
            )) { review in
                SyncAccountReviewView(store: store, review: review)
            }
            .onChange(of: active && unlocked, initial: true) { _, ready in
                store.setAccountReviewPresenter(presenterID, active: ready)
            }
            .onDisappear {
                store.setAccountReviewPresenter(presenterID, active: false)
            }
    }
}

extension View {
    @MainActor func syncAccountReview(store: SyncStore, unlocked: Bool, active: Bool = true,
                                      presenterID: UUID? = nil) -> some View {
        modifier(SyncAccountReviewModifier(store: store, unlocked: unlocked, active: active, presenterID: presenterID))
    }
}
#endif
