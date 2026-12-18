#if !os(tvOS)
import SwiftUI

struct SyncAccessEntry: Identifiable {
    let id: String
    let name: String
    let app: Bool
    let kind: String?
    let affected: [String]
    let scopes: Set<String>
    let serverCount: Int
    let addedAt: Date?

    func includes(_ account: SyncAccount) -> Bool { scopes.contains(account.id + "/" + account.join) }

    var icon: String {
        if app { return "app.badge" }
        return switch kind {
        case "tv": "tv"
        case "computer": "desktopcomputer"
        case "tablet": "ipad"
        default: "iphone"
        }
    }
    private let snapshot: Data

    var prompt: LocalizedStringResource {
        if app { return .siloSyncDisconnectPrompt }
        if kind == "tv" { return .siloSyncRemoveTVPrompt }
        return .siloSyncRemoveDevicePrompt
    }

    init(_ item: SyncJSON, accounts: [SyncAccount], app: Bool) throws {
        id = try item.syncString("id")
        let suppliedName = SyncDevicePeer.display(item["name"] as? String ?? "")
        name = suppliedName.isEmpty ? id : suppliedName
        addedAt = (item["added_at"] as? String).flatMap {
            SyncDeviceWork.formatter.date(from: $0) ?? ISO8601DateFormatter().date(from: $0)
        }
        kind = item["kind"] as? String
        self.app = app
        snapshot = try item.syncData
        let servers = item["servers"] as? [String] ?? []
        let owner = item["account_id"] as? String
        let refs = item["tv_bindings"] as? [SyncJSON] ?? []
        let tv = item["kind"] as? String == "tv"
        let included = accounts.filter { account in
            if app { return servers.contains(account.server) && (owner == nil || owner == account.account) }
            if !tv { return true }
            return refs.contains { ref in
                ref["server_id"] as? String == account.server && ref["account_id"] as? String == account.account
                    && ref["join_id"] as? String == account.join
            }
        }
        serverCount = Set(included.map(\.server)).count
        affected = included.map(\.displayLabel)
        scopes = Set(included.map { $0.id + "/" + $0.join })
    }

    func confirmedDevice(in list: SyncJSON) throws -> SyncJSON {
        guard !app, let row = try list.syncObjects("devices").first(where: { $0["id"] as? String == id }),
              try row.syncData == snapshot,
              try Self(row, accounts: SyncAccount.all(list.syncObjects("servers")), app: false).scopes == scopes
        else { throw SyncFailure.changed }
        return row
    }

    func disconnect(in list: inout SyncJSON, now: String) throws {
        var apps = try list.syncObjects("apps")
        guard app, let index = apps.firstIndex(where: { $0["id"] as? String == id }),
              var removed = list["removed"] as? SyncJSON else { throw SyncFailure.changed }
        let entry = apps.remove(at: index)
        let accounts = try SyncAccount.all(list.syncObjects("servers"))
        guard try entry.syncData == snapshot, try Self(entry, accounts: accounts, app: true).scopes == scopes else { throw SyncFailure.changed }
        var records = try removed.syncObjects("apps")
        guard !records.contains(where: { $0["id"] as? String == id }) else { throw SyncFailure.changed }
        let removedAt = max(now, entry["added_at"] as? String ?? now)
        var revocations = [[String: String]]()
        for server in entry["servers"] as? [String] ?? [] {
            let owners = (entry["account_id"] as? String).map { [$0] }
                ?? accounts.filter { $0.server == server }.map(\.account)
            for owner in owners {
                revocations.append(["id": id, "server_id": server, "account_id": owner, "issued_at": removedAt])
            }
        }
        records.append(["id": id, "at": removedAt, "revocations": revocations])
        removed["apps"] = records
        list["removed"] = removed
        list["apps"] = apps
    }
}

extension SyncStore {
    var connectedApps: [SyncAccessEntry] {
        let items = (try? vault?.list.syncObjects("apps")) ?? []
        let members = accounts
        return items.compactMap { try? SyncAccessEntry($0, accounts: members, app: true) }
    }
}

extension SyncStore {
    var deviceAccess: [SyncAccessEntry] {
        let members = accounts
        return devices.compactMap { try? SyncAccessEntry($0, accounts: members, app: false) }
    }

