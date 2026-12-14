#if !os(tvOS)
import AuthenticationServices
import CryptoKit
import Foundation
import Observation

@MainActor @Observable
final class SyncStore {
    static let shared = SyncStore()

    private let persist: (SyncVault) throws -> Void
    private(set) var vault: SyncVault?

    init(vault: SyncVault? = nil, persist: @escaping (SyncVault) throws -> Void = { try $0.save() }) {
        self.vault = vault
        self.persist = persist
    }

    var canReviewAccount = false
    var identityReview: SyncAccountReview?
    var busy = false
    var acceptImport = false
    var failure: SyncFailure?
    #if DEBUG
    // Only a stage and a numeric error code. Never include URLs, request bodies or system error descriptions.
    private var activationStep: String?
    private(set) var activationDiagnostic: String?

    static func activationCode(_ step: String, error: Error) -> String {
        if let failure = error as? SyncFailure {
            if case let .server(status) = failure { return "SYNC-\(step)-HTTP\(status)" }
            return "SYNC-\(step)"
        }
        let value = error as NSError
        let type = switch value.domain {
        case ASAuthorizationError.errorDomain: "AUTH"
        case NSURLErrorDomain: "URL"
        case NSCocoaErrorDomain: "IO"
        case NSOSStatusErrorDomain: "OS"
        default: "E"
        }
        var code = "SYNC-\(step)-\(type)\(value.code)"
        if let cause = value.userInfo[NSUnderlyingErrorKey] as? NSError, cause.code != value.code {
            code += "/\(cause.code)"
        }
        return code
    }
    #endif
    var incomingLink: String?
    var recoveryCode: String?
    var succeeded = false

    var enabled: Bool { vault?.remote != nil }
    var servers: [SyncJSON] { (try? vault?.list.syncObjects("servers")) ?? [] }
    var devices: [SyncJSON] { (try? vault?.list.syncObjects("devices")) ?? [] }
    var hasRecovery: Bool {
        (try? vault?.list.syncObjects("openers").contains { $0["type"] as? String == "recovery" }) == true
    }

    func load() throws {
        if vault == nil { vault = try SyncVault.load() }
    }

    func run(_ operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        #if DEBUG
        activationStep = nil
        activationDiagnostic = nil
        #endif
        failure = nil
        succeeded = false
        defer { busy = false }
        do {
            try load()
            try await operation()
            succeeded = true
        } catch is CancellationError {
            return
        } catch {
            #if DEBUG
            if let activationStep { activationDiagnostic = Self.activationCode(activationStep, error: error) }
            #endif
            failure = error as? SyncFailure ?? .unavailable
        }
    }

    func save(_ state: SyncVault) throws {
        try persist(state)
        vault = state
    }

    func markActivation(_ step: String?) {
        #if DEBUG
        activationStep = step
        #endif
    }

