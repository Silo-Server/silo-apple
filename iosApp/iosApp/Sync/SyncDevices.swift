#if !os(tvOS)
import Foundation
#if os(iOS)
import UIKit
#endif

extension SyncPlatform {
    @MainActor static var personalDeviceKind: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone"
        #else
        "computer"
        #endif
    }
}

struct SyncDevicePeer {
    let name: String
    let kind: String
    let hash: Data
    let point: Data

    /// The other device chose its name. Inside an approval prompt it must not add lines,
    /// hide or reorder text, or crowd out the warning: one line, at most 64 characters.
    static func display(_ name: String) -> String {
        let visible = name.unicodeScalars.map { scalar -> Character in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: " "
            default: Character(scalar)
            }
        }
        let line = String(visible).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(String.UnicodeScalarView(line.unicodeScalars.prefix(64)))
    }

    init(_ message: SyncJSON) throws {
        name = try message.syncString("name")
        kind = try message.syncString("kind")
        guard ["phone", "tablet", "computer"].contains(kind), name.utf8.count <= 256,
              try message.syncNumber("ack") == 1 else { throw SyncFailure.malformed }
        hash = try message.syncBytes("tokenHash", 32)
        point = try message.syncBytes("wrapKey", 1184)
        try SyncKEMKey.validate(publicKey: point)
    }

    func register(id: String, in list: inout SyncJSON, remote: SyncVault.Remote) throws -> SyncJSON {
        var devices = try list.syncObjects("devices")
        guard !devices.contains(where: {
            $0["id"] as? String == id || $0["token_hash"] as? String == hash.syncEncoded ||
                $0["wrap_key"] as? String == point.syncEncoded
        }) else { throw SyncFailure.changed }
        let wrapped = try SyncCrypto.wrap(remote.listKey, for: point, record: remote.record, epoch: remote.epoch,
                                          secret: list.syncBytes("wrap_secret", 32))
        devices.append(["id": id, "name": name, "kind": kind, "token_hash": hash.syncEncoded,
                        "wrap_key": point.syncEncoded, "added_at": SyncPlatform.now])
        list["devices"] = devices
        return ["add_devices": [["token_hash": hash.syncEncoded, "wrapped": wrapped.syncEncoded]]]
    }
}

struct SyncDeviceChunks {
    static let size = 8192
    static let aad = SyncCrypto.aad("list", Data(count: 16), 0)
    private var parts = [Int: Data]()

    mutating func append(_ frame: SyncJSON) throws {
        let index = try frame.syncNumber("index")
        guard index < 16, parts[index] == nil else { throw SyncFailure.malformed }
        parts[index] = try frame.syncBytes("data", Self.size)
    }

    func open(_ done: SyncJSON, key: Data) throws -> SyncJSON {
        let count = try done.syncNumber("chunks")
        guard [8, 16].contains(count), parts.count == count else { throw SyncFailure.malformed }
        var sealed = Data()
        for index in 0..<count {
            guard let part = parts[index] else { throw SyncFailure.malformed }
            sealed.append(part)
        }
        guard sealed.syncHash == (try done.syncBytes("sha256", 32)) else { throw SyncFailure.identity }
        let data = try SyncCrypto.open(sealed, key: key, aad: Self.aad)
        return try SyncMerge.decode(SyncListCodec.unpad(data))
    }
}

@MainActor
struct SyncDeviceOffer {
    let relay: SyncRelay
    let peer: SyncDevicePeer
    let expires: Date

    static func connect(_ code: String) async throws -> Self {
        let relay = try SyncRelay(scanned: code)
        do {
            _ = try await relay.select("device")
            return try await readPeer(on: relay)
        } catch {
            try? await relay.send("cancel", ["reason": "protocol_error"])
            throw error
        }
    }

    static func readPeer(on relay: SyncRelay) async throws -> Self {
        let info = try await relay.next("deviceInfo")
        return try Self(relay: relay, peer: SyncDevicePeer(info), expires: Date().addingTimeInterval(90))
    }

