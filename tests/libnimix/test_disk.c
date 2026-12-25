/* SPDX-License-Identifier: GPL-2.0
 * Host test of libnimix/nimix_disk.h. Usage: test_disk <port_vectors.txt>.
 * Every "disk" line of the GENERATED vectors: the library function must send exactly the bytes the real Nim encoder made.
 * Then replies are read back, and every port status maps to the documented return value. */
#include <stdio.h>
#include <string.h>
#include "../../libnimix/nimix_disk.h"

static int fails;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); fails++; } } while (0)

static unsigned char last_req[NIMIX_PORT_MSG];
static int last_len, have_port;
static unsigned reply_status;

int nimixPortCall(NimixHandle h, void *buf, int len, int cap) {
    unsigned char *m = buf; (void)cap;
    if (!have_port || h != NIMIX_BOOTSTRAP_HANDLE + 1) return -1;          /* the port is the second handle given */
    unsigned op = nimix_le16(m + 2), plen = 0;
    if (op == NIMIX_PORT_DESCRIBE_OP) { m[0] = NIMIX_MsgClass_mcReply; m[1] = 0; m[8] = 1; m[12] = NIMIX_PortKind_pkDisk; return 13; }
    memcpy(last_req, m, len); last_len = len;
    if (reply_status == NIMIX_PortStatus_psOk && op == NIMIX_DiskOp_koInfo) {
        NimixDiskInfoWire w = { 0x100000002ull, 512, 16 };
        memcpy(m + NIMIX_PORT_HEADER, &w, sizeof w); plen = sizeof w;
    }
    m[0] = NIMIX_MsgClass_mcReply; m[1] = (unsigned char)reply_status; m[8] = (unsigned char)plen; m[9] = 0;
    return (int)(NIMIX_PORT_HEADER + plen);
}

int main(int argc, char **argv) {
    if (argc < 2) { printf("usage: test_disk <port_vectors.txt>\n"); return 2; }
    NimixDiskInfoWire info;
    CHECK(nimixDiskInfo(&info) == NIMIX_E_NO_DISK_PORT && nimixDiskRead(0, 1, 7, 0) == NIMIX_E_NO_DISK_PORT);
    have_port = 1;
    FILE *f = fopen(argv[1], "r");
    if (!f) { printf("FAIL cannot open %s\n", argv[1]); return 1; }
    char line[1024], kind[16], want[600], have[2 * NIMIX_PORT_MSG + 1];
    int seen = 0;
    while (fgets(line, sizeof line, f)) {
        unsigned long long s = 0; unsigned n = 0, h = 0, o = 0;
        if (sscanf(line, "disk %15s %llu %u %u %u", kind, &s, &n, &h, &o) < 1) continue;
        if (!strcmp(kind, "info")) CHECK(nimixDiskInfo(&info) == 0);
        else if (!strcmp(kind, "read")) CHECK(nimixDiskRead(s, n, h, o) == 0);
        else if (!strcmp(kind, "write")) CHECK(nimixDiskWrite(s, n, h, o) == 0);
        else if (!strcmp(kind, "settled")) CHECK(nimixDiskSettled() == 0);
        else CHECK(!"known request");
        CHECK(sscanf(strstr(line, "= "), "= %599s", want) == 1);
        for (int i = 0; i < last_len; i++) sprintf(have + 2 * i, "%02x", last_req[i]);
        if (strcmp(want, have)) { printf("FAIL %s sent %s, wanted %s\n", kind, have, want); fails++; }
        seen++;
    }
    fclose(f);
    CHECK(seen == 4);
    CHECK(info.sectors == 0x100000002ull && info.sectorBytes == 512 && info.maxSectors == 16);
    reply_status = NIMIX_PortStatus_psBadArg;   CHECK(nimixDiskRead(0, 1, 7, 0) == -1);
    reply_status = NIMIX_PortStatus_psTooBig;   CHECK(nimixDiskWrite(0, 99, 7, 0) == -1);
    reply_status = NIMIX_PortStatus_psNoDevice; CHECK(nimixDiskInfo(&info) == NIMIX_E_NO_DISK);
    reply_status = NIMIX_PortStatus_psIoError;  CHECK(nimixDiskWrite(0, 1, 7, 0) == NIMIX_E_DISK_FAILED);
    printf(fails ? "test_disk: %d FAILED\n" : "test_disk: all ok\n", fails);
    return fails != 0;
}
