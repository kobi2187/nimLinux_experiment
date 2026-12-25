# SPDX-License-Identifier: GPL-2.0
## The kernel's handle space and channel store (ipc/handles), and the syscalls over them.
##
## One `HandleSpace` and one `ChannelStore` for the whole kernel; a task's table is indexed by its
## process-table slot and attached lazily on first use. A task's death closes its handles and
## releases what that frees (kernel/abi/task_cleanup.nim calls khReleasePid).
##
## Error codes are `-ord(ChResult)` (ipc/handles/channel.nim): 0 is success, -1 is a bad
## argument or handle (the syscall gate's generic refusal means the same).
import ../../ipc/handles/handle_table
import ../../ipc/handles/channel
import ../process_table
import ../task_switch
import ../buffers/kbuffers
import ../../ipc/buffers/types as bufTypes
import ../../core/log
import ../../drivers/[pit, tsc]
import ../../arch/x86_64/cpu_primitives

const WaitMax* = 32                 ## handles one wait can cover

var
  gHs*: HandleSpace
  gCh*: ChannelStore
  gCalls: array[HsMaxTasks, uint64]                 ## syscalls each task has made (the cost model's count)
  gWaitN: array[HsMaxTasks, int]                    ## handles each blocked task is waiting on
  gWaitEnds: array[HsMaxTasks, array[WaitMax, int32]]

type
  PortProbe* = proc(t: int; h: Handle; key: var int32; bits: var uint32): bool {.nimcall.}
    ## Installed by kernel/ports: is h a port handle of task t that may be waited on? If so, its wait key
    ## (a negative number naming the port, never an end index) and its readiness bits (bit 0: an event
    ## is waiting).

var gPortProbe*: PortProbe

proc khWakeKey*(key: int32) =
  ## Wake every task waiting on this key: a channel end index (>= 0) or a port (< 0). Safe from an IRQ.
  let fl = disableInterrupts()
  for t in 0 ..< HsMaxTasks:
    for k in 0 ..< gWaitN[t]:
      if gWaitEnds[t][k] == key:
        procWake(t)
        break
  restoreInterrupts(fl)

proc onEndReady(endIdx: int) {.nimcall.} =
  ## A message was queued for an end, or its peer closed: wake the tasks waiting on it.
  khWakeKey(int32(endIdx))

proc khInit*() =
  hsInit(gHs)
  chInit(gCh)
  chSetReadyHook(onEndReady)
  chSetForeignHooks(kbufForeignCanDeliver, kbufForeignDeliver, kbufForeignDrop)   # buffers ride in messages

proc khCountCall*() =
  ## One more syscall by the running task (called by the gate's check for every call).
  let t = int(procTable.current)
  if t >= 0 and t < HsMaxTasks: inc gCalls[t]

proc khMe*(): int =
  ## The calling task's slot (its table), attached on first use; -1 when no task is current.
  let t = int(procTable.current)
  if t < 0 or t >= HsMaxTasks: return -1
  doAssert hsAttach(gHs, t) == heOk, "khMe: the current task has no handle table"
  t

proc khReleasePid*(pid: uint32) =
  ## Task exit, kill or fault: close every handle the task holds and release what that frees.
  for slot in 0 ..< process_table.MaxTasks:
    if procTable.tasks[slot].used and procTable.tasks[slot].pid == pid:
      gWaitN[slot] = 0
      gCalls[slot] = 0
      chCloseAll(gHs, gCh, slot)

proc khGrant*(fromTask: int; h: Handle; childSlot: int; rights: Rights): bool =
  ## Spawn-time grant: move handle h from the spawner's table into the (fresh) table of the child.
  ## The first grant to a new task lands on the bootstrap value. Call with interrupts off, between
  ## creating the task and letting it run.
  if fromTask < 0 or childSlot < 0 or childSlot >= HsMaxTasks: return false
  doAssert hsAttach(gHs, childSlot) == heOk, "khGrant: the child's slot is not a task"
  let first = hsHandleCount(gHs, childSlot) == 0
  var f: Flight
  if hsTransferOut(gHs, fromTask, h, rights, f) != heOk: return false
  var nh: Handle
  if hsTransferIn(gHs, childSlot, f, nh) != heOk:
    chDropFlight(gHs, gCh, f)
    return false
  if first and nh != BootstrapHandle:
    klog(llWarn, "khGrant: first handle is not the bootstrap value")
  true