    func enable(at base: String) async throws {
        markActivation("01")
        guard var state = vault, state.remote == nil else { throw SyncFailure.changed }
        guard base == SyncServices.selected.store else { throw SyncFailure.identity }
        let transport = try SyncTransport(base)
        markActivation("02")
        let options = try await transport.request("POST", "/v1/records/options", body: [:])
        markActivation("03")
        let creationPath = try SyncTransport.creationPath(options)
        let id = try options.syncBytes("record_id", 16)
        let challenge = try options.syncString("challenge")
        let secret = try Data.syncRandom()
        let signing = try SyncCrypto.appKey(secret)
        let point = signing.publicKey.x963Representation
        let proof = Data("silo-sync-v1.opener.\(challenge).\(id.syncEncoded)".utf8)
        let remote = try SyncVault.Remote(store: base, record: id, token: .syncRandom(),
                                          wrappingKey: P256.KeyAgreement.PrivateKey().rawRepresentation,
                                          listKey: .syncRandom(), epoch: 1, version: 1, appSecret: secret)
        var list = try state.list
        let wrapSecret = try list.syncBytes("wrap_secret", 32)
        markActivation("04")
        let (opener, registration) = try remote.makeOpener(
            type: "app-key", id: point.syncHash.prefix(16).syncEncoded, secret: secret, wrapSecret: wrapSecret,
            proof: ["challenge": challenge, "public_key": point.syncEncoded,
                    "sig": signing.signature(for: proof).rawRepresentation.syncEncoded], device: state.id)
        markActivation("05")
        var devices = try list.syncObjects("devices")
        let own = devices.first { $0["id"] as? String == state.id }
        devices.removeAll { $0["id"] as? String == state.id }
        devices.append(try remote.device(state.id, current: own))
        list["devices"] = devices
        list["openers"] = [opener]
        list["version"] = try list.syncNumber("version") + 1
        markActivation("06")
        let body: SyncJSON = try ["record_id": id.syncEncoded, "opener": registration, "sealed_list": remote.seal(list),
                                  "device": remote.deviceCopy(wrapSecret)]
        markActivation("07")
        let created = try await Self.createRecord(at: base, challenge: options.syncBytes("challenge"),
                                                  body: body) { request in
            try await transport.request("POST", creationPath, body: request)
        }
        markActivation("08")
        guard try created.syncBytes("record_id", 16) == id, try created.syncNumber("version") == 1,
              try created.syncNumber("key_epoch") == 1 else { throw SyncFailure.identity }
        markActivation("09")
        try state.adopt(list, remote: remote)
        markActivation("10")
        try save(state)
        markActivation(nil)
    }

    func refresh(force: Bool = false, settle: Bool = true) async throws {
        guard var state = vault, let remote = state.remote else { return }
        var headers = remote.headers
        if !force { headers["If-None-Match"] = "\"\(remote.version)\"" }
        let response = try await SyncTransport(remote.store).request("GET", remote.path, headers: headers)
        if response.isEmpty {
            if settle { try await rekey() }
            return
        }
        let (updated, list) = try remote.open(response, secret: state.list.syncBytes("wrap_secret", 32))
        guard try list.syncObjects("devices").contains(where: {
            $0["id"] as? String == state.id && $0["token_hash"] as? String == remote.token.syncHash.syncEncoded
        }) else { throw SyncFailure.changed }
        try state.adopt(list, remote: updated)
        try save(state)
        if settle { try await rekey() }
    }

    /// Apply only the specific edit to the newest authenticated snapshot.
    /// On a concurrent write, replay the operation after rechecking its
    /// account/join preconditions and rebuilding wraps under the current epoch.
    func edit(revoking: Bool = false, _ apply: (inout SyncJSON, SyncVault) throws -> SyncJSON) async throws {
        try await rekey()
        for attempt in 0..<4 {
            if attempt > 0 { try await refresh(force: true) }
            guard var state = vault else { throw SyncFailure.storage }
            var list = try state.list
            var body = try apply(&list, state)
            list["version"] = try list.syncNumber("version") + 1
            if var remote = state.remote {
                body["sealed_list"] = try remote.seal(list, revoking: revoking)
                do {
                    let result = try await SyncTransport(remote.store).request("PUT", remote.path,
                                                                                headers: remote.headerForWrite, body: body)
                    guard try result.syncNumber("version") == remote.version + 1 else { throw SyncFailure.changed }
                    remote.version += 1
                } catch SyncFailure.server(412) { continue }
                state.remote = remote
            } else {
                _ = try SyncListCodec.pad(list.syncData, revoking: revoking)
            }
            try state.adopt(list, remote: state.remote)
            try save(state)
            return
        }
        throw SyncFailure.changed
    }

    struct RecoveryDraft {
        let record: Data
        let protected: Bool
        let key: Data
        let item: String
    }

