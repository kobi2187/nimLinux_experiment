/* SPDX-License-Identifier: GPL-2.0
 * The raw disk for C programs, over the disk PORT (ipc/ports/disk_port.nim). A program has it only if its manifest
 * says `grant disk` and the system policy allows it, and only one program at a time. While it holds the disk, the
 * kernel's own file calls fail for everybody; it still reads programs and manifests, to start them (nimixDiskSettled). Header-only; host-tested (tests/libnimix/test_disk.c).
 *
 * Returns: 0 ok; -1 a bad request; -3 no disk; -4 this program does not hold the disk port; -5 the disk failed (some of
 * the sectors may have been done). */
#pragma once
#include "nimix_abi.h"
#include "nimix_port.h"

#define NIMIX_E_NO_DISK      (-3)
#define NIMIX_E_NO_DISK_PORT (-4)
#define NIMIX_E_DISK_FAILED  (-5)

static inline int nimix_disk_call(unsigned op, const void *payload, unsigned plen, unsigned char *reply) {
    static NimixHandle port;                             /* found once per program */
    if (!port) port = nimix_find_port(NIMIX_PORT_DISK);
    if (!port) return NIMIX_E_NO_DISK_PORT;
    int st = nimix_port_request(port, op, payload, plen, reply);
    if (st == NIMIX_PortStatus_psOk) return 0;
    if (st == NIMIX_PortStatus_psNoDevice) return NIMIX_E_NO_DISK;
    return st == NIMIX_PortStatus_psIoError ? NIMIX_E_DISK_FAILED : -1;
}

static inline int nimixDiskInfo(NimixDiskInfoWire *out) {
    unsigned char r[NIMIX_PORT_MSG];
    int e = nimix_disk_call(NIMIX_DiskOp_koInfo, 0, 0, r);
    if (e) return e;
    if (nimix_le16(r + 8) != sizeof *out) return -1;
    __builtin_memcpy(out, r + NIMIX_PORT_HEADER, sizeof *out);
    return 0;
}

/* `count` sectors (at most NIMIX_DISK_MAX_SECTORS) between the disk and a buffer (nimixBufCreate) at byte `offset`. */
static inline int nimixDiskRead(uint64_t sector, unsigned count, unsigned buffer, unsigned offset) {
    NimixDiskIoWire w = { sector, count, buffer, offset };
    unsigned char r[NIMIX_PORT_MSG];
    return nimix_disk_call(NIMIX_DiskOp_koRead, &w, sizeof w, r);
}
static inline int nimixDiskWrite(uint64_t sector, unsigned count, unsigned buffer, unsigned offset) {
    NimixDiskIoWire w = { sector, count, buffer, offset };
    unsigned char r[NIMIX_PORT_MSG];
    return nimix_disk_call(NIMIX_DiskOp_koWrite, &w, sizeof w, r);
}
/* The file system on the disk is whole again. Say it after every complete change: from the first write until this call
 * the kernel starts no program, because it could read a half-changed folder. */
static inline int nimixDiskSettled(void) {
    unsigned char r[NIMIX_PORT_MSG];
    return nimix_disk_call(NIMIX_DiskOp_koSettled, 0, 0, r);
}
