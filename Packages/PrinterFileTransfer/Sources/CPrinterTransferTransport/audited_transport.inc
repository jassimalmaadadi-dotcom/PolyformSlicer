#include "COpenSSLFTPTransport.h"
#include <openssl/ssl.h>
#include <openssl/x509v3.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

struct ftpo_transport {
    SSL_CTX *ctx;
    SSL *control, *data;
    SSL_SESSION *session;
    X509 *control_leaf;
    int control_fd, data_fd, error;
    int verified, fresh_control, offered, resumed, leaf_matched, fresh_data_rejected;
    int control_want_write, data_want_write, data_eof, data_closed;
    int control_version, data_version, data_opened;
    double deadline;
    struct in_addr host;
    char server_name[64];
    ftpo_verify_callback verify;
    void *verify_context;
};

double ftpo_now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
const char *ftpo_library_version(void) { return OpenSSL_version(OPENSSL_VERSION); }
static int fail(ftpo_transport *t, int error) { t->error = error; return FTPO_FAILED; }
static int remaining(ftpo_transport *t) {
    double delta = t->deadline - ftpo_now();
    if (delta <= 0) return fail(t, FTPO_ERR_TIMEOUT);
    return (int)fmin(ceil(delta * 1000), INT_MAX);
}
static int wait_fd(ftpo_transport *t, int fd, short events) {
    for (;;) {
        int ms = remaining(t); if (ms < 0) return FTPO_FAILED;
        struct pollfd p = {fd, events, 0}; int n = poll(&p, 1, ms);
        if (n < 0 && errno == EINTR) continue;
        if (!n) return fail(t, FTPO_ERR_TIMEOUT);
        if (n < 0 || (p.revents & POLLNVAL)) return fail(t, FTPO_ERR_CONNECT);
        return 1;
    }
}
static int tcp_connect(ftpo_transport *t, uint16_t port) {
    if (!port || remaining(t) < 0) return FTPO_FAILED;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return fail(t, FTPO_ERR_CONNECT);
    int one = 1;
    if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0 || fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) { close(fd); return fail(t, FTPO_ERR_CONNECT); }
    struct sockaddr_in address = {0}; address.sin_family = AF_INET; address.sin_port = htons(port); address.sin_addr = t->host;
    int n = connect(fd, (struct sockaddr *)&address, sizeof(address));
    if (n < 0 && errno != EINPROGRESS) { close(fd); return fail(t, FTPO_ERR_CONNECT); }
    if (n < 0) {
        int error = 0; socklen_t length = sizeof(error);
        if (wait_fd(t, fd, POLLOUT) < 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) < 0 || error) {
            close(fd); return fail(t, t->error == FTPO_ERR_TIMEOUT ? t->error : FTPO_ERR_CONNECT);
        }
    }
    return fd;
}

static int exact_certificate(X509 *a, X509 *b) {
    if (!a || !b) return 0;
    if (a == b) return 1;
    int an = i2d_X509(a, NULL), bn = i2d_X509(b, NULL);
    if (an <= 0 || an > 65536 || an != bn) return 0;
    unsigned char *ab = OPENSSL_malloc((size_t)an), *bb = OPENSSL_malloc((size_t)bn);
    if (!ab || !bb) { OPENSSL_free(ab); OPENSSL_free(bb); return 0; }
    unsigned char *ap = ab, *bp = bb;
    int equal = i2d_X509(a, &ap) == an && i2d_X509(b, &bp) == bn && CRYPTO_memcmp(ab, bb, (size_t)an) == 0;
    OPENSSL_free(ab); OPENSSL_free(bb); return equal;
}

