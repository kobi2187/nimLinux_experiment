# SPDX-License-Identifier: GPL-2.0
## Sound for Nim programs, through the audio server (grants `dispatcher` and `audio`). One request at a time.
## Samples: signed 16 bit, two channels, 44100 frames per second. Keep about 100 ms waiting at the server; when the program
## ends or closes the session, what is still waiting is not heard (`finish` waits for it).
import dispatch_api
import ../../../servers/audio/audio_wire
from ../../../servers/dispatch/dispatch_reg import skAudio
export audio_wire

type Audio* = object
  h*: uint32             ## the session; 0 = none
  corr: uint32

proc nimixSleep(ticks: uint64) {.importc, cdecl.}

const WaitTicks = 3000'u32     ## 30 s: a server that is alive answers long before

proc closeAudio*(a: var Audio) =
  if a.h != 0: discard nimixHandleClose(a.h)
  a.h = 0

proc openAudio*(a: var Audio): AudioStatus =
  ## A session with the audio server. The caller must not have other dispatcher requests waiting for an answer.
  a.closeAudio()
  inc a.corr
  case openSession(skAudio, a.corr, a.h)
  of soOpen: asOk
  of soDenied: asDenied
  of soUnavailable: asUnavailable

proc request*(a: var Audio; op: AudioOp; value = 0'u32; buffer = 0'u32; how = SendLend): Reply =
  ## One request and its answer. `buffer` is lent for the time of the request.
  result.status = asUnavailable
  if a.h == 0: return
  inc a.corr
  var buf: array[256, byte]
  let n = encodeRequest(buf, Request(op: op, corr: a.corr, value: value))
  if writeWith(a.h, buf.toOpenArray(0, n - 1), buffer, how) != 0:
    # the channel is gone, or the kernel refused the buffer: only the first means that the server is
    if (nimixChanStatus(a.h) and 2) == 0: result.status = asBadRequest
    return
  var it = WaitItem(h: a.h)
  while nimixWait(addr it, 1, WaitTicks) > 0:
    var info: Info
    if readRaw(a.h, buf, info) != 0: return                    # closed
    var r: Reply
    if decodeReply(buf.toOpenArray(0, int(info.n) - 1), r) and r.corr == a.corr: return r

proc finish*(a: var Audio): AudioStatus =
  ## Wait until everything sent has gone to the speaker.
  while true:
    let r = a.request(aoAsk)
    if r.status != asOk or r.waiting == 0: return r.status
    nimixSleep(1)
