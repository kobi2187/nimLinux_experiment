# SPDX-License-Identifier: GPL-2.0
## dispclient — a client of the dispatcher (grant dispatcher, grant files) that also tries to cheat it.
## Prints "dispclient: FAIL <what>" for each broken expectation and "dispclient: ok" at the end.
import nimix_common
import nimix_entry
import nimixos/dispatch_api

const D = NimixBootstrap
const SvcFiles = 0'u32
const SvcNet = 1'u32
var fails = 0

proc check(ok: bool; what: string) =
  if not ok:
    inc fails
    write("dispclient: FAIL " & what & "\n")

proc nextMsg(m: var Msg; ticks: uint32 = 200): bool =
  ## Wait for the next message from the dispatcher.
  var it = WaitItem(h: D)
  var spent = 0'u32
  while spent < ticks:
    if (nimixChanStatus(D) and 1) != 0 and readMsg(D, m): return true
    discard nimixWait(addr it, 1, 5)
    spent += 5
  false

proc main() =
  var m: Msg
  # 1. a plain call and its answer
  check call(D, 1, SvcFiles, 7, 2, [byte('h'), byte('i')]) == 0, "call is accepted by the channel"
  check nextMsg(m) and m.kind == mkReply and m.corr == 1 and m.status == 0, "reply to call 1"
  check m.svcStatus == 14 and m.bodyLen == 4 and m.body[1] == byte('h') and m.body[3] == byte('!'),
    "the server's answer arrives intact (not a forged one)"
  # 2. a service this program was not granted
  discard call(D, 2, SvcNet, 1, 2)
  check nextMsg(m) and m.kind == mkReply and m.corr == 2 and m.status == 3, "net is denied (status 3)"
  # 3. asking for realtime: the ceiling is normal (2); the server reports the class it was sent
  discard call(D, 3, SvcFiles, 7, 0, [byte('x')])
  check nextMsg(m) and m.kind == mkReply and m.corr == 3 and m.status == 0 and m.body[0] == 2,
    "a realtime request reaches the server as normal"
  # 4. garbage: dropped without a reply, and the dispatcher keeps working
  let junk = [byte 0xff, 0x00, 0x92, 0xc4, 0x99]
  discard writeRaw(D, junk)
  discard writeRaw(D, [byte 0x96, 1, 0xa1, 0x61])
  discard call(D, 4, SvcFiles, 7, 2, [byte('z')])
  check nextMsg(m) and m.kind == mkReply and m.corr == 4 and m.status == 0, "still served after garbage"
  # 5. a flood: more requests than the quota allows; every one is answered exactly once
  const Flood = 24
  var sent = 0
  for i in 0 ..< Flood:
    if call(D, uint32(100 + i), SvcFiles, 8, 3, [byte('f')]) == 0: inc sent
  var seen: array[Flood, int]
  var ok, refused = 0
  var got = 0
  while got < sent and nextMsg(m, 300):
    if m.kind == mkReply and m.corr >= 100 and m.corr < 100 + Flood:
      inc seen[int(m.corr - 100)]
      inc got
      if m.status == 0:
        inc ok
        check m.body[1] == byte('f') and m.body[2] == byte('!'), "flood answer is the server's"
      elif m.status == 7: inc refused
      else: check false, "unexpected status in the flood"
    else: check false, "a reply nobody asked for arrived"
  for i in 0 ..< Flood:
    check seen[i] <= 1, "a request was answered twice"
  check got == sent and ok >= 8, "every request of the flood was answered once (ok=" & $ok & " refused=" & $refused & ")"
  # 6. a session: a direct channel to the file server
  check open(D, 200, SvcFiles, 2) == 0, "open is accepted by the channel"
  check nextMsg(m) and m.kind == mkOpened and m.corr == 200 and m.status == 0 and m.handle != 0,
    "the session arrives with a channel end"
  let sess = m.handle
  check writeRaw(sess, [byte('s'), byte('e'), byte('s')]) == 0, "write on the session"
  var echoed = false
  var it = WaitItem(h: sess)
  var buf: array[64, byte]
  var info: Info
  for tries in 0 ..< 40:
    if (nimixChanStatus(sess) and 1) != 0 and readRaw(sess, buf, info) == 0:
      echoed = int(info.n) >= 5 and buf[1] == byte('s') and buf[4] == byte('!')
      break
    discard nimixWait(addr it, 1, 5)
  check echoed, "the file server answers on the session directly"
  # the server saw our identity from the kernel's badge, not from our bytes
  check echoed and buf[0] != 0, "the server saw a badge"
  # 7. a session for a service we may not use
  discard open(D, 201, SvcNet, 2)
  check nextMsg(m) and m.kind == mkOpened and m.status == 3 and m.handle == 0, "no session for net"
  # 8. reusing a live correlation id is refused (op 8 is slow: the first is not answered yet)
  discard call(D, 300, SvcFiles, 8, 2, [byte('a')])
  discard call(D, 300, SvcFiles, 8, 2, [byte('b')])
  var statuses: array[2, uint32]
  var k = 0
  while k < 2 and nextMsg(m): statuses[k] = m.status; inc k
  check (statuses[0] == 1 and statuses[1] == 0) or (statuses[0] == 0 and statuses[1] == 1),
    "the second use of a live correlation id is refused (status 1)"
  # 9. stop the server (op 0xFFFF)
  discard call(D, 999, SvcFiles, 0xFFFF, 2)
  discard nextMsg(m)
  if fails == 0: write("dispclient: ok\n") else: write("dispclient: FAILED\n")

proc appMain*() {.exportc.} =
  nimixAppInit()
  main()
  nimixExit(if fails == 0: 0 else: 1)
