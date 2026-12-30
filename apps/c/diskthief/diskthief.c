/* SPDX-License-Identifier: GPL-2.0
 * diskthief — a program with no manifest that tries to use the raw disk (attack test for the disk port). Every way must
 * be refused; any success prints "diskthief: LEAK". */
#include <stdio.h>
#include <string.h>
#include "nimix_abi.h"
#include "nimix_disk.h"

int main(void) {
    int leaks = 0;
    unsigned h = (unsigned)nimixBufCreate(4096);          /* a real buffer of its own: the strongest request */
    NimixDiskInfoWire info;
    if (nimixDiskInfo(&info) != NIMIX_E_NO_DISK_PORT) { printf("diskthief: LEAK info answered\n"); leaks++; }
    if (nimixDiskRead(0, 1, h, 0) != NIMIX_E_NO_DISK_PORT) { printf("diskthief: LEAK read answered\n"); leaks++; }
    if (nimixDiskWrite(0, 1, h, 0) != NIMIX_E_NO_DISK_PORT) { printf("diskthief: LEAK write answered\n"); leaks++; }
    NimixDiskIoWire w = { 0, 1, h, 0 };
    unsigned char r[NIMIX_PORT_MSG];
    for (unsigned gen = 0; gen < 4; gen++)                /* every handle value of the first generations */
        for (unsigned i = 0; i < 256; i++)
            for (unsigned op = 0; op <= NIMIX_DiskOp_koWrite; op++)
                if (nimix_port_request((gen << 16) | i, op, &w, sizeof w, r) >= 0) {
                    printf("diskthief: LEAK handle %x answered\n", (gen << 16) | i); leaks++;
                }
    printf(leaks ? "diskthief: LEAKED\n" : "diskthief: refused\n");
    return leaks != 0;
}
