#if !os(tvOS)
import Foundation
import SwiftUI

struct SyncGrantRequest: Identifiable {
    let id = UUID()
    let name: String
    let keys: [Data]
    let callback: URL?
    let relay: String?
    // With a page in between, the final hop can still be a return URL.
    let viaRelay: Bool

    private static func commitments(_ primary: String, extra: Any?) throws -> [Data] {
        guard extra == nil || extra is [String] else { throw SyncFailure.malformed }
        let keys = [primary] + (extra as? [String] ?? [])
        guard keys.count <= 32, Set(keys).count == keys.count else { throw SyncFailure.malformed }
        return try keys.map { try Data(syncEncoded: $0, length: 32) }
    }

    init(frame: SyncJSON) throws {
        name = try frame.syncString("appName")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.unicodeScalars.count <= 128
        else { throw SyncFailure.malformed }
        keys = try Self.commitments(frame.syncString("appKey"), extra: frame["appKeys"])
        if let value = frame["viaRelay"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
            else { throw SyncFailure.malformed }
            viaRelay = flag.boolValue
        } else { viaRelay = false }
        callback = nil
        relay = nil
    }

    init(_ url: String, services: SyncServices = .selected) throws {
        try services.validate()
        let prefix = services.page + "/allow#v1."
        guard url.hasPrefix(prefix), url.utf8.count <= 16_384 else { throw SyncFailure.malformed }
        let request = try Data(syncEncoded: String(url.dropFirst(prefix.count))).syncObject
        name = try request.syncString("name")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.unicodeScalars.count <= 128,
              (request["return"] == nil) != (request["relay"] == nil) else { throw SyncFailure.malformed }
        keys = try Self.commitments(request.syncString("key"), extra: request["keys"])
        viaRelay = request["relay"] != nil
        if let target = request["return"] as? String {
            guard let url = URL(string: target), let scheme = url.scheme?.lowercased(), url.fragment == nil,
                  !["javascript", "data", "file"].contains(scheme) else { throw SyncFailure.malformed }
            callback = url
            relay = nil
        } else {
            guard let info = request["relay"] as? SyncJSON,
                  info["url"] == nil || info["url"] is String,
                  (info["url"] as? String ?? "https://pair.siloserver.org") == services.relay
            else { throw SyncFailure.identity }
            let session = try info.syncBytes("session", 16).syncEncoded
            let secret = try info.syncBytes("key", 32).syncEncoded
            relay = SyncRelay.prefix + session + "." + secret + "."
            callback = nil
        }
    }
}

struct SyncGrantTarget: Identifiable {
    var id: String { account.map { server + "/" + $0 } ?? server }
    let server: String
    let name: String
    let account: String?
    let username: String?
    let addresses: [String]
    let key: Data?
    let snapshot: Data

    static func choices(_ servers: [SyncJSON], unverified: [String: String]? = nil) throws -> [Self] {
        var choices = [Self]()
        for server in servers {
            let id = try server.syncString("server_id")
            let name = server["name"] as? String ?? id
            let addresses = try server.syncObjects("addresses").map { try $0.syncString("url") }
            guard !addresses.isEmpty else { continue }
            let snapshot = try server.syncData
            if server["sign_in"] as? String == "password" {
                choices.append(Self(server: id, name: name, account: nil, username: nil,
                                    addresses: addresses, key: nil, snapshot: snapshot))
                continue
            }
            guard server["sign_in"] as? String == "key" else { continue }
            for entry in try server.syncObjects("accounts") {
                guard entry.syncAccountRole == .user else { continue }
                let account = try SyncAccount(server: server, account: entry)
                guard let key = account.person, unverified?[account.id] != account.join else { continue }
                choices.append(Self(server: id, name: name, account: account.account, username: account.username,
                                    addresses: addresses, key: key, snapshot: snapshot))
            }
        }
        return choices
    }

