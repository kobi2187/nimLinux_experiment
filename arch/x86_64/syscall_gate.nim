# SPDX-License-Identifier: GPL-2.0
## Syscall Gate — ring 0↔3 transition
##
## Calling convention (NimixOS ABI):
##   RAX = syscall number (NimixSyscall ordinal)
##   RDI = arg0, RSI = arg1, RDX = arg2, R10 = arg3
##   Return value in RAX.
##
## syscall_entry in boot_asm.S:
##   saves user RSP → syscallScratchRsp global
##   loads kernel RSP from TSS.rsp0
##   calls syscallDispatch(nr, a0, a1, a2, a3)
##   restores user RSP, sysretq
##
## MSR layout (AMD64 Vol 2 §6.1.1):
##   STAR[47:32] = KernelCS  → CS on syscall entry
##   STAR[63:48] = KernelDS  → sysret: SS = +8 (UserDS), CS = +16 (UserCS)
##   LSTAR       = syscall_entry RIP
##   SFMASK      = clears IF on entry (bit 9)

import ./cpu_primitives
import ../../kernel/abi/user_args   # refusedResult
import ./tss
import ../../kernel/abi/nimix_abi as abiMod

# Scratch slot: user RSP saved here on syscall entry, restored before sysretq.
# Single-CPU only — safe as a plain global. Exported so boot_asm.S can access.
var syscallScratchRsp* {.exportc: "syscallScratchRsp".}: uint64

# ── Syscall number enum ───────────────────────────────────────────────────────
# Ordinals MUST stay in sync with NimixAbiVTable field order and with
# the numbers baked into app trampolines by the ELF loader.

# A retired number refuses forever and is never reused: 4, 5, 16, 17, 28, 29, 35 and 36 sent to a server by NAME (any
# program could reach any server; now a channel is a handle you were given), 12 killed any program by its number.
type NimixSyscall* = enum
  scWrite          =  0
  scExit           =  1
  scAllocRegion    =  2
  scFreeRegion     =  3
  scRetired4       =  4
  scRetired5       =  5
  scEventPublish   =  6
  scEventSubscribe =  7
  scEventPoll      =  8
  scGetArgs        =  9
  scProcList       = 10
  scSchedStats     = 11
  scRetired12      = 12
  scFsReadDir      = 13
  scFsRead         = 14
  scFsWrite        = 15
  scRetired16      = 16
  scRetired17      = 17
  scSleep          = 18
  scYield          = 19
  scSysInfo        = 20
  scGrantRegion    = 21
  scUptimeSecs     = 22
  scWallClock      = 23
  scMapAnon        = 24
  scFreeAnon       = 25
  scSndPlay        = 26
  scSndDrain       = 27
  scRetired28      = 28
  scRetired29      = 29
  scBufCreate      = 30
  scBufMap         = 31
  scBufClose       = 32
  scBufSeal        = 33
  scBufReturn      = 34
  scRetired35      = 35
  scRetired36      = 36
  scRetired37      = 37   ## were display info/present/modes/setMode: now the display PORT (nimixPortCall); numbers are never reused
  scRetired38      = 38
  scRetired39      = 39
  scRetired40      = 40
  scChanPair       = 41
  scChanWrite      = 42
  scChanRead       = 43
  scHandleClose    = 44
  scHandleDup      = 45
  scChanStatus     = 46
  scWait           = 47
  scChanWriteBatch = 48
  scChanReadBatch  = 49
  scKernelCalls    = 50
  scSpawn          = 51
  scPortCall       = 52
  scPortEvent      = 53
  scBufSize        = 54
  scWaitUntil      = 55

const NimixSyscallCount* = 56   ## total number of syscalls

