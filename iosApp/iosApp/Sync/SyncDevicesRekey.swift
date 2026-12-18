#if !os(tvOS)
import Foundation

enum SyncDeviceRemoval {
    static func openerID(_ opener: SyncJSON) throws -> String {
        try opener.syncString("type") + "/" + opener.syncString("id")
    }

    static func apply(to list: inout SyncJSON, own: String, removing id: String?,
                      openers: Set<String>, now: String, cleanTV: Bool = false) throws {
        guard var removed = list["removed"] as? SyncJSON else { throw SyncFailure.malformed }
        if let id {
            var devices = try list.syncObjects("devices")
            guard id != own, let i = devices.firstIndex(where: { $0["id"] as? String == id }) else { throw SyncFailure.changed }
            let target = devices.remove(at: i)
            var records = try removed.syncObjects("devices")
            guard !records.contains(where: { $0["id"] as? String == id }) else { throw SyncFailure.changed }
            var record: SyncJSON = ["id": id, "at": max(now, target["added_at"] as? String ?? SyncMerge.earliest)]
            for name in ["kind", "name", "platform"] { record[name] = target[name] }
            var ids = Set<String>()
            for server in try list.syncObjects("servers") {
                for account in try server.syncObjects("accounts") {
                    if account["person_public_key"] != nil {
                        ids.insert(try account.syncBytes("person_public_key", 32).syncHash.prefix(16).syncEncoded)
                    }
                    ids.formUnion(account["retired_person_key_ids"] as? [String] ?? [])
                }
            }
            for prior in try removed.syncObjects("accounts") {
                ids.formUnion(prior["person_key_ids"] as? [String] ?? [])
            }
            record["person_key_ids"] = ids.sorted()
            if target["kind"] as? String == "tv" {
                let appKey = try list.syncObjects("openers").contains {
                    $0["type"] as? String == "app-key" && $0["device"] as? String == id
                }
                let holdsMaterial = target["token_hash"] != nil || target["wrap_key"] != nil || appKey
                    || !(target["keys"] as? [SyncJSON] ?? []).isEmpty || !(target["past_keys"] as? [SyncJSON] ?? []).isEmpty
                guard !cleanTV || !holdsMaterial else { throw SyncFailure.changed }
                if holdsMaterial {
                    record["display_kind"] = "tv"
                    record["kind"] = nil
                }
                var servers = Set(target["servers"] as? [String] ?? [])
                servers.formUnion(try list.syncObjects("servers").map { try $0.syncString("server_id") })
                servers.formUnion(try removed.syncObjects("servers").map { try $0.syncString("id") })
                record["servers"] = servers.sorted()
            } else if cleanTV { throw SyncFailure.changed }
            record["tv_bindings"] = target["tv_bindings"]
            record["tv_device_ids"] = target["tv_device_ids"]
            var hashes = Set(target.mergeStrings("past_reader_token_hashes"))
            if let inbox = target["inbox"] as? SyncJSON, inbox["reader_token_hash"] != nil {
                hashes.insert(try inbox.syncBytes("reader_token_hash", 32).syncEncoded)
            }
            if !hashes.isEmpty { record["reader_token_hashes"] = hashes.sorted() }
            var keys = [[String: String]]()
            var settled = [String: String]()
            var reopened = [String: String]()
            for field in ["keys", "past_keys"] where target[field] != nil {
                for item in try target.syncObjects(field) {
                    let kid = try item.syncString("kid")
                    let key = try ["server_id": item.syncString("server_id"),
                                   "account_id": item.syncString("account_id"), "kid": kid]
                    if !keys.contains(key) { keys.append(key) }
                    if let stamp = item["settled_at"] as? String { settled[kid] = max(stamp, settled[kid] ?? "") }
                    if let stamp = item["reopened_at"] as? String { reopened[kid] = max(stamp, reopened[kid] ?? "") }
                }
            }
            if !keys.isEmpty { record["keys"] = keys }
            if !settled.isEmpty { record["settled"] = settled }
            if !reopened.isEmpty { record["reopened"] = reopened }
            records.append(record)
            removed["devices"] = records
            list["devices"] = devices
        }

        var retired = try removed.syncObjects("openers")
        var retained = [SyncJSON]()
        for entry in try list.syncObjects("openers") {
            let ref = try openerID(entry)
            let owned = id != nil && entry["type"] as? String == "app-key" && entry["device"] as? String == id
            if owned || openers.contains(ref) {
                retired.append(["id": ref, "at": max(now, try entry.syncString("added_at"))])
            } else {
                retained.append(entry)
            }
        }
        removed["openers"] = retired
        list["removed"] = removed
        list["openers"] = retained
    }
}

