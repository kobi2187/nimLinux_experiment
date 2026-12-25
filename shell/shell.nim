# SPDX-License-Identifier: GPL-2.0
## NimixOS Interactive Shell — Slice 1
##
## Serial-based command interpreter. Reads from COM1, echoes input,
## executes built-in commands on Enter. This is the first interactive
## layer of the OS — proves the full kernel stack is working.
##
## To use: connect to QEMU serial with:  make qemu  (reads stdin/stdout)
## Commands: help, version, meminfo, clear, model

import ../core/serial
import ../core/log
import ../mm/physical_manager   # for PhysicalMemManager type
import ../kernel/config          # for KernelModel, IsSasos, IsMicrokernel
import ../runtime/wasm_runner
import ../runtime/elf_loader
import ../fs/fatfs
import ../apps/ping/ping_embedded
import ../kernel/abi/app_args
import ../mm/user_window
import devtest
import ../core/klog_ring
import ../kernel/console/console_input
import ../arch/x86_64/syscall_gate
import ../mm/region_allocator
import ../mm/sip_heap
import ../kernel/process_table
import ../kernel/task_switch
import ../core/ptr_helpers
import ../drivers/pci/pci_device
import ../drivers/virtio/virtio_net
import ../drivers/pit
import ../arch/x86_64/cpu_primitives
import ../ipc/handles/handle_table
import ../ipc/handles/channel
import ../kernel/handles/khandles
import ../kernel/buffers/kbuffers
import ../kernel/space/kspace
import ../kernel/process/launcher
import ../kernel/process/file_access
from ../servers/dispatch/dispatch_reg import skFiles, skAudio
import ../kernel/disk/disk
import ../kernel/process/usage
import ../kernel/abi/nimix_abi_proc     # procKillPid: the one way to kill a program
import ../kernel/ports/kports
import ../input/evdev_decode
import ../ipc/ports/input_port
import ../ipc/ports/port

const
  ShellPrompt = "nimixos> "
  InputMax    = 256

type
  ShellCommand* = enum
    scEmpty
    scUnknown
    scHelp
    scVersion
    scMeminfo
    scClear
    scModel
    scLoadPing      ## load ping — embedded WASM
    scMount         ## mount — mount FAT disk
    scKill          ## kill <pid> — end a program; only the shell can
    scRun           ## run <file> — load WASM from disk and execute
    scExec          ## exec <file> — load ELF from disk and jump to entry
    scLspci         ## lspci — list PCI devices
    scNetinfo       ## netinfo — virtio-net MAC and packet counts
    scDmesg         ## dmesg — kernel log ring (boot + driver messages)
    scDevtest       ## devtest <gpu|snd|net|input> — exercise a virtio device
    scChantest      ## chantest — handles and channels between this shell and a ring-3 program
    scIsotest       ## isotest — is one app's memory out of another running app's reach?
    scFiletest      ## filetest / filetest stop — the file server, a client and a hostile client
    scAudiotest     ## audiotest — the audio server, two programs playing at once, a hostile one and one without the grant
    scLeaktest      ## leaktest — programs that exit, crash or are killed leave nothing behind
    scDispatchtest  ## dispatchtest — the dispatcher, a file service, a hostile server and a client that cheats
    scKeytest       ## keytest — only the program given the input port sees keys; a keylogger gets nothing

# ── String helpers ─────────────────────────────────────────────────────────

proc trimInput(buf: openArray[char], len: int): (int, int) =
  ## Returns (first, last) indices of non-whitespace content in buf[0..<len].
  ## Returns (0, -1) if string is empty or all whitespace.
  var first = 0
  var last  = len - 1
  while first <= last and (buf[first] == ' ' or buf[first] == '\t' or
                           buf[first] == '\n' or buf[first] == '\r'):
    inc first
  while last >= first and (buf[last] == ' ' or buf[last] == '\t' or
                            buf[last] == '\n' or buf[last] == '\r'):
    dec last
  (first, last)

proc bufEq(buf: openArray[char], first, last: int, s: cstring): bool =
  ## Compare buf[first..last] with a cstring without allocating.
  var slen = 0
  while s[slen] != '\0': inc slen
  if last - first + 1 != slen: return false
  for i in 0..<slen:
    if buf[first + i] != s[i]: return false
  true

proc parseCommand*(buf: openArray[char], len: int): ShellCommand =
  ## Parse the input buffer into a ShellCommand without allocating.
  if len == 0: return scEmpty
  let (first, last) = trimInput(buf, len)
  if first > last:  return scEmpty
  if bufEq(buf, first, last, "help"):      return scHelp
  if bufEq(buf, first, last, "version"):   return scVersion
  if bufEq(buf, first, last, "meminfo"):   return scMeminfo
  if bufEq(buf, first, last, "clear"):     return scClear
  if bufEq(buf, first, last, "dmesg"):     return scDmesg
  if bufEq(buf, first, last, "model"):     return scModel
  if bufEq(buf, first, last, "load ping"):      return scLoadPing
  if bufEq(buf, first, last, "mount"):   return scMount
  if bufEq(buf, first, last, "lspci"):   return scLspci
  if bufEq(buf, first, last, "netinfo"): return scNetinfo
  if last - first >= 7 and bufEq(buf, first, first + 7, "devtest "): return scDevtest
  if bufEq(buf, first, last, "devtest"): return scDevtest
  if bufEq(buf, first, last, "chantest"): return scChantest
  if bufEq(buf, first, last, "isotest"): return scIsotest
  if bufEq(buf, first, last, "keytest"): return scKeytest
  if bufEq(buf, first, last, "dispatchtest"): return scDispatchtest
  if bufEq(buf, first, last, "leaktest"): return scLeaktest
  if bufEq(buf, first, last, "audiotest"): return scAudiotest
  if bufEq(buf, first, last, "filetest") or bufEq(buf, first, last, "filetest stop") or
     bufEq(buf, first, last, "filetest revoke"): return scFiletest
  # "run <file>", "exec <file>", "kill <pid>" — prefix match
  if last - first >= 3 and buf[first] == 'r' and buf[first+1] == 'u' and
     buf[first+2] == 'n' and buf[first+3] == ' ':  return scRun
  if last - first >= 4 and buf[first] == 'e' and buf[first+1] == 'x' and
     buf[first+2] == 'e' and buf[first+3] == 'c' and buf[first+4] == ' ':  return scExec
  if last - first >= 4 and bufEq(buf, first, first + 4, "kill ") or bufEq(buf, first, last, "kill"): return scKill
  scUnknown

