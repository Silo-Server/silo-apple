#if !os(tvOS)
import SwiftUI
#if os(iOS)
import VisionKit
#endif

struct SyncAccessEntry: Identifiable {
    let id: String
    let name: String
    let app: Bool
    let kind: String?
    let affected: [String]
    let scopes: Set<String>
    private let snapshot: Data

    var prompt: LocalizedStringResource {
        if app { return .siloSyncDisconnectPrompt }
        if kind == "tv" { return .siloSyncRemoveTVPrompt }
        return .siloSyncRemoveDevicePrompt
    }

    init(_ item: SyncJSON, accounts: [SyncAccount], app: Bool) throws {
        id = try item.syncString("id")
        name = item["name"] as? String ?? id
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
        return items.compactMap { try? SyncAccessEntry($0, accounts: accounts, app: true) }
    }
}

struct SyncDevicesSection: View {
    let store: SyncStore
    let base: String

    @State private var receiving = false
    @State private var scanning = false
    @State private var code = ""
    @State private var offer: SyncDeviceOffer?
    @State private var target: SyncAccessEntry?
    @State private var connected = false

    private var devices: [SyncAccessEntry] {
        store.devices.compactMap { try? SyncAccessEntry($0, accounts: store.accounts, app: false) }
    }

    private var pendingApps: [String] {
        guard let state = store.vault, let work = try? SyncPage.pending(state) else { return [] }
        return work.filter { $0["kind"] as? String == "app" }.map { row in
            ["account", "server", "name"].compactMap { row[$0] as? String }.joined(separator: " · ")
        }
    }

