# SPDX-License-Identifier: GPL-2.0
## Channel endpoints over the handle table (docs/proposals/capabilities.md, M1/M7).
##
## A channel is a PAIR of endpoints created together; each end is a kernel object a task holds
## through a handle. A message carries bytes and up to ChMaxFlights handles, which MOVE with it.
##   * Badge: every handle has a badge fixed by whoever issued it. A message reaches the receiver
##     stamped with the badge of the handle it was WRITTEN THROUGH. The sender cannot change it, so a
##     server knows which session it is talking to without any lookup, pid or value the client
##     controls (seL4's badged endpoints).
##   * Peer closed: when the last handle to one end is closed, the other end sees `crPeerClosed`
##     once it has read the messages that were already queued for it (Zircon's PEER_CLOSED).
##   * Ownership: a message in a queue owns its handles. If the receiving end dies unread, they are
##     released (cascading to further channel ends); nothing leaks and nothing dangles.
##   * Cycles: two channels can each hold the other's end in an unread message, with no outside
##     reference left: reference counting alone never frees them, and a hostile task could use that to
##     exhaust the tables. So an unread message belongs to its SENDER: when the sender dies, the
##     handles riding in its unread messages are released (the bytes stay readable). A leak can
##     therefore outlive only the task that made it, never the system. This applies to handles of
##     the table (a channel end can hold a queue, so cycles are possible). FOREIGN flights (buffers)
##     survive their sender: a buffer holds no queue, cannot be part of a cycle, and "send a result
##     and exit" must not lose it.
##   * Owner: a channel counts for the task that created it. When that task dies it counts for whoever keeps it alive.
##     A program may create one more only while it would still own no more than are left free (chMayCreate), so one
##     program gets at most half of them, several get less each, and nobody gets the last.
## There are no names here: a channel is reached only through a handle someone was given.
## Static arrays only; the sizes are tunables, not structure.

import handle_table

const
  ChMaxChans*    = 64            ## channels (pairs of ends)
  ChQueueDepth*  = 16            ## messages queued per end
  ChMsgBytes*    = 256           ## control-plane message size; bulk data moves as buffers
  ChMaxFlights*  = 4             ## handles carried by one message

type
  ChResult* = enum
    ## The numbers are the syscall error codes (negated). 1 is "bad argument/handle" so the syscall
    ## gate's generic refusal (-1) means the same thing.
    crOk, crBadHandle, crWrongType, crNoRight, crWidens, crPeerClosed, crFull, crEmpty,
    crTooBig, crTooManyHandles, crSelfTransfer, crTableFull, crNoChannels, crObjsFull, crHasHandles,
    crBadTask

  SendHandle* = object
    ## A handle to move with a message, and the rights the receiver will get (a subset).
    h*: Handle
    rights*: Rights

  ForeignFlight* = object
    ## A handle of another namespace in transit (today: a buffer, kind 1). Its owner keeps the real
    ## state (the buffers store holds the in-flight transfer); the channel only carries the id and
    ## calls the owner's hooks at delivery and when the message is discarded.
    kind*: uint8
    id*: int32

  ForeignGot* = tuple[kind: uint8, h: uint32]

  ForeignCanDeliver* = proc(kind: uint8; id: int32; t: TaskId): bool {.nimcall.}
  ForeignDeliver* = proc(kind: uint8; id: int32; t: TaskId; handle: var uint32): bool {.nimcall.}
  ForeignDrop* = proc(kind: uint8; id: int32) {.nimcall.}

  Msg = object
    len: uint16
    nFlights: uint8
    nForeign: uint8
    foreign: array[ChMaxFlights, ForeignFlight]
    sender: int16               ## the task that wrote it (see "Cycles" above)
    badge: uint64
    data: array[ChMsgBytes, byte]
    flights: array[ChMaxFlights, Flight]

  End = object
    live: bool                  ## the pair is allocated
    closed: bool                ## this end's object has been destroyed
    peer: int32
    owner: int16                ## whom the pair counts for, -1 = nobody (both ends say the same)
    head, count: int
    q: array[ChQueueDepth, Msg]

  ChannelStore* = object
    ends: array[ChMaxChans * 2, End]

