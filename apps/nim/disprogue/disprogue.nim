# SPDX-License-Identifier: GPL-2.0
## disprogue — a hostile server (grant serve-net). It is the network server, so no file request is ever
## sent to it, yet it answers file requests it has never seen: it floods forged Answers with every
## correlation id it can guess, and closes sessions that are not its own. The dispatcher must drop all of
## it (counted as forged or late), and no client may receive any of it. Runs for about 3 seconds.
import nimix_common
import nimix_entry
import nimixos/dispatch_api

proc appMain*() {.exportc.} =
  nimixAppInit()
  write("disprogue: attacking\n")
  var rounds = 0
  while rounds < 300:
    # The queue to the dispatcher holds 16 messages, so each round sends 16 guesses, walking through
    # generation 1..6 of slots 0..15 (a correlation id is generation * 256 + slot).
    let gen = 1'u32 + uint32(rounds mod 6)
    for slot in 0'u32 ..< 16'u32:
      discard answer(NimixBootstrap, gen * 256 + slot, 666, [byte('F'), byte('O'), byte('R'), byte('G'), byte('E'), byte('D')])
    discard sessionClosed(NimixBootstrap, gen * 256 + uint32(rounds mod 32))
    var m: Msg
    while (nimixChanStatus(NimixBootstrap) and 1) != 0 and readMsg(NimixBootstrap, m): discard
    # give the dispatcher time; a write may be refused when its queue is full: that is the point
    var it = WaitItem(h: NimixBootstrap)
    discard nimixWait(addr it, 1, 1)
    inc rounds
  write("disprogue: done\n")
  nimixExit(0)
