# SPDX-License-Identifier: GPL-2.0
## The audio server (V10): a ring-3 program that holds the speaker (grant sound) and plays for others behind the dispatcher
## (grant serve-audio), all of them at once (mixer.nim). A program opens a session through the dispatcher and then talks to
## this server directly (audio_wire.nim).
##
## It never waits for a program, and keeps nothing a program could run out of: samples are copied into the session's own
## queue at once and the lent buffer goes back. It asks the kernel how big a lent buffer is before it touches it.
##
## Time: the speaker gets blocks of 23 ms, and `Ahead` of them wait there, so this server may be late by about 70 ms before
## there is a gap, and a new sound starts at most about 90 ms after it was sent. While something plays it wakes every tick;
## otherwise it sleeps until a message comes.
import nimix_common
import nimix_entry
import nimixos/dispatch_api
import audio_wire, mixer

const Root = currentSourcePath()[0 .. ^("servers/audio/audio_server_elf.nim".len + 1)]
{.passC: "-I" & Root & "libnimix".}
{.compile: "speaker.c".}

proc speakerOpen(blockBytes: cint): pointer {.importc, cdecl.}
proc speakerPlay(blockBytes: cint): cint {.importc, cdecl.}
proc speakerQueued(): cint {.importc, cdecl.}
proc speakerEnd(): cint {.importc, cdecl.}
proc nimixBufSize(h: uint32; write: cint): cint {.importc, cdecl.}
proc nimixBufMap(h: uint32): pointer {.importc, cdecl.}
proc nimixBufReturn(h: uint32): cint {.importc, cdecl.}
proc nimixBufClose(h: uint32): cint {.importc, cdecl.}

const
  BlockFrames = 1024
  BlockBytes = BlockFrames * FrameBytes
  Ahead = 4                              ## blocks waiting at the speaker
  Turn = 8                               ## requests served from one session before the others get their turn
  KindBuffer = 1'u32                     ## Info.kind of a buffer (0 = any other handle)
  SoundWait = -2                         ## nimix_sound.h: not now, try again a little later

type
  Session = object
    h: uint32                            ## its channel; 0 = closed
    id: uint32                           ## the dispatcher's number for it; 0 = this place is free
      ## h = 0 with an id: the program closed it, and the dispatcher has still to be told (it counts a program's sessions)
  SpeakerState = enum
    ssSilent       ## nothing is queued at the speaker
    ssPlaying
    ssEnding       ## the last block, silence, is queued
    ssBroken       ## the device failed; it stays off until reboot
  Block = array[BlockFrames, Frame]

var
  gMixer: Mixer
  gSessions: array[MaxStreams, Session]  ## session i plays as stream i
  gBlock: ptr Block                      ## the speaker's buffer
  gSpeaker: SpeakerState

# ── the speaker ───────────────────────────────────────────────────────────────

proc broken() =
  if gSpeaker != ssBroken: write("audio_server: the sound device failed\n")
  gSpeaker = ssBroken
  for i in 0 ..< MaxStreams: gMixer.drop(i)

proc playBlock(): bool =
  if speakerPlay(BlockBytes) == 0: return true
  broken()                               # it had room (we asked), so this is not "wait"

proc feed() =
  ## Keep the speaker supplied; when nobody has anything left, end with a block of silence (the device can drop the last).
  if gSpeaker == ssBroken or (gSpeaker == ssSilent and not gMixer.anyWaiting): return
  var queued = int(speakerQueued())
  if queued < 0:
    broken(); return
  while queued < Ahead and gMixer.anyWaiting:
    gMixer.mix(gBlock[])
    if not playBlock(): return
    gSpeaker = ssPlaying
    inc queued
  case gSpeaker
  of ssPlaying:
    if queued <= 1:
      gMixer.mix(gBlock[])               # nobody has anything: silence
      if playBlock(): gSpeaker = ssEnding
  of ssEnding:
    let e = speakerEnd()
    if e == 0: gSpeaker = ssSilent
    elif e != SoundWait: broken()
  of ssSilent, ssBroken: discard

# ── the programs ──────────────────────────────────────────────────────────────

proc giveBack(info: Info; i: int) =
  ## Whatever came with a message goes back or is closed, so that nobody can fill our tables.
  if info.kind[i] == KindBuffer:
    if nimixBufReturn(info.got[i]) != 0: discard nimixBufClose(info.got[i])   # it was given or shared, not lent
  else: discard nimixHandleClose(info.got[i])

