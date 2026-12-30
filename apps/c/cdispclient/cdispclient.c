/* SPDX-License-Identifier: GPL-2.0
 * cdispclient: a C program that uses the file service through the dispatcher (libnimix/nimix_dispatch.h). Run by
 * the shell's `dispatchtest` against the test server dispserver, which answers a call with
 * [class] body '!' and status op * 2, and echoes a session message with a badge byte before it and '!' after. */
#include <stdio.h>
#include <string.h>
#include "nimix_dispatch.h"

#define D NIMIX_BOOTSTRAP_HANDLE
static int fails;
static void check(int ok, const char *what) {
    if (!ok) { fails++; printf("cdispclient: FAIL %s\n", what); }
}

static int next(NimixDispatchMsg *m) {                  /* the next message, waiting up to 2 seconds */
    NimixWaitItem w = { D, 0 };
    for (int i = 0; i < 40; i++) {
        int e = nimixDispatchRead(D, m);
        if (e == 0) return 1;
        if (e != -7) return 0;
        nimixWait(&w, 1, 5);
    }
    return 0;
}

int main(void) {
    NimixDispatchMsg m;
    unsigned char big[NIMIX_DISPATCH_MAX_BODY + 1];
    memset(big, 'b', sizeof big);

    check(nimixDispatchRead(D, &m) == -7, "nothing is waiting at the start");
    check(nimixDispatchCall(D, 70000, NIMIX_ServiceKind_skFiles, 7, NIMIX_RequestClass_rcNormal, "hi", 2) == 0, "call");
    check(next(&m) && m.kind == NIMIX_MsgKind_mkReply && m.corr == 70000 && m.status == NIMIX_Status_stOk, "reply");
    check(m.svcStatus == 14 && m.bodyLen == 4 && m.body[0] == NIMIX_RequestClass_rcNormal && !memcmp(m.body + 1, "hi!", 3), "the server's answer arrives intact");

    nimixDispatchCall(D, 2, NIMIX_ServiceKind_skNet, 1, NIMIX_RequestClass_rcNormal, 0, 0);
    check(next(&m) && m.corr == 2 && m.status == NIMIX_Status_stDenied, "net is denied");
    nimixDispatchCall(D, 3, NIMIX_ServiceKind_skFiles, 7, NIMIX_RequestClass_rcRealtime, "x", 1);
    check(next(&m) && m.corr == 3 && m.body[0] == NIMIX_RequestClass_rcNormal, "a realtime request is treated as normal");
    check(nimixDispatchCall(D, 4, NIMIX_ServiceKind_skFiles, 7, 2, big, sizeof big) == -8, "a body that is too long is refused");

    check(nimixDispatchOpen(D, 5, NIMIX_ServiceKind_skFiles, NIMIX_RequestClass_rcNormal) == 0, "open");
    check(next(&m) && m.kind == NIMIX_MsgKind_mkOpened && m.corr == 5 && m.status == NIMIX_Status_stOk && m.handle, "a session arrives with its channel end");
    if (m.handle) {
        NimixHandle s = m.handle;
        NimixWaitItem w = { s, 0 };
        NimixChanInfo info;
        unsigned char b[64];
        check(nimixChanWrite(s, "ses", 3, 0) == 0, "write on the session");
        int e = -7;
        for (int i = 0; i < 40 && (e = nimixChanRead(s, b, sizeof b, &info)) == -7; i++) nimixWait(&w, 1, 5);
        check(e == 0 && info.n == 5 && b[0] != 0 && !memcmp(b + 1, "ses!", 4), "the server answers on the session directly");
        nimixHandleClose(s);
    }
    nimixDispatchOpen(D, 6, NIMIX_ServiceKind_skNet, NIMIX_RequestClass_rcNormal);
    check(next(&m) && m.corr == 6 && m.status == NIMIX_Status_stDenied && !m.handle, "no session for net");

    printf(fails ? "cdispclient: FAILED\n" : "cdispclient: ok\n");
    return fails != 0;
}