    func sign(for name: String, key app: Data, time: Int) throws -> SyncJSON {
        guard let account, let key, app.count == 32 else { throw SyncFailure.malformed }
        let person = try SyncSigningKey(seed: key)
        let origins = try Set(addresses.map { address -> String in
            try SyncTransport(serverAddress: address).origin
        })
        let fields: SyncJSON = ["purpose": "grant", "server_id": server, "account_id": account, "origins": origins.sorted(),
                                "app_name": name, "app_key": app.syncEncoded, "iat": time, "exp": time + 300,
                                "grant_id": try Data.syncRandom(16).syncEncoded]
        let encoded = try fields.syncData.syncEncoded
        let signature = try person.sign(Data(("silo-sync-v2.grant." + encoded).utf8))
        return ["kid": person.commitment.syncHash.prefix(16).syncEncoded,
                "payload": encoded, "sig": signature.syncEncoded]
    }
}

/// Bound the exact serialized reply before recording any grants. The callback
/// has room for 32,768 base64url characters; the relay queue fits 23 chunks.
struct SyncGrantReply {
    private static let chunkSize = 8_192
    let servers: [SyncJSON]
    let document: Data

    init(_ servers: [SyncJSON], viaRelay: Bool) throws {
        self.servers = servers
        document = try (["servers": servers] as SyncJSON).syncData
        guard document.count <= (viaRelay ? 23 * Self.chunkSize : 24_576) else { throw SyncFailure.tooLarge }
    }

    func frames(id: String? = nil) -> [SyncJSON] {
        let size = Self.chunkSize
        let count = (document.count + size - 1) / size
        return (0..<count).map { index in
            var fields = SyncJSON()
            fields["id"] = id
            if count == 1 {
                fields["servers"] = servers
            } else {
                fields["index"] = index
                fields["count"] = count
                fields["data"] = document.dropFirst(index * size).prefix(size).syncEncoded
            }
            return fields
        }
    }
}

extension SyncStore {
    @discardableResult
    nonisolated static func recordAppRevocations(_ account: SyncAccount, in list: inout SyncJSON, at time: String) throws -> Bool {
        let apps = try list.syncObjects("apps").filter {
            $0["account_id"] as? String == account.account && $0["servers"] as? [String] == [account.server]
        }
        guard !apps.isEmpty else { return false }
        let members = try SyncAccount.all(list.syncObjects("servers"))
        for app in apps {
            let entry = try SyncAccessEntry(app, accounts: members, app: true)
            try entry.disconnect(in: &list, now: time)
        }
        return true
    }

    /// A membership removed from the list can only use the retained departure session.
    func settleDepartingApps(_ work: SyncDeparture, server: SyncTransport, headers: [String: String]) async throws -> Bool {
        try await settleDepartingApps(work) { method, path in
            try await server.request(method, path, headers: headers)
        }
    }

