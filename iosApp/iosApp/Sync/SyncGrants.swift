#if !os(tvOS)
import CryptoKit
import SwiftUI

struct SyncGrantRequest: Identifiable {
    let id = UUID()
    let name: String
    let keys: [Data]
    let callback: URL?
    let relay: String?
    // A scanned page can deliver to a callback or a player on a second relay.
    let viaRelay: Bool

    init(frame: SyncJSON) throws {
        if let flag = frame["viaRelay"] {
            guard let value = flag as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                throw SyncFailure.malformed
            }
            viaRelay = value.boolValue
        } else {
            viaRelay = false
        }
        name = try frame.syncString("appName")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.unicodeScalars.count <= 128,
              frame["appKeys"] == nil || frame["appKeys"] is [String] else { throw SyncFailure.malformed }
        let points = try [frame.syncString("appKey")] + (frame["appKeys"] as? [String] ?? [])
        guard points.count <= 32, Set(points).count == points.count else { throw SyncFailure.malformed }
        // Each app key is a 32-byte ML-DSA-44 commitment.
        keys = try points.map { try Data(syncEncoded: $0, length: SyncCrypto.commitmentLength) }
        callback = nil
        relay = nil
    }

    init(_ url: String, services: SyncServices = .selected) throws {
        try services.validate()
        let prefix = services.page + "/allow#v1."
        guard url.hasPrefix(prefix), url.utf8.count <= 16_384 else { throw SyncFailure.malformed }
        let request = try Data(syncEncoded: String(url.dropFirst(prefix.count))).syncObject
        name = try request.syncString("name")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.unicodeScalars.count <= 128, request["keys"] == nil || request["keys"] is [String],
              (request["return"] == nil) != (request["relay"] == nil) else { throw SyncFailure.malformed }
        let points = try [request.syncString("key")] + (request["keys"] as? [String] ?? [])
        guard points.count <= 32, Set(points).count == points.count else { throw SyncFailure.malformed }
        // Each app key is a 32-byte ML-DSA-44 commitment.
        keys = try points.map { try Data(syncEncoded: $0, length: SyncCrypto.commitmentLength) }
        if let target = request["return"] as? String {
            guard let url = URL(string: target), let scheme = url.scheme?.lowercased(), url.fragment == nil,
                  !["javascript", "data", "file"].contains(scheme) else { throw SyncFailure.malformed }
            callback = url
            relay = nil
            viaRelay = false
        } else {
            guard let info = request["relay"] as? SyncJSON,
                  info["url"] == nil || info["url"] is String,
                  (info["url"] as? String ?? "https://pair.siloserver.org") == services.relay
            else { throw SyncFailure.identity }
            let session = try info.syncBytes("session", 16).syncEncoded
            let secret = try info.syncBytes("key", 32).syncEncoded
            relay = "https://siloserver.org/pair#v2.\(session).\(secret)."
            callback = nil
            viaRelay = true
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
        guard let account, let key else { throw SyncFailure.malformed }
        let person = try SyncSigningKey(seed: key)
        let origins = try Set(addresses.map { address -> String in
            try SyncTransport(serverAddress: address).origin
        })
        let fields: SyncJSON = ["purpose": "grant", "server_id": server, "account_id": account, "origins": origins.sorted(),
                                "app_name": name, "app_key": app.syncEncoded, "iat": time, "exp": time + 300,
                                "grant_id": try Data.syncRandom(16).syncEncoded]
        let encoded = try fields.syncData.syncEncoded
        let signature = try person.sign(Data((SyncCrypto.protocolName + ".grant." + encoded).utf8))
        return ["kid": person.kid, "payload": encoded, "sig": signature.syncEncoded]
    }
}

extension SyncStore {
    static let grantChunkBytes = 8192
    static let maxGrantChunks = 23