    func prepareRecovery(password: String) throws -> RecoveryDraft {
        guard let remote = vault?.remote else { throw SyncFailure.changed }
        let raw = try Data.syncRandom()
        let normalized = password.precomposedStringWithCanonicalMapping
        guard password.isEmpty || (!normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                                   normalized.utf8.count <= 1024) else { throw SyncFailure.malformed }
        let version = password.isEmpty ? "v1" : "v2"
        let suffix = remote.store == SyncPlatform.hosted ? "" : "." + Data(remote.store.utf8).syncEncoded
        let item = "silo-recovery-\(version).\(remote.record.syncEncoded).\(raw.syncEncoded)\(suffix)"
        return RecoveryDraft(record: remote.record, protected: !password.isEmpty, key: raw, item: item)
    }

    func addRecovery(password: String, replacing: Bool = false, draft: RecoveryDraft? = nil) async throws {
        let preview = try draft ?? prepareRecovery(password: password)
        guard let remote = vault?.remote, hasRecovery == replacing, preview.record == remote.record,
              preview.protected == !password.isEmpty else { throw SyncFailure.changed }
        let raw = preview.key
        let id = try Data.syncRandom(16)
        let secret = try await Task.detached {
            try password.isEmpty ? raw : SyncCrypto.recoverySecret(raw, record: remote.record, password: password)
        }.value
        let token = SyncCrypto.derive(secret, remote.record, "silo-sync-v1.recovery.token")
        if replacing {
            guard let previous = try vault?.list.syncObjects("openers").first(where: {
                $0["type"] as? String == "recovery"
            }) else { throw SyncFailure.changed }
            try await rekey(opener: "recovery/" + previous.syncString("id")) { rotated, wrapping in
                try rotated.makeOpener(type: "recovery", id: id.syncEncoded, secret: secret, wrapSecret: wrapping,
                                        proof: ["token_hash": token.syncHash.syncEncoded])
            }
        } else {
            try await edit { list, state in
                var openers = try list.syncObjects("openers")
                guard let current = state.remote, !openers.contains(where: { $0["type"] as? String == "recovery" })
                else { throw SyncFailure.changed }
                let (entry, registration) = try current.makeOpener(
                    type: "recovery", id: id.syncEncoded, secret: secret, wrapSecret: list.syncBytes("wrap_secret", 32),
                    proof: ["token_hash": token.syncHash.syncEncoded])
                openers.append(entry)
                list["openers"] = openers
                return ["add_openers": [registration]]
            }
        }
        recoveryCode = preview.item
    }