type ReadyHook* = proc(endIdx: int) {.nimcall.}

var
  gReadyHook: ReadyHook                    ## told when an end becomes readable or its peer closes
  gCanDeliver: ForeignCanDeliver
  gDeliver: ForeignDeliver
  gDrop: ForeignDrop
  gPending: array[ChMaxChans * 2, int32]   ## ends whose objects were destroyed, still to process
  gNPending: int
  gOther: DestroyCb                        ## told about destroyed objects that are not channel ends

proc chSetReadyHook*(cb: ReadyHook) =
  ## Called with an end index when a message is queued for it or its peer closes: a task blocked
  ## waiting on that end can be woken (the kernel's wait, S4).
  gReadyHook = cb

proc chSetForeignHooks*(canDeliver: ForeignCanDeliver; deliver: ForeignDeliver; drop: ForeignDrop) =
  ## The owner of a foreign handle kind (the buffers store) says how to check, complete and cancel
  ## a delivery. Without hooks a message carrying foreign flights cannot be sent.
  gCanDeliver = canDeliver; gDeliver = deliver; gDrop = drop

proc chSetDestroyHook*(cb: DestroyCb) =
  ## Called for every destroyed object that is not a channel end (e.g. a buffer to be freed).
  gOther = cb

proc chInit*(c: var ChannelStore) =
  for i in 0 ..< ChMaxChans * 2: c.ends[i] = End()
  gNPending = 0

proc fromHs(e: HsError): ChResult =
  case e
  of heOk: crOk
  of heBadTask: crBadTask
  of heBadHandle, heBadObject: crBadHandle
  of heWrongType: crWrongType
  of heNoRight: crNoRight
  of heWidens: crWidens
  of heTableFull: crTableFull
  of heObjsFull: crObjsFull

proc note(d: Destroyed) =
  ## Record a destroyed object: channel ends go on the worklist, the rest to the hook.
  if not d.happened: return
  if d.kind == okChannelEnd:
    gPending[gNPending] = d.payload
    inc gNPending
  elif gOther != nil:
    gOther(d.kind, d.payload)

proc settle(s: var HandleSpace; c: var ChannelStore) =
  ## Process destroyed ends until none is left. Dropping an end's queued messages releases their
  ## handles, which can destroy more ends: a worklist, not recursion.
  while gNPending > 0:
    dec gNPending
    let i = int(gPending[gNPending])
    if i < 0 or i >= ChMaxChans * 2 or not c.ends[i].live or c.ends[i].closed: continue
    c.ends[i].closed = true
    # drop what was queued for this end
    while c.ends[i].count > 0:
      let m = addr c.ends[i].q[c.ends[i].head]
      for k in 0 ..< int(m.nFlights):
        var d: Destroyed
        hsDropFlight(s, m.flights[k], d)
        note(d)
      for k in 0 ..< int(m.nForeign):
        if gDrop != nil: gDrop(m.foreign[k].kind, m.foreign[k].id)
      c.ends[i].head = (c.ends[i].head + 1) mod ChQueueDepth
      dec c.ends[i].count
    let p = int(c.ends[i].peer)
    if not c.ends[p].closed and gReadyHook != nil: gReadyHook(p)     # the peer now reads "closed"
    if c.ends[p].closed:               # both ends gone: the pair is free again
      c.ends[i] = End()
      c.ends[p] = End()

proc chOwned*(c: ChannelStore; t: TaskId): int =
  ## How many channels count for this task.
  for p in 0 ..< ChMaxChans:
    if c.ends[2 * p].live and int(c.ends[2 * p].owner) == t: inc result

proc chMayCreate*(c: ChannelStore; t: TaskId): bool =
  ## May a PROGRAM create one more? (The kernel's own calls do not ask: it must be able to start programs.)
  var free = 0
  for p in 0 ..< ChMaxChans:
    if not c.ends[2 * p].live: inc free
  chOwned(c, t) + 1 <= free - 1

