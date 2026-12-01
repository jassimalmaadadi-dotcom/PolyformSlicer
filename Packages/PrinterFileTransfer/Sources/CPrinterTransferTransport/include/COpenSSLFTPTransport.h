#ifndef C_OPENSSL_FTP_TRANSPORT_H
#define C_OPENSSL_FTP_TRANSPORT_H
#include <stddef.h>
#include <stdint.h>
typedef struct ftpo_transport ftpo_transport;
typedef int (*ftpo_verify_callback)(void *context, const uint8_t *const *der, const size_t *sizes, size_t count);
#define FTPO_WANT_IO (-3)
#define FTPO_EOF (-2)
#define FTPO_FAILED (-1)
#define FTPO_READY_CONTROL 1
#define FTPO_READY_DATA 2
#define FTPO_CONTROL_VERIFIED 1
#define FTPO_CONTROL_FRESH 2
#define FTPO_SESSION_AVAILABLE 3
#define FTPO_SESSION_OFFERED 4
#define FTPO_DATA_RESUMED 5
#define FTPO_CACHED_LEAF_MATCHED 6
#define FTPO_DATA_FRESH_REJECTED 7
#define FTPO_DATA_CONNECTION_OPENED 8
#define FTPO_ERR_INPUT 1
#define FTPO_ERR_TIMEOUT 2
#define FTPO_ERR_CONNECT 3
#define FTPO_ERR_CONTROL_TLS 4
#define FTPO_ERR_CERTIFICATE 5
#define FTPO_ERR_NO_SESSION 6
#define FTPO_ERR_DATA_TLS 7
#define FTPO_ERR_NOT_RESUMED 8
#define FTPO_ERR_IDENTITY 9
#define FTPO_ERR_READ 10
#define FTPO_ERR_WRITE 11
#define FTPO_ERR_CLOSE 12
#define FTPO_ERR_STATE 13
double ftpo_now(void);
ftpo_transport *ftpo_create(const char *host, const char *server_name, double deadline, ftpo_verify_callback verify, void *context);
void ftpo_destroy(ftpo_transport *transport);
int ftpo_connect_control(ftpo_transport *transport, uint16_t port);
int ftpo_control_send(ftpo_transport *transport, const uint8_t *bytes, size_t count);
int ftpo_control_read(ftpo_transport *transport, uint8_t *bytes, size_t capacity);
int ftpo_prepare_data(ftpo_transport *transport, uint16_t port);
int ftpo_handshake_data(ftpo_transport *transport);
int ftpo_data_read(ftpo_transport *transport, uint8_t *bytes, size_t capacity);
int ftpo_close_data_write(ftpo_transport *transport);
int ftpo_wait_ready(ftpo_transport *transport, int want_control, int want_data);
int ftpo_flag(const ftpo_transport *transport, int flag);
int ftpo_error(const ftpo_transport *transport);
int ftpo_tls_version(const ftpo_transport *transport, int data_channel);
const char *ftpo_library_version(void);
#endif
