# SPDX-License-Identifier: GPL-2.0
## K2 — dispatcher Stage 2: the strict codec and the state machine (servers/dispatch/dispatch2.nim).
## Pure library: host test, no kernel. Covers each guarantee in the library header, a hostile client and
## server, malformed bytes, and a random-sequence model test that checks the invariants after every step.

import std/[sets, tables]
import msgpack4nim
import servers/dispatch/[dispatch2, mp_strict, priority_queue, dispatch_reg]

var failures = 0
template check(cond: bool; msg: string) =
  if not cond:
    echo "FAIL: ", msg
    inc failures

# ── codec ────────────────────────────────────────────────────────────────────

proc bytesOf(s: string): seq[byte] =
  for c in s: result.add byte(c)

block codec_matches_msgpack4nim:
  # What our writer emits is what msgpack4nim emits for the same values, and our reader reads theirs.
  for v in [0'u64, 1, 127, 128, 255, 256, 65535, 65536, 0xffff_ffff'u64, 0x1_0000_0000'u64]:
    var buf: array[16, byte]
    var w = initWriter(buf)
    w.arrayHeader(1); w.putUint(v)
    let theirs = bytesOf(pack([v]))     # fixarray of one uint
    check w.ok and buf[0 ..< w.len] == theirs, "writer differs from msgpack4nim for " & $v
    var r = initReader(theirs)
    r.arrayOf(1)
    check r.uintv(uint64.high) == v and r.finished, "reader misreads msgpack4nim for " & $v
  # bin8
  var body = @[byte 1, 2, 3, 250]
  var buf: array[32, byte]
  var w = initWriter(buf)
  w.arrayHeader(2); w.putUint(7); w.putBin(body)
  var r = initReader(buf.toOpenArray(0, w.len - 1))
  r.arrayOf(2)
  check r.uintv(255) == 7, "bin: tag"
  var bs, bl: int
  r.binv(10, bs, bl)
  check r.finished and bl == 4 and buf[bs] == 1 and buf[bs + 3] == 250, "bin round trip"

block codec_rejects:
  proc rejects(data: seq[byte]; what: string) =
    var r = initReader(data)
    let n = r.arrayAny()
    discard r.uintv(100)
    discard r.uintv(100)
    check not (r.finished and n == 2), "accepted: " & what
  rejects(@[byte 0x92, 1], "truncated")
  rejects(@[byte 0x92, 1, 2, 3], "trailing byte")
  rejects(@[byte 0x92, 1, 0xff], "negative fixint")
  rejects(@[byte 0x92, 1, 0xd0, 5], "signed int8")
  rejects(@[byte 0x92, 1, 0xa1, 0x61], "string")
  rejects(@[byte 0x92, 1, 0xc0], "nil")
  rejects(@[byte 0x92, 1, 0xcc], "uint8 with no payload")
  rejects(@[byte 0x92, 1, 0xcd, 0], "uint16 cut short")
  rejects(@[byte 0x92, 1, 0x90], "nested array")
  rejects(@[byte 0x92, 1, 101], "over the field maximum")
  rejects(@[byte 0x92, 1, 0xcc, 200], "uint8 over the field maximum")
  rejects(@[byte 0x92, 1, 0xcf, 1, 0, 0, 0, 0, 0, 0, 0], "uint64 over the field maximum")
  var r = initReader(@[byte 0xdc, 0, 1, 5])
  check r.arrayAny() == 0 and not r.ok, "array16 must be refused"
  var r2 = initReader(newSeq[byte]())
  check r2.arrayAny() == 0 and not r2.ok, "empty input"
  var r3 = initReader(@[byte 0x91, 0xc5, 0, 1, 9])
  var bs, bl: int
  r3.arrayOf(1)
  r3.binv(10, bs, bl)
  check not r3.ok, "bin16 must be refused"
  # a bin longer than the field maximum
  var r4 = initReader(@[byte 0xc4, 3, 1, 2, 3])
  r4.binv(2, bs, bl)
  check not r4.ok, "bin over the maximum"
  # writer overflow is a value, not an exception
  var small: array[2, byte]
  var w = initWriter(small)
  w.putBin(@[byte 1, 2, 3])
  check not w.ok, "writer overflow must be flagged"

block registration:
  var buf: array[RegMsgMax, byte]
  let n = encodeRegClient(buf, {skFiles, skRender}, 2)
  let r = decodeReg(buf.toOpenArray(0, n - 1))
  check r.kind == rkClient and r.allowed == {skFiles, skRender} and r.ceiling == 2, "client registration round trip"
  let m = encodeRegServer(buf, skNet)
  let q = decodeReg(buf.toOpenArray(0, m - 1))
  check q.kind == rkServer and q.service == skNet, "server registration round trip"
  for cut in 0 ..< n: check decodeReg(buf.toOpenArray(0, cut - 1)).kind == rkBad or cut == m, "truncated registration"
  check decodeReg([byte 0x93, 9, 0xff, 1]).kind == rkBad, "service bits outside the enum are refused"
  check decodeReg([byte 0x93, 9, 1, 4]).kind == rkBad, "ceiling out of range is refused"
  check decodeReg([byte 0x92, 10, 9]).kind == rkBad, "unknown service is refused"
  check decodeReg([byte 0x92, 11, 1]).kind == rkBad, "unknown tag is refused"

# ── harness ──────────────────────────────────────────────────────────────────

type Got = object
  dest: Peer
  carry: Carry
  session: SessionId
  tag: uint64
  f: array[5, uint64]      # numeric fields after the tag
  body: seq[byte]

proc decodeOut(o: Out): Got =
  var r = initReader(o.data.toOpenArray(0, o.len - 1))
  let n = r.arrayAny()
  result.tag = r.uintv(8)
  result.dest = o.dest
  result.carry = o.carry
  result.session = o.session
  # Numeric fields, then an optional trailing bin.
  let bodyTagged = result.tag in [3'u64, 5, 7 - 0]   # Reply, Request, Answer end with a bin
  let nums = if bodyTagged: n - 2 else: n - 1
  for k in 0 ..< nums: result.f[k] = r.uintv(uint64.high)
  if bodyTagged:
    var bs, bl: int
    r.binv(MaxBody, bs, bl)
    for k in 0 ..< bl: result.body.add o.data[bs + k]
  check r.finished, "decodeOut: our own message does not parse"

proc takeAll(d: var Dispatcher): seq[Got] =
  while true:
    let o = d.outPeek()
    if o.isNil: break
    result.add decodeOut(o[])
    d.outPop()

proc callMsg(corr, svc, op, qos: uint64; body: openArray[byte] = []): seq[byte] =
  var buf: array[256, byte]
  var w = initWriter(buf)
  w.arrayHeader(6)
  w.putUint(1); w.putUint(corr); w.putUint(svc); w.putUint(op); w.putUint(qos); w.putBin(body)
  doAssert w.ok
  @(buf[0 ..< w.len])

proc openMsg(corr, svc, qos: uint64): seq[byte] =
  var buf: array[64, byte]
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(2); w.putUint(corr); w.putUint(svc); w.putUint(qos)
  @(buf[0 ..< w.len])

proc answerMsg(dcorr, svcStatus: uint64; body: openArray[byte] = []): seq[byte] =
  var buf: array[256, byte]
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(7); w.putUint(dcorr); w.putUint(svcStatus); w.putBin(body)
  @(buf[0 ..< w.len])

proc closedMsg(session: uint64): seq[byte] =
  var buf: array[16, byte]
  var w = initWriter(buf)
  w.arrayHeader(2)
  w.putUint(8); w.putUint(session)
  @(buf[0 ..< w.len])

const
  TReply = 3'u64
  TOpened = 4'u64
  TRequest = 5'u64
  TSessionOpen = 6'u64

proc newD(): Dispatcher =
  dInit(result)

proc client(d: var Dispatcher; allowed: set[ServiceKind]; ceiling = rcInteractive): ClientId =
  doAssert d.addClient(allowed, ceiling, result)

# ── scenarios ────────────────────────────────────────────────────────────────

block round_trip:
  var d = newD()
  let c = d.client({skFiles})
  check d.addServer(skFiles), "server registers"
  check not d.addServer(skFiles), "a second server for the same service is refused"
  d.onMessage(clientPeer(c), callMsg(77, ord(skFiles), 5, 2, [byte 9, 8]), 0)
  let outs = d.takeAll()
  check outs.len == 1 and outs[0].tag == TRequest and outs[0].dest == serverPeer(skFiles),
    "the request is forwarded to the server"
  check outs[0].f[1] == uint64(uint8(c)), "the server is told which client, from the badge"
  check outs[0].f[2] == 5 and outs[0].body == @[byte 9, 8], "op and body pass through"
  d.checkInvariants()
  d.onMessage(serverPeer(skFiles), answerMsg(outs[0].f[0], 4242, [byte 1]), 1)
  let rep = d.takeAll()
  check rep.len == 1 and rep[0].tag == TReply and rep[0].dest == clientPeer(c), "reply goes to the client"
  check rep[0].f[0] == 77 and rep[0].f[1] == uint64(ord(stOk)) and rep[0].f[2] == 4242 and
    rep[0].body == @[byte 1], "reply carries the client's own correlation id, the server's status and body"
  d.checkInvariants()

block access_control:
  var d = newD()
  let c = d.client({skFiles})
  discard d.addServer(skFiles)
  discard d.addServer(skNet)
  d.onMessage(clientPeer(c), callMsg(1, ord(skNet), 0, 2), 0)
  let a = d.takeAll()
  check a.len == 1 and a[0].tag == TReply and a[0].f[1] == uint64(ord(stDenied)),
    "a service outside the client's set is denied, not forwarded"
  d.onMessage(clientPeer(c), openMsg(2, ord(skNet), 2), 0)
  let b = d.takeAll()
  check b.len == 1 and b[0].tag == TOpened and b[0].f[1] == uint64(ord(stDenied)), "Open is denied too"
  d.onMessage(clientPeer(c), callMsg(3, ord(skAudio), 0, 2), 0)   # allowed? no
  check d.takeAll()[0].f[1] == uint64(ord(stDenied)), "denied beats unavailable"
  var e = newD()
  let c2 = e.client({skFiles})
  e.onMessage(clientPeer(c2), callMsg(1, ord(skFiles), 0, 2), 0)
  check e.takeAll()[0].f[1] == uint64(ord(stUnavailable)), "no server: unavailable, loudly"
  d.checkInvariants()

block qos_ceiling:
  var d = newD()
  let low = d.client({skFiles}, rcNormal)
  let high = d.client({skFiles}, rcRealtime)
  discard d.addServer(skFiles)
  d.onMessage(clientPeer(low), callMsg(1, ord(skFiles), 0, ord(rcRealtime)), 0)
  d.onMessage(clientPeer(high), callMsg(1, ord(skFiles), 0, ord(rcRealtime)), 0)
  let outs = d.takeAll()
  check outs.len == 2 and outs[0].f[3] == uint64(ord(rcNormal)), "a normal client cannot claim realtime"
  check outs[1].f[3] == uint64(ord(rcRealtime)), "a realtime-allowed client can"
  check d.stats.clamped == 1, "the clamp is counted"
  d.checkInvariants()

block per_client_quota:
  var d = newD()
  let hog = d.client({skFiles})
  let nice = d.client({skFiles})
  discard d.addServer(skFiles)
  # The server never answers: the window fills, the rest queue, then the quota refuses.
  for i in 0 ..< PerClientMax: d.onMessage(clientPeer(hog), callMsg(uint64(i), ord(skFiles), 0, 2), 0)
  discard d.takeAll()
  d.onMessage(clientPeer(hog), callMsg(999, ord(skFiles), 0, 2), 0)
  let over = d.takeAll()
  check over.len == 1 and over[0].f[1] == uint64(ord(stTooMany)), "the hog is refused past its quota"
  d.onMessage(clientPeer(nice), callMsg(1, ord(skFiles), 0, 2), 0)
  check d.takeAll().len == 0, "a well-behaved client still queues (window is full, so no forward yet)"
  d.checkInvariants()

block window_and_isolation:
  var d = newD()
  let c = d.client({skFiles, skNet})
  discard d.addServer(skFiles)
  discard d.addServer(skNet)
  for i in 0 ..< ServerWindow + 3: d.onMessage(clientPeer(c), callMsg(uint64(i), ord(skFiles), 0, 2), 0)
  let first = d.takeAll()
  check first.len == ServerWindow, "no more than the window is forwarded to one service"
  d.onMessage(clientPeer(c), callMsg(100, ord(skNet), 0, 2), 0)
  let net = d.takeAll()
  check net.len == 1 and net[0].dest == serverPeer(skNet), "a stuck files server does not block net"
  d.onMessage(serverPeer(skFiles), answerMsg(first[0].f[0], 0), 1)
  let after = d.takeAll()
  check after.len == 2 and after[0].tag == TReply and after[1].tag == TRequest,
    "an answer frees a window place: the reply goes out and the next request is forwarded"
  d.checkInvariants()

block priority_order:
  var d = newD()
  let c = d.client({skFiles}, rcRealtime)
  discard d.addServer(skFiles)
  for i in 0 ..< ServerWindow: d.onMessage(clientPeer(c), callMsg(uint64(i), ord(skFiles), 0, 3), 0)
  let fill = d.takeAll()
  d.onMessage(clientPeer(c), callMsg(50, ord(skFiles), 0, 3), 0)   # background, queued first
  d.onMessage(clientPeer(c), callMsg(51, ord(skFiles), 0, 0), 0)   # realtime, queued later
  d.onMessage(serverPeer(skFiles), answerMsg(fill[0].f[0], 0), 1)
  let o = d.takeAll()
  check o.len == 2 and o[1].tag == TRequest and o[1].f[3] == uint64(ord(rcRealtime)),
    "the realtime request is forwarded before the earlier background one"
  d.checkInvariants()

block hostile_answers:
  var d = newD()
  let c = d.client({skFiles})
  discard d.addServer(skFiles)
  discard d.addServer(skNet)
  d.onMessage(clientPeer(c), callMsg(1, ord(skFiles), 0, 2), 0)
  let req = d.takeAll()[0]
  d.onMessage(serverPeer(skNet), answerMsg(req.f[0], 1), 1)
  check d.takeAll().len == 0 and d.stats.forged == 1, "another server cannot answer someone else's request"
  d.onMessage(serverPeer(skFiles), answerMsg(req.f[0] + 1, 1), 1)
  check d.takeAll().len == 0 and d.stats.late == 1, "an answer to an id that was never issued is dropped"
  d.onMessage(serverPeer(skFiles), answerMsg(req.f[0], 1), 1)
  check d.takeAll().len == 1, "the real answer works"
  d.onMessage(serverPeer(skFiles), answerMsg(req.f[0], 1), 1)
  check d.takeAll().len == 0 and d.stats.late == 2, "answering twice produces no second reply"
  # slot reuse: an old id must not match a new request in the same slot
  d.onMessage(clientPeer(c), callMsg(2, ord(skFiles), 0, 2), 2)
  let req2 = d.takeAll()[0]
  check req2.f[0] != req.f[0], "a reused slot gets a new correlation id"
  d.onMessage(serverPeer(skFiles), answerMsg(req.f[0], 1), 2)
  check d.takeAll().len == 0, "the old id does not answer the new request"
  d.checkInvariants()

block timeout_and_late:
  var d = newD()
  let c = d.client({skFiles})
  discard d.addServer(skFiles)
  d.onMessage(clientPeer(c), callMsg(1, ord(skFiles), 0, ord(rcRealtime)), 0)   # clamped to interactive
  let req = d.takeAll()[0]
  d.tick(TimeoutTicks[rcInteractive] - 1)
  check d.takeAll().len == 0, "not yet"
  d.tick(TimeoutTicks[rcInteractive])
  let t = d.takeAll()
  check t.len == 1 and t[0].f[1] == uint64(ord(stTimeout)), "the client is told, loudly"
  d.onMessage(serverPeer(skFiles), answerMsg(req.f[0], 0), TimeoutTicks[rcInteractive] + 1)
  check d.takeAll().len == 0 and d.stats.late == 1, "the late answer is dropped"
  d.checkInvariants()

block client_gone:
  var d = newD()
  let a = d.client({skFiles})
  let b = d.client({skFiles})
  discard d.addServer(skFiles)
  for i in 0 ..< ServerWindow + 2: d.onMessage(clientPeer(a), callMsg(uint64(i), ord(skFiles), 0, 2), 0)
  d.onMessage(clientPeer(b), callMsg(1, ord(skFiles), 0, 2), 0)
  let sent = d.takeAll()
  d.removeClient(a)
  d.checkInvariants()
  for g in d.takeAll(): check g.dest.kind == peServer, "nothing is sent to a dead client"
  # a's id may be reused; it must start clean
  let a2 = d.client({skFiles})
  check a2 == a, "id reused"
  d.onMessage(serverPeer(skFiles), answerMsg(sent[0].f[0], 0), 1)
  for g in d.takeAll(): check g.dest.kind == peServer, "an answer to the dead client's request is dropped, not given to the new one"
  d.checkInvariants()

block unsent_reply_not_inherited:
  var d = newD()
  let a = d.client({skFiles})
  discard d.addServer(skFiles)
  d.onMessage(clientPeer(a), callMsg(1, ord(skFiles), 0, 2), 0)
  let req = d.takeAll()[0]
  d.onMessage(serverPeer(skFiles), answerMsg(req.f[0], 0), 1)   # the reply to a waits, unsent
  d.removeClient(a)
  let b = d.client({skFiles})
  check b == a, "id reused"
  for g in d.takeAll(): check g.dest != clientPeer(b), "a new client received a dead client's reply"
  d.checkInvariants()

block server_gone:
  var d = newD()
  let c = d.client({skFiles})
  discard d.addServer(skFiles)
  for i in 0 ..< ServerWindow + 2: d.onMessage(clientPeer(c), callMsg(uint64(i), ord(skFiles), 0, 2), 0)
  discard d.takeAll()
  d.removeServer(skFiles)
  let r = d.takeAll()
  check r.len == ServerWindow + 2, "every request gets exactly one reply"
  for x in r: check x.tag == TReply and x.f[1] == uint64(ord(stUnavailable)), "failure is loud"
  d.checkInvariants()

block sessions:
  var d = newD()
  let c = d.client({skRender})
  discard d.addServer(skRender)
  d.onMessage(clientPeer(c), openMsg(9, ord(skRender), 0), 0)
  check d.takeAll().len == 0, "nothing is sent before the glue made the channel pair"
  var ps: SessionId
  var pc: ClientId
  check d.nextPending(ps, pc) and ps == SessionId(0) and pc == c, "the glue is told which session is waiting"
  check d.pendingSession(SessionId(0)), "pending"
  d.brokerDone(SessionId(0), true)
  let o = d.takeAll()
  check o.len == 2, "two messages: Opened to the client, SessionOpen to the server"
  check o[0].tag == TOpened and o[0].carry == carryClientEnd and o[0].f[1] == uint64(ord(stOk)) and
    o[0].f[0] == 9, "client gets its end"
  check o[1].tag == TSessionOpen and o[1].carry == carryServerEnd and o[1].dest == serverPeer(skRender),
    "server gets its end"
  d.checkInvariants()
  # quota
  for i in 1 ..< MaxSessionsPerClient:
    d.onMessage(clientPeer(c), openMsg(uint64(20 + i), ord(skRender), 2), 0)
    d.brokerDone(SessionId(i), true)
  discard d.takeAll()
  d.onMessage(clientPeer(c), openMsg(99, ord(skRender), 2), 0)
  check d.takeAll()[0].f[1] == uint64(ord(stTooMany)), "session quota"
  # only the right server can close, and not twice
  d.onMessage(serverPeer(skRender), closedMsg(0), 1)
  check not d.sessionLive(SessionId(0)), "server closes the session"
  d.onMessage(serverPeer(skRender), closedMsg(0), 1)
  check d.stats.forged == 1, "closing a dead session is counted, not trusted"
  d.checkInvariants()
  # glue failure
  d.onMessage(clientPeer(c), openMsg(100, ord(skRender), 2), 2)
  d.brokerDone(SessionId(0), false)
  let f = d.takeAll()
  check f.len == 1 and f[0].f[1] == uint64(ord(stUnavailable)) and f[0].carry == carryNone,
    "a failed pair is reported to the client, no handle attached"
  d.checkInvariants()

block malformed:
  var d = newD()
  let c = d.client({skFiles})
  discard d.addServer(skFiles)
  discard d.addServer(skNet)
  let good = callMsg(1, ord(skFiles), 0, 2, [byte 1, 2, 3])
  # every truncation, and every single-byte corruption, of a good message
  for n in 0 ..< good.len: d.onMessage(clientPeer(c), good[0 ..< n], 0)
  for i in 0 ..< good.len:
    for v in [0'u8, 1, 0x7f, 0x80, 0xc4, 0xcc, 0xff]:
      var m = good
      m[i] = v
      d.onMessage(clientPeer(c), m, 0)
      d.checkInvariants()
  # tags a peer may not send
  d.onMessage(clientPeer(c), answerMsg(1, 0), 0)
  d.onMessage(serverPeer(skFiles), callMsg(1, 0, 0, 2), 0)
  d.onMessage(serverPeer(skFiles), openMsg(1, 0, 2), 0)
  check d.stats.dropped > 0, "malformed messages are counted"
  d.checkInvariants()

block duplicate_correlation:
  var d = newD()
  let c = d.client({skFiles})
  discard d.addServer(skFiles)
  d.onMessage(clientPeer(c), callMsg(5, ord(skFiles), 0, 2), 0)
  discard d.takeAll()
  d.onMessage(clientPeer(c), callMsg(5, ord(skFiles), 0, 2), 0)
  let r = d.takeAll()
  check r.len == 1 and r[0].f[1] == uint64(ord(stBadMessage)), "reusing a live correlation id is refused"
  d.checkInvariants()

# ── model test: random sequences, invariants after every step ───────────────

var seed = 0x9e3779b97f4a7c15'u64
proc rnd(n: int): int =
  seed = seed xor (seed shl 13); seed = seed xor (seed shr 7); seed = seed xor (seed shl 17)
  int(seed mod uint64(n))

block model:
  for round in 0 ..< 40:
    var d = newD()
    var ids: seq[ClientId]
    # model: requests the client is owed a reply for, per (client, corr)
    var owed = initHashSet[(int, uint32)]()
    var inflightIds: seq[(uint64, ServiceKind)]
    var now = 0'u64
    var nextCorr = 1'u32
    var up: array[ServiceKind, bool]
    proc settle(d: var Dispatcher) =
      for g in d.takeAll():
        case g.dest.kind
        of peClient:
          if g.tag == TReply:
            let key = (int(uint8(g.dest.client)), uint32(g.f[0]))
            if key in owed: owed.excl key
            else:
              check g.f[1] != uint64(ord(stOk)) and g.f[1] != uint64(ord(stTimeout)),
                "a reply for a request nobody is owed (or a second reply)"
        of peServer:
          if g.tag == TRequest: inflightIds.add (g.f[0], g.dest.service)
    for step in 0 ..< 300:
      case rnd(10)
      of 0:
        var id: ClientId
        var allowed: set[ServiceKind]
        for s in ServiceKind:
          if rnd(2) == 0: allowed.incl s
        if d.addClient(allowed, RequestClass(rnd(4)), id): ids.add id
      of 1:
        let s = ServiceKind(rnd(4))
        if not up[s]: up[s] = d.addServer(s)
        elif rnd(4) == 0:
          d.removeServer(s)
          up[s] = false
          d.settle()
          # every request to that service was answered with unavailable
          inflightIds = @[]
      of 2, 3, 4, 5:
        if ids.len > 0:
          let c = ids[rnd(ids.len)]
          let s = rnd(4)
          let corr = nextCorr
          inc nextCorr
          let before = d.stats.accepted
          d.onMessage(clientPeer(c), callMsg(corr, uint64(s), uint64(rnd(0x1000000)), uint64(rnd(4)), [byte 1]), now)
          if d.stats.accepted > before: owed.incl (int(uint8(c)), corr)
          d.settle()
      of 6:
        if inflightIds.len > 0:
          let k = rnd(inflightIds.len)
          let (dc, s) = inflightIds[k]
          inflightIds.del k
          d.onMessage(serverPeer(s), answerMsg(dc, 0), now)
          d.settle()
      of 7:
        # hostile answer: random id, random server
        d.onMessage(serverPeer(ServiceKind(rnd(4))), answerMsg(uint64(rnd(100000)), 0), now)
        d.settle()
      of 8:
        now += uint64(rnd(400))
        d.tick(now)
        d.settle()
      else:
        if ids.len > 0 and rnd(3) == 0:
          let k = rnd(ids.len)
          let c = ids[k]
          ids.del k
          d.removeClient(c)
          var gone: seq[(int, uint32)]
          for key in owed:
            if key[0] == int(uint8(c)): gone.add key
          for key in gone: owed.excl key
      d.checkInvariants()
    # drain: stop every server; every request still owed must now be answered
    for s in ServiceKind:
      if up[s]: d.removeServer(s)
    d.settle()
    check owed.len == 0, "round " & $round & ": " & $owed.len & " requests never got a reply"
    d.checkInvariants()

if failures == 0: echo "PASS: test_dispatch2"
else:
  echo failures, " failure(s)"
  quit(1)