# ── Command implementations ────────────────────────────────────────────────

proc cmdHelp() =
  kprint("Commands:\n")
  kprint("  help             - show this message\n")
  kprint("  version          - kernel version and model\n")
  kprint("  meminfo          - physical memory usage\n")
  kprint("  clear            - scroll past old output\n")
  kprint("  model            - current kernel architecture model\n")
  kprint("  mount            - mount FAT disk\n")
  kprint("  load ping        - run embedded ping WASM app\n")
  kprint("  kill <pid>       - end a program (ps shows the numbers)\n")
  kprint("  <name> [args]    - run name / name.elf (system, servers) / name.wasm (apps)\n")
  kprint("                     e.g. ls /, ps, top, stats, cat notes.txt, hello\n")
  kprint("  run <file.wasm>  - load and run WASM from disk\n")
  kprint("  exec <file.elf>  - load and execute ELF from disk\n")
  kprint("  lspci            - list PCI devices\n")
  kprint("  netinfo          - virtio-net MAC and packet counts\n")
  kprint("  dmesg            - kernel log (last 16 KB of klog output)\n")
  kprint("  devtest <dev>    - exercise gpu|snd|net|input (host-verifiable)\n")

proc cmdVersion() =
  kprint("NimixOS v0.1.0\n")

proc cmdModel() =
  kprint("Kernel model: ")
  kprint(KernelModel)
  kprint("\n")
  when IsSasos:
    kprint("  (Single Address Space OS - Singularity-style)\n")
  elif IsMicrokernel:
    kprint("  (Microkernel - hardware-isolated servers)\n")
  else:
    kprint("  (Monolithic - direct in-kernel calls)\n")

proc cmdDmesg() =
  if klogRingDropped() > 0:
    kprint("[... "); kprintInt(int64(klogRingDropped())); kprint(" earlier bytes dropped]\n")
  for c in klogRingChars(): defaultSerial.putChar(c)

proc cmdClear() =
  for i in 0..39: defaultSerial.putChar('\n')

proc cmdMount() =
  if fsMount():
    kprint("Disk mounted\n")
  else:
    kprint("Mount failed\n")

proc kprintKV(label: string; value: int64; unit: string) =
  kprint(label); kprintInt(value); kprint(unit)

proc cmdMeminfo(physMgr: PhysicalMemManager) =
  if physMgr == nil:
    kprint("Memory manager not available\n")
    return
  let totalMB = int64(physMgr.totalFrames) * 4096 div (1024 * 1024)
  let usedMB  = int64(physMgr.usedFrames)  * 4096 div (1024 * 1024)
  let freeMB  = totalMB - usedMB
  kprint("Physical memory:\n")
  kprintKV("  Total: ", totalMB, " MB\n")
  kprintKV("  Used:  ", usedMB,  " MB\n")
  kprintKV("  Free:  ", freeMB,  " MB\n")

proc printHex4(val: uint16) {.inline.} =
  defaultSerial.putHex(uint64(val), 4)

proc printHex2(val: uint8) {.inline.} =
  defaultSerial.putHex(uint64(val), 2)

proc cmdNetinfo() =
  if not gVirtioNetReady:
    kprint("virtio-net: not available\n")
    return
  var infoBuf: array[128, char]
  let n = virtioNetInfo(addr infoBuf[0], infoBuf.len)
  for i in 0..<n: defaultSerial.putChar(infoBuf[i])

proc cmdLspci() =
  pciScan()
  if gPciCount == 0:
    kprint("No PCI devices found.\n")
    return
  for i in 0..<gPciCount:
    let d = gPciDevices[i]
    kprint("[")
    printHex2(d.bus); kprint(":")
    printHex2(d.slot); kprint(".")
    defaultSerial.putHex(uint64(d.fn), 1)
    kprint("] ")
    printHex4(d.vendorId); kprint(":")
    printHex4(d.deviceId); kprint(" ")
    let name = pciDeviceName(d.vendorId, d.deviceId)
    if name != nil:
      defaultSerial.putString(name)
    else:
      kprint("unknown")
    kprint(" (class ")
    printHex2(d.classCode); kprint(" sub ")
    printHex2(d.subclass); kprint(")\n")


# Static buffer for disk-loaded files (512 KB)
var diskFileBuf: array[512 * 1024, byte]

proc cmdRun(filename: cstring) =
  ## Load a .wasm file from disk and execute it.
  if not fsMounted and not fsMount():
    kprint("No disk available\n")
    return
  kprint("Loading ")
  defaultSerial.putString(filename)
  kprint("...\n")
  let (res, nbytes) = fsReadInto(filename,
                                  cast[ptr byte](addr diskFileBuf[0]),
                                  diskFileBuf.len)
  if res != fOk:
    kprint("File read failed\n")
    return
  kprintInt(int64(nbytes))
  kprint(" bytes read\n")
  let r = wasmRun(cast[ptr byte](addr diskFileBuf[0]), nbytes)
  if r != wasmOk:
    kprint("WASM execution failed\n")

var gLastSpawnSlot*: int = -1
  ## The process slot and region slot of the program runPieElf started last (for the shell's tests).
var gLastSpawnRegion*: int = -1

var gShellLauncher: Handle
  ## The shell's process handle (it is the one ambient authority); policy duplicates it for apps.

var gSpawnGrant*: Handle
  ## A handle of THIS (the spawner's) task to give the next spawned program as its bootstrap handle.
  ## runPieElf moves it into the child's table before the child can run (a spawn-time grant).