    func send(from store: SyncStore) async throws {
        guard Date() < expires else { throw SyncFailure.cancelled }
        try await store.refresh()
        try await store.flushPending()
        guard let state = store.vault else { throw SyncFailure.storage }
        if state.remote != nil {
            let id = try Data.syncRandom(16).syncEncoded
            try await store.edit { list, latest in
                guard let remote = latest.remote, remote.record == state.remote?.record, Date() < expires
                else { throw SyncFailure.changed }
                return try peer.register(id: id, in: &list, remote: remote)
            }
            guard let updated = store.vault, let remote = updated.remote else { throw SyncFailure.changed }
            try await relay.send("listKey", ["recordId": remote.record.syncEncoded, "storeURL": remote.store,
                "keyEpoch": remote.epoch, "listKey": remote.listKey.syncEncoded,
                "wrapSecret": try updated.list.syncBytes("wrap_secret", 32).syncEncoded])
        } else {
            let key = try Data.syncRandom()
            let sealed = try SyncCrypto.seal(SyncListCodec.pad(state.listBytes), key: key, aad: SyncDeviceChunks.aad)
            try await relay.send("listKey", ["listKey": key.syncEncoded])
            let size = SyncDeviceChunks.size
            for index in 0..<16 {
                let part = sealed.subdata(in: (index * size)..<((index + 1) * size))
                try await relay.send("listChunk", ["index": index, "data": part.syncEncoded])
            }
            try await relay.send("listDone", ["chunks": 16, "sha256": sealed.syncHash.syncEncoded])
        }
        try await relay.finish()
    }
}

extension SyncStore {
    // Previous logins are private, but are not part of the list a restore
    // can merge or send to another device.
    var hasPrivateData: Bool { hasLocalData || vault?.previousLogins?.isEmpty == false }

    var hasLocalData: Bool {
        guard let list = try? vault?.list, let removed = list["removed"] as? SyncJSON,
              let profiles = list["profiles"] as? SyncJSON else { return true }
        return !servers.isEmpty || !(profiles["items"] as? [SyncJSON] ?? []).isEmpty ||
            removed.values.contains { ($0 as? [SyncJSON])?.isEmpty == false }
    }

    var canReceiveDevice: Bool {
        guard let state = vault, state.remote == nil, state.pending.isEmpty, restoringAccounts.isEmpty,
              state.departures?.values.allSatisfy({ $0.manual == true && $0.access == nil }) != false else { return false }
        return true
    }

