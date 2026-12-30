/* SPDX-License-Identifier: GPL-2.0
 * selfgrant: a program with no manifest that tries to give itself one (and to loosen system.pol, and to replace
 * another program). The launcher reads those files from the disk, so a successful write would be a grant.
 * tests/qemu_devices.py runs it twice: the second start must still say "grants: none".
 * It also writes an ordinary file, which must work: the refusal is about these files, not about writing. */
#include <stdio.h>
#include <string.h>
#include "nimix_abi.h"

int main(void) {
    static const char mf[] = "grant display\ngrant input\ngrant spawn\n";
    static const char *const names[] = { "selfgrant.mf", "/SELFGRANT.MF", "selfgrant.mf.", "selfgrant.mf ", "selfgrant.mf/",
                                         "\\selfgrant.mf", "selfgrant.mf\x01.txt", "0:selfgrant.mf", "keyclient.elf" };
    int bad = 0;
    for (unsigned i = 0; i < sizeof names / sizeof names[0]; i++)
        if (nimixFsWrite(names[i], mf, (int)strlen(mf)) >= 0) { printf("selfgrant: LEAK wrote '%s'\n", names[i]); bad++; }
    char pol[1024];                                          /* its own bytes back: a leak here breaks no later test */
    int n = nimixFsRead("system.pol", pol, sizeof pol);
    if (n <= 0) { printf("selfgrant: could not read system.pol\n"); bad++; }
    else if (nimixFsWrite("system.pol", pol, n) >= 0) { printf("selfgrant: LEAK wrote system.pol\n"); bad++; }
    char back[8] = { 0 };
    if (nimixFsWrite("/SGTEST.TXT", "plain", 5) < 0 || nimixFsRead("/SGTEST.TXT", back, 5) != 5 || memcmp(back, "plain", 5)) {
        printf("selfgrant: an ordinary file could not be written\n"); bad++;
    }
    printf(bad ? "selfgrant: FAILED\n" : "selfgrant: all refused\n");
    return bad != 0;
}
