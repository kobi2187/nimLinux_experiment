# SPDX-License-Identifier: GPL-2.0
## The audio server's pure parts: the mixer against a simple model, and the messages (servers/audio).
import std/[unittest, random, deques]
import ../servers/audio/mixer
import ../servers/audio/audio_wire

var m: Mixer          # static: too big for a stack

proc clear() =
  for s in 0 ..< MaxStreams: m.close(s)

suite "mixer":
  test "two streams are added, sample by sample, and one that ends early is silent for the rest":
    clear()
    m.reset(0); m.reset(5)
    check m.add(0, [[100'i16, -100], [200, 7], [300, 0]]) == 3
    check m.add(5, [[1'i16, 2]]) == 1
    var dst: array[4, Frame]
    m.mix(dst)
    check dst == [[101'i16, -98], [200, 7], [300, 0], [0, 0]]
    check not m.anyWaiting

  test "too loud is cut off, never wrapped, whatever the order of the streams":
    clear()
    for s in 0 .. 2: m.reset(s)
    check m.add(0, [[32767'i16, -32768], [30000, -30000]]) == 2
    check m.add(1, [[32767'i16, -32768], [30000, -30000]]) == 2
    check m.add(2, [[0'i16, 0], [-30000, 30000]]) == 2
    var dst: array[2, Frame]
    m.mix(dst)
    check dst == [[32767'i16, -32768], [30000, -30000]]

  test "all streams at the loudest fit the sum":
    clear()
    for s in 0 ..< MaxStreams:
      m.reset(s)
      check m.add(s, [[-32768'i16, 32767]]) == 1
    var dst: array[1, Frame]
    m.mix(dst)
    check dst == [[-32768'i16, 32767]]

  test "a full queue takes no more, and a new stream starts empty and at full volume":
    clear()
    m.reset(3)
    var many: array[QueueFrames + 10, Frame]
    for i in 0 ..< many.len: many[i] = [int16(i), 1]
    check m.add(3, many) == QueueFrames and m.add(3, many) == 0
    m.setVolume(3, 0)
    m.close(3)
    check m.waiting(3) == 0
    m.reset(3)
    check m.add(3, [[5'i16, 6]]) == 1
    var dst: array[1, Frame]
    m.mix(dst)
    check dst == [[5'i16, 6]]

  test "20000 random steps match a simple model":
    clear()
    var r = initRand(7)
    var q: array[MaxStreams, Deque[Frame]]
    var vol: array[MaxStreams, int]
    var open: array[MaxStreams, bool]
    var full, cut = 0
    for step in 0 ..< 20000:
      let s = r.rand(MaxStreams - 1)
      case r.rand(9)
      of 0:
        if open[s]: m.close(s) else: m.reset(s)
        open[s] = not open[s]; vol[s] = FullVolume; q[s].clear()
      of 1:
        if open[s]: vol[s] = r.rand(FullVolume); m.setVolume(s, vol[s])
      of 2:
        if open[s] and r.rand(5) == 0: m.drop(s); q[s].clear()
      of 3 .. 6:
        if open[s]:
          var f = newSeq[Frame](r.rand(3000))
          for x in f.mitems: x = [int16(r.rand(-32768 .. 32767)), int16(r.rand(-32768 .. 32767))]
          let n = m.add(s, f)
          check n == min(f.len, QueueFrames - q[s].len)
          if n < f.len: inc full
          for i in 0 ..< n: q[s].addLast f[i]
      else:
        var dst = newSeq[Frame](r.rand(1 .. 200))
        m.mix(dst)
        for i in 0 ..< dst.len:
          var sum: array[2, int]
          for k in 0 ..< MaxStreams:
            if q[k].len > 0:
              let f = q[k].popFirst()
              for c in 0 .. 1: sum[c] += int(f[c]) * vol[k] div FullVolume
          for c in 0 .. 1:
            if abs(sum[c]) > 32768: inc cut
            doAssert int(dst[i][c]) == clamp(sum[c], -32768, 32767)
      doAssert m.checkInvariants == "", m.checkInvariants
      for k in 0 ..< MaxStreams: doAssert m.waiting(k) == q[k].len
    checkpoint "full " & $full & ", cut " & $cut
    check full > 100 and cut > 1000          # the hard cases really happened

suite "audio messages":
  test "every request and reply comes back as it was":
    var buf: array[64, byte]
    for op in AudioOp:
      let v = case op
              of aoPlay: 65536'u32
              of aoVolume: 256'u32
              of aoStop, aoAsk: 0'u32
      let n = encodeRequest(buf, Request(op: op, corr: 0xFFFF_FFFF'u32, value: v))
      var q: Request
      check n > 0 and decodeRequest(buf.toOpenArray(0, n - 1), q) and q == Request(op: op, corr: 0xFFFF_FFFF'u32, value: v)
      for cutAt in 0 ..< n: check not decodeRequest(buf.toOpenArray(0, cutAt - 1), q)
    for st in [asOk, asBadRequest, asNoSound]:
      let r = Reply(corr: 9, status: st, taken: 70000, waiting: 32768)
      let n = encodeReply(buf, r)
      var q: Reply
      check n > 0 and decodeReply(buf.toOpenArray(0, n - 1), q) and q == r

  test "half a frame, nothing to play, too loud, and values that mean nothing are refused, and the refusal can name them":
    var buf: array[64, byte]
    for (op, v) in [(aoPlay, 0'u32), (aoPlay, 3'u32), (aoPlay, 4094'u32), (aoVolume, 257'u32), (aoStop, 1'u32), (aoAsk, 1'u32)]:
      let n = encodeRequest(buf, Request(op: op, corr: 77, value: v))
      var q: Request
      check not decodeRequest(buf.toOpenArray(0, n - 1), q) and q.corr == 77
    var q: Request
    check not decodeRequest([0x93'u8, 0, 1, 0], q) and not decodeRequest([0x93'u8, 5, 1, 0], q)
    var rep: Reply
    check not decodeReply([0x94'u8, 1, byte(ord(asDenied)), 0, 0], rep)

  test "random bytes never crash the reader":
    var r = initRand(3)
    for _ in 0 ..< 20000:
      var b = newSeq[byte](r.rand(0 .. 12))
      for x in b.mitems: x = byte(r.rand(255))
      var q: Request
      var p: Reply
      if decodeRequest(b, q): check q.valueOk
      discard decodeReply(b, p)
