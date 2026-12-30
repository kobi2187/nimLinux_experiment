# SPDX-License-Identifier: GPL-2.0
## Task switching: the only code that takes the CPU from one task and gives it to another. Who runs next is decided in
## process_table.nim ("Who runs next"). There are five places to switch:
##   - the timer tick,
##   - the alarm (drivers/lapic.nim): a task's moment on the fine clock has come, or a task has used up its limit,
##   - the end of a device interrupt that woke a task,
##   - the end of a syscall that woke a task,
##   - a task that blocks or ends (`blockUntilWoken`, `endForGood`).
## A task that waits inside the kernel must use `blockUntilWoken` or `waitForTick`, never its own sti/hlt loop: that
## would keep the CPU, asleep, until the next tick although others could run.
##
## A kernel task (the shell) that wakes a program goes on until it waits, or until the next interrupt.

when defined(kernelFull):
  import ../kern/interrupts
  import ../arch/x86_64/[cpu_primitives, tss]
  import ../drivers/[pic, pit, lapic, tsc]
  import ../core/log
  import process_table

  proc contextSwitch(oldRsp: ptr uint64; newRsp: uint64) {.importc, cdecl.}   # boot_asm.S
  proc fxSave(dst: pointer) {.importc, cdecl.}
  proc fxRestore(src: pointer) {.importc, cdecl.}

  var gHasAlarm = false
  var gAlarmAt = NoMoment                  # the moment the alarm is set to

  proc setAlarm() =
    ## Set it to the next moment something has to happen. Without a one-shot timer the tick looks after it.
    let at = procNextAlarm(procTable)
    if at == gAlarmAt: return
    gAlarmAt = at
    if at == NoMoment: lapicAlarmOff()
    else:
      let t = tscNanos()
      lapicAlarm(if at > t: at - t else: 0'u64)

  proc switchTo(next: int16; why: SwitchWhy) =
    ## Called inside an interrupt frame (isr_common_stub). When contextSwitch returns, it is on the stack of the
    ## incoming task, inside the frame that task was interrupted in.
    if procTable.tasks[next].rsp == 0:
      # Never switch to a context that was never saved (would `ret` to 0).
      klogInt(llError, "switch: refusing a task with rsp=0, slot=", int64(next))
      klogInt(llError, "switch:   its pid=", int64(procTable.tasks[next].pid))
      klogInt(llError, "switch:   current slot=", int64(procTable.current))
      return
    let prev = procTable.current
    if prev >= 0 and procTable.tasks[prev].used:
      if not kstackIntact(prev):
        # Loud, not silent: an overflowed kstack has already written into the neighbouring procTable entries.
        klogInt(llError, "switch: kernel stack overflow in task slot=", int64(prev))
      fxSave(addr procTable.tasks[prev].fpuState[0])
      procTable.tasks[prev].fpuValid = true
    procTake(procTable, next, why, tscNanos())
    setAlarm()
    if onTaskSwitch != nil: onTaskSwitch(int(next))
    if onSpaceSwitch != nil: onSpaceSwitch(int(next))     # the incoming task's own page tables
    if procTable.tasks[next].fpuValid: fxRestore(addr procTable.tasks[next].fpuState[0])
    globalTss.rsp0 = kstackTop(next)                      # its syscalls and interrupts use its kernel stack
    # With no previous task (boot) there is nowhere to save the old stack: the write goes to a field about to be stale.
    contextSwitch(addr procTable.tasks[if prev >= 0: prev else: next].rsp, procTable.tasks[next].rsp)

  proc switchBetweenTicks() {.nimcall.} =
    ## Interrupts are off. The current task gives way to a woken one, or to any if it cannot go on itself.
    var byTurn = false
    let next = if procTable.currentCanRun: procPickWoken(procTable)
               else: procPickOnBlock(procTable, tscNanos(), byTurn)
    if next >= 0 and next != procTable.current: switchTo(next, if byTurn: swTurn else: swAhead)
    else: setAlarm()

  proc onGiveUpCpu(ctx: ptr ExceptionContext) {.nimcall.} = switchBetweenTicks()

  proc onTick(ctx: ptr ExceptionContext) {.nimcall.} =
    ## IRQ0: count, wake the sleepers whose time has come, give the next task its turn.
    pitTick()
    procTickCurrent(procTable)
    procWakeExpired(procTable)
    picEoi(0)
    let next = procPickAtTick(procTable, tscNanos())
    if not gHasAlarm: procWakeDue(procTable, tscNanos())
    if next >= 0: switchTo(next, swTick)
    else: setAlarm()

  proc onAlarm(ctx: ptr ExceptionContext) {.nimcall.} =
    lapicEoi()
    gAlarmAt = NoMoment                                 # it has rung: whatever comes next must be set again
    let t = tscNanos()
    procWakeDue(procTable, t)
    let next = procPickAtLimit(procTable, t)
    if next >= 0: switchTo(next, swLimit)
    else: switchBetweenTicks()

  proc onAlarmGhost(ctx: ptr ExceptionContext) {.nimcall.} = discard

  proc afterDevice() {.nimcall.} =
    if procTable.woke: switchBetweenTicks()

  proc giveUpCpu() {.inline.} =
    ## Through a software interrupt, so that this task is saved in the same frame as an interrupted one.
    static: doAssert VecGiveUpCpu == 48
    {.emit: """asm volatile("int $48" ::: "memory", "cc");""".}

  proc switchAfterSyscall*() =
    ## At the end of every syscall, interrupts off: a program this call woke runs now.
    if procTable.woke: giveUpCpu()

  proc blockUntilWoken*(me: int) =
    ## The current task has blocked itself (procSleepUntil): let others run until it is woken. Interrupts must be off,
    ## and are off again afterwards.
    doAssert me == int(procTable.current), "blockUntilWoken: only the current task can wait here"
    while procTable.tasks[me].state == ptsBlocked:
      giveUpCpu()
      if procTable.tasks[me].state == ptsBlocked: idleUntilInterrupt()     # nothing else can run

  proc waitForTick*() =
    ## Let others run until the next tick. Keeps the caller's interrupt state.
    let fl = disableInterrupts()
    let me = int(procTable.current)
    if me < 0 or not procTable.tasks[me].used:
      idleUntilInterrupt()                                # no task yet (boot)
    else:
      procSleepUntil(me, pitTicks() + 1)
      blockUntilWoken(me)
    restoreInterrupts(fl)

  proc letOthersRun*() =
    ## For a task that polls: if another task could run, wait for the next tick; otherwise go on polling.
    for i in 0 ..< MaxTasks:
      if i != int(procTable.current) and procTable.tasks[i].used and procTable.tasks[i].state == ptsReady:
        waitForTick()
        return

  proc endForGood*() {.noreturn.} =
    ## The current task has been killed (procKill): it never runs again.
    discard disableInterrupts()
    while true:
      giveUpCpu()
      idleUntilInterrupt()

  proc taskSwitchInit*() =
    let im = getInterruptManager()
    doAssert im.registerExceptionHandler(IRQ_TIMER, onTick).isOk, "the timer already has a handler"
    doAssert im.registerExceptionHandler(VecGiveUpCpu, onGiveUpCpu).isOk, "vector 48 already has a handler"
    doAssert im.registerExceptionHandler(VecAlarm, onAlarm).isOk, "vector 49 already has a handler"
    doAssert im.registerExceptionHandler(VecAlarmGhost, onAlarmGhost).isOk, "vector 50 already has a handler"
    afterDeviceInterrupt = afterDevice
    gHasAlarm = lapicInit(VecAlarm, VecAlarmGhost)
    if not gHasAlarm:
      klog(llWarn, "no one-shot timer: a program that sleeps on the fine clock wakes at the next tick")

else:
  # Host tests link the syscalls but have no tasks to switch (no assembly): getting here is a mistake in the test.
  const NoTasks = "task switching needs the kernel (kernelFull)"
  proc blockUntilWoken*(me: int) = raiseAssert NoTasks
  proc waitForTick*() = raiseAssert NoTasks
  proc letOthersRun*() = raiseAssert NoTasks
  proc endForGood*() {.noreturn.} = raiseAssert NoTasks