    func settleDepartingApps(_ work: SyncDeparture,
                             request: (String, String) async throws -> SyncJSON) async throws -> Bool {
        let account = work.account
        guard let list = try vault?.list else { throw SyncFailure.storage }
        let pending = try work.pendingApps(in: list)
        guard !pending.isEmpty else { return true }
        var reopenings = [String: String]()
        for app in list.mergeMap("removed").mergeRows("apps") {
            for job in app.mergeRows("revocations") where job.mergeText("server_id") == account.server &&
                job.mergeText("account_id") == account.account {
                reopenings[job.mergeText("id")] = job.mergeText("reopened_at")
            }
        }
        let path = "/api/v2/auth/keys"
        func active() async throws -> [SyncJSON] {
            let response = try await request("GET", path)
            return try response.syncObjects("devices").filter { $0["status"] as? String != "revoked" }
        }
        let readStarted = Date()
        let before = try await active()
        var completed = Set<String>()
        var revoked = Set<String>()
        for (kid, issued) in pending {
            let matches = before.filter { $0["kid"] as? String == kid }
            guard let key = matches.first else {
                if SyncDeviceWork.confirmsAbsence(issued: issued, readStarted: readStarted) {
                    completed.insert(kid)
                }
                continue
            }
            guard matches.count == 1, key["kind"] as? String == "app", key["enrolled_by"] as? String == "grant",
                  let id = key["id"] as? String, UUID(uuidString: id) != nil else { continue }
            _ = try await request("DELETE", path + "/devices/" + id)
            revoked.insert(kid)
        }
        if !revoked.isEmpty {
            let stillActive = try await active().map { try $0.syncString("kid") }
            completed.subtract(stillActive)
            completed.formUnion(revoked.subtracting(stillActive))
        }
        if !completed.isEmpty {
            try await edit(revoking: true) { list, _ in
                guard var removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
                var apps = try removed.syncObjects("apps")
                for i in apps.indices {
                    guard let appID = apps[i]["id"] as? String, completed.contains(appID) else { continue }
                    var jobs = apps[i]["revocations"] as? [SyncJSON] ?? []
                    for j in jobs.indices {
                        let item = jobs[j]
                        guard item["server_id"] as? String == account.server, item["account_id"] as? String == account.account,
                              let id = item["id"] as? String, completed.contains(id), pending[id] == item["issued_at"] as? String,
                              !SyncDeviceWork.settled(item) else { continue }
                        guard reopenings[id] == item.mergeText("reopened_at") else { throw SyncFailure.changed }
                        jobs[j]["settled_at"] = try SyncDeviceWork.stamp(after: item["reopened_at"] as? String)
                    }
                    apps[i]["revocations"] = jobs
                }
                removed["apps"] = apps
                list["removed"] = removed
                return [:]
            }
        }
        guard let current = try vault?.list else { throw SyncFailure.storage }
        return try work.pendingApps(in: current).isEmpty
    }

    nonisolated static func departingApps(_ account: SyncAccount, in list: SyncJSON) throws -> [String: String] {
        guard let removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
        var pending = [String: String]()
        for app in try removed.syncObjects("apps") {
            let id = try app.syncString("id")
            for row in app["revocations"] as? [SyncJSON] ?? [] where !SyncDeviceWork.settled(row) {
                guard row["server_id"] as? String == account.server && row["account_id"] as? String == account.account else { continue }
                guard try row.syncString("id") == id else { throw SyncFailure.identity }
                pending[id] = try row.syncString("issued_at")
            }
        }
        return pending
    }

    func grant(_ request: SyncGrantRequest, targets: [SyncGrantTarget],
               open: @MainActor (URL) async -> Bool) async throws {
        guard !targets.isEmpty, targets.compactMap(\.key).count <= request.keys.count else { throw SyncFailure.malformed }
        let relay = try request.relay.map { try SyncRelay(scanned: $0) }
        if let relay {
            _ = try await relay.select("app")
        }
        let result = try await grantList(request, targets: targets)
        if let callback = request.callback {
            guard let url = URL(string: callback.absoluteString + "#grants=" + result.document.syncEncoded)
            else { throw SyncFailure.malformed }
            guard await open(url) else { throw SyncFailure.unavailable }
            return
        }
        guard let relay else { throw SyncFailure.malformed }
        try await relay.sendGrants(result)
        try await relay.finish()
    }

