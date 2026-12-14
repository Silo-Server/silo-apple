#if !os(tvOS)
import SwiftUI

/// Select each browser-facing field. No unknown list member, PIN, key,
/// token or user-supplied profile image is ever sent through this projection.
enum SyncPage {
    static func project(_ state: SyncVault) throws -> SyncJSON {
        let list = try state.list
        let servers = try list.syncObjects("servers").map { row -> SyncJSON in
            var item: SyncJSON = ["serverId": try row.syncString("server_id")]
            item["name"] = row["name"] as? String
            item["ownerLabel"] = row["owner_label"] as? String
            item["signIn"] = row["sign_in"] as? String
            item["addresses"] = try row.syncObjects("addresses").map { try $0.syncString("url") }
            item["accounts"] = try row.syncObjects("accounts").map { account -> SyncJSON in
                var result: SyncJSON = ["accountId": try account.syncString("account_id")]
                result["name"] = account["name"] as? String
                result["role"] = account["role"] as? String
                result["canGrant"] = account["role"] as? String == "user" && row["sign_in"] as? String == "key"
                    && account["person_key"] != nil && account["person_public_key"] != nil
                return result
            }
            return item
        }
        let devices = try list.syncObjects("devices").map { row -> SyncJSON in
            let id = try row.syncString("id")
            var item: SyncJSON = ["id": id, "current": state.id == id]
            item["name"] = row["name"] as? String
            item["kind"] = row["kind"] as? String
            item["addedAt"] = row["added_at"] as? String
            return item
        }
        let apps = try list.syncObjects("apps").map { row -> SyncJSON in
            var item: SyncJSON = ["id": try row.syncString("id"), "servers": row["servers"] as? [String] ?? []]
            item["name"] = row["name"] as? String
            item["accountId"] = row["account_id"] as? String
            item["addedAt"] = row["added_at"] as? String
            return item
        }
        guard let group = list["profiles"] as? SyncJSON else { throw SyncFailure.malformed }
        let profiles = try group.syncObjects("items").map { row -> SyncJSON in
            let id = try row.syncString("sync_id")
            var item: SyncJSON = ["syncId": id, "main": group["main"] as? String == id]
            item["name"] = row["name"] as? String
            if let picture = row["picture"] as? String, ProfileAvatarPresets.contains(reference: picture) { item["picture"] = picture }
            return item
        }
        return ["version": try list.syncNumber("version"), "servers": servers, "devices": devices,
                "apps": apps, "profiles": profiles]
    }

    @MainActor static func send(_ state: SyncVault, relay: SyncRelay) async throws {
        let data = try project(state).syncData
        let count = (data.count + 8191) / 8192
        guard count <= 32 else { throw SyncFailure.tooLarge }
        for i in 0..<count {
            let part = data.dropFirst(i * 8192).prefix(8192)
            try await relay.send("pageView", ["index": i, "count": count, "data": part.syncEncoded])
        }
    }

    static func selected(_ rows: [SyncJSON], options: [SyncGrantTarget]) throws -> [SyncGrantTarget] {
        let targets = try rows.map { row -> SyncGrantTarget in
            let server = try row.syncString("serverId")
            let account = row["accountId"] as? String
            guard (account == nil) == (row["addressesOnly"] as? Bool == true),
                  let target = options.first(where: { $0.server == server && $0.account == account })
            else { throw SyncFailure.identity }
            return target
        }
        guard !targets.isEmpty, Set(targets.map(\.id)).count == targets.count else { throw SyncFailure.malformed }
        return targets
    }
}

struct SyncPageLink: Identifiable {
    let id = UUID()
    let code: String
}

struct SyncPageSession: View {
    let store: SyncStore
    let code: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var relay: SyncRelay?
    @State private var connected = false
    @State private var error = false
    @State private var title = LocalizedStringResource.siloSyncTitle
    @State private var details = ""
    @State private var decision: CheckedContinuation<Bool, Never>?
    @State private var granting = false
    @State private var deleting = false

    var body: some View {
        NavigationStack {
            Form {
                if error {
                    Text(.siloSyncError)
                } else if decision != nil {
                    if granting {
                        Label(.siloSyncThirdParty, systemImage: "app.badge")
                        Text(.siloSyncAppWarning)
                    }
                    Text(title).font(.headline)
                    Text(verbatim: details)
                    if deleting { Text(.siloSyncDeletePrompt) }
                    Button(title, role: granting ? nil : .destructive) { answer(true) }
                    Button(.commonCancel, role: .cancel) { answer(false) }
                } else if connected {
                    Label(.siloSyncReady, systemImage: "safari")
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(.siloSyncTitle)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonDone) { dismiss() } } }
        }
        .task { await run() }
        .onChange(of: phase) { _, phase in if phase == .background { dismiss() } }
        .onDisappear {
            answer(false)
            if let relay { Task { try? await relay.send("cancel") } }
        }
    }

    private func answer(_ value: Bool) {
        let callback = decision
        decision = nil
        callback?.resume(returning: value)
    }

    private func run() async {
        guard !store.busy else { error = true; return }
        store.busy = true
        defer { store.busy = false }
        do {
            let channel = try SyncRelay(scanned: code)
            relay = channel
            _ = try await channel.select("page")
            try await store.refresh()
            connected = true
            var seen = Set<String>()
            while !Task.isCancelled {
                guard let state = store.vault else { throw SyncFailure.storage }
                try await SyncPage.send(state, relay: channel)
                let frame = try await channel.next()
                let type = try frame.syncString("type")
                if type == "cancel" { dismiss(); return }
                let id = try frame.syncString("id")
                guard id.utf8.count <= 64, seen.insert(id).inserted else { throw SyncFailure.changed }
                var status = "failed"
                var grants: [SyncJSON]?
                do {
                    guard store.vault?.listBytes == state.listBytes else { throw SyncFailure.changed }
                    granting = type == "grantRequest"
                    deleting = false
                    var targets = [SyncGrantTarget]()
                    let change = frame["change"] as? SyncJSON ?? [:]
                    if granting {
                        let request = try SyncGrantRequest(frame: frame)
                        targets = try SyncPage.selected(frame.syncObjects("accounts"), options: SyncGrantTarget.choices(store.servers))
                        title = .siloSyncAllowApp
                        details = ([request.name] + targets.map {
                            [$0.name, $0.username ?? AppLanguage.string(.siloSyncShareAddresses)] + $0.addresses
                        }.flatMap { $0 }).joined(separator: "\n")
                    } else {
                        guard type == "pageChange" else { throw SyncFailure.malformed }
                        (title, details) = try store.describePageChange(change)
                        deleting = change["kind"] as? String == "deleteSavedCopy"
                    }
                    let allowed = await withCheckedContinuation { decision = $0 }
                    try Task.checkCancellation()
                    if allowed {
                        try await store.refresh()
                        guard store.vault?.listBytes == state.listBytes else { throw SyncFailure.changed }
                        if granting {
                            grants = try await store.grantList(SyncGrantRequest(frame: frame), targets: targets)
                        } else {
                            try await store.applyPageChange(change)
                        }
                        status = "done"
                    } else { status = "declined" }
                } catch is CancellationError { return }
                catch { status = "failed" }
                if let grants { try await channel.send("grants", ["id": id, "servers": grants]) }
                else { try await channel.send("pageChangeResult", ["id": id, "status": status]) }
                if grants != nil || (deleting && status == "done") {
                    try await channel.closeAfterPageDone()
                    relay = nil
                    dismiss()
                    return
                }
            }
        } catch { self.error = true }
    }
}
#endif
