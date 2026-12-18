import CommonCrypto
import CryptoKit
import CSiloSyncCrypto
import Foundation

enum SyncFailure: Error, Equatable {
    case malformed, tooLarge, unsupported, identity, storage, unavailable, approvalRequired, changed, cancelled, pairExpired
    case signatureInvalid, serverKeyChanged, personKeyConflict
    case sessionCannotManageKeys, primaryRequired, profilePINRequired
    case providerUnavailable, providerRenewal, providerDenied, renewSignIn, approvalDenied, appCheckRequired
    case serviceMismatch, diagnosticsCleanup, legacySync
    case codeInvalid, codeUnavailable, codeNameTaken, codeKeyConflict, codeTrust
    case codeServerMismatch, codeAccountMismatch, accessCodeInSignIn, serverCodeInPairing
    case server(Int)
    case rateLimited(until: Date?)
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

enum SyncCrypto {
    static func derive(_ secret: Data, _ salt: Data, _ label: String) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt,
                              info: Data(label.utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    static func aad(_ label: String, _ record: Data, _ epoch: Int) -> Data {
        // The encrypted list retained its v1 AAD. Only its wrapping changed.
        let prefix = label == "wrap" ? "silo-sync-v2." : "silo-sync-v1."
        return Data((prefix + label + "\0").utf8) + record + .syncBE(UInt64(epoch))
    }

    static func seal(_ bytes: Data, key: Data, aad: Data) throws -> Data {
        guard let sealed = try AES.GCM.seal(bytes, using: SymmetricKey(data: key), authenticating: aad).combined
        else { throw SyncFailure.malformed }
        return sealed
    }

    static func open(_ bytes: Data, key: Data, aad: Data) throws -> Data {
        try AES.GCM.open(.init(combined: bytes), using: SymmetricKey(data: key), authenticating: aad)
    }

    static func wrap(_ key: Data, for recipient: Data, record: Data, epoch: Int, secret: Data) throws -> Data {
        guard key.count == 32, record.count == 16, epoch > 0, secret.count == 32 else { throw SyncFailure.malformed }
        let (shared, ciphertext) = try SyncKEMKey.encapsulate(to: recipient)
        let input = shared + ciphertext + recipient + secret
        return try ciphertext + seal(key, key: derive(input, record, "silo-sync-v2.wrap"), aad: aad("wrap", record, epoch))
    }

    static func unseal(_ box: Data, with key: SyncKEMKey,
                       salt: Data, wrap: (secret: Data, epoch: Int)? = nil) throws -> Data {
        let overhead = SyncKEMKey.ciphertextLength + 12 + 16
        if let wrap {
            guard box.count == overhead + 32, salt.count == 16, wrap.epoch > 0, wrap.secret.count == 32
            else { throw SyncFailure.malformed }
        } else {
            guard box.count >= overhead, salt.count == 32 else { throw SyncFailure.malformed }
        }
        let ciphertext = box.prefix(SyncKEMKey.ciphertextLength)
        let shared = try key.decapsulate(ciphertext)
        let input = shared + ciphertext + key.publicKey + (wrap?.secret ?? Data())
        let label = wrap == nil ? "silo-sync-v2.reply" : "silo-sync-v2.wrap"
        return try open(Data(box.dropFirst(SyncKEMKey.ciphertextLength)), key: derive(input, salt, label),
                        aad: wrap.map { aad("wrap", salt, $0.epoch) } ?? Data())
    }

    static func appKey(_ secret: Data) throws -> SyncSigningKey {
        guard secret.count == 32 else { throw SyncFailure.malformed }
        return try SyncSigningKey(seed: derive(secret, Data(), "silo-sync-v2.app-key.sign"))
    }

    static func passkey(_ secret: Data, record: Data) throws -> SyncSigningKey {
        guard secret.count == 32, record.count == 16 else { throw SyncFailure.malformed }
        return try SyncSigningKey(seed: derive(secret, record, "silo-sync-v2.passkey.sign"))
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

/// The list stores a SHA-256 commitment. Each signature carries the full
/// verification key so a recipient can verify it against that commitment.
struct SyncSigningKey {
    let seed: Data
    let commitment: Data

    init() throws { try self.init(seed: .syncRandom()) }

    init(seed: Data) throws {
        guard seed.count == 32 else { throw SyncFailure.malformed }
        var verificationKey = [UInt8](repeating: 0, count: 1_312)
        let result = seed.withUnsafeBytes { silo_signing_public(&verificationKey, $0.bindMemory(to: UInt8.self).baseAddress) }
        guard result == 0 else { throw SyncFailure.unavailable }
        self.seed = seed
        commitment = Data(verificationKey).syncHash
    }

    func sign(_ bytes: Data) throws -> Data {
        let coins = try Data.syncRandom()
        var signature = [UInt8](repeating: 0, count: 3_732)
        let result = seed.withUnsafeBytes { raw in
            silo_sign(&signature, raw.bindMemory(to: UInt8.self).baseAddress, Array(coins), Array(bytes), bytes.count)
        }
        guard result == 0 else { throw SyncFailure.unavailable }
        return Data(signature)
    }

    static func verify(_ signature: Data, for bytes: Data, commitment: Data) -> Bool {
        guard signature.count == 3_732, commitment.count == 32,
              signature.prefix(1_312).syncHash == commitment else { return false }
        return silo_verify(Array(signature), Array(bytes), bytes.count) == 0
    }
}

struct SyncKEMKey {
    static let ciphertextLength = 1_088
    private static let publicKeyLength = 1_184
    let seed: Data
    let publicKey: Data

    init() throws { try self.init(seed: .syncRandom(64)) }

    init(seed: Data) throws {
        guard seed.count == 64 else { throw SyncFailure.malformed }
        var bytes = [UInt8](repeating: 0, count: Self.publicKeyLength)
        let result = seed.withUnsafeBytes { silo_wrapping_public(&bytes, $0.bindMemory(to: UInt8.self).baseAddress) }
        guard result == 0 else { throw SyncFailure.unavailable }
        self.seed = seed
        publicKey = Data(bytes)
    }

    static func validate(publicKey: Data) throws {
        guard publicKey.count == publicKeyLength, silo_check_public(Array(publicKey)) == 0 else { throw SyncFailure.malformed }
    }

    fileprivate static func encapsulate(to recipient: Data) throws -> (shared: Data, ciphertext: Data) {
        // Encaps also enforces the FIPS 203 modulus check on its input.
        guard recipient.count == publicKeyLength else { throw SyncFailure.malformed }
        let coins = try Data.syncRandom()
        var ciphertext = [UInt8](repeating: 0, count: ciphertextLength)
        var shared = [UInt8](repeating: 0, count: 32)
        guard silo_encapsulate(&ciphertext, &shared, Array(recipient), Array(coins)) == 0 else { throw SyncFailure.malformed }
        return (Data(shared), Data(ciphertext))
    }

    fileprivate func decapsulate(_ ciphertext: Data) throws -> Data {
        guard ciphertext.count == Self.ciphertextLength else { throw SyncFailure.malformed }
        var shared = [UInt8](repeating: 0, count: 32)
        let result = seed.withUnsafeBytes { silo_decapsulate(&shared, Array(ciphertext), $0.bindMemory(to: UInt8.self).baseAddress) }
        guard result == 0 else { throw SyncFailure.unavailable }
        return Data(shared)
    }
}

/// Each account gets a local signing seed. On supported hardware the
/// enclave must participate to recover it. The transient peer's private
/// key is discarded. Only ML-DSA commitments and signatures go on the wire.
struct SyncDeviceKey: Codable {
    private enum Material: Codable {
        case enclave(reference: Data, peer: Data)
        case software(seed: Data)
    }

    private let material: Material

    init() throws {
        if SecureEnclave.isAvailable {
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey()
            material = .enclave(reference: key.dataRepresentation,
                                peer: P256.KeyAgreement.PrivateKey().publicKey.x963Representation)
        } else {
            material = .software(seed: try .syncRandom())
        }
    }

    private var signingKey: SyncSigningKey {
        get throws {
            switch material {
            case .software(let seed):
                return try SyncSigningKey(seed: seed)
            case .enclave(let reference, let peer):
                let enclave = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: reference)
                let shared = try enclave.sharedSecretFromKeyAgreement(with: .init(x963Representation: peer))
                let seed = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: peer,
                                                          sharedInfo: Data("org.siloserver.sync.device.v2".utf8),
                                                          outputByteCount: 32)
                return try SyncSigningKey(seed: seed.withUnsafeBytes { Data($0) })
            }
        }
    }

    var point: Data { get throws { try signingKey.commitment } }
    func sign(_ bytes: Data) throws -> Data { try signingKey.sign(bytes) }
}
