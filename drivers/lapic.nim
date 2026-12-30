# SPDX-License-Identifier: GPL-2.0
## The CPU's own timer (local APIC), as a one-shot alarm: "interrupt me in this many nanoseconds".
##
## Only its timer is used. Devices and the 10 ms tick still come through the old PIC (drivers/pic.nim), which reaches
## the CPU through this chip's LINT0 input; lapicInit keeps that input open. If the chip is missing or in a mode this
## driver does not speak, lapicInit says so and alarms are noticed at the next tick instead.

const
  NsPerSec = 1_000_000_000'u64
  MaxAlarmNs* = 1_000_000_000'u64        ## a longer alarm rings early, and whoever set it sets it again
  MulShift = 20

func alarmMul*(hz: uint64): uint64 =
  ## Timer counts per nanosecond, times 2^MulShift. 0: a frequency nothing real has.
  if hz < 1_000_000'u64 or hz > 10_000_000_000'u64: 0'u64 else: (hz shl MulShift) div NsPerSec

func alarmCount*(ns, mul: uint64): uint32 =
  ## What to load into the timer for `ns`. Never 0 (that would switch it off), never more than the register holds.
  let c = (min(ns, MaxAlarmNs) * mul) shr MulShift
  uint32(max(1'u64, min(c, 0xFFFF_FFFF'u64)))

when defined(kernelFull):
  import std/volatile
  import ../arch/x86_64/cpu_primitives
  import ../core/[types, log]
  import ../mm/device_mmio
  import tsc

  const
    ApicEnabled = 1'u64 shl 11           # MSR_APIC_BASE
    ApicX2Mode = 1'u64 shl 10            # registers are MSRs, not memory: not supported here
    RegEoi = 0xB0
    RegSpurious = 0xF0
    RegLvtTimer = 0x320
    RegLint0 = 0x350
    RegCount = 0x380
    RegCurrent = 0x390
    RegDivide = 0x3E0
    SoftEnable = 0x100'u32
    LvtMasked = 0x10000'u32
    LvtExtInt = 0x700'u32                # "ask the PIC which interrupt it is"
    DivideBy1 = 0xB'u32
    CalibrateNs = 2_000_000'u64
    MaxSpins = 50_000_000

  var
    gBase: uint64                        # 0: no alarm
    gMul: uint64

  proc reg(off: int): ptr uint32 {.inline.} = cast[ptr uint32](gBase + uint64(off))
  proc rd(off: int): uint32 {.inline.} = volatileLoad(reg(off))
  proc wr(off: int; v: uint32) {.inline.} = volatileStore(reg(off), v)

  proc measureHz(): uint64 =
    ## Counts per second against the TSC clock. 0: it does not count.
    wr(RegCount, 0xFFFF_FFFF'u32)
    let t0 = tscNanos()
    var t1 = t0
    var spins = 0
    while t1 - t0 < CalibrateNs:
      t1 = tscNanos()
      inc spins
      if spins > MaxSpins: return 0
    let counted = uint64(0xFFFF_FFFF'u32 - rd(RegCurrent))
    wr(RegCount, 0)
    counted * NsPerSec div (t1 - t0)

  proc lapicInit*(vector, spuriousVector: uint8): bool =
    ## Call once at boot with interrupts off, after tscInit.
    const HasApic = 1'u32 shl 9
    if (cpuid(1).edx and HasApic) == 0: return false
    let msr = readMsr(MSR_APIC_BASE)
    if (msr and ApicEnabled) == 0 or (msr and ApicX2Mode) != 0 or not tscReady(): return false
    gBase = uint64(mapDeviceMmio(PhysAddr(msr and 0xF_FFFF_F000'u64), 4096))
    wr(RegLint0, LvtExtInt)
    wr(RegSpurious, SoftEnable or uint32(spuriousVector))
    wr(RegDivide, DivideBy1)
    wr(RegLvtTimer, LvtMasked or uint32(vector))
    var best = 0'u64                      # a pause of the host in the middle only makes a window longer for both clocks
    for _ in 0 ..< 3: best = max(best, measureHz())
    gMul = alarmMul(best)
    if gMul == 0:
      klog(llWarn, "lapic: its timer does not count; no alarms")
      gBase = 0
      return false
    wr(RegLvtTimer, uint32(vector))       # one-shot, open
    klogInt(llInfo, "[LAPIC] ✓ one-shot timer, MHz: ", int64(best div 1_000_000))
    true

  proc lapicEoi*() {.inline.} = wr(RegEoi, 0)

  proc lapicAlarm*(ns: uint64) {.inline.} =
    ## Interrupt in `ns` nanoseconds (replaces the previous alarm).
    if gBase != 0: wr(RegCount, alarmCount(ns, gMul))

  proc lapicAlarmOff*() {.inline.} =
    if gBase != 0: wr(RegCount, 0)
