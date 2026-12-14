#if !os(tvOS)
import CryptoKit
import SwiftUI

struct SyncGrantRequest: Identifiable {
    let id = UUID()
    let name: String
    let keys: [Data]
    let callback: URL?
    let relay: String?

    init(frame: SyncJSON) throws {
        name = try frame.syncString("appName")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.unicodeScalars.count <= 128,
              frame["appKeys"] == nil || frame["appKeys"] is [String] else { throw SyncFailure.malformed }
        let points = try [frame.syncString("appKey")] + (frame["appKeys"] as? [String] ?? [])
        guard points.count <= 32, Set(points).count == points.count else { throw SyncFailure.malformed }
        keys = try points.map {
            try P256.Signing.PublicKey(x963Representation: Data(syncEncoded: $0, length: 65)).x963Representation
        }
        callback = nil
        relay = nil
    }

    init(_ url: String, services: SyncServices = .selected) throws {
        try services.validate()
        let prefix = services.page + "/allow#v1."
        guard url.hasPrefix(prefix), url.utf8.count <= 16_384 else { throw SyncFailure.malformed }
        let request = try Data(syncEncoded: String(url.dropFirst(prefix.count))).syncObject
        name = try request.syncString("name")
        guard name.unicodeScalars.count <= 128, request["keys"] == nil || request["keys"] is [String],
              (request["return"] == nil) != (request["relay"] == nil) else { throw SyncFailure.malformed }
        let points = try [request.syncString("key")] + (request["keys"] as? [String] ?? [])
        guard points.count <= 32, Set(points).count == points.count else { throw SyncFailure.malformed }
        keys = try points.map {
            try P256.Signing.PublicKey(x963Representation: Data(syncEncoded: $0, length: 65)).x963Representation
        }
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
            relay = "https://siloserver.org/pair#v2.\(session).\(secret)."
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

    static func choices(_ servers: [SyncJSON]) throws -> [Self] {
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
            for entry in try server.syncObjects("accounts") {
                guard entry["role"] as? String == "user" else { continue }
                let account = try SyncAccount(server: server, account: entry)
                guard let key = account.person else { continue }
                choices.append(Self(server: id, name: name, account: account.account, username: account.username,
                                    addresses: addresses, key: key, snapshot: snapshot))
            }
        }
        return choices
    }

    func sign(for name: String, key app: Data, time: Int) throws -> SyncJSON {
        guard let account, let key else { throw SyncFailure.malformed }
        let person = try P256.Signing.PrivateKey(rawRepresentation: key)
        let origins = try Set(addresses.map { address -> String in
            try SyncTransport(serverAddress: address).origin
        })
        let fields: SyncJSON = ["purpose": "grant", "server_id": server, "account_id": account, "origins": origins.sorted(),
                                "app_name": name, "app_key": app.syncEncoded, "iat": time, "exp": time + 300,
                                "grant_id": try Data.syncRandom(16).syncEncoded]
        let encoded = try fields.syncData.syncEncoded
        let signature = try person.signature(for: Data(("silo-sync-v1.grant." + encoded).utf8))
        return ["kid": person.publicKey.x963Representation.syncHash.prefix(16).syncEncoded,
                "payload": encoded, "sig": signature.rawRepresentation.syncEncoded]
    }
}

extension SyncStore {
    func grant(_ request: SyncGrantRequest, targets: [SyncGrantTarget]) async throws -> URL? {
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
            return url
        }
        guard let relay else { throw SyncFailure.malformed }
        try await relay.send("grants", answer)
        try await relay.finish()
        return nil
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
                          state.unverified?[target.server + "/" + account] != entry["added_at"] as? String else { throw SyncFailure.renewSignIn }
                    guard index < request.keys.count else { throw SyncFailure.malformed }
                    let point = request.keys[index]
                    index += 1
                    let id = point.syncHash.prefix(16).syncEncoded
                    guard !(apps + deleted).contains(where: { $0["id"] as? String == id }) else { throw SyncFailure.changed }
                    item["accountId"] = account
                    item["grant"] = try target.sign(for: request.name, key: point, time: Int(Date().timeIntervalSince1970))
                    apps.append(["id": id, "name": request.name, "servers": [target.server],
                                 "account_id": account, "added_at": SyncPlatform.now])
                }
                result.append(item)
            }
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

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: request.name)
                    Label(.siloSyncThirdParty, systemImage: "app.badge")
                    Text(.siloSyncAppWarning)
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
                Button(.siloSyncAllowApp) {
                    let targets = choices.filter { selected.contains($0.id) }
                    Task {
                        await store.run {
                            let url = try await store.grant(request, targets: targets)
                            dismiss()
                            if let url { openURL(url) }
                        }
                    }
                }
                .disabled(selected.isEmpty || choices.filter { selected.contains($0.id) && $0.key != nil }.count > request.keys.count)
            }
            .disabled(store.busy)
            .navigationTitle(.siloSyncAllowApp)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(.commonCancel) { dismiss() } } }
            .onAppear { choices = (try? SyncGrantTarget.choices(store.servers)) ?? [] }
        }
    }
}
#endif
