# SPDX-License-Identifier: GPL-2.0
## Nim client/server side of the dispatcher protocol (servers/dispatch/dispatch2.nim header has the
## message list). Used by programs started with the `dispatcher` or `serve-*` grants: their bootstrap
## handle (NimixBootstrap) is the channel to the dispatcher. No names, no pid in any message.
import ../../../servers/dispatch/dispatch_wire
from ../../../servers/dispatch/dispatch_reg import ServiceKind
export Msg, MsgKind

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
  SendMove* = 1'u32          ## how a buffer travels with a message (writeWith)
  SendLend* = 2'u32
  SendShare* = 3'u32
  OpenTicks = 3000'u32       ## 30 s: a dispatcher that is alive answers long before

proc write(h: uint32; buf: openArray[byte]): int =
  int(nimixChanWrite(h, unsafeAddr buf[0], buf.len.cint, nil))

proc writeRaw*(h: uint32; buf: openArray[byte]): int = write(h, buf)

proc writeWith*(h: uint32; buf: openArray[byte]; buffer, how: uint32): int =
  ## A message with one buffer attached: how = 1 given away, 2 lent, 3 shared; 0 = `buffer` is another kind of handle.
  ## buffer = 0: nothing attached.
  if buffer == 0: return write(h, buf)
  var sl: SendList
  sl.n = 1
  sl.ent[0] = SendEnt(h: buffer, rights: if how == 0: 0x23'u32 else: 0, kind: how)
  int(nimixChanWrite(h, unsafeAddr buf[0], buf.len.cint, addr sl))

proc readRaw*(h: uint32; buf: var openArray[byte]; info: var Info): int =
  ## A plain message on a session channel (no dispatcher framing). 0 on success, negative otherwise.
  int(nimixChanRead(h, addr buf[0], buf.len.cint, addr info))

proc send(h: uint32; buf: openArray[byte]; len: int): int =
  ## Encode first, in its own statement: in `send(h, buf, encodeCall(buf, ...))` Nim may copy an array argument
  ## before encodeCall fills it, and then zeros are sent.
  if len == 0: -1 else: write(h, buf.toOpenArray(0, len - 1))

proc call*(h: uint32; corr, svc, op, qos: uint32; body: openArray[byte] = []): int =
  var buf: array[MsgBytes, byte]
  let n = encodeCall(buf, corr, svc, op, qos, body)
  send(h, buf, n)

proc open*(h: uint32; corr, svc, qos: uint32): int =
  var buf: array[MsgBytes, byte]
  let n = encodeOpen(buf, corr, svc, qos)
  send(h, buf, n)

proc answer*(h: uint32; dcorr, svcStatus: uint32; body: openArray[byte]): int =
  var buf: array[MsgBytes, byte]
  let n = encodeAnswer(buf, dcorr, svcStatus, body)
  send(h, buf, n)

proc sessionClosed*(h: uint32; session: uint32): int =
  var buf: array[MsgBytes, byte]
  let n = encodeSessionClosed(buf, session)
  send(h, buf, n)

proc readMsg*(h: uint32; m: var Msg): bool =
  ## One message from the dispatcher, if one is waiting. False when nothing is waiting; a message that
  ## does not parse comes back as kind mkBad. A handle is kept only from a session message; others are closed.
  var buf: array[MsgBytes, byte]
  var info: Info
  if nimixChanRead(h, addr buf[0], buf.len.cint, addr info) != 0: return false
  m = decodeMsg(buf.toOpenArray(0, int(info.n) - 1))
  for i in 0 ..< min(int(info.nGot), 4):
    if i == 0 and m.kind in {mkOpened, mkSessionOpen}: m.handle = info.got[0]
    else: discard nimixHandleClose(info.got[i])
  true

type SessionOpened* = enum
  soOpen
  soDenied             ## this program may not use the service, or not any more
  soUnavailable        ## no such server, it is full, or the dispatcher is gone

proc openSession*(service: ServiceKind; corr: uint32; h: var uint32): SessionOpened =
  ## Ask the dispatcher for a session and wait for it. The caller must not have other dispatcher requests waiting.
  h = 0
  if open(NimixBootstrap, corr, uint32(ord(service)), 2) != 0: return soUnavailable
  var it = WaitItem(h: NimixBootstrap)
  while nimixWait(addr it, 1, OpenTicks) > 0:
    var m: Msg
    if not readMsg(NimixBootstrap, m): return soUnavailable
    if m.kind != mkOpened or m.corr != corr:
      if m.handle != 0: discard nimixHandleClose(m.handle)     # late answer to an earlier try
      continue
    h = m.handle
    return if m.status == uint32(ord(stOk)) and m.handle != 0: soOpen
           elif m.status == uint32(ord(stDenied)): soDenied
           else: soUnavailable
  soUnavailable
