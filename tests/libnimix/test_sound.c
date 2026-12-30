/* SPDX-License-Identifier: GPL-2.0
 * Host test of libnimix/nimix_sound.h. Usage: test_sound <port_vectors.txt>.
 * Every "sound" line of the GENERATED vectors: the library function must send exactly the bytes the real Nim encoder made.
 * Then replies are read back, and every port status maps to the documented return value. */
#include <stdio.h>
#include <string.h>
#include "../../libnimix/nimix_sound.h"

static int fails;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); fails++; } } while (0)

static unsigned char last_req[NIMIX_PORT_MSG];
static int last_len, have_port;
static unsigned reply_status;

int nimixPortCall(NimixHandle h, void *buf, int len, int cap) {
    unsigned char *m = buf; (void)cap;
    if (!have_port || h != NIMIX_BOOTSTRAP_HANDLE + 1) return -1;          /* the port is the second handle given */
    unsigned op = nimix_le16(m + 2), plen = 0;
    if (op == NIMIX_PORT_DESCRIBE_OP) { m[0] = NIMIX_MsgClass_mcReply; m[1] = 0; m[8] = 1; m[12] = NIMIX_PortKind_pkSound; return 13; }
    memcpy(last_req, m, len); last_len = len;
    if (reply_status == NIMIX_PortStatus_psOk && op == NIMIX_SoundOp_soInfo) {
        NimixSoundInfoWire w = { 44100, 2, 2, 4096, 21 };
        memcpy(m + NIMIX_PORT_HEADER, &w, sizeof w); plen = sizeof w;
    }
    if (reply_status == NIMIX_PortStatus_psOk && op == NIMIX_SoundOp_soQueued) {
        NimixSoundQueuedWire w = { 7 };
        memcpy(m + NIMIX_PORT_HEADER, &w, sizeof w); plen = sizeof w;
    }
    m[0] = NIMIX_MsgClass_mcReply; m[1] = (unsigned char)reply_status; m[8] = (unsigned char)plen; m[9] = 0;
    return (int)(NIMIX_PORT_HEADER + plen);
}

int main(int argc, char **argv) {
    if (argc < 2) { printf("usage: test_sound <port_vectors.txt>\n"); return 2; }
    NimixSoundInfoWire info;
    CHECK(nimixSoundInfo(&info) == NIMIX_E_NO_SOUND_PORT && nimixSoundPlay(7, 0, 4) == NIMIX_E_NO_SOUND_PORT);
    have_port = 1;
    FILE *f = fopen(argv[1], "r");
    if (!f) { printf("FAIL cannot open %s\n", argv[1]); return 1; }
    char line[1024], kind[16], want[600], have[2 * NIMIX_PORT_MSG + 1];
    int seen = 0;
    while (fgets(line, sizeof line, f)) {
        unsigned h = 0, o = 0, n = 0;
        if (sscanf(line, "sound %15s %u %u %u", kind, &h, &o, &n) < 1) continue;
        if (!strcmp(kind, "info")) CHECK(nimixSoundInfo(&info) == 0);
        else if (!strcmp(kind, "play")) CHECK(nimixSoundPlay(h, o, n) == 0);
        else if (!strcmp(kind, "queued")) CHECK(nimixSoundQueued() == 7);
        else if (!strcmp(kind, "end")) CHECK(nimixSoundEnd() == 0);
        else CHECK(!"known request");
        CHECK(sscanf(strstr(line, "= "), "= %599s", want) == 1);
        for (int i = 0; i < last_len; i++) sprintf(have + 2 * i, "%02x", last_req[i]);
        if (strcmp(want, have)) { printf("FAIL %s sent %s, wanted %s\n", kind, have, want); fails++; }
        seen++;
    }
    fclose(f);
    CHECK(seen == 4);
    CHECK(info.rate == 44100 && info.channels == 2 && info.sampleBytes == 2 && info.blockBytes == 4096 && info.maxQueued == 21);
    reply_status = NIMIX_PortStatus_psBadArg;   CHECK(nimixSoundPlay(7, 0, 3) == -1);
    reply_status = NIMIX_PortStatus_psFull;     CHECK(nimixSoundPlay(7, 0, 4) == NIMIX_E_SOUND_WAIT);
    reply_status = NIMIX_PortStatus_psBusy;     CHECK(nimixSoundEnd() == NIMIX_E_SOUND_WAIT);
    reply_status = NIMIX_PortStatus_psNoDevice; CHECK(nimixSoundQueued() == NIMIX_E_NO_SOUND);
    reply_status = NIMIX_PortStatus_psIoError;  CHECK(nimixSoundEnd() == NIMIX_E_SOUND_FAILED);
    printf(fails ? "test_sound: %d FAILED\n" : "test_sound: all ok\n", fails);
    return fails != 0;
}