proc chCreate*(s: var HandleSpace; c: var ChannelStore; t: TaskId; rightsA, rightsB: Rights;
               badgeA, badgeB: uint64; hA, hB: var Handle): ChResult =
  ## Create a channel; task t gets BOTH ends (hand one on in a message or at spawn). The badge of an
  ## end's handle is what the OTHER side sees on every message written through it.
  hA = NoHandle; hB = NoHandle
  var pair = -1
  for p in 0 ..< ChMaxChans:
    if not c.ends[2 * p].live and not c.ends[2 * p + 1].live:
      pair = p
      break
  if pair < 0: return crNoChannels
  let a = 2 * pair
  let b = a + 1
  var oa, ob: ObjId
  var e = hsNewObject(s, okChannelEnd, int32(a), oa)
  if e != heOk: return fromHs(e)
  e = hsNewObject(s, okChannelEnd, int32(b), ob)
  if e != heOk:
    hsDiscardObject(s, oa)
    return fromHs(e)
  e = hsInstall(s, t, oa, rightsA, badgeA, hA)
  if e != heOk:
    hsDiscardObject(s, oa); hsDiscardObject(s, ob)
    return fromHs(e)
  e = hsInstall(s, t, ob, rightsB, badgeB, hB)
  if e != heOk:
    var d: Destroyed
    discard hsClose(s, t, hA, d)                       # releases oa
    hsDiscardObject(s, ob)
    hA = NoHandle; hB = NoHandle
    return fromHs(e)
  c.ends[a] = End(live: true, peer: int32(b), owner: int16(t))
  c.ends[b] = End(live: true, peer: int32(a), owner: int16(t))
  crOk

proc endOf(s: HandleSpace; t: TaskId; h: Handle; need: Rights; endIdx: var int;
           badge: var uint64; obj: var ObjId): ChResult =
  let e = hsLookup(s, t, h, okChannelEnd, need, obj, badge)
  if e != heOk: return fromHs(e)
  endIdx = int(hsObjPayload(s, obj))
  crOk

proc validateSends(s: HandleSpace; t: TaskId; self: ObjId; send: openArray[SendHandle]): ChResult =
  ## Every listed handle is the sender's, may be sent, is not narrowed upward, is not the channel
  ## end being written through, and is listed once. Changes nothing.
  for k in 0 ..< send.len:
    var o: ObjId
    var b: uint64
    var rights: Rights
    var kind: ObjKind
    let le = hsLookupAny(s, t, send[k].h, rtTransfer, kind, o, rights, b)
    if le != heOk: return fromHs(le)
    if not send[k].rights.subsetOf(rights): return crWidens
    if o == self: return crSelfTransfer                   # a channel end cannot ride its own channel
    for j in 0 ..< k:
      if send[j].h == send[k].h: return crBadHandle       # the same handle twice
  crOk

proc chWriteCheck*(s: HandleSpace; c: ChannelStore; t: TaskId; h: Handle; dataLen: int;
                   send: openArray[SendHandle] = []; nForeign = 0): ChResult =
  ## Would a write of dataLen bytes (carrying `send`) through h be accepted right now: handle, right,
  ## size, peer, room, and every listed handle? Changes nothing. A caller that must do something
  ## irreversible first (take a buffer out of the sender's hands) asks this before, so the write
  ## that follows cannot fail for any of these reasons.
  var i: int
  var badge: uint64
  var self: ObjId
  let r = endOf(s, t, h, rtWrite, i, badge, self)
  if r != crOk: return r
  if dataLen < 0 or dataLen > ChMsgBytes: return crTooBig
  if send.len + nForeign > ChMaxFlights: return crTooManyHandles
  if nForeign > 0 and gDrop == nil: return crHasHandles
  let p = int(c.ends[i].peer)
  if c.ends[p].closed: return crPeerClosed
  if c.ends[p].count >= ChQueueDepth: return crFull
  validateSends(s, t, self, send)

