/* SPDX-License-Identifier: GPL-2.0
 * libnimix/nimix_dispatch.h over a fake channel, for tests/test_dispatch_c.nim. */
#include <string.h>
#include "nimix_dispatch.h"

unsigned char shim_sent[256];
int shim_sent_len, shim_closed, shim_read_error;
static unsigned char next_msg[256];
static int next_len;
static unsigned next_handles;

int nimixChanWrite(NimixHandle h, const void *d, int n, const NimixSendList *s) {
    (void)h; (void)s;
    memcpy(shim_sent, d, n); shim_sent_len = n;
    return 0;
}
int nimixChanRead(NimixHandle h, void *b, int cap, NimixChanInfo *info) {
    (void)h; (void)cap;
    if (shim_read_error) return shim_read_error;
    memset(info, 0, sizeof *info);
    memcpy(b, next_msg, next_len);
    info->n = next_len; info->nGot = next_handles;
    for (unsigned i = 0; i < next_handles; i++) info->got[i] = 100 + i;
    return 0;
}
int nimixHandleClose(NimixHandle h) { (void)h; shim_closed++; return 0; }

int shim_call(uint32_t c, uint32_t s, uint32_t o, uint32_t q, const void *b, unsigned n) { return nimixDispatchCall(1, c, s, o, q, b, n); }
int shim_open(uint32_t c, uint32_t s, uint32_t q) { return nimixDispatchOpen(1, c, s, q); }
int shim_answer(uint32_t c, uint32_t s, const void *b, unsigned n) { return nimixDispatchAnswer(1, c, s, b, n); }
int shim_session_closed(uint32_t s) { return nimixDispatchSessionClosed(1, s); }
int shim_read(const void *d, int n, unsigned handles, NimixDispatchMsg *m) {
    memcpy(next_msg, d, n); next_len = n; next_handles = handles; shim_closed = 0;
    return nimixDispatchRead(1, m);
}
/* the bytes in memory of exactly this size, so that a sanitizer sees a read past the end */
void shim_decode(const void *d, int n, NimixDispatchMsg *m) { nimix_dispatch_decode(d, n, m); }
