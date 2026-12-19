#if !os(tvOS)
import Foundation

/// The keychain holds an installation key. The file is one atomic encrypted
/// snapshot of the list, its store credentials and the local signing keys.
/// No device signing key or session is included in the uploaded list.
struct SyncVault: Codable {
    struct Remote: Codable {
        // Record URLs and list format remain unchanged for v2. Sizes here
        // are the ML-KEM-768 ciphertext or seed + public key, plus AEAD.
        static let wrappedLength = 1088 + 12 + 32 + 16
        static let openerLength = 12 + 64 + 1184 + 32 + 16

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
        var wrapping: SyncKEMKey {
            get throws { try .init(seed: wrappingKey) }
        }

        func seal(_ list: SyncJSON, revoking: Bool = false) throws -> String {
            try sealAdmitted(SyncListCodec.admitted(list, revoking: revoking))
        }

        func sealAdmitted(_ padded: Data) throws -> String {
            try SyncCrypto.seal(padded, key: listKey, aad: SyncCrypto.aad("list", record, epoch)).syncEncoded
        }

        func open(_ response: SyncJSON, secret: Data, opener: SyncKEMKey? = nil,
                  wrapped: Data? = nil) throws -> (Remote, SyncJSON) {
            let number = try response.syncNumber("version")
            let next = try response.syncNumber("key_epoch")
            guard number > 0, next > 0, try response.syncBytes("record_id", 16) == record,
                  number >= version, next >= epoch else { throw SyncFailure.changed }
            let key = try SyncCrypto.unseal(wrapped ?? response.syncBytes("device_wrapped", Self.wrappedLength), with: opener ?? wrapping,
                                            salt: record, wrap: (secret, next))
            guard key.count == 32, next != epoch || key == listKey else { throw SyncFailure.identity }
            let body = try response.syncBytes("sealed_list")
            guard [65_536, 131_072].contains(body.count) else { throw SyncFailure.unsupported }
            let json = try SyncListCodec.unpad(SyncCrypto.open(body, key: key, aad: SyncCrypto.aad("list", record, next)))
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

        /// A passkey check and a restore both have to open the authenticated
        /// list through this exact opener. Neither step registers a device.
        func openWithOpener(_ response: SyncJSON, secret: Data, type: String,
                            credential: String? = nil) throws -> (Remote, SyncJSON) {
            let matches = try response.syncObjects("openers").filter {
                $0["type"] as? String == type && (credential == nil || $0["id"] as? String == credential)
            }
            guard matches.count == 1, let opener = matches.first,
                  credential != nil || type == "recovery" else { throw SyncFailure.identity }
            let openerID = try opener.syncString("id")
            let boxKey = SyncCrypto.derive(secret, record, "silo-sync-v2.opener." + type)
            let box = try SyncCrypto.open(opener.syncBytes("box", Self.openerLength), key: boxKey,
                                          aad: Data("silo-sync-v1.opener-key".utf8))
            let pair = try SyncKEMKey(seed: Data(box.prefix(64)))
            guard pair.publicKey == box.dropFirst(64).prefix(1184) else { throw SyncFailure.identity }
            let (remote, list) = try open(response, secret: Data(box.suffix(32)), opener: pair,
                                          wrapped: opener.syncBytes("wrapped", Self.wrappedLength))
            guard try list.syncObjects("openers").contains(where: {
                $0["type"] as? String == type && $0["id"] as? String == openerID &&
                    $0["public_key"] as? String == pair.publicKey.syncEncoded
            }) else { throw SyncFailure.identity }
            return (remote, list)
        }

        func device(_ id: String, current: SyncJSON? = nil, kind: String = "phone") throws -> SyncJSON {
            var object = current ?? ["id": id, "name": SyncPlatform.name, "added_at": SyncPlatform.now,
                                     "kind": kind, "platform": SyncPlatform.id, "keys": [SyncJSON]()]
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
            let pair = try SyncKEMKey()
            let point = pair.publicKey
            let wrapping = SyncCrypto.derive(secret, record, "silo-sync-v2.opener.\(type)")
            let box = try SyncCrypto.seal(pair.seed + point + wrapSecret, key: wrapping,
                                          aad: Data("silo-sync-v1.opener-key".utf8))
            let wrapped = try SyncCrypto.wrap(listKey, for: point, record: record, epoch: epoch, secret: wrapSecret)
            var entry: SyncJSON = ["type": type, "id": id, "added_at": SyncPlatform.now, "public_key": point.syncEncoded]
            entry["device"] = device
            let store: SyncJSON = ["type": type, "id": id, "box": box.syncEncoded, "wrapped": wrapped.syncEncoded,
                                   type == "app-key" ? "app_key" : type: proof]
            return (entry, store)
        }
    }

