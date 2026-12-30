/* SPDX-License-Identifier: GPL-2.0
 * soundtest — the legitimate holder of the sound port (manifest: grant sound), for tests/qemu_devices.py.
 * It tries requests that must be refused, then plays about a second of 440 Hz, scribbling over its buffer right after
 * every play: the recording must not show it. `soundtest cut` fills the queue with silence and ends without waiting:
 * the next holder must find the queue empty. */
#include <stdio.h>
#include <string.h>
#include "nimix_abi.h"
#include "nimix_sound.h"

static int bad;
#define CHECK(c) do { if (!(c)) { printf("soundtest: FAIL line %d: %s\n", __LINE__, #c); bad++; } } while (0)

static int play(unsigned h, unsigned bytes) {              /* waits for a place, 5 s at most */
    int e = NIMIX_E_SOUND_WAIT;
    for (int i = 0; i < 500 && (e = nimixSoundPlay(h, 0, bytes)) == NIMIX_E_SOUND_WAIT; i++) nimixSleep(1);
    return e;
}

int main(void) {
    NimixSoundInfoWire info;
    if (nimixSoundInfo(&info) != 0) { printf("soundtest: FAIL no sound\n"); return 1; }
    CHECK(info.rate == 44100 && info.channels == 2 && info.sampleBytes == 2 && info.blockBytes == 4096);
    CHECK(nimixSoundQueued() == 0);
    unsigned h = (unsigned)nimixBufCreate(8192);
    unsigned char *b = nimixBufMap(h);
    memset(b, 0, 8192);

    char arg[8] = { 0 };
    if (nimixGetArgs(arg, sizeof arg - 1) > 0 && !strncmp(arg, "cut", 3)) {
        int n = 0, e;
        while ((e = nimixSoundPlay(h, 0, 4096)) == 0 && n < 1000) n++;
        CHECK(e == NIMIX_E_SOUND_WAIT && n >= (int)info.maxQueued);
        CHECK(nimixSoundEnd() == NIMIX_E_SOUND_WAIT);
        printf(bad ? "soundtest: FAILED\n" : "soundtest: cut\n");
        return bad != 0;
    }

    CHECK(nimixSoundPlay(h, 0, 0) == -1);
    CHECK(nimixSoundPlay(h, 0, 4095) == -1);
    CHECK(nimixSoundPlay(h, 0, 4100) == -1);
    CHECK(nimixSoundPlay(h, 0, 0xFFFFFFFCu) == -1);
    CHECK(nimixSoundPlay(h, 4100, 4096) == -1);
    CHECK(nimixSoundPlay(h, 0xFFFFFFFCu, 8) == -1);
    CHECK(nimixSoundPlay(h + 1, 0, 4096) == -1);
    unsigned gone = (unsigned)nimixBufCreate(4096);
    CHECK(nimixBufClose(gone) >= 0 && nimixSoundPlay(gone, 0, 4096) == -1);
    CHECK(nimixSoundQueued() == 0);

    for (int block = 0, frame = 0; block < 43; block++) {   /* 43 x 1024 frames */
        short *s = (short *)b;
        for (int i = 0; i < 1024; i++, frame++) s[2 * i] = s[2 * i + 1] = (frame / 50) % 2 ? -8000 : 8000;
        CHECK(play(h, 4096) == 0);
        for (int i = 0; i < 2048; i++) s[i] = i % 2 ? 9000 : -9000;
    }
    memset(b, 0, 4096);
    CHECK(play(h, 4096) == 0);
    int e = NIMIX_E_SOUND_WAIT;
    for (int i = 0; i < 1000 && (e = nimixSoundEnd()) == NIMIX_E_SOUND_WAIT; i++) nimixSleep(1);
    CHECK(e == 0 && nimixSoundQueued() == 0);
    printf(bad ? "soundtest: FAILED\n" : "soundtest: ok\n");
    return bad != 0;
}
