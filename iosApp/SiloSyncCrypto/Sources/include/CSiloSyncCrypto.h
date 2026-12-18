#ifndef SILO_SYNC_CRYPTO_H
#define SILO_SYNC_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

// Fixed lengths are checked by the Swift entry points before crossing this boundary.
// The Swift caller supplies fresh random bytes for each signature and encapsulation.
int silo_signing_public(uint8_t output[1312], const uint8_t seed[32]);
int silo_sign(uint8_t output[3732], const uint8_t seed[32], const uint8_t coins[32],
              const uint8_t *message, size_t length);
int silo_verify(const uint8_t envelope[3732], const uint8_t *message, size_t length);

int silo_wrapping_public(uint8_t output[1184], const uint8_t seed[64]);
int silo_check_public(const uint8_t public_key[1184]);
int silo_encapsulate(uint8_t ciphertext[1088], uint8_t secret[32],
                     const uint8_t public_key[1184], const uint8_t coins[32]);
int silo_decapsulate(uint8_t secret[32], const uint8_t ciphertext[1088], const uint8_t seed[64]);

#endif
