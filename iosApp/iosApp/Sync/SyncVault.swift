#if !os(tvOS)
import CryptoKit
import Foundation

/// The keychain holds an installation key. The file is one atomic encrypted
/// snapshot of the list, its store credentials and the local signing keys.
/// No device signing key or session is included in the uploaded list.
struct SyncVault: Codable {
    struct Remote: Codable, Equatable {
        var store: String
        let record: Data
        let token: Data
        let wrappingKey: Data
        var listKey: Data
        var epoch: Int
        var version: Int
        var appSecret: Data?

        var path: String { "/v1/records/" + record.syncEncoded }
        var headers: [String: String] { ["Sync-Device-Token": token.syncEncoded] }
        var headerForWrite: [String: String] { headers.merging(["If-Match": "\"\(version)\""]) { _, new in new } }
        /// `wrappingKey` is this device's 64-byte ML-KEM-768 seed.
        var wrapping: SyncKEMKey {
            get throws { try .init(seed: wrappingKey) }
        }

        func seal(_ list: SyncJSON, revoking: Bool = false) throws -> String {
            try sealAdmitted(SyncListCodec.admitted(list, revoking: revoking))
        }

        func sealAdmitted(_ padded: Data) throws -> String {
            try SyncCrypto.seal(padded, key: listKey, aad: SyncCrypto.listAAD(record, epoch)).syncEncoded
        }

        func open(_ response: SyncJSON, secret: Data, opener: SyncKEMKey? = nil,
                  wrapped: Data? = nil) throws -> (Remote, SyncJSON) {
            let number = try response.syncNumber("version")
            let next = try response.syncNumber("key_epoch")
            guard number > 0, next > 0, try response.syncBytes("record_id", 16) == record,
                  number >= version, next >= epoch else { throw SyncFailure.changed }
            let key = try SyncCrypto.unseal(wrapped ?? response.syncBytes("device_wrapped", SyncCrypto.wrappedLength),
                                            with: opener ?? wrapping,
                                            salt: record, wrap: (secret, next))
            guard key.count == 32, next != epoch || key == listKey else { throw SyncFailure.identity }
            let body = try response.syncBytes("sealed_list")
            guard [65_536, 131_072].contains(body.count) else { throw SyncFailure.unsupported }
            let json = try SyncListCodec.unpad(SyncCrypto.open(body, key: key, aad: SyncCrypto.listAAD(record, next)))
            let list = try SyncMerge.decode(json)
            guard try list.syncNumber("format") == 1 else { throw SyncFailure.unsupported }
            guard try list.syncBytes("wrap_secret", 32) == secret else { throw SyncFailure.identity }
            _ = try list.syncNumber("version")
            for name in ["servers", "devices", "openers", "apps"] { _ = try list.syncObjects(name) }
            var updated = self
            updated.version = number
            updated.epoch = next
            updated.listKey = key
            return (updated, list)
        }

        func device(_ id: String, current: SyncJSON? = nil) throws -> SyncJSON {
            var object = current ?? ["id": id, "name": SyncPlatform.name, "added_at": SyncPlatform.now,
                                     "kind": SyncPlatform.id == "macos" ? "computer" : "phone",
                                     "platform": SyncPlatform.id, "keys": [SyncJSON]()]
            object["token_hash"] = token.syncHash.syncEncoded
            object["wrap_key"] = try wrapping.publicKey.syncEncoded
            return object
        }

        func deviceCopy(_ secret: Data) throws -> SyncJSON {
            let box = try SyncCrypto.wrap(listKey, for: wrapping.publicKey,
                                          record: record, epoch: epoch, secret: secret)
            return ["token_hash": token.syncHash.syncEncoded, "wrapped": box.syncEncoded]
        }

