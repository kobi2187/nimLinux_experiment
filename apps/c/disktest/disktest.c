/* SPDX-License-Identifier: GPL-2.0
 * disktest — the legitimate holder of the disk port (manifest: grant disk), for tests/qemu_devices.py.
 * It reads and writes sectors, tries requests that must be refused, checks that the kernel's own file calls are refused
 * meanwhile, and renames NOTES.TXT to MOVED.TXT by editing the raw directory: after it exits the kernel must see that.
 * `disktest wipe` only clears the boot sector, and makes no file call (a refused file call would by itself make
 * the kernel read the disk again): afterwards the kernel must find no file system. FOR A THROW-AWAY DISK.
 * `disktest hold` writes a sector (unchanged), says only 5 s later that the change is complete, and holds the disk 5 s more. */
#include <stdio.h>
#include <string.h>
#include "nimix_abi.h"
#include "nimix_disk.h"

static int bad;
#define CHECK(c) do { if (!(c)) { printf("disktest: FAIL line %d: %s\n", __LINE__, #c); bad++; } } while (0)

int main(void) {
    NimixDiskInfoWire info;
    if (nimixDiskInfo(&info) != 0) { printf("disktest: FAIL no disk\n"); return 1; }
    CHECK(info.sectors > 1000 && info.sectorBytes == 512 && info.maxSectors == NIMIX_DISK_MAX_SECTORS);
    const unsigned size = NIMIX_DISK_MAX_SECTORS * 512;
    unsigned h = (unsigned)nimixBufCreate((int)size), h2 = (unsigned)nimixBufCreate((int)size);
    unsigned char *b = nimixBufMap(h), *b2 = nimixBufMap(h2);
    uint64_t last = info.sectors - 1;
    char arg[8] = { 0 };
    if (nimixGetArgs(arg, sizeof arg - 1) > 0 && !strncmp(arg, "wipe", 4)) {
        memset(b, 0, 512);
        CHECK(nimixDiskWrite(0, 1, h, 0) == 0);
        printf(bad ? "disktest: FAILED\n" : "disktest: wiped\n");
        return bad != 0;
    }

    if (!strncmp(arg, "hold", 4)) {
        CHECK(nimixDiskRead(last, 1, h, 0) == 0 && nimixDiskWrite(last, 1, h, 0) == 0);
        printf("disktest: in the middle of a change\n");
        nimixSleep(500);
        CHECK(nimixDiskSettled() == 0);
        printf("disktest: settled\n");
        nimixSleep(500);
        printf(bad ? "disktest: FAILED\n" : "disktest: held\n");
        return bad != 0;
    }

    CHECK(nimixDiskRead(0, 1, h, 0) == 0 && b[510] == 0x55 && b[511] == 0xAA);     /* the boot sector */
    CHECK(nimixDiskRead(last, 1, h, 0) == 0);                                       /* write, read back, restore */
    memset(b2, 0xA7, size);
    CHECK(nimixDiskWrite(last, 1, h2, 512) == 0);
    memset(b2, 0, size);
    CHECK(nimixDiskRead(last, 1, h2, 1024) == 0 && b2[1024] == 0xA7 && b2[1535] == 0xA7 && b2[1023] == 0 && b2[1536] == 0);
    CHECK(nimixDiskWrite(last, 1, h, 0) == 0);

    CHECK(nimixDiskRead(info.sectors, 1, h, 0) == -1);                              /* must be refused */
    CHECK(nimixDiskRead(last, 2, h, 0) == -1);
    CHECK(nimixDiskRead(~0ull, 2, h, 0) == -1);
    CHECK(nimixDiskRead(0, 0, h, 0) == -1);
    CHECK(nimixDiskRead(0, NIMIX_DISK_MAX_SECTORS + 1, h, 0) == -1);
    CHECK(nimixDiskRead(0, 1, h, size - 511) == -1);
    CHECK(nimixDiskRead(0, 1, 0x7777, 0) == -1);                                    /* not a buffer of ours */
    CHECK(nimixBufSeal(h2) >= 0);
    CHECK(nimixDiskRead(0, 1, h2, 0) == -1);                                        /* a sealed buffer cannot be read into */

    static char file[4096];
    CHECK(nimixFsRead("notes.txt", file, sizeof file) < 0);                         /* one user of the disk at a time */
    CHECK(nimixFsWrite("intruder.txt", "x", 1) < 0);

    int moved = 0;
    for (uint64_t s = 0; s < info.sectors && !moved; s += NIMIX_DISK_MAX_SECTORS) {
        unsigned n = info.sectors - s < NIMIX_DISK_MAX_SECTORS ? (unsigned)(info.sectors - s) : NIMIX_DISK_MAX_SECTORS;
        if (nimixDiskRead(s, n, h, 0) != 0) { CHECK(!"scan"); break; }
        for (unsigned i = 0; i + 32 <= n * 512; i += 32)
            if (!memcmp(b + i, "NOTES   TXT", 11)) {
                memcpy(b + i, "MOVED", 5);
                CHECK(nimixDiskWrite(s + i / 512, 1, h, i / 512 * 512) == 0);
                moved = 1; break;
            }
    }
    CHECK(moved);
    printf(bad ? "disktest: FAILED\n" : "disktest: ok\n");
    return bad != 0;
}
