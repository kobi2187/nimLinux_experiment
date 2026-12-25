# SPDX-License-Identifier: GPL-2.0
## The speaker's device module, behind the sound port (ipc/ports/sound_port.nim). When the holder lets go, what it had
## queued is dropped: the next holder starts with silence and an empty queue.
import ../buffers/kbuffers
import ../ports/kports
import ../../drivers/virtio/virtio_snd
import ../../ipc/ports/port
import ../../ipc/ports/sound_port

const FrameBytes = SndChannels * SndSampleBytes

proc soundHandler(ctx: pointer; req: PortMsg; rep: var PortMsg) {.nimcall.} =
  ## Reached only through the sound port, in its single holder's own system call: the handle is the right.
  var op: SoundOp
  let s = soundOpOf(req, op)
  if s != psOk: rep.status = s; return
  if not gSnd.ready: rep.status = psNoDevice; return
  case op                                           # exhaustive: a new SoundOp will not compile until handled
  of soInfo:
    putPayload(rep, SoundInfoWire(rate: SndSampleRate, channels: SndChannels, sampleBytes: SndSampleBytes,
                                  blockBytes: SndPeriodBytes, maxQueued: uint32(MaxTxReqs)))
  of soPlay:
    var q: SoundPlayWire
    if not getPayload(req, q): rep.status = psBadArg; return
    var base: uint64
    var size: int
    if not kbufReadable(q.handle, base, size): rep.status = psBadArg; return
    let ok = checkSoundPlay(q, FrameBytes, SndPeriodBytes, uint64(size))
    if ok != psOk: rep.status = ok; return
    if not virtioSndPlay(cast[pointer](base + uint64(q.offset)), q.bytes): rep.status = psFull
  of soQueued:
    discard virtioSndTxDrain()                      # the count is read just below
    putPayload(rep, SoundQueuedWire(blocks: uint32(virtioSndInFlight())))
  of soEnd:
    discard virtioSndTxDrain()                      # the count is read just below
    if virtioSndInFlight() > 1: rep.status = psBusy
    elif not virtioSndFinish(): rep.status = psIoError

proc released() {.nimcall.} =
  if virtioSndInFlight() > 0: discard virtioSndFinish()     # it logs what failed, and nobody is left to tell

proc soundInit*() = kportInstallModule(pkSound, soundHandler, released)
