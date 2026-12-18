#include "CSiloSyncCrypto.h"

#define MLK_CONFIG_PARAMETER_SET 768
#define MLK_CONFIG_NAMESPACE_PREFIX silo_kem
#define MLK_CONFIG_INTERNAL_API_QUALIFIER static
#define MLK_CONFIG_EXTERNAL_API_QUALIFIER static inline
#define MLK_CONFIG_NO_RANDOMIZED_API
#include "mlkem_native.c"

int silo_wrapping_public(uint8_t output[1184], const uint8_t seed[64]) {
    uint8_t private_key[2400];
    int result = silo_kem_keypair_derand(output, private_key, seed);
    mlk_zeroize(private_key, sizeof(private_key));
    return result;
}

int silo_check_public(const uint8_t public_key[1184]) {
    return silo_kem_check_pk(public_key);
}

int silo_encapsulate(uint8_t ciphertext[1088], uint8_t secret[32],
                     const uint8_t public_key[1184], const uint8_t coins[32]) {
    return silo_kem_enc_derand(ciphertext, secret, public_key, coins);
}

int silo_decapsulate(uint8_t secret[32], const uint8_t ciphertext[1088], const uint8_t seed[64]) {
    uint8_t private_key[2400];
    uint8_t public_key[1184];
    int result = silo_kem_keypair_derand(public_key, private_key, seed);
    if (result == 0) {
        result = silo_kem_dec(secret, ciphertext, private_key);
    }
    mlk_zeroize(private_key, sizeof(private_key));
    return result;
}