proc chWrite*(s: var HandleSpace; c: var ChannelStore; t: TaskId; h: Handle;
              data: openArray[byte]; send: openArray[SendHandle] = [];
              foreign: openArray[ForeignFlight] = []): ChResult =
  ## Write a message through h (needs rtWrite). Either the whole message is queued and every
  ## listed handle has moved, or nothing has changed. `foreign` flights (already taken from their
  ## sender by their owner) ride along; on any failure the CALLER cancels them.
  var i: int
  var badge: uint64
  var self: ObjId
  var r = endOf(s, t, h, rtWrite, i, badge, self)
  if r != crOk: return r
  if data.len > ChMsgBytes: return crTooBig
  if send.len + foreign.len > ChMaxFlights: return crTooManyHandles    # one message carries at most 4 handles in all
  if foreign.len > 0 and gDrop == nil: return crHasHandles
  let p = int(c.ends[i].peer)
  if c.ends[p].closed: return crPeerClosed
  if c.ends[p].count >= ChQueueDepth: return crFull
  r = validateSends(s, t, self, send)             # validate every handle before moving any
  if r != crOk: return r
  # commit
  let slot = (c.ends[p].head + c.ends[p].count) mod ChQueueDepth
  let m = addr c.ends[p].q[slot]
  m.len = uint16(data.len)
  m.nFlights = uint8(send.len)
  m.nForeign = uint8(foreign.len)
  for k in 0 ..< foreign.len: m.foreign[k] = foreign[k]
  m.sender = int16(t)
  m.badge = badge
  for k in 0 ..< data.len: m.data[k] = data[k]
  for k in 0 ..< send.len:
    var f: Flight
    let te = hsTransferOut(s, t, send[k].h, send[k].rights, f)
    doAssert te == heOk, "validated above"
    m.flights[k] = f
  inc c.ends[p].count
  if gReadyHook != nil: gReadyHook(p)
  crOk

proc chReadEx*(s: var HandleSpace; c: var ChannelStore; t: TaskId; h: Handle;
               buf: var openArray[byte]; n: var int; badge: var uint64;
               got: var array[ChMaxFlights, Handle]; nGot: var int;
               gotF: var array[ChMaxFlights, ForeignGot]; nGotF: var int): ChResult =
  ## Read the next message from h's end (needs rtRead). Handles that rode along are installed in
  ## t's table, and foreign flights (buffers) are delivered by their owner's hook into t's other
  ## namespace. Nothing is consumed if the buffer is too small (n = needed size), the table has no
  ## room, or the owner of a foreign flight says it cannot deliver (no room, no budget): the whole
  ## message stays queued and a retry sees the same thing.
  n = 0; nGot = 0; nGotF = 0
  var i: int
  var wb: uint64
  var self: ObjId
  let r = endOf(s, t, h, rtRead, i, wb, self)
  if r != crOk: return r
  if c.ends[i].count == 0:
    return (if c.ends[int(c.ends[i].peer)].closed: crPeerClosed else: crEmpty)
  let m = addr c.ends[i].q[c.ends[i].head]
  n = int(m.len)
  if n > buf.len: return crTooBig
  if int(m.nFlights) > hsFreeSlots(s, t): return crTableFull
  for k in 0 ..< int(m.nForeign):
    if gCanDeliver == nil or not gCanDeliver(m.foreign[k].kind, m.foreign[k].id, t): return crTableFull
  for k in 0 ..< n: buf[k] = m.data[k]
  badge = m.badge
  for k in 0 ..< int(m.nFlights):
    var nh: Handle
    let ie = hsTransferIn(s, t, m.flights[k], nh)
    doAssert ie == heOk, "room was checked"
    got[k] = nh
  nGot = int(m.nFlights)
  for k in 0 ..< int(m.nForeign):
    var hv: uint32
    let ok = gDeliver(m.foreign[k].kind, m.foreign[k].id, t, hv)
    doAssert ok, "delivery was checked"
    gotF[k] = (kind: m.foreign[k].kind, h: hv)
  nGotF = int(m.nForeign)
  c.ends[i].head = (c.ends[i].head + 1) mod ChQueueDepth
  dec c.ends[i].count
  crOk

