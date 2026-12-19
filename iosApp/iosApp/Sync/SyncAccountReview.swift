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

/// Freeze the list that determined the preview. An additional TV, grant or
/// account on the server requires another review before a removal.
struct SyncRemovalReview: Identifiable {
    let id = UUID()
    let server: String?
    let members: [SyncAccount]
    let keeping: [SyncAccount]
    private let record: Data?
    private let revision: Data?

    @MainActor init(store: SyncStore, members: [SyncAccount], server: String?) {
        self.server = server
        self.members = members
        record = store.vault?.remote?.record
        revision = store.vault?.listBytes.syncHash
        let affected = Set(members.map(\.id))
        let deployment = server ?? members.first?.server
        keeping = store.accounts.filter { $0.server == deployment && !affected.contains($0.id) }
    }

    @MainActor func matches(_ store: SyncStore) -> Bool {
        guard let state = store.vault, state.remote?.record == record,
              state.listBytes.syncHash == revision else { return false }
        let current = store.accounts
        if let server, Set(current.filter { $0.server == server }.map(\.id)) != Set(members.map(\.id)) { return false }
        return members.allSatisfy { member in
            current.contains { $0.id == member.id && $0.join == member.join && $0.created == member.created }
        }
    }
}

struct SyncAccountAccessSection: View {
    let store: SyncStore
    let members: [SyncAccount]

    var body: some View {
        let devices = store.deviceAccess
        let tvs = devices.filter { $0.kind == "tv" }
        Section(.siloSyncManageDevices) {
            Label(.siloSyncManageThisDevice(DeviceNoun.current), systemImage: "checkmark.circle")
            ForEach(devices.filter { $0.kind != "tv" && $0.id != store.vault?.id }) { entry in
                Label { Text(verbatim: entry.name) } icon: { Image(systemName: entry.icon) }
            }
        }
        scopedAccess(tvs, title: .siloSyncManageTvs)
        scopedAccess(store.connectedApps, title: .siloSyncConnectedApps)
    }

    @ViewBuilder private func scopedAccess(_ entries: [SyncAccessEntry], title: LocalizedStringResource) -> some View {
        let grants = entries.filter { entry in members.contains(where: entry.includes) }
        if !grants.isEmpty {
            Section(title) {
                ForEach(grants) { entry in
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: entry.name)
                            ForEach(members.filter(entry.includes)) { member in
                                Text(verbatim: member.displayLabel).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } icon: { Image(systemName: entry.icon) }
                }
            }
        }
    }
}

struct SyncRemovalView: View {
    let store: SyncStore
    let review: SyncRemovalReview
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if review.matches(store) {
                    Section {
                        ForEach(review.members) { member in
                            VStack(alignment: .leading) {
                                Text(verbatim: member.displayLabel)
                                Text(verbatim: member.address).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } footer: { Text(.siloSyncManageRemoveScope) }
                    SyncAccountAccessSection(store: store, members: review.members)
                    if !review.keeping.isEmpty {
                        Section(.siloSyncManageOtherAccess) {
                            ForEach(review.keeping) { Text(verbatim: $0.displayLabel) }
                        }
                    }
                    Button(.siloSyncRemoveAccount, role: .destructive, action: confirm)
                        .disabled(store.busy)
                } else {
                    Text(.siloSyncReviewAgain)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(.siloSyncRemoveAccount)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } } }
        }
        .privacySensitive()
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
    }
}
#endif
