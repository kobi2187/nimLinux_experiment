/* SPDX-License-Identifier: GPL-2.0
 * FatFs' disk layer for the file server: sectors through the disk port (libnimix/nimix_disk.h), by way of one buffer
 * the server owns. The kernel's own copy is vendor/fatfs/diskio_virtio.c. */
#include "ff.h"
#include "diskio.h"
#include <stdint.h>
#include "nimix_disk.h"

void *memcpy(void *, const void *, __SIZE_TYPE__);

static unsigned buffer;                 /* handle; 0 until the disk is ready */
static unsigned char *bytes;
static uint64_t sectors;

DSTATUS disk_initialize(BYTE pdrv) {
    if (pdrv != 0) return STA_NOINIT;
    if (buffer) return 0;
    NimixDiskInfoWire info;
    if (nimixDiskInfo(&info) != 0 || info.sectorBytes != 512) return STA_NODISK | STA_NOINIT;
    int h = nimixBufCreate(NIMIX_DISK_MAX_SECTORS * 512);
    if (h <= 0) return STA_NOINIT;
    bytes = nimixBufMap((unsigned)h);
    if (!bytes) return STA_NOINIT;
    buffer = (unsigned)h; sectors = info.sectors;
    return 0;
}

DSTATUS disk_status(BYTE pdrv) { return pdrv == 0 && buffer ? 0 : STA_NOINIT; }

DRESULT disk_read(BYTE pdrv, BYTE *buf, LBA_t sector, UINT count) {
    if (pdrv != 0 || !buffer) return RES_NOTRDY;
    while (count) {
        UINT n = count < NIMIX_DISK_MAX_SECTORS ? count : NIMIX_DISK_MAX_SECTORS;
        if (nimixDiskRead(sector, n, buffer, 0) != 0) return RES_ERROR;
        memcpy(buf, bytes, n * 512u);
        buf += n * 512u; sector += n; count -= n;
    }
    return RES_OK;
}

DRESULT disk_write(BYTE pdrv, const BYTE *buf, LBA_t sector, UINT count) {
    if (pdrv != 0 || !buffer) return RES_NOTRDY;
    while (count) {
        UINT n = count < NIMIX_DISK_MAX_SECTORS ? count : NIMIX_DISK_MAX_SECTORS;
        memcpy(bytes, buf, n * 512u);
        if (nimixDiskWrite(sector, n, buffer, 0) != 0) return RES_ERROR;
        buf += n * 512u; sector += n; count -= n;
    }
    return RES_OK;
}

DRESULT disk_ioctl(BYTE pdrv, BYTE cmd, void *buf) {
    if (pdrv != 0) return RES_PARERR;
    switch (cmd) {
        case CTRL_SYNC:        return RES_OK;             /* an answered write is done (ipc/ports/disk_port.nim) */
        case GET_SECTOR_COUNT: *(LBA_t *)buf = (LBA_t)sectors; return RES_OK;
        case GET_SECTOR_SIZE:  *(WORD *)buf = 512; return RES_OK;
        case GET_BLOCK_SIZE:   *(DWORD *)buf = 1; return RES_OK;
        default:               return RES_PARERR;
    }
}

void filesDiskSettled(void) { nimixDiskSettled(); }

DWORD get_fattime(void) { return ((DWORD)(2026 - 1980) << 25) | (1 << 21) | (1 << 16); }   /* no clock wired in yet */
