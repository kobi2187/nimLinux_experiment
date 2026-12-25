# SPDX-License-Identifier: GPL-2.0
## Process Table — flat array + intrusive three-class ready rings
##
## Design rationale (see docs/SCHEDULER_DESIGN.md):
##   - Flat array: O(1) access by slot index (hot path: tick update, kill)
##   - Intrusive next/prev per task: class queues with zero heap allocation
##   - Three classes (Realtime > Server > App): pick-next is O(1)
##   - Monotonic PIDs never reused: avoids PID-reuse kill bugs
##   - Separate SchedulerStats struct: `stats` command reads it cheaply

import ../core/log
import ../drivers/pit    # pitTicks()
import cap/capability
import ../arch/x86_64/tss

when defined(testing):
  var mockTicks*: uint64

when defined(kernelFull):
  var isrRestore {.importc: "isr_restore".}: uint8   ## label in boot_asm.S
  proc isrRestoreAddr(): uint64 = cast[uint64](addr isrRestore)
else:
  proc isrRestoreAddr(): uint64 = 0   ## host tests never switch to the frame

const
  MaxTasks*    = 32
  KStackSize*  = 16384   ## 4 KB overflowed: abiProcList's frame alone is >4 KB
  KStackCanary = 0x57AC_C0DE_DEAD_BEEF'u64   ## at kstack[0]: overwritten ⇒ overflow
  TaskNameLen* = 32
  NoMoment*    = high(uint64)
  MaxCutNs*    = 2_000_000'u64   ## per tick: how long one task woken by the clock may cut into others' turns
  MaxCutAllNs* = 5_000_000'u64   ## per tick: the same for all of them together (half a tick)
  SavedRegs    = 6        ## what contextSwitch (boot_asm.S) saves below the return address: rbp rbx r12-r15

