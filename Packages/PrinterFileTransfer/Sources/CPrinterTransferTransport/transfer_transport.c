/* The frozen transport owns ALL certificate/session policy. This translation
 * unit extends it; it does not copy or change its trust implementation. */
#include <poll.h>
#include <stdatomic.h>
#include <errno.h>
#include <stdlib.h>
#include "PrinterTransferTransport.h"

struct ftpu_cancel_token { atomic_int cancelled; };
static _Thread_local ftpu_cancel_token *active_token;
ftpu_cancel_token *ftpu_cancel_create(void) {
    ftpu_cancel_token *token = malloc(sizeof(*token));
    if (token) atomic_init(&token->cancelled, 0);
    return token;
}
void ftpu_cancel_destroy(ftpu_cancel_token *token) { free(token); }
void ftpu_cancel(ftpu_cancel_token *token) { if (token) atomic_store(&token->cancelled, 1); }
int ftpu_is_cancelled(ftpu_cancel_token *token) { return token && atomic_load(&token->cancelled); }
void ftpu_enter(ftpu_cancel_token *token) { active_token = token; }
void ftpu_leave(void) { active_token = NULL; }

static int cancellable_poll(struct pollfd *fds, nfds_t count, int timeout) {
    double end = ftpo_now() + timeout / 1000.0;
    for (;;) {
        if (ftpu_is_cancelled(active_token)) { errno = ECANCELED; return -1; }
        int left = (int)((end - ftpo_now()) * 1000.0);
        if (left <= 0) return 0;
        int result = poll(fds, count, left < 50 ? left : 50);
        if (result != 0) return result;
    }
}
#define poll cancellable_poll
#include "audited_transport.inc"
#undef poll

int ftpu_set_deadline(ftpo_transport *t, double deadline) {
    if (!t || !isfinite(deadline) || deadline <= ftpo_now()) return FTPO_FAILED;
    t->deadline = deadline; return 1;
}

int ftpu_data_send(ftpo_transport *t, const uint8_t *bytes, size_t count) {
    if (!t || !t->resumed || !t->leaf_matched || t->data_closed || !bytes || !count || count > 65536)
        return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    size_t offset = 0;
    while (offset < count) {
        if (ftpu_is_cancelled(active_token) || remaining(t) < 0) return FTPO_FAILED;
        size_t written = 0;
        int n = SSL_write_ex(t->data, bytes + offset, count - offset, &written);
        if (n == 1) { if (!written) return fail(t, FTPO_ERR_WRITE); offset += written; continue; }
        int error = SSL_get_error(t->data, n);
        if (error != SSL_ERROR_WANT_READ && error != SSL_ERROR_WANT_WRITE) return fail(t, FTPO_ERR_WRITE);
        if (wait_fd(t, t->data_fd, error == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT) < 0) return FTPO_FAILED;
    }
    return 1;
}

int ftpu_finish_upload(ftpo_transport *t) {
    if (!t || !t->resumed || !t->leaf_matched || t->data_closed) return t ? fail(t, FTPO_ERR_STATE) : FTPO_FAILED;
    for (;;) {
        if (ftpu_is_cancelled(active_token) || remaining(t) < 0) return FTPO_FAILED;
        /* Send our close_notify first: it is the protected upload EOF. Wait for
         * the reciprocal notification; bare TCP EOF is never success. */
        int n = SSL_shutdown(t->data);
        if (n == 1) {
            t->data_eof = t->data_closed = 1;
            SSL_free(t->data); t->data = NULL;
            close(t->data_fd); t->data_fd = -1;
            return 1;
        }
        if (n == 0) continue;
        int error = SSL_get_error(t->data, n);
        if (error != SSL_ERROR_WANT_READ && error != SSL_ERROR_WANT_WRITE) return fail(t, FTPO_ERR_CLOSE);
        if (wait_fd(t, t->data_fd, error == SSL_ERROR_WANT_READ ? POLLIN : POLLOUT) < 0) return FTPO_FAILED;
    }
}

int ftpu_runtime_check(uint8_t digest[32]) {
    if (!digest || OPENSSL_init_ssl(OPENSSL_INIT_NO_LOAD_CONFIG, NULL) != 1) return 0;
    SSL_CTX *context = SSL_CTX_new(TLS_client_method());
    if (!context) return 0;
    int valid = SSL_CTX_set_min_proto_version(context, TLS1_2_VERSION) == 1 &&
        SSL_CTX_get_min_proto_version(context) == TLS1_2_VERSION;
    size_t count = 0;
    if (valid) valid = EVP_Q_digest(NULL, "SHA256", NULL, "abc", 3, digest, &count) == 1 && count == 32;
    SSL_CTX_free(context);
    return valid;
}