const NimixSyscallSymbol*: array[NimixSyscall, cstring] = [
  ## App-side ABI symbol for each syscall — the ONE list the ELF loader patches
  ## from. Names match the weak stubs in kernel/abi/nimix_abi_stub.c
  ## (test_syscall_table cross-checks them).
  scWrite: "nimixWrite", scExit: "nimixExit",
  scAllocRegion: "nimixAllocRegion", scFreeRegion: "nimixFreeRegion",
  scRetired4: "nimixRetired4", scRetired5: "nimixRetired5",
  scEventPublish: "nimixEventPublish", scEventSubscribe: "nimixEventSubscribe",
  scEventPoll: "nimixEventPoll", scGetArgs: "nimixGetArgs",
  scProcList: "nimixProcList", scSchedStats: "nimixSchedStats",
  scRetired12: "nimixRetired12", scFsReadDir: "nimixFsReadDir",
  scFsRead: "nimixFsRead", scFsWrite: "nimixFsWrite",
  scRetired16: "nimixRetired16", scRetired17: "nimixRetired17",
  scSleep: "nimixSleep", scYield: "nimixYield",
  scSysInfo: "nimixSysInfo", scGrantRegion: "nimixGrantRegion",
  scUptimeSecs: "nimixUptimeSecs", scWallClock: "nimixWallClock",
  scMapAnon: "nimixMapAnon", scFreeAnon: "nimixFreeAnon",
  scSndPlay: "nimixSndPlay", scSndDrain: "nimixSndDrain",
  scRetired28: "nimixRetired28", scRetired29: "nimixRetired29",
  scBufCreate: "nimixBufCreate", scBufMap: "nimixBufMap",
  scBufClose: "nimixBufClose", scBufSeal: "nimixBufSeal",
  scBufReturn: "nimixBufReturn", scRetired35: "nimixRetired35",
  scRetired36: "nimixRetired36",
  scRetired37: "nimixRetired37", scRetired38: "nimixRetired38",
  scRetired39: "nimixRetired39", scRetired40: "nimixRetired40",
  scChanPair: "nimixChanPair", scChanWrite: "nimixChanWrite", scChanRead: "nimixChanRead",
  scHandleClose: "nimixHandleClose", scHandleDup: "nimixHandleDup", scChanStatus: "nimixChanStatus",
  scWait: "nimixWait", scChanWriteBatch: "nimixChanWriteBatch",
  scChanReadBatch: "nimixChanReadBatch", scKernelCalls: "nimixKernelCalls", scSpawn: "nimixSpawn",
  scPortCall: "nimixPortCall", scPortEvent: "nimixPortEvent",
  scBufSize: "nimixBufSize", scWaitUntil: "nimixWaitUntil"]

# ── Dispatch table ────────────────────────────────────────────────────────────
# Raw function pointers indexed by NimixSyscall ordinal.
# Filled at boot by syscallTableInit(); called directly from syscall_entry asm.
var syscallTable* {.exportc: "syscallTable".}: array[NimixSyscallCount, uint64]