    var id: String
    var remote: Remote?
    var listBytes: Data
    var keys = [String: SyncDeviceKey]()
    var pending = [String: Data]()
    // nil means the cached list is clean. Pending changes survive a
    // process exit and are merged with concurrent edits before publication.
    enum Publication: String, Codable { case ordinary, removal }
    var publication: Publication?
    var uncertainDelete: Int?
    var pendingRecovery: SyncPendingRecovery?
    // Kept only in the encrypted local snapshot. Never upload private passkey labels.
    var passkeyNotes: [String: SyncPasskeyNote]?
    var pendingPasskeyApprovals: [String: Set<String>]?
    var passkeyRetirements: Set<SyncPasskeyRetirement>?
    var approvalServers: Set<String>?
    var pendingAdminCredential: String?
    var pendingIntroductions: [String: SyncIntroduction]?
    var backupReminder: SyncBackupReminder?
    var restoration: [String: SyncRestoreResult]?
    var skippedOpeners: [String]?
    var departures: [String: SyncDeparture]?
    var sessionEpochs: [String: UUID]?
    // Suggestions for a fresh enrollment. These never enter listBytes.
    // An empty array keeps other logins unchecked until activation succeeds.
    var previousLogins: [SyncPreviousLogin]?
    var enrollmentIssues: [String: SyncEnrollmentIssue]?
    var unverified: [String: String]?
    var replacements: [String: SyncReplacement]?
    var revocationChecks: [String: String]?
    var keyChecks: [String: String]?
    mutating func requireKeyCheck(_ scope: String, join: String) {
        if keyChecks == nil { keyChecks = [:] }
        keyChecks?[scope] = join
    }

    var pendingPersonKeys: [String: Data]?
    var legacyTVReviews: Set<String>?
    var lostDeviceReviews: [String: SyncLostDeviceReview]?
    var tvOffers: [String: SyncTVOffer]?
    var tvPendingReaders: [String: Data]?
    var tvReservations: [String: Data]?
    var tvSealedEntries: [String: Data]?
    var tvNotes: [String: Data]?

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

    // A P-256 scalar and an ML-DSA seed are both 32 bytes. Only a snapshot
    // authenticated with this header may be decoded as a current vault.
    private static let snapshotHeader = Data("org.siloserver.silo.sync.local.v2".utf8)

    func snapshot(key: Data) throws -> Data {
        try Self.snapshotHeader + SyncCrypto.seal(JSONEncoder().encode(self), key: key, aad: Self.snapshotHeader)
    }

    static func openSnapshot(_ bytes: Data, key: Data) throws -> Self {
        guard bytes.starts(with: snapshotHeader) else { throw SyncFailure.legacySync }
        let data = try SyncCrypto.open(Data(bytes.dropFirst(snapshotHeader.count)), key: key, aad: snapshotHeader)
        return try JSONDecoder().decode(Self.self, from: data)
    }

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

    @MainActor static func load() throws -> Self {
        try load(at: file(), key: localKey(create: false))
    }

    @MainActor static func load(at path: URL, key readKey: @autoclosure () throws -> Data) throws -> Self {
        let bytes: Data
        do { bytes = try Data(contentsOf: path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return try fresh() }
        let key = try readKey()
        if !bytes.starts(with: snapshotHeader) {
            let logins = try SyncPreviousLogin.read(bytes, key: key)
            var state = try fresh()
            state.previousLogins = logins
            // Both files live in the backup-excluded vault directory. After
            // an interrupted migration, only reuse an identical archive.
            let archive = path.appendingPathExtension("v1")
            do {
                guard try Data(contentsOf: archive) == bytes else { throw SyncFailure.storage }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                try bytes.write(to: archive, options: writeOptions)
                guard try Data(contentsOf: archive) == bytes else { throw SyncFailure.storage }
            }
            try state.save(at: path, key: key)
            return state
        }
        let state = try openSnapshot(bytes, key: key)
        RouteIndex(state).write(to: path.appendingPathExtension("routes"))
        return state
    }

    static func fresh() throws -> Self {
        let empty = [SyncJSON]()
        let list: SyncJSON = [
            "format": 1, "version": 1, "wrap_secret": try Data.syncRandom().syncEncoded,
            "servers": empty, "profiles": ["version": 0, "items": empty] as SyncJSON,
            "devices": empty, "apps": empty, "openers": empty,
            "removed": ["servers": empty, "accounts": empty, "profiles": empty,
                        "devices": empty, "apps": empty, "openers": empty]
        ]
        return try Self(id: Data.syncRandom(16).syncEncoded, listBytes: list.syncData)
    }

    func save() throws {
        let path = try Self.file()
        try save(at: path, key: Self.localKey(create: !FileManager.default.fileExists(atPath: path.path)))
    }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtection]
        #else
        [.atomic]
        #endif
    }

    private func save(at path: URL, key: Data) throws {
        let bytes = try snapshot(key: key)
        // Invalidate first. A failed write or interrupted replacement must
        // never leave an old index authorizing a newly bound session.
        let index = path.appendingPathExtension("routes")
        do { try FileManager.default.removeItem(at: index) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
        try bytes.write(to: path, options: Self.writeOptions)
        RouteIndex(self).write(to: index)
    }

    mutating func adopt(_ list: SyncJSON, remote: Remote?) throws {
        var result = list
        if try captureDepartures(&result) {
            result["version"] = try result.syncNumber("version") + 1
            if remote != nil { publication = .removal }
        }
        try completePendingNotices(&result)
        if remote == nil || self.remote?.record != remote?.record || self.remote?.store != remote?.store {
            lostDeviceReviews = nil
        }
        reconcileBackupMetadata(in: result, remote: remote)
        try reconcilePasskeyApprovals(in: result, remote: remote)
        if var previous = previousLogins {
            let current = try SyncAccount.all(result.syncObjects("servers"))
            previous.removeAll { login in
                current.contains { $0.server == login.server && $0.account == login.account }
            }
            previousLogins = previous.isEmpty && remote != nil ? nil : previous
        }
        listBytes = try result.syncData
        self.remote = remote
    }
}
#endif
