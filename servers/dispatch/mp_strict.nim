# SPDX-License-Identifier: GPL-2.0
## Strict MsgPack for the control plane: a reader for UNTRUSTED bytes and a writer into a fixed buffer.
##
## Why not msgpack4nim: it checks the shape of a message with `assert`, which is a fatal Defect under
## --panics:on, so one malformed message from an app would kill the dispatcher (found 2026-10-25). Here a
## deviation is a value (`r.ok == false`), never an exception, and nothing allocates. The bytes are
## ordinary MsgPack: tests/test_dispatch2.nim cross-checks both directions against msgpack4nim.
##
## Accepted: fixarray (the message), positive fixint / uint8 / uint16 / uint32 / uint64 (numbers, any
## valid width, range-checked against the field's maximum), bin8 (a byte string up to 255 bytes).
## Everything else is a deviation. The writer always emits the shortest form.

type
  Reader* = object
    p: ptr UncheckedArray[byte]
    n: int
    pos: int
    ok*: bool                    ## false after the first deviation; later reads return zero values

  Writer* = object
    p: ptr UncheckedArray[byte]
    cap: int
    len*: int
    ok*: bool                    ## false if the buffer was too small (the message is not usable)

proc initReader*(data: openArray[byte]): Reader =
  result.n = data.len
  result.ok = true
  if data.len > 0: result.p = cast[ptr UncheckedArray[byte]](unsafeAddr data[0])

proc fail(r: var Reader) = r.ok = false

proc take(r: var Reader; k: int): bool =
  ## Reserve k bytes; false (and a deviation) if they are not there.
  if not r.ok or k < 0 or r.n - r.pos < k:
    r.fail()
    return false
  true

proc arrayOf*(r: var Reader; count: int) =
  ## The next value must be a fixarray of exactly `count` (1..15) elements.
  doAssert count in 1 .. 15, "arrayOf: only fixarray sizes"
  if not r.take(1): return
  if r.p[r.pos] != byte(0x90 + count):
    r.fail()
    return
  inc r.pos

proc arrayAny*(r: var Reader): int =
  ## The next value must be a fixarray; returns its element count (1..15), 0 on a deviation.
  if not r.take(1): return 0
  let t = r.p[r.pos]
  if t < 0x91'u8 or t > 0x9f'u8:
    r.fail()
    return 0
  inc r.pos
  int(t - 0x90'u8)

proc uintv*(r: var Reader; maxValue: uint64): uint64 =
  ## One unsigned integer no larger than maxValue.
  if not r.take(1): return 0
  let tag = r.p[r.pos]
  var width = 0
  case tag
  of 0x00'u8 .. 0x7f'u8:
    result = tag
    inc r.pos
    if result > maxValue:
      r.fail()
      return 0
    return
  of 0xcc'u8: width = 1
  of 0xcd'u8: width = 2
  of 0xce'u8: width = 4
  of 0xcf'u8: width = 8
  else:
    r.fail()
    return 0
  if not r.take(1 + width): return 0
  var v = 0'u64
  for i in 1 .. width: v = (v shl 8) or uint64(r.p[r.pos + i])
  r.pos += 1 + width
  if v > maxValue:
    r.fail()
    return 0
  v

proc binv*(r: var Reader; maxLen: int; start, len: var int) =
  ## A bin8 of at most maxLen bytes; start/len locate it inside the input.
  start = 0
  len = 0
  if not r.take(2): return
  if r.p[r.pos] != 0xc4'u8:
    r.fail()
    return
  let l = int(r.p[r.pos + 1])
  if l > maxLen or not r.take(2 + l):
    r.fail()
    return
  start = r.pos + 2
  len = l
  r.pos += 2 + l

proc finished*(r: Reader): bool =
  ## Everything was read, nothing deviated, no trailing bytes.
  r.ok and r.pos == r.n

# ── writer ───────────────────────────────────────────────────────────────────

proc initWriter*(buf: var openArray[byte]): Writer =
  result.cap = buf.len
  result.ok = true
  if buf.len > 0: result.p = cast[ptr UncheckedArray[byte]](addr buf[0])

proc put(w: var Writer; b: byte) =
  if not w.ok or w.len >= w.cap:
    w.ok = false
    return
  w.p[w.len] = b
  inc w.len

proc arrayHeader*(w: var Writer; count: int) =
  doAssert count in 1 .. 15, "arrayHeader: only fixarray sizes"
  w.put(byte(0x90 + count))

proc putUint*(w: var Writer; v: uint64) =
  if v <= 0x7f: w.put(byte(v))
  elif v <= 0xff:
    w.put(0xcc); w.put(byte(v))
  elif v <= 0xffff:
    w.put(0xcd); w.put(byte(v shr 8)); w.put(byte(v))
  elif v <= 0xffff_ffff'u64:
    w.put(0xce)
    for s in [24, 16, 8, 0]: w.put(byte(v shr s))
  else:
    w.put(0xcf)
    for s in [56, 48, 40, 32, 24, 16, 8, 0]: w.put(byte(v shr s))

proc putBin*(w: var Writer; data: openArray[byte]) =
  if data.len > 255:
    w.ok = false
    return
  w.put(0xc4)
  w.put(byte(data.len))
  for b in data: w.put(b)