proc chRead*(s: var HandleSpace; c: var ChannelStore; t: TaskId; h: Handle;
             buf: var openArray[byte]; n: var int; badge: var uint64;
             got: var array[ChMaxFlights, Handle]; nGot: var int): ChResult =
  ## chReadEx for a caller that cannot take foreign flights: such a message is left queued and
  ## reported as crHasHandles (read it with chReadEx).
  n = 0; nGot = 0
  var i: int
  var wb: uint64
  var self: ObjId
  let r = endOf(s, t, h, rtRead, i, wb, self)
  if r != crOk: return r
  if c.ends[i].count > 0 and c.ends[i].q[c.ends[i].head].nForeign > 0: return crHasHandles
  var gotF: array[ChMaxFlights, ForeignGot]
  var nGotF: int
  chReadEx(s, c, t, h, buf, n, badge, got, nGot, gotF, nGotF)

# ── batches: many messages, one call ─────────────────────────────────────────
# A stream (frames, events, audio) crosses as a BATCH: records packed back to back, each
# `u16 length (little endian)` then that many bytes, so one kernel call moves a whole burst and one
# wake tells the receiver. Batches carry bytes only; a message with handles goes alone (chWrite).
# The channel is the session ring: there is no second queue type.

proc recLen(b: openArray[byte]; at: int): int {.inline.} = int(b[at]) or (int(b[at + 1]) shl 8)

proc chWriteBatch*(s: var HandleSpace; c: var ChannelStore; t: TaskId; h: Handle;
                   buf: openArray[byte]; count: int; written: var int): ChResult =
  ## Queue up to `count` records from buf. The whole buffer is validated first (a bad record queues
  ## nothing). If the queue fills part way, the records that fit are queued and `written` says how
  ## many; crFull only if none fit. One ready signal for the batch.
  written = 0
  var i: int
  var badge: uint64
  var self: ObjId
  let r = endOf(s, t, h, rtWrite, i, badge, self)
  if r != crOk: return r
  if count < 1 or count > ChQueueDepth: return crTooBig
  var pos = 0
  var starts: array[ChQueueDepth, int]
  for k in 0 ..< count:                                  # validate everything before queuing anything
    if pos + 2 > buf.len: return crBadHandle
    let n = recLen(buf, pos)
    if n > ChMsgBytes or pos + 2 + n > buf.len: return crTooBig
    starts[k] = pos
    pos += 2 + n
  let p = int(c.ends[i].peer)
  if c.ends[p].closed: return crPeerClosed
  let room = ChQueueDepth - c.ends[p].count
  if room <= 0: return crFull
  let take = min(room, count)
  for k in 0 ..< take:
    let n = recLen(buf, starts[k])
    let slot = (c.ends[p].head + c.ends[p].count) mod ChQueueDepth
    let m = addr c.ends[p].q[slot]
    m.len = uint16(n); m.nFlights = 0; m.nForeign = 0; m.sender = int16(t); m.badge = badge
    for b in 0 ..< n: m.data[b] = buf[starts[k] + 2 + b]
    inc c.ends[p].count
  written = take
  if gReadyHook != nil: gReadyHook(p)
  crOk

proc chReadBatch*(s: var HandleSpace; c: var ChannelStore; t: TaskId; h: Handle;
                  buf: var openArray[byte]; maxMsgs: int; used: var int; nMsgs: var int;
                  badge: var uint64): ChResult =
  ## Take consecutive queued messages that carry no handles, packed as records, while they fit in
  ## buf and nMsgs < maxMsgs. A message with handles ends the batch (read it with chRead). If the very
  ## first message has handles: crHasHandles; if it alone does not fit buf: crTooBig (used = needed).
  used = 0; nMsgs = 0
  var i: int
  var wb: uint64
  var self: ObjId
  let r = endOf(s, t, h, rtRead, i, wb, self)
  if r != crOk: return r
  if c.ends[i].count == 0:
    return (if c.ends[int(c.ends[i].peer)].closed: crPeerClosed else: crEmpty)
  while nMsgs < maxMsgs and c.ends[i].count > 0:
    let m = addr c.ends[i].q[c.ends[i].head]
    if m.nFlights > 0 or m.nForeign > 0:
      if nMsgs == 0: return crHasHandles
      break
    let need = 2 + int(m.len)
    if used + need > buf.len:
      if nMsgs == 0:
        used = need
        return crTooBig
      break
    buf[used] = byte(m.len and 0xFF); buf[used + 1] = byte(m.len shr 8)
    for b in 0 ..< int(m.len): buf[used + 2 + b] = m.data[b]
    used += need
    badge = m.badge
    inc nMsgs
    c.ends[i].head = (c.ends[i].head + 1) mod ChQueueDepth
    dec c.ends[i].count
  crOk

