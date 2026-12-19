#if !os(tvOS)
import SwiftUI

struct SyncExitReview {
    let account: SyncAccount
    let canAddPassword: Bool
    let needsPIN: Bool
    let session: UUID
    var needsPINForPassword = false
}

extension SyncStore {
    // A confirmed logout can still owe its receipt to this record.
    // Finish it before either deleting the record or leaving it locally.
    var canTurnOffSync: Bool {
        enabled && !hasRetryableSyncWork && pendingAppRemovals.isEmpty && vault?.pendingRecovery == nil
    }

    // A different personal device can finish the server work if this
    // installation has no session. Deleting the whole record ends that route.
    var canDeleteSync: Bool {
        canTurnOffSync && vault?.passkeyRetirements?.isEmpty != false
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
            $0.isSignedIn && $0.tvOwner == nil && $0.serverUserId == account.account && account.contains($0.origin)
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
        return SyncExitReview(account: account, canAddPassword: add && newPassword == nil, needsPIN: false,
                              session: epoch, needsPINForPassword: !pin.isEmpty)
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
              expectedVersion: Int? = nil) async throws {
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
                      $0.isSignedIn && $0.tvOwner == nil && account.contains($0.origin) &&
                          $0.serverUserId == account.account && $0.epoch == checked.session
                  }) else { throw SyncFailure.changed }
            _ = try await removalSession(account)
        }
        try await refresh(force: true)
        guard vault?.listBytes == snapshot.listBytes else { throw SyncFailure.changed }
        try await delete(stop: true, keepKeys: keepKeys, expectedVersion: version)
    }
}

/// Only devices holding the encrypted record can be used for personal
/// recovery. A paired TV or an orphaned token cannot take its place.
struct SyncExitAccess: Equatable {
    private let record: Data?
    private let service: String?
    private let revision: Data?
    private let version: Int?
    private let passkey: Bool
    private let kit: Bool
    let hasOtherDevice: Bool
    var canRecover: Bool { passkey || kit || hasOtherDevice }

    @MainActor init(store: SyncStore) {
        record = store.vault?.remote?.record
        service = store.vault?.remote?.store
        revision = store.vault?.listBytes.syncHash
        version = store.vault?.remote?.version
        passkey = store.registeredPasskeys.contains(where: \.verified)
        kit = store.recoveryID.map { store.vault?.skippedOpeners?.contains("recovery/" + $0) != true } == true &&
            store.vault?.pendingRecovery == nil
        hasOtherDevice = store.devices.contains { device in
            let id = device.mergeText("id")
            guard !id.isEmpty, id != store.vault?.id, ["phone", "tablet", "computer"].contains(device.mergeText("kind")),
                  (try? device.syncBytes("token_hash", 32)) != nil,
                  let key = try? device.syncBytes("wrap_key") else { return false }
            return (try? SyncKEMKey.validate(publicKey: key)) != nil
        }
    }

    @MainActor func message(locale: Locale) -> LocalizedStringResource {
        var ways = [String]()
        if passkey { ways.append(AppLanguage.string(.siloSyncManagePasskey, locale: locale)) }
        if kit { ways.append(AppLanguage.string(.siloSyncManageKit, locale: locale)) }
        if hasOtherDevice { ways.append(AppLanguage.string(.siloSyncManageOtherDevice, locale: locale)) }
        guard !ways.isEmpty else { return .siloSyncManageNoBackup }
        return .siloSyncManageReturn(ways.formatted(.list(type: .or).locale(locale)))
    }
}

struct SyncDeleteReview: Identifiable, Equatable {
    let id: Data
    let version: Int
    private let service: String
    private let device: String
    private let revision: Data

    @MainActor init?(store: SyncStore) {
        guard let state = store.vault, let remote = state.remote, state.uncertainDelete == nil,
              state.pendingRecovery == nil, store.canDeleteSync else { return nil }
        id = remote.record
        version = remote.version
        service = remote.store
        device = state.id
        revision = state.listBytes.syncHash
    }
}

struct SyncDeleteView: View {
    let store: SyncStore
    let review: SyncDeleteReview
    @State private var approvalPIN = SyncPasskeyPINPrompt()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @State private var confirmed = false