    func grantList(_ request: SyncGrantRequest, targets: [SyncGrantTarget]) async throws -> SyncGrantReply {
        guard !targets.isEmpty, Set(targets.map(\.id)).count == targets.count,
              targets.compactMap(\.key).count <= request.keys.count else { throw SyncFailure.malformed }
        var reply: SyncGrantReply?
        try await edit { list, state in
            var apps = try list.syncObjects("apps")
            let servers = try list.syncObjects("servers")
            let removed = list["removed"] as? SyncJSON
            let deleted = removed?["apps"] as? [SyncJSON] ?? []
            var result = [SyncJSON]()
            var index = 0
            for target in targets {
                guard let server = servers.first(where: { $0["server_id"] as? String == target.server }),
                      try server.syncData == target.snapshot else { throw SyncFailure.changed }
                var item: SyncJSON = ["serverId": target.server, "name": target.name, "addresses": target.addresses]
                if let account = target.account {
                    guard let entry = try server.syncObjects("accounts").first(where: { $0["account_id"] as? String == account }),
                          state.unverified?[target.server + "/" + account] != (entry["added_at"] as? String ?? SyncMerge.earliest) else { throw SyncFailure.renewSignIn }
                    guard index < request.keys.count else { throw SyncFailure.malformed }
                    let commitment = request.keys[index]
                    index += 1
                    let id = commitment.syncHash.prefix(16).syncEncoded
                    guard !(apps + deleted).contains(where: { $0["id"] as? String == id }) else { throw SyncFailure.changed }
                    item["accountId"] = account
                    item["grant"] = try target.sign(for: request.name, key: commitment, time: Int(Date().timeIntervalSince1970))
                    apps.append(["id": id, "name": request.name, "servers": [target.server],
                                 "account_id": account, "added_at": SyncPlatform.now])
                }
                result.append(item)
            }
            reply = try SyncGrantReply(result, viaRelay: request.viaRelay)
            list["apps"] = apps
            return [:]
        }
        guard let reply else { throw SyncFailure.changed }
        return reply
    }
}

struct SyncGrantView: View {
    let request: SyncGrantRequest
    let store: SyncStore
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var choices = [SyncGrantTarget]()
    @State private var selected = Set<String>()
    @State private var failure: SyncFailure?

    private var recordedApproval: Bool {
        guard failure != nil, let key = request.keys.first else { return false }
        let id = key.syncHash.prefix(16).syncEncoded
        return store.connectedApps.contains { $0.id == id }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: request.name)
                    Label(.siloSyncThirdParty, systemImage: "app.badge")
                    Text(.siloSyncAppAccessSummary)
                    if choices.contains(where: { selected.contains($0.id) && $0.key != nil }) {
                        Text(.siloSyncAppPermissions)
                    }
                    if let url = request.callback { Text(verbatim: url.absoluteString).font(.caption) }
                }
                ForEach(choices) { choice in
                    Toggle(isOn: Binding(get: { selected.contains(choice.id) }, set: { value in
                        if value { selected.insert(choice.id) } else { selected.remove(choice.id) }
                    })) {
                        VStack(alignment: .leading) {
                            Text(verbatim: choice.name)
                            if let name = choice.username { Text(verbatim: name) }
                            else { Text(.siloSyncShareAddresses) }
                            ForEach(choice.addresses, id: \.self) { address in Text(verbatim: address).font(.caption) }
                        }
                    }
                }
                if choices.filter({ selected.contains($0.id) && $0.key != nil }).count > request.keys.count {
                    Text(.siloSyncAppKeyLimit).foregroundStyle(.secondary)
                }
                if let failure {
                    Text(SyncSettings.error(failure)).foregroundStyle(.secondary)
                    if recordedApproval {
                        LabeledContent { Text(.siloSyncDisconnectApp) } label: { Text(.siloSyncConnectedApps) }
                    }
                }
                Button(.siloSyncAllowApp) {
                    let targets = choices.filter { selected.contains($0.id) }
                    Task {
                        await store.run {
                            failure = nil
                            try await store.grant(request, targets: targets) { url in
                                await withCheckedContinuation { continuation in
                                    openURL(url) { accepted in continuation.resume(returning: accepted) }
                                }
                            }
                            dismiss()
                        }
                        failure = store.failure
                    }
                }
                .disabled(recordedApproval || selected.isEmpty || choices.filter { selected.contains($0.id) && $0.key != nil }.count > request.keys.count)
            }
            .disabled(store.busy)
            .navigationTitle(.siloSyncAllowApp)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } } }
            .onAppear { choices = (try? SyncGrantTarget.choices(store.servers, unverified: store.vault?.unverified)) ?? [] }
        }
    }
}
#endif
