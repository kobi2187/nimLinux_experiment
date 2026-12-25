# SPDX-License-Identifier: GPL-2.0
## audioclient — a program that plays through the audio server, and one that attacks it (tests/qemu_devices.py, test_audio).
## Prints "audioclient: FAIL <what>" for each broken expectation.
##   audioclient low     132300 frames (3 s) of a 441 Hz square wave, 6000 loud
##   audioclient high    66000 frames of a 1002 Hz square wave, sent 4000 loud and played at half volume
##   audioclient rogue   malformed requests, wrong buffers, more sessions than allowed, a flood without reading an answer
##   audioclient loses   plays silence until its access is taken away; then nothing may work any more
##   audioclient denied  (as audiothief.elf, whose manifest has no `audio`) may not open a session
## The amplitudes are chosen so that every recorded sample tells which of the two were playing.
import nimix_common
import nimix_entry
import nimixos/dispatch_api
import nimixos/audio_api

proc nimixSleep(ticks: uint64) {.importc, cdecl.}
proc nimixBufCreate(size: cint): cint {.importc, cdecl.}
proc nimixBufMap(h: uint32): pointer {.importc, cdecl.}
proc nimixBufSeal(h: uint32): cint {.importc, cdecl.}
proc nimixBufSize(h: uint32; write: cint): cint {.importc, cdecl.}

const ChunkFrames = 2048
type Samples = ptr UncheckedArray[array[2, int16]]
var fails = 0

proc check(ok: bool; what: string) =
  if not ok:
    inc fails
    write("audioclient: FAIL " & what & "\n")

proc openPatiently(a: var Audio): bool =
  for _ in 0 ..< 300:
    if openAudio(a) == asOk: return true
    nimixSleep(2)

proc play(a: var Audio; b: uint32; mem: Samples; frames, half: int; loud: int16) =
  ## A square wave that changes sign every `half` frames. The buffer is overwritten as soon as the server has answered.
  var sent = 0
  while sent < frames:
    let n = min(ChunkFrames, frames - sent)
    for i in 0 ..< n:
      let v = if ((sent + i) div half) mod 2 == 0: loud else: -loud
      mem[i] = [v, v]
    let r = a.request(aoPlay, uint32(n * FrameBytes), b)
    if r.status != asOk:
      check false, "play was refused"; return
    if r.taken == 0: nimixSleep(3)
    sent += int(r.taken) div FrameBytes
  check a.finish == asOk, "finish"

proc rogue(b: uint32; mem: Samples) =
  var a: array[5, Audio]
  for i in 0 ..< 4: check openPatiently(a[i]), "rogue: no session"
  check openAudio(a[4]) != asOk, "rogue: a fifth session"
  check a[0].request(aoPlay, 4).status == asBadRequest, "play without a buffer"
  check a[0].request(aoPlay, 4096 * 4 + 4, b).status == asBadRequest, "more than the buffer holds"
  check a[0].request(aoPlay, 0xFFFF_FFFC'u32, b).status == asBadRequest, "far more than the buffer holds"
  check a[0].request(aoPlay, 6, b).status == asBadRequest, "half a frame"
  check a[0].request(aoAsk, 0, b).status == asBadRequest, "a buffer nobody asked for"
  check a[0].request(aoVolume, 257).status == asBadRequest, "too loud"
  check nimixBufSize(b, 1) > 0, "the buffer did not come back"
  var junk: array[200, byte]
  for i in 0 ..< junk.len: junk[i] = byte(i * 37)
  for n in 1 .. junk.len: discard writeRaw(a[1].h, junk.toOpenArray(0, n - 1))     # it may end this session for that
  for i in 0 ..< ChunkFrames: mem[i] = [0'i16, 0]
  # a full queue takes no more, and stop empties it
  var r: Reply
  for _ in 0 ..< 200:
    r = a[2].request(aoPlay, ChunkFrames * FrameBytes, b)
    if r.status != asOk or r.taken < ChunkFrames * FrameBytes: break
  check r.status == asOk and r.waiting <= SessionQueueBytes, "a full queue"
  r = a[2].request(aoStop)
  check r.status == asOk and r.waiting == 0, "stop"
  # buffers given away, and requests whose answers are never read
  var buf: array[64, byte]
  let n = encodeRequest(buf, Request(op: aoPlay, corr: 1, value: 4096))
  for round in 0 ..< 100:
    let gift = nimixBufCreate(4096)
    if gift > 0 and writeWith(a[3].h, buf.toOpenArray(0, n - 1), uint32(gift), SendMove) != 0: break
    if (round and 7) == 0: nimixSleep(1)
  a[3].closeAudio()
  check openPatiently(a[3]), "rogue: no session after closing one"
  let last = nimixBufCreate(1 shl 20)                  # and it ends with a buffer lent out
  let k = encodeRequest(buf, Request(op: aoPlay, corr: 2, value: 1 shl 20))
  discard writeWith(a[3].h, buf.toOpenArray(0, k - 1), uint32(last), SendLend)

proc loses(b: uint32; mem: Samples) =
  var a: Audio
  check openPatiently(a), "loses: no session"
  for i in 0 ..< ChunkFrames: mem[i] = [0'i16, 0]
  var worked = 0
  for _ in 0 ..< 1500:
    let r = a.request(aoPlay, ChunkFrames * FrameBytes, b)
    if r.status != asOk: break
    inc worked
    nimixSleep(1)
  check worked > 5, "loses: it never worked"
  check a.request(aoAsk).status == asUnavailable, "loses: the session still answers"
  check openAudio(a) == asDenied, "loses: a new session"

proc appMain*() {.exportc.} =
  nimixAppInit()
  var arg: array[16, char]
  let argLen = nimixGetArgs(addr arg[0], 15)
  proc mode(s: string): bool =
    if argLen < s.len: return false
    for i in 0 ..< s.len:
      if arg[i] != s[i]: return false
    true
  let b = nimixBufCreate(cint(4096 * FrameBytes))
  let mem = cast[Samples](nimixBufMap(uint32(b)))
  if b <= 0 or mem.isNil:
    write("audioclient: FAIL no buffer\n"); nimixExit(1)
  var a: Audio
  if mode("low"):
    check openPatiently(a), "low: no session"
    a.play(uint32(b), mem, 132300, 50, 6000)
  elif mode("high"):
    check openPatiently(a), "high: no session"
    check a.request(aoVolume, 128).status == asOk, "volume"
    a.play(uint32(b), mem, 66000, 22, 4000)
  elif mode("rogue"): rogue(uint32(b), mem)
  elif mode("loses"): loses(uint32(b), mem)
  elif mode("denied"): check openAudio(a) == asDenied, "a program without the grant got an answer"
  else: check false, "which one? low, high, rogue, loses, denied"
  write(if fails == 0: "audioclient: done\n" else: "audioclient: FAILED\n")
  nimixExit(if fails == 0: 0 else: 1)
