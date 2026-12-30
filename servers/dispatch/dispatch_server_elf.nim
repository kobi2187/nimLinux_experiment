# SPDX-License-Identifier: GPL-2.0
## The dispatcher as a ring-3 program (K2b): Stage 2 state machine (dispatch2.nim) over handles.
##
## It is started with ONE handle, the registration channel (bootstrap handle). The launcher announces
## each client and server on it, carrying the dispatcher's end of a fresh channel pair
## (dispatch_reg.nim). From then on a peer IS the handle its messages arrive on: nothing in the bytes
## names it, and no name or topic is involved anywhere.
##
## Loop: wait on every handle (up to 32) -> read what is there -> feed the state machine -> make the
## channel pairs for sessions it asks for -> send what it wants sent. A peer whose handle reports "peer
## closed" is removed (its requests dropped, or failed loudly for a server).

import dispatch2, dispatch_reg
import nimix_common
import nimix_entry
import nimix_time

type
  PackedInfo {.packed.} = object
    n: int32
    nGot: uint32
    badge: uint64
    got: array[4, uint32]
    kind: array[4, uint32]
  SendEnt {.packed.} = object
    h, rights, kind: uint32
  SendList {.packed.} = object
    n: uint32
    ent: array[4, SendEnt]
  PairReq {.packed.} = object
    size, rights0, rights1, pad: uint32
    badge0, badge1: uint64
    h0, h1: uint32
  WaitItem {.packed.} = object
    h, ready: uint32

proc nimixChanPair(req: ptr PairReq): cint {.importc, cdecl.}
proc nimixChanWrite(h: uint32; data: pointer; len: cint; send: ptr SendList): cint {.importc, cdecl.}
proc nimixChanRead(h: uint32; buf: pointer; cap: cint; info: ptr PackedInfo): cint {.importc, cdecl.}
proc nimixChanStatus(h: uint32): cint {.importc, cdecl.}
proc nimixHandleClose(h: uint32): cint {.importc, cdecl.}
proc nimixWait(items: ptr WaitItem; n: cint; ticks: uint32): cint {.importc, cdecl.}

const
  RegHandle = 0x10001'u32
  RightsMove = 1'u32 or 2'u32 or 32'u32
  TickNs = 10_000_000'u64                     # 100 Hz

var
  d: Dispatcher
  clientH: array[MaxClients, uint32]          ## the handle each client's messages arrive on (0 = none)
  serverH: array[ServiceKind, uint32]
  sessCl, sessSv: array[MaxSessions, uint32]  ## channel ends made for a session, until they are sent
  dropped: int

proc say(s: string) = write(s)

proc closeH(h: uint32) =
  if h != 0: discard nimixHandleClose(h)

proc closeFlights(info: PackedInfo) =
  ## A peer attached handles it was not asked to: close them (they were given to us, not kept).
  for i in 0 ..< min(int(info.nGot), 4): closeH(info.got[i])

proc readRegistrations() =
  var buf: array[256, byte]
  var info: PackedInfo
  while (nimixChanStatus(RegHandle) and 1) != 0:
    if nimixChanRead(RegHandle, addr buf[0], buf.len.cint, addr info) != 0: break
    let n = int(info.n)
    let reg = decodeReg(buf.toOpenArray(0, min(n, buf.len) - 1))
    if info.nGot != (if reg.kind == rkRevoke: 0'u32 else: 1'u32):
      closeFlights(info)
      say "dispatcher: bad registration\n"
      continue
    let h = info.got[0]
    case reg.kind
    of rkClient:
      var id: ClientId
      if d.addClient(reg.allowed, RequestClass(int(reg.ceiling)), id, reg.who):
        clientH[int(uint8(id))] = h
        say "dispatcher: client registered\n"
      else:
        closeH(h)
        say "dispatcher: too many clients\n"
    of rkServer:
      if serverH[reg.service] == 0 and d.addServer(reg.service):
        serverH[reg.service] = h
        say "dispatcher: server registered\n"
      else:
        closeH(h)
        say "dispatcher: service already served\n"
    of rkRevoke:
      d.revoke(reg.who, reg.service)
      say "dispatcher: access revoked\n"
    of rkBad:
      closeFlights(info)
      say "dispatcher: bad registration\n"

