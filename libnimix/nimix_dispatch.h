/* SPDX-License-Identifier: GPL-2.0
 * The dispatcher for C programs: how a client asks a service (files, net) for something, and how a server
 * answers. A program can do this only if its manifest says `grant dispatcher` (and `grant files` for the file
 * service, and so on). Header-only. The numbers come from the generated nimix_dispatch_contract.h.
 *
 * The messages are strict MsgPack: anything unexpected makes the whole message NIMIX_MsgKind_mkBad, it is never
 * half read. tests/test_dispatch_c.nim checks this file against the Nim code (servers/dispatch/dispatch_wire.nim)
 * byte for byte, damaged messages included.
 *
 * Sending returns 0, or a negative channel error (nimix_abi.h), -8 if the body is too long. */
#pragma once
#include <stdint.h>
#include "nimix_abi.h"
#include "nimix_dispatch_contract.h"

typedef struct {
    unsigned kind;                  /* NIMIX_MsgKind_*; a field the kind does not have is 0 */
    uint32_t corr;                  /* reply, opened: your id. request: the id to answer with */
    uint32_t status;                /* reply, opened: NIMIX_Status_* (0 = ok) */
    uint32_t svcStatus;             /* reply: the server's own number */
    uint32_t session, client, op;
    uint32_t reqClass;              /* NIMIX_RequestClass_*: how urgent it is treated */
    unsigned bodyLen;
    unsigned char body[NIMIX_DISPATCH_MAX_BODY];
    NimixHandle handle;             /* a session's channel end that came with the message, 0 if none. Yours to close. */
} NimixDispatchMsg;

/* ── writing ─────────────────────────────────────────────────────────────── */
/* Every message fits: 6 numbers of at most 5 bytes, 2 bytes of body header, the body. */
_Static_assert(NIMIX_DISPATCH_MSG_BYTES >= 1 + 5 * 5 + 2 + NIMIX_DISPATCH_MAX_BODY, "a full message must fit its buffer");
_Static_assert(NIMIX_DISPATCH_MAX_BODY <= 255, "a body length is one byte");

static inline unsigned char *nimix_mp_uint(unsigned char *p, uint32_t v) {      /* always the shortest form */
    if (v <= 0x7F) { *p++ = (unsigned char)v; return p; }
    int bytes = v <= 0xFF ? 1 : v <= 0xFFFF ? 2 : 4;
    *p++ = bytes == 1 ? 0xCC : bytes == 2 ? 0xCD : 0xCE;
    while (bytes-- > 0) *p++ = (unsigned char)(v >> (8 * bytes));
    return p;
}

/* [tag, nums..., body]; `body` NULL and bodyLen -1 for a message without one. Returns the length, 0 if it does not fit. */
static inline int nimix_dispatch_encode(unsigned char out[NIMIX_DISPATCH_MSG_BYTES], unsigned tag,
                                        const uint32_t *nums, int count, const void *body, int bodyLen) {
    unsigned char *p = out;
    if (bodyLen < -1 || bodyLen > NIMIX_DISPATCH_MAX_BODY) return 0;
    *p++ = (unsigned char)(0x90 + 1 + count + (bodyLen >= 0));
    p = nimix_mp_uint(p, tag);
    for (int i = 0; i < count; i++) p = nimix_mp_uint(p, nums[i]);
    if (bodyLen >= 0) {
        *p++ = 0xC4; *p++ = (unsigned char)bodyLen;
        for (int i = 0; i < bodyLen; i++) *p++ = ((const unsigned char *)body)[i];
    }
    return (int)(p - out);
}

static inline int nimix_dispatch_send(NimixHandle h, unsigned tag, const uint32_t *nums, int count, const void *body, int bodyLen) {
    unsigned char m[NIMIX_DISPATCH_MSG_BYTES];
    int n = nimix_dispatch_encode(m, tag, nums, count, body, bodyLen);
    return n == 0 ? -8 : nimixChanWrite(h, m, n, 0);
}

/* Client: ask `service` to do `op`. The answer arrives later as a mkReply with the same `corr` (pick one that is
 * not in use). `reqClass` is a wish: the dispatcher never treats a program as more urgent than it may be. */
static inline int nimixDispatchCall(NimixHandle h, uint32_t corr, unsigned service, uint32_t op, unsigned reqClass,
                                    const void *body, unsigned bodyLen) {
    uint32_t n[4] = { corr, service, op, reqClass };
    if (bodyLen > NIMIX_DISPATCH_MAX_BODY) return -8;
    return nimix_dispatch_send(h, NIMIX_Tag_tgCall, n, 4, body, (int)bodyLen);
}

/* Client: ask for a direct channel to `service`. It arrives as a mkOpened with the same `corr` and a `handle`. */
static inline int nimixDispatchOpen(NimixHandle h, uint32_t corr, unsigned service, unsigned reqClass) {
    uint32_t n[3] = { corr, service, reqClass };
    return nimix_dispatch_send(h, NIMIX_Tag_tgOpen, n, 3, 0, -1);
}

