#if !os(tvOS)
import SwiftUI

/// Select each browser-facing field. No unknown list member, PIN, key,
/// token or user-supplied profile image is ever sent through this projection.
enum SyncPage {
    @MainActor static func receipts(_ state: SyncVault) async throws -> [String: Int] {
        let list = try state.list
        guard let remote = state.remote, let removed = list["removed"] as? SyncJSON else { return [:] }
        let notices = try removed.syncObjects("accounts").flatMap { $0["tv_notices"] as? [SyncJSON] ?? [] }
        let transport = try SyncTransport(remote.store)
        var through = [String: Int]()
        for tv in try list.syncObjects("devices") {
            guard let inbox = tv["inbox"] as? SyncJSON, let id = try? inbox.syncBytes("id", 32).syncEncoded,
                  notices.contains(where: { $0["inbox_id"] as? String == id && $0["delivered_position"] != nil }) else { continue }
            let status = try? await transport.request("GET", "/v1/inboxes/" + id + "/status", headers: remote.headers)
            try Task.checkCancellation()
            through[id] = try? status?.syncNumber("acknowledged_through")
        }
        return through
    }

    static func pending(_ state: SyncVault, through: [String: Int] = [:]) throws -> [SyncJSON] {
        let list = try state.list
        guard let removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
        let servers = try list.syncObjects("servers")
        let devices = try list.syncObjects("devices")
        var rows = [SyncJSON]()
        func add(_ kind: String, _ job: SyncJSON, name: String? = nil) {
            let serverID = job["server_id"] as? String
            let accountID = job["account_id"] as? String
            let server = servers.first { $0["server_id"] as? String == serverID }
            let members = server?["accounts"] as? [SyncJSON] ?? []
            let account = members.first { $0["account_id"] as? String == accountID }
            var row: SyncJSON = ["kind": kind]
            row["name"] = name
            row["server"] = server?["name"] as? String ?? serverID
            row["account"] = account?["name"] as? String ?? accountID
            rows.append(row)
        }
        for app in try removed.syncObjects("apps") {
            for job in app["revocations"] as? [SyncJSON] ?? [] where !SyncDeviceWork.settled(job) {
                add("app", job, name: (app["id"] as? String).map { String($0.prefix(8)) })
            }
        }
        var leaving = Set<String>()
        for (_, job) in state.departures ?? [:] where leaving.insert(job.account.id).inserted {
            rows.append(["kind": "account", "server": job.account.name, "account": job.account.username])
        }
        for account in try removed.syncObjects("accounts") {
            let id = try account.syncString("id")
            if account["server_signout_at"] == nil, account.departureTime != SyncMerge.earliest,
               !leaving.contains(id), let split = id.firstIndex(of: "/") {
                add("account", ["server_id": String(id[..<split]), "account_id": String(id[id.index(after: split)...])])
            }
            for job in account["tv_notices"] as? [SyncJSON] ?? [] {
                let tv = devices.first { $0["id"] as? String == job["tv_id"] as? String }
                if job["settled_at"] == nil {
                    add("notice", job, name: tv?["name"] as? String)
                } else if let position = job["delivered_position"] as? Int, let inbox = tv?["inbox"] as? SyncJSON,
                          let id = inbox["id"] as? String, id == job["inbox_id"] as? String, position > (through[id] ?? 0) {
                    add("ack", job, name: tv?["name"] as? String)
                }
            }
        }
        for device in try removed.syncObjects("devices") {
            let settled = device["settled"] as? [String: String] ?? [:]
            let reopened = device["reopened"] as? [String: String] ?? [:]
            func owed(_ id: String) -> Bool { (settled[id] ?? "") <= (reopened[id] ?? "") }
            if (device["reader_token_hashes"] as? [String] ?? []).contains(where: owed) {
                add("inbox", [:], name: device["name"] as? String)
            }
            for key in device["keys"] as? [SyncJSON] ?? [] {
                if try owed(key.syncString("kid")) { add("device", key, name: device["name"] as? String) }
            }
            for ref in device["tv_bindings"] as? [SyncJSON] ?? [] {
                let mark = try ref.syncString("server_id") + "/binding/" + ref.syncString("binding")
                if owed(mark) { add("tv", ref, name: device["name"] as? String) }
            }
        }
        return rows
    }

