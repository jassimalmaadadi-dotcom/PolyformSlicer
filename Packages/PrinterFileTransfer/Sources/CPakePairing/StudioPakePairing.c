/* Profile2 uses the bundled, pinned OpenSSL SRP6a3072 primitives, not custom
 * modular arithmetic. The SRP API is deprecated in OpenSSL3; this explicit
 * wrapper is the only scoped legacy-API boundary. See PROFILE.md. */
#define OPENSSL_SUPPRESS_DEPRECATED
#include "StudioPakePairing.h"
#include <limits.h>
#include <openssl/bn.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/kdf.h>
#include <openssl/rand.h>
#include <openssl/srp.h>
#include <stdio.h>
#include <string.h>

/* HKDF output layout is fixed by key_info and the profile's golden vector. */
enum {
    SP_KEY_CLIENT_CONFIRM = 0,
    SP_KEY_SERVER_CONFIRM = 32,
    SP_KEY_PAYLOAD = 64,
    SP_KEY_ACK = 96,
    SP_KEY_NONCE = 128,
    SP_KEY_MATERIAL_BYTES = 140
};

struct SPClient {
    int phase;
    BIGNUM *a;
    char code[7];
    uint8_t session[16], A[384], cn[32], keys[SP_KEY_MATERIAL_BYTES], transcript[32], proof[32],
        expected_server[32], tag[16];
};
struct SPServer {
    int phase;
    uint8_t keys[SP_KEY_MATERIAL_BYTES], transcript[32], expected_client[32], proof[32], tag[16];
};
static const char domain[] = "POLYFORM.STUDIO.PAIR/2/" SP_SUITE;
static const char key_info[] =
    "POLYFORM.STUDIO.PAIR/2/keys/client-confirm32/server-confirm32/aes32/ack32/nonce12";