    var body: some View {
        NavigationStack {
            Form {
                if store.vault?.uncertainDelete != nil {
                    Text(.siloSyncDeleteUncertain).foregroundStyle(.orange)
                } else if review != SyncDeleteReview(store: store) {
                    Text(.siloSyncReviewAgain)
                } else {
                    Text(.siloSyncManageDeleteScope)
                    Section(.accountsTitle) {
                        ForEach(store.accounts) { account in
                            VStack(alignment: .leading) {
                                Text(verbatim: account.displayLabel)
                                Text(verbatim: account.address).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section {
                        Toggle(isOn: $confirmed) { Text(.siloSyncManageDeleteAccess) }
                        Button(.siloSyncDeleteConfirm, role: .destructive) { delete() }
                            .disabled(!confirmed)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(store.busy)
            .privacySensitive()
            .navigationTitle(.siloSyncDelete)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel) { dismiss() }.disabled(store.busy)
                }
            }
        }
        .interactiveDismissDisabled(store.busy)
        .syncPasskeyPINPrompt(approvalPIN)
        .onChange(of: phase) { _, phase in
            if phase == .background { confirmed = false; dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
    }

    private func delete() {
        Task {
            await store.run {
                guard confirmed else { throw CancellationError() }
                try await SyncAuthPolicy.unlock(locale: locale)
                guard confirmed, phase != .background else { throw CancellationError() }
                try await store.refresh(force: true)
                guard confirmed, phase != .background, review == SyncDeleteReview(store: store) else { throw SyncFailure.changed }
                try await approvalPIN.perform { try await store.delete(expectedVersion: review.version) }
            }
            if !store.enabled || store.failure != nil { dismiss() }
        }
    }
}

struct SyncExitView: View {
    let store: SyncStore
    @State private var approvalPIN = SyncPasskeyPINPrompt()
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
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale
    @State private var review: SyncDeleteReview?

    var body: some View {
        NavigationStack {
            Form {
                Text(.siloSyncStopWarning)
                ForEach(store.accounts) { account in
                    Section {
                        Text(verbatim: account.address).font(.caption).foregroundStyle(.secondary)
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
                                    if status.needsPINForPassword {
                                        SecureField(AppLanguage.string(.siloSyncProfileMainPIN), text: Binding(
                                            get: { pins[account.id] ?? "" }, set: { pins[account.id] = $0 }))
                                    }
                                    SecureField(AppLanguage.string(.siloSyncAddPassword), text: Binding(get: { passwords[account.id] ?? "" }, set: { passwords[account.id] = $0 }))
                                    Button(.siloSyncAddPassword) { Task { await check(account, addPassword: true) } }
                                        .disabled(passwords[account.id, default: ""].isEmpty ||
                                            (status.needsPINForPassword && !SyncProfiles.validPIN(pins[account.id] ?? "")))
                                }
                                Toggle(isOn: Binding(get: { confirmed.contains(account.id) }, set: { selected in
                                    if selected { confirmed.insert(account.id) } else { confirmed.remove(account.id) }
                                })) { Text(.siloSyncConfirmAccess) }
                            }
                        } else { ProgressView() }
                    } header: { Text(verbatim: account.displayLabel) }
                }
                Toggle(isOn: $keepKeys) { Text(.siloSyncKeepKeys) }
                if review != SyncDeleteReview(store: store) { Text(.siloSyncReviewAgain).foregroundStyle(.red) }
                if error { Text(.siloSyncError).foregroundStyle(.red) }
                Button(.siloSyncStop, role: .destructive) { stopping = true }
                    .disabled(review == nil || review != SyncDeleteReview(store: store) || !failed.isEmpty || confirmed != Set(store.accounts.map(\.id)))
            }
            .formStyle(.grouped)
            .disabled(verifying || store.busy)
            .navigationTitle(.siloSyncStop)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonCancel) { dismiss() }.disabled(store.busy)
                }
            }
            .confirmationDialog(.siloSyncStop, isPresented: $stopping, titleVisibility: .visible) {
                Button(.siloSyncDeleteConfirm, role: .destructive) {
                    Task {
                        guard let review else { return }
                        await store.run {
                            try await SyncAuthPolicy.unlock(locale: locale)
                            guard phase != .background, review == self.review,
                                  review == SyncDeleteReview(store: store) else { throw SyncFailure.changed }
                            try await approvalPIN.perform {
                                try await store.stop(reviews: reviews, confirmed: confirmed, keepKeys: keepKeys,
                                                     expectedVersion: review.version)
                            }
                        }
                        if !store.enabled || store.vault?.uncertainDelete != nil { dismiss() }
                        else { error = store.failure != nil }
                    }
                }
                Button(.commonCancel, role: .cancel) {}
            } message: { Text(.siloSyncStopWarning) }
        }
        .interactiveDismissDisabled(store.busy)
        .syncPasskeyPINPrompt(approvalPIN)
        .privacySensitive()
        .onChange(of: phase) { _, phase in
            if phase == .background {
                pins.removeAll()
                passwords.removeAll()
                review = nil
                confirmed.removeAll()
                dismiss()
            }
        }
        .task {
            review = SyncDeleteReview(store: store)
            for account in store.accounts {
                if Task.isCancelled { return }
                await check(account)
            }
        }
    }

    private func check(_ account: SyncAccount, addPassword: Bool = false) async {
        let id = account.id
        verifying = true
        defer { verifying = false; pins[id] = nil; passwords[id] = nil }
        confirmed.remove(id)
        failed.remove(id)
        do {
            let result = try await store.reviewExit(account, pin: pins[id] ?? "", newPassword: addPassword ? passwords[id] : nil)
            reviews[id] = result
        } catch {
            failed.insert(id)
        }
    }
}
#endif