    /// A v2 grant is several kilobytes, so a larger answer travels as up to 23
    /// `grants` frames of 8,192 bytes of its JSON (sync-page.md, `grants`).
    nonisolated static func validateGrantSize(_ results: [SyncJSON], viaRelay: Bool) throws {
        // Return links have room for 32,768 Base64URL characters.
        let limit = viaRelay ? grantChunkBytes * maxGrantChunks : 24_576
        guard try (["servers": results] as SyncJSON).syncData.count <= limit else { throw SyncFailure.tooLarge }
    }

    /// The `grants` messages for one answer: the whole answer when it fits in
    /// one frame, otherwise consecutive pieces with the same `id`.
    nonisolated static func grantFrames(_ results: [SyncJSON], id: String? = nil) throws -> [SyncJSON] {
        try validateGrantSize(results, viaRelay: true)
        let bytes = try (["servers": results] as SyncJSON).syncData
        if bytes.count <= grantChunkBytes {
            var frame: SyncJSON = ["servers": results]
            frame["id"] = id
            return [frame]
        }
        let count = (bytes.count + grantChunkBytes - 1) / grantChunkBytes
        return (0..<count).map { index in
            let start = bytes.startIndex + index * grantChunkBytes
            let piece = bytes[start..<min(start + grantChunkBytes, bytes.endIndex)]
            var frame: SyncJSON = ["index": index, "count": count, "data": Data(piece).syncEncoded]
            frame["id"] = id
            return frame
        }
    }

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
        let answer: SyncJSON = ["servers": result]
        if let callback = request.callback {
            guard let url = try URL(string: callback.absoluteString + "#grants=" + answer.syncData.syncEncoded)
            else { throw SyncFailure.malformed }
            guard await open(url) else { throw SyncFailure.unavailable }
            return
        }
        guard let relay else { throw SyncFailure.malformed }
        for frame in try Self.grantFrames(result) { try await relay.send("grants", frame) }
        try await relay.finish()
    }

    func grantList(_ request: SyncGrantRequest, targets: [SyncGrantTarget]) async throws -> [SyncJSON] {
        guard !targets.isEmpty, Set(targets.map(\.id)).count == targets.count,
              targets.compactMap(\.key).count <= request.keys.count else { throw SyncFailure.malformed }
        var result = [SyncJSON]()
        try await edit { list, state in
            var apps = try list.syncObjects("apps")
            let servers = try list.syncObjects("servers")
            let removed = list["removed"] as? SyncJSON
            let deleted = removed?["apps"] as? [SyncJSON] ?? []
            result = []
            var index = 0
            for target in targets {
                guard let server = servers.first(where: { $0["server_id"] as? String == target.server }),
                      try server.syncData == target.snapshot else { throw SyncFailure.changed }
                var item: SyncJSON = ["serverId": target.server, "name": target.name, "addresses": target.addresses]
                if let account = target.account {
                    guard let entry = try server.syncObjects("accounts").first(where: { $0["account_id"] as? String == account }),
                          state.unverified?[target.server + "/" + account] != (entry["added_at"] as? String ?? SyncMerge.earliest) else { throw SyncFailure.renewSignIn }
                    guard index < request.keys.count else { throw SyncFailure.malformed }
                    let point = request.keys[index]
                    index += 1
                    let id = SyncCrypto.kid(point)
                    guard !(apps + deleted).contains(where: { $0["id"] as? String == id }) else { throw SyncFailure.changed }
                    item["accountId"] = account
                    item["grant"] = try target.sign(for: request.name, key: point, time: Int(Date().timeIntervalSince1970))
                    apps.append(["id": id, "name": request.name, "servers": [target.server],
                                 "account_id": account, "added_at": SyncPlatform.now])
                }
                result.append(item)
            }
            try Self.validateGrantSize(result, viaRelay: request.viaRelay)
            list["apps"] = apps
            return [:]
        }
        return result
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
        let id = SyncCrypto.kid(key)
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