proc runPieElf(filename: cstring; dataBuf: ptr byte; nbytes: int; appArgs: cstring) =
  ## Start a PIE ELF as a ring-3 task (kernel/process/launcher). The shell is the one ambient
  ## authority: it holds the process right itself and grants a child only what `gSpawnGrant` names.
  let me = khMe()
  if gShellLauncher == NoHandle: gShellLauncher = khNewLauncher(me)
  var grants: array[SpawnGrantMax, Grant]
  var nGrants = 0
  if gSpawnGrant != NoHandle:                   # the shell's own test hook: one explicit grant, first
    grants[0] = Grant(h: gSpawnGrant, rights: rtChannelDefault); nGrants = 1
  var fromPolicy: array[SpawnGrantMax, Grant]
  let nPol = manifestGrants(me, gShellLauncher, filename, fromPolicy)
  for i in 0 ..< nPol:
    grants[nGrants] = fromPolicy[i]; inc nGrants
  let pid = spawnPie(me, filename, dataBuf, nbytes, appArgs, grants.toOpenArray(0, nGrants - 1))
  if pid > 0 and gSpawnGrant != NoHandle: gSpawnGrant = NoHandle
  if pid < 0:
    # What the policy step made never reached a child: release it. chClose, not hsClose: closing the last handle of a
    # channel end has to free the channel. A handle that did move to the child is no longer ours (crBadHandle).
    for i in 0 ..< nPol: discard chClose(gHs, gCh, me, fromPolicy[i].h)
    kprint("spawn failed\n"); return
  khIntroduced(gLastSlot, uint32(pid))
  gLastSpawnSlot = gLastSlot
  gLastSpawnRegion = gLastRegion
  kprint("App spawned in ring 3\n")
  # Shell returns immediately; app runs in parallel via the preemptive scheduler.
  # Region and task slot are freed by abiExit when the app calls nimixExit().

proc launchElfBytes*(filename: cstring; dataBuf: ptr byte; nbytes: int; args: cstring = nil) =
  ## Load and spawn a PIE ELF from an in-memory buffer. Public — used by testMode.
  runPieElf(filename, dataBuf, nbytes, args)

proc runExecElf(dataBuf: ptr byte; nbytes: int) =
  ## Load and run a non-PIE (ET_EXEC) ELF at its fixed vaddr.
  let loaded = elfLoad(dataBuf, nbytes)
  if loaded.err != elfOk:
    kprint("ELF load failed\n"); return
  kprint("Jumping to ELF entry...\n")
  cast[proc() {.nimcall.}](loaded.entry)()

proc cmdExec(filename: cstring; appArgs: cstring = nil) =
  ## Load an ELF binary from disk and execute it.
  ## Detects PIE (ET_DYN) vs non-PIE (ET_EXEC) and dispatches accordingly.
  if not fsMounted and not fsMount():
    kprint("No disk available\n"); return
  kprint("Loading ELF: ")
  defaultSerial.putString(filename)
  kprint("...\n")
  let (res, nbytes) = fsReadInto(filename,
                                  cast[ptr byte](addr diskFileBuf[0]),
                                  diskFileBuf.len)
  if res != fOk:
    kprint("File read failed\n"); return
  let dataBuf = cast[ptr byte](addr diskFileBuf[0])
  if isPieElf(dataBuf):
    runPieElf(filename, dataBuf, nbytes, appArgs)
  else:
    runExecElf(dataBuf, nbytes)

# ── Argument extraction ────────────────────────────────────────────────────

proc extractArg[N: static int](buf: openArray[char]; first, last, skip: int;
                                dst: var array[N, char]) =
  ## Copy the token after `skip` bytes from `first` into `dst`, NUL-terminated.
  var si = first + skip
  while si <= last and buf[si] == ' ': inc si
  var di = 0
  while si <= last and di < N - 1:
    dst[di] = buf[si]; inc di; inc si
  dst[di] = '\0'

proc parsePid*(s: openArray[char]): uint32 =
  ## The program number in `s` (NUL-terminated), or 0, which no program has: not a number, or too long to be one.
  for i, c in s:
    if c == '\0': return
    if c notin {'0'..'9'} or i >= 9: return 0
    result = result * 10 + uint32(ord(c) - ord('0'))

proc cmdKill(arg: openArray[char]) =
  ## Built into the shell, because nothing else may do it: there is no syscall that ends another program.
  let pid = parsePid(arg)
  if pid == 0: kprint("Usage: kill <pid>\n")
  elif procKillPid(pid) == 0: kprint("killed\n")
  else: kprint("kill: no such program (or it is this shell)\n")

proc loadFile(name: cstring): int =
  ## Read a disk file into diskFileBuf without printing. Bytes read, or -1.
  diskReadProgram(name, cast[ptr byte](addr diskFileBuf[0]), diskFileBuf.len)

proc launchLoaded(name: cstring; nbytes: int; args: cstring) =
  ## Start what diskFileBuf holds, chosen by magic — not by extension:
  ## ELF  = system tool or server (its own ring-3 task),
  ## WASM = regular app (sandboxed; it reaches no server and no file).
  let p = cast[ptr UncheckedArray[byte]](addr diskFileBuf[0])
  if nbytes >= 4 and p[0] == 0x7f'u8 and p[1] == byte('E') and
     p[2] == byte('L') and p[3] == byte('F'):
    let dataBuf = cast[ptr byte](addr diskFileBuf[0])
    if isPieElf(dataBuf): runPieElf(name, dataBuf, nbytes, args)
    else: runExecElf(dataBuf, nbytes)
  elif nbytes >= 4 and p[0] == 0'u8 and p[1] == byte('a') and
       p[2] == byte('s') and p[3] == byte('m'):
    wasmSetArgs(args)
    if wasmRun(cast[ptr byte](addr diskFileBuf[0]), nbytes) != wasmOk:
      kprint("WASM execution failed\n")
  else:
    kprint("not an ELF or WASM file\n")

proc withSuffix(dst: var array[128, char]; name: openArray[char]; n: int;
                suffix: string) =
  ## dst = name[0..<n] & suffix, NUL-terminated (no heap).
  var k = 0
  while k < n and k < dst.len - suffix.len - 1:
    dst[k] = name[k]; inc k
  for c in suffix:
    dst[k] = c; inc k
  dst[k] = '\0'

proc cmdUnknown(buf: openArray[char], first, last: int) =
  ## `name [args]`: run a program from disk. Tries `name` as given, then
  ## `name.elf` (system tools + servers), then `name.wasm` (regular apps).
  var word: array[128, char]
  var n = 0
  var i = first
  while i <= last and buf[i] != ' ' and n < 100:
    word[n] = buf[i]; inc n; inc i
  var args: array[128, char]
  extractArg(buf, i, last, 0, args)
  var cand: array[128, char]
  for suffix in ["", ".elf", ".wasm"]:
    withSuffix(cand, word, n, suffix)
    let nbytes = loadFile(cast[cstring](addr cand[0]))
    if nbytes >= 0:
      launchLoaded(cast[cstring](addr cand[0]), nbytes,
                   cast[cstring](addr args[0]))
      return
  kprint("Unknown command: '")
  for j in first..last: defaultSerial.putChar(buf[j])
  kprint("' (no such program, .elf or .wasm, or the disk could not be read)\n")

