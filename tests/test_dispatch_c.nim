# SPDX-License-Identifier: GPL-2.0
## The C side of the dispatcher (libnimix/nimix_dispatch.h) against the Nim side, linked into one program: the
## same arguments must give the same bytes, and the same bytes must be read the same way, damaged ones included.
import std/[os, unittest, random, hashes]
import ../servers/dispatch/[dispatch2, dispatch_wire, dispatch_contract]
from ../apps/nim/nimixos/dispatch_api as api import nil

const Root = currentSourcePath().parentDir.parentDir
{.passC: "-I" & Root & "/libnimix -I" & Root & "/kernel/abi".}
# Nim recompiles a C file only when that file or its flags change, not when a header does. The headers' hash in the
# flags makes an edited header count; without it this test passes on the old header.
const HeaderHash = hash(staticRead(Root & "/libnimix/nimix_dispatch.h") & staticRead(Root & "/libnimix/nimix_dispatch_contract.h") &
                        staticRead(Root & "/kernel/abi/nimix_abi.h"))
{.passC: "-DSHIM_HEADERS=" & $(HeaderHash and 0x7fffffff).}
{.compile: "libnimix/dispatch_shim.c".}

type CMsg = object
  kind: uint32
  corr, status, svcStatus, session, client, op, reqClass, bodyLen: uint32
  body: array[MaxBody, byte]
  handle: uint32

var sent {.importc: "shim_sent".}: array[256, byte]
var sentLen {.importc: "shim_sent_len".}: cint
var closed {.importc: "shim_closed".}: cint
var readError {.importc: "shim_read_error".}: cint
proc cCall(c, s, o, q: uint32; b: pointer; n: cuint): cint {.importc: "shim_call".}
proc cOpen(c, s, q: uint32): cint {.importc: "shim_open".}
proc cAnswer(c, s: uint32; b: pointer; n: cuint): cint {.importc: "shim_answer".}
proc cSessionClosed(s: uint32): cint {.importc: "shim_session_closed".}
proc cRead(d: pointer; n: cint; handles: cuint; m: ptr CMsg): cint {.importc: "shim_read".}
proc cDecode(d: pointer; n: cint; m: ptr CMsg) {.importc: "shim_decode".}

proc p(s: seq[byte]): pointer = (if s.len > 0: unsafeAddr s[0] else: nil)

proc same(c: CMsg; n: Msg): bool =
  c.kind == uint32(ord(n.kind)) and c.corr == n.corr and c.status == n.status and c.svcStatus == n.svcStatus and
    c.session == n.session and c.client == n.client and c.op == n.op and c.reqClass == n.class and
    int(c.bodyLen) == n.bodyLen and c.body == n.body

proc decodedAlike(data: seq[byte]): bool =
  var c: CMsg
  cDecode(p(data), cint(data.len), addr c)
  same(c, decodeMsg(data))