proc chReadable*(s: HandleSpace; c: ChannelStore; t: TaskId; h: Handle): bool =
  ## A message is waiting. A closed peer is another question (chPeerClosed), with another answer: what it sent before it
  ## closed can still be read.
  var i: int
  var b: uint64
  var o: ObjId
  if endOf(s, t, h, rtNone, i, b, o) != crOk: return false
  c.ends[i].count > 0

proc chPeerClosed*(s: HandleSpace; c: ChannelStore; t: TaskId; h: Handle): bool =
  var i: int
  var b: uint64
  var o: ObjId
  if endOf(s, t, h, rtNone, i, b, o) != crOk: return false
  c.ends[int(c.ends[i].peer)].closed

proc chQueued*(s: HandleSpace; c: ChannelStore; t: TaskId; h: Handle): int =
  var i: int
  var b: uint64
  var o: ObjId
  if endOf(s, t, h, rtNone, i, b, o) != crOk: return -1
  c.ends[i].count

proc chLiveChannels*(c: ChannelStore): int =
  for p in 0 ..< ChMaxChans:
    if c.ends[2 * p].live: inc result

proc chClose*(s: var HandleSpace; c: var ChannelStore; t: TaskId; h: Handle): ChResult =
  var d: Destroyed
  let e = hsClose(s, t, h, d)
  if e != heOk: return fromHs(e)
  note(d)
  settle(s, c)
  crOk

proc chDropFlight*(s: var HandleSpace; c: var ChannelStore; f: Flight) =
  ## A handle that left one table and could not enter another: release it and what that frees.
  var d: Destroyed
  hsDropFlight(s, f, d)
  note(d)
  settle(s, c)

proc keeperOf(s: HandleSpace; c: ChannelStore; pair: int): TaskId =
  ## A task that keeps this channel alive: it holds an end, or it sent one in a message nobody has read. -1: none.
  for e in [2 * pair, 2 * pair + 1]:
    result = hsHolderOf(s, okChannelEnd, int32(e))
    if result >= 0: return
  for i in 0 ..< ChMaxChans * 2:
    if not c.ends[i].live: continue
    for k in 0 ..< c.ends[i].count:
      let m = addr c.ends[i].q[(c.ends[i].head + k) mod ChQueueDepth]
      for f in 0 ..< int(m.nFlights):
        if hsObjKind(s, m.flights[f].obj) == okChannelEnd and int(hsObjPayload(s, m.flights[f].obj)) div 2 == pair:
          return int(m.sender)
  result = -1

proc chCloseAll*(s: var HandleSpace; c: var ChannelStore; t: TaskId) =
  ## The task died: close all its handles, release the handles riding in messages it sent and that
  ## nobody has read (their bytes stay), release what that frees, cascade.
  hsCloseAll(s, t, proc(kind: ObjKind; payload: int32) {.nimcall.} =
    note(Destroyed(happened: true, kind: kind, payload: payload)))
  for i in 0 ..< ChMaxChans * 2:
    if not c.ends[i].live or c.ends[i].closed: continue
    for k in 0 ..< c.ends[i].count:
      let m = addr c.ends[i].q[(c.ends[i].head + k) mod ChQueueDepth]
      if int(m.sender) == t and m.nFlights > 0:
        for f in 0 ..< int(m.nFlights):
          var d: Destroyed
          hsDropFlight(s, m.flights[f], d)
          note(d)
        m.nFlights = 0                              # foreign flights (buffers) stay: no cycles through them
  settle(s, c)
  for p in 0 ..< ChMaxChans:
    if c.ends[2 * p].live and int(c.ends[2 * p].owner) == t:
      let keeper = int16(keeperOf(s, c, p))
      c.ends[2 * p].owner = keeper
      c.ends[2 * p + 1].owner = keeper