        func makeOpener(type: String, id: String, secret: Data, wrapSecret: Data,
                        proof: SyncJSON, device: String? = nil) throws -> (SyncJSON, SyncJSON) {
            guard ["passkey", "app-key", "recovery"].contains(type), wrapSecret.count == 32 else { throw SyncFailure.malformed }
            let pair = try SyncKEMKey.generate()
            let point = pair.publicKey
            let wrapping = SyncCrypto.derive(secret, record, "silo-sync-v2.opener.\(type)")
            let box = try SyncCrypto.seal(pair.seed + point + wrapSecret, key: wrapping,
                                          aad: Data("silo-sync-v1.opener-key".utf8))
            guard box.count == SyncCrypto.boxLength else { throw SyncFailure.malformed }
            let wrapped = try SyncCrypto.wrap(listKey, for: point, record: record, epoch: epoch, secret: wrapSecret)
            var entry: SyncJSON = ["type": type, "id": id, "added_at": SyncPlatform.now, "public_key": point.syncEncoded]
            entry["device"] = device
            let store: SyncJSON = ["type": type, "id": id, "box": box.syncEncoded, "wrapped": wrapped.syncEncoded,
                                   type == "app-key" ? "app_key" : type: proof]
            return (entry, store)
        }
    }

    /// Only an unused, empty installation can adopt format 2 without a migration.
    var format: Int? = SyncVault.currentFormat
    static let currentFormat = 2
    var id: String
    var remote: Remote?
    var listBytes: Data
    var keys = [String: SyncDeviceKey]()
    var pending = [String: Data]()
    // nil means the cached list is clean. Pending changes survive a
    // process exit and are merged with concurrent edits before publication.
    // A rekey must survive a restart alongside the merged list and ETag.
    // A reader that cannot honor it must refuse the snapshot.
    enum Publication: String, Codable { case ordinary, removal, rekey }
    var publication: Publication?
    var uncertainDelete: Int?
    var pendingRecovery: SyncPendingRecovery?
    var restoration: [String: SyncRestoreResult]?
    /// Device keys that returned `approval_required`, scoped to their exact
    /// account, join timestamp and key ID so transient retries keep approval
    /// eligibility without ever approving an active or different key.
    var pendingApprovalKeys: [String: SyncPendingApprovalKey]?
    var skippedOpeners: [String]?
    var departures: [String: SyncDeparture]?
    var sessionEpochs: [String: UUID]?
    var unverified: [String: String]?
    var replacements: [String: SyncReplacement]?
    var revocationChecks: [String: String]?
    var keyChecks: [String: String]?
    mutating func requireKeyCheck(_ scope: String, join: String) {
        if keyChecks == nil { keyChecks = [:] }
        keyChecks?[scope] = join
    }

    func isPendingApprovalKey(_ device: SyncDeviceKey, for account: SyncAccount) -> Bool {
        guard sessionEpochs?[account.id] == nil,
              let kid = try? device.kid, (try? keys[account.id]?.kid) == kid else { return false }
        if let pending = pendingApprovalKeys?[account.id] {
            return pending.join == account.join && pending.kid == kid
        }
        return restoration?[account.id].map {
            $0.status == .approval && $0.join == account.join
        } == true
    }

    mutating func recordPendingApprovalKey(_ device: SyncDeviceKey, for account: SyncAccount) throws {
        if pendingApprovalKeys == nil { pendingApprovalKeys = [:] }
        pendingApprovalKeys?[account.id] = SyncPendingApprovalKey(join: account.join, kid: try device.kid)
    }

    mutating func clearPendingApprovalKey(_ scope: String) {
        pendingApprovalKeys?[scope] = nil
        if pendingApprovalKeys?.isEmpty == true { pendingApprovalKeys = nil }
    }

