/* SPDX-License-Identifier: GPL-2.0
 * The audio server's way to the speaker: whole blocks through the sound port (libnimix/nimix_sound.h), by way of one buffer
 * the server owns. */
#include "nimix_sound.h"

static unsigned buffer;                 /* handle */

void *speakerOpen(int blockBytes) {     /* where the next block is to be written; NULL without a speaker of the expected kind */
    NimixSoundInfoWire i;
    if (nimixSoundInfo(&i) != 0 || i.rate != 44100 || i.channels != 2 || i.sampleBytes != 2 || (int)i.blockBytes != blockBytes) return 0;
    int h = nimixBufCreate(blockBytes);
    if (h <= 0) return 0;
    buffer = (unsigned)h;
    return nimixBufMap(buffer);
}
int speakerPlay(int blockBytes) { return nimixSoundPlay(buffer, 0, (unsigned)blockBytes); }
int speakerQueued(void) { return nimixSoundQueued(); }
int speakerEnd(void) { return nimixSoundEnd(); }
