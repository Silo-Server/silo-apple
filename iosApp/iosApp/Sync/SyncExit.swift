#if !os(tvOS)
import SwiftUI

struct SyncExitReview {
    let account: SyncAccount
    let canAddPassword: Bool
    let needsPIN: Bool
    let session: UUID
}

extension SyncStore {
    // A confirmed logout can still owe its receipt to this record.
    // Finish it before either deleting the record or leaving it locally.
    var canTurnOffSync: Bool {
        guard let state = vault, state.remote != nil, !hasUnpublishedChanges else { return false }
        return state.departures?.values.allSatisfy {
            $0.manual == true && $0.access == nil && $0.confirmedAt == nil
        } != false
    }

    func turnOffHere() throws {
        guard canTurnOffSync, var state = vault, let remote = state.remote else { throw SyncFailure.changed }
        var list = try state.list
        var own = try list.syncObjects("devices").filter { $0["id"] as? String == state.id }
        if !own.isEmpty {
            own[0]["token_hash"] = nil
            own[0]["wrap_key"] = nil
        }
        list["devices"] = own
        list["openers"] = [SyncJSON]()
        list["apps"] = [SyncJSON]()
        list["wrap_secret"] = try Data.syncRandom().syncEncoded
        state.skippedOpeners = nil
        state.tvOffers = nil
        state.tvPendingReaders = nil
        state.tvReservations = nil
        state.tvSealedEntries = nil
        state.tvNotes = nil
        state.publication = nil
        state.uncertainDelete = nil
        state.pendingRecovery = nil
        state.restoration = nil
        state.pendingApprovalKeys = nil
        try state.adopt(list, remote: nil)
        try save(state)
        if usesKeychain { SyncPlatformTransfer.forget(remote) }
        recoveryCode = nil
    }

    /// Password capability has no has_password flag. Ask for an explicit
    /// alternate sign-in confirmation for every account, including providers.
    func reviewExit(_ account: SyncAccount, pin: String = "", newPassword: String? = nil) async throws -> SyncExitReview {
        let (server, session) = try await removalSession(account)
        guard let local = try AccountStore.shared.accounts().first(where: {
            $0.isSignedIn && $0.serverUserId == account.account && account.contains($0.origin)
        }), let epoch = local.epoch, let access = local.accessToken,
              session["Authorization"] == "Bearer " + access else { throw SyncFailure.identity }

        guard let headers = try await mainProfileHeaders(server: server, session: session, pin: pin) else {
            return SyncExitReview(account: account, canAddPassword: false, needsPIN: true, session: epoch)
        }
        let capability = try await server.request("GET", "/api/v2/account/password/capability", headers: headers)
        let add = capability["add_password"] as? Bool == true
        if let newPassword {
            guard add, !newPassword.isEmpty else { throw SyncFailure.changed }
            try await server.request("POST", "/api/v2/account/password/add", headers: headers, body: ["new_password": newPassword])
        }
        return SyncExitReview(account: account, canAddPassword: add && newPassword == nil, needsPIN: false, session: epoch)
    }

    func mainProfileHeaders(server: SyncTransport,
                            session: [String: String], pin: String) async throws -> [String: String]? {
        guard let authorization = session["Authorization"] else { throw SyncFailure.identity }
        var headers = session
        let rows = try await server.request("GET", "/api/v2/profiles", headers: ["Authorization": authorization])
        let profiles = try rows.syncObjects("items")
        guard let primary = profiles.first(where: { $0["is_primary"] as? Bool == true }) else { throw SyncFailure.changed }
        let profileID = try primary.syncString("id")
        if headers["X-Profile-Id"] != profileID { headers["X-Profile-Token"] = nil }
        headers["X-Profile-Id"] = profileID
        if primary["has_pin"] as? Bool == true, headers["X-Profile-Token"] == nil || !pin.isEmpty {
            guard !pin.isEmpty else {
                return nil
            }
            headers["X-Profile-Token"] = try await SyncProfilesAPI.verify(
                profileID, pin: pin, transport: server, headers: ["Authorization": authorization])
        }
        return headers
    }