type
  TaskAhead* = enum
    taNo           ## it waits for its turn
    taInterrupted  ## a woken task took the CPU from it in the middle of its turn
    taClock        ## the moment it was sleeping until has come
    taWoken        ## what it waited for has happened

  TaskClass* = enum
    tcRealtime = 0  ## kernel/IRQ tasks — always scheduled first
    tcServer   = 1  ## OS servers — scheduled second
    tcApp      = 2  ## user ELF apps — scheduled on leftover quanta

  ProcTaskState* = enum
    ptsReady    ## runnable, waiting for its turn
    ptsRunning  ## currently on CPU
    ptsBlocked  ## waiting for event/IPC
    ptsZombie   ## exited, slot pending reclaim

  TaskProc* = proc() {.nimcall.}

  Task* = object
    # ── Slot validity ──────────────────────────────────────────────────────
    used*:       bool

    # ── Identity ───────────────────────────────────────────────────────────
    pid*:        uint32
    name*:       array[TaskNameLen, char]

    # ── Scheduling ─────────────────────────────────────────────────────────
    class*:      TaskClass
    priority*:   uint8          ## 0-255 within class (higher = preferred)
    state*:      ProcTaskState
    entry*:      TaskProc

    # ── Resource tracking ──────────────────────────────────────────────────
    regionSlot*: int32          ## -1 = kernel task (no user region)

    # ── Stats ──────────────────────────────────────────────────────────────
    birthTick*:  uint64         ## pitTicks() at spawn
    cpuTicks*:   uint64         ## quanta consumed
    switches*:   uint64         ## times this task was scheduled
    ahead*:      TaskAhead      ## may run before its turn in the ring (see "Who runs next")
    aheadSeq*:   uint64         ## when it got that: a serial number
    wokenAt*:    uint64         ## pitTicks() when it was woken (ahead = taWoken)
    wakeAt*:     uint64         ## pitTicks() value at which to wake (0 = not sleeping)
    wakeNs*:     uint64         ## the same as a moment on the fine clock (0 = none)
    cutNs*:      uint64         ## how long it has cut into others' turns in tick `cutTick` (rule 4)
    cutTick*:    uint64
    cr3*:        uint64         ## root of this task's own page tables (mm/addr_space); 0 = the kernel's

    # ── Capability token ──────────────────────────────────────────────────
    ipcCap*:     CapToken          ## IPC capability token (NullCap = no IPC access)

    # ── Intrusive class-ring links ─────────────────────────────────────────
    # next/prev are slot indices into the flat tasks[] array, -1 = none.
    # Each class has its own doubly-linked ring so enqueue/dequeue is O(1).
    classNext*:  int16
    classPrev*:  int16

    # ── Kernel stack (per-task, for context switching) ─────────────────────
    kstack* {.align(16).}: array[KStackSize, byte]  ## per-task kernel stack (syscalls, IRQs); aligned: canary + rsp0
    rsp*:        uint64              ## saved RSP (set by contextSwitch)

    # ── FPU/SSE state (512 bytes, must be 16-byte aligned for fxsave64) ────
    fpuState* {.align(16).}: array[512, byte]  ## fxSave/fxRestore: MUST be 16-aligned (#GP)
    fpuValid*:   bool                ## false = FPU state not yet saved (lazy)

  SchedulerStats* = object
    ticksPerClass*: array[3, uint64]   ## CPU quanta consumed per class
    totalSwitches*: uint64
    idleTicks*:     uint64             ## quanta where no task was ready
    uptimeTicks*:   uint64             ## total scheduler invocations
    wokenRuns*:     uint64             ## times a woken task got the CPU
    wokenLate*:     uint64             ## ticks those tasks waited between the wake and running, added up
    clockCuts*:     uint64             ## times a task woken by the clock cut into another's turn
    clockStops*:    uint64             ## times one of them was stopped at its limit

  ProcessTable* = object
    tasks*:     array[MaxTasks, Task]
    heads*:     array[3, int16]   ## head of each class's ready ring, -1=empty
    current*:   int16             ## currently running slot, -1=idle
    nextPid*:   uint32
    taskCount*: int
    woke*:      bool              ## a task may have been woken since the last look (procPickWoken clears it)
    turn*:      int16             ## whose turn it is: the last task that got the CPU from the ring, -1 = nobody's
    midTick*:   bool              ## that turn began between two ticks, so the next tick does not end it
    cutInto*:   int16             ## the task whose turn a task woken by the clock has cut into, -1 = none
    cutBy*:     int16             ## the task that did
    cutSince*:  uint64            ## ... counted up to this moment (fine clock)
    cutUntil*:  uint64            ## ... and it has to stop at this one
    cutTotal*:  uint64            ## ns cut out of others' turns in this tick, by all
    nextWake*:  uint64            ## no task has an earlier wakeNs
    aheadSeq*:  uint64
    stats*:     SchedulerStats

# ── Global instance ───────────────────────────────────────────────────────────

var procTable*: ProcessTable

# ── Idle task ─────────────────────────────────────────────────────────────────
# Runs when no other task is ready. Halts CPU to save power.
# Compiled only in kernel context (hlt is ring-0 only).
when defined(kernelFull):
  import ../arch/x86_64/cpu_primitives
  proc idleTaskProc*() {.nimcall, noreturn.} =
    while true: hlt()

# ── Name helpers ──────────────────────────────────────────────────────────────

proc setName*(t: var Task; s: cstring) =
  var i = 0
  while i < TaskNameLen - 1 and s[i] != '\0':
    t.name[i] = s[i]; inc i
  t.name[i] = '\0'

proc getName*(t: Task): cstring =
  cast[cstring](unsafeAddr t.name[0])

# ── Ring operations ───────────────────────────────────────────────────────────

proc ringInsertTail*(pt: var ProcessTable; slot: int16; cls: int) =
  ## Append slot to the tail of class cls's ring.
  let h = pt.heads[cls]
  if h == -1:
    # Empty ring — point to itself
    pt.tasks[slot].classNext = slot
    pt.tasks[slot].classPrev = slot
    pt.heads[cls] = slot
  else:
    # Insert before head (= tail of circular list)
    let tail = pt.tasks[h].classPrev
    pt.tasks[tail].classNext = slot
    pt.tasks[slot].classPrev = tail
    pt.tasks[slot].classNext = h
    pt.tasks[h].classPrev    = slot

