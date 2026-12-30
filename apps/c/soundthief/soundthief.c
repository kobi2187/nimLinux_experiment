/* SPDX-License-Identifier: GPL-2.0
 * soundthief — a program with no manifest that tries to use the speaker (attack test for the sound port). Every way must
 * be refused, also the two retired system calls that once let everybody play; any success prints "soundthief: LEAK". */
#include <stdio.h>
#include <string.h>
#include "nimix_abi.h"
#include "nimix_sound.h"

static long call(long nr, long a, long b) {
    long r;
    __asm__ volatile("syscall" : "=a"(r) : "a"(nr), "D"(a), "S"(b), "d"(0L) : "rcx", "r8", "r9", "r10", "r11", "memory");
    return r;
}

int main(void) {
    int leaks = 0;
    unsigned h = (unsigned)nimixBufCreate(4096);          /* a real buffer of its own: the strongest request */
    void *mem = nimixBufMap(h);
    memset(mem, 0x40, 4096);
    if (nimixSoundPlay(h, 0, 4096) != NIMIX_E_NO_SOUND_PORT) { printf("soundthief: LEAK play answered\n"); leaks++; }
    if (call(26, (long)mem, 4096) >= 0) { printf("soundthief: LEAK the old play call answered\n"); leaks++; }
    if (call(27, 0, 0) >= 0) { printf("soundthief: LEAK the old drain call answered\n"); leaks++; }
    NimixSoundPlayWire w = { h, 0, 4096 };
    unsigned char r[NIMIX_PORT_MSG];
    for (unsigned gen = 0; gen < 4; gen++)                /* every handle value of the first generations */
        for (unsigned i = 0; i < 256; i++)
            for (unsigned op = 0; op <= NIMIX_SoundOp_soEnd; op++)
                if (nimix_port_request((gen << 16) | i, op, &w, sizeof w, r) >= 0) {
                    printf("soundthief: LEAK handle %x answered\n", (gen << 16) | i); leaks++;
                }
    printf(leaks ? "soundthief: LEAKED\n" : "soundthief: refused\n");
    return leaks != 0;
}
