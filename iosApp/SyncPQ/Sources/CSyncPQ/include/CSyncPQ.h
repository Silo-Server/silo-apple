#pragma once
#include <stdint.h>
#include <stddef.h>

// Sizes are fixed by FIPS 203 and 204. The Swift adapter checks lengths before
// crossing this interface. The caller owns each buffer for the duration of the call.
int silo_dsa_public(uint8_t out[1312], const uint8_t seed[32]);
int silo_dsa_sign(uint8_t signature[2420], const uint8_t seed[32], const uint8_t *message, size_t length);
int silo_dsa_verify(const uint8_t key[1312], const uint8_t signature[2420], const uint8_t *message, size_t length);
int silo_kem_public(uint8_t out[1184], const uint8_t seed[64]);
int silo_kem_encapsulate(uint8_t ciphertext[1088], uint8_t secret[32], const uint8_t key[1184]);
int silo_kem_decapsulate(uint8_t secret[32], const uint8_t seed[64], const uint8_t ciphertext[1088]);
