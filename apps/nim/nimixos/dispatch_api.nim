# SPDX-License-Identifier: GPL-2.0
## Nim client/server side of the dispatcher protocol (servers/dispatch/dispatch2.nim header has the
## message list). Used by programs started with the `dispatcher` or `serve-*` grants: their bootstrap
## handle (NimixBootstrap) is the channel to the dispatcher. No names, no pid in any message.
import ../../../servers/dispatch/mp_strict

type
  Info* {.packed.} = object
    n*: int32
    nGot*: uint32
    badge*: uint64
    got*: array[4, uint32]
    kind*: array[4, uint32]
  SendEnt {.packed.} = object
    h, rights, kind: uint32
  SendList {.packed.} = object
    n: uint32
    ent: array[4, SendEnt]
  WaitItem* {.packed.} = object
    h*, ready*: uint32

proc nimixChanWrite(h: uint32; data: pointer; len: cint; send: ptr SendList): cint {.importc, cdecl.}
proc nimixChanRead(h: uint32; buf: pointer; cap: cint; info: ptr Info): cint {.importc, cdecl.}
proc nimixChanStatus*(h: uint32): cint {.importc, cdecl.}
proc nimixHandleClose*(h: uint32): cint {.importc, cdecl.}
proc nimixWait*(items: ptr WaitItem; n: cint; ticks: uint32): cint {.importc, cdecl.}

const
  NimixBootstrap* = 0x10001'u32
  TagCall = 1'u64
  TagOpen = 2'u64
  TagAnswer = 7'u64
  TagClosed = 8'u64

type
  MsgKind* = enum mkBad, mkReply, mkOpened, mkRequest, mkSessionOpen
  Msg* = object
    kind*: MsgKind
    corr*: uint32            ## Reply/Opened: the client's id; Request: the dispatcher's id (answer with it)
    status*: uint32          ## Reply/Opened: dispatcher status (0 = ok)
    svcStatus*: uint32       ## Reply: the server's own number
    session*: uint32         ## Opened / SessionOpen
    client*: uint32          ## Request / SessionOpen: which client
    op*: uint32
    class*: uint32           ## Opened: granted class; Request / SessionOpen: class
    body*: array[160, byte]
    bodyLen*: int
    handle*: uint32          ## a handle that arrived with the message (session end), 0 if none

proc write(h: uint32; buf: openArray[byte]): int =
  int(nimixChanWrite(h, unsafeAddr buf[0], buf.len.cint, nil))

proc writeRaw*(h: uint32; buf: openArray[byte]): int = write(h, buf)

proc readRaw*(h: uint32; buf: var openArray[byte]; info: var Info): int =
  ## A plain message on a session channel (no dispatcher framing). 0 on success, negative otherwise.
  int(nimixChanRead(h, addr buf[0], buf.len.cint, addr info))

proc call*(h: uint32; corr, svc, op, qos: uint32; body: openArray[byte] = []): int =
  var buf: array[256, byte]
  var w = initWriter(buf)
  w.arrayHeader(6)
  w.putUint(TagCall); w.putUint(corr); w.putUint(svc); w.putUint(op); w.putUint(qos); w.putBin(body)
  if not w.ok: return -1
  write(h, buf.toOpenArray(0, w.len - 1))

proc open*(h: uint32; corr, svc, qos: uint32): int =
  var buf: array[32, byte]
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(TagOpen); w.putUint(corr); w.putUint(svc); w.putUint(qos)
  write(h, buf.toOpenArray(0, w.len - 1))

proc answer*(h: uint32; dcorr, svcStatus: uint32; body: openArray[byte]): int =
  var buf: array[256, byte]
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(TagAnswer); w.putUint(dcorr); w.putUint(svcStatus); w.putBin(body)
  if not w.ok: return -1
  write(h, buf.toOpenArray(0, w.len - 1))

proc sessionClosed*(h: uint32; session: uint32): int =
  var buf: array[16, byte]
  var w = initWriter(buf)
  w.arrayHeader(2)
  w.putUint(TagClosed); w.putUint(session)
  write(h, buf.toOpenArray(0, w.len - 1))

proc readMsg*(h: uint32; m: var Msg): bool =
  ## One message from the dispatcher, if one is waiting. False when nothing is waiting; a message that
  ## does not parse comes back as kind mkBad.
  var buf: array[256, byte]
  var info: Info
  if nimixChanRead(h, addr buf[0], buf.len.cint, addr info) != 0: return false
  m = Msg()
  if info.nGot > 0: m.handle = info.got[0]
  for i in 1 ..< min(int(info.nGot), 4): discard nimixHandleClose(info.got[i])
  var r = initReader(buf.toOpenArray(0, max(int(info.n), 1) - 1))
  let n = r.arrayAny()
  let tag = r.uintv(15)
  template u32(): uint32 = uint32(r.uintv(0xffff_ffff'u64))
  template body() =
    var bs, bl: int
    r.binv(160, bs, bl)
    if r.ok:
      for i in 0 ..< bl: m.body[i] = buf[bs + i]
      m.bodyLen = bl
  case tag
  of 3:
    if n == 5:
      m.kind = mkReply; m.corr = u32(); m.status = u32(); m.svcStatus = u32(); body()
  of 4:
    if n == 5:
      m.kind = mkOpened; m.corr = u32(); m.status = u32(); m.session = u32(); m.class = u32()
  of 5:
    if n == 6:
      m.kind = mkRequest; m.corr = u32(); m.client = u32(); m.op = u32(); m.class = u32(); body()
  of 6:
    if n == 4:
      m.kind = mkSessionOpen; m.session = u32(); m.client = u32(); m.class = u32()
  else: discard
  if not r.finished: m.kind = mkBad
  true