# ── syscalls ──────────────────────────────────────────────────────────────────

type
  ChanPairReq {.packed.} = object
    size, rights0, rights1, pad: uint32
    badge0, badge1: uint64
    h0, h1: uint32

  SendEnt {.packed.} = object
    h, rights, kind: uint32            ## kind 0: a handle of this table; 1/2/3: a BUFFER handle sent by move/lend/share

  SendListReq {.packed.} = object
    n: uint32
    ent: array[ChMaxFlights, SendEnt]

  ChanInfo {.packed.} = object
    n: int32
    nGot: uint32
    badge: uint64
    got: array[ChMaxFlights, uint32]
    kind: array[ChMaxFlights, uint32]  ## 0: a handle of this table; 1: a buffer handle

template code(r: ChResult): int = -ord(r)

proc abiChanPair*(req: pointer): int {.nimcall.} =
  ## New channel; the caller gets both ends. The badge of an end's handle is what the OTHER side
  ## sees on every message written through it. Rights are limited to what a channel end has.
  let t = khMe()
  if t < 0: return code(crBadTask)
  if not chMayCreate(gCh, t): return code(crNoChannels)
  var q = cast[ptr ChanPairReq](req)[]
  let mask = rtChannelDefault
  var r0 = Rights(q.rights0) and mask
  var r1 = Rights(q.rights1) and mask
  if r0 == rtNone: r0 = rtChannelDefault
  if r1 == rtNone: r1 = rtChannelDefault
  var a, b: Handle
  let r = chCreate(gHs, gCh, t, r0, r1, q.badge0, q.badge1, a, b)
  if r != crOk: return code(r)
  let o = cast[ptr ChanPairReq](req)
  o.h0 = uint32(a); o.h1 = uint32(b)
  0

proc abiChanWrite*(h: uint32; data: pointer; len: int; send: pointer): int {.nimcall.} =
  ## Write a message, optionally carrying up to 4 handles in all: handles of this task's table
  ## (kind 0) and buffer handles (kind 1/2/3 = move/lend/share). Everything that can fail is checked
  ## BEFORE anything irreversible happens (a buffer sent by move and then lost to a later failure
  ## would be gone), so the write either happens completely or changes nothing.
  let t = khMe()
  if t < 0: return code(crBadTask)
  if len < 0 or len > ChMsgBytes: return code(crTooBig)
  var sl: array[ChMaxFlights, SendHandle]
  var bh, bk: array[ChMaxFlights, uint32]
  var nG, nB = 0
  if send != nil:
    let q = cast[ptr SendListReq](send)[]
    if q.n > uint32(ChMaxFlights): return code(crTooManyHandles)
    for i in 0 ..< int(q.n):
      if q.ent[i].kind == 0:
        sl[nG] = SendHandle(h: Handle(q.ent[i].h), rights: Rights(q.ent[i].rights)); inc nG
      elif q.ent[i].kind <= 3:
        bh[nB] = q.ent[i].h; bk[nB] = q.ent[i].kind; inc nB
      else: return code(crBadHandle)
  let bytes = cast[ptr UncheckedArray[byte]](data)
  let hh = Handle(h)
  # 1. check everything, change nothing
  let chk = chWriteCheck(gHs, gCh, t, hh, len, toOpenArray(sl, 0, nG - 1), nB)
  if chk != crOk: return code(chk)
  if nB > 0:
    if kbufFlightRoom() < nB: return -(20 + ord(bufTypes.beRingFull))
    for i in 0 ..< nB:
      let e = kbufCanSend(bh[i], bk[i])
      if e != 0: return e
      for j in 0 ..< i:
        if bh[j] == bh[i]: return -(20 + ord(bufTypes.beBadHandle))        # the same buffer handle twice
  # 2. the irreversible part: it cannot fail now (one CPU, syscalls run with interrupts off)
  var ff: array[ChMaxFlights, ForeignFlight]
  for i in 0 ..< nB:
    var id: int32
    let e = kbufSendFlight(bh[i], bk[i], id)
    if e != 0:
      for j in 0 ..< i: kbufCancelFlight(ff[j].id)
      return e
    ff[i] = ForeignFlight(kind: 1, id: id)
  let r = chWrite(gHs, gCh, t, hh, toOpenArray(bytes, 0, len - 1), toOpenArray(sl, 0, nG - 1),
                  toOpenArray(ff, 0, nB - 1))
  if r != crOk:
    for i in 0 ..< nB: kbufCancelFlight(ff[i].id)
  code(r)

