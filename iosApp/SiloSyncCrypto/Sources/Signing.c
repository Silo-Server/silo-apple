#include "CSiloSyncCrypto.h"

#define MLD_CONFIG_PARAMETER_SET 44
#define MLD_CONFIG_NAMESPACE_PREFIX silo_dsa
#define MLD_CONFIG_INTERNAL_API_QUALIFIER static
#define MLD_CONFIG_EXTERNAL_API_QUALIFIER static inline
#define MLD_CONFIG_NO_RANDOMIZED_API
#include "mldsa_native.c"

// Expand only for this call. Only the seed is needed to recreate the key.
int silo_signing_public(uint8_t output[1312], const uint8_t seed[32]) {
    uint8_t private_key[2560];
    int result = silo_dsa_keypair_internal(output, private_key, seed);
    mld_zeroize(private_key, sizeof(private_key));
    return result;
}

int silo_sign(uint8_t output[3732], const uint8_t seed[32], const uint8_t coins[32],
              const uint8_t *message, size_t length) {
    // FIPS 204, pure ML-DSA with an empty context. The wire signature
    // includes the full verification key followed by the signature.
    const uint8_t prefix[2] = {0, 0};
    uint8_t private_key[2560];
    int result = silo_dsa_keypair_internal(output, private_key, seed);
    if (result == 0) {
        result = silo_dsa_signature_internal(output + 1312, message, length,
                                             prefix, sizeof(prefix), coins, private_key, 0);
    }
    mld_zeroize(private_key, sizeof(private_key));
    return result;
}

int silo_verify(const uint8_t envelope[3732], const uint8_t *message, size_t length) {
    return silo_dsa_verify(envelope + 1312, message, length, NULL, 0, envelope);
}