    func removeAccess(_ entry: SyncAccessEntry, lost: Bool = false) async throws {
        if entry.app {
            try await refreshIfAvailable()
            try await edit(revoking: true, offline: true) { list, _ in
                try entry.disconnect(in: &list, now: SyncPlatform.now)
                return [:]
            }
            if hasUnpublishedChanges { return }
        } else if entry.kind == "tv" {
            try await removeTV(entry)
            return
        } else {
            try await refresh()
            if lost, var state = vault, let remote = state.remote {
                _ = try entry.confirmedDevice(in: state.list)
                guard entry.id != state.id else { throw SyncFailure.changed }
                // Save the review before the request. A dropped reply may still have
                // removed the device. Reveal it only after that removal is confirmed.
                var reviews = state.lostDeviceReviews ?? [:]
                reviews[entry.id] = SyncLostDeviceReview(record: remote.record, device: entry.id,
                    passkeys: Set(registeredPasskeys.map(\.id)), kit: recoveryID)
                state.lostDeviceReviews = reviews
                try save(state)
            }
            try await rekey(removing: entry)
        }
        try await settleRemovedDevices()
    }
}

extension SyncPairIntent: Identifiable {
    var id: Self { self }
}

struct SyncDevicesSection: View {
    let store: SyncStore
    let receive: () -> Void
    let protect: () -> Void
    @State private var adding: SyncPairIntent?

    var body: some View {
        let devices = store.deviceAccess
        let personal = devices.filter { $0.kind != "tv" }
        let tvs = devices.filter { $0.kind == "tv" }
        let canAdd = store.enabled || !store.accounts.isEmpty
        #if os(iOS)
        SyncSharedTablet()
        #endif
        Section {
            if store.canReceiveDevice {
                Button(.siloSyncReceiveDevice, systemImage: "qrcode", action: receive)
            }
            if canAdd {
                Label(.siloSyncManageThisDevice(DeviceNoun.current), systemImage: "checkmark.circle")
                ForEach(personal.filter { $0.id != store.vault?.id }) { entry in
                    SyncAccessRow(store: store, entry: entry, protect: protect)
                }
                Button(.siloSyncAddDevice, systemImage: "plus") { adding = .device }
            }
        } header: {
            if canAdd { Text(.siloSyncDevices) }
        } footer: {
            if canAdd { Text(.siloSyncPersonalAccess) }
        }
        .sheet(item: $adding) { intent in
            SyncPairingView(store: store, code: "", expected: intent)
        }
        Section(.siloSyncManageTvs) {
            ForEach(tvs) { entry in SyncAccessRow(store: store, entry: entry, protect: protect) }
            #if os(iOS)
            Button(.siloSyncPairTV, systemImage: "tv") { adding = .tv }
            #endif
        }
    }
}

struct SyncConnectedAppsSection: View {
    let store: SyncStore

    var body: some View {
        let apps = store.connectedApps
        if !apps.isEmpty {
            Section(.siloSyncConnectedApps) {
                ForEach(apps) { entry in SyncAccessRow(store: store, entry: entry, protect: {}) }
            }
        }
    }
}