proc syscallTableInit*() =
  ## Populate syscallTable from the live nimixAbi vtable.
  ## Call after wireSharedAbi() has filled nimixAbi.
  let v = abiMod.nimixAbi
  syscallTable[ 0] = cast[uint64](v.write)
  syscallTable[ 1] = cast[uint64](v.exit)
  syscallTable[ 2] = cast[uint64](v.allocRegion)
  syscallTable[ 3] = cast[uint64](v.freeRegion)
  syscallTable[ 4] = cast[uint64](v.retired)
  syscallTable[ 5] = cast[uint64](v.retired)
  syscallTable[ 6] = cast[uint64](v.eventPublish)
  syscallTable[ 7] = cast[uint64](v.eventSubscribe)
  syscallTable[ 8] = cast[uint64](v.eventPoll)
  syscallTable[ 9] = cast[uint64](v.getArgs)
  syscallTable[10] = cast[uint64](v.procList)
  syscallTable[11] = cast[uint64](v.schedStats)
  syscallTable[12] = cast[uint64](v.retired)
  syscallTable[13] = cast[uint64](v.fsReadDir)
  syscallTable[14] = cast[uint64](v.fsRead)
  syscallTable[15] = cast[uint64](v.fsWrite)
  syscallTable[16] = cast[uint64](v.retired)
  syscallTable[17] = cast[uint64](v.retired)
  syscallTable[18] = cast[uint64](v.sleep)
  syscallTable[19] = cast[uint64](v.`yield`)
  syscallTable[20] = cast[uint64](v.sysInfo)
  syscallTable[21] = cast[uint64](v.grantRegion)
  syscallTable[22] = cast[uint64](v.uptimeSecs)
  syscallTable[23] = cast[uint64](v.wallClock)
  syscallTable[24] = cast[uint64](v.mapAnon)
  syscallTable[25] = cast[uint64](v.freeAnon)
  syscallTable[26] = cast[uint64](v.sndPlay)
  syscallTable[27] = cast[uint64](v.sndDrain)
  syscallTable[28] = cast[uint64](v.retired)
  syscallTable[29] = cast[uint64](v.retired)
  syscallTable[30] = cast[uint64](v.bufCreate)
  syscallTable[31] = cast[uint64](v.bufMap)
  syscallTable[32] = cast[uint64](v.bufClose)
  syscallTable[33] = cast[uint64](v.bufSeal)
  syscallTable[34] = cast[uint64](v.bufReturn)
  syscallTable[35] = cast[uint64](v.retired)
  syscallTable[36] = cast[uint64](v.retired)
  syscallTable[37] = cast[uint64](v.retired)
  syscallTable[38] = cast[uint64](v.retired)
  syscallTable[39] = cast[uint64](v.retired)
  syscallTable[40] = cast[uint64](v.retired)
  syscallTable[41] = cast[uint64](v.chanPair)
  syscallTable[42] = cast[uint64](v.chanWrite)
  syscallTable[43] = cast[uint64](v.chanRead)
  syscallTable[44] = cast[uint64](v.handleClose)
  syscallTable[45] = cast[uint64](v.handleDup)
  syscallTable[46] = cast[uint64](v.chanStatus)
  syscallTable[47] = cast[uint64](v.wait)
  syscallTable[48] = cast[uint64](v.chanWriteBatch)
  syscallTable[49] = cast[uint64](v.chanReadBatch)
  syscallTable[50] = cast[uint64](v.kernelCalls)
  syscallTable[51] = cast[uint64](v.spawn)
  syscallTable[52] = cast[uint64](v.portCall)
  syscallTable[53] = cast[uint64](v.portEvent)
  syscallTable[54] = cast[uint64](v.bufSize)
  syscallTable[55] = cast[uint64](v.waitUntil)

var syscallArgsCheck*: proc(nr: uint64; a: array[4, uint64]): bool {.nimcall.}
  ## Set at boot (kernel/abi/user_args_gate.nim): may the caller's pointer arguments be touched?
  ## nil only in host tests, which have no caller memory to check against.

var syscallDone*: proc() {.nimcall.}
  ## Set at boot: called at the end of every syscall (a program the call woke runs now). nil in host tests.

proc syscallDispatch*(nr, a0, a1, a2, a3: uint64): uint64 {.exportc: "syscallDispatch", cdecl.} =
  ## Called from syscall_entry asm stub. Dispatches by nr through syscallTable.
  ## Returns result in RAX (Nim cdecl convention on x86-64).
  ## A call whose pointer arguments leave the caller's own memory (kernel/abi/user_args.nim)
  ## is refused here with -1, before any kernel code reads or writes through them.
  if nr >= NimixSyscallCount: return high(uint64)
  let fn = syscallTable[nr]
  if fn == 0: return high(uint64)
  if syscallArgsCheck != nil and not syscallArgsCheck(nr, [a0, a1, a2, a3]): return refusedResult(nr)
  type Fn5 = proc(a0, a1, a2, a3, a4: uint64): uint64 {.cdecl.}
  result = cast[Fn5](fn)(a0, a1, a2, a3, 0)
  if syscallDone != nil: syscallDone()

# ─── GDT table (7 entries, patched at runtime for TSS descriptor) ───────────
#
# We declare the GDT in Nim so we own the address and can patch the TSS
# descriptor fields without needing a symbol from the asm stub.
#
# Layout:
#   [0] 0x00  Null
#   [1] 0x08  64-bit code, ring 0   (kernel CS)
#   [2] 0x10  64-bit data, ring 0   (kernel DS)
#   [3] 0x18  64-bit data, ring 3   (user DS) — data before code: SYSRETQ
#   [4] 0x20  64-bit code, ring 3   (user CS)   layout (SS=base+8, CS=base+16)
#   [5] 0x28  TSS descriptor low    (16-byte, filled at runtime)
#   [6] 0x30  TSS descriptor high   (upper 32 bits of base)

