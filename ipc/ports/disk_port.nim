# SPDX-License-Identifier: GPL-2.0
## The disk port (M3): raw sectors, for the one program that holds this port's handle (meant for the file server).
## Whoever holds it can read and change every file, so it is as strong as all file permissions together.
##
## Requests (each answered): info, read, write, settled. No events. The sectors themselves never travel in the message:
## a request names a BUFFER the caller owns by its handle, like the display's present.
## There is no flush: the driver does not negotiate a write cache with the device, so an answered write was accepted
## by the device and nothing in this system still holds it.
import port

const
  DiskSectorBytes* = 512
  MaxDiskSectors* = 16'u32
    ## Most sectors in one request (8 KB). The driver polls with interrupts off, so this bounds how long they stay off.

type
  DiskOp* = enum
    koInfo           ## reply: DiskInfoWire
    koRead           ## request: DiskIoWire; disk to buffer (the caller must be able to write the buffer)
    koWrite          ## request: DiskIoWire; buffer to disk (the caller must be able to read the buffer)
    koSettled        ## no payload: the file system on the disk is whole again after the writes so far. Until the holder says
                     ## so, the kernel starts no program from the disk (kernel/disk/disk.nim says why)

  DiskInfoWire* {.packed.} = object
    sectors*: uint64                ## how many the disk has
    sectorBytes*, maxSectors*: uint32

  DiskIoWire* {.packed.} = object
    sector*: uint64                 ## the first one
    count*: uint32                  ## how many, 1 .. maxSectors
    handle*: uint32                 ## the buffer
    offset*: uint32                 ## where in the buffer, in bytes

proc diskRequest*(op: DiskOp): PortMsg =
  PortMsg(cls: mcRequest, status: psOk, op: uint16(ord(op)))

proc diskOpOf*(m: PortMsg; op: var DiskOp): PortStatus =
  ## The operation a request names, or psBadOp / psBadArg.
  if m.cls != mcRequest: return psBadArg
  if int(m.op) > ord(high(DiskOp)): return psBadOp
  op = DiskOp(m.op)
  psOk

func checkDiskIo*(q: DiskIoWire; diskSectors, bufBytes: uint64): PortStatus =
  ## Does the request stay inside the disk and inside the buffer? Written with subtractions, so that no value a
  ## program can send overflows.
  if q.count == 0: return psBadArg
  if q.count > MaxDiskSectors: return psTooBig
  if q.sector >= diskSectors or uint64(q.count) > diskSectors - q.sector: return psBadArg
  let bytes = uint64(q.count) * DiskSectorBytes
  if bytes > bufBytes or uint64(q.offset) > bufBytes - bytes: return psBadArg
  psOk