private struct SyncAccessRow: View {
    let store: SyncStore
    let entry: SyncAccessEntry
    let protect: () -> Void
    @State private var confirmation: SyncAccessEntry?
    @State private var lost = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.locale) private var locale

    private var removeTitle: LocalizedStringResource {
        if entry.app { return .siloSyncDisconnectApp }
        return entry.kind == "tv" ? .siloSyncManageRemoveTV : .siloSyncRemoveDevice
    }

    var body: some View {
        DisclosureGroup {
            if let added = entry.addedAt {
                Text(.siloSyncManageAdded(added.formatted(date: .abbreviated, time: .omitted)))
            }
            ForEach(entry.affected.indices, id: \.self) { index in
                Text(verbatim: entry.affected[index])
            }
            if entry.kind == "tv", !entry.app { television }
            if entry.app { Text(.siloSyncThirdParty).foregroundStyle(.secondary) }
            Text(verbatim: entry.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            Button(removeTitle, role: .destructive) { lost = false; confirmation = entry }
            if !entry.app, entry.kind != "tv", store.enabled {
                Button(.siloSyncManageLost) { lost = true; confirmation = entry }
            }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.name)
                    if entry.kind == "tv", !entry.app {
                        Text(.siloSyncManageServerCount(entry.serverCount)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } icon: { Image(systemName: entry.icon) }
        }
        .confirmationDialog(removeTitle, isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { reviewed in
            Button(removeTitle, role: .destructive) { remove(reviewed, lost: lost) }
            Button(.commonCancel, role: .cancel) {}
        } message: { reviewed in
            Text(verbatim: ([reviewed.name] + reviewed.affected).joined(separator: "\n"))
            Text(lost ? LocalizedStringResource.siloSyncManageLostWarning : reviewed.prompt)
        }
    }

    @ViewBuilder private var television: some View {
        let members = store.verifiedAccounts
        let pending = members.filter { account in
            (store.vault?.tvOffers ?? [:]).values.contains { offer in
                offer.tv == entry.id && offer.server == account.server && offer.account == account.account &&
                offer.expiry > Date() && (try? offer.body.syncObject.syncString("joinId")) == account.join
            }
        }
        if !pending.isEmpty {
            Text(.siloSyncManageInvitations).font(.subheadline.bold())
            ForEach(pending) { Text(verbatim: $0.displayLabel) }
        }
        Text(.siloSyncManageTvScope).font(.footnote).foregroundStyle(.secondary)
        #if os(iOS)
        if let tv = store.pairedTVs.first(where: { $0.id == entry.id }) {
            let eligible = members.filter { member in
                !entry.includes(member) && !pending.contains { $0.id == member.id }
            }
            if !eligible.isEmpty {
                DisclosureGroup(.siloSyncManageShareMore) {
                    ForEach(eligible) { member in
                        SyncTVInviteMenu(store: store, account: member, destination: tv)
                    }
                }
            }
        } else {
            Text(.siloSyncTvInvitationsUnavailable).foregroundStyle(.secondary)
        }
        #endif
    }

    private func remove(_ reviewed: SyncAccessEntry, lost: Bool) {
        Task {
            await store.run {
                try await SyncAuthPolicy.unlock(locale: locale)
                guard phase != .background else { throw CancellationError() }
                try await store.removeAccess(reviewed, lost: lost)
            }
            if lost, phase != .background, store.lostReview != nil { protect() }
        }
    }
}

/// This is local, encrypted review state. A selected method is retired only
/// through its normal manager, which checks the credential and record again.
struct SyncLostDeviceReview: Codable, Equatable {
    let record: Data
    let device: String
    let passkeys: Set<String>
    let kit: String?
    var exposed: Set<String>
    var replaceKit: Bool
    var secured = false

    init(record: Data, device: String, passkeys: Set<String>, kit: String?) {
        self.record = record
        self.device = device
        self.passkeys = passkeys
        self.kit = kit
        exposed = passkeys
        replaceKit = kit != nil
    }

    func needsPasskeyWork(active: Set<String>, verified: Set<String>, confirmedKit: Bool = false) -> Bool {
        guard !exposed.isEmpty else { return false }
        return !active.isDisjoint(with: exposed) || (!confirmedKit && active.isDisjoint(with: verified))
    }

    func needsKitWork(current: String?, pending: Bool) -> Bool {
        replaceKit && (pending || current == nil || current == kit)
    }
}

extension SyncStore {
    var lostReview: SyncLostDeviceReview? {
        guard let state = vault, let record = state.remote?.record, let reviews = state.lostDeviceReviews else { return nil }
        let active = Set(devices.map { $0.mergeText("id") })
        return reviews.values.filter { $0.record == record && !active.contains($0.device) }
            .min { $0.device < $1.device }
    }

    func updateLostReview(_ previous: SyncLostDeviceReview, _ updated: SyncLostDeviceReview?) throws {
        guard var state = vault, lostReview == previous else { throw SyncFailure.changed }
        state.lostDeviceReviews?[previous.device] = updated
        if state.lostDeviceReviews?.isEmpty == true { state.lostDeviceReviews = nil }
        try save(state)
    }
}

struct SyncLostDeviceSection: View {
    let store: SyncStore
    @State private var opensKeys = false
    @State private var opensKit = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let review = store.lostReview {
            let keys = store.registeredPasskeys
            let pendingKit = review.needsKitWork(current: store.recoveryID, pending: store.vault?.pendingRecovery != nil)
            let safeKit = store.vault.flatMap(SyncBackupReview.init)?.kitID != nil &&
                store.vault?.pendingRecovery == nil && !pendingKit
            let pendingKeys = review.needsPasskeyWork(active: Set(keys.map(\.id)),
                verified: Set(keys.filter { $0.verified && !store.needsPasskeyApproval($0.id) }.map(\.id)),
                confirmedKit: safeKit)
            Section {
                if !review.secured {
                    Text(.siloSyncManageProtect)
                    ForEach(keys.filter { review.passkeys.contains($0.id) }) { key in
                        Toggle(isOn: Binding(get: { review.exposed.contains(key.id) }, set: { enabled in
                            var next = review
                            if enabled { next.exposed.insert(key.id) } else { next.exposed.remove(key.id) }
                            save(review, next)
                        })) { Text(verbatim: key.name) }
                    }
                    if review.kit != nil {
                        Toggle(isOn: Binding(get: { review.replaceKit }, set: { enabled in
                            var next = review
                            next.replaceKit = enabled
                            save(review, next)
                        })) { Text(.siloSyncRecoveryKit) }
                    }
                    Button(review.exposed.isEmpty && !review.replaceKit ? .siloSyncManageNoExposure : .siloSyncManageProtected) {
                        var next = review
                        next.secured = true
                        save(review, next)
                    }
                } else if pendingKeys || pendingKit {
                    Text(.siloSyncManageReplaceMethods)
                    if pendingKeys {
                        ForEach(keys.filter { review.exposed.contains($0.id) }) { key in
                            Text(verbatim: key.name).foregroundStyle(.secondary)
                        }
                        Button(.siloSyncManagePasskeys) { opensKeys = true }
                    }
                    if pendingKit { Button(.siloSyncNewRecovery) { opensKit = true } }
                } else if !store.pendingPasskeyRemovals.isEmpty {
                    Text(.siloSyncPasskeyRemovalFailed).foregroundStyle(.orange)
                    ForEach(store.pendingPasskeyRemovals) { Text(verbatim: $0.displayLabel) }
                } else {
                    if !review.exposed.isEmpty || review.replaceKit {
                        Label(.siloSyncManageReplaceDone, systemImage: "checkmark.circle")
                    }
                    Button(.commonDone) {
                        if save(review, nil) { dismiss() }
                    }
                }
            }
            .sheet(isPresented: $opensKeys) { SyncPasskeyManager(store: store) }
            .sheet(isPresented: $opensKit) { SyncKitManager(store: store) }
        }
    }

    @discardableResult private func save(_ before: SyncLostDeviceReview, _ after: SyncLostDeviceReview?) -> Bool {
        do { try store.updateLostReview(before, after); return true }
        catch { store.failure = error as? SyncFailure ?? .storage; return false }
    }
}