    var pendingPersonKeys: [String: Data]?
    var legacyTVReviews: Set<String>?
    var tvOffers: [String: SyncTVOffer]?
    var tvPendingReaders: [String: Data]?
    var tvReservations: [String: Data]?
    var tvSealedEntries: [String: Data]?
    var tvNotes: [String: Data]?
    /// Passkey approval tags owed a retirement, one per removed passkey and
    /// admin membership (server-api.md, `PUT /auth/keys/passkey-approval`).
    /// Each is removed only after its server confirms it.
    var passkeyRetirements: [SyncPasskeyRetirement]?
    /// Credential IDs of passkeys this installation registered.
    var localPasskeys: [String]?
    /// A transferred app-held key being replaced by this device's own.
    var appKeyRotation: SyncAppKeyRotation?
    /// A device registration whose PUT was sent but not yet confirmed.
    var pendingAttach: SyncPendingAttach?

    var list: SyncJSON { get throws { try listBytes.syncObject } }

    private static let storage = SharedKeychain(service: "org.siloserver.sync", accessGroup: nil)
    private static func file() throws -> URL {
        var root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true).appendingPathComponent("SiloSync")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        return root.appendingPathComponent("list")
    }

    private static func localKey(create: Bool) throws -> Data {
        if let key = try storage.getChecked("installation") { return try Data(syncEncoded: key, length: 32) }
        guard create else { throw SyncFailure.storage }
        let key = try Data.syncRandom()
        guard storage.set(key.syncEncoded, for: "installation") else { throw SyncFailure.storage }
        return key
    }

    private static let aad = Data("org.siloserver.silo.sync.local.v1".utf8)

    // A cold HTTP request may arrive while the encrypted snapshot is locked.
    // Only a known absence from this local index can bypass the vault. It
    // contains hashes of random epochs and no addresses or account names.
    struct RouteIndex: Codable {
        let bindings: Set<Data>

        init(_ vault: SyncVault) {
            bindings = Set(vault.sessionEpochs?.values.map { Data($0.uuidString.utf8).syncHash } ?? [])
        }

        static func mayRequireRoute(_ epoch: UUID, at index: URL) -> Bool {
            guard let data = try? Data(contentsOf: index),
                  let saved = try? JSONDecoder().decode(Self.self, from: data) else { return true }
            return saved.bindings.contains(Data(epoch.uuidString.utf8).syncHash)
        }

        func write(to index: URL) {
            try? JSONEncoder().encode(self).write(to: index, options: .atomic)
        }
    }

    static func mayRequireRoute(_ epoch: UUID) -> Bool {
        guard let path = try? file() else { return true }
        return RouteIndex.mayRequireRoute(epoch, at: path.appendingPathExtension("routes"))
    }

    private struct FormatProbe: Decodable { let format: Int? }

    /// Accept a legacy installation only if it exactly matches the initial
    /// snapshot. Preserve the device ID and wrap secret. Any key, pending
    /// work, account or unknown field leaves the original file untouched.
    static func decode(_ data: Data) throws -> Self {
        if let format = try JSONDecoder().decode(FormatProbe.self, from: data).format {
            guard format == currentFormat else { throw SyncFailure.unsupported }
            return try JSONDecoder().decode(Self.self, from: data)
        }
        let raw = try data.syncObject
        guard Set(raw.keys) == ["id", "listBytes", "keys", "pending"],
              (raw["keys"] as? SyncJSON)?.isEmpty == true, (raw["pending"] as? SyncJSON)?.isEmpty == true,
              let id = try? raw.syncBytes("id", 16),
              let bytes = raw["listBytes"] as? String, let list = Data(base64Encoded: bytes),
              let object = try? list.syncObject, let secret = try? object.syncBytes("wrap_secret", 32),
              try object.syncData == initialList(wrapSecret: secret).syncData
        else { throw SyncFailure.unsupported }
        return Self(id: id.syncEncoded, listBytes: list)
    }

    static func load() throws -> Self {
        let path = try file()
        guard FileManager.default.fileExists(atPath: path.path) else { return try fresh() }
        let data = try SyncCrypto.open(Data(contentsOf: path), key: localKey(create: false), aad: aad)
        // The routes index is rewritten only for a snapshot this build can use.
        let state = try decode(data)
        RouteIndex(state).write(to: path.appendingPathExtension("routes"))
        return state
    }

    static func fresh() throws -> Self {
        try Self(id: Data.syncRandom(16).syncEncoded, listBytes: initialList(wrapSecret: .syncRandom()).syncData)
    }

    private static func initialList(wrapSecret: Data) -> SyncJSON {
        let empty = [SyncJSON]()
        return [
            "format": 1, "version": 1, "wrap_secret": wrapSecret.syncEncoded,
            "servers": empty, "profiles": ["version": 0, "items": empty] as SyncJSON,
            "devices": empty, "apps": empty, "openers": empty,
            "removed": ["servers": empty, "accounts": empty, "profiles": empty,
                        "devices": empty, "apps": empty, "openers": empty]
        ]
    }

    func save() throws {
        let path = try Self.file()
        let bytes = try SyncCrypto.seal(JSONEncoder().encode(self),
                                        key: Self.localKey(create: !FileManager.default.fileExists(atPath: path.path)),
                                        aad: Self.aad)
        // Invalidate first. A failed write or interrupted replacement must
        // never leave an old index authorizing a newly bound session.
        let index = path.appendingPathExtension("routes")
        do { try FileManager.default.removeItem(at: index) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        #if os(iOS)
        try bytes.write(to: path, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: path, options: [.atomic])
        #endif
        RouteIndex(self).write(to: index)
    }

    /// Compare with the authenticated store copy each time, including after
    /// a conflict or a lost rekey response. A clean TV held no list key.
    mutating func mergeForPublication(_ incoming: SyncJSON) throws -> SyncJSON {
        let merged = try SyncMerge.combine(local: list, remote: incoming)
        if try merged.syncData == incoming.syncData {
            publication = nil
            return merged
        }
        if Self.needsRotation(merged, since: incoming) {
            publication = .rekey
        } else {
            publication = publication == .removal ? .removal : .ordinary
        }
        return merged
    }

    static func needsRotation(_ merged: SyncJSON, since incoming: SyncJSON) -> Bool {
        func removals(_ list: SyncJSON, _ kind: String) -> Set<String> {
            Set(list.mergeMap("removed").mergeRows(kind).compactMap { row in
                if kind == "devices", row.mergeText("kind") == "tv", row.mergeRows("keys").isEmpty { return nil }
                return row.mergeText("id")
            })
        }
        return ["openers", "devices"].contains(where: { !removals(merged, $0).isSubset(of: removals(incoming, $0)) })
    }

    mutating func adopt(_ list: SyncJSON, remote: Remote?) throws {
        try queuePasskeyRetirements(previous: self.list, next: list)
        var result = list
        if try captureDepartures(&result) {
            result["version"] = try result.syncNumber("version") + 1
            if remote != nil, publication != .rekey { publication = .removal }
        }
        try completePendingNotices(&result)
        listBytes = try result.syncData
        if self.remote?.record != remote?.record || self.remote?.store != remote?.store {
            localPasskeys = nil
            pendingApprovalKeys = nil
        }
        self.remote = remote
    }
}
/// One device key awaiting admin approval on a specific membership.
struct SyncPendingApprovalKey: Codable, Equatable {
    let join: String
    let kid: String
}

