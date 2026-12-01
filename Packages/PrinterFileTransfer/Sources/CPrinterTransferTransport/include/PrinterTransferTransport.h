#ifndef PRINTER_TRANSFER_TRANSPORT_H
#define PRINTER_TRANSFER_TRANSPORT_H
#include "COpenSSLFTPTransport.h"
typedef struct ftpu_cancel_token ftpu_cancel_token;
ftpu_cancel_token *ftpu_cancel_create(void);
void ftpu_cancel_destroy(ftpu_cancel_token *token);
void ftpu_cancel(ftpu_cancel_token *token);
int ftpu_is_cancelled(ftpu_cancel_token *token);
/* Enter/leave on the SAME dedicated worker thread; no cross-thread SSL calls. */
void ftpu_enter(ftpu_cancel_token *token);
void ftpu_leave(void);
int ftpu_set_deadline(ftpo_transport *transport, double deadline);
int ftpu_data_send(ftpo_transport *transport, const uint8_t *bytes, size_t count);
int ftpu_finish_upload(ftpo_transport *transport);
/* Library/SSL-context/digest smoke only. Opens no socket and reads no secret. */
int ftpu_runtime_check(uint8_t digest[32]);
#endif
