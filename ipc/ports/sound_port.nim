# SPDX-License-Identifier: GPL-2.0
## The sound port: the speaker, for the one program that holds this port's handle.
##
## Requests (each answered): info, play, queued, end. No events. The samples never travel in the message: `play` names a
## BUFFER the caller owns, and they are copied out of it before the answer, so the caller may refill it at once and the
## device never reads a program's memory.
import port

type
  SoundOp* = enum
    soInfo           ## reply: SoundInfoWire
    soPlay           ## request: SoundPlayWire. psFull: every place is taken, try again a little later
    soQueued         ## reply: SoundQueuedWire
    soEnd            ## no payload: end of a sound. psBusy while more than one block is still waiting. The last block may
                     ## not be heard: make it silence

  SoundInfoWire* {.packed.} = object
    rate*: uint32                   ## frames per second
    channels*, sampleBytes*: uint16 ## a frame is `channels` samples of `sampleBytes` bytes, signed, little endian
    blockBytes*: uint32             ## most bytes in one play. The device plays whole blocks: fill the last with silence
    maxQueued*: uint32              ## how many blocks can wait

  SoundPlayWire* {.packed.} = object
    handle*: uint32                 ## the buffer
    offset*, bytes*: uint32         ## which part of it

  SoundQueuedWire* {.packed.} = object
    blocks*: uint32                 ## accepted and not yet played. The device can keep the last one until `end`

proc soundRequest*(op: SoundOp): PortMsg =
  PortMsg(cls: mcRequest, status: psOk, op: uint16(ord(op)))

proc soundOpOf*(m: PortMsg; op: var SoundOp): PortStatus =
  ## The operation a request names, or psBadOp / psBadArg.
  if m.cls != mcRequest: return psBadArg
  if int(m.op) > ord(high(SoundOp)): return psBadOp
  op = SoundOp(m.op)
  psOk

func checkSoundPlay*(q: SoundPlayWire; frameBytes, blockBytes: uint32; bufBytes: uint64): PortStatus =
  ## Whole frames, at most a block, inside the buffer. Written with subtractions, so that no value overflows.
  if q.bytes == 0 or q.bytes mod frameBytes != 0: return psBadArg
  if q.bytes > blockBytes: return psTooBig
  if uint64(q.bytes) > bufBytes or uint64(q.offset) > bufBytes - uint64(q.bytes): return psBadArg
  psOk
