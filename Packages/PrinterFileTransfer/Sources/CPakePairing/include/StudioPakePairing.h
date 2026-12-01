#ifndef STUDIO_PAKE_PAIRING_H
#define STUDIO_PAKE_PAIRING_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
#define SP_PUBLIC_BYTES 384
#define SP_NONCE_BYTES 32
#define SP_SALT_BYTES 16
#define SP_PROOF_BYTES 32
#define SP_SESSION_BYTES 16
#define SP_GCM_NONCE_BYTES 12
#define SP_GCM_TAG_BYTES 16
#define SP_MAX_PAYLOAD 196608
#define SP_SUITE "SRP6a3072-SHA1/HKDF-SHA256/AES256GCM"
typedef struct SPClient SPClient;
typedef struct SPServer SPServer;
/* All outputs return 1 only when complete. All errors are intentionally opaque.
 * A failed handle is terminal; free it. No handle is thread-safe. */
int sp_generate_code(char output[7]);
int sp_random(uint8_t *output, size_t length);
SPClient *sp_client_create(const char code[7], const uint8_t session[16], uint8_t A[384],
                           uint8_t client_nonce[32]);
SPServer *sp_server_create(const char code[7], const uint8_t session[16], const uint8_t A[384],
                           const uint8_t client_nonce[32], uint8_t salt[16], uint8_t B[384],
                           uint8_t server_nonce[32]);
int sp_client_prove(SPClient *, const uint8_t salt[16], const uint8_t B[384],
                    const uint8_t server_nonce[32], uint8_t client_proof[32]);
int sp_server_authenticate(SPServer *, const uint8_t client_proof[32]);
int sp_server_seal(SPServer *, const uint8_t *plaintext, size_t length, uint8_t server_proof[32],
                   uint8_t nonce[12], uint8_t *ciphertext, uint8_t tag[16]);
int sp_client_open(SPClient *, const uint8_t server_proof[32], const uint8_t nonce[12],
                   const uint8_t *ciphertext, size_t length, const uint8_t tag[16],
                   uint8_t *plaintext);
int sp_client_acknowledgement(SPClient *, uint8_t acknowledgement[32]);
int sp_server_acknowledge(SPServer *, const uint8_t acknowledgement[32]);
void sp_client_free(SPClient *);
void sp_server_free(SPServer *);
#ifdef SP_TESTING
/* Deterministic fixture entry points only; never enable in shipped code. */
SPClient *sp_test_client(const char code[7], const uint8_t session[16], const uint8_t private_a[32],
                         const uint8_t client_nonce[32], uint8_t A[384]);
SPServer *sp_test_server(const char code[7], const uint8_t session[16], const uint8_t A[384],
                         const uint8_t client_nonce[32], const uint8_t private_b[32],
                         const uint8_t salt[16], const uint8_t server_nonce[32], uint8_t B[384]);
int sp_test_client_keys(SPClient *, uint8_t keys[140], uint8_t transcript[32]);
#endif
#ifdef __cplusplus
}
#endif
#endif