    static func project(_ state: SyncVault, through: [String: Int] = [:]) throws -> SyncJSON {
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
                result["usesProfiles"] = account["uses_profiles"] as? Bool == true && account["profile_detach"] as? Bool != true
                if result["usesProfiles"] as? Bool == true { result["profileSelection"] = account["profile_selection"] as? [String] }
                let membership = try row.syncString("server_id") + "/" + account.syncString("account_id")
                result["canGrant"] = account.syncAccountRole == .user && row["sign_in"] as? String == "key"
                    && account["person_key"] != nil && account["person_public_key"] != nil
                    && state.unverified?[membership] != (account["added_at"] as? String ?? SyncMerge.earliest)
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
            if let picture = row["picture"] as? String, ProfileAvatarCatalog.syncPagePictures.contains(picture) { item["picture"] = picture }
            return item
        }
        var view: SyncJSON = ["version": try list.syncNumber("version"), "servers": servers, "devices": devices,
                              "apps": apps, "profiles": profiles]
        let work = try pending(state, through: through)
        if !work.isEmpty { view["pending"] = work }
        return view
    }

    @MainActor static func send(_ state: SyncVault, relay: SyncRelay) async throws {
        let through = try await receipts(state)
        let data = try project(state, through: through).syncData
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
            let account: String?
            if let value = row["addressesOnly"] {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
                      flag.boolValue, row["accountId"] == nil else { throw SyncFailure.identity }
                account = nil
            } else { account = try row.syncString("accountId") }
            guard let target = options.first(where: { $0.server == server && $0.account == account })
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
    var expected: SyncPairIntent?
}

struct SyncPageSession: View {
    let store: SyncStore
    let channel: SyncRelay
    @State private var approvalPIN = SyncPasskeyPINPrompt()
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
    @State private var sharesAccount = false

    var body: some View {
        NavigationStack {
            Form {
                if error {
                    Text(.siloSyncError)
                } else if decision != nil {
                    if granting {
                        Label(.siloSyncThirdParty, systemImage: "app.badge")
                        Text(.siloSyncAppAccessSummary)
                        if sharesAccount { Text(.siloSyncAppPermissions) }
                    }
                    Text(title).font(.headline)
                    Text(verbatim: details)
                    if deleting { Text(.siloSyncDeletePrompt) }
                    Button(title, role: granting ? nil : .destructive) { answer(true) }
                    Button(.commonCancel, role: .cancel) { answer(false) }
                } else if connected {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(.siloSyncPageConnected)
                            Text(.siloSyncPageConnectedHelp).font(.callout).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: "safari") }
                    if store.enabled && !store.hasPasskey {
                        Label(.siloSyncPagePasskeyHint, systemImage: "person.badge.key").foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(.siloSyncTitle)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonDone) { dismiss() } } }
        }
        .syncPasskeyPINPrompt(approvalPIN)
        .task { await run() }
        .sensoryFeedback(.success, trigger: connected) { _, connected in connected }
        .sensoryFeedback(.warning, trigger: decision != nil) { _, asking in asking }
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
        relay = channel
        guard !store.busy else { error = true; return }
        store.busy = true
        defer { store.busy = false }
        do {
            try await store.refresh()
            var seen = Set<String>()
            while !Task.isCancelled {
                guard let state = store.vault else { throw SyncFailure.storage }
                try await SyncPage.send(state, relay: channel)
                connected = true
                let frame = try await channel.next()
                let type = try frame.syncString("type")
                if type == "cancel" { dismiss(); return }
                let id = try frame.syncString("id")
                guard id.utf8.count <= 64, seen.insert(id).inserted else { throw SyncFailure.changed }
                var status = "failed"
                var grants: SyncGrantReply?
                do {
                    guard store.vault?.listBytes == state.listBytes else { throw SyncFailure.changed }
                    granting = type == "grantRequest"
                    deleting = false
                    var targets = [SyncGrantTarget]()
                    let change = frame["change"] as? SyncJSON ?? [:]
                    if granting {
                        let request = try SyncGrantRequest(frame: frame)
                        targets = try SyncPage.selected(frame.syncObjects("accounts"), options: SyncGrantTarget.choices(store.servers, unverified: state.unverified))
                        sharesAccount = targets.contains { $0.account != nil }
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
                            if deleting, store.vault?.remote?.version != state.remote?.version { throw SyncFailure.changed }
                            try await approvalPIN.perform { try await store.applyPageChange(change) }
                        }
                        status = "done"
                    } else { status = "declined" }
                } catch is CancellationError { return }
                catch { status = "failed" }
                if let grants { try await channel.sendGrants(grants, id: id) }
                else {
                    var result: SyncJSON = ["id": id, "status": status]
                    if !deleting, status != "declined", store.vault?.publication != nil {
                        result["status"] = "failed"
                        result["pending"] = true
                    } else if status == "done", !deleting, let current = store.vault {
                        let through = try await SyncPage.receipts(current)
                        if try !SyncPage.pending(current, through: through).isEmpty { result["pending"] = true }
                    }
                    try await channel.send("pageChangeResult", result)
                }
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