extension SyncVault.Remote {
    /// Only the authenticated list supplies wrapping keys. The store gets
    /// exactly the surviving token hashes and encrypted copies.
    mutating func rotate(_ list: inout SyncJSON,
                         adding: ((Self, Data) throws -> (SyncJSON, SyncJSON))? = nil) throws -> SyncJSON {
        let secret = try list.syncBytes("wrap_secret", 32)
        listKey = try .syncRandom()
        epoch += 1
        func copy(_ point: Data) throws -> String {
            try SyncCrypto.wrap(listKey, for: point, record: record, epoch: epoch, secret: secret).syncEncoded
        }

        var devices = [SyncJSON]()
        for device in try list.syncObjects("devices") where device["token_hash"] != nil {
            let hash = try device.syncBytes("token_hash", 32)
            var entry: SyncJSON = ["token_hash": hash.syncEncoded]
            if device["wrap_key"] != nil {
                let point = try device.syncBytes("wrap_key", 1184)
                if hash == token.syncHash, point != (try wrapping.publicKey) {
                    throw SyncFailure.identity
                }
                entry["wrapped"] = try copy(point)
            }
            devices.append(entry)
        }
        guard devices.contains(where: { $0["token_hash"] as? String == token.syncHash.syncEncoded && $0["wrapped"] != nil })
        else { throw SyncFailure.identity }
        var entries = try list.syncObjects("openers")
        var openers = [SyncJSON]()
        for entry in entries {
            let type = try entry.syncString("type")
            let id = try entry.syncString("id")
            openers.append(["type": type, "id": id, "wrapped": try copy(entry.syncBytes("public_key", 1184))])
        }
        if let adding {
            let (entry, registration) = try adding(self, secret)
            entries.append(entry)
            openers.append(registration)
            list["openers"] = entries
        }
        return try ["key_epoch": epoch, "devices": devices, "openers": openers,
                    "sealed_list": seal(list, revoking: adding == nil)]
    }
}

extension SyncStore {
    func rekey(removing target: SyncAccessEntry? = nil, opener: String? = nil,
               reviewed: ((SyncVault) throws -> Void)? = nil,
               willWrite: () -> Void = {},
               adding: ((SyncVault.Remote, Data) throws -> (SyncJSON, SyncJSON))? = nil) async throws {
        try await performRekey(removing: target, opener: opener, reviewed: reviewed, adding: adding) { remote, body in
            let transport = try SyncTransport(remote.store)
            try Task.checkCancellation()
            willWrite()
            return try await transport.request("POST", remote.path + "/rekey", headers: remote.headerForWrite, body: body)
        }
    }

