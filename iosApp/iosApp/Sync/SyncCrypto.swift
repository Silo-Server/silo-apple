import CommonCrypto
import CryptoKit
import Foundation

enum SyncFailure: Error, Equatable {
    case malformed, tooLarge, unsupported, identity, storage, unavailable, approvalRequired, changed, cancelled, pairExpired
    case signatureInvalid, serverKeyChanged, personKeyConflict
    case sessionCannotManageKeys, primaryRequired, profilePINRequired
    case providerUnavailable, providerRenewal, providerDenied, renewSignIn, approvalDenied, appCheckRequired
    case serviceMismatch, diagnosticsCleanup
    case server(Int)
}

typealias SyncJSON = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func syncString(_ key: String) throws -> String {
        guard let value = self[key] as? String, !value.isEmpty else { throw SyncFailure.malformed }
        return value
    }

    func syncBytes(_ key: String, _ length: Int? = nil) throws -> Data {
        try Data(syncEncoded: syncString(key), length: length)
    }

    func syncObjects(_ key: String) throws -> [SyncJSON] {
        guard let result = self[key] as? [SyncJSON] else { throw SyncFailure.malformed }
        return result
    }

    func syncNumber(_ key: String) throws -> Int {
        guard let value = self[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              let integer = Int(exactly: value.doubleValue),
              (0...9_007_199_254_740_991).contains(integer) else { throw SyncFailure.malformed }
        return integer
    }

    var syncData: Data {
        get throws { try JSONSerialization.data(withJSONObject: self, options: [.withoutEscapingSlashes, .sortedKeys]) }
    }
}

extension Data {
    var syncEncoded: String {
        base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }

