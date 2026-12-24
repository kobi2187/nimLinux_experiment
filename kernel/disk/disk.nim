# SPDX-License-Identifier: GPL-2.0
## The disk's device module, behind the disk port (ipc/ports/disk_port.nim).
##
## ONE USER AT A TIME. The kernel's FAT code and a program must never both use the disk: each keeps parts of the file
## system in memory, and one would overwrite what the other wrote. So while a program holds the port, the kernel's file
## code is refused (`kernelMayUse`, asked before every sector). When the program lets go, the kernel forgets what it had
## cached (`gForget`), because the program may have changed anything.
import ../buffers/kbuffers
import ../ports/kports
import ../../drivers/virtio/virtio_blk
import ../../drivers/virtio/diskio_virtio
import ../../ipc/ports/port
import ../../ipc/ports/disk_port
import ../../core/log

static: doAssert DiskSectorBytes == BlkSectorSize

var
  gForget: proc() {.nimcall.}     ## makes the kernel's file system read everything from the disk again
  gToldRefused: bool              ## one log line per holder, not one per refused sector

proc kernelMayUse(): bool {.nimcall.} =
  if not kportHeldByProgram(pkDisk): return true
  if not gToldRefused:
    gToldRefused = true
    klog(llWarn, "disk: a program holds it; the kernel's file code is refused until it lets go")
  false

proc diskHandler(ctx: pointer; req: PortMsg; rep: var PortMsg) {.nimcall.} =
  ## Reached only through the disk port, in its single holder's own system call: the handle is the right.
  var op: DiskOp
  let s = diskOpOf(req, op)
  if s != psOk: rep.status = s; return
  if not gVirtioBlkReady: rep.status = psNoDevice; return
  case op                                           # exhaustive: a new DiskOp will not compile until handled
  of koInfo:
    putPayload(rep, DiskInfoWire(sectors: gVirtioBlk.numSectors, sectorBytes: DiskSectorBytes, maxSectors: MaxDiskSectors))
  of koRead, koWrite:
    var q: DiskIoWire
    if not getPayload(req, q): rep.status = psBadArg; return
    var base: uint64
    var size: int
    let mine = if op == koRead: kbufWritable(q.handle, base, size) else: kbufReadable(q.handle, base, size)
    if not mine: rep.status = psBadArg; return      # only a buffer the caller may use this way right now
    let ok = checkDiskIo(q, gVirtioBlk.numSectors, uint64(size))
    if ok != psOk: rep.status = ok; return
    for i in 0'u64 ..< uint64(q.count):
      let at = cast[pointer](base + uint64(q.offset) + i * DiskSectorBytes)
      let done = if op == koRead: virtioBlkRead(q.sector + i, at) else: virtioBlkWrite(q.sector + i, at)
      if not done: rep.status = psIoError; return   # some sectors before it may already be done

proc released() {.nimcall.} =
  gToldRefused = false
  if gForget != nil: gForget()

proc diskInit*(forget: proc() {.nimcall.}) =
  ## Install the device module, and the rule that keeps the kernel's file code away while a program holds the disk.
  gForget = forget
  diskKernelMayUse = kernelMayUse
  kportInstallModule(pkDisk, diskHandler, released)
