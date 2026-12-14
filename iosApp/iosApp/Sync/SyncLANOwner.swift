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
        try await store.edit(offline: true) { list, _ in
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

    @MainActor func open(in store: SyncStore, create: (SyncVault.Remote, String) async throws -> SyncJSON = { remote, hash in
        try await SyncTransport(remote.store).request("POST", remote.path + "/inboxes", headers: remote.headers,
                                                       body: ["reader_token_hash": hash])
    }) async throws -> SyncLANInbox? {
        guard !store.hasUnpublishedChanges, store.enabled else { return nil }
        guard store.vault?.tvPendingReaders?[id] == nil, store.openingTVReaders.insert(id).inserted else {
            throw SyncFailure.changed
        }
        defer { store.openingTVReaders.remove(id) }
        try await store.rekey()
        guard var state = store.vault, let remote = state.remote else { return nil }
        let key = try Data.syncRandom()
        let reader = try Data.syncRandom()
        let hash = reader.syncHash.syncEncoded
        // Keep enough to close by hash even if creation succeeds and its
        // response disappears. This journal never leaves the local vault.
        let draft: SyncJSON = ["store": remote.store, "record": remote.record.syncEncoded, "hash": hash,
                               "key": key.syncEncoded, "reader": reader.syncEncoded]
        var pending = state.tvPendingReaders ?? [:]
        pending[id] = try draft.syncData
        state.tvPendingReaders = pending
        try store.save(state)
        let opened: SyncJSON
        do {
            opened = try await create(remote, hash)
        } catch where SyncStore.storeUnavailable(error) {
            try Task.checkCancellation()
            opened = try await create(remote, hash)
        }
        guard let latest = store.vault, latest.remote?.record == remote.record, latest.remote?.store == remote.store,
              latest.tvPendingReaders?[id] == pending[id] else { throw SyncFailure.changed }
        let inbox = try SyncLANInbox(storeURL: remote.store, inboxId: opened.syncBytes("inbox_id", 32).syncEncoded,
                                     inboxKey: key.syncEncoded, readerToken: reader.syncEncoded)
        // Publish the recovery handle before sending any credentials. The
        // reader also publishes a note, so a lost fingerprint frame is recoverable.
        try await save(in: store, inbox: inbox, values: [])
        return inbox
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
            if var existing = devices[index]["inbox"] as? SyncJSON {
                guard existing["id"] as? String == inbox.inboxId,
                      existing["reader_token_hash"] as? String == reader.syncHash.syncEncoded else { throw SyncFailure.changed }
                if existing["last_note"] as? Int == 0 { existing["fingerprints"] = values }
                devices[index]["inbox"] = existing
            } else {
                devices[index]["inbox"] = ["id": inbox.inboxId, "key": inbox.inboxKey,
                    "reader_token_hash": reader.syncHash.syncEncoded, "fingerprints": values,
                    "used_fingerprints": [String](), "last_entry": 0, "last_note": 0] as SyncJSON
            }
            list["devices"] = devices
            return [:]
        }
        guard var state = store.vault else { throw SyncFailure.storage }
        state.tvPendingReaders?[id] = nil
        try store.save(state)
    }
}

extension SyncStore {
    func settleTVReaders() async throws {
        guard let remote = vault?.remote else { return }
        for (owner, data) in vault?.tvPendingReaders ?? [:] {
            // The durable journal also covers a crash during creation. Only
            // reclaim it once its publisher has exited or after a restart.
            guard !openingTVReaders.contains(owner), vault?.tvPendingReaders?[owner] == data else { continue }
            let draft = try data.syncObject
            guard draft["record"] as? String == remote.record.syncEncoded, draft["store"] as? String == remote.store else { continue }
            let hash = try draft.syncBytes("hash", 32).syncEncoded
            if !pairedTVs.contains(where: { $0.id == owner && $0.inbox["reader_token_hash"] as? String == hash }) {
                try await SyncTransport(remote.store).request("DELETE", remote.path + "/inboxes", headers: remote.headers,
                                                              body: ["reader_token_hash": hash])
            }
            guard var state = vault, state.tvPendingReaders?[owner] == data else { throw SyncFailure.changed }
            state.tvPendingReaders?[owner] = nil
            try save(state)
        }
    }
}
#endif
