# SPDX-License-Identifier: GPL-2.0
## The dispatcher's messages as a program sees them: numbers, sizes, what a client and a server send, and how
## they read what comes back. Pure (no kernel calls), shared by dispatch2.nim, apps/nim/nimixos/dispatch_api.nim
## and, through dispatch_contract.nim, by C programs. dispatch2.nim's header has the message list.
import mp_strict

const
  MaxBody*  = 160     ## bytes of body; with the header it fits one 256-byte channel message
  MsgBytes* = 256

type
  Tag* = enum         ## the first element of every message
    tgNone = 0, tgCall = 1, tgOpen = 2, tgReply = 3, tgOpened = 4, tgRequest = 5, tgSessionOpen = 6,
    tgAnswer = 7, tgSessionClosed = 8, tgSessionRevoked = 9

  Status* = enum
    ## Wire numbers: the order is the contract (stOk = 0).
    stOk, stBadMessage, stNoService, stDenied, stBusy, stTimeout, stUnavailable, stTooMany

  MsgKind* = enum mkBad, mkReply, mkOpened, mkRequest, mkSessionOpen, mkSessionRevoked
  Msg* = object
    ## A message FROM the dispatcher. Fields a kind does not have are 0.
    kind*: MsgKind
    corr*: uint32            ## Reply/Opened: the client's id; Request: the dispatcher's id (answer with it)
    status*: uint32          ## Reply/Opened: a `Status` (0 = ok)
    svcStatus*: uint32       ## Reply: the server's own number
    session*: uint32         ## Opened / SessionOpen / SessionRevoked (the server must close that session now)
    client*: uint32          ## Request / SessionOpen: which program, by the launcher's number (never used twice)
    op*: uint32
    class*: uint32           ## Opened: granted class; Request / SessionOpen: class
    body*: array[MaxBody, byte]
    bodyLen*: int
    handle*: uint32          ## a handle that arrived with the message (session end), 0 if none

# Encoders: the length written into buf, or 0 if it does not fit.

proc finish(w: Writer): int = (if w.ok: w.len else: 0)

proc encodeCall*(buf: var openArray[byte]; corr, svc, op, qos: uint32; body: openArray[byte]): int =
  if body.len > MaxBody: return 0
  var w = initWriter(buf)
  w.arrayHeader(6)
  w.putUint(uint64(tgCall)); w.putUint(corr); w.putUint(svc); w.putUint(op); w.putUint(qos); w.putBin(body)
  w.finish

proc encodeOpen*(buf: var openArray[byte]; corr, svc, qos: uint32): int =
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(uint64(tgOpen)); w.putUint(corr); w.putUint(svc); w.putUint(qos)
  w.finish

proc encodeAnswer*(buf: var openArray[byte]; dcorr, svcStatus: uint32; body: openArray[byte]): int =
  if body.len > MaxBody: return 0
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(uint64(tgAnswer)); w.putUint(dcorr); w.putUint(svcStatus); w.putBin(body)
  w.finish

proc encodeSessionClosed*(buf: var openArray[byte]; session: uint32): int =
  var w = initWriter(buf)
  w.arrayHeader(2)
  w.putUint(uint64(tgSessionClosed)); w.putUint(session)
  w.finish

proc decodeMsg*(data: openArray[byte]): Msg =
  ## Any deviation gives kind mkBad and nothing else.
  var r = initReader(data)
  let n = r.arrayAny()
  let tag = r.uintv(uint64(ord(high(Tag))))
  template u32(): uint32 = uint32(r.uintv(0xffff_ffff'u64))
  template body() =
    var bs, bl: int
    r.binv(MaxBody, bs, bl)
    if r.ok:
      for i in 0 ..< bl: result.body[i] = data[bs + i]
      result.bodyLen = bl
  if not r.ok: return
  case Tag(tag)
  of tgReply:
    if n == 5:
      result.kind = mkReply; result.corr = u32(); result.status = u32(); result.svcStatus = u32(); body()
  of tgOpened:
    if n == 5:
      result.kind = mkOpened; result.corr = u32(); result.status = u32(); result.session = u32(); result.class = u32()
  of tgRequest:
    if n == 6:
      result.kind = mkRequest; result.corr = u32(); result.client = u32(); result.op = u32(); result.class = u32(); body()
  of tgSessionOpen:
    if n == 4:
      result.kind = mkSessionOpen; result.session = u32(); result.client = u32(); result.class = u32()
  of tgSessionRevoked:
    if n == 2:
      result.kind = mkSessionRevoked; result.session = u32()
  of tgNone, tgCall, tgOpen, tgAnswer, tgSessionClosed: discard     # never sent BY the dispatcher
  if not r.finished: result = Msg()
