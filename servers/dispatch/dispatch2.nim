# SPDX-License-Identifier: GPL-2.0
## Dispatcher Stage 2 (K2): who may talk to which service, request/reply matching, QoS limits, sessions.
##
## A PURE state machine: bytes in (`onMessage`), bytes out (`outPeek`/`outPop`), no kernel, no channel,
## no clock of its own. The kernel glue (K2b) owns the channel ends and maps each one to a `Peer`;
## everything the dispatcher believes about WHO sent a message comes from that mapping (the kernel stamps
## the badge of the handle a message was written through), never from the message. The Stage 1 wire
## message carried a caller-supplied `pid`; that field is gone.
##
## Messages are MsgPack arrays (servers/dispatch/mp_strict.nim), first element = tag:
##   client -> dispatcher   Call  [1, corr, service, op, qos, body]     Open [2, corr, service, qos]
##   dispatcher -> client   Reply [3, corr, status, svcStatus, body]    Opened [4, corr, status, session, class]
##   dispatcher -> server   Request [5, dcorr, client, op, class, body] SessionOpen [6, session, client, class]
##                          (client: the launcher's number for the program, never used twice)
##                          SessionRevoked [9, session]
##   server -> dispatcher   Answer [7, dcorr, svcStatus, body]          SessionClosed [8, session]
## `status` is the dispatcher's outcome (`Status`); `svcStatus` is the server's own number, passed through.
##
## What it guarantees (each is a test, and `checkInvariants` states them in words):
##  * a client reaches only the services in its `allowed` set;
##  * a client can never be more urgent than its `ceiling` class, whatever it asks for;
##  * a client holds at most PerClientMax requests and MaxSessionsPerClient sessions: one flooding or dying
##    client cannot starve the others or exhaust the tables;
##  * a service has at most ServerWindow requests in flight, and each service has its own queue, so a stuck
##    server blocks only its own clients;
##  * an answer is accepted only from the server the request was sent to, once, while the request is alive;
##    a late, repeated or forged answer is dropped and counted;
##  * a session ends at the server when its client loses the service (`revoke`) or lets go of the dispatcher. The message
##    that says so is repeated until the server's queue takes it;
##  * a session number is never used twice (until a 24-bit counter wraps), so a late message about an old session cannot
##    touch a new one;
##  * every accepted request gets exactly one reply: the answer, or a loud failure (timeout, server gone).
## Static arrays only; the sizes are tunables, not structure.

import priority_queue, qos_policy, mp_strict, dispatch_reg, dispatch_wire
export RequestClass, ServiceKind, Status, MaxBody, MsgBytes