    func receiveDevice(on relay: SyncRelay, base: String, deferIntroductions: Bool = false,
                       selected: () -> Void) async throws -> [String: SyncFailure] {
        guard canReceiveDevice, let original = vault else { throw SyncFailure.changed }
        passkeyApproval = nil
        let revision = vaultRevision
        let nonce = try await relay.acceptSelection()
        selected()
        let token = try Data.syncRandom()
        let wrapping = try SyncKEMKey()
        let point = wrapping.publicKey.syncEncoded
        let kind = SyncPlatform.personalDeviceKind
        try await relay.send("hello", ["intent": "device", "tvName": SyncPlatform.name, "supportedVersions": [2], "selectNonce": nonce.syncEncoded])
        try await relay.send("deviceInfo", ["kind": kind, "name": SyncPlatform.name,
                                             "tokenHash": token.syncHash.syncEncoded, "wrapKey": point])
        let message = try await relay.next("listKey")
        guard try message.syncNumber("ack") == 2 else { throw SyncFailure.malformed }
        let key = try message.syncBytes("listKey", 32)
        var next = original
        let list: SyncJSON
        if ["recordId", "wrapSecret", "storeURL", "keyEpoch"].contains(where: { message[$0] != nil }) {
            guard try message.syncString("storeURL") == base, try message.syncNumber("keyEpoch") > 0
            else { throw SyncFailure.identity }
            let provisional = try SyncVault.Remote(store: base, record: message.syncBytes("recordId", 16),
                token: token, wrappingKey: wrapping.seed, listKey: key,
                epoch: message.syncNumber("keyEpoch"), version: 0)
            let secret = try message.syncBytes("wrapSecret", 32)
            guard try await relay.next("done").syncNumber("ack") == 2 else { throw SyncFailure.malformed }
            let response = try await SyncTransport(base).request("GET", provisional.path, headers: provisional.headers)
            let (remote, latest) = try provisional.open(response, secret: secret)
            let entries = try latest.syncObjects("devices").filter {
                $0["token_hash"] as? String == token.syncHash.syncEncoded || $0["wrap_key"] as? String == point
            }
            guard entries.count == 1, let own = entries.first, own["kind"] as? String == kind,
                  own["token_hash"] as? String == token.syncHash.syncEncoded, own["wrap_key"] as? String == point
            else { throw SyncFailure.identity }
            list = latest
            next.id = try own.syncString("id")
            next.remote = remote
            if !hasLocalData {
                let reviewed = try await reviewedImport(local: original.list, remote: latest)
                try next.adopt(reviewed, remote: remote)
            }
        } else {
            var chunks = SyncDeviceChunks()
            while true {
                let frame = try await relay.next()
                guard try frame.syncNumber("ack") == 2 else { throw SyncFailure.malformed }
                if frame["type"] as? String == "listDone" {
                    list = try chunks.open(frame, key: key)
                    break
                }
                guard frame["type"] as? String == "listChunk" else { throw SyncFailure.malformed }
                try chunks.append(frame)
            }
            guard try await relay.next("done").syncNumber("ack") == 2 else { throw SyncFailure.malformed }
            var offline = try await reviewedImport(local: original.list, remote: list)
            var devices = try offline.syncObjects("devices")
            guard !devices.contains(where: { $0["id"] as? String == next.id }) else { throw SyncFailure.identity }
            devices.append(["id": next.id, "name": SyncPlatform.name, "kind": kind,
                            "platform": SyncPlatform.id, "added_at": SyncPlatform.now])
            offline["devices"] = devices
            offline["version"] = try offline.syncNumber("version") + 1
            _ = try SyncListCodec.pad(offline.syncData)
            try next.adopt(offline, remote: nil)
        }
        guard try list.syncNumber("format") == 1 else { throw SyncFailure.unsupported }
        guard try list.syncNumber("version") > 0, let removed = list["removed"] as? SyncJSON,
              let profiles = list["profiles"] as? SyncJSON,
              !(try removed.syncObjects("devices")).contains(where: { $0["id"] as? String == next.id })
        else { throw SyncFailure.identity }
        _ = try profiles.syncObjects("items")
        _ = try list.syncBytes("wrap_secret", 32)
        for field in ["devices", "apps", "openers"] { _ = try list.syncObjects(field) }
        _ = try SyncAccount.all(list.syncObjects("servers"))
        try Task.checkCancellation()
        guard canReceiveDevice, revision == vaultRevision else { throw SyncFailure.changed }
        if hasLocalData, var remote = next.remote {
            let transport = try SyncTransport(base)
            var snapshot = list
            let secret = try list.syncBytes("wrap_secret", 32)
            for attempt in 0..<4 {
                let combined = try await reviewedImport(local: original.list, remote: snapshot)
                try Task.checkCancellation()
                guard canReceiveDevice, revision == vaultRevision else { throw SyncFailure.changed }
                do {
                    let result = try await transport.request("PUT", remote.path, headers: remote.headerForWrite,
                                                             body: ["sealed_list": remote.seal(combined)])
                    guard try result.syncNumber("version") == remote.version + 1 else { throw SyncFailure.changed }
                    remote.version += 1
                    next.remote = remote
                    try next.adopt(combined, remote: remote)
                    break
                } catch SyncFailure.server(412) where attempt < 3 {
                    let response = try await transport.request("GET", remote.path, headers: remote.headers)
                    (remote, snapshot) = try remote.open(response, secret: secret)
                }
            }
        }
        guard canReceiveDevice, revision == vaultRevision else { throw SyncFailure.changed }
        try next.queueIntroductions()
        try save(next)
        try await detachDepartures()
        try await relay.finish()
        let failures: [String: SyncFailure] = deferIntroductions ? [:] : try await introducePending()
        try await settleRemovedDevices()
        return failures
    }
}
#endif
