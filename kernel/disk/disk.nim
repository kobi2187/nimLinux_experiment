# SPDX-License-Identifier: GPL-2.0
## The disk's device module, behind the disk port (ipc/ports/disk_port.nim).
##
## ONE USER AT A TIME. The kernel's FAT code and a program must never both use the disk: each keeps parts of the file
## system in memory, and one would overwrite what the other wrote. So while a program holds the port, the kernel's file
## code is refused (`kernelMayUse`, asked before every sector). When the program lets go, the kernel forgets what it had
## cached (`gForget`), because the program may have changed anything.
##
## ONE EXCEPTION: STARTING PROGRAMS. The file server holds the disk all the time, and the kernel still has to start programs
## (the server itself is one). So `diskReadProgram` may read, never write, while the disk is held. That is safe because:
##  - it forgets everything cached before each file, and reads the file in one go with interrupts off, so the holder
##    changes nothing meanwhile;
##  - it reads only when the holder has said that the file system is whole (`koSettled`). In the middle of a change a folder
##    can already include a cluster that still has old file contents in it, and those could be made to look like a manifest.
import ../buffers/kbuffers
import ../ports/kports
import ../../drivers/virtio/virtio_blk
import ../../drivers/virtio/diskio_virtio
import ../../ipc/ports/port
import ../../ipc/ports/disk_port
import ../../core/log
import ../../drivers/pit
import ../../arch/x86_64/cpu_primitives
import ../task_switch

static: doAssert DiskSectorBytes == BlkSectorSize

const SettleTicks = 200'u64         ## how long starting a program waits for a change to finish (2 s)

var
  gForget: proc() {.nimcall.}     ## makes the kernel's file system read everything from the disk again
  gRead: proc(path: cstring; buf: ptr byte; cap: int): int {.nimcall.}   ## a whole file through the kernel's file system, or -1
  gUnsettled: bool                ## the holder has written and has not said yet that the file system is whole
  gReadingProgram: bool           ## only ever true with interrupts off
  gToldRefused: bool              ## one log line per holder, not one per refused sector

proc kernelMayUse(write: bool): bool {.nimcall.} =
  if not kportHeldByProgram(pkDisk): return true
  if gReadingProgram and not write: return true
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
    if op == koWrite: gUnsettled = true
    for i in 0'u64 ..< uint64(q.count):
      let at = cast[pointer](base + uint64(q.offset) + i * DiskSectorBytes)
      let done = if op == koRead: virtioBlkRead(q.sector + i, at) else: virtioBlkWrite(q.sector + i, at)
      if not done: rep.status = psIoError; return   # some sectors before it may already be done

  of koSettled:
    gUnsettled = false

proc diskSettled*(): bool {.nimcall.} =
  ## Wait until programs can be read from the disk; false if the holder does not finish its change in time. Call it with
  ## interrupts off (they are on while it waits): when it answers true, that holds until the caller lets others run.
  let until = pitTicks() + SettleTicks
  while gUnsettled:
    if pitTicks() >= until:
      klog(llWarn, "disk: its holder is in the middle of a change; the program is not started")
      return false
    waitForTick()
  true

proc diskReadProgram*(path: cstring; buf: ptr byte; cap: int): int {.nimcall.} =
  ## Read a whole program, manifest or policy file, whoever holds the disk. Bytes read, or -1.
  if gRead == nil: return -1
  let was = disableInterrupts()
  result = -1
  if not kportHeldByProgram(pkDisk):
    restoreInterrupts(was)
    return gRead(path, buf, cap)
  if diskSettled():
    gForget()
    gReadingProgram = true
    result = gRead(path, buf, cap)
    gReadingProgram = false
  restoreInterrupts(was)

proc released() {.nimcall.} =
  gToldRefused = false
  gUnsettled = false
  if gForget != nil: gForget()

proc diskInit*(forget: proc() {.nimcall.}; read: proc(path: cstring; buf: ptr byte; cap: int): int {.nimcall.}) =
  ## Install the device module, and the rule that keeps the kernel's file code away while a program holds the disk.
  gForget = forget
  gRead = read
  diskKernelMayUse = kernelMayUse
  kportInstallModule(pkDisk, diskHandler, released)