/* Server: answer a mkRequest (`corr` is the one it carried), once. */
static inline int nimixDispatchAnswer(NimixHandle h, uint32_t corr, uint32_t svcStatus, const void *body, unsigned bodyLen) {
    uint32_t n[2] = { corr, svcStatus };
    if (bodyLen > NIMIX_DISPATCH_MAX_BODY) return -8;
    return nimix_dispatch_send(h, NIMIX_Tag_tgAnswer, n, 2, body, (int)bodyLen);
}

/* Server: a session is over. */
static inline int nimixDispatchSessionClosed(NimixHandle h, uint32_t session) {
    return nimix_dispatch_send(h, NIMIX_Tag_tgSessionClosed, &session, 1, 0, -1);
}

/* ── reading ─────────────────────────────────────────────────────────────── */
typedef struct { const unsigned char *p, *end; int ok; } NimixMpReader;

static inline uint32_t nimix_mp_read_uint(NimixMpReader *r) {   /* any valid width, but the value must fit 32 bits */
    if (!r->ok || r->p == r->end) { r->ok = 0; return 0; }
    unsigned t = *r->p++;
    if (t <= 0x7F) return t;
    int bytes = t == 0xCC ? 1 : t == 0xCD ? 2 : t == 0xCE ? 4 : t == 0xCF ? 8 : 0;
    if (!bytes || r->end - r->p < bytes) { r->ok = 0; return 0; }
    uint64_t v = 0;
    while (bytes-- > 0) v = (v << 8) | *r->p++;
    if (v > 0xFFFFFFFFu) { r->ok = 0; return 0; }
    return (uint32_t)v;
}

static inline void nimix_mp_read_body(NimixMpReader *r, NimixDispatchMsg *m) {
    if (!r->ok || r->end - r->p < 2 || r->p[0] != 0xC4) { r->ok = 0; return; }
    unsigned n = r->p[1];
    r->p += 2;
    if (n > NIMIX_DISPATCH_MAX_BODY || (unsigned)(r->end - r->p) < n) { r->ok = 0; return; }
    for (unsigned i = 0; i < n; i++) m->body[i] = r->p[i];
    m->bodyLen = n;
    r->p += n;
}

static inline void nimix_dispatch_decode(const unsigned char *data, int len, NimixDispatchMsg *m) {
    static const NimixDispatchMsg empty;                        /* kind 0 is mkBad */
    _Static_assert(NIMIX_MsgKind_mkBad == 0, "an empty message must be a bad one");
    *m = empty;
    if (len < 1) return;
    NimixMpReader r = { data + 1, data + len, 1 };
    unsigned head = data[0];
    uint32_t tag = nimix_mp_read_uint(&r);
    if (tag == NIMIX_Tag_tgReply && head == 0x95) {
        m->kind = NIMIX_MsgKind_mkReply;
        m->corr = nimix_mp_read_uint(&r); m->status = nimix_mp_read_uint(&r); m->svcStatus = nimix_mp_read_uint(&r);
        nimix_mp_read_body(&r, m);
    } else if (tag == NIMIX_Tag_tgOpened && head == 0x95) {
        m->kind = NIMIX_MsgKind_mkOpened;
        m->corr = nimix_mp_read_uint(&r); m->status = nimix_mp_read_uint(&r);
        m->session = nimix_mp_read_uint(&r); m->reqClass = nimix_mp_read_uint(&r);
    } else if (tag == NIMIX_Tag_tgRequest && head == 0x96) {
        m->kind = NIMIX_MsgKind_mkRequest;
        m->corr = nimix_mp_read_uint(&r); m->client = nimix_mp_read_uint(&r);
        m->op = nimix_mp_read_uint(&r); m->reqClass = nimix_mp_read_uint(&r);
        nimix_mp_read_body(&r, m);
    } else if (tag == NIMIX_Tag_tgSessionOpen && head == 0x94) {
        m->kind = NIMIX_MsgKind_mkSessionOpen;
        m->session = nimix_mp_read_uint(&r); m->client = nimix_mp_read_uint(&r); m->reqClass = nimix_mp_read_uint(&r);
    } else if (tag == NIMIX_Tag_tgSessionRevoked && head == 0x92) {      /* server: close that session now */
        m->kind = NIMIX_MsgKind_mkSessionRevoked;
        m->session = nimix_mp_read_uint(&r);
    }
    if (!r.ok || r.p != r.end) *m = empty;
}

/* The next message from the dispatcher. 0: `m` is filled in (its kind is mkBad if the message made no sense);
 * -7: nothing is waiting (use nimixWait); -5: the dispatcher is gone; other negatives as in nimix_abi.h. */
static inline int nimixDispatchRead(NimixHandle h, NimixDispatchMsg *m) {
    unsigned char buf[NIMIX_DISPATCH_MSG_BYTES];
    NimixChanInfo info;
    int e = nimixChanRead(h, buf, sizeof buf, &info);
    if (e != 0) return e;
    nimix_dispatch_decode(buf, info.n, m);
    int takes = m->kind == NIMIX_MsgKind_mkOpened || m->kind == NIMIX_MsgKind_mkSessionOpen;
    for (unsigned i = 0; i < info.nGot && i < 4; i++) {         /* only a session message brings a handle; keep no other */
        if (i == 0 && takes) m->handle = info.got[0];
        else nimixHandleClose(info.got[i]);
    }
    return 0;
}