    func recover(item: String, password: String) async throws {
        let parts = item.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ".")
        guard canReceiveDevice,
              [3, 4].contains(parts.count), ["silo-recovery-v1", "silo-recovery-v2"].contains(parts[0])
        else { throw SyncFailure.malformed }
        let id = try Data(syncEncoded: parts[1], length: 16)
        let raw = try Data(syncEncoded: parts[2], length: 32)
        let secret = try await Task.detached {
            try parts[0] == "silo-recovery-v1" ? raw : SyncCrypto.recoverySecret(raw, record: id, password: password)
        }.value
        let base = try parts.count == 4 ? String(decoding: Data(syncEncoded: parts[3]), as: UTF8.self) : SyncPlatform.hosted
        guard base == SyncServices.selected.store else { throw SyncFailure.identity }
        let transport = try SyncTransport(base)
        let token = SyncCrypto.derive(secret, id, "silo-sync-v1.recovery.token")
        let device = try Data.syncRandom()
        let record = try await transport.request("POST", "/v1/records/" + id.syncEncoded + "/open-recovery",
            headers: ["Sync-Recovery-Token": token.syncEncoded], body: ["device": ["token_hash": device.syncHash.syncEncoded]])
        try await attach(transport, record: record, id: id, device: device, secret: secret, type: "recovery")
    }

    func attach(_ transport: SyncTransport, record: SyncJSON, id: Data, device: Data,
                secret: Data, type: String, credential: String? = nil) async throws {
        guard var state = vault, canReceiveDevice else { throw SyncFailure.changed }
        let provisional = SyncVault.Remote(store: transport.base, record: id, token: device,
                                           wrappingKey: P256.KeyAgreement.PrivateKey().rawRepresentation,
                                           listKey: Data(), epoch: 0, version: 0)
        var response = record
        for _ in 0..<4 {
            guard let opener = try response.syncObjects("openers").first(where: {
                $0["type"] as? String == type && (credential == nil || $0["id"] as? String == credential)
            }) else { throw SyncFailure.identity }
            let boxKey = SyncCrypto.derive(secret, id, "silo-sync-v1.opener." + type)
            let box = try SyncCrypto.open(opener.syncBytes("box", 157), key: boxKey, aad: Data("silo-sync-v1.opener-key".utf8))
            let pair = try P256.KeyAgreement.PrivateKey(rawRepresentation: box.prefix(32))
            guard pair.publicKey.x963Representation == box.dropFirst(32).prefix(65) else { throw SyncFailure.identity }
            let wrapSecret = Data(box.suffix(32))
            var (remote, list) = try provisional.open(response, secret: wrapSecret, opener: pair,
                                                       wrapped: opener.syncBytes("wrapped", 125))
            let openerID = try opener.syncString("id")
            guard try list.syncObjects("openers").contains(where: {
                $0["type"] as? String == type && $0["id"] as? String == openerID &&
                    $0["public_key"] as? String == pair.publicKey.x963Representation.syncEncoded
            }) else { throw SyncFailure.identity }
            if hasLocalData { list = try SyncMerge.importLocal(local: state.list, remote: list) }
            var devices = try list.syncObjects("devices")
            if devices.contains(where: { $0["id"] as? String == state.id }) {
                state.id = try Data.syncRandom(16).syncEncoded
            }
            devices.append(try remote.device(state.id))
            list["devices"] = devices
            list["version"] = try list.syncNumber("version") + 1
            do {
                let result = try await transport.request("PUT", remote.path, headers: remote.headerForWrite,
                    body: ["sealed_list": remote.seal(list), "add_devices": [remote.deviceCopy(wrapSecret)]])
                guard try result.syncNumber("version") == remote.version + 1 else { throw SyncFailure.changed }
                remote.version += 1
            } catch SyncFailure.server(412) {
                response = try await transport.request("GET", provisional.path, headers: provisional.headers)
                continue
            }
            try state.adopt(list, remote: remote)
            try save(state)
            acceptImport = false
            return
        }
        throw SyncFailure.changed
    }

    func delete(stop: Bool = false, keepKeys: Bool = true) async throws {
        guard var state = vault, let remote = state.remote else { throw SyncFailure.changed }
        var list = try state.list
        if stop {
            var servers = try list.syncObjects("servers")
            for i in servers.indices {
                var accounts = try servers[i].syncObjects("accounts")
                for j in accounts.indices {
                    accounts[j]["uses_profiles"] = false
                    for field in ["profile_selection", "profile_matches", "profile_deletions", "profile_detach", "profile_base_version"] {
                        accounts[j][field] = nil
                    }
                    if !keepKeys {
                        accounts[j]["person_key"] = nil
                        accounts[j]["person_public_key"] = nil
                    }
                }
                servers[i]["accounts"] = accounts
            }
            list["profiles"] = ["items": [SyncJSON](), "version": 0] as SyncJSON
            list["servers"] = servers
            if !keepKeys { state.keys = [:]; state.sessionEpochs = nil }
        }
        try await SyncTransport(remote.store).request("DELETE", remote.path, headers: remote.headers)
        list["devices"] = [SyncJSON]()
        list["openers"] = [SyncJSON]()
        list["apps"] = [SyncJSON]()
        list["wrap_secret"] = try Data.syncRandom().syncEncoded
        state.pendingPersonKeys = nil
        state.skippedOpeners = nil
        state.tvOffers = nil
        recoveryCode = nil
        try state.adopt(list, remote: nil)
        try save(state)
    }
}
#endif
