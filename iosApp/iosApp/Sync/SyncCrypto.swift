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

enum SyncCrypto {
    static func derive(_ secret: Data, _ salt: Data, _ label: String) -> Data {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt,
                              info: Data(label.utf8), outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    static func aad(_ label: String, _ record: Data, _ epoch: Int) -> Data {
        Data("silo-sync-v1.\(label)\0".utf8) + record + .syncBE(UInt64(epoch))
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
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let point = ephemeral.publicKey.x963Representation
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: .init(x963Representation: recipient))
        let input = shared.withUnsafeBytes { Data($0) } + point + recipient + secret
        return try point + seal(key, key: derive(input, record, "silo-sync-v1.wrap"), aad: aad("wrap", record, epoch))
    }

    static func unseal(_ box: Data, with key: P256.KeyAgreement.PrivateKey,
                       salt: Data, wrap: (secret: Data, epoch: Int)? = nil) throws -> Data {
        guard box.count >= 93 else { throw SyncFailure.malformed }
        let ephemeral = box.prefix(65)
        let shared = try key.sharedSecretFromKeyAgreement(with: .init(x963Representation: ephemeral))
        let input = shared.withUnsafeBytes { Data($0) } + ephemeral + key.publicKey.x963Representation + (wrap?.secret ?? Data())
        let label = wrap == nil ? "silo-sync-v1.reply" : "silo-sync-v1.wrap"
        return try open(Data(box.dropFirst(65)), key: derive(input, salt, label),
                        aad: wrap.map { aad("wrap", salt, $0.epoch) } ?? Data())
    }

    static func appKey(_ secret: Data) throws -> P256.Signing.PrivateKey {
        for counter in 0..<100 {
            let bytes = derive(secret, Data(), "silo-sync-v1.app-key.sign.\(counter)")
            if let key = try? P256.Signing.PrivateKey(rawRepresentation: bytes) { return key }
        }
        throw SyncFailure.malformed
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

/// A signing key is unique to one account on this installation. Save the
/// enclave reference, never its private scalar, on supported Apple hardware.
struct SyncDeviceKey: Codable {
    private let enclave: Bool
    private let reference: Data

    init() throws {
        enclave = SecureEnclave.isAvailable
        if enclave {
            reference = try SecureEnclave.P256.Signing.PrivateKey().dataRepresentation
        } else {
            reference = P256.Signing.PrivateKey().rawRepresentation
        }
    }

    var point: Data {
        get throws {
            if enclave { return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: reference).publicKey.x963Representation }
            return try P256.Signing.PrivateKey(rawRepresentation: reference).publicKey.x963Representation
        }
    }

    func sign(_ bytes: Data) throws -> Data {
        if enclave { return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: reference).signature(for: bytes).rawRepresentation }
        return try P256.Signing.PrivateKey(rawRepresentation: reference).signature(for: bytes).rawRepresentation
    }
}
