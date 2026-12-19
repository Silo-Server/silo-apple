#include "CSyncPQ.h"
#include <CCryptoBoringSSL.h>
#include <CCryptoBoringSSL_bytestring.h>
#include <CCryptoBoringSSL_mem.h>

// CryptoExtras links the same prefixed BoringSSL on all supported OS versions.
// These are implementation headers. Keep the dependency pinned and test the
// adapter against the Sync vectors whenever its revision changes.
_Static_assert(MLDSA_SEED_BYTES == 32 && MLDSA44_PUBLIC_KEY_BYTES == 1312 &&
               MLDSA44_SIGNATURE_BYTES == 2420, "Unexpected ML-DSA-44 sizes");
_Static_assert(MLKEM_SEED_BYTES == 64 && MLKEM768_PUBLIC_KEY_BYTES == 1184 &&
               MLKEM768_CIPHERTEXT_BYTES == 1088 && MLKEM_SHARED_SECRET_BYTES == 32,
               "Unexpected ML-KEM-768 sizes");

int silo_dsa_public(uint8_t *out, const uint8_t *seed) {
    struct MLDSA44_private_key key;
    struct MLDSA44_public_key pub;
    int ok = MLDSA44_private_key_from_seed(&key, seed, MLDSA_SEED_BYTES) &&
             MLDSA44_public_from_private(&pub, &key);
    OPENSSL_cleanse(&key, sizeof(key));
    CBB bytes;
    if (!ok || !CBB_init_fixed(&bytes, out, MLDSA44_PUBLIC_KEY_BYTES)) return 0;
    ok = MLDSA44_marshal_public_key(&bytes, &pub) && CBB_len(&bytes) == MLDSA44_PUBLIC_KEY_BYTES;
    CBB_cleanup(&bytes);
    return ok;
}

int silo_dsa_sign(uint8_t *signature, const uint8_t *seed, const uint8_t *message, size_t length) {
    struct MLDSA44_private_key key;
    int ok = MLDSA44_private_key_from_seed(&key, seed, MLDSA_SEED_BYTES) &&
             MLDSA44_sign(signature, &key, message, length, NULL, 0);
    OPENSSL_cleanse(&key, sizeof(key));
    return ok;
}

int silo_dsa_verify(const uint8_t *key, const uint8_t *signature, const uint8_t *message, size_t length) {
    struct MLDSA44_public_key pub;
    CBS bytes;
    CBS_init(&bytes, key, MLDSA44_PUBLIC_KEY_BYTES);
    return MLDSA44_parse_public_key(&pub, &bytes) && CBS_len(&bytes) == 0 &&
           MLDSA44_verify(&pub, signature, MLDSA44_SIGNATURE_BYTES, message, length, NULL, 0);
}

int silo_kem_public(uint8_t *out, const uint8_t *seed) {
    struct MLKEM768_private_key key;
    struct MLKEM768_public_key pub;
    int ok = MLKEM768_private_key_from_seed(&key, seed, MLKEM_SEED_BYTES);
    if (ok) MLKEM768_public_from_private(&pub, &key);
    OPENSSL_cleanse(&key, sizeof(key));
    CBB bytes;
    if (!ok || !CBB_init_fixed(&bytes, out, MLKEM768_PUBLIC_KEY_BYTES)) return 0;
    ok = MLKEM768_marshal_public_key(&bytes, &pub) && CBB_len(&bytes) == MLKEM768_PUBLIC_KEY_BYTES;
    CBB_cleanup(&bytes);
    return ok;
}

int silo_kem_encapsulate(uint8_t *ciphertext, uint8_t *secret, const uint8_t *key) {
    struct MLKEM768_public_key pub;
    CBS bytes;
    CBS_init(&bytes, key, MLKEM768_PUBLIC_KEY_BYTES);
    if (!MLKEM768_parse_public_key(&pub, &bytes) || CBS_len(&bytes) != 0) return 0;
    MLKEM768_encap(ciphertext, secret, &pub);
    return 1;
}

int silo_kem_decapsulate(uint8_t *secret, const uint8_t *seed, const uint8_t *ciphertext) {
    struct MLKEM768_private_key key;
    int ok = MLKEM768_private_key_from_seed(&key, seed, MLKEM_SEED_BYTES) &&
             MLKEM768_decap(secret, ciphertext, MLKEM768_CIPHERTEXT_BYTES, &key);
    OPENSSL_cleanse(&key, sizeof(key));
    return ok;
}
