# SPDX-License-Identifier: GPL-2.0
## FatFs disk I/O bridge — exports C-callable symbols that diskio_virtio.c
## calls through. Replaces ATA PIO with virtio-blk sector I/O.
##
## Exported:
##   nimixBlkRead(sector, buf) → int   (0=ok, -1=error)
##   nimixBlkWrite(sector, buf) → int
##   nimixBlkReady() → int             (1=ready, 0=not ready)

import virtio_blk
import ../../core/debug

var diskKernelMayUse*: proc(write: bool): bool {.nimcall.}
  ## Installed by kernel/disk: may the kernel's file code use the disk now? nil (before that): it may.

proc refused(write: bool): bool = diskKernelMayUse != nil and not diskKernelMayUse(write)

proc nimixBlkReady(): cint {.exportc, cdecl.} =
  when defined(virtioTrace):  # -d:virtioTrace: per-request trace
    earlyPutString("[TRACE diskio] nimixBlkReady, ready="); earlyPutInt(if gVirtioBlkReady: 1 else: 0); earlyPutString("\n")
  if gVirtioBlkReady and not refused(write = false): 1 else: 0

proc nimixBlkRead(sector: uint64; buf: pointer): cint {.exportc, cdecl.} =
  when defined(virtioTrace):  # -d:virtioTrace: per-request trace
    earlyPutString("[TRACE diskio] nimixBlkRead sector="); earlyPutInt(int64(sector)); earlyPutString("\n")
  let ok = not refused(write = false) and virtioBlkRead(sector, buf)
  when defined(virtioTrace):  # -d:virtioTrace: per-request trace
    earlyPutString("[TRACE diskio] nimixBlkRead done, ok="); earlyPutInt(if ok: 1 else: 0); earlyPutString("\n")
  if ok: 0 else: -1

proc nimixBlkWrite(sector: uint64; buf: pointer): cint {.exportc, cdecl.} =
  if not refused(write = true) and virtioBlkWrite(sector, buf): 0 else: -1