proc abiChanRead*(h: uint32; buf: pointer; cap: int; info: pointer): int {.nimcall.} =
  let t = khMe()
  if t < 0: return code(crBadTask)
  if cap < 0: return code(crTooBig)
  let bytes = cast[ptr UncheckedArray[byte]](buf)
  var n, nGot, nGotF: int
  var badge: uint64
  var got: array[ChMaxFlights, Handle]
  var gotF: array[ChMaxFlights, ForeignGot]
  let r = chReadEx(gHs, gCh, t, Handle(h), toOpenArray(bytes, 0, cap - 1), n, badge, got, nGot,
                   gotF, nGotF)
  if info != nil:
    let o = cast[ptr ChanInfo](info)
    o.n = int32(n); o.badge = badge
    o.nGot = uint32(nGot + nGotF)
    for i in 0 ..< ChMaxFlights: o.got[i] = 0; o.kind[i] = 0
    for i in 0 ..< nGot: o.got[i] = uint32(got[i])
    for i in 0 ..< nGotF:
      o.got[nGot + i] = gotF[i].h
      o.kind[nGot + i] = uint32(gotF[i].kind)
  code(r)

type BatchInfo {.packed.} = object
  used, nMsgs: uint32
  badge: uint64

proc abiChanWriteBatch*(h: uint32; buf: pointer; len: int; count: int): int {.nimcall.} =
  ## Queue `count` records (u16 little-endian length, then the bytes) in ONE call. Returns how many
  ## were queued (fewer than `count` if the queue filled), or a negative error. Bytes only.
  let t = khMe()
  if t < 0: return code(crBadTask)
  if len < 0: return code(crTooBig)
  let bytes = cast[ptr UncheckedArray[byte]](buf)
  var written: int
  let r = chWriteBatch(gHs, gCh, t, Handle(h), toOpenArray(bytes, 0, len - 1), count, written)
  if r != crOk: return code(r)
  written

proc abiChanReadBatch*(h: uint32; buf: pointer; cap: int; info: pointer): int {.nimcall.} =
  ## Take the queued messages that carry no handles, packed as records, in ONE call. Returns the
  ## number of messages (>= 1) or a negative error; info gets the bytes used and the sender's badge.
  let t = khMe()
  if t < 0: return code(crBadTask)
  if cap < 0: return code(crTooBig)
  let bytes = cast[ptr UncheckedArray[byte]](buf)
  var used, nMsgs: int
  var badge: uint64
  let r = chReadBatch(gHs, gCh, t, Handle(h), toOpenArray(bytes, 0, cap - 1), ChQueueDepth,
                      used, nMsgs, badge)
  if info != nil:
    let o = cast[ptr BatchInfo](info)
    o.used = uint32(used); o.nMsgs = uint32(nMsgs); o.badge = badge
  if r != crOk: return code(r)
  nMsgs

proc abiKernelCalls*(): int {.nimcall.} =
  ## How many syscalls the caller has made so far, including this one: the count the cost model
  ## ("about one kernel call per frame") is stated in.
  let t = khMe()
  if t < 0: return 0
  int(gCalls[t])

proc abiHandleClose*(h: uint32): int {.nimcall.} =
  let t = khMe()
  if t < 0: return code(crBadTask)
  code(chClose(gHs, gCh, t, Handle(h)))

proc abiHandleDup*(h: uint32; rights: uint32): int {.nimcall.} =
  ## A second handle to the same object with rights that are a subset of the original's.
  let t = khMe()
  if t < 0: return code(crBadTask)
  var nh: Handle
  case hsDuplicate(gHs, t, Handle(h), Rights(rights), nh)
  of heOk: int(uint32(nh))
  of heWidens: code(crWidens)
  of heNoRight: code(crNoRight)
  of heTableFull: code(crTableFull)
  of heBadTask, heBadHandle, heWrongType, heObjsFull, heBadObject: code(crBadHandle)   # no catch-all: a new HsError must be mapped here