proc ringRemove*(pt: var ProcessTable; slot: int16; cls: int) =
  ## Remove slot from class cls's ring.
  let nx = pt.tasks[slot].classNext
  let pv = pt.tasks[slot].classPrev
  if nx == slot:
    # Was the only element
    pt.heads[cls] = -1
  else:
    pt.tasks[pv].classNext = nx
    pt.tasks[nx].classPrev = pv
    if pt.heads[cls] == slot:
      pt.heads[cls] = nx
  pt.tasks[slot].classNext = -1
  pt.tasks[slot].classPrev = -1

# ── Init ──────────────────────────────────────────────────────────────────────

proc procTableInit*() =
  procTable.heads[0] = -1
  procTable.heads[1] = -1
  procTable.heads[2] = -1
  procTable.current  = -1
  procTable.nextPid  = 1      ## PID 0 reserved (idle/invalid)
  procTable.taskCount = 0
  procTable.woke = false
  procTable.midTick = false
  procTable.turn = -1
  procTable.cutInto = -1
  procTable.cutTotal = 0
  procTable.nextWake = NoMoment
  for i in 0 ..< MaxTasks:
    procTable.tasks[i].used      = false
    procTable.tasks[i].classNext = -1
    procTable.tasks[i].classPrev = -1
    procTable.tasks[i].ipcCap    = NullCap
    procTable.tasks[i].wakeAt    = 0
    procTable.tasks[i].wakeNs    = 0
    procTable.tasks[i].cr3       = 0

# ── Spawn ─────────────────────────────────────────────────────────────────────

proc claimSlot(i: int): ptr Task =
  ## Zero slot i in place and arm its stack canary. In place, not `var t: Task`
  ## + copy: a Task carries its kernel stack, so a temporary would be ~17 KB on
  ## the caller's stack (the 16 KB boot stack sits right above the boot page
  ## tables).
  result = addr procTable.tasks[i]
  zeroMem(result, sizeof(Task))
  cast[ptr uint64](addr result.kstack[0])[] = KStackCanary
  # A new task starts with the System V default FPU state, not a leftover of the
  # task that ran before (fpuValid=false used to skip the restore, so it
  # INHERITED the previous task's xmm registers) and not all zeroes (x87 control
  # word 0 / MXCSR 0 would unmask every FP exception): FCW 0x037F, MXCSR 0x1F80.
  let fx = cast[ptr UncheckedArray[uint8]](addr result.fpuState[0])
  fx[0] = 0x7F; fx[1] = 0x03                       # FCW  = 0x037F
  fx[24] = 0x80; fx[25] = 0x1F                     # MXCSR = 0x1F80
  fx[28] = 0xFF; fx[29] = 0xFF                     # MXCSR_MASK
  result.fpuValid = true                           # so the first switch-in restores it

proc kstackTop*(i: int): uint64 {.inline.} =
  ## 16-byte aligned top of task i's kernel stack (TSS.rsp0 / initial frames).
  cast[uint64](addr procTable.tasks[i].kstack[KStackSize - 1]) and not 15'u64

proc kstackIntact*(i: int): bool {.inline.} =
  ## False once task i's kernel stack has overflowed into its canary.
  cast[ptr uint64](addr procTable.tasks[i].kstack[0])[] == KStackCanary