static int valid_code(const char *code) {
    if (!code)
        return 0;
    for (int i = 0; i < 6; i++)
        if (code[i] < '0' || code[i] > '9')
            return 0;
    return code[6] == 0;
}
int sp_random(uint8_t *out, size_t len) {
    return out && len > 0 && len <= INT_MAX &&
           OPENSSL_init_crypto(OPENSSL_INIT_NO_LOAD_CONFIG, NULL) &&
           RAND_priv_bytes(out, (int)len) == 1;
}
int sp_generate_code(char out[7]) {
    uint32_t x;
    if (!out)
        return 0;
    do {
        if (!sp_random((uint8_t *)&x, sizeof(x)))
            return 0;
    } while (x >= UINT32_C(4294000000));
    int ok = snprintf(out, 7, "%06u", (unsigned)(x % 1000000)) == 6;
    OPENSSL_cleanse(&x, sizeof(x));
    return ok;
}
static void client_fail(SPClient *c) {
    if (!c)
        return;
    BN_clear_free(c->a);
    c->a = NULL;
    OPENSSL_cleanse(c, sizeof(*c));
    c->phase = -1;
}
static void server_fail(SPServer *s) {
    if (!s)
        return;
    OPENSSL_cleanse(s, sizeof(*s));
    s->phase = -1;
}
void sp_client_free(SPClient *c) {
    if (c) {
        BN_clear_free(c->a);
        OPENSSL_clear_free(c, sizeof(*c));
    }
}
void sp_server_free(SPServer *s) {
    if (s)
        OPENSSL_clear_free(s, sizeof(*s));
}
static void identity(const uint8_t session[16], char out[64]) {
    memcpy(out, "studio-pair-2:", 14);
    for (int i = 0; i < 16; i++)
        snprintf(out + 14 + 2 * i, 3, "%02x", session[i]);
}
static BIGNUM *public_value(const uint8_t bytes[384], const BIGNUM *N) {
    BIGNUM *v = BN_bin2bn(bytes, 384, NULL), *end = BN_dup(N);
    if (!v || !end || !BN_sub_word(end, 1) || BN_cmp(v, BN_value_one()) <= 0 ||
        BN_cmp(v, end) >= 0) {
        BN_clear_free(v);
        v = NULL;
    }
    BN_clear_free(end);
    return v;
}
static BIGNUM *private_value(const uint8_t bytes[32]) {
    BIGNUM *v = BN_bin2bn(bytes, 32, NULL);
    if (v && (BN_is_zero(v) || BN_is_one(v))) {
        BN_clear_free(v);
        v = NULL;
    }
    if (v)
        BN_set_flags(v, BN_FLG_CONSTTIME);
    return v;
}
static int digest_transcript(uint8_t out[32], const uint8_t session[16], const uint8_t A[384],
                             const uint8_t B[384], const uint8_t salt[16], const uint8_t cn[32],
                             const uint8_t sn[32]) {
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();
    unsigned n = 0;
    const uint8_t version[4] = {0, 0, 0, 2};
    int ok = ctx && EVP_DigestInit_ex(ctx, EVP_sha256(), NULL) &&
             EVP_DigestUpdate(ctx, domain, sizeof(domain) - 1) &&
             EVP_DigestUpdate(ctx, version, 4) &&
             EVP_DigestUpdate(ctx, "client:ipad;server:companion;",
                              sizeof("client:ipad;server:companion;") - 1) &&
             EVP_DigestUpdate(ctx, session, 16) && EVP_DigestUpdate(ctx, A, 384) &&
             EVP_DigestUpdate(ctx, B, 384) && EVP_DigestUpdate(ctx, salt, 16) &&
             EVP_DigestUpdate(ctx, cn, 32) && EVP_DigestUpdate(ctx, sn, 32) &&
             EVP_DigestFinal_ex(ctx, out, &n) && n == 32;
    EVP_MD_CTX_free(ctx);
    return ok;
}
static int derive(const BIGNUM *S, uint8_t keys[SP_KEY_MATERIAL_BYTES],
                  const uint8_t transcript[32]) {
    uint8_t secret[384];
    size_t count = SP_KEY_MATERIAL_BYTES;
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_HKDF, NULL);
    int ok = S && !BN_is_zero(S) && !BN_is_one(S) && BN_bn2binpad(S, secret, 384) == 384 && ctx &&
             EVP_PKEY_derive_init(ctx) > 0 && EVP_PKEY_CTX_set_hkdf_md(ctx, EVP_sha256()) > 0 &&
             EVP_PKEY_CTX_set1_hkdf_salt(ctx, transcript, 32) > 0 &&
             EVP_PKEY_CTX_set1_hkdf_key(ctx, secret, 384) > 0 &&
             EVP_PKEY_CTX_add1_hkdf_info(ctx, (const unsigned char *)key_info,
                                         (int)sizeof(key_info) - 1) > 0 &&
             EVP_PKEY_derive(ctx, keys, &count) > 0 && count == SP_KEY_MATERIAL_BYTES;
    OPENSSL_cleanse(secret, sizeof(secret));
    EVP_PKEY_CTX_free(ctx);
    return ok;
}
static int confirmation(uint8_t out[32], const uint8_t key[32], const char *label,
                        const uint8_t transcript[32], const uint8_t *extra, size_t len) {
    uint8_t input[128];
    size_t label_len = strlen(label);
    unsigned n = 0;
    int ok = 0;
    if (label_len + 32 + len > sizeof(input))
        return 0;
    memcpy(input, label, label_len);
    memcpy(input + label_len, transcript, 32);
    if (len)
        memcpy(input + label_len + 32, extra, len);
    ok = HMAC(EVP_sha256(), key, 32, input, label_len + 32 + len, out, &n) != NULL && n == 32;
    OPENSSL_cleanse(input, sizeof(input));
    return ok;
}
static int proofs(const uint8_t keys[SP_KEY_MATERIAL_BYTES], const uint8_t transcript[32],
                  uint8_t client[32], uint8_t server[32]) {
    return confirmation(client, keys, "client-finished", transcript, NULL, 0) &&
           confirmation(server, keys + SP_KEY_SERVER_CONFIRM, "server-finished", transcript, client,
                        32);
}
static SPClient *client_create(const char code[7], const uint8_t session[16],
                               const uint8_t private_a[32], const uint8_t cn[32],
                               uint8_t Aout[384]) {
    SPClient *c = NULL;
    BIGNUM *A = NULL;
    SRP_gN *g = SRP_get_default_gN("3072");
    if (!valid_code(code) || !session || !private_a || !cn || !Aout || !g)
        return NULL;
    c = OPENSSL_zalloc(sizeof(*c));
    if (!c)
        return NULL;
    c->a = private_value(private_a);
    if (!c->a || (A = SRP_Calc_A(c->a, g->N, g->g)) == NULL || BN_bn2binpad(A, c->A, 384) != 384)
        goto fail;
    memcpy(c->code, code, 7);
    memcpy(c->session, session, 16);
    memcpy(c->cn, cn, 32);
    memcpy(Aout, c->A, 384);
    c->phase = 1;
    BN_clear_free(A);
    return c;
fail:
    BN_clear_free(A);
    sp_client_free(c);
    return NULL;
}
SPClient *sp_client_create(const char code[7], const uint8_t session[16], uint8_t A[384],
                           uint8_t cn[32]) {
    uint8_t a[32];
    SPClient *c = NULL;
    if (sp_random(a, 32) && sp_random(cn, 32))
        c = client_create(code, session, a, cn, A);
    OPENSSL_cleanse(a, 32);
    return c;
}
static SPServer *server_create(const char code[7], const uint8_t session[16],
                               const uint8_t Abytes[384], const uint8_t cn[32],
                               const uint8_t private_b[32], const uint8_t salt[16],
                               const uint8_t sn[32], uint8_t Bout[384]) {
    SPServer *s = NULL;
    SRP_gN *g = SRP_get_default_gN("3072");
    BN_CTX *ctx = NULL;
    BIGNUM *A = NULL, *b = NULL, *sb = NULL, *x = NULL, *v = NULL, *B = NULL, *u = NULL, *S = NULL;
    char user[64] = {0};
    if (!valid_code(code) || !session || !Abytes || !cn || !private_b || !salt || !salt[0] || !sn ||
        !Bout || !g)
        return NULL;
    A = public_value(Abytes, g->N);
    b = private_value(private_b);
    sb = BN_bin2bn(salt, 16, NULL);
    ctx = BN_CTX_new();
    identity(session, user);
    if (!A || !b || !sb || !ctx || (x = SRP_Calc_x(sb, user, code)) == NULL)
        goto cleanup;
    BN_set_flags(x, BN_FLG_CONSTTIME);
    v = BN_new();
    if (!v || !BN_mod_exp_mont_consttime(v, g->g, x, g->N, ctx, NULL) ||
        (B = SRP_Calc_B(b, g->N, g->g, v)) == NULL || BN_bn2binpad(B, Bout, 384) != 384)
        goto cleanup;
    u = SRP_Calc_u(A, B, g->N);
    if (!u || BN_is_zero(u) || (S = SRP_Calc_server_key(A, v, u, b, g->N)) == NULL)
        goto cleanup;
    s = OPENSSL_zalloc(sizeof(*s));
    if (!s)
        goto cleanup;
    if (!digest_transcript(s->transcript, session, Abytes, Bout, salt, cn, sn) ||
        !derive(S, s->keys, s->transcript) ||
        !proofs(s->keys, s->transcript, s->expected_client, s->proof)) {
        sp_server_free(s);
        s = NULL;
        goto cleanup;
    }
    s->phase = 1;
cleanup:
    BN_clear_free(A);
    BN_clear_free(b);
    BN_clear_free(sb);
    BN_clear_free(x);
    BN_clear_free(v);
    BN_clear_free(B);
    BN_clear_free(u);
    BN_clear_free(S);
    BN_CTX_free(ctx);
    OPENSSL_cleanse(user, sizeof(user));
    return s;
}
SPServer *sp_server_create(const char code[7], const uint8_t session[16], const uint8_t A[384],
                           const uint8_t cn[32], uint8_t salt[16], uint8_t B[384], uint8_t sn[32]) {
    uint8_t b[32];
    SPServer *s = NULL;
    if (!salt || !sn)
        return NULL;
    if (!sp_random(b, 32) || !sp_random(salt, 16) || !sp_random(sn, 32))
        goto end;
    while (!salt[0])
        if (!sp_random(salt, 16))
            goto end;
    s = server_create(code, session, A, cn, b, salt, sn, B);
end:
    OPENSSL_cleanse(b, 32);
    return s;
}
int sp_client_prove(SPClient *c, const uint8_t salt[16], const uint8_t Bbytes[384],
                    const uint8_t sn[32], uint8_t out[32]) {
    SRP_gN *g = SRP_get_default_gN("3072");
    BIGNUM *A = NULL, *B = NULL, *sb = NULL, *x = NULL, *u = NULL, *S = NULL;
    char user[64] = {0};
    int ok = 0;
    if (!c || c->phase != 1 || !salt || !salt[0] || !Bbytes || !sn || !out || !g)
        goto end;
    B = public_value(Bbytes, g->N);
    A = BN_bin2bn(c->A, 384, NULL);
    sb = BN_bin2bn(salt, 16, NULL);
    identity(c->session, user);
    if (!B || !A || !sb || (x = SRP_Calc_x(sb, user, c->code)) == NULL)
        goto end;
    BN_set_flags(x, BN_FLG_CONSTTIME);
    u = SRP_Calc_u(A, B, g->N);
    if (!u || BN_is_zero(u) || (S = SRP_Calc_client_key(g->N, B, g->g, x, c->a, u)) == NULL)
        goto end;
    if (!digest_transcript(c->transcript, c->session, c->A, Bbytes, salt, c->cn, sn) ||
        !derive(S, c->keys, c->transcript) ||
        !proofs(c->keys, c->transcript, c->proof, c->expected_server))
        goto end;
    memcpy(out, c->proof, 32);
    BN_clear_free(c->a);
    c->a = NULL;
    OPENSSL_cleanse(c->code, 7);
    c->phase = 2;
    ok = 1;
end:
    BN_clear_free(A);
    BN_clear_free(B);
    BN_clear_free(sb);
    BN_clear_free(x);
    BN_clear_free(u);
    BN_clear_free(S);
    OPENSSL_cleanse(user, sizeof(user));
    if (!ok)
        client_fail(c);
    return ok;
}
int sp_server_authenticate(SPServer *s, const uint8_t proof[32]) {
    if (!s || s->phase != 1 || !proof || CRYPTO_memcmp(proof, s->expected_client, 32)) {
        server_fail(s);
        return 0;
    }
    s->phase = 2;
    return 1;
}
int sp_server_seal(SPServer *s, const uint8_t *plaintext, size_t length, uint8_t proof[32],
                   uint8_t nonce[12], uint8_t *cipher, uint8_t tag[16]) {
    EVP_CIPHER_CTX *ctx = NULL;
    int count = 0, total = 0, ok = 0;
    if (!s || s->phase != 2 || !plaintext || !length || length > SP_MAX_PAYLOAD || !proof ||
        !nonce || !cipher || !tag)
        goto end;
    ctx = EVP_CIPHER_CTX_new();
    if (!ctx || !EVP_EncryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, NULL, NULL) ||
        !EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, NULL) ||
        !EVP_EncryptInit_ex(ctx, NULL, NULL, s->keys + SP_KEY_PAYLOAD, s->keys + SP_KEY_NONCE) ||
        !EVP_EncryptUpdate(ctx, NULL, &count, s->transcript, 32) ||
        !EVP_EncryptUpdate(ctx, cipher, &count, plaintext, (int)length))
        goto end;
    total = count;
    if (!EVP_EncryptFinal_ex(ctx, cipher + total, &count) || total + count != (int)length ||
        !EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_GET_TAG, 16, s->tag))
        goto end;
    memcpy(proof, s->proof, 32);
    memcpy(nonce, s->keys + SP_KEY_NONCE, 12);
    memcpy(tag, s->tag, 16);
    s->phase = 3;
    ok = 1;
