# SPDX-License-Identifier: GPL-2.0
## Who runs next (kernel/process_table.nim, "Who runs next"): a woken task runs at once, and nobody loses its turns
## by it. The kernel's part is played by `Sim`: a tick, a wake, a block, in the same order of calls as
## kernel/task_switch.nim.
import std/random
import ../kernel/process_table

proc spawnN(n: int; cls = tcApp) =
  for _ in 0 ..< n: doAssert procSpawn("t", nil, cls, 0) >= 0

const TickNs = 10_000_000'u64
var ns: uint64                                # now, on the fine clock; a tick is due at every multiple of TickNs

proc reset(n: int) =
  procTableInit()
  procTable.stats = SchedulerStats()
  mockTicks = 1
  ns = TickNs
  spawnN(n)
  let first = procPickNext(procTable)
  procTake(procTable, first, swTick, ns)

proc cur(): int = int(procTable.current)

proc check() =
  ## A Blocked task is in no ring and every other one is; one task at most is Running, and it is the current one.
  var inRing: array[MaxTasks, bool]
  for h in procTable.heads:
    if h == -1: continue
    var s = h
    while true:
      doAssert not inRing[s], "a task is twice in the rings"
      inRing[s] = true
      s = procTable.tasks[s].classNext
      if s == h: break
  for i in 0 ..< MaxTasks:
    let t = addr procTable.tasks[i]
    if not t.used: continue
    doAssert inRing[i] == (t.state != ptsBlocked), "a blocked task is in a ring, or one that can run is in none"
    doAssert t.state != ptsRunning or i == cur(), "a task is Running but is not the current one"

proc between() =
  var byTurn = false
  let next = if procTable.currentCanRun: procPickWoken(procTable) else: procPickOnBlock(procTable, ns, byTurn)
  if next >= 0 and int(next) != cur(): procTake(procTable, next, if byTurn: swTurn else: swAhead, ns)
  check()

proc wake(slot: int) =
  procWake(slot)
  between()                                   # the end of the syscall or the interrupt