/// One approval tag owed a retirement: a removed passkey on one membership,
/// under the person key the tag was derived for.
struct SyncPasskeyRetirement: Codable, Equatable {
    let server: String
    let account: String
    let serverJoin: String
    let join: String
    /// The person key commitment at the removal, base64url.
    let commitment: String
    /// The removed passkey's credential ID, base64url.
    let credential: String

    var personKid: String {
        (try? SyncCrypto.kid(Data(syncEncoded: commitment, length: SyncCrypto.commitmentLength))) ?? ""
    }

    var membership: SyncApprovalMembership {
        SyncApprovalMembership(server: server, account: account, serverJoin: serverJoin, join: join, commitment: commitment)
    }

    func covers(_ departing: SyncAccount) -> Bool {
        departing.server == server && departing.account == account && departing.join == join
    }

    /// Every membership the removed passkey could have been bound to: each
    /// account with a person key that is not a plain user, unknown roles included.
    static func targets(in list: SyncJSON, credential: String) -> [Self] {
        SyncApprovalMembership.all(in: list) { $0.syncAccountRole != .user }.map {
            Self(server: $0.server, account: $0.account, serverJoin: $0.serverJoin, join: $0.join,
                 commitment: $0.commitment, credential: credential)
        }
    }
}

extension SyncVault {
    mutating func enqueue(_ tasks: [SyncPasskeyRetirement]) {
        guard !tasks.isEmpty else { return }
        var queue = passkeyRetirements ?? []
        for task in tasks where !queue.contains(task) { queue.append(task) }
        passkeyRetirements = queue
    }

