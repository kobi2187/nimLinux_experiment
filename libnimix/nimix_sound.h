/* SPDX-License-Identifier: GPL-2.0
 * The speaker for C programs, over the sound PORT (ipc/ports/sound_port.nim). A program has it only if its manifest says
 * `grant sound` and the system policy allows it, and only one program at a time. Header-only; host-tested
 * (tests/libnimix/test_sound.c).
 *
 * Returns: 0 ok (nimixSoundQueued: a count); -1 a bad request; -2 not now, try again a little later; -3 no sound device;
 * -4 this program does not hold the sound port; -5 the device failed. */
#pragma once
#include "nimix_abi.h"
#include "nimix_port.h"

#define NIMIX_E_SOUND_WAIT    (-2)
#define NIMIX_E_NO_SOUND      (-3)
#define NIMIX_E_NO_SOUND_PORT (-4)
#define NIMIX_E_SOUND_FAILED  (-5)

static inline int nimix_sound_call(unsigned op, const void *payload, unsigned plen, unsigned char *reply) {
    static NimixHandle port;                             /* found once per program */
    if (!port) port = nimix_find_port(NIMIX_PORT_SOUND);
    if (!port) return NIMIX_E_NO_SOUND_PORT;
    int st = nimix_port_request(port, op, payload, plen, reply);
    if (st == NIMIX_PortStatus_psOk) return 0;
    if (st == NIMIX_PortStatus_psFull || st == NIMIX_PortStatus_psBusy) return NIMIX_E_SOUND_WAIT;
    if (st == NIMIX_PortStatus_psNoDevice) return NIMIX_E_NO_SOUND;
    return st == NIMIX_PortStatus_psIoError ? NIMIX_E_SOUND_FAILED : -1;
}

static inline int nimixSoundInfo(NimixSoundInfoWire *out) {
    unsigned char r[NIMIX_PORT_MSG];
    int e = nimix_sound_call(NIMIX_SoundOp_soInfo, 0, 0, r);
    if (e) return e;
    if (nimix_le16(r + 8) != sizeof *out) return -1;
    __builtin_memcpy(out, r + NIMIX_PORT_HEADER, sizeof *out);
    return 0;
}

/* Play `bytes` bytes of a buffer (nimixBufCreate) from byte `offset`. They are copied: the buffer can be refilled at once. */
static inline int nimixSoundPlay(unsigned buffer, unsigned offset, unsigned bytes) {
    NimixSoundPlayWire w = { buffer, offset, bytes };
    unsigned char r[NIMIX_PORT_MSG];
    return nimix_sound_call(NIMIX_SoundOp_soPlay, &w, sizeof w, r);
}

/* Blocks accepted and not yet played. The device can keep the last one until nimixSoundEnd. */
static inline int nimixSoundQueued(void) {
    unsigned char r[NIMIX_PORT_MSG];
    NimixSoundQueuedWire w;
    int e = nimix_sound_call(NIMIX_SoundOp_soQueued, 0, 0, r);
    if (e) return e;
    if (nimix_le16(r + 8) != sizeof w) return -1;
    __builtin_memcpy(&w, r + NIMIX_PORT_HEADER, sizeof w);
    return (int)w.blocks;
}

/* The sound is complete. -2 while more than one block is still waiting: sleep and ask again. The last block may not be
 * heard: play one block of silence before this. */
static inline int nimixSoundEnd(void) {
    unsigned char r[NIMIX_PORT_MSG];
    return nimix_sound_call(NIMIX_SoundOp_soEnd, 0, 0, r);
}