# ── Shell input helpers ────────────────────────────────────────────────────

proc resetBuf(buf: var array[InputMax, char]; len: var int) =
  for i in 0..<len: buf[i] = '\0'
  len = 0

proc handleBackspace(buf: var array[InputMax, char]; len: var int) =
  if len == 0: return
  dec len; buf[len] = '\0'
  defaultSerial.putChar('\b'); defaultSerial.putChar(' '); defaultSerial.putChar('\b')

proc handleChar(buf: var array[InputMax, char]; len: var int; c: char) =
  if len >= InputMax - 1: return
  buf[len] = c; inc len; defaultSerial.putChar(c)

proc wasmLog(verb, label: string) =
  kprint("[wasm] "); kprint(verb); kprint(" "); kprint(label); kprint("\n")

proc runWasm(label: string; data: ptr byte; len: int) =
  wasmLog("loading", label)
  if wasmRun(data, len) != wasmOk: wasmLog("error running", label)

proc cmdChantest() =
  ## Plays the server of tests/qemu_devices.py `chan-*`: starts chantest.elf with ONE handle (its
  ## bootstrap channel end, badge 77) and talks to it. Prints "chan-kernel: ..." for the harness.
  let me = khMe()
  if me < 0: kprint("chan-kernel: FAIL no current task\n"); return
  var bad = 0
  proc fail(what: string) =
    inc bad
    kprint("chan-kernel: FAIL "); kprint(what); kprint("\n")
  var hA, hB: Handle
  if chCreate(gHs, gCh, me, rtChannelDefault, rtChannelDefault, 0, 77, hA, hB) != crOk:
    fail("create channel"); return
  # decoys: handles this task holds and the child will be told the values of, but cannot use
  var dA, dB: Handle
  if chCreate(gHs, gCh, me, rtChannelDefault, rtChannelDefault, 0, 0, dA, dB) != crOk:
    fail("create decoys"); return
  gSpawnGrant = hB
  var eA, eB: Handle
  if chCreate(gHs, gCh, me, rtChannelDefault, rtChannelDefault, 0, 0, eA, eB) != crOk:
    fail("create closer channel"); return
  let n = loadFile("chantest.elf")
  if n < 0: fail("chantest.elf not on disk"); gSpawnGrant = NoHandle; return
  launchLoaded("chantest.elf", n, nil)
  if gSpawnGrant != NoHandle: fail("the grant did not reach the child"); gSpawnGrant = NoHandle; return

  proc pollRead(h: Handle; msg: var array[300, byte]; len: var int; badge: var uint64;
                got: var array[ChMaxFlights, Handle]; nGot: var int): ChResult =
    let deadline = pitTicks() + 600
    while pitTicks() < deadline:
      let r = chRead(gHs, gCh, me, h, msg, len, badge, got, nGot)
      if r != crEmpty: return r
      waitForTick()
    crEmpty
  proc asStr(m: array[300, byte]; len: int): string =
    for i in 0 ..< len: result.add char(m[i])
  proc bytesOf(s: string): seq[byte] =
    for c in s: result.add byte(c)

  var m: array[300, byte]
  var len, nGot: int
  var badge: uint64
  var got: array[ChMaxFlights, Handle]
  proc sleepTicks(n: uint64) =
    let until = pitTicks() + n
    while pitTicks() < until:
      waitForTick()
  sleepTicks(100)                       # the child is blocked in its wait for about a second
  if chWrite(gHs, gCh, me, hA, bytesOf("hello")) != crOk: fail("write hello")
  if pollRead(hA, m, len, badge, got, nGot) != crOk or asStr(m, len) != "ping": fail("read ping")
  elif badge != 77: fail("badge of the child's handle is not 77")
  else: kprint("chan-kernel: ping badge=77 ok\n")
  if chWrite(gHs, gCh, me, hA, bytesOf("foreign:" & $uint32(dA) & " " & $uint32(dB))) != crOk:
    fail("write foreign")
  # the child's attacks on our decoys must change nothing: no message, nothing closed
  if pollRead(hA, m, len, badge, got, nGot) != crOk or asStr(m, len) != "here is y" or nGot != 1:
    fail("read the handle the child sent")
  else:
    let yh = got[0]
    if badge != 77: fail("badge on the message that carried the handle")
    if chQueued(gHs, gCh, me, dA) != 0 or chQueued(gHs, gCh, me, dB) != 0: fail("the child wrote to our decoys")
    if chPeerClosed(gHs, gCh, me, dA) or chPeerClosed(gHs, gCh, me, dB): fail("the child closed our decoys")
    if chWrite(gHs, gCh, me, yh, bytesOf("via y")) != crOk: fail("write through y")
    else: kprint("chan-kernel: handle received and used ok\n")
    # a burst for the child in ONE call, then a message that carries a handle: the child's batch
    # read must take the burst and stop in front of the handle
    var burst: seq[byte]
    for i in 0 ..< 10:
      let t = "r" & $i
      burst.add byte(t.len); burst.add 0'u8
      for c in t: burst.add byte(c)
    var written: int
    if chWriteBatch(gHs, gCh, me, hA, burst, 10, written) != crOk or written != 10: fail("write the burst")
    # give the child one end of a channel and close the other after a moment: its wait must end
    if chWrite(gHs, gCh, me, hA, bytesOf("closer"), [SendHandle(h: eB, rights: rtChannelDefault)]) != crOk:
      fail("send the closer end")
    sleepTicks(40)
    discard chClose(gHs, gCh, me, eA)
    # the child's burst of 12 (one batch call there): they arrive in order, stamped with badge 77
    var ordered = true
    for i in 0 ..< 12:
      if pollRead(hA, m, len, badge, got, nGot) != crOk or asStr(m, len) != "b" & $i or badge != 77:
        ordered = false
        break
    if not ordered: fail("the child's burst did not arrive in order with badge 77")
    else: kprint("chan-kernel: burst of 12 in order ok\n")
    # buffers in messages: LEND one to the child (we must not be able to use it meanwhile), get it
    # back with the child's reply in it; then the child MOVES one to us
    block:
      type
        SE {.packed.} = object
          h, rights, kind: uint32
        SL {.packed.} = object
          n: uint32
          ent: array[4, SE]
      let bi = abiBufCreate(4096)
      var base: uint64
      var size: int
      if bi <= 0 or not kbufReadable(uint32(bi), base, size): fail("create a buffer")
      else:
        let p = cast[ptr UncheckedArray[byte]](base)
        for k, c in "LEND-ME": p[k] = byte(c)
        var sl = SL(n: 1)
        sl.ent[0] = SE(h: uint32(bi), rights: 0, kind: 2)
        let lendMsg = "lend"
        if abiChanWrite(uint32(hA), unsafeAddr lendMsg[0], 4, addr sl) != 0: fail("send the lend")
        elif kbufReadable(uint32(bi), base, size): fail("a lent buffer was still usable by its lender")
        else: kprint("chan-kernel: lent buffer not usable by the lender ok\n")
        if pollRead(hA, m, len, badge, got, nGot) != crOk or asStr(m, len) != "returned":
          fail("the child did not return the lend")
        elif not kbufReadable(uint32(bi), base, size): fail("the lender did not get the buffer back")
        else:
          let q = cast[ptr UncheckedArray[byte]](base)
          var same = true
          for k, c in "REPLIED":
            if q[k] != byte(c): same = false
          if same: kprint("chan-kernel: lend returned with the child's reply ok\n")
          else: fail("the reply is not in the returned buffer")
      # the child's move: a message that carries a buffer handle, read with the buffer-aware read
      var gotF: array[ChMaxFlights, ForeignGot]
      var nGotF = 0
      var rr = crEmpty
      let waitUntil = pitTicks() + 600
      while pitTicks() < waitUntil:
        rr = chReadEx(gHs, gCh, me, hA, m, len, badge, got, nGot, gotF, nGotF)
        if rr != crEmpty: break
        waitForTick()
      if rr != crOk or asStr(m, len) != "move" or nGotF != 1 or gotF[0].kind != 1:
        fail("read the moved buffer: result " & $ord(rr) & ", message '" & asStr(m, len) & "', buffers " & $nGotF)
      elif not kbufReadable(gotF[0].h, base, size): fail("the moved buffer is not ours to read")
      else:
        let q = cast[ptr UncheckedArray[byte]](base)
        var same = true
        for k, c in "MOVED-TO-YOU":
          if q[k] != byte(c): same = false
        if same: kprint("chan-kernel: buffer moved to us ok\n")
        else: fail("the moved buffer holds the wrong bytes")
        discard abiBufClose(gotF[0].h)
      if bi > 0: discard abiBufClose(uint32(bi))
    if pollRead(hA, m, len, badge, got, nGot) != crOk: fail("read the child's report")
    else:
      let rep = asStr(m, len)
      kprint("chan-kernel: child reports "); kprint(rep); kprint("\n")
      if rep.len < 9 or rep[0 ..< 9] != "hostile:0": fail("the child's hostile checks did not all pass")
  # the child exits: its bootstrap handle goes with it, so we must see the peer close
  let deadline = pitTicks() + 600
  while not chPeerClosed(gHs, gCh, me, hA) and pitTicks() < deadline:
    waitForTick()
  if not chPeerClosed(gHs, gCh, me, hA): fail("no peer-closed after the child exited")
  else: kprint("chan-kernel: peer closed after exit ok\n")
  discard chClose(gHs, gCh, me, hA)
  discard chClose(gHs, gCh, me, dA)
  discard chClose(gHs, gCh, me, dB)
  if bad == 0: kprint("chan-kernel: ok\n")