    init(syncEncoded value: String, length: Int? = nil) throws {
        let encoded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded + padding),
              length == nil || data.count == length, data.syncEncoded == value else { throw SyncFailure.malformed }
        self = data
    }

    var syncHash: Data { Data(SHA256.hash(data: self)) }

    static func syncRandom(_ length: Int = 32) throws -> Data {
        var bytes = Data(count: length)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, length, $0.baseAddress!) }
        guard status == errSecSuccess else { throw SyncFailure.unavailable }
        return bytes
    }

    var syncObject: SyncJSON {
        get throws {
            guard let object = try JSONSerialization.jsonObject(with: self) as? SyncJSON else { throw SyncFailure.malformed }
            return object
        }
    }

    static func syncBE<T: FixedWidthInteger>(_ value: T) -> Data {
        Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

/// Silo Sync v2 (protocol/cryptography.md). Signing is ML-DSA-44 and sealing
/// to a public key is ML-KEM-768, both through `SyncPQ`. Everything
/// symmetric stays on CryptoKit. One version and one suite set: a peer
/// that offers anything else is unsupported, never retried under v1.
enum SyncCrypto {
    static let protocolName = "silo-sync-v2"
    static let signatureSuite = "ML-DSA-44-SHA256-KID"
    static let replySuite = "MLKEM768-HKDF-SHA256-AES256GCM"
    static let approvalSuite = "ML-DSA-44-PASSKEY-APPROVAL-V1"

    static let seedLength = 32
    static let commitmentLength = 32
    static let verificationKeyLength = 1312
    static let signatureLength = 1312 + 2420
    static let kemSeedLength = 64
    static let kemPublicKeyLength = 1184
    static let kemCiphertextLength = 1088
    /// E (1088) || nonce (12) || list key (32) || tag (16).
    static let wrappedLength = 1088 + 12 + 32 + 16
    /// nonce (12) || ML-KEM seed (64) || wrapping public key (1184) || wrap secret (32) || tag (16).
    static let boxLength = 12 + 64 + 1184 + 32 + 16

    static func derive(_ secret: Data, _ salt: Data, _ label: String) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt,
                              info: Data(label.utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    /// The list's additional data. Its label is unchanged in v2.
    static func listAAD(_ record: Data, _ epoch: Int) -> Data {
        epochAAD("silo-sync-v1.list", record, epoch)
    }

    /// A wrapped list key's additional data.
    static func wrapAAD(_ record: Data, _ epoch: Int) -> Data {
        epochAAD("silo-sync-v2.wrap", record, epoch)
    }

    private static func epochAAD(_ label: String, _ record: Data, _ epoch: Int) -> Data {
        Data(label.utf8) + Data([0]) + record + .syncBE(UInt64(epoch))
    }

    static func seal(_ bytes: Data, key: Data, aad: Data) throws -> Data {
        guard let sealed = try AES.GCM.seal(bytes, using: SymmetricKey(data: key), authenticating: aad).combined
        else { throw SyncFailure.malformed }
        return sealed
    }

    static func open(_ bytes: Data, key: Data, aad: Data) throws -> Data {
        try AES.GCM.open(.init(combined: bytes), using: SymmetricKey(data: key), authenticating: aad)
    }

    /// FIPS 203 section 7.2: the right length, and every packed coefficient
    /// already reduced mod q. `SyncPQ` checks this again before encapsulating.
    static func isKEMPublicKey(_ key: Data) -> Bool {
        let bytes = [UInt8](key)
        guard bytes.count == kemPublicKeyLength else { return false }
        var i = 0
        while i < bytes.count - 32 {
            let first = Int(bytes[i]) | (Int(bytes[i + 1]) & 15) << 8
            let second = Int(bytes[i + 1]) >> 4 | Int(bytes[i + 2]) << 4
            if first >= 3329 || second >= 3329 { return false }
            i += 3
        }
        return true
    }

    /// A wrapping or reply public key read from the list, a frame or a link.
    static func kemPublicKey(_ encoded: String) throws -> Data {
        let key = try Data(syncEncoded: encoded, length: kemPublicKeyLength)
        guard isKEMPublicKey(key) else { throw SyncFailure.malformed }
        return key
    }

    /// Sealing to a public key: `E || nonce || ciphertext`, with
    /// `K = KDF(Z || E || P || S, salt, label)`.
    static func seal(_ plaintext: Data, to recipient: Data, salt: Data, label: String,
                     secret: Data = Data(), aad: Data = Data()) throws -> Data {
        guard isKEMPublicKey(recipient) else { throw SyncFailure.malformed }
        let (shared, ciphertext) = try SyncPQ.mlkem768Encapsulate(publicKey: recipient)
        guard shared.count == 32, ciphertext.count == kemCiphertextLength else { throw SyncFailure.malformed }
        let key = derive(shared + ciphertext + recipient + secret, salt, label)
        return try ciphertext + seal(plaintext, key: key, aad: aad)
    }

    /// The list key wrapped to a device or opener (list.md).
    static func wrap(_ key: Data, for recipient: Data, record: Data, epoch: Int, secret: Data) throws -> Data {
        guard key.count == 32, secret.count == 32, record.count == 16 else { throw SyncFailure.malformed }
        return try seal(key, to: recipient, salt: record, label: "silo-sync-v2.wrap", secret: secret,
                        aad: wrapAAD(record, epoch))
    }

    /// Opens a sealed reply (no `wrap`) or a wrapped list key. A wrong length
    /// or a failed tag throws. Nothing falls back to another algorithm.
    static func unseal(_ box: Data, with key: SyncKEMKey, salt: Data,
                       wrap: (secret: Data, epoch: Int)? = nil) throws -> Data {
        if let wrap {
            guard box.count == wrappedLength, wrap.secret.count == 32, salt.count == 16 else { throw SyncFailure.malformed }
        } else {
            guard box.count >= kemCiphertextLength + 12 + 16 else { throw SyncFailure.malformed }
        }
        let ciphertext = Data(box.prefix(kemCiphertextLength))
        let shared = try SyncPQ.mlkem768Decapsulate(seed: key.seed, ciphertext: ciphertext)
        guard shared.count == 32 else { throw SyncFailure.malformed }
        let input = shared + ciphertext + key.publicKey + (wrap?.secret ?? Data())
        let label = wrap == nil ? "silo-sync-v2.reply" : "silo-sync-v2.wrap"
        return try open(Data(box.dropFirst(kemCiphertextLength)), key: derive(input, salt, label),
                        aad: wrap.map { wrapAAD(salt, $0.epoch) } ?? Data())
    }

    /// Base64url of the first 16 bytes of SHA-256 over the 32-byte commitment.
    static func kid(_ commitment: Data) -> String {
        commitment.syncHash.prefix(16).syncEncoded
    }

    /// A signature field is `VK || ML-DSA-44 signature`. Its key must hash to
    /// the expected commitment, and the signature must verify by that key.
    static func verify(_ signature: Data, of message: Data, by commitment: Data) -> Bool {
        guard commitment.count == commitmentLength, signature.count == signatureLength else { return false }
        let key = Data(signature.prefix(verificationKeyLength))
        guard sameBytes(key.syncHash, commitment) else { return false }
        return SyncPQ.mldsa44Verify(publicKey: key, message: message, signature: Data(signature.dropFirst(verificationKeyLength)))
    }

    static func sameBytes(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// The app-held key's signing key, from the app-held secret.
    static func appKey(_ secret: Data) throws -> SyncSigningKey {
        guard secret.count == 32 else { throw SyncFailure.malformed }
        return try SyncSigningKey(seed: derive(secret, Data(), "silo-sync-v2.app-key.sign"))
    }

    /// The key whose commitment the store saves as a passkey's `pq_key`.
    static func passkeyKey(_ prf: Data, record: Data) throws -> SyncSigningKey {
        guard prf.count == 32, record.count == 16 else { throw SyncFailure.malformed }
        return try SyncSigningKey(seed: derive(prf, record, "silo-sync-v2.passkey.sign"))
    }

    /// `silo-sync-v2.passkey.open.<challenge>.<record ID>.<credential ID>.<device token_hash>`.
    static func passkeyOpenProof(_ prf: Data, record: Data, challenge: String, credential: String,
                                 tokenHash: String) throws -> Data {
        let input = "\(protocolName).passkey.open.\(challenge).\(record.syncEncoded).\(credential).\(tokenHash)"
        return try passkeyKey(prf, record: record).sign(Data(input.utf8))
    }

    static func recoverySecret(_ secret: Data, record: Data, password: String) throws -> Data {
        let normalized = password.precomposedStringWithCanonicalMapping
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, normalized.utf8.count <= 1024
        else { throw SyncFailure.malformed }
        let salt = Data("silo-sync-v2.recovery.password\0".utf8) + record + secret
        var output = [UInt8](repeating: 0, count: 32)
        let status = normalized.withCString { pointer in
            salt.withUnsafeBytes { bytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pointer, normalized.utf8.count,
                                      bytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                      CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &output, 32)
            }
        }
        guard status == kCCSuccess else { throw SyncFailure.unavailable }
        return Data(output)
    }
}

/// An ML-DSA-44 signing key. Only the 32-byte seed is ever stored. The
/// verification key is regenerated from it and travels with each signature.
struct SyncSigningKey {
    let seed: Data
    let verificationKey: Data

    init(seed: Data) throws {
        guard seed.count == SyncCrypto.seedLength else { throw SyncFailure.malformed }
        let key = try SyncPQ.mldsa44PublicKey(seed: seed)
        guard key.count == SyncCrypto.verificationKeyLength else { throw SyncFailure.malformed }
        self.seed = seed
        verificationKey = key
    }

    static func generate() throws -> Self { try Self(seed: .syncRandom(SyncCrypto.seedLength)) }

    /// The public signing identity, `SHA-256(VK)`.
    var commitment: Data { verificationKey.syncHash }
    var kid: String { SyncCrypto.kid(commitment) }

    /// `VK || signature`, 3,732 bytes, with fresh signing randomness.
    func sign(_ message: Data) throws -> Data {
        let signature = try SyncPQ.mldsa44Sign(seed: seed, message: message)
        guard signature.count == SyncCrypto.signatureLength - SyncCrypto.verificationKeyLength
        else { throw SyncFailure.malformed }
        return verificationKey + signature
    }
}

/// An ML-KEM-768 key for a sealed reply or a wrapped list key. Only the
/// 64-byte seed `d || z` is stored; the public key is regenerated from it.
struct SyncKEMKey {
    let seed: Data
    let publicKey: Data

    init(seed: Data) throws {
        guard seed.count == SyncCrypto.kemSeedLength else { throw SyncFailure.malformed }
        let key = try SyncPQ.mlkem768PublicKey(seed: seed)
        guard SyncCrypto.isKEMPublicKey(key) else { throw SyncFailure.malformed }
        self.seed = seed
        publicKey = key
    }

    static func generate() throws -> Self { try Self(seed: .syncRandom(SyncCrypto.kemSeedLength)) }
}

/// A signing key unique to one account on this installation. Its seed lives
/// only in the local vault, which is encrypted under the installation key held
/// in the keychain and written with complete file protection on iOS. No
/// platform API keeps an ML-DSA-44 key inside the Secure Enclave.
struct SyncDeviceKey: Codable {
    private let seed: Data

    init() throws {
        seed = try .syncRandom(SyncCrypto.seedLength)
    }

    private var key: SyncSigningKey { get throws { try SyncSigningKey(seed: seed) } }

    /// The device key's 32-byte commitment, sent as `device_key`.
    var commitment: Data { get throws { try key.commitment } }
    var kid: String { get throws { try key.kid } }

    func sign(_ bytes: Data) throws -> Data { try key.sign(bytes) }
}

/// Admin device approval (cryptography.md). Each server, account and person
/// key gets its own tag and signing key. Neither the PRF output nor the
/// credential ID ever goes to a Silo server.
struct SyncPasskeyApproval {
    let server: String
    let account: String
    let personKid: String

    init(server: String, account: String, personKid: String) throws {
        guard !server.isEmpty, !account.isEmpty, (try? Data(syncEncoded: personKid, length: 16)) != nil
        else { throw SyncFailure.malformed }
        self.server = server
        self.account = account
        self.personKid = personKid
    }

    private var scope: String {
        [Data(server.utf8).syncEncoded, Data(account.utf8).syncEncoded, personKid].joined(separator: ".")
    }

    /// Recomputable without the passkey, so a lost passkey can be retired.
    func tag(credential: Data) throws -> String {
        guard (1...1023).contains(credential.count) else { throw SyncFailure.malformed }
        return (Data("\(SyncCrypto.protocolName).admin.tag.\(scope).".utf8) + credential).syncHash.syncEncoded
    }

    private func key(prf: Data, record: Data) throws -> SyncSigningKey {
        guard prf.count == 32, record.count == 16 else { throw SyncFailure.malformed }
        return try SyncSigningKey(seed: SyncCrypto.derive(prf, record, "\(SyncCrypto.protocolName).admin.sign.\(scope)"))
    }

    /// The body of `PUT /auth/keys/passkey-approval` that binds this passkey.
    func binding(credential: Data, prf: Data, record: Data) throws -> SyncJSON {
        ["person_key_id": personKid, "tag": try tag(credential: credential),
         "key": try key(prf: prf, record: record).commitment.syncEncoded]
    }

    /// The body that retires a tag. `key` is omitted, never null.
    func retirement(credential: Data) throws -> SyncJSON {
        ["person_key_id": personKid, "tag": try tag(credential: credential)]
    }

    static func input(purpose: String, scope approval: Self, deviceKey: String, challenge: String,
                      replyKey: String) throws -> Data {
        guard ["introduce", "sign-in"].contains(purpose),
              (try? Data(syncEncoded: deviceKey, length: 32)) != nil,
              (try? Data(syncEncoded: challenge, length: 32)) != nil,
              (try? SyncCrypto.kemPublicKey(replyKey)) != nil else { throw SyncFailure.malformed }
        let text = [SyncCrypto.protocolName + ".admin.approve." + purpose, approval.scope, deviceKey, challenge, replyKey]
            .joined(separator: ".")
        return Data(text.utf8)
    }

    /// `{ tag, sig }` for one request's payload. Sign only for the current
    /// restore, after the store accepted the passkey open.
    func approve(purpose: String, deviceKey: String, challenge: String, replyKey: String,
                 credential: Data, prf: Data, record: Data) throws -> SyncJSON {
        let input = try Self.input(purpose: purpose, scope: self, deviceKey: deviceKey,
                                   challenge: challenge, replyKey: replyKey)
        return ["tag": try tag(credential: credential),
                "sig": try key(prf: prf, record: record).sign(input).syncEncoded]
    }
}