struct SyncDeviceReceiver: View {
    let completed: () -> Void
    let store: SyncStore
    let base: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var code: String?
    @State private var finished = false
    @State private var running: Task<Void, Never>?
    @State private var prompt = SyncImportPrompt()

    var body: some View {
        VStack {
            if let review = prompt.review {
                Form { SyncImportReviewSection(review: review, prompt: prompt) }
                    .formStyle(.grouped)
                    .privacySensitive()
            } else {
                VStack(spacing: 24) {
                    if !finished {
                        Text(.siloSyncReceivePrompt)
                        if let code {
                            QRCodeView(content: code, size: 236).padding(12).background(.white).privacySensitive()
                        } else { ProgressView() }
                        Button(.commonCancel, role: .cancel) { cancel() }
                    }
                }
                .padding(28)
                .syncScrollIfNeeded()
            }
        }
        .onAppear { running = Task { await SyncImportPrompt.$current.withValue(prompt) { await receive() } } }
        .onDisappear { running?.cancel(); prompt.resolve(false) }
        .onChange(of: phase) { _, phase in if phase == .background { cancel() } }
    }

    private func cancel() {
        running?.cancel()
        prompt.resolve(false)
        code = nil
        dismiss()
    }

    private func receive() async {
        await store.runWhenIdle {
            guard store.canReceiveDevice else { throw SyncFailure.changed }
            let relay = try SyncRelay()
            do {
                code = try await relay.start()
                _ = try await store.receiveDevice(on: relay, base: base, deferIntroductions: true) { code = nil }
                finished = true
            } catch {
                code = nil
                let reason = Task.isCancelled ? "cancelled" : "protocol_error"
                Task { try? await relay.send("cancel", ["reason": reason]) }
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }
        if finished { completed() }
        dismiss()
    }
}
#endif