const Numbers = [0'u32, 1, 127, 128, 255, 256, 65535, 65536, 0x7fff_ffff'u32, 0xffff_ffff'u32]   # every width, both sides

proc bodyOf(n: int): seq[byte] =
  for i in 0 ..< n: result.add byte(i * 7 + 1)

proc realMessages(): seq[seq[byte]] =
  ## What the real dispatcher sends, one of each kind (and a refusal).
  var d: Dispatcher
  dInit(d)
  var id: ClientId
  doAssert d.addClient({skFiles}, rcInteractive, id, 1)
  doAssert d.addServer(skFiles)
  var got: seq[seq[byte]]
  proc take(d: var Dispatcher) =
    while d.outPeek() != nil:
      let o = d.outPeek()
      got.add @(o.data[0 ..< o.len])
      d.outPop()
  var buf: array[MsgBytes, byte]
  var n = encodeCall(buf, 70_000, 0, 9, 2, bodyOf(MaxBody))
  d.onMessage(clientPeer(id), buf.toOpenArray(0, n - 1), 1); d.tick(1); d.take()
  doAssert decodeMsg(got[^1]).kind == mkRequest
  n = encodeAnswer(buf, decodeMsg(got[^1]).corr, 300, bodyOf(40))
  d.onMessage(serverPeer(skFiles), buf.toOpenArray(0, n - 1), 2); d.take()
  n = encodeOpen(buf, 5, 0, 1)
  d.onMessage(clientPeer(id), buf.toOpenArray(0, n - 1), 3)
  var sid: SessionId
  var who: ClientId
  while d.nextPending(sid, who): d.brokerDone(sid, true)
  d.take()
  n = encodeOpen(buf, 6, 1, 1)                      # net: not allowed
  d.onMessage(clientPeer(id), buf.toOpenArray(0, n - 1), 4); d.take()
  d.revoke(1, skFiles); d.take()
  got

suite "dispatcher from C":
  test "libnimix/nimix_dispatch_contract.h is what the generator makes now":
    let fresh = readFile(Root / "libnimix" / "nimix_dispatch_contract.h") == generateDispatchHeader()
    check fresh
    if not fresh: echo "STALE: run `make gen-contract` and commit libnimix/nimix_dispatch_contract.h"

  test "the functions Nim programs call send what the encoder made":
    # not only the encoder: once it was right and its callers sent zeros (2026-12-24)
    var buf: array[MsgBytes, byte]
    template sentIs(rc, n: int) =
      check rc == 0 and n > 0 and int(sentLen) == n and sent[0 ..< n] == buf[0 ..< n]
      sentLen = 0
    for len in [0, 1, MaxBody]:
      let body = bodyOf(len)
      sentIs api.call(1, 300, 1, 9, 2, body), encodeCall(buf, 300, 1, 9, 2, body)
      sentIs api.answer(1, 300, 4, body), encodeAnswer(buf, 300, 4, body)
    sentIs api.open(1, 300, 1, 2), encodeOpen(buf, 300, 1, 2)
    sentIs api.sessionClosed(1, 300), encodeSessionClosed(buf, 300)
    check api.call(1, 1, 1, 1, 1, bodyOf(MaxBody + 1)) < 0 and sentLen == 0

  test "C sends the same bytes as Nim":
    var buf: array[MsgBytes, byte]
    template sameBytes(n: int) =
      check n > 0 and int(sentLen) == n and sent[0 ..< n] == buf[0 ..< n]
    for a in Numbers:
      for b in Numbers:
        for len in [0, 1, 127, MaxBody]:
          let body = bodyOf(len)
          check cCall(a, b, b, a, p(body), cuint(len)) == 0
          sameBytes encodeCall(buf, a, b, b, a, body)
          check cAnswer(a, b, p(body), cuint(len)) == 0
          sameBytes encodeAnswer(buf, a, b, body)
        check cOpen(a, b, a) == 0
        sameBytes encodeOpen(buf, a, b, a)
      check cSessionClosed(a) == 0
      sameBytes encodeSessionClosed(buf, a)

  test "a body that is too long is refused by both, and nothing is sent":
    var buf: array[MsgBytes, byte]
    let big = bodyOf(MaxBody + 1)
    sentLen = -1
    check cCall(1, 0, 1, 2, p(big), cuint(big.len)) == -8 and cAnswer(1, 0, p(big), cuint(big.len)) == -8
    check cCall(1, 0, 1, 2, p(big), high(cuint)) == -8
    check sentLen == -1
    check encodeCall(buf, 1, 0, 1, 2, big) == 0 and encodeAnswer(buf, 1, 0, big) == 0

  test "C reads what the real dispatcher sends":
    var kinds: set[MsgKind]
    for m in realMessages():
      check decodedAlike(m)
      kinds.incl decodeMsg(m).kind
    check kinds == {mkReply, mkOpened, mkRequest, mkSessionOpen, mkSessionRevoked}

  test "every shortened, lengthened or damaged message is judged alike":
    var rng = initRand(20261224)
    var bad, good, unlike = 0
    template judge(m: seq[byte]) =
      if not decodedAlike(m): inc unlike
      if decodeMsg(m).kind == mkBad: inc bad else: inc good
    for m in realMessages():
      for cut in 0 ..< m.len: judge(m[0 ..< cut])
      judge(m & 0'u8)
      for i in 0 ..< min(m.len, 24):                # every value in every header byte
        for v in 0 .. 255:
          var x = m
          x[i] = byte(v)
          judge(x)
      for _ in 1 .. 4000:
        var x = m
        for _ in 0 .. rng.rand(3): x[rng.rand(x.high)] = byte(rng.rand(255))
        if rng.rand(3) == 0: x.setLen(rng.rand(x.len))
        judge(x)
    # numbers in a wider form than needed, and one that does not fit 32 bits
    judge(@[0x94'u8, 6, 0xcf, 0, 0, 0, 0, 0, 0, 0, 5, 0xcd, 0, 1, 2])
    judge(@[0x94'u8, 6, 0xcf, 0, 0, 0, 1, 0, 0, 0, 5, 1, 2])
    # a well-formed body that is longer than allowed: reading it would run over the end of the C struct's array
    for len in [MaxBody, MaxBody + 1, 200, 246]:
      let m = @[0x95'u8, 3, 1, 0, 0, 0xc4, byte(len)] & bodyOf(len)
      check (decodeMsg(m).kind == mkReply) == (len <= MaxBody)
      judge(m)
    check unlike == 0
    check bad > 1000 and good > 1000                # both sides of the judgement were exercised

  test "a handle is kept only from a session message; all others are closed":
    var c: CMsg
    for m in realMessages():
      let session = decodeMsg(m).kind in {mkOpened, mkSessionOpen}
      check cRead(p(m), cint(m.len), 3, addr c) == 0
      check c.handle == (if session: 100'u32 else: 0'u32) and closed == (if session: 2 else: 3)
      check cRead(p(m), cint(m.len), 0, addr c) == 0 and c.handle == 0 and closed == 0
    let junk = @[0xff'u8, 1]
    check cRead(p(junk), 2, 1, addr c) == 0 and c.kind == 0 and c.handle == 0 and closed == 1
    readError = -7
    check cRead(p(junk), 2, 0, addr c) == -7
    readError = 0
