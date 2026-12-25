/* SPDX-License-Identifier: GPL-2.0
 * leaker: takes one of everything a program can take, then ends: `leaker exit`, `leaker fault` (a crash), or
 * `leaker hang` (waits to be killed). The shell's `leaktest` checks that nothing is left behind.
 * `leaker hog` takes channels until it is refused, and keeps them until it is killed.
 * The hard cases are what sits in messages nobody read: a handle, a moved buffer, a lent buffer, and two
 * channels that are each inside the other's queue, so that neither has a holder any more. */
#include <stdio.h>
#include <string.h>
#include "nimix_abi.h"

unsigned int nimixEventSubscribe(const char *topic);

static void need(int ok, const char *what) {
    if (!ok) { printf("leaker: FAIL %s\n", what); nimixExit(3); }
}

static NimixChanPair pair(void) {
    NimixChanPair p = { .size = sizeof p };
    need(nimixChanPair(&p) == 0, "channel pair");
    return p;
}

static void send1(NimixHandle via, NimixHandle h, unsigned kind, const char *what) {
    NimixSendList l = { .n = 1 };
    l.ent[0] = (NimixSendEnt){ h, kind ? 0 : NIMIX_RIGHTS_CHANNEL, kind };
    need(nimixChanWrite(via, "x", 1, &l) >= 0, what);
}

int main(void) {
    char how[8] = { 0 };
    nimixGetArgs(how, sizeof how - 1);

    if (how[0] == 'h' && how[1] == 'o') {
        int n = 0;
        for (NimixChanPair p = { .size = sizeof p }; nimixChanPair(&p) == 0; p = (NimixChanPair){ .size = sizeof p }) n++;
        printf("leaker: hog took %d\n", n);
        for (;;) nimixSleep(100);
    }

    NimixChanPair own = pair();                                  /* both ends held, one of them twice */
    need(nimixHandleDup(own.h0, NIMIX_RIGHT_READ) > 0, "duplicate");

    int kept = nimixBufCreate(8192), sealed = nimixBufCreate(4096), moved = nimixBufCreate(4096), lent = nimixBufCreate(4096);
    need(kept > 0 && sealed > 0 && moved > 0 && lent > 0, "buffers");
    need(nimixBufMap((unsigned)kept) != NULL, "map");
    need(nimixBufSeal((unsigned)sealed) >= 0, "seal");

    NimixChanPair mail = pair(), inside = pair();                /* unread messages carrying a handle and buffers */
    send1(mail.h0, inside.h1, 0, "send a handle");
    send1(mail.h0, (unsigned)moved, 1, "move a buffer");
    send1(mail.h0, (unsigned)lent, 2, "lend a buffer");
    send1(mail.h0, (unsigned)sealed, 3, "share a buffer");

    NimixChanPair a = pair(), b = pair();                        /* each one's end rides in the other's queue */
    send1(a.h0, b.h1, 0, "first half of the loop");
    send1(b.h0, a.h1, 0, "second half of the loop");
    need(nimixHandleClose(a.h0) >= 0 && nimixHandleClose(b.h0) >= 0, "let go of the loop");

    need(nimixEventSubscribe("leaker") != 0, "subscribe");
    pair();                                                      /* the sixth channel: leaktest takes it as "ready" */

    if (how[0] == 'f') *(volatile int *)0x10 = 1;
    if (how[0] == 'h') for (;;) nimixSleep(100);
    return 0;
}