static int verify_peer(X509_STORE_CTX *store, void *context) {
    ftpo_transport *t = context;
    SSL *ssl = X509_STORE_CTX_get_ex_data(store, SSL_get_ex_data_X509_STORE_CTX_idx());
    if (ssl != t->control) {
        t->fresh_data_rejected = 1; t->error = FTPO_ERR_NOT_RESUMED;
        X509_STORE_CTX_set_error(store, X509_V_ERR_CERT_REJECTED); return 0;
    }
    X509 *leaf = X509_STORE_CTX_get0_cert(store);
    STACK_OF(X509) *untrusted = X509_STORE_CTX_get0_untrusted(store);
    const uint8_t *ders[16] = {0}; size_t sizes[16] = {0}; size_t count = 0;
    int accepted = 0;
    if (!leaf || remaining(t) < 0 || X509_check_host(leaf, t->server_name, 0, X509_CHECK_FLAG_NO_WILDCARDS, NULL) != 1) goto done;
    int n = untrusted ? sk_X509_num(untrusted) : 0;
    if (n > 16) goto done;
    for (int i = -1; i < n; i++) {
        X509 *certificate = i == -1 ? leaf : sk_X509_value(untrusted, i);
        if (!certificate) goto done;
        if (i >= 0 && exact_certificate(certificate, leaf)) continue;
        if (count == 16) goto done;
        int length = i2d_X509(certificate, NULL);
        if (length <= 0 || length > 65536) goto done;
        uint8_t *bytes = OPENSSL_malloc((size_t)length); if (!bytes) goto done;
        uint8_t *cursor = bytes;
        if (i2d_X509(certificate, &cursor) != length) { OPENSSL_free(bytes); goto done; }
        ders[count] = bytes; sizes[count] = (size_t)length; count++;
    }
    // This callback is authoritative full verification, not an override of a
    // failed result: Swift evaluates the actual leaf/chain against unchanged
    // fixed vendor roots, exact serial, time, extensions and profile. The C
    // layer also requires normal DNS/CN hostname matching without wildcards.
    accepted = t->verify(t->verify_context, ders, sizes, count) == 1 && remaining(t) >= 0;
    if (accepted) { X509_up_ref(leaf); X509_free(t->control_leaf); t->control_leaf = leaf; t->verified = 1; }
done:
    for (size_t i = 0; i < count; i++) OPENSSL_free((void *)ders[i]);
    X509_STORE_CTX_set_error(store, accepted ? X509_V_OK : X509_V_ERR_CERT_REJECTED);
    if (!accepted && t->error != FTPO_ERR_TIMEOUT) t->error = FTPO_ERR_CERTIFICATE;
    return accepted;
}
static int new_session(SSL *ssl, SSL_SESSION *session) {
    ftpo_transport *t = SSL_get_app_data(ssl);
    if (t && ssl == t->control && t->verified && SSL_SESSION_is_resumable(session)) {
        SSL_SESSION_up_ref(session); SSL_SESSION_free(t->session); t->session = session;
    }
    return 0; // Our explicit reference is the sole application cache ownership.
}
ftpo_transport *ftpo_create(const char *host, const char *server_name, double deadline, ftpo_verify_callback verify, void *context) {
    if (!host || !server_name || !verify || !isfinite(deadline) || deadline <= ftpo_now() || strlen(server_name) == 0 || strlen(server_name) > 63) return NULL;
    // This isolated executable has no ambient OpenSSL configuration/CA policy.
    if (OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG, NULL) != 1) return NULL;
    ftpo_transport *t = calloc(1, sizeof(*t)); if (!t) return NULL;
    t->control_fd = t->data_fd = -1; t->deadline = deadline; t->verify = verify; t->verify_context = context;
    if (inet_pton(AF_INET, host, &t->host) != 1) { free(t); return NULL; }
    strcpy(t->server_name, server_name);
    t->ctx = SSL_CTX_new(TLS_client_method());
    if (!t->ctx || SSL_CTX_set_min_proto_version(t->ctx, TLS1_2_VERSION) != 1) { ftpo_destroy(t); return NULL; }
    SSL_CTX_set_options(t->ctx, SSL_OP_NO_RENEGOTIATION);
    SSL_CTX_set_max_early_data(t->ctx, 0);
    SSL_CTX_set_verify(t->ctx, SSL_VERIFY_PEER, NULL);
    SSL_CTX_set_cert_verify_callback(t->ctx, verify_peer, t);
    SSL_CTX_set_session_cache_mode(t->ctx, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL_STORE);
    SSL_CTX_sess_set_new_cb(t->ctx, new_session);
    return t;
}
void ftpo_destroy(ftpo_transport *t) {
    if (!t) return;
    SSL_free(t->data); SSL_free(t->control); SSL_SESSION_free(t->session); X509_free(t->control_leaf); SSL_CTX_free(t->ctx);
    if (t->data_fd >= 0) close(t->data_fd); if (t->control_fd >= 0) close(t->control_fd);
    OPENSSL_cleanse(t, sizeof(*t)); free(t);
}
static SSL *new_ssl(ftpo_transport *t, int fd) {
    SSL *ssl = SSL_new(t->ctx); if (!ssl) return NULL;
    SSL_set_app_data(ssl, t);
    if (SSL_set_fd(ssl, fd) != 1 || SSL_set_tlsext_host_name(ssl, t->server_name) != 1 || SSL_set1_host(ssl, t->server_name) != 1) {
        SSL_free(ssl); return NULL;
    }
    SSL_set_hostflags(ssl, X509_CHECK_FLAG_NO_WILDCARDS);
    return ssl;
}
static int handshake(ftpo_transport *t, SSL *ssl, int fd, int error_code) {
    for (;;) {
        if (remaining(t) < 0) return FTPO_FAILED;
        int n = SSL_connect(ssl); if (n == 1) return 1;
        int error = SSL_get_error(ssl, n);
        if (error != SSL_ERROR_WANT_READ && error != SSL_ERROR_WANT_WRITE) return fail(t, t->error ? t->error : error_code);
        if (wait_fd(t, fd, error == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT) < 0) return FTPO_FAILED;
    }
}
int ftpo_connect_control(ftpo_transport *t, uint16_t port) {
    if (!t || t->control || t->control_fd >= 0) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    t->control_fd = tcp_connect(t, port); if (t->control_fd < 0) return FTPO_FAILED;
    t->control = new_ssl(t, t->control_fd); if (!t->control) return fail(t, FTPO_ERR_CONTROL_TLS);
    if (handshake(t, t->control, t->control_fd, FTPO_ERR_CONTROL_TLS) < 0) return FTPO_FAILED;
    if (!t->verified || SSL_session_reused(t->control) || SSL_get_verify_result(t->control) != X509_V_OK) return fail(t, FTPO_ERR_CERTIFICATE);
    t->fresh_control = 1;
    t->control_version = SSL_version(t->control);
    return 1;
}
int ftpo_control_send(ftpo_transport *t, const uint8_t *bytes, size_t count) {
    if (!t || !t->fresh_control || !bytes || !count || count > 4096) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    size_t offset = 0;
    while (offset < count) {
        if (remaining(t) < 0) return FTPO_FAILED;
        size_t written = 0; int n = SSL_write_ex(t->control, bytes + offset, count - offset, &written);
        if (n == 1) { if (!written) return fail(t, FTPO_ERR_WRITE); offset += written; continue; }
        int error = SSL_get_error(t->control, n);
        if (error != SSL_ERROR_WANT_READ && error != SSL_ERROR_WANT_WRITE) return fail(t, FTPO_ERR_WRITE);
        if (wait_fd(t, t->control_fd, error == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT) < 0) return FTPO_FAILED;
    }
    return 1;
}
static int read_channel(ftpo_transport *t, SSL *ssl, uint8_t *bytes, size_t capacity, int *want_write, int data) {
    if (!ssl || !bytes || !capacity || capacity > 4096 || remaining(t) < 0) return fail(t, t->error ? t->error : FTPO_ERR_STATE);
    size_t count = 0; int n = SSL_read_ex(ssl, bytes, capacity, &count); *want_write = 0;
    if (n == 1) return (int)count;
    int error = SSL_get_error(ssl, n);
    if (error == SSL_ERROR_ZERO_RETURN) { if (data) t->data_eof = 1; return FTPO_EOF; }
    if (error == SSL_ERROR_WANT_READ || error == SSL_ERROR_WANT_WRITE) { *want_write = error == SSL_ERROR_WANT_WRITE; return FTPO_WANT_IO; }
    return fail(t, FTPO_ERR_READ);
}
int ftpo_control_read(ftpo_transport *t, uint8_t *bytes, size_t capacity) {
    if (!t || !t->fresh_control) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    return read_channel(t, t->control, bytes, capacity, &t->control_want_write, 0);
}
int ftpo_data_read(ftpo_transport *t, uint8_t *bytes, size_t capacity) {
    if (!t || !t->resumed || !t->leaf_matched || t->data_closed) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    return read_channel(t, t->data, bytes, capacity, &t->data_want_write, 1);
}
int ftpo_prepare_data(ftpo_transport *t, uint16_t port) {
    if (!t || !t->fresh_control || t->data || t->data_fd >= 0) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    if (!t->session || !SSL_SESSION_is_resumable(t->session)) return fail(t, FTPO_ERR_NO_SESSION);
    X509 *peer = SSL_SESSION_get0_peer(t->session);
    if (!exact_certificate(peer, t->control_leaf)) return fail(t, FTPO_ERR_IDENTITY);
    t->data_fd = tcp_connect(t, port); if (t->data_fd < 0) return FTPO_FAILED;
    t->data_opened = 1;
    t->data = new_ssl(t, t->data_fd);
    if (!t->data || SSL_set_session(t->data, t->session) != 1) return fail(t, FTPO_ERR_DATA_TLS);
    t->offered = 1; return 1;
}
int ftpo_handshake_data(ftpo_transport *t) {
    if (!t || !t->offered || t->resumed) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    if (handshake(t, t->data, t->data_fd, FTPO_ERR_DATA_TLS) < 0) return FTPO_FAILED;
    if (SSL_session_reused(t->data) != 1) return fail(t, FTPO_ERR_NOT_RESUMED);
    t->resumed = 1;
    t->data_version = SSL_version(t->data);
    X509 *peer = SSL_get0_peer_certificate(t->data);
    if (!exact_certificate(peer, t->control_leaf) || SSL_get_verify_result(t->data) != X509_V_OK || t->data_version != t->control_version) return fail(t, FTPO_ERR_IDENTITY);
    t->leaf_matched = 1; return 1;
}
int ftpo_close_data_write(ftpo_transport *t) {
    if (!t || !t->resumed || !t->data_eof || t->data_closed) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    for (;;) {
        if (remaining(t) < 0) return FTPO_FAILED;
        int n = SSL_shutdown(t->data);
        if (n == 1) { t->data_closed = 1; SSL_free(t->data); t->data = NULL; close(t->data_fd); t->data_fd = -1; return 1; }
        if (n == 0) continue;
        int error = SSL_get_error(t->data, n);
        if (error != SSL_ERROR_WANT_READ && error != SSL_ERROR_WANT_WRITE) return fail(t, FTPO_ERR_CLOSE);
        if (wait_fd(t, t->data_fd, error == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT) < 0) return FTPO_FAILED;
    }
}
int ftpo_wait_ready(ftpo_transport *t, int want_control, int want_data) {
    if (!t || (!want_control && !want_data)) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    if ((want_control && !t->fresh_control) || (want_data && (!t->resumed || !t->leaf_matched || t->data_closed))) return fail(t, FTPO_ERR_STATE);
    for (;;) {
        int ms = remaining(t); if (ms < 0) return FTPO_FAILED;
        int ready = 0;
        if (want_control && !t->control_want_write && t->control && SSL_pending(t->control) > 0) ready |= FTPO_READY_CONTROL;
        if (want_data && !t->data_want_write && t->data && SSL_pending(t->data) > 0) ready |= FTPO_READY_DATA;
        if (ready) return ready;
        struct pollfd p[2] = {{want_control ? t->control_fd : -1, t->control_want_write ? POLLOUT : POLLIN, 0},
                             {want_data ? t->data_fd : -1, t->data_want_write ? POLLOUT : POLLIN, 0}};
        int n = poll(p, 2, ms); if (n < 0 && errno == EINTR) continue;
        if (!n) return fail(t, FTPO_ERR_TIMEOUT); if (n < 0) return fail(t, FTPO_ERR_READ);
        if (p[0].revents) ready |= FTPO_READY_CONTROL; if (p[1].revents) ready |= FTPO_READY_DATA;
        if (ready) return ready;
    }
}
int ftpo_flag(const ftpo_transport *t, int flag) {
    if (!t) return 0;
    switch (flag) {
    case FTPO_CONTROL_VERIFIED: return t->verified;
    case FTPO_CONTROL_FRESH: return t->fresh_control;
    case FTPO_SESSION_AVAILABLE: return t->session && SSL_SESSION_is_resumable(t->session);
    case FTPO_SESSION_OFFERED: return t->offered;
    case FTPO_DATA_RESUMED: return t->resumed;
    case FTPO_CACHED_LEAF_MATCHED: return t->leaf_matched;
    case FTPO_DATA_FRESH_REJECTED: return t->fresh_data_rejected;
    case FTPO_DATA_CONNECTION_OPENED: return t->data_opened;
    default: return 0;
    }
}
int ftpo_error(const ftpo_transport *t) { return t ? t->error : FTPO_ERR_INPUT; }
int ftpo_tls_version(const ftpo_transport *t, int data_channel) { return t ? (data_channel ? t->data_version : t->control_version) : 0; }