proc readPeer(p: Peer; h: uint32; now: uint64) =
  ## Everything waiting on one peer's handle.
  var buf: array[256, byte]
  var info: PackedInfo
  var budget = 16                               # fairness: a flooding peer cannot hold the loop
  while budget > 0 and (nimixChanStatus(h) and 1) != 0:
    dec budget
    if nimixChanRead(h, addr buf[0], buf.len.cint, addr info) != 0: break
    closeFlights(info)
    let n = int(info.n)
    if n < 0 or n > buf.len: continue
    d.onMessage(p, buf.toOpenArray(0, n - 1), now)

proc peerGone(h: uint32): bool =
  (nimixChanStatus(h) and 2) != 0 and (nimixChanStatus(h) and 1) == 0

proc brokerSessions() =
  var sid: SessionId
  var who: ClientId
  while d.nextPending(sid, who):
    var q = PairReq(size: uint32(sizeof(PairReq)), rights0: 0, rights1: 0,   # 0 = channel default (transferable); narrowed as each end moves
                    
                    badge0: uint64(uint8(who)) + 1, badge1: 0)
    let ok = nimixChanPair(addr q) == 0
    if ok:
      sessCl[sessionIndex(sid)] = q.h0
      sessSv[sessionIndex(sid)] = q.h1
    d.brokerDone(sid, ok)
    if not ok or not d.sessionLive(sid):           # nothing was queued for the ends: do not leak them
      closeH(q.h0); closeH(q.h1)
      sessCl[sessionIndex(sid)] = 0; sessSv[sessionIndex(sid)] = 0

proc destHandle(p: Peer): uint32 =
  case p.kind
  of peClient: clientH[int(uint8(p.client))]
  of peServer: serverH[p.service]

proc flush() =
  while true:
    let o = d.outPeek()
    if o.isNil: break
    let h = destHandle(o.dest)
    var sl: SendList
    var carried = 0'u32
    case o.carry
    of carryNone: discard
    of carryClientEnd: carried = sessCl[sessionIndex(o.session)]
    of carryServerEnd: carried = sessSv[sessionIndex(o.session)]
    if carried != 0:
      sl.n = 1
      sl.ent[0] = SendEnt(h: carried, rights: RightsMove, kind: 0)
    let r = if h == 0: -1.cint
            else: nimixChanWrite(h, addr o.data[0], o.len.cint, if carried != 0: addr sl else: nil)
    if r != 0:
      inc dropped                                  # a peer that does not read, or is gone: never block the others
      closeH(carried)
    if carried != 0:                               # moved or closed: either way no longer ours
      case o.carry
      of carryClientEnd: sessCl[sessionIndex(o.session)] = 0
      of carryServerEnd: sessSv[sessionIndex(o.session)] = 0
      of carryNone: discard
    if r == 0: d.outPop() else: d.outLost()

proc appMain*() {.exportc.} =
  nimixAppInit()
  say "dispatcher: starting\n"
  dInit(d)
  while true:
    # who to wait on: the registration channel and every live peer
    var items: array[1 + MaxClients + 4, WaitItem]
    var who: array[1 + MaxClients + 4, int]       # -1 reg, 0..15 client, 16.. server
    var n = 0
    items[0] = WaitItem(h: RegHandle); who[0] = -1; n = 1
    # servers before clients: a server that died is taken off the list before anybody is told it is there
    for s in ServiceKind:
      if serverH[s] != 0:
        items[n] = WaitItem(h: serverH[s]); who[n] = MaxClients + ord(s); inc n
    for i in 0 ..< MaxClients:
      if clientH[i] != 0:
        items[n] = WaitItem(h: clientH[i]); who[n] = i; inc n
    discard nimixWait(addr items[0], n.cint, 5)
    let now = nanoTime() div TickNs
    for k in 0 ..< n:
      if items[k].ready == 0: continue
      if who[k] < 0:
        readRegistrations()
      elif who[k] < MaxClients:
        let id = ClientId(uint8(who[k]))
        readPeer(clientPeer(id), clientH[who[k]], now)
        if peerGone(clientH[who[k]]):
          d.removeClient(id)
          say "dispatcher: a client is gone\n"
          closeH(clientH[who[k]])
          clientH[who[k]] = 0
      else:
        let s = ServiceKind(who[k] - MaxClients)
        readPeer(serverPeer(s), serverH[s], now)
        if peerGone(serverH[s]):
          d.removeServer(s)
          say "dispatcher: a server is gone\n"
          closeH(serverH[s])
          serverH[s] = 0
    d.tick(now)
    brokerSessions()
    flush()