proc abiChanStatus*(h: uint32): int {.nimcall.} =
  ## bit 0: a message can be read now; bit 1: the peer has closed.
  let t = khMe()
  if t < 0: return code(crBadTask)
  var o: ObjId
  var b: uint64
  if hsLookup(gHs, t, Handle(h), okChannelEnd, rtNone, o, b) != heOk: return code(crBadHandle)
  (if chReadable(gHs, gCh, t, Handle(h)): 1 else: 0) or (if chPeerClosed(gHs, gCh, t, Handle(h)): 2 else: 0)

# ── wait (mechanism S4) ───────────────────────────────────────────────────────

type WaitItem {.packed.} = object
  h, ready: uint32

type
  UntilKind = enum utForever, utTick, utMoment
  Until = object
    case kind: UntilKind
    of utForever: discard
    of utTick: tick: uint64          ## pitTicks()
    of utMoment: ns: uint64          ## the fine clock

proc passed(u: Until): bool =
  case u.kind
  of utForever: false
  of utTick: pitTicks() >= u.tick
  of utMoment: tscNanos() >= u.ns

proc sleepUntil(t: int; u: Until) =
  case u.kind
  of utForever: procSleepUntil(t, 0)          # 0: until somebody wakes it
  of utTick: procSleepUntil(t, u.tick)
  of utMoment: procSleepUntilNs(t, u.ns)

proc waitOn(items: pointer; n, least: int; until: Until): int =
  ## Block until one of up to WaitMax (and at least `least`) channel ends is readable or its peer has closed, or
  ## `until` has passed. Each item's `ready` gets bit 0 (readable) and
  ## bit 1 (peer closed). Returns how many items are ready (0 = timed out) or a negative error.
  ## A blocked task is not scheduled and costs nothing; a channel write or close wakes it, and it
  ## runs at once (kernel/task_switch.nim).
  let t = khMe()
  if t < 0: return code(crBadTask)
  if n < least or n > WaitMax: return code(crBadHandle)
  let it = cast[ptr UncheckedArray[WaitItem]](items)
  var ends: array[WaitMax, int32]
  var isPort: array[WaitMax, bool]
  for i in 0 ..< n:
    var o: ObjId
    var b: uint64
    let h = it[i].h                          # the caller's memory: read it once
    if hsLookup(gHs, t, Handle(h), okChannelEnd, rtWait, o, b) == heOk:
      ends[i] = hsObjPayload(gHs, o)
    else:
      var key: int32
      var bits: uint32
      if gPortProbe == nil or not gPortProbe(t, Handle(h), key, bits): return code(crBadHandle)
      ends[i] = key; isPort[i] = true
  while true:
    var ready = 0
    for i in 0 ..< n:
      let h = Handle(it[i].h)
      var bits = 0'u32
      if isPort[i]:
        var key: int32
        discard gPortProbe(t, h, key, bits)  # it answered once already; the handle is still ours (IF=0)
      else:
        if chReadable(gHs, gCh, t, h): bits = bits or 1
        if chPeerClosed(gHs, gCh, t, h): bits = bits or 2
      it[i].ready = bits
      if bits != 0: inc ready
    if ready > 0: return ready
    if until.passed: return 0
    gWaitN[t] = n
    for i in 0 ..< n: gWaitEnds[t][i] = ends[i]
    sleepUntil(t, until)
    blockUntilWoken(t)
    gWaitN[t] = 0

proc abiWait*(items: pointer; n: int; ticks: uint32): int {.nimcall.} =
  ## The timeout is a number of ticks, 0xFFFFFFFF = none.
  waitOn(items, n, least = 1, if ticks == 0xFFFFFFFF'u32: Until(kind: utForever)
                              else: Until(kind: utTick, tick: pitTicks() + uint64(ticks)))

proc abiWaitUntil*(items: pointer; n: int; ns: uint64): int {.nimcall.} =
  ## Until a moment on the fine clock (the time page's). n = 0: only sleep. -1 if there is no fine clock.
  if not tscReady(): return -1
  waitOn(items, n, least = 0, Until(kind: utMoment, ns: ns))