const
  MaxClients*          = 16
  MaxSlots*            = 128     ## requests alive at once (queued or in flight)
  PerClientMax*        = 16      ## requests one client may have alive
  MaxSessions*         = 32
  MaxSessionsPerClient* = 4
  ServerWindow*        = 8       ## requests in flight to one service
  MaxOut*              = 192
  AgingInterval*       = 50'u64  ## ticks between aging passes
  ## Ticks (100 Hz) a request may stay alive per class before the client is told stTimeout.
  TimeoutTicks*: array[RequestClass, uint64] = [50'u64, 100, 500, 3000]

type
  ClientId* = distinct uint8      ## the badge the kernel stamps on this client's messages
  SessionId* = distinct uint32    ## counter shl 8 or place in the table: see sessionIndex

  PeerKind* = enum peClient, peServer
  Peer* = object
    case kind*: PeerKind
    of peClient: client*: ClientId
    of peServer: service*: ServiceKind

  Carry* = enum
    ## A handle the glue attaches to this outgoing message (the glue made the channel pair).
    carryNone, carryClientEnd, carryServerEnd

  Out* = object
    dest*: Peer
    carry*: Carry
    kind*: Tag
    session*: SessionId           ## the session it is about (Opened, SessionOpen, SessionRevoked), else 0
    len*: int
    data*: array[MsgBytes, byte]

  SlotState = enum ssFree, ssQueued, ssInFlight

  Slot = object
    state: SlotState
    gen: uint32                   ## bumped each time the slot is issued: a stale dcorr cannot match
    client: ClientId
    ccorr: uint32
    service: ServiceKind
    op: uint32
    class: RequestClass
    expires: uint64
    bodyLen: int
    body: array[MaxBody, byte]

  ClientState = object
    live: bool
    allowed: set[ServiceKind]
    ceiling: RequestClass         ## the most urgent class this client may use
    alive: int                    ## slots queued or in flight
    sessions: int                 ## sessions pending or open
    who: uint32                   ## the launcher's number for the program (0 = none): what a revoke names, and what servers are told

  SessionPhase = enum
    spFree
    spPending                     ## waiting for the glue to make the channel pair (brokerDone)
    spOpen
    spEnding                      ## over for the client; the server must still be told
    spTelling                     ## the message to the server is in the outbox

  SessionState = object
    phase: SessionPhase
    gen: uint32                   ## counts the uses of this place; part of the session's number
    client: ClientId              ## means something only while pending or open: afterwards the client may be gone
    service: ServiceKind
    class: RequestClass
    ccorr: uint32

  Stats* = object
    accepted*, replied*, dropped*, forged*, late*, clamped*, noRoom*, timeouts*: int

  Dispatcher* = object
    clients: array[MaxClients, ClientState]
    serverUp: array[ServiceKind, bool]
    slots: array[MaxSlots, Slot]
    queues: array[ServiceKind, PriorityQueue]
    inFlight: array[ServiceKind, int]
    sessions: array[MaxSessions, SessionState]
    outbox: array[MaxOut, Out]
    outHead, outCount: int
    lastAge: uint64
    stats*: Stats

proc `==`*(a, b: ClientId): bool {.borrow.}
proc `==`*(a, b: SessionId): bool {.borrow.}
proc sessionIndex*(s: SessionId): int = int(uint32(s) and 0xff)
  ## The session's place in a table of MaxSessions.

proc `==`*(a, b: Peer): bool =
  if a.kind != b.kind: return false
  case a.kind
  of peClient: a.client == b.client
  of peServer: a.service == b.service

proc clientPeer*(c: ClientId): Peer = Peer(kind: peClient, client: c)
proc serverPeer*(s: ServiceKind): Peer = Peer(kind: peServer, service: s)

static:
  doAssert MsgBytes >= MaxBody + 40, "a full request must fit one channel message"
  doAssert MaxSlots <= MaxQueueSize, "a queue must be able to hold every slot"
  doAssert MaxSlots <= 256, "slot index rides in 8 bits of dcorr"
  doAssert MaxSessions <= 256, "the place of a session rides in 8 bits of its number"

# ── setup ────────────────────────────────────────────────────────────────────

proc dInit*(d: var Dispatcher) =
  d = Dispatcher()
  for s in ServiceKind: pqInit(d.queues[s])

proc addClient*(d: var Dispatcher; allowed: set[ServiceKind]; ceiling: RequestClass; id: var ClientId;
                who = 0'u32): bool =
  ## Register a client; its id is the badge the glue must put on the client's channel end.
  for i in 0 ..< MaxClients:
    if not d.clients[i].live:
      d.clients[i] = ClientState(live: true, allowed: allowed, ceiling: ceiling, who: who)
      id = ClientId(i)
      return true
  false

proc addServer*(d: var Dispatcher; s: ServiceKind): bool =
  ## One server per service. False if one is already registered.
  if d.serverUp[s]: return false
  d.serverUp[s] = true
  true

# ── output ───────────────────────────────────────────────────────────────────

proc outRoom(d: Dispatcher): bool = d.outCount < MaxOut

proc outPush(d: var Dispatcher; kind: Tag; dest: Peer; carry: Carry; session: SessionId;
             w: Writer; buf: array[MsgBytes, byte]): bool =
  if not w.ok or not d.outRoom:
    inc d.stats.noRoom
    return false
  let i = (d.outHead + d.outCount) mod MaxOut
  d.outbox[i].kind = kind
  d.outbox[i].dest = dest
  d.outbox[i].carry = carry
  d.outbox[i].session = session
  d.outbox[i].len = w.len
  d.outbox[i].data = buf
  inc d.outCount
  true

proc outPeek*(d: var Dispatcher): ptr Out =
  ## The oldest message waiting to be sent, or nil. Pop it only after the send succeeded.
  if d.outCount == 0: return nil
  addr d.outbox[d.outHead]

proc releaseSession(d: var Dispatcher; i: int) =
  ## The place is free for another session.
  case d.sessions[i].phase
  of spPending, spOpen: dec d.clients[int(uint8(d.sessions[i].client))].sessions
  of spEnding, spTelling: discard                 # no longer counted for the client
  of spFree: doAssert false, "releaseSession: the session is already free"
  d.sessions[i].phase = spFree

proc sidOf(d: Dispatcher; i: int): SessionId = SessionId((d.sessions[i].gen shl 8) or uint32(i))

proc findSession(d: Dispatcher; s: SessionId): int =
  ## Its place, or -1 if there is no such session (any more).
  let i = sessionIndex(s)
  if i < MaxSessions and d.sessions[i].phase != spFree and d.sidOf(i) == s: i else: -1

proc outDrop(d: var Dispatcher) =
  d.outHead = (d.outHead + 1) mod MaxOut
  dec d.outCount

proc outPop*(d: var Dispatcher) =
  ## The oldest message was sent.
  if d.outCount == 0: return
  if d.outbox[d.outHead].kind == tgSessionRevoked:
    let i = d.findSession(d.outbox[d.outHead].session)
    if i >= 0: d.releaseSession(i)
  d.outDrop()

proc outLost*(d: var Dispatcher) =
  ## The oldest message could not be sent: its receiver does not read, or is gone. What must not be forgotten is put right.
  if d.outCount == 0: return
  let i = d.findSession(d.outbox[d.outHead].session)
  case d.outbox[d.outHead].kind
  of tgSessionRevoked:
    if i >= 0: d.sessions[i].phase = spEnding     # said again at the next tick
  of tgSessionOpen:
    if i >= 0: d.releaseSession(i)                # the server never heard of it; the glue closes the server's end
  of tgReply, tgOpened, tgRequest: discard        # a client that does not read; a request ends by its timeout
  of tgNone, tgCall, tgOpen, tgAnswer, tgSessionClosed: doAssert false, "outLost: the dispatcher never sends this"
  d.outDrop()

proc outPending*(d: Dispatcher): int = d.outCount

# Encoders. Each returns false if the output queue had no room (counted in stats.noRoom).

proc sendReply(d: var Dispatcher; c: ClientId; ccorr: uint32; st: Status; svc: uint32;
               body: openArray[byte]): bool =
  var buf: array[MsgBytes, byte]
  var w = initWriter(buf)
  w.arrayHeader(5)
  w.putUint(uint64(tgReply)); w.putUint(ccorr); w.putUint(uint64(ord(st))); w.putUint(svc)
  w.putBin(body)
  result = d.outPush(tgReply, clientPeer(c), carryNone, SessionId(0), w, buf)
  if result: inc d.stats.replied

proc sendOpened(d: var Dispatcher; c: ClientId; ccorr: uint32; st: Status; sess: SessionId;
                class: RequestClass; carry: Carry): bool =
  var buf: array[MsgBytes, byte]
  var w = initWriter(buf)
  w.arrayHeader(5)
  w.putUint(uint64(tgOpened)); w.putUint(ccorr); w.putUint(uint64(ord(st)))
  w.putUint(uint64(uint32(sess))); w.putUint(uint64(ord(class)))
  result = d.outPush(tgOpened, clientPeer(c), carry, sess, w, buf)
  if result: inc d.stats.replied

proc sendRequest(d: var Dispatcher; s: ServiceKind; dcorr: uint32; c: ClientId; op: uint32;
                 class: RequestClass; body: openArray[byte]): bool =
  var buf: array[MsgBytes, byte]
  var w = initWriter(buf)
  w.arrayHeader(6)
  w.putUint(uint64(tgRequest)); w.putUint(dcorr); w.putUint(d.clients[int(uint8(c))].who); w.putUint(op)
  w.putUint(uint64(ord(class)))
  w.putBin(body)
  d.outPush(tgRequest, serverPeer(s), carryNone, SessionId(0), w, buf)

proc sendSessionOpen(d: var Dispatcher; s: ServiceKind; sess: SessionId; c: ClientId;
                     class: RequestClass): bool =
  var buf: array[MsgBytes, byte]
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(uint64(tgSessionOpen)); w.putUint(uint64(uint32(sess))); w.putUint(d.clients[int(uint8(c))].who)
  w.putUint(uint64(ord(class)))
  d.outPush(tgSessionOpen, serverPeer(s), carryServerEnd, sess, w, buf)

proc tellEndings(d: var Dispatcher) =
  ## Tell the servers about sessions that are over, as far as there is room.
  for i in 0 ..< MaxSessions:
    if d.sessions[i].phase != spEnding or not d.outRoom: continue
    var buf: array[MsgBytes, byte]
    var w = initWriter(buf)
    w.arrayHeader(2)
    w.putUint(uint64(tgSessionRevoked)); w.putUint(uint64(uint32(d.sidOf(i))))
    if d.outPush(tgSessionRevoked, serverPeer(d.sessions[i].service), carryNone, d.sidOf(i), w, buf):
      d.sessions[i].phase = spTelling

# ── slots ────────────────────────────────────────────────────────────────────

proc dcorrOf(slot: int; gen: uint32): uint32 = (gen shl 8) or uint32(slot)

proc freeSlot(d: var Dispatcher; i: int) =
  let c = int(uint8(d.slots[i].client))
  if d.clients[c].alive > 0: dec d.clients[c].alive
  d.slots[i].state = ssFree

proc effectiveClass(d: Dispatcher; c: ClientId; op: uint32; hint: RequestClass; hinted: bool;
                    clamped: var bool): RequestClass =
  ## What the client asked for (or the operation's default), but never more urgent than its ceiling.
  let wanted = if hinted: hint else: classifyRequest(op, false)
  let ceil = d.clients[int(uint8(c))].ceiling
  if int(wanted) < int(ceil):
    clamped = true
    ceil
  else: wanted

# ── draining: queued -> in flight ────────────────────────────────────────────

proc drain(d: var Dispatcher) =
  ## Tell servers which sessions are over; then, for each service, forward the most urgent queued request while the
  ## window has room.
  d.tellEndings()
  for s in ServiceKind:
    while d.queues[s].count > 0 and d.inFlight[s] < ServerWindow and d.serverUp[s] and d.outRoom:
      var req: DispatchRequest
      discard pqPop(d.queues[s], req)       # count > 0 just checked
      let i = req.payloadSlot
      doAssert d.slots[i].state == ssQueued, "dispatcher: queue entry for a slot that is not queued"
      let dcorr = dcorrOf(i, d.slots[i].gen)
      if d.sendRequest(s, dcorr, d.slots[i].client, d.slots[i].op, req.class,
                       d.slots[i].body.toOpenArray(0, d.slots[i].bodyLen - 1)):
        d.slots[i].state = ssInFlight
        inc d.inFlight[s]
      else:
        # No room after all (checked above, so a bug): fail the request loudly, do not lose it.
        discard d.sendReply(d.slots[i].client, d.slots[i].ccorr, stBusy, 0, [])
        d.freeSlot(i)

proc failSlot(d: var Dispatcher; i: int; st: Status) =
  ## End one request with a loud failure to its client, wherever it is.
  let s = d.slots[i].service
  case d.slots[i].state
  of ssQueued: discard pqRemoveSlot(d.queues[s], i)
  of ssInFlight: dec d.inFlight[s]
  of ssFree: doAssert false, "failSlot: slot is free"
  discard d.sendReply(d.slots[i].client, d.slots[i].ccorr, st, 0, [])
  d.freeSlot(i)

# ── inbound ──────────────────────────────────────────────────────────────────

proc drop(d: var Dispatcher) = inc d.stats.dropped

proc clientCorrInUse(d: Dispatcher; c: ClientId; ccorr: uint32): bool =
  for i in 0 ..< MaxSlots:
    if d.slots[i].state != ssFree and d.slots[i].client == c and d.slots[i].ccorr == ccorr: return true
  for i in 0 ..< MaxSessions:
    if d.sessions[i].phase == spPending and d.sessions[i].client == c and
       d.sessions[i].ccorr == ccorr: return true

proc onCall(d: var Dispatcher; c: ClientId; r: var Reader; data: openArray[byte]; now: uint64) =
  let ccorr = uint32(r.uintv(0xffff_ffff'u64))
  let svc = r.uintv(uint64(ord(high(ServiceKind))))
  let op = uint32(r.uintv(0xffff_ffff'u64))
  let qos = r.uintv(uint64(ord(high(RequestClass))))
  var bs, bl: int
  r.binv(MaxBody, bs, bl)
  if not r.finished:
    d.drop()
    # The correlation id may be garbage, so there is nobody to answer: a malformed message is dropped.
    return
  let service = ServiceKind(svc)
  let ci = int(uint8(c))
  if service notin d.clients[ci].allowed:
    discard d.sendReply(c, ccorr, stDenied, 0, [])
    return
  if not d.serverUp[service]:
    discard d.sendReply(c, ccorr, stUnavailable, 0, [])
    return
  if d.clients[ci].alive >= PerClientMax:
    discard d.sendReply(c, ccorr, stTooMany, 0, [])
    return
  if d.clientCorrInUse(c, ccorr):
    discard d.sendReply(c, ccorr, stBadMessage, 0, [])
    return
  var slot = -1
  for i in 0 ..< MaxSlots:
    if d.slots[i].state == ssFree:
      slot = i
      break
  if slot < 0 or not d.outRoom:
    discard d.sendReply(c, ccorr, stBusy, 0, [])
    return
  var clamped = false
  let class = d.effectiveClass(c, op, RequestClass(qos), true, clamped)
  if clamped: inc d.stats.clamped
  d.slots[slot].state = ssQueued
  inc d.slots[slot].gen
  if d.slots[slot].gen > 0x00ff_ffff'u32: d.slots[slot].gen = 1
  d.slots[slot].client = c
  d.slots[slot].ccorr = ccorr
  d.slots[slot].service = service
  d.slots[slot].op = op
  d.slots[slot].class = class
  d.slots[slot].expires = now + TimeoutTicks[class]
  d.slots[slot].bodyLen = bl
  for k in 0 ..< bl: d.slots[slot].body[k] = data[bs + k]
  var req = DispatchRequest(op: op, callerPid: uint32(uint8(c)), class: class,
                            deadline: assignDeadline(class, now), payloadSlot: slot)
  let pushed = pqPush(d.queues[service], req, now)
  doAssert pushed, "dispatcher: queue full although a slot was free (MaxSlots <= MaxQueueSize)"
  inc d.clients[ci].alive
  inc d.stats.accepted

proc onOpen(d: var Dispatcher; c: ClientId; r: var Reader; now: uint64) =
  let ccorr = uint32(r.uintv(0xffff_ffff'u64))
  let svc = r.uintv(uint64(ord(high(ServiceKind))))
  let qos = r.uintv(uint64(ord(high(RequestClass))))
  if not r.finished:
    d.drop()
    return
  let service = ServiceKind(svc)
  let ci = int(uint8(c))
  if service notin d.clients[ci].allowed:
    discard d.sendOpened(c, ccorr, stDenied, SessionId(0), rcBackground, carryNone)
    return
  if not d.serverUp[service]:
    discard d.sendOpened(c, ccorr, stUnavailable, SessionId(0), rcBackground, carryNone)
    return
  if d.clients[ci].sessions >= MaxSessionsPerClient:
    discard d.sendOpened(c, ccorr, stTooMany, SessionId(0), rcBackground, carryNone)
    return
  if d.clientCorrInUse(c, ccorr):
    discard d.sendOpened(c, ccorr, stBadMessage, SessionId(0), rcBackground, carryNone)
    return
  var idx = -1
  for i in 0 ..< MaxSessions:
    if d.sessions[i].phase == spFree:
      idx = i
      break
  if idx < 0 or not d.outRoom:
    discard d.sendOpened(c, ccorr, stBusy, SessionId(0), rcBackground, carryNone)
    return
  var clamped = false
  let class = d.effectiveClass(c, 0, RequestClass(qos), true, clamped)
  if clamped: inc d.stats.clamped
  let gen = if d.sessions[idx].gen >= 0x00ff_ffff'u32: 1'u32 else: d.sessions[idx].gen + 1
  d.sessions[idx] = SessionState(phase: spPending, gen: gen, client: c, service: service, class: class, ccorr: ccorr)
  inc d.clients[ci].sessions
  # The glue now makes the channel pair and calls brokerDone; nothing is sent before that.

proc onAnswer(d: var Dispatcher; s: ServiceKind; r: var Reader; data: openArray[byte]) =
  let dcorr = uint32(r.uintv(0xffff_ffff'u64))
  let svcStatus = uint32(r.uintv(0xffff_ffff'u64))
  var bs, bl: int
  r.binv(MaxBody, bs, bl)
  if not r.finished:
    d.drop()
    return
  let i = int(dcorr and 0xff)
  if i >= MaxSlots or d.slots[i].state != ssInFlight or dcorrOf(i, d.slots[i].gen) != dcorr:
    inc d.stats.late              # timed out, answered twice, or never issued
    return
  if d.slots[i].service != s:
    inc d.stats.forged            # a different server answering someone else's request
    return
  if not d.outRoom:
    inc d.stats.noRoom            # keep the request in flight; it will time out loudly if room never comes
    return
  discard d.sendReply(d.slots[i].client, d.slots[i].ccorr, stOk, svcStatus,
                      data.toOpenArray(bs, bs + bl - 1))
  dec d.inFlight[s]
  d.freeSlot(i)

proc onSessionClosed(d: var Dispatcher; s: ServiceKind; r: var Reader) =
  let i = d.findSession(SessionId(r.uintv(0xffff_ffff'u64)))
  if not r.finished:
    d.drop()
    return
  if i < 0 or d.sessions[i].service != s or d.sessions[i].phase == spPending:
    inc d.stats.forged            # or late: a session that was revoked at the same moment
    return
  d.releaseSession(i)

proc onMessage*(d: var Dispatcher; peer: Peer; data: openArray[byte]; now: uint64) =
  ## One message from a peer the glue identified. Never raises: a malformed message, or a tag that
  ## peer may not send, is dropped and counted. Ends by forwarding whatever the windows now allow.
  var r = initReader(data)
  let count = r.arrayAny()
  let tag = r.uintv(8)
  if not r.ok:
    d.drop()
    return
  case peer.kind
  of peClient:
    if tag == uint64(ord(tgCall)) and count == 6: d.onCall(peer.client, r, data, now)
    elif tag == uint64(ord(tgOpen)) and count == 4: d.onOpen(peer.client, r, now)
    else: d.drop()
  of peServer:
    if tag == uint64(ord(tgAnswer)) and count == 4: d.onAnswer(peer.service, r, data)
    elif tag == uint64(ord(tgSessionClosed)) and count == 2: d.onSessionClosed(peer.service, r)
    else: d.drop()
  d.drain()

proc brokerDone*(d: var Dispatcher; session: SessionId; ok: bool) =
  ## The glue answers an Open: it made the channel pair (ok) or could not (not ok).
  let i = d.findSession(session)
  doAssert i >= 0 and d.sessions[i].phase == spPending, "brokerDone: not a pending session"
  let c = d.sessions[i].client
  let s = d.sessions[i].service
  if not ok or not d.serverUp[s] or d.outCount + 2 > MaxOut:
    discard d.sendOpened(c, d.sessions[i].ccorr, stUnavailable, SessionId(0), rcBackground, carryNone)
    d.releaseSession(i)
    return
  d.sessions[i].phase = spOpen
  # Room for both was checked above, so neither push can fail half-way.
  discard d.sendOpened(c, d.sessions[i].ccorr, stOk, session, d.sessions[i].class, carryClientEnd)
  discard d.sendSessionOpen(s, session, c, d.sessions[i].class)
  d.drain()

proc sessionLive*(d: Dispatcher; session: SessionId): bool =
  d.findSession(session) >= 0

proc pendingSession*(d: Dispatcher; session: SessionId): bool =
  ## True while the glue still owes brokerDone for this session.
  let i = d.findSession(session)
  i >= 0 and d.sessions[i].phase == spPending

proc nextPending*(d: Dispatcher; session: var SessionId; client: var ClientId): bool =
  ## The glue calls this after onMessage: a session waiting for its channel pair, if any.
  for i in 0 ..< MaxSessions:
    if d.sessions[i].phase == spPending:
      session = d.sidOf(i)
      client = d.sessions[i].client
      return true

# ── time ─────────────────────────────────────────────────────────────────────

proc tick*(d: var Dispatcher; now: uint64) =
  ## Call once per quantum with a non-decreasing time: ages queued requests, times out old ones.
  if now - d.lastAge >= AgingInterval:
    for s in ServiceKind: applyAging(d.queues[s], now)
    d.lastAge = now
  for i in 0 ..< MaxSlots:
    if d.slots[i].state != ssFree and now >= d.slots[i].expires:
      inc d.stats.timeouts
      d.failSlot(i, stTimeout)
  d.drain()

# ── departures ───────────────────────────────────────────────────────────────

proc purgeOut(d: var Dispatcher; dest: Peer) =
  ## Remove every unsent message for a peer that is gone, so its id or service cannot be reused by
  ## someone who would then receive them.
  var kept = 0
  for k in 0 ..< d.outCount:
    let src = (d.outHead + k) mod MaxOut
    let o = addr d.outbox[src]
    let same = o.dest.kind == dest.kind and
      (if dest.kind == peClient: o.dest.client == dest.client else: o.dest.service == dest.service)
    if not same:
      if kept != k: d.outbox[(d.outHead + kept) mod MaxOut] = d.outbox[src]
      inc kept
  d.outCount = kept

proc endSessions(d: var Dispatcher; c: ClientId; services: set[ServiceKind]) =
  ## The client's sessions with these services are over; the servers are told.
  for i in 0 ..< MaxSessions:
    if d.sessions[i].phase notin {spPending, spOpen} or d.sessions[i].client != c or
       d.sessions[i].service notin services: continue
    if d.sessions[i].phase == spPending: d.releaseSession(i)        # the server never heard of it
    else:
      dec d.clients[int(uint8(c))].sessions
      d.sessions[i].phase = spEnding

proc revoke*(d: var Dispatcher; who: uint32; s: ServiceKind) =
  ## The program the launcher calls `who` loses service s, now and while it runs. Unknown or gone: nothing to do.
  if who == 0: return
  for ci in 0 ..< MaxClients:
    if not d.clients[ci].live or d.clients[ci].who != who: continue
    let c = ClientId(ci)
    d.clients[ci].allowed.excl s
    for i in 0 ..< MaxSlots:
      if d.slots[i].state != ssFree and d.slots[i].client == c and d.slots[i].service == s: d.failSlot(i, stDenied)
    for i in 0 ..< MaxSessions:
      if d.sessions[i].phase == spPending and d.sessions[i].client == c and d.sessions[i].service == s:
        discard d.sendOpened(c, d.sessions[i].ccorr, stDenied, SessionId(0), rcBackground, carryNone)
    d.endSessions(c, {s})
  d.drain()

proc removeClient*(d: var Dispatcher; c: ClientId) =
  ## The client died or closed its channel: drop its requests (no reply: nobody is listening) and everything addressed to
  ## it. Its sessions end at the server too: a program must not keep one by letting go of the dispatcher.
  let ci = int(uint8(c))
  for i in 0 ..< MaxSlots:
    if d.slots[i].state != ssFree and d.slots[i].client == c:
      case d.slots[i].state
      of ssQueued: discard pqRemoveSlot(d.queues[d.slots[i].service], i)
      of ssInFlight: dec d.inFlight[d.slots[i].service]
      of ssFree: discard
      d.freeSlot(i)
  d.endSessions(c, {low(ServiceKind) .. high(ServiceKind)})
  d.purgeOut(clientPeer(c))
  d.clients[ci] = ClientState()
  d.drain()                       # window places it held are free for others now

proc removeServer*(d: var Dispatcher; s: ServiceKind) =
  ## The server died: every request for it fails loudly, its sessions end, pending Opens fail when the
  ## glue reports them.
  d.serverUp[s] = false
  d.purgeOut(serverPeer(s))
  for i in 0 ..< MaxSlots:
    if d.slots[i].state != ssFree and d.slots[i].service == s: d.failSlot(i, stUnavailable)
  for i in 0 ..< MaxSessions:
    if d.sessions[i].phase in {spOpen, spEnding, spTelling} and d.sessions[i].service == s:
      d.releaseSession(i)
  d.drain()

# ── invariants ───────────────────────────────────────────────────────────────

proc checkInvariants*(d: Dispatcher) =
  ## Says in words which rule broke. Property tests call it after every step.
  var queued: array[ServiceKind, int]
  var flying: array[ServiceKind, int]
  var alive: array[MaxClients, int]
  var sess: array[MaxClients, int]
  for i in 0 ..< MaxSlots:
    if d.slots[i].state == ssFree: continue
    let ci = int(uint8(d.slots[i].client))
    doAssert d.clients[ci].live, "a request is alive for a client that is gone"
    inc alive[ci]
    case d.slots[i].state
    of ssQueued:
      inc queued[d.slots[i].service]
      var found = 0
      for k in 0 ..< d.queues[d.slots[i].service].count:
        if d.queues[d.slots[i].service].heap[k].payloadSlot == i: inc found
      doAssert found == 1, "a queued request is not in its service's queue exactly once"
    of ssInFlight:
      inc flying[d.slots[i].service]
      doAssert d.serverUp[d.slots[i].service], "a request is in flight to a service with no server"
    of ssFree: discard
  for s in ServiceKind:
    doAssert d.queues[s].count == queued[s], "a queue holds entries that are not queued requests"
    doAssert d.inFlight[s] == flying[s], "the in-flight count does not match the requests in flight"
    doAssert d.inFlight[s] <= ServerWindow, "more requests in flight than the window allows"
  for i in 0 ..< MaxSessions:
    case d.sessions[i].phase
    of spFree: discard
    of spPending, spOpen:
      let ci = int(uint8(d.sessions[i].client))
      doAssert d.clients[ci].live, "a session is alive for a client that is gone"
      doAssert d.sessions[i].service in d.clients[ci].allowed, "a session is open to a service its client may not use"
      inc sess[ci]
    of spEnding, spTelling:
      doAssert d.serverUp[d.sessions[i].service], "a server that is gone must still be told that a session is over"
      var told = 0
      for k in 0 ..< d.outCount:
        let o = addr d.outbox[(d.outHead + k) mod MaxOut]
        if o.kind == tgSessionRevoked and o.session == d.sidOf(i): inc told
      doAssert told == ord(d.sessions[i].phase == spTelling), "an ended session and its message to the server do not match"
  for ci in 0 ..< MaxClients:
    if not d.clients[ci].live:
      doAssert alive[ci] == 0 and sess[ci] == 0, "a dead client still owns requests or sessions"
      continue
    doAssert d.clients[ci].alive == alive[ci], "a client's request count does not match its slots"
    doAssert d.clients[ci].alive <= PerClientMax, "a client holds more requests than its quota"
    doAssert d.clients[ci].sessions == sess[ci], "a client's session count does not match its sessions"
    doAssert d.clients[ci].sessions <= MaxSessionsPerClient, "a client holds more sessions than its quota"
  doAssert d.outCount in 0 .. MaxOut, "output queue out of range"
  for k in 0 ..< d.outCount:
    let o = d.outbox[(d.outHead + k) mod MaxOut]
    case o.dest.kind
    of peClient: doAssert d.clients[int(uint8(o.dest.client))].live, "a message is queued for a client that is gone"
    of peServer: doAssert d.serverUp[o.dest.service], "a message is queued for a server that is gone"
