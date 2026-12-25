# SPDX-License-Identifier: GPL-2.0
## Adds the sound of several programs together (V10). Pure, static arrays, no allocation: host-tested (tests/test_audio.nim).
## Each stream has a queue of its own with a fixed size, so a program can fill only its own.
## Samples are signed 16 bit, two per frame (left, right). A sum that does not fit is cut off at the loudest value.

const
  MaxStreams* = 16
  QueueFrames* = 8192              ## per stream: 186 ms at 44100 Hz, 32 KB
  FrameBytes* = 4
  FullVolume* = 256

type
  StreamId* = range[0 .. MaxStreams - 1]
  Volume* = range[0 .. FullVolume]
  Frame* = array[2, int16]

  Stream = object
    used: bool
    volume: Volume
    head, count: int
    q: array[QueueFrames, Frame]

  Mixer* = object
    streams: array[MaxStreams, Stream]

proc reset*(m: var Mixer; s: StreamId) =
  ## A new, empty stream at full volume; also how one ends: what it still had queued is never heard.
  m.streams[s].used = true
  m.streams[s].volume = FullVolume
  m.streams[s].head = 0
  m.streams[s].count = 0

proc close*(m: var Mixer; s: StreamId) =
  m.reset(s)
  m.streams[s].used = false

proc setVolume*(m: var Mixer; s: StreamId; v: Volume) = m.streams[s].volume = v   ## also for what is already queued

proc drop*(m: var Mixer; s: StreamId) = m.streams[s].count = 0                    ## forget what is queued

proc waiting*(m: Mixer; s: StreamId): int = m.streams[s].count                    ## frames

proc anyWaiting*(m: Mixer): bool =
  for k in 0 ..< MaxStreams:
    if m.streams[k].count > 0: return true

proc add*(m: var Mixer; s: StreamId; frames: openArray[Frame]): int =
  ## Queue as many as there is room for, from the first on; how many that was.
  doAssert m.streams[s].used, "sound for a stream nobody opened"
  result = min(frames.len, QueueFrames - m.streams[s].count)
  for i in 0 ..< result:
    m.streams[s].q[(m.streams[s].head + m.streams[s].count + i) mod QueueFrames] = frames[i]
  m.streams[s].count += result

proc mix*(m: var Mixer; dst: var openArray[Frame]) =
  ## The next dst.len frames of everybody together. A stream that has fewer is silent for the rest.
  for i in 0 ..< dst.len:
    var sum: array[2, int32]
    for k in 0 ..< MaxStreams:                   # by index: `for s in` could copy a whole queue
      if i < m.streams[k].count:
        let f = m.streams[k].q[(m.streams[k].head + i) mod QueueFrames]
        for c in 0 .. 1: sum[c] += int32(f[c]) * int32(m.streams[k].volume) div FullVolume
    for c in 0 .. 1: dst[i][c] = int16(clamp(sum[c], -32768'i32, 32767'i32))
  for s in m.streams.mitems:
    let n = min(s.count, dst.len)
    s.head = (s.head + n) mod QueueFrames
    s.count -= n

proc checkInvariants*(m: Mixer): string =
  for s in m.streams.items:
    if s.count notin 0 .. QueueFrames: return "a stream has more queued than its queue holds"
    if s.head notin 0 ..< QueueFrames: return "a stream reads outside its queue"
    if not s.used and s.count != 0: return "sound is queued for a stream nobody has open"
