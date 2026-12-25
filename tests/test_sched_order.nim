# SPDX-License-Identifier: GPL-2.0
## Who runs next (kernel/process_table.nim, "Who runs next"): a woken task runs at once, and nobody loses its turns
## by it. The kernel's part is played by `Sim`: a tick, a wake, a block, in the same order of calls as
## kernel/task_switch.nim.
import std/random
import ../kernel/process_table

proc spawnN(n: int; cls = tcApp) =
  for _ in 0 ..< n: doAssert procSpawn("t", nil, cls, 0) >= 0

proc reset(n: int) =
  procTableInit()
  procTable.woke = false; procTable.midTick = false; procTable.stats = SchedulerStats()
  mockTicks = 1
  spawnN(n)
  let first = procPickNext(procTable)
  procTake(procTable, first, atTick = true, byTurn = true)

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
  let next = if procTable.currentCanRun: procPickWoken(procTable) else: procPickOnBlock(procTable, byTurn)
  if next >= 0 and int(next) != cur(): procTake(procTable, next, atTick = false, byTurn = byTurn)
  check()

proc wake(slot: int) =
  procWake(slot)
  between()                                   # the end of the syscall or the interrupt

proc blockCur(ticks = 0'u64) =                # 0: until woken
  procSleepUntil(cur(), if ticks == 0: 0'u64 else: mockTicks + ticks)
  between()

proc tick() =
  inc mockTicks
  procWakeExpired(procTable)
  let next = procPickAtTick(procTable)
  if next >= 0: procTake(procTable, next, atTick = true, byTurn = true)
  check()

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

# A victim that only computes, against programs that do whatever they can to keep the CPU: wake each other, block at
# any moment, sleep to just the next tick. The victim must get whole ticks, tick to tick, in every stretch.
proc victimShare(others, ticks: int; strategy: proc(): void): int =
  ## Longest stretch of ticks in which the victim (task 0) did not run from one tick to the next.
  reset(others + 1)
  var lastFull = mockTicks
  for _ in 0 ..< ticks:
    let ranAtStart = cur() == 0
    var always = ranAtStart
    if not ranAtStart: strategy()
    else:
      between()                               # it makes a syscall: nobody may use that to take its turn
      always = cur() == 0
    if always: lastFull = mockTicks + 1
    tick()
    result = max(result, int(mockTicks - lastFull))

block nobodyIsStarved:
  for seed in 1 .. 300:
    var r = initRand(seed)
    let others = 1 + r.rand(5)
    let worst = victimShare(others, 400, proc() =
      for _ in 0 .. r.rand(12):
        if cur() == 0: break                  # the victim has it: only a tick takes it away
        case r.rand(4)
        of 0: wake(1 + r.rand(others - 1))
        of 1: blockCur(uint64(r.rand(2)))
        of 2: (procWake(1 + r.rand(others - 1)); blockCur())
        of 3: (for i in 1 .. others: procWake(i))   # one call that wakes many, just before the tick
        else: discard)                        # computes
    doAssert worst <= 2 * (others + 1), "the victim waited " & $worst & " ticks, with " & $others & " others, seed " & $seed

block nobodyLeavesOnlyCrumbs:
  # Two programs compute through a whole tick and sleep just before the next one: the victim's turns come just
  # before a tick. It must keep the CPU through that tick.
  let worst = victimShare(2, 300, proc() = (if cur() != 0: blockCur(1)))
  doAssert worst <= 6, "the victim waited " & $worst & " ticks for a whole one"

echo "PASS: a woken task runs at once, and every task keeps its turns"