proc blockCur(ticks = 0'u64) =                # 0: until woken
  procSleepUntil(cur(), if ticks == 0: 0'u64 else: mockTicks + ticks)
  between()

proc tick() =
  inc mockTicks
  ns = mockTicks * TickNs
  procTickCurrent(procTable)
  procWakeExpired(procTable)
  let next = procPickAtTick(procTable, ns)
  if next >= 0: procTake(procTable, next, swTick, ns)
  check()

proc alarm() =
  procWakeDue(procTable, ns)
  let next = procPickAtLimit(procTable, ns)
  if next >= 0:
    procTake(procTable, next, swLimit, ns)
    check()
  else: between()

proc napCur(howLong: uint64) =
  procSleepUntilNs(cur(), ns + howLong)
  between()

proc compute(howLong: uint64): bool =
  ## The current task computes for this long. False: something took the CPU from it (or it is not running at all).
  let me = cur()
  let done = ns + howLong
  while true:
    let nextTick = (mockTicks + 1) * TickNs
    let at = max(ns, min(nextTick, procNextAlarm(procTable)))
    if done < at:
      ns = done
      return procTable.currentCanRun
    ns = at
    if at == nextTick: tick() else: alarm()
    if cur() != me: return false

block wokenRunsAtOnce:
  reset(3)
  let a = cur()
  blockCur()
  let b = cur()
  doAssert a != b
  wake(a)
  doAssert cur() == a, "the woken task runs at the end of the call that woke it"
  blockCur()
  doAssert cur() == b, "what it interrupted goes on when it blocks, not the next in the ring"
  doAssert procTable.stats.wokenRuns == 1 and procTable.stats.wokenLate == 0

block roundTripsTakeNoTick:
  # client 0 and server 1 talk; 2 and 3 only compute
  reset(4)
  while cur() != 1: blockCur(1000)
  blockCur()                                  # the server waits
  for i in 0 .. 3: (if i != 1: procWake(i))
  between()
  while cur() != 0: tick()
  let t0 = mockTicks
  for _ in 0 ..< 1000:
    wake(1); doAssert cur() == 1              # request: the server runs
    wake(0)                                   # (the client was interrupted, not blocked: nothing to wake)
    doAssert cur() == 1
    blockCur(); doAssert cur() == 0           # the server waits again
    procSleepUntil(0, 0)                      # the client waits for something the server sends
    between(); doAssert cur() != 0
    wake(0); doAssert cur() == 0
  doAssert mockTicks == t0

block nestedWakes:
  reset(4)
  let a = cur(); blockCur()
  let b = cur(); blockCur()
  let c = cur()
  wake(a); wake(b)
  doAssert cur() == b
  blockCur(); doAssert cur() == a, "the last interrupted goes on first"
  blockCur(); doAssert cur() == c

block twoWokenByOneCall:
  reset(4)
  let a = cur(); blockCur()
  let b = cur(); blockCur()
  procWake(b); procWake(a); between()
  doAssert cur() == b, "the first woken runs first"

block idleWaiterKeepsTheCpu:
  reset(1)
  blockCur()
  doAssert cur() == 0 and procTable.tasks[0].state == ptsBlocked, "nothing else: it idles"
  wake(0)
  doAssert procTable.tasks[0].state == ptsRunning

block lowerClassDoesNotInterrupt:
  reset(1)
  let app = cur(); blockCur()
  let server = procSpawn("s", nil, tcServer, 0)
  tick()
  doAssert cur() == server
  wake(app)
  doAssert cur() == server
  tick(); doAssert cur() == server
  blockCur(); doAssert cur() == app
  wake(server); doAssert cur() == server

block aNapEndsOnTime:
  # 0 naps for 2 ms while 1 and 2 only compute: it runs at the very moment, not at a tick
  reset(3)
  while cur() != 0: tick()
  for _ in 0 ..< 4:
    let t = ns + 2_000_000
    napCur(2_000_000)
    doAssert cur() != 0
    let busy = cur()
    discard compute(5_000_000)
    doAssert cur() == 0 and ns == t, "the program does not run at the moment its sleep ends"
    napCur(100_000_000)
    doAssert cur() == busy, "the turn it cut into goes on"
    discard compute(20_000_000)
    while cur() != 0: discard compute(20_000_000)

block theLimit:
  reset(2)
  while cur() != 0: tick()
  napCur(1_000_000)
  discard compute(5_000_000)
  doAssert cur() == 0
  let t = ns
  discard compute(8_000_000)                  # wants 8 ms of the other's turn
  doAssert cur() == 1 and ns == t + MaxCutNs, "it was not stopped at its limit"
  doAssert procTable.stats.clockStops == 1

block onItsAccount:
  # What a napper wakes runs on its account: two of them cannot take more than one.
  reset(3)
  while cur() != 2: tick()
  blockCur()                                  # 2 waits for a message
  while cur() != 0: tick()
  napCur(1_000_000)
  doAssert cur() == 1
  discard compute(5_000_000)
  doAssert cur() == 0
  let t = ns
  discard compute(500_000)
  wake(2); doAssert cur() == 2
  discard compute(9_000_000)
  doAssert cur() == 1 and ns == t + MaxCutNs, "the woken program ran past the limit of the one that woke it"

proc startOfTurnOf(slot: int) =
  tick()
  while cur() != slot: tick()

proc computeUntil(moment: uint64) =
  while ns < moment: discard compute(moment - ns)

block theLimitForAll:
  # The naps of five programs end at one moment, in the turn of 0, and each wants far more than its share.
  const Moment = 200_500_000'u64
  reset(6)
  for i in 1 .. 5:
    startOfTurnOf(i)
    napCur(Moment - ns)
  computeUntil(Moment)
  doAssert cur() != 0
  while cur() != 0: discard compute(9_000_000)
  doAssert ns == Moment + MaxCutAllNs, "together they took " & $(ns - Moment) & " ns of one turn"

block napsAddUp:
  # Many short cuts count like one long one.
  reset(2)
  startOfTurnOf(0)
  napCur(TickNs + 1_000_000)                  # it wakes in the turn of 1
  while cur() != 0: discard compute(100_000)
  let turn = mockTicks
  var took = 0'u64
  while mockTicks == turn:
    let t = ns
    if cur() != 0: discard compute(100_000)
    else:
      let goesOn = compute(300_000)
      took += ns - t
      if goesOn: napCur(10_000)
  doAssert took <= MaxCutNs, "a napping program took " & $took & " ns of one turn"

block aCutDoesNotEndTheTurn:
  # A turn begins 50 us before a tick, a napping program cuts in, the tick comes: it is still the same turn.
  const Edge = 20 * TickNs
  reset(4)
  startOfTurnOf(3)
  napCur(Edge - 30_000 - ns)
  computeUntil(Edge - 50_000)
  blockCur()
  let victim = cur()                          # and the fourth program is next in the ring
  computeUntil(Edge - 30_000)
  doAssert cur() == 3
  computeUntil(Edge)
  doAssert cur() == victim, "the tick took a turn away that had only just begun"

block oldClaimsDoNotInterrupt:
  # One call wakes three programs just before a tick. The turn after it belongs to whoever the ring gives it to.
  reset(5)
  for i in 1 .. 3:
    startOfTurnOf(i)
    blockCur()
  startOfTurnOf(4)
  for i in 1 .. 3: procWake(i)
  tick()
  let owner = cur()
  between()
  doAssert cur() == owner, "a program woken before the tick took the turn after it"

# A victim that only computes, against programs that do whatever they can to keep the CPU: wake each other, block at
# any moment, sleep to just the next tick, nap for a microsecond. The victim's turn must come round, and be worth at
# least half a tick.
const
  Victim = 0
  CallNs = 1_000'u64                          # what a syscall costs an attacker

proc attack(others, ticks: int; act: proc()): tuple[worst: uint64, share: float] =
  ## The least the victim got in any 2 * (others + 1) + 1 ticks in a row, and its share of the whole time.
  reset(others + 1)
  let window = 2 * (others + 1) + 1
  var got = newSeq[uint64](ticks + 2)         # per tick
  let start = mockTicks
  while mockTicks - start < uint64(ticks):
    let t0 = ns
    let slotOfTime = int(mockTicks - start)
    if cur() == Victim and procTable.currentCanRun:
      discard compute(1_000_000)
      got[slotOfTime] += ns - t0
      if cur() == Victim: between()           # it makes a syscall: nobody may use that to take its turn
    elif procTable.currentCanRun: act()
    else: discard compute(1_000_000)          # nobody can run
  result.worst = high(uint64)
  var total = 0'u64
  for i in 0 ..< ticks: total += got[i]
  for i in 0 .. ticks - window:
    var sum = 0'u64
    for j in i ..< i + window: sum += got[j]
    result.worst = min(result.worst, sum)
  result.share = float(total) / float(uint64(ticks) * TickNs)

block nobodyIsStarved:
  for seed in 1 .. 100:
    var r = initRand(seed)
    let others = 1 + r.rand(5)
    let (worst, share) = attack(others, 100, proc() =
      if not compute(CallNs + uint64(r.rand([1_000, 50_000, 3_000_000][r.rand(2)]))): return
      case r.rand(6)
      of 0: wake(1 + r.rand(others - 1))
      of 1: blockCur(uint64(1 + r.rand(1)))
      of 2: (procWake(1 + r.rand(others - 1)); blockCur(3))
      of 3: (for i in 1 .. others: procWake(i))    # one call that wakes many
      of 4: napCur(uint64(r.rand(5_000)))
      of 5: napCur(uint64(r.rand(12_000_000)))
      else: discard)
    doAssert worst >= TickNs div 2, "the victim got only " & $worst & " ns in a round, with " & $others & " others, seed " & $seed
    doAssert share >= 0.45 / float(others + 1), "the victim got " & $share & " of the time, with " & $others & " others, seed " & $seed

block nobodyLeavesOnlyCrumbs:
  # Programs that compute until just before each tick and then sleep for a moment: the victim's turns begin just before
  # a tick. It must keep the CPU through that tick, also when one of them cuts in.
  for others in 1 .. 4:
    for nap in [1_000'u64, 60_000, 200_000]:
      let (worst, share) = attack(others, 100, proc() =
        let left = (mockTicks + 1) * TickNs - ns
        if left > 100_000: (if not compute(left - 50_000): return)
        if compute(CallNs): napCur(nap))
      doAssert worst >= TickNs div 2 and share >= 0.45 / float(others + 1),
        "the victim got " & $worst & " ns in a round, " & $share & " of the time; others " & $others & ", nap " & $nap

block napsTakeNoTurn:
  # Programs that nap for a microsecond, compute until they are stopped, and nap again.
  for others in 1 .. 5:
    let (worst, share) = attack(others, 100, proc() =
      if not compute(CallNs): return
      napCur(1)
      if cur() != Victim: discard compute(3_000_000))
    doAssert worst >= TickNs div 2 and share >= 0.45 / float(others + 1),
      "the victim got " & $worst & " ns in a round, " & $share & " of the time; others " & $others

echo "PASS: a woken task runs at once, a nap ends on time, and every task keeps its turns"
