# SPDX-License-Identifier: GPL-2.0
## What a program and the audio server say to each other, on a session the dispatcher opened (docs in dispatch2.nim).
## MsgPack arrays, read strictly (servers/dispatch/mp_strict.nim):
##   request [op, corr, value]          reply [corr, status, taken, waiting]     (taken and waiting in bytes)
##
##   op        buffer             value
##   play      server reads it    bytes to play from its start: signed 16 bit, two channels, 44100 frames per second
##   volume    -                  0 (silent) .. 256 (as it is), also for what is already waiting
##   stop      -                  0; what is waiting is dropped
##   ask       -                  0; only to learn `waiting`
##
## The samples never travel in the message: `play` LENDS one buffer. The server copies what fits in the session's queue
## (`taken`, which can be 0) and gives the buffer back before it replies. A program sends the rest later.
## A session that closes takes its waiting sound with it: ask until `waiting` is 0 to let a sound finish.
import ../dispatch/mp_strict
import mixer
export FrameBytes, FullVolume

const SessionQueueBytes* = QueueFrames * FrameBytes

type
  AudioOp* = enum
    aoPlay = 1, aoVolume, aoStop, aoAsk

  AudioStatus* = enum
    asOk
    asBadRequest       ## malformed, half a frame, or the buffer is missing, too small or not usable
    asNoSound          ## there is no sound device, or it failed
    asDenied           ## never sent: the client's word for "this program may not use sound"
    asUnavailable      ## never sent: the client's word for "there is no audio server, or it closed the session"

  Request* = object
    op*: AudioOp
    corr*, value*: uint32

  Reply* = object
    corr*: uint32
    status*: AudioStatus
    taken*, waiting*: uint32

func needsBuffer*(op: AudioOp): bool =
  case op
  of aoPlay: true
  of aoVolume, aoStop, aoAsk: false

func valueOk*(q: Request): bool =
  case q.op
  of aoPlay: q.value > 0 and q.value mod FrameBytes == 0
  of aoVolume: q.value <= FullVolume
  of aoStop, aoAsk: q.value == 0

const U32 = 0xffff_ffff'u64

proc encodeRequest*(buf: var openArray[byte]; q: Request): int =
  ## Bytes written, or 0 if it does not fit.
  var w = initWriter(buf)
  w.arrayHeader(3)
  w.putUint(uint64(ord(q.op))); w.putUint(q.corr); w.putUint(q.value)
  if w.ok: w.len else: 0

proc decodeRequest*(data: openArray[byte]; q: var Request): bool =
  ## False on any deviation. `corr` is filled in when it could be read, so that a refusal can name the request.
  q = Request(op: aoAsk)
  var r = initReader(data)
  r.arrayOf(3)
  let op = r.uintv(uint64(ord(high(AudioOp))))
  let corr = uint32(r.uintv(U32))
  if r.ok: q.corr = corr
  let value = uint32(r.uintv(U32))
  if not r.finished or op < uint64(ord(low(AudioOp))): return false
  q.op = AudioOp(op)
  q.value = value
  q.valueOk

proc encodeReply*(buf: var openArray[byte]; r: Reply): int =
  doAssert r.status notin {asDenied, asUnavailable}, "these are the client's words, a server never says them"
  var w = initWriter(buf)
  w.arrayHeader(4)
  w.putUint(r.corr); w.putUint(uint64(ord(r.status))); w.putUint(r.taken); w.putUint(r.waiting)
  if w.ok: w.len else: 0

proc decodeReply*(data: openArray[byte]; q: var Reply): bool =
  var r = initReader(data)
  r.arrayOf(4)
  let corr = r.uintv(U32)
  let status = r.uintv(uint64(ord(asNoSound)))
  let taken = r.uintv(U32)
  let waiting = r.uintv(U32)
  if not r.finished: return false
  q = Reply(corr: uint32(corr), status: AudioStatus(status), taken: uint32(taken), waiting: uint32(waiting))
  true