    var body: some View {
        #if os(iOS)
        SyncSharedTablet()
        #endif
        Section(.siloSyncDevices) {
            if store.canReceiveDevice {
                Button(.siloSyncReceiveDevice, systemImage: "qrcode") { receiving = true }
            }
            if store.enabled || !store.accounts.isEmpty {
                DisclosureGroup(.siloSyncAddDevice) {
                    #if os(iOS)
                    if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                        Button(.siloSyncScan, systemImage: "qrcode.viewfinder") { scanning = true }
                    }
                    #endif
                    SecureField(AppLanguage.string(.siloSyncDeviceLink), text: $code)
                        .autocorrectionDisabled()
                    Button(.siloSyncAddDevice) { request(code) }.disabled(code.isEmpty)
                }
            }
            if connected { Label(.siloSyncDeviceAdded, systemImage: "checkmark.circle") }
            ForEach(devices) { entry in
                if entry.id == store.vault?.id {
                    Label { Text(verbatim: entry.name) } icon: { Image(systemName: "checkmark.circle") }
                } else {
                    removalRow(entry)
                }
            }
            ForEach(store.pendingTVRemovals) { tv in
                VStack(alignment: .leading) {
                    Label(.siloSyncRemovalPending, systemImage: "tv")
                    Text(verbatim: tv.name).foregroundStyle(.secondary)
                    if store.legacyReviewNeeded(tv.id) { Text(.siloSyncManualCleanup) }
                    Button(.siloSyncUpdate) {
                        Task { await store.run {
                            try await store.refresh()
                            try await store.settleRemovedTVs()
                        } }
                    }
                }
            }
            ForEach(store.pendingDeviceAccounts) { account in
                VStack(alignment: .leading) {
                    Label(.siloSyncRemovalPending, systemImage: "clock")
                    Text(verbatim: account.displayLabel).foregroundStyle(.secondary)
                    Button(.siloSyncUpdate) {
                        Task { await store.run {
                            try await store.refresh()
                            try await store.settleRemovedDevices()
                        } }
                    }
                }
            }
        }
        .sheet(isPresented: $receiving) {
            SyncDeviceReceiver(store: store, base: base)
        }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                SyncScanner { scanned in
                    scanning = false
                    request(scanned)
                }
                .navigationTitle(.siloSyncAddDevice)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { scanning = false } } }
            }
        }
        #endif
        .confirmationDialog(.siloSyncAddDevice, isPresented: Binding(
            get: { offer != nil }, set: { if !$0 { offer = nil } }),
            titleVisibility: .visible, presenting: offer) { transfer in
            Button(.siloSyncAddDevice) {
                Task { await store.run {
                    try await transfer.send(from: store)
                    connected = true
                } }
            }
            Button(.commonCancel, role: .cancel) {
                Task { try? await transfer.relay.send("cancel", ["reason": "declined"]) }
            }
        } message: { transfer in
            Text(verbatim: transfer.peer.name)
            Text(.siloSyncTransferPrompt)
        }
        .confirmationDialog(target?.app == true ? .siloSyncDisconnectApp : .siloSyncRemoveDevice,
            isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
            titleVisibility: .visible, presenting: target) { entry in
            Button(entry.app ? .siloSyncDisconnectApp : .siloSyncRemoveDevice, role: .destructive) { remove(entry) }
            Button(.commonCancel, role: .cancel) {}
        } message: { entry in
            Text(verbatim: ([entry.name] + entry.affected).joined(separator: "\n"))
            Text(entry.prompt)
        }
        let apps = store.connectedApps
        let pending = pendingApps
        if !apps.isEmpty || !pending.isEmpty {
            Section(.siloSyncConnectedApps) {
                ForEach(apps) { entry in removalRow(entry) }
                ForEach(pending.indices, id: \.self) { index in
                    VStack(alignment: .leading) {
                        Label(.siloSyncRemovalPending, systemImage: "clock")
                        Text(verbatim: pending[index]).foregroundStyle(.secondary)
                        Button(.siloSyncUpdate) { Task { await store.run { try await store.reconcile() } } }
                    }
                }
            }
        }
    }

    private func removalRow(_ entry: SyncAccessEntry) -> some View {
        DisclosureGroup {
            Text(verbatim: entry.id).font(.caption.monospaced()).foregroundStyle(.secondary)
            Button(entry.app ? .siloSyncDisconnectApp : .siloSyncRemoveDevice, role: .destructive) {
                target = entry
            }
        } label: {
            VStack(alignment: .leading) {
                Text(verbatim: entry.name)
                if entry.app {
                    Text(.siloSyncThirdParty).foregroundStyle(.secondary)
                    ForEach(entry.affected, id: \.self) { label in
                        Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func request(_ value: String) {
        code = ""
        connected = false
        Task { await store.run {
            offer = try await SyncDeviceOffer.connect(value.trimmingCharacters(in: .whitespacesAndNewlines))
        } }
    }

    private func remove(_ entry: SyncAccessEntry) {
        Task { await store.run {
            if entry.app {
                try await store.refreshIfAvailable()
                try await store.edit(revoking: true, offline: true) { list, _ in
                    try entry.disconnect(in: &list, now: SyncPlatform.now)
                    return [:]
                }
                if store.hasUnpublishedChanges { return }
            } else {
                if entry.kind == "tv" {
                    try await store.removeTV(entry)
                    return
                }
                try await store.refresh()
                try await store.rekey(removing: entry)
            }
            try await store.settleRemovedDevices()
        } }
    }
}

private struct SyncDeviceReceiver: View {
    let store: SyncStore
    let base: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var code: String?
    @State private var finished = false
    @State private var failures = [String: SyncFailure]()
    @State private var running: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 24) {
            if finished {
                Label(.siloSyncDeviceAdded, systemImage: "checkmark.circle")
                if !failures.isEmpty {
                    ForEach(store.accounts) { account in
                        if let failure = failures[account.id] {
                            VStack(alignment: .leading) {
                                Text(verbatim: account.displayLabel)
                                Text(SyncSettings.error(failure)).foregroundStyle(.secondary)
                                Button(.siloSyncConnect) {
                                    Task { await store.run {
                                        failures[account.id] = try await store.introduce(account)
                                    } }
                                }
                                .disabled(store.busy)
                            }
                        }
                    }
                }
                Button(.commonDone) { dismiss() }
            } else {
                Text(.siloSyncReceivePrompt)
                if let code {
                    QRCodeView(content: code, size: 236).padding(12).background(.white).privacySensitive()
                } else { ProgressView() }
                Button(.commonCancel, role: .cancel) { cancel() }
            }
        }
        .padding(28)
        .syncScrollIfNeeded()
        .onAppear { running = Task { await receive() } }
        .onDisappear { running?.cancel() }
        .onChange(of: phase) { _, phase in if phase == .background { cancel() } }
    }

    private func cancel() {
        running?.cancel()
        code = nil
        dismiss()
    }

    private func receive() async {
        await store.run {
            let relay = try SyncRelay()
            do {
                code = try await relay.start()
                failures = try await store.receiveDevice(on: relay, base: base) { code = nil }
                finished = true
            } catch {
                code = nil
                let reason = Task.isCancelled ? "cancelled" : "protocol_error"
                Task { try? await relay.send("cancel", ["reason": reason]) }
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }
        if !finished { dismiss() }
    }
}
#endif
