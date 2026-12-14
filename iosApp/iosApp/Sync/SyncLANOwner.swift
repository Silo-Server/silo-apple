#if !os(tvOS)
import Foundation

/// One TV pairing can cover several accounts, including two on one server.
struct SyncLANOwner {
    let id: String
    let tvID: String
    let name: String
    let platform: String

    init(tvID: String, name: String, platform: String) throws {
        guard !tvID.isEmpty, !name.isEmpty, !platform.isEmpty else { throw SyncFailure.malformed }
        self.id = try Data.syncRandom(16).syncEncoded
        self.tvID = tvID
        self.name = name
        self.platform = platform
    }

    /// Save the verified fingerprint before approving. A lost reply must
    /// leave enough information to identify and remove the TV's session.
    @MainActor func record(in store: SyncStore, account: SyncAccount, binding: String) async throws {
        let ref = ["server_id": account.server, "account_id": account.account, "join_id": account.join, "binding": binding]
        try await store.edit { list, _ in
            guard try SyncAccount.all(list.syncObjects("servers")).contains(where: {
                $0.id == account.id && $0.join == account.join
            }) else { throw SyncFailure.changed }
            var devices = try list.syncObjects("devices")
            if let index = devices.firstIndex(where: { $0["id"] as? String == id }) {
                guard devices[index]["tv_device_ids"] as? [String] == [tvID],
                      var servers = devices[index]["servers"] as? [String] else { throw SyncFailure.changed }
                if !servers.contains(account.server) { servers.append(account.server) }
                var bindings = try devices[index].syncObjects("tv_bindings")
                guard !bindings.contains(where: { $0["binding"] as? String == binding }) else { throw SyncFailure.identity }
                bindings.append(ref)
                devices[index]["servers"] = servers
                devices[index]["tv_bindings"] = bindings
            } else {
                devices.append(["id": id, "kind": "tv", "tv_device_ids": [tvID], "name": name, "platform": platform,
                                "added_at": SyncPlatform.now, "servers": [account.server], "tv_bindings": [ref]])
            }
            list["devices"] = devices
            return [:]
        }
    }

    @MainActor func open(in store: SyncStore) async throws -> SyncLANInbox? {
        try await store.rekey()
        try await store.flushPending()
        guard let remote = store.vault?.remote else { return nil }
        let key = try Data.syncRandom()
        let reader = try Data.syncRandom()
        let opened = try await SyncTransport(remote.store).request("POST", remote.path + "/inboxes", headers: remote.headers,
            body: ["reader_token_hash": reader.syncHash.syncEncoded])
        return try SyncLANInbox(storeURL: remote.store, inboxId: opened.syncBytes("inbox_id", 32).syncEncoded,
                                inboxKey: key.syncEncoded, readerToken: reader.syncEncoded)
    }

    @MainActor func save(in store: SyncStore, inbox: SyncLANInbox, values: [String]) async throws {
        guard values.count <= 16, Set(values).count == values.count,
              values.allSatisfy({ (try? Data(syncEncoded: $0, length: 32)) != nil })
        else { throw SyncFailure.malformed }
        let reader = try Data(syncEncoded: inbox.readerToken, length: 32)
        try await store.edit { list, state in
            var devices = try list.syncObjects("devices")
            guard state.remote?.store == inbox.storeURL,
                  let index = devices.firstIndex(where: { $0["id"] as? String == id })
            else { throw SyncFailure.changed }
            devices[index]["inbox"] = ["id": inbox.inboxId, "key": inbox.inboxKey,
                "reader_token_hash": reader.syncHash.syncEncoded, "fingerprints": values,
                "used_fingerprints": [String](), "last_entry": 0, "last_note": 0] as SyncJSON
            list["devices"] = devices
            return [:]
        }
    }
}
#endif