var gdtTable* {.exportc.}: array[7, uint64] = [
  0x0000000000000000'u64,   # [0] Null
  0x0020980000000000'u64,   # [1] 64-bit code, ring 0
  0x0000920000000000'u64,   # [2] 64-bit data, ring 0
  0x0000F20000000000'u64,   # [3] 64-bit data, ring 3
  0x0020F80000000000'u64,   # [4] 64-bit code, ring 3
  0x0000000000000000'u64,   # [5] TSS low   (filled by installTssDescriptor)
  0x0000000000000000'u64,   # [6] TSS high  (filled by installTssDescriptor)
]

# Kernel stack for syscall entry (1 page = 4096 bytes)
var kernelSyscallStack: array[4096, byte]

# syscall_entry is implemented in boot_asm.S; imported here for LSTAR wiring.
proc syscall_entry() {.importc: "syscall_entry", cdecl.}

proc installTssDescriptor() =
  ## Write the 16-byte TSS descriptor into GDT slots [5] and [6].
  ##
  ## TSS descriptor format (64-bit):
  ##   bits 15:0   = limit[15:0]
  ##   bits 39:16  = base[23:0]
  ##   bits 47:40  = type/DPL/P  (0x89 = Present, Type=9 = 64-bit TSS available)
  ##   bits 51:48  = limit[19:16]
  ##   bits 55:52  = flags (G=0 for byte granularity)
  ##   bits 63:56  = base[31:24]
  ##   [6] bits 31:0 = base[63:32]  (high quad-word)
  let tssAddr = cast[uint64](addr globalTss)
  let limit   = uint64(sizeof(Tss) - 1)

  let low =
    (limit and 0xFFFF) or
    ((tssAddr and 0x00FFFFFF'u64) shl 16) or
    (0x89'u64 shl 40) or
    (((limit shr 16) and 0xF) shl 48) or
    (((tssAddr shr 24) and 0xFF) shl 56)

  let high = tssAddr shr 32

  gdtTable[5] = low
  gdtTable[6] = high

proc tssInit*(kernelStackTop: uint64) =
  ## Initialise the global TSS with the kernel stack pointer.
  globalTss.rsp0         = kernelStackTop
  globalTss.ioBitmapBase = uint16(sizeof(Tss))  # disable I/O bitmap

proc syscallGateInit*() =
  ## Configure TSS, GDT, and syscall/sysret MSRs.
  ##
  ## Call order:
  ##   1. Install TSS descriptor into our Nim-owned GDT
  ##   2. Reload GDTR to point at the Nim GDT
  ##   3. Load TR
  ##   4. Write STAR/LSTAR/SFMASK MSRs and enable SCE in EFER

  # 1. Fill TSS fields
  let stackTop = cast[uint64](addr kernelSyscallStack[4095])
  tssInit(stackTop)

  # 2. Patch TSS descriptor into GDT
  installTssDescriptor()

  # 3. Reload GDTR (now points at gdtTable in Nim BSS)
  lgdt(addr gdtTable[0], uint16(sizeof(gdtTable) - 1))

  # 4. Load TR with TSS selector
  ltr(TssSelector)

  # 5. Configure syscall MSRs
  #    STAR[47:32] = KernelCS  → on syscall: CS=KernelCS, SS=KernelCS+8 (=KernelDS)
  #    STAR[63:48] = KernelDS (0x10) → on sysret: SS=0x18|3 (=UserDS), CS=0x20|3 (=UserCS)
  let star = (uint64(KernelDS) shl 48) or (uint64(KernelCS) shl 32)
  writeMsr(MSR_STAR,   star)
  writeMsr(MSR_LSTAR,  cast[uint64](syscall_entry))
  writeMsr(MSR_SFMASK, 0x200'u64)  # clear IF on syscall entry

  # 6. Enable syscall/sysret in EFER
  let efer = readMsr(MSR_EFER)
  writeMsr(MSR_EFER, efer or EFER_SCE)

  # 7. Populate the dispatch table from the live ABI vtable
  syscallTableInit()