    /// Retirements owed by departures that still hold their own session.
    func departedRetirements(credential: String) -> [SyncPasskeyRetirement] {
        (departures ?? [:]).keys.sorted().compactMap { key in
            guard let work = departures?[key], let scope = work.approvalScope,
                  work.access != nil || work.refresh != nil else { return nil }
            return SyncPasskeyRetirement(server: scope.server, account: scope.account, serverJoin: scope.serverJoin,
                                         join: scope.join, commitment: scope.commitment, credential: credential)
        }
    }

    /// A passkey removal record that a list brings for the first time owes
    /// its retirements. Only the recorded removal counts: an opener missing
    /// from a read, or an account leaving the list, retires nothing.
    mutating func queuePasskeyRetirements(previous: SyncJSON, next: SyncJSON) throws {
        let seen = Set(previous.mergeMap("removed").mergeRows("openers").map { $0.mergeText("id") })
        let current = SyncApprovalMembership.all(in: next) { $0.syncAccountRole != .user }
        for entry in next.mergeMap("removed").mergeRows("openers") {
            let id = entry.mergeText("id")
            guard id.hasPrefix("passkey/"), !seen.contains(id) else { continue }
            let credential = String(id.dropFirst("passkey/".count))
            guard !credential.isEmpty else { continue }
            enqueue(SyncPasskeyRetirement.targets(in: next, credential: credential))
            // One read can remove the passkey and an account this device holds.
            // That membership's departure retires the tag before it signs out.
            enqueue(SyncPasskeyRetirement.targets(in: previous, credential: credential).filter { task in
                let scope = task.server + "/" + task.account
                return (keys[scope] != nil || sessionEpochs?[scope] != nil) && !current.contains(task.membership)
            })
            // A membership that left with an earlier read is in neither list. Its
            // departure kept the scope, and retires the tag before it signs out.
            enqueue(departedRetirements(credential: credential).filter { task in
                !current.contains(task.membership)
            })
        }
    }
}
/// The registration this device sent while opening a record: the provisional
/// store credentials, the list it wrote and what follows on success. It holds
/// no passkey PRF output or assertion and no key derived from one; for an
/// app-held key, `remote.appSecret` is the transferred secret itself.
struct SyncPendingAttach: Codable, Equatable {
    let attempt: UUID
    /// The provisional remote: token, wrapping seed, record, and the version and
    /// key the PUT was made against.
    let remote: SyncVault.Remote
    let deviceID: String
    /// The list's wrap secret, from the opener's box.
    let wrapSecret: Data
    /// This device's list as it was when the PUT was built, before any later local edit.
    let local: Data
    /// The transfer rotation to start once the registration is confirmed.
    let transfer: SyncAppKeyRotation?
    // A caller's own rekey leaves its token provisional. A subsequent
    // conditional PUT naming this device is required even after a restart.
    var needsPromotion: Bool = false
}
#endif