    func performRekey(removing target: SyncAccessEntry?, opener: String? = nil,
                      reviewed: ((SyncVault) throws -> Void)? = nil,
                      adding: ((SyncVault.Remote, Data) throws -> (SyncJSON, SyncJSON))? = nil,
                      post: @MainActor (SyncVault.Remote, SyncJSON) async throws -> SyncJSON) async throws {
        var removing = target
        var replacing = opener
        var addition = adding
        for attempt in 0..<5 {
            guard var state = vault else { throw SyncFailure.storage }
            var skip = Set(state.skippedOpeners ?? [])
            if removing == nil, replacing == nil, skip.isEmpty, addition == nil { return }
            if attempt > 0 {
                try await refresh(force: true, settle: false)
                guard let current = vault else { throw SyncFailure.storage }
                state = current
            }
            guard state.uncertainDelete == nil else { throw SyncFailure.changed }
            var list = try state.list
            if let replacing {
                guard try list.syncObjects("openers").map(SyncDeviceRemoval.openerID).contains(replacing)
                else { throw SyncFailure.changed }
                // A conflict refresh can remove the backup the user reviewed.
                try reviewed?(state)
                skip.insert(replacing)
            }
            _ = try removing?.confirmedDevice(in: list)
            if replacing?.hasPrefix("passkey/") == true && reviewed == nil { throw SyncFailure.changed }
            let retiresPasskey = skip.contains { $0.hasPrefix("passkey/") }
            if retiresPasskey { passkeyApproval = nil }
            try SyncDeviceRemoval.apply(to: &list, own: state.id, removing: removing?.id, openers: skip, now: SyncPlatform.now)
            list["version"] = try list.syncNumber("version") + 1
            var alreadyAdopted = false
            if var remote = state.remote {
                let body = try remote.rotate(&list, adding: addition)
                let response: SyncJSON
                do {
                    response = try await post(remote, body)
                } catch SyncFailure.server(let status) where status == 409 || status == 412 {
                    continue
                }
                guard try response.syncNumber("version") == remote.version + 1,
                      try response.syncNumber("key_epoch") == remote.epoch else { throw SyncFailure.changed }
                let skipped = try response.syncObjects("skipped_openers").map(SyncDeviceRemoval.openerID)
                let requested = try Set(list.syncObjects("openers").map(SyncDeviceRemoval.openerID))
                guard Set(skipped).isSubset(of: requested) else { throw SyncFailure.identity }
                // Only install the rotation on the record that authorized it.
                // While the request was in flight, other work could have saved
                // key checks, pairing bindings or an offline list edit.
                guard let original = state.remote, let current = vault, current.id == state.id,
                      var live = current.remote, live.record == original.record, live.store == original.store,
                      live.token == original.token, live.wrappingKey == original.wrappingKey else { throw SyncFailure.changed }
                let edited = current.listBytes != state.listBytes
                state = current
                if live.version >= remote.version + 1 {
                    // A refresh may already include ordinary writes after our
                    // rotation. Only the generated key in this epoch identifies
                    // the accepted rotation. Keep the newer list in place.
                    guard live.epoch == remote.epoch, live.listKey == remote.listKey else { throw SyncFailure.changed }
                    list = try current.list
                    if let removing {
                        guard !list.mergeRows("devices").contains(where: { $0.mergeText("id") == removing.id }),
                              list.mergeMap("removed").mergeRows("devices").contains(where: { $0.mergeText("id") == removing.id })
                        else { throw SyncFailure.changed }
                    }
                    alreadyAdopted = true
                } else {
                    guard live.version == original.version, live.epoch == original.epoch,
                          live.listKey == original.listKey else { throw SyncFailure.changed }
                    if edited {
                        let merged = try SyncMerge.combine(local: current.list, remote: list)
                        state.publication = try merged.syncData == list.syncData ? nil : (current.publication ?? .ordinary)
                        list = merged
                    } else {
                        state.publication = nil
                    }
                    live.listKey = remote.listKey
                    live.epoch = remote.epoch
                    live.version += 1
                }
                // A later write may already have retired a skipped opener.
                let retained = try Set(list.syncObjects("openers").map(SyncDeviceRemoval.openerID))
                guard retained.isDisjoint(with: skip) else { throw SyncFailure.changed }
                let outstanding = Set(current.skippedOpeners ?? []).subtracting(skip).union(skipped).intersection(retained)
                state.skippedOpeners = outstanding.isEmpty ? nil : outstanding.sorted()
                state.remote = live
            } else {
                guard removing != nil, skip.isEmpty, addition == nil else { throw SyncFailure.changed }
                _ = try SyncListCodec.pad(list.syncData, revoking: true)
            }
            if !alreadyAdopted {
                try state.adopt(list, remote: state.remote)
                try save(state)
            } else if state.skippedOpeners != vault?.skippedOpeners {
                // A refresh sees the list but only the POST receipt names skipped openers.
                try save(state)
            }
            if retiresPasskey {
                // The record and its outstanding server work are durable.
                // An offline account cannot keep the missing opener usable.
                try await settlePasskeyRetirements()
            }
            if state.skippedOpeners == nil { return }
            removing = nil
            replacing = nil
            addition = nil
        }
        throw SyncFailure.changed
    }
}
#endif
