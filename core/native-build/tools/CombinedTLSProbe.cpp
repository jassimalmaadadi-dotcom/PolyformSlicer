#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <cstdio>
#include <cstring>

// No network or files. The link also force-loads all qualified native slicing
// code; this checks its symbol closure with one coherent maintained TLS pair.
int main() {
    if (OpenSSL_version_num() != 0x30500090L) return 2;
    SSL_CTX* context = SSL_CTX_new(TLS_client_method());
    if (!context) return 3;
    const int protocol = SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION);
    SSL_CTX_free(context);
    if (protocol != 1) return 4;
    unsigned char digest[EVP_MAX_MD_SIZE]; unsigned length = 0;
    const unsigned char expected[32] = {
        0xba,0x78,0x16,0xbf,0x8f,0x01,0xcf,0xea,0x41,0x41,0x40,0xde,0x5d,0xae,0x22,0x23,
        0xb0,0x03,0x61,0xa3,0x96,0x17,0x7a,0x9c,0xb4,0x10,0xff,0x61,0xf2,0x00,0x15,0xad};
    if (EVP_Digest("abc", 3, digest, &length, EVP_sha256(), nullptr) != 1 ||
        length != 32 || std::memcmp(digest, expected, 32) != 0) return 5;
    std::puts("{\"openssl\":\"3.5.9\",\"tls_context\":true,\"sha256_vector\":true,\"network_calls\":0}");
    return 0;
}