proc serve(stream: StreamId; q: Request; buffer: uint32): Reply =
  result = Reply(corr: q.corr)
  case q.op
  of aoPlay:
    if gSpeaker == ssBroken: result.status = asNoSound
    else:
      let size = if buffer == 0: 0 else: int(nimixBufSize(buffer, 0))
      let mem = if size > 0: nimixBufMap(buffer) else: nil
      if mem.isNil or uint64(q.value) > uint64(size): result.status = asBadRequest
      else:
        let frames = cast[ptr UncheckedArray[Frame]](mem)
        result.taken = uint32(FrameBytes * gMixer.add(stream, frames.toOpenArray(0, int(q.value) div FrameBytes - 1)))
  of aoVolume: gMixer.setVolume(stream, Volume(q.value))
  of aoStop: gMixer.drop(stream)
  of aoAsk: discard
  result.waiting = uint32(FrameBytes * gMixer.waiting(stream))

proc readSession(stream: StreamId; h: uint32): bool =
  ## Serve what is waiting on one session; false when the session is over.
  for _ in 0 ..< Turn:
    let st = nimixChanStatus(h)
    if st < 0: return false
    if (st and 1) == 0: return (st and 2) == 0      # nothing waiting; bit 1: the program is gone
    var buf: array[256, byte]
    var info: Info
    if readRaw(h, buf, info) != 0: return false
    let handles = min(int(info.nGot), 4)
    var q: Request
    var rep: Reply
    if decodeRequest(buf.toOpenArray(0, int(info.n) - 1), q) and
       handles == ord(q.op.needsBuffer) and (handles == 0 or info.kind[0] == KindBuffer):
      rep = serve(stream, q, if handles == 1: info.got[0] else: 0)
    else:
      rep = Reply(corr: q.corr, status: asBadRequest)
    for i in 0 ..< handles: giveBack(info, i)       # before the answer, so that the program can use its buffer when it sees it
    let len = encodeReply(buf, rep)
    if writeRaw(h, buf.toOpenArray(0, len - 1)) != 0: return false   # it does not read its answers: end it, never wait for it
  true

proc endSession(i: StreamId) =
  if gSessions[i].h != 0:
    discard nimixHandleClose(gSessions[i].h)
    gSessions[i].h = 0
    gMixer.close(i)

proc readDispatcher(): bool =
  ## New and revoked sessions. False when the dispatcher is gone.
  while true:
    let st = nimixChanStatus(NimixBootstrap)
    if st < 0: return false
    if (st and 1) == 0: return (st and 2) == 0
    var m: Msg
    if not readMsg(NimixBootstrap, m): return false
    case m.kind
    of mkSessionOpen:
      var placed = false
      if m.handle != 0:
        for i in 0 ..< MaxStreams:
          if gSessions[i].id == 0:
            gSessions[i] = Session(h: m.handle, id: m.session)
            gMixer.reset(i)
            placed = true
            break
      if not placed:
        discard nimixHandleClose(m.handle)     # the program sees its session closed
        # if this message is lost, the session counts for the program until it ends: no harm to anybody else
        discard sessionClosed(NimixBootstrap, m.session)
    of mkSessionRevoked:
      for i in 0 ..< MaxStreams:
        if gSessions[i].id == m.session:
          endSession(i)
          gSessions[i] = Session()
    of mkRequest:
      discard answer(NimixBootstrap, m.corr, uint32(ord(asBadRequest)), [])   # sound needs a session: a call cannot carry a buffer
    of mkBad, mkReply, mkOpened: write("audio_server: unexpected message from the dispatcher\n")

proc appMain*() {.exportc.} =
  nimixAppInit()
  gBlock = cast[ptr Block](speakerOpen(BlockBytes))
  if gBlock.isNil:
    write("audio_server: no speaker\n")
    nimixExit(3)
  write("audio_server: ready\n")
  while true:
    var items: array[MaxStreams + 1, WaitItem]
    items[0] = WaitItem(h: NimixBootstrap)
    var k = 1
    var ticks = 0xFFFF_FFFF'u32                    # for ever, unless something plays or has to be said again
    for s in gSessions:
      if s.h != 0:
        items[k] = WaitItem(h: s.h); inc k
      elif s.id != 0: ticks = 5
    if gSpeaker in {ssPlaying, ssEnding}: ticks = 1
    discard nimixWait(addr items[0], cint(k), ticks)
    if not readDispatcher(): break
    feed()                                         # first: the programs' requests can take a while
    for i in 0 ..< MaxStreams:
      if gSessions[i].h != 0 and not readSession(i, gSessions[i].h): endSession(i)
      if gSessions[i].h == 0 and gSessions[i].id != 0 and sessionClosed(NimixBootstrap, gSessions[i].id) == 0:
        gSessions[i] = Session()
    feed()
  write("audio_server: the dispatcher is gone, stopping\n")
  nimixExit(0)