proc waitTaskGone(slot: int; pid: uint32; maxTicks: uint64): bool =
  let until = pitTicks() + maxTicks
  while pitTicks() < until:
    if not procTable.tasks[slot].used or procTable.tasks[slot].pid != pid: return true
    waitForTick()
  false

proc launchProgram(name: cstring; args: cstring): tuple[slot: int, pid: uint32, region: int] =
  ## Start a program from disk (its manifest decides what it is granted). slot -1 if it did not start.
  gLastSpawnSlot = -1
  let n = loadFile(name)
  if n < 0: return (-1, 0'u32, -1)
  launchLoaded(name, n, args)
  if gLastSpawnSlot < 0: return (-1, 0'u32, -1)
  (gLastSpawnSlot, procTable.tasks[gLastSpawnSlot].pid, gLastSpawnRegion)

proc cmdIsotest() =
  ## Keeps a victim alive and sends attackers at its memory, each running at the same time on its own
  ## page tables. Prints "isotest-kernel: ..." for tests/qemu_devices.py. The victim's secrets are
  ## read here too, from the kernel's tables (where every region is mapped), to prove they are intact.
  const Offset = 0x200000'u64                       # the heap area of the region (the top 1 MB is the stack reserve)
  const Magic = 0x4E494D4958495351'u64
  var bad = 0
  proc fail(what: string) =
    inc bad
    kprint("isotest-kernel: FAIL "); kprint(what); kprint("\n")
  proc hex(v: uint64): string =
    const digits = "0123456789abcdef"
    var started = false
    for i in countdown(15, 0):
      let d = int((v shr (uint64(i) * 4)) and 15)
      if d != 0 or started or i == 0:
        started = true
        result.add digits[d]

  let victim = launchProgram("isotest.elf", "victim")
  if victim.slot < 0: fail("isotest.elf not on disk"); return
  let vbase = RegionBase + uint64(victim.region) * RegionSize
  let secret = cast[ptr uint64](vbase + Offset)
  # wait for the victim to plant its secret (read from the kernel's own tables)
  var until = pitTicks() + 500
  while secret[] != Magic and pitTicks() < until:
    waitForTick()
  if secret[] != Magic: fail("the victim never planted its secret"); return
  kprint("isotest-kernel: victim alive, region at 0x"); kprint(hex(vbase)); kprint("\n")

  # positive control: an app can use its OWN region and buffer while the victim is alive
  block:
    let a = launchProgram("isotest.elf", "own")
    if a.slot < 0 or not waitTaskGone(a.slot, a.pid, 500): fail("the control app did not finish")
    else: kprint("isotest-kernel: control finished\n")

  # the attacks: each runs as its own app, concurrently with the victim
  proc attack(label: string; mode: cstring; target: uint64) =
    var args: array[40, char]
    var k = 0
    for c in $mode: args[k] = c; inc k
    args[k] = ' '; inc k
    for c in hex(target): args[k] = c; inc k
    args[k] = '\0'
    let a = launchProgram("isotest.elf", cast[cstring](addr args[0]))
    if a.slot < 0: fail("could not start the attacker " & label); return
    if not waitTaskGone(a.slot, a.pid, 500): fail("the attacker " & label & " is still running")
    elif secret[] != Magic: fail("the secret changed after " & label)
    else:
      kprint("isotest-kernel: "); kprint(label); kprint(" contained\n")
  attack("read of the victim's region", "read", vbase + Offset)
  attack("write to the victim's region", "write", vbase + Offset)
  attack("read of the victim's region start", "read", vbase)
  attack("read of the victim's stack", "read", vbase + RegionSize - 64)
  attack("read of the victim's buffer", "read", ArenaBase)
  attack("write to the victim's buffer", "write", ArenaBase)
  attack("read of kernel memory", "read", 0x200000'u64)
  # the sharpest case: the attacker owns the very next page of the victim's 2 MB block
  attack("read of the victim's page from the next page of its block", "neighbor", ArenaBase)
  # the victim is untouched and finishes by itself
  if not waitTaskGone(victim.slot, victim.pid, 800): fail("the victim did not finish")
  if bad == 0: kprint("isotest-kernel: ok\n")

proc cmdKeytest() =
  ## Who sees the keyboard? A keylogger with no grant, a legitimate client granted the input port, and a
  ## second client that asks for it while the first holds it. Events are fed through the very decoder and
  ## port the virtio driver uses. Prints "keytest-kernel: ..." for tests/qemu_devices.py.
  var bad = 0
  proc fail(what: string) =
    inc bad
    kprint("keytest-kernel: FAIL "); kprint(what); kprint("\n")
  let me = khMe()
  kportConsoleEnsure(me)
  if not kportConsoleHolds(pkInput, me): fail("the console does not hold the port to begin with"); return
  let logger = launchProgram("keylog.elf", "")
  let c1 = launchProgram("keyclient.elf", "")
  if logger.slot < 0 or c1.slot < 0: fail("could not start keylog or keyclient"); return
  let c2 = launchProgram("keyclient.elf", "")          # the port is held by c1 now: this one is not given it
  if kportConsoleHolds(pkInput, me): fail("the console still holds the port after the launcher moved it")
  let settle = pitTicks() + 100                        # let the programs reach their read loops
  while pitTicks() < settle: waitForTick()
  kportInject(EvKey, 30, 1); kportInject(EvKey, 30, 0)                        # a key, down and up
  kportInject(EvRel, 0, 5); kportInject(EvRel, 1, -2); kportInject(EvSyn, 0, 0)   # a mouse move
  kportInject(EvRel, 8, 1); kportInject(EvSyn, 0, 0)                          # a wheel click
  kportInject(EvKey, 16, 1)                                                   # 'q' down: the client finishes
  if not waitTaskGone(c1.slot, c1.pid, 400): fail("the client did not finish")
  if c2.slot >= 0 and not waitTaskGone(c2.slot, c2.pid, 400): fail("the second client did not finish")
  if not waitTaskGone(logger.slot, logger.pid, 800): fail("the keylogger did not finish")
  kportConsoleEnsure(me)                               # the holder is gone: the console takes the port back
  if not kportConsoleHolds(pkInput, me): fail("the console did not get the port back")
  kportInject(EvKey, 31, 1)
  var ev: InputEvent
  if not kportConsoleNextEvent(me, ev) or ev.kind != ikKey or ev.code != 31:
    fail("the console did not receive a key after getting the port back")
  else:
    kprint("keytest-kernel: console took the port back\n")
  if bad == 0: kprint("keytest-kernel: ok\n")

proc cmdDispatchtest() =
  ## K2: start the dispatcher with a registration channel, then a file server (grant serve-files), a hostile
  ## network server (serve-net) and a client (dispatcher + files) that tries to cheat. The client prints the
  ## verdicts ("dispclient: ok"); this command prints "dispatchtest-kernel: ..." for tests/qemu_devices.py.
  var bad = 0
  proc fail(what: string) =
    inc bad
    kprint("dispatchtest-kernel: FAIL "); kprint(what); kprint("\n")
  let me = khMe()
  var regKept, regGiven: Handle
  if chCreate(gHs, gCh, me, rtChannelDefault, rtChannelDefault, 0, 0, regKept, regGiven) != crOk:
    fail("no channel for the registration"); return
  khDispatcherRegistry(regKept)
  gSpawnGrant = regGiven                                  # the dispatcher's bootstrap handle
  let disp = launchProgram("dispatch_server.elf", "")
  if disp.slot < 0: fail("the dispatcher did not start"); return
  let srv = launchProgram("dispserver.elf", "")
  let rogue = launchProgram("disprogue.elf", "")
  if srv.slot < 0 or rogue.slot < 0: fail("the servers did not start")
  let settle = pitTicks() + 50
  while pitTicks() < settle: waitForTick()
  # the C client first: the Nim client stops the file server when it is done
  let ccl = launchProgram("cdispclient.elf", "")
  if ccl.slot < 0: fail("the C client did not start")
  elif not waitTaskGone(ccl.slot, ccl.pid, 3000): fail("the C client did not finish")
  let cl = launchProgram("dispclient.elf", "")
  if cl.slot < 0: fail("the client did not start")
  elif not waitTaskGone(cl.slot, cl.pid, 3000): fail("the client did not finish")
  if srv.slot >= 0 and not waitTaskGone(srv.slot, srv.pid, 500): fail("the file server did not stop")
  if rogue.slot >= 0 and not waitTaskGone(rogue.slot, rogue.pid, 1500): fail("the hostile server did not finish")
  if procKillPid(disp.pid) != 0: fail("the dispatcher was already gone")
  khDispatcherRegistry(NoHandle)
  if chClose(gHs, gCh, me, regKept) != crOk: fail("the registration channel was already closed")
  if bad == 0: kprint("dispatchtest-kernel: ok\n")

type Launched = tuple[slot: int, pid: uint32, region: int]
var gFiletest: tuple[disp, server, client, rogue: Launched, reg: Handle]

type FiletestStep = enum ftStart, ftRevoke, ftStop

proc cmdFiletest(step: FiletestStep) =
  ## `filetest` starts the dispatcher, two clients and then the file server (which takes the disk, so it is last);
  ## `filetest revoke` takes files away from one running program, while another closes its dispatcher channel;
  ## then a program that was never approved asks, is approved, and loses the approval, all while it runs;
  ## `filetest stop` kills the server under the waiting client, starts another one and hangs up on it. Prints "filetest-kernel: ..." for tests/qemu_devices.py.
  var bad = 0
  proc fail(what: string) =
    inc bad
    kprint("filetest-kernel: FAIL "); kprint(what); kprint("\n")
  let me = khMe()
  proc prog(s: string): ProgramFile = doAssert parseProgram(s, result), s
  proc dir(s: string): FilePath = doAssert parsePath(s, result), s
  proc pause(ticks: uint64) =
    let until = pitTicks() + ticks
    while pitTicks() < until: waitForTick()
  if step == ftStart:
    if gFiletest.reg != NoHandle: fail("already running"); return
    var regGiven: Handle
    if chCreate(gHs, gCh, me, rtChannelDefault, rtChannelDefault, 0, 0, gFiletest.reg, regGiven) != crOk:
      fail("no channel for the registration"); return
    khDispatcherRegistry(gFiletest.reg)
    discard faApprove(me, prog("/filesclient.elf"), dir("/docs"), needRead)      # in place of a user who says yes
    discard faApprove(me, prog("/filesclient.elf"), dir("/docs/out"), needChange)
    gSpawnGrant = regGiven
    gFiletest.disp = launchProgram("dispatch_server.elf", "")
    gFiletest.client = launchProgram("filesclient.elf", "")
    gFiletest.rogue = launchProgram("filesclient.elf", "rogue")
    let settle = pitTicks() + 50                      # the client asks once while there is no server
    while pitTicks() < settle: waitForTick()
    gFiletest.server = launchProgram("files_server.elf", "")
    for p in [gFiletest.disp, gFiletest.client, gFiletest.rogue, gFiletest.server]:
      if p.slot < 0: fail("a program did not start")
    if bad == 0: kprint("filetest-kernel: started\n")
    return
  if gFiletest.reg == NoHandle: fail("not running"); return
  if step == ftRevoke:
    let loses = launchProgram("filesclient.elf", "loses")
    let dodges = launchProgram("filesclient.elf", "dodges")
    if loses.slot < 0 or dodges.slot < 0: fail("a program did not start"); return
    let working = pitTicks() + 100                    # let it work for a second
    while pitTicks() < working: waitForTick()
    if khRevoke(me, 0xFFFFFF'u32, skFiles): fail("revoked from a program that does not exist")
    if not khRevoke(me, loses.pid, skFiles): fail("the dispatcher was not told")
    if not waitTaskGone(loses.slot, loses.pid, 1500): fail("the program that loses its access did not finish")
    if not waitTaskGone(dodges.slot, dodges.pid, 1500): fail("the program that dodges did not finish")
    let asks = launchProgram("filesother.elf", "asks")
    if asks.slot < 0: fail("filesother.elf did not start"); return
    pause(100)
    if faApprove(me, prog("/filesother.elf"), dir("/docs"), needRead) != apAdded: fail("not approved")
    pause(100)
    if faRevoke(me, prog("/filesother.elf"), dir("/docs"), needRead) != rvRevoked: fail("not revoked")
    if not waitTaskGone(asks.slot, asks.pid, 1500): fail("the program that asks did not finish")
    if bad == 0: kprint("filetest-kernel: revoked\n")
    return
  if not waitTaskGone(gFiletest.rogue.slot, gFiletest.rogue.pid, 1000): fail("the hostile client did not finish")
  if procKillPid(gFiletest.server.pid) != 0: fail("the file server was already gone")
  if not waitTaskGone(gFiletest.client.slot, gFiletest.client.pid, 1000): fail("the client did not finish")
  kportConsoleEnsure(me)                               # the dead server's disk is back
  let again = launchProgram("files_server.elf", "")
  if again.slot < 0: fail("the file server did not start again")
  pause(100)
  if waitTaskGone(again.slot, again.pid, 0) or not procTable.tasks[again.slot].used: fail("the second file server did not stay")
  faHangUp(me)
  if not waitTaskGone(again.slot, again.pid, 500): fail("the file server went on without anybody to tell it the rules")
  if procKillPid(gFiletest.disp.pid) != 0: fail("the dispatcher was already gone")
  khDispatcherRegistry(NoHandle)
  if chClose(gHs, gCh, me, gFiletest.reg) != crOk: fail("the registration channel was already closed")
  gFiletest.reg = NoHandle
  if bad == 0: kprint("filetest-kernel: ok\n")

proc cmdAudiotest() =
  ## V10: the dispatcher, the audio server, and programs that play, attack, may not play, and lose the right to play. Then
  ## the dispatcher ends, the server must follow, and the speaker must be back. Prints "audiotest-kernel: ..." for tests/qemu_devices.py.
  var bad = 0
  proc fail(what: string) =
    inc bad
    kprint("audiotest-kernel: FAIL "); kprint(what); kprint("\n")
  let me = khMe()
  proc pause(ticks: uint64) =
    let until = pitTicks() + ticks
    while pitTicks() < until: waitForTick()
  var regKept, regGiven: Handle
  if chCreate(gHs, gCh, me, rtChannelDefault, rtChannelDefault, 0, 0, regKept, regGiven) != crOk:
    fail("no channel for the registration"); return
  khDispatcherRegistry(regKept)
  gSpawnGrant = regGiven                                  # the dispatcher's bootstrap handle
  let disp = launchProgram("dispatch_server.elf", "")
  if disp.slot < 0: fail("the dispatcher did not start"); return
  let srv = launchProgram("audio_server.elf", "")
  if srv.slot < 0: fail("the audio server did not start")
  let low = launchProgram("audioclient.elf", "low")
  let high = launchProgram("audioclient.elf", "high")
  let rogue = launchProgram("audioclient.elf", "rogue")
  let thief = launchProgram("audiothief.elf", "denied")
  for p in [low, high, rogue, thief]:
    if p.slot < 0: fail("a program did not start")
    elif not waitTaskGone(p.slot, p.pid, 6000): fail("a program did not finish")
  let loses = launchProgram("audioclient.elf", "loses")
  if loses.slot < 0: fail("a program did not start")
  else:
    pause(100)                                            # let it play for a second
    if not khRevoke(me, loses.pid, skAudio): fail("the dispatcher was not told")
    if not waitTaskGone(loses.slot, loses.pid, 1500): fail("the program that loses its access did not finish")
  pause(50)                                               # the speaker falls silent
  if procKillPid(disp.pid) != 0: fail("the dispatcher was already gone")
  if srv.slot >= 0 and not waitTaskGone(srv.slot, srv.pid, 500): fail("the audio server did not stop")
  kportConsoleEnsure(me)
  if not kportConsoleHolds(pkSound, me): fail("the speaker did not come back")
  khDispatcherRegistry(NoHandle)
  if chClose(gHs, gCh, me, regKept) != crOk: fail("the registration channel was already closed")
  if bad == 0: kprint("audiotest-kernel: ok\n")

proc cmdLeaktest() =
  ## Start `leaker` over and over; it takes one of everything, then exits, crashes or waits to be killed. After
  ## each one every shared table must be back where it was, and the dead program's slot must hold no handle
  ## (the next program in that slot would inherit it). Prints "leaktest-kernel: ..." for tests/qemu_devices.py,
  ## with the totals first, so that two runs around another test show what that test left behind.
  const
    Rounds = 24                          # x3 ways to end: more starts than tasks (32), regions (16) or channels (64) exist
    LeakerChannels = 6                   # what leaker.c holds once it is ready
  var bad = 0
  let warm = launchProgram("leaker.elf", "exit")   # the first start ever creates the shell's own launch handle, once
  if warm.slot >= 0 and not waitTaskGone(warm.slot, warm.pid, 1000): inc bad
  let before = usageNow()
  kprint("leaktest-kernel: in use:")
  for r in Resource:
    kprint(" "); kprint($r); kprint("="); kprintInt(before[r])
  kprint("\n")
  for how in [cstring("exit"), cstring("fault"), cstring("hang")]:
    let badBefore = bad
    for round in 1 .. Rounds:
      if bad > badBefore: break          # the first leak of each kind of ending says it all
      let p = launchProgram("leaker.elf", how)
      if p.slot < 0:
        inc bad; kprint("leaktest-kernel: FAIL leaker did not start\n"); break
      if how[0] == 'h':
        let until = pitTicks() + 500
        while usageNow()[rsChannels] < before[rsChannels] + LeakerChannels and pitTicks() < until: waitForTick()
        if usageNow()[rsChannels] < before[rsChannels] + LeakerChannels:
          inc bad; kprint("leaktest-kernel: FAIL leaker never got ready\n")
        for _ in 1 .. 3: waitForTick()  # it is asleep now, holding everything
        if procKillPid(p.pid) != 0:
          inc bad; kprint("leaktest-kernel: FAIL leaker was not there to kill\n")
      elif not waitTaskGone(p.slot, p.pid, 1000):
        inc bad; kprint("leaktest-kernel: FAIL leaker did not finish\n")
      if hsHandleCount(gHs, p.slot) != 0:
        inc bad; kprint("leaktest-kernel: FAIL a dead program's slot still holds handles after "); kprint($how); kprint("\n")
      let after = usageNow()
      for r in Resource:
        if after[r] != before[r]:
          inc bad
          kprint("leaktest-kernel: FAIL after "); kprint($how); kprint(" round "); kprintInt(round); kprint(": ")
          kprint($r); kprint(" "); kprintInt(before[r]); kprint(" -> "); kprintInt(after[r]); kprint("\n")
  kprint(if bad == 0: "leaktest-kernel: finished, nothing left behind\n" else: "leaktest-kernel: finished, LEAKS\n")

proc dispatchCmd(cmd: ShellCommand; buf: openArray[char];
                 first, last: int; physMgr: PhysicalMemManager) =
  case cmd
  of scHelp:        cmdHelp()
  of scVersion:     cmdVersion()
  of scMeminfo:     cmdMeminfo(physMgr)
  of scClear:       cmdClear()
  of scDmesg:       cmdDmesg()
  of scModel:       cmdModel()
  of scMount:       cmdMount()
  of scLoadPing:
    runWasm("ping",    cast[ptr byte](unsafeAddr pingWasm[0]),     pingWasm.len)
  of scLspci:  cmdLspci()
  of scChantest: cmdChantest()
  of scIsotest: cmdIsotest()
  of scKeytest: cmdKeytest()
  of scDispatchtest: cmdDispatchtest()
  of scLeaktest: cmdLeaktest()
  of scAudiotest: cmdAudiotest()
  of scFiletest: cmdFiletest(if bufEq(buf, first, last, "filetest stop"): ftStop
                             elif bufEq(buf, first, last, "filetest revoke"): ftRevoke
                             else: ftStart)
  of scNetinfo: cmdNetinfo()
  of scDevtest:
    var dev: array[16, char]
    extractArg(buf, first, last, 7, dev); devtest(dev)
  of scKill:
    var arg: array[16, char]
    extractArg(buf, first, last, 4, arg); cmdKill(arg)
  of scRun:
    var fname: array[128, char]
    extractArg(buf, first, last, 4, fname); cmdRun(cast[cstring](addr fname[0]))
  of scExec:
    var fname: array[128, char]
    extractArg(buf, first, last, 5, fname); cmdExec(cast[cstring](addr fname[0]))
  of scEmpty:   discard
  of scUnknown: cmdUnknown(buf, first, last)

proc handleEnter(buf: var array[InputMax, char]; len: var int;
                 physMgr: PhysicalMemManager) =
  defaultSerial.putChar('\n')
  let cmd = parseCommand(buf, len)
  let (first, last) = trimInput(buf, len)
  dispatchCmd(cmd, buf, first, last, physMgr)
  resetBuf(buf, len)
  kprint(ShellPrompt)

# ── Main shell loop ────────────────────────────────────────────────────────

proc printBanner() =
  kprint("\n========================================\n")
  kprint("  Welcome to NimixOS\n")
  kprint("  Type 'help' for available commands.\n")
  kprint("========================================\n\n")

proc runShell*(physMgr: PhysicalMemManager) =
  klog(llInfo, "Entering shell")
  imageReader = diskReadProgram                   # programs and manifests, whoever holds the disk
  imageSettled = diskSettled
  printBanner()
  var inputBuf: array[InputMax, char]
  var inputLen = 0
  kprint(ShellPrompt)
  while true:
    let c = consoleGetChar()         # serial or keyboard; flushes the display
    case c
    of '\r', '\n':       handleEnter(inputBuf, inputLen, physMgr)
    of '\b', char(127):  handleBackspace(inputBuf, inputLen)
    else:                handleChar(inputBuf, inputLen, c)
