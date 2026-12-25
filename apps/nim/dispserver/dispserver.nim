# SPDX-License-Identifier: GPL-2.0
## dispserver — a test file service behind the dispatcher (grant serve-files). It answers each request
## with  [class byte] ++ body ++ '!'  and svcStatus = op * 2, and echoes anything written on a session
## channel with '!' appended. Op 8 is slow (2 ticks), so that requests stay in flight. It stops when it gets op 0xFFFF.
import nimix_common
import nimix_entry
import nimixos/dispatch_api

proc nimixSleep(ticks: uint64) {.importc, cdecl.}

proc appMain*() {.exportc.} =
  nimixAppInit()
  write("dispserver: ready\n")
  var sess, ids: array[4, uint32]
  var running = true
  while running:
    var items: array[5, WaitItem]
    items[0] = WaitItem(h: NimixBootstrap)
    var n = 1
    for i in 0 ..< 4:
      if sess[i] != 0:
        items[n] = WaitItem(h: sess[i]); inc n
    discard nimixWait(addr items[0], n.cint, 50)
    var m: Msg
    while (nimixChanStatus(NimixBootstrap) and 1) != 0 and readMsg(NimixBootstrap, m):
      case m.kind
      of mkRequest:
        if m.op == 0xFFFF'u32: running = false
        if m.op == 8: nimixSleep(2)      # a slow service: requests stay in flight long enough to be forged at
        var reply: array[161, byte]
        reply[0] = byte(m.class)
        for i in 0 ..< m.bodyLen: reply[1 + i] = m.body[i]
        reply[1 + m.bodyLen] = byte('!')
        discard answer(NimixBootstrap, m.corr, m.op * 2, reply.toOpenArray(0, min(1 + m.bodyLen, 159)))
      of mkSessionOpen:
        var placed = false
        for i in 0 ..< 4:
          if sess[i] == 0 and m.handle != 0:
            sess[i] = m.handle; ids[i] = m.session
            placed = true
            break
        if not placed and m.handle != 0: discard nimixHandleClose(m.handle)
      of mkSessionRevoked:
        for i in 0 ..< 4:
          if sess[i] != 0 and ids[i] == m.session: discard nimixHandleClose(sess[i]); sess[i] = 0
      of mkBad, mkReply, mkOpened: write("dispserver: unexpected message\n")
    for i in 0 ..< 4:
      if sess[i] == 0: continue
      var buf: array[64, byte]
      var info: Info
      var got = 0
      if (nimixChanStatus(sess[i]) and 1) != 0:
        # echo with '!' and the badge the kernel stamped (the client's id + 1)
        var tmp: array[256, byte]
        var inf: Info
        if readRaw(sess[i], tmp, inf) >= 0:
          buf[0] = byte(inf.badge)
          for k in 0 ..< min(int(inf.n), 60): buf[1 + k] = tmp[k]
          buf[1 + min(int(inf.n), 60)] = byte('!')
          got = 2 + min(int(inf.n), 60)
          discard writeRaw(sess[i], buf.toOpenArray(0, got - 1))
      elif (nimixChanStatus(sess[i]) and 2) != 0:
        discard nimixHandleClose(sess[i]); sess[i] = 0
        discard sessionClosed(NimixBootstrap, ids[i])      # a test server: if it is lost, only the count is wrong
  write("dispserver: stopped\n")
  nimixExit(0)