end:
    EVP_CIPHER_CTX_free(ctx);
    if (!ok) {
        if (cipher && length <= SP_MAX_PAYLOAD)
            OPENSSL_cleanse(cipher, length);
        server_fail(s);
    }
    return ok;
}
int sp_client_open(SPClient *c, const uint8_t proof[32], const uint8_t nonce[12],
                   const uint8_t *cipher, size_t length, const uint8_t tag[16],
                   uint8_t *plaintext) {
    EVP_CIPHER_CTX *ctx = NULL;
    int count = 0, total = 0, ok = 0;
    if (!c || c->phase != 2 || !proof || !nonce || !cipher || !length || length > SP_MAX_PAYLOAD ||
        !tag || !plaintext || CRYPTO_memcmp(proof, c->expected_server, 32) ||
        CRYPTO_memcmp(nonce, c->keys + SP_KEY_NONCE, 12))
        goto end;
    ctx = EVP_CIPHER_CTX_new();
    if (!ctx || !EVP_DecryptInit_ex(ctx, EVP_aes_256_gcm(), NULL, NULL, NULL) ||
        !EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_IVLEN, 12, NULL) ||
        !EVP_DecryptInit_ex(ctx, NULL, NULL, c->keys + SP_KEY_PAYLOAD, c->keys + SP_KEY_NONCE) ||
        !EVP_DecryptUpdate(ctx, NULL, &count, c->transcript, 32) ||
        !EVP_DecryptUpdate(ctx, plaintext, &count, cipher, (int)length))
        goto end;
    total = count;
    if (!EVP_CIPHER_CTX_ctrl(ctx, EVP_CTRL_GCM_SET_TAG, 16, (void *)tag) ||
        EVP_DecryptFinal_ex(ctx, plaintext + total, &count) <= 0 || total + count != (int)length)
        goto end;
    memcpy(c->tag, tag, 16);
    c->phase = 3;
    ok = 1;