proc procSpawn*(name: cstring; entry: TaskProc;
                cls: TaskClass; priority: uint8;
                regionSlot: int32 = -1): int =
  ## Allocate a task slot, fill metadata, insert into class ring.
  ## Returns slot index (>=0) or -1 on failure.
  for i in 0 ..< MaxTasks:
    if not procTable.tasks[i].used:
      let t = claimSlot(i)
      t.used       = true
      t.pid        = procTable.nextPid
      t[].setName(name)
      t.class      = cls
      t.priority   = priority
      t.state      = ptsReady
      t.entry      = entry
      t.regionSlot = regionSlot
      t.birthTick  = pitTicks()
      t.cpuTicks   = 0
      t.switches   = 0
      t.classNext  = -1
      t.classPrev  = -1
      t.ipcCap     = NullCap
      t.wakeAt     = 0
      t.cr3        = 0          # kernel tasks run on the kernel's tables
      # The frame contextSwitch expects: six saved registers (zero), then the return address: the entry.
      # Stack grows down; kstackTop(i) is the 16-byte aligned top.
      let stackTop = kstackTop(i)
      let rsp = stackTop - uint64(SavedRegs + 1) * 8
      let frame = cast[ptr UncheckedArray[uint64]](rsp)
      for j in 0 ..< SavedRegs: frame[j] = 0
      frame[SavedRegs] = if entry != nil: cast[uint64](entry) else: 0  # ret → entry
      procTable.tasks[i].rsp = rsp
      inc procTable.nextPid
      inc procTable.taskCount
      # Auto-grant IPC capability to trusted task classes
      if cls in {tcRealtime, tcServer}:
        procTable.tasks[i].ipcCap = capGrant(procTable.tasks[i].pid, capIpc)
      ringInsertTail(procTable, int16(i), int(cls))
      klogInt(llInfo, "procSpawn: pid=", int64(t.pid))
      return i
  klog(llError, "procSpawn: MaxTasks reached")
  -1

proc procAdoptCurrent*(name: cstring; cls: TaskClass): int =
  ## Make the context that is running right now (the boot flow → shell) a real
  ## task, so the scheduler can switch away from it AND back. No initial frame:
  ## its rsp is saved by the first contextSwitch away from it. Before this,
  ## the shell ran as "idle" (current = -1) and its context was discarded on the
  ## first switch to an app, so the shell never answered again.
  assert procTable.current < 0, "procAdoptCurrent: a task is already current"
  for i in 0 ..< MaxTasks:
    if not procTable.tasks[i].used:
      let t = claimSlot(i)
      t.used      = true
      t.pid       = procTable.nextPid
      t[].setName(name)
      t.class     = cls
      t.priority  = 128
      t.state     = ptsRunning
      t.regionSlot = -1
      t.birthTick = pitTicks()
      t.classNext = -1
      t.classPrev = -1
      inc procTable.nextPid
      inc procTable.taskCount
      ringInsertTail(procTable, int16(i), int(cls))
      procTable.current = int16(i)
      return i
  -1

