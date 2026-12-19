import CSyncPQ
import Foundation

enum SyncPQError: Error, Equatable { case invalidLength, invalidKey, failed }

enum SyncPQ {
    static let mldsa44SeedLength = 32, mldsa44PublicKeyLength = 1_312, mldsa44SignatureLength = 2_420
    static let mlkem768SeedLength = 64, mlkem768PublicKeyLength = 1_184
    static let mlkem768CiphertextLength = 1_088, mlkem768SharedSecretLength = 32

    static func mldsa44PublicKey(seed: Data) throws -> Data {
        guard seed.count == mldsa44SeedLength else { throw SyncPQError.invalidLength }
        var key = Data(count: mldsa44PublicKeyLength)
        let ok = key.withUnsafeMutableBytes { out in
            seed.withUnsafeBytes { silo_dsa_public(out.bytes, $0.bytes) }
        }
        guard ok == 1 else { throw SyncPQError.failed }
        return key
    }

    static func mldsa44Sign(seed: Data, message: Data) throws -> Data {
        guard seed.count == mldsa44SeedLength else { throw SyncPQError.invalidLength }
        var signature = Data(count: mldsa44SignatureLength)
        let ok = signature.withUnsafeMutableBytes { out in
            seed.withUnsafeBytes { key in
                message.withUnsafeBytes { silo_dsa_sign(out.bytes, key.bytes, $0.bytes, $0.count) }
            }
        }
        guard ok == 1 else { throw SyncPQError.failed }
        return signature
    }

    static func mldsa44Verify(publicKey: Data, message: Data, signature: Data) -> Bool {
        guard publicKey.count == mldsa44PublicKeyLength, signature.count == mldsa44SignatureLength else { return false }
        return publicKey.withUnsafeBytes { key in
            signature.withUnsafeBytes { sig in
                message.withUnsafeBytes { silo_dsa_verify(key.bytes, sig.bytes, $0.bytes, $0.count) == 1 }
            }
        }
    }

    static func mlkem768PublicKey(seed: Data) throws -> Data {
        guard seed.count == mlkem768SeedLength else { throw SyncPQError.invalidLength }
        var key = Data(count: mlkem768PublicKeyLength)
        let ok = key.withUnsafeMutableBytes { out in
            seed.withUnsafeBytes { silo_kem_public(out.bytes, $0.bytes) }
        }
        guard ok == 1 else { throw SyncPQError.failed }
        return key
    }

    static func mlkem768Encapsulate(publicKey: Data) throws -> (sharedSecret: Data, ciphertext: Data) {
        guard publicKey.count == mlkem768PublicKeyLength else { throw SyncPQError.invalidLength }
        var secret = Data(count: mlkem768SharedSecretLength)
        var ciphertext = Data(count: mlkem768CiphertextLength)
        let ok = ciphertext.withUnsafeMutableBytes { out in
            secret.withUnsafeMutableBytes { shared in
                publicKey.withUnsafeBytes { silo_kem_encapsulate(out.bytes, shared.bytes, $0.bytes) }
            }
        }
        guard ok == 1 else { throw SyncPQError.invalidKey }
        return (secret, ciphertext)
    }

    static func mlkem768Decapsulate(seed: Data, ciphertext: Data) throws -> Data {
        guard seed.count == mlkem768SeedLength, ciphertext.count == mlkem768CiphertextLength else {
            throw SyncPQError.invalidLength
        }
        var secret = Data(count: mlkem768SharedSecretLength)
        let ok = secret.withUnsafeMutableBytes { out in
            seed.withUnsafeBytes { key in
                ciphertext.withUnsafeBytes { silo_kem_decapsulate(out.bytes, key.bytes, $0.bytes) }
            }
        }
        guard ok == 1 else { throw SyncPQError.failed }
        return secret
    }
}

private extension UnsafeRawBufferPointer {
    var bytes: UnsafePointer<UInt8>? { bindMemory(to: UInt8.self).baseAddress }
}
private extension UnsafeMutableRawBufferPointer {
    var bytes: UnsafeMutablePointer<UInt8>? { bindMemory(to: UInt8.self).baseAddress }
}