end:
    EVP_CIPHER_CTX_free(ctx);
    if (!ok) {
        if (plaintext && length <= SP_MAX_PAYLOAD)
            OPENSSL_cleanse(plaintext, length);
        client_fail(c);
    }
    return ok;
}
int sp_client_acknowledgement(SPClient *c, uint8_t ack[32]) {
    if (!c || c->phase != 3 || !ack ||
        !confirmation(ack, c->keys + SP_KEY_ACK, "received", c->transcript, c->tag, 16)) {
        client_fail(c);
        return 0;
    }
    OPENSSL_cleanse(c->keys, SP_KEY_MATERIAL_BYTES);
    c->phase = 4;
    return 1;
}
int sp_server_acknowledge(SPServer *s, const uint8_t ack[32]) {
    uint8_t wanted[32];
    int ok = s && s->phase == 3 && ack &&
             confirmation(wanted, s->keys + SP_KEY_ACK, "received", s->transcript, s->tag, 16) &&
             CRYPTO_memcmp(ack, wanted, 32) == 0;
    OPENSSL_cleanse(wanted, 32);
    if (!ok) {
        server_fail(s);
        return 0;
    }
    OPENSSL_cleanse(s->keys, SP_KEY_MATERIAL_BYTES);
    s->phase = 4;
    return 1;
}
#ifdef SP_TESTING
SPClient *sp_test_client(const char code[7], const uint8_t session[16], const uint8_t a[32],
                         const uint8_t cn[32], uint8_t A[384]) {
    return client_create(code, session, a, cn, A);
}
SPServer *sp_test_server(const char code[7], const uint8_t session[16], const uint8_t A[384],
                         const uint8_t cn[32], const uint8_t b[32], const uint8_t salt[16],
                         const uint8_t sn[32], uint8_t B[384]) {
    return server_create(code, session, A, cn, b, salt, sn, B);
}
int sp_test_client_keys(SPClient *c, uint8_t keys[SP_KEY_MATERIAL_BYTES], uint8_t transcript[32]) {
    if (!c || c->phase != 2)
        return 0;
    memcpy(keys, c->keys, SP_KEY_MATERIAL_BYTES);
    memcpy(transcript, c->transcript, 32);
    return 1;
}
#endif