proc procSpawnRing3*(name: cstring; appMain: uint64; userStackTop: uint64;
                     regionSlot: int32; cr3: uint64 = 0): int =
  ## Spawn a ring-3 app task. The kstack is built to look exactly like a task
  ## interrupted by the timer: contextSwitch `ret`s through slot 0
  ## into isr_restore, which pops the GPRs and iretq's into ring 3 at appMain.
  ## (Without slot 0 the `ret` popped the zeroed r15 slot and jumped to address
  ## 0 in ring 0 — the #UD loop at RIP=0x101e, TW#65/TW#72.)
  ##
  ## Frame on the kstack, from low (rsp) to high, 8 bytes each:
  ##   SavedRegs × 0          what contextSwitch pops
  ##   isr_restore            where it returns to
  ##   15 × 0                 the general registers
  ##   0, 0                   vector number, error code
  ##   appMain, UserCS, 0x202 (IF=1, reserved bit 1), userStackTop, UserDS    for iretq
  for i in 0 ..< MaxTasks:
    if not procTable.tasks[i].used:
      let t = claimSlot(i)
      t.used       = true
      t.pid        = procTable.nextPid
      t[].setName(name)
      t.class      = tcApp
      t.priority   = 128
      t.state      = ptsReady
      t.entry      = nil
      t.regionSlot = regionSlot
      t.birthTick  = pitTicks()
      t.cpuTicks   = 0
      t.switches   = 0
      t.classNext  = -1
      t.classPrev  = -1
      t.ipcCap     = capGrant(procTable.nextPid, capIpc)
      t.wakeAt     = 0
      t.cr3        = cr3        # its own address space: set before it can run

      const FrameWords = SavedRegs + 1 + 15 + 2 + 5
      let rsp = kstackTop(i) - uint64(FrameWords) * 8
      let saved = cast[ptr UncheckedArray[uint64]](rsp)
      for j in 0 ..< SavedRegs: saved[j] = 0
      let f = cast[ptr UncheckedArray[uint64]](rsp + uint64(SavedRegs) * 8)
      f[0] = isrRestoreAddr()      # contextSwitch `ret` target
      # 15 GPRs (indices 1..15) — all zero
      for j in 1 .. 15: f[j] = 0
      f[16] = 0                    # vector_num
      f[17] = 0                    # error_code
      f[18] = appMain              # RIP
      f[19] = uint64(UserCS)       # CS
      f[20] = 0x202'u64            # RFLAGS: IF=1, bit1 always set
      # SysV ABI: a function is entered with rsp = 8 (mod 16), as if `call`ed (the
      # return address just pushed). appMain is entered by iretq, so make it look
      # called: 16-byte-align the top, then leave room for a return address of 0
      # (a stray return from appMain faults at address 0 and kills the task).
      # Before this the stack was 8 bytes off: harmless for Nim apps, but any C
      # program's aligned SSE stack stores (printf's movaps) raised #GP.
      let entryRsp = (userStackTop and not 15'u64) - 8
      cast[ptr uint64](entryRsp)[] = 0
      f[21] = entryRsp             # RSP (user stack)
      f[22] = uint64(UserDS)       # SS

      procTable.tasks[i].rsp = rsp
      inc procTable.nextPid
      inc procTable.taskCount
      ringInsertTail(procTable, int16(i), int(tcApp))
      klogInt(llInfo, "procSpawnRing3: pid=", int64(t.pid))
      return i
  klog(llError, "procSpawnRing3: MaxTasks reached")
  -1

var onTaskSwitch*: proc(next: int) {.nimcall.}
  ## Called by the preemptive switch with the incoming slot (buffer
  ## enforcement re-applies that task's arena page rights).

var onSpaceSwitch*: proc(next: int) {.nimcall.}
  ## Called right after, with the incoming slot: load that task's address space (kernel/space/kspace.nim).

# ── Kill / reclaim ────────────────────────────────────────────────────────────

proc procKill*(slot: int): bool =
  ## Mark task as zombie and remove from its class ring.
  ## Caller must free regionSlot if >= 0.
  if slot < 0 or slot >= MaxTasks: return false
  if not procTable.tasks[slot].used: return false
  let cls = int(procTable.tasks[slot].class)
  if procTable.tasks[slot].state != ptsBlocked:
    ringRemove(procTable, int16(slot), cls)
  procTable.tasks[slot].state = ptsZombie
  procTable.tasks[slot].used  = false
  if slot == int(procTable.turn): procTable.midTick = false
  if slot == int(procTable.cutInto): procTable.cutInto = -1
  dec procTable.taskCount
  true

# ── Who runs next ─────────────────────────────────────────────────────────────
#
# 1. A woken task runs at once: at the end of the syscall or the interrupt that woke it. What it interrupts goes on
#    when it blocks again.
# 2. Every tick goes to the ring, in order, whoever was woken. So programs that keep waking each other share the
#    turns they have, and cannot keep a third one from its own.
# 3. A task whose turn came between two ticks (the one before it blocked) keeps the CPU through the next tick.
#    Otherwise two programs that block just before each tick would leave a third only the crumbs.
# 4. A task whose moment on the fine clock has come (procSleepUntilNs) also runs at once, but it may cut into others'
#    turns for only 2 ms per tick, and all such tasks together for 5. Then the turn goes on. Without the limit, a
#    program that naps for a microsecond again and again would take every turn that is not its own. Whatever it wakes
#    meanwhile runs on its account.
# A task never gives way to one of a lower class.

proc pickRing(pt: var ProcessTable; cls: int): int16 =
  ## The next Ready task in this class's ring, or -1. Turns the ring, so the one after it is next.
  let h = pt.heads[cls]
  if h == -1: return -1
  var slot = h
  for _ in 0 ..< MaxTasks:
    if pt.tasks[slot].state == ptsReady:
      pt.heads[cls] = pt.tasks[slot].classNext
      return slot
    slot = pt.tasks[slot].classNext
    if slot == h: break
  -1

proc cutLeft(pt: ProcessTable; slot: int): uint64 =
  ## How long this task may still cut into others' turns in this tick.
  let own = if pt.tasks[slot].cutTick == pt.stats.uptimeTicks: pt.tasks[slot].cutNs else: 0'u64
  min(MaxCutNs - min(own, MaxCutNs), MaxCutAllNs - min(pt.cutTotal, MaxCutAllNs))

proc pickAhead(pt: ProcessTable; cls: int; why: TaskAhead; onlyWithin = false): int16 =
  ## The Ready task of this class that is ahead for this reason, or -1: of the interrupted the last (they are
  ## nested), of the others the first. `onlyWithin`: only a task that has not used up its limit (rule 4).
  result = -1
  for i in 0 ..< MaxTasks:
    if not pt.tasks[i].used or pt.tasks[i].state != ptsReady or int(pt.tasks[i].class) != cls or
       pt.tasks[i].ahead != why: continue
    if onlyWithin and pt.cutLeft(i) == 0: continue
    if result < 0 or (pt.tasks[i].aheadSeq < pt.tasks[result].aheadSeq) == (why != taInterrupted): result = int16(i)

proc isReady(pt: ProcessTable; slot: int16): bool =
  slot >= 0 and pt.tasks[slot].used and pt.tasks[slot].state == ptsReady

proc interruptedTask(pt: ProcessTable): int16 =
  ## The task that goes on when nobody is ahead of it any more, or -1.
  if pt.isReady(pt.cutInto): return pt.cutInto
  for cls in 0 .. 2:
    result = pickAhead(pt, cls, taInterrupted)
    if result >= 0: return

proc countCut(pt: var ProcessTable; ns: uint64) =
  ## Put the time since the last count on the account of the task that cut in.
  if pt.cutInto < 0: return
  let spent = ns - min(pt.cutSince, ns)
  pt.cutSince = ns
  pt.cutTotal += spent
  let by = addr pt.tasks[pt.cutBy]
  if by.cutTick != pt.stats.uptimeTicks:
    by.cutTick = pt.stats.uptimeTicks
    by.cutNs = 0
  by.cutNs += spent

proc lowestClass(pt: ProcessTable): int =
  ## The current task gives way to its own class and the ones above it; if it cannot run, to all.
  let c = pt.current
  if c >= 0 and pt.tasks[c].used and pt.tasks[c].state == ptsRunning: int(pt.tasks[c].class) else: 2

proc currentCanRun*(pt: ProcessTable): bool =
  pt.current >= 0 and pt.tasks[pt.current].used and pt.tasks[pt.current].state == ptsRunning

proc procPickNext*(pt: var ProcessTable): int16 =
  ## The next Ready task by turns, highest class first, or -1.
  for cls in 0 .. lowestClass(pt):
    let slot = pickRing(pt, cls)
    if slot >= 0: return slot
  -1

proc procPickAtTick*(pt: var ProcessTable; ns: uint64): int16 =
  ## At a tick (`ns`: now on the fine clock): the task to switch to, or -1 to go on with the current one. Whoever was
  ## woken before the tick and has not run yet no longer interrupts anybody; it still goes first when the current
  ## task blocks.
  pt.woke = false
  countCut(pt, ns)
  pt.cutInto = -1
  pt.cutTotal = 0
  let owner = pt.turn
  if pt.midTick and (pt.isReady(owner) or (owner == pt.current and pt.currentCanRun)):
    pt.midTick = false
    for cls in 0 ..< int(pt.tasks[owner].class):
      let slot = pickRing(pt, cls)
      if slot >= 0: return slot
    return if owner == pt.current: -1'i16 else: owner
  procPickNext(pt)

proc procPickWoken*(pt: var ProcessTable): int16 =
  ## Between ticks, with a current task that could go on: a woken task to run instead, or -1.
  if not pt.woke: return -1
  for cls in 0 .. lowestClass(pt):
    let slot = pickAhead(pt, cls, taWoken)
    if slot >= 0: return slot
  if pt.cutInto >= 0: return -1              # one cuts in already: the next one waits for it, at most its limit
  for cls in 0 .. lowestClass(pt):
    let slot = pickAhead(pt, cls, taClock, onlyWithin = true)
    if slot >= 0: return slot
  pt.woke = false
  -1

proc procPickOnBlock*(pt: var ProcessTable; ns: uint64; byTurn: var bool): int16 =
  ## Between ticks, when the current task cannot go on: the next one, or -1 if nothing can run. `byTurn`: it got
  ## the CPU from the ring.
  byTurn = false
  countCut(pt, ns)
  let cutsIn = pt.interruptedTask >= 0       # somebody is waiting to go on: the clock's tasks need time left
  for cls in 0 .. 2:
    var slot = pickAhead(pt, cls, taWoken)
    if slot < 0: slot = pickAhead(pt, cls, taClock, onlyWithin = cutsIn)
    if slot < 0: slot = pickAhead(pt, cls, taInterrupted)
    if slot >= 0: return slot
    slot = pickRing(pt, cls)
    if slot >= 0:
      byTurn = true
      return slot
  -1

proc procPickAtLimit*(pt: var ProcessTable; ns: uint64): int16 =
  ## The task that cut in has used up its time: the next one that may, or the task whose turn it is. -1: not yet.
  if pt.cutInto < 0 or ns < pt.cutUntil: return -1
  countCut(pt, ns)
  if not pt.isReady(pt.cutInto):
    pt.cutInto = -1
    return -1
  inc pt.stats.clockStops
  let slot = pickAhead(pt, int(pt.tasks[pt.cutInto].class), taClock, onlyWithin = true)
  if slot >= 0: slot else: pt.cutInto

proc procNextAlarm*(pt: ProcessTable): uint64 =
  ## The next moment on the fine clock at which something has to happen, NoMoment if none.
  if pt.cutInto >= 0: min(pt.nextWake, pt.cutUntil) else: pt.nextWake

proc setAhead(pt: var ProcessTable; slot: int; why: TaskAhead) =
  inc pt.aheadSeq
  pt.tasks[slot].ahead = why
  pt.tasks[slot].aheadSeq = pt.aheadSeq

proc now(): uint64 {.inline.} =
  when defined(testing): mockTicks else: pitTicks()

type SwitchWhy* = enum
  swTick      ## a tick gave `next` its turn
  swTurn      ## the current task blocked, and `next` is the next in the ring
  swAhead     ## `next` was woken, or goes on after an interruption
  swLimit     ## the current task cut into a turn and has used up its time

proc procTake*(pt: var ProcessTable; next: int16; why: SwitchWhy; ns: uint64) =
  ## Make `next` (from one of the picks above) the current task. The caller switches the stacks.
  doAssert next >= 0 and next != pt.current and pt.tasks[next].used and pt.tasks[next].state == ptsReady,
    "scheduler: the task to run is the current one, or it is not ready"
  if pt.currentCanRun:
    # Only a Running task goes back to Ready. A Blocked one (out of its ring) stays Blocked until it is woken.
    pt.tasks[pt.current].state = ptsReady
    case why
    of swTick, swLimit: discard              # it waits for its next turn
    of swAhead, swTurn: setAhead(pt, pt.current, taInterrupted)
  countCut(pt, ns)
  if pt.tasks[next].ahead == taClock and why != swTick:
    pt.cutInto = pt.interruptedTask
    if pt.cutInto >= 0:
      inc pt.stats.clockCuts
      pt.cutBy = next
      pt.cutSince = ns
      pt.cutUntil = ns + pt.cutLeft(next)
  elif next == pt.cutInto or not pt.isReady(pt.cutInto):
    pt.cutInto = -1
  if pt.tasks[next].ahead == taWoken:
    inc pt.stats.wokenRuns
    pt.stats.wokenLate += now() - pt.tasks[next].wokenAt
  pt.tasks[next].ahead = taNo
  pt.tasks[next].state = ptsRunning
  pt.current = next
  case why
  of swTick: pt.turn = next; pt.midTick = false
  of swTurn: pt.turn = next; pt.midTick = true
  of swAhead, swLimit: discard               # still the same task's turn
  inc pt.tasks[next].switches
  inc pt.stats.totalSwitches

# ── Stats update (called on every quantum) ────────────────────────────────────

proc procTickCurrent*(pt: var ProcessTable) =
  let slot = pt.current
  if slot >= 0 and slot < MaxTasks and pt.tasks[slot].used and pt.tasks[slot].state != ptsBlocked:
    inc pt.tasks[slot].cpuTicks
    inc pt.stats.ticksPerClass[int(pt.tasks[slot].class)]
  else:
    inc pt.stats.idleTicks
  inc pt.stats.uptimeTicks

# ── Find by PID ───────────────────────────────────────────────────────────────

proc procFindPid*(pid: uint32): int =
  ## Linear scan — only called by kill/ps which are human-speed.
  for i in 0 ..< MaxTasks:
    if procTable.tasks[i].used and procTable.tasks[i].pid == pid:
      return i
  -1

# ── Sleep / wake ──────────────────────────────────────────────────────────────

proc procSleepUntil*(slot: int; ticks: uint64) =
  ## Block task at slot until pitTicks() >= ticks.
  if slot < 0 or slot >= MaxTasks: return
  if not procTable.tasks[slot].used: return
  procTable.tasks[slot].wakeAt = ticks
  procTable.tasks[slot].wakeNs = 0
  procTable.tasks[slot].state  = ptsBlocked
  if slot == int(procTable.turn): procTable.midTick = false     # it gives the rest of its turn away
  ringRemove(procTable, int16(slot), int(procTable.tasks[slot].class))

proc procSleepUntilNs*(slot: int; ns: uint64) =
  ## The same until a moment on the fine clock.
  procSleepUntil(slot, 0)
  if slot < 0 or slot >= MaxTasks or not procTable.tasks[slot].used: return
  procTable.tasks[slot].wakeNs = max(ns, 1)
  procTable.nextWake = min(procTable.nextWake, max(ns, 1))

proc wakeTask(pt: var ProcessTable; slot: int) =
  ## Blocked -> able to run. The current task can be the one: it waits in its own idle loop when nothing else runs.
  pt.tasks[slot].wakeAt = 0
  pt.tasks[slot].wakeNs = 0
  pt.tasks[slot].state = if slot == int(pt.current): ptsRunning else: ptsReady
  ringInsertTail(pt, int16(slot), int(pt.tasks[slot].class))

proc procWake*(slot: int) =
  ## What a blocked task waited for has happened: it runs at the end of this syscall or interrupt. No effect on a
  ## task that is not blocked. Call with interrupts off or from interrupt context.
  if slot < 0 or slot >= MaxTasks: return
  if not procTable.tasks[slot].used or procTable.tasks[slot].state != ptsBlocked: return
  wakeTask(procTable, slot)
  if slot == int(procTable.current):
    inc procTable.stats.wokenRuns            # it has the CPU already
  else:
    setAhead(procTable, slot, taWoken)
    procTable.tasks[slot].wokenAt = now()
    procTable.woke = true

proc procWakeExpired*(pt: var ProcessTable) =
  ## Every tick: wake the blocked tasks whose time has come. They wait for their turn in the
  ## ring; a program that needs to be on time sleeps on the fine clock (procWakeDue).
  for i in 0 ..< MaxTasks:
    if pt.tasks[i].used and pt.tasks[i].state == ptsBlocked and
       pt.tasks[i].wakeAt > 0 and now() >= pt.tasks[i].wakeAt:
      wakeTask(pt, i)

proc procWakeDue*(pt: var ProcessTable; ns: uint64) =
  ## Wake the tasks whose moment on the fine clock has come.
  if ns < pt.nextWake: return
  pt.nextWake = NoMoment
  for i in 0 ..< MaxTasks:
    if not pt.tasks[i].used or pt.tasks[i].state != ptsBlocked or pt.tasks[i].wakeNs == 0: continue
    if ns < pt.tasks[i].wakeNs:
      pt.nextWake = min(pt.nextWake, pt.tasks[i].wakeNs)
    else:
      wakeTask(pt, i)
      if i != int(pt.current):
        setAhead(pt, i, taClock)
        pt.woke = true