    func stop(reviews: [String: SyncExitReview], confirmed: Set<String>, keepKeys: Bool,
              expectedVersion: Int? = nil, pins: [String: String] = [:]) async throws {
        guard let version = expectedVersion ?? vault?.remote?.version else { throw SyncFailure.changed }
        try await refresh(force: true)
        guard let snapshot = vault, snapshot.remote?.version == version, !hasUnpublishedChanges else { throw SyncFailure.changed }
        let members = try SyncAccount.all(snapshot.list.syncObjects("servers"))
        guard confirmed == Set(members.map(\.id)) else { throw SyncFailure.changed }
        for account in members {
            guard let checked = reviews[account.id], !checked.needsPIN, checked.account.join == account.join,
                  checked.account.address == account.address, checked.account.created == account.created,
                  checked.account.person == account.person,
                  try AccountStore.shared.accounts().contains(where: {
                      account.contains($0.origin) && $0.serverUserId == account.account && $0.epoch == checked.session
                  }) else { throw SyncFailure.changed }
            _ = try await removalSession(account)
        }
        try await refresh(force: true)
        guard vault?.listBytes == snapshot.listBytes else { throw SyncFailure.changed }
        // The main profile PINs entered for this review also retire passkey approvals.
        try await delete(stop: true, keepKeys: keepKeys, expectedVersion: version, pins: pins)
    }
}

struct SyncExitView: View {
    let store: SyncStore
    @Environment(\.dismiss) private var dismiss
    @State private var reviews = [String: SyncExitReview]()
    @State private var confirmed = Set<String>()
    @State private var failed = Set<String>()
    @State private var passwords = [String: String]()
    @State private var pins = [String: String]()
    @State private var keepKeys = true
    @State private var stopping = false
    @State private var verifying = false
    @State private var error = false
    @State private var reviewedVersion: Int?

    var body: some View {
        NavigationStack {
            Form {
                Text(.siloSyncStopWarning)
                ForEach(store.accounts) { account in
                    Section {
                        if failed.contains(account.id) {
                            Label(.siloSyncProfileOffline, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.secondary)
                            Button(.commonTryAgain) { Task { await check(account) } }
                        } else if let status = reviews[account.id] {
                            if status.needsPIN {
                                SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: Binding(get: { pins[account.id] ?? "" }, set: { pins[account.id] = $0 }))
                                Button(.siloSyncUpdate) { Task { await check(account) } }
                            } else {
                                if status.canAddPassword {
                                    Text(.siloSyncPasswordNeeded)
                                    SecureField(AppLanguage.string(.siloSyncAddPassword), text: Binding(get: { passwords[account.id] ?? "" }, set: { passwords[account.id] = $0 }))
                                    Button(.siloSyncAddPassword) { Task { await check(account, addPassword: true) } }
                                        .disabled(passwords[account.id, default: ""].isEmpty)
                                }
                                Toggle(isOn: Binding(get: { confirmed.contains(account.id) }, set: { selected in
                                    if selected { confirmed.insert(account.id) } else { confirmed.remove(account.id) }
                                })) { Text(.siloSyncConfirmAccess) }
                            }
                        } else { ProgressView() }
                    } header: { Text(verbatim: account.displayLabel) }
                }
                Toggle(isOn: $keepKeys) { Text(.siloSyncKeepKeys) }
                if reviewedVersion != store.vault?.remote?.version { Text(.siloSyncReviewAgain).foregroundStyle(.red) }
                if error { Text(.siloSyncError).foregroundStyle(.red) }
                Button(.siloSyncStop, role: .destructive) { stopping = true }
                    .disabled(reviewedVersion == nil || reviewedVersion != store.vault?.remote?.version || !failed.isEmpty || confirmed != Set(store.accounts.map(\.id)))
            }
            .formStyle(.grouped)
            .disabled(verifying || store.busy)
            .navigationTitle(.siloSyncStop)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } } }
            .confirmationDialog(.siloSyncStop, isPresented: $stopping, titleVisibility: .visible) {
                Button(.siloSyncDeleteConfirm, role: .destructive) {
                    Task {
                        guard let version = reviewedVersion else { return }
                        await store.run {
                            try await store.stop(reviews: reviews, confirmed: confirmed, keepKeys: keepKeys, expectedVersion: version,
                                                 pins: pins.filter { !$0.value.isEmpty })
                        }
                        if !store.enabled { dismiss() } else { error = true }
                    }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { Text(.siloSyncStopWarning) }
        }
        .interactiveDismissDisabled(store.busy)
        .task {
            reviewedVersion = store.vault?.remote?.version
            for account in store.accounts {
                if Task.isCancelled { return }
                await check(account)
            }
        }
    }

    private func check(_ account: SyncAccount, addPassword: Bool = false) async {
        let id = account.id
        verifying = true
        defer { verifying = false }
        confirmed.remove(id)
        failed.remove(id)
        do {
            let result = try await store.reviewExit(account, pin: pins[id] ?? "", newPassword: addPassword ? passwords[id] : nil)
            reviews[id] = result
            if addPassword { passwords[id] = nil }
        } catch {
            failed.insert(id)
        }
    }
}
#endif
