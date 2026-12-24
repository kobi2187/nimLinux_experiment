# SPDX-License-Identifier: GPL-2.0
## The file server: a ring-3 program that holds the raw disk (grant disk) and serves files behind the dispatcher (grant
## serve-files). A program opens a session through the dispatcher and then talks to this server directly
## (file_wire.nim). It says nothing about who it is or what it may do: the session it speaks on decides.
##
## WHAT A PROGRAM MAY USE is decided here, per request, by folder rules (file_path.nim). Until the approval store exists
## (ROADMAP 14) every session gets the same rules, and they come from whoever starts this server, as its argument:
## "read:/docs change:/docs/out". Started without an argument it lets nobody touch anything.
##
## The server trusts nothing a program sends. In particular it asks the kernel how big a lent buffer is and whether it may
## be used (nimixBufSize): touching it on the program's word could kill the server for everybody.
import nimix_common
import nimix_entry
import nimixos/dispatch_api
import file_path, file_wire, fat

proc nimixBufSize(h: uint32; write: cint): cint {.importc, cdecl.}
proc nimixBufMap(h: uint32): pointer {.importc, cdecl.}
proc nimixBufReturn(h: uint32): cint {.importc, cdecl.}
proc nimixBufClose(h: uint32): cint {.importc, cdecl.}

const
  MaxSessions = 30                       ## one wait covers 32 handles: these, and the dispatcher
  Turn = 8                               ## requests served from one session before the others get their turn
  KindBuffer = 1'u32                     ## Info.kind of a buffer (0 = any other handle)

type Session = object
  h: uint32                              ## its channel; 0 = closed
  id: uint32                             ## the dispatcher's number for it; 0 = this place is free
    ## h = 0 with an id: the program closed it, and the dispatcher has still to be told (it counts a program's sessions)

var
  gRules: FolderRules
  gSessions: array[MaxSessions, Session]

proc giveBack(info: Info; i: int) =
  ## Whatever came with a message goes back or is closed, so that nobody can fill our tables.
  if info.kind[i] == KindBuffer:
    if nimixBufReturn(info.got[i]) != 0: discard nimixBufClose(info.got[i])   # it was given or shared, not lent
  else: discard nimixHandleClose(info.got[i])

proc serve(q: var Request; buffer: uint32): Reply =
  result = Reply(corr: q.corr)
  var p: FilePath
  if not parsePath(q.path.toOpenArray(0, q.pathLen - 1), p):
    result.status = fsBadPath; return
  let need = case q.op
    of foStat, foRead, foList: needRead
    of foReplace, foAppend, foMakeFolder, foRemove: needChange
  if not gRules.mayUse(p, need):
    result.status = fsDenied; return
  var size = 0
  var mem: pointer
  if q.op.needsBuffer:
    if buffer != 0: size = int(nimixBufSize(buffer, cint(ord(q.op.fillsBuffer))))
    if size > 0: mem = nimixBufMap(buffer)
    if size <= 0 or mem.isNil or uint64(q.len) > uint64(size):
      result.status = fsBadRequest; return
  # a folder where a file is needed, and the other way round, is told apart before FatFs is asked: its own answers differ
  var kind = fkNone
  var fileSize = 0'u32
  let found = fatStat(p.cstr, p.isRoot, kind, fileSize)
  if found notin {fsOk, fsNotFound}:
    result.status = found; return
  let path = p.cstr
  case q.op
  of foStat:
    result.status = found; result.kind = kind; result.size = fileSize
  of foRead:
    result.kind = kind
    result.status = if found != fsOk: found elif kind != fkFile: fsWrongKind
                    else: fatRead(path, q.at, mem, size, result.count, result.size)
  of foList:
    result.kind = kind
    result.status = if found != fsOk: found elif kind != fkFolder: fsWrongKind
                    else: fatList(path, q.at, cast[ptr UncheckedArray[byte]](mem), size, result.count, result.size)
  of foReplace, foAppend:
    result.status = if kind == fkFolder: fsWrongKind else: fatWrite(path, q.op == foAppend, mem, q.len)
  of foMakeFolder:
    result.status = fatMakeFolder(path)
  of foRemove:
    result.status = if found != fsOk: found else: fatRemove(path)
  # FatFs has written everything back when a call returns. After a disk error we cannot say that the disk is whole.
  if need == needChange and result.status != fsDiskError: filesDiskSettled()

proc readSession(h: uint32): bool =
  ## Serve what is waiting on one session; false when the session is over.
  for _ in 0 ..< Turn:
    let st = nimixChanStatus(h)
    if st < 0: return false
    if (st and 1) == 0: return (st and 2) == 0      # nothing waiting; bit 1: the program is gone
    var buf: array[256, byte]
    var info: Info
    let n = readRaw(h, buf, info)
    if n != 0: return false
    let handles = min(int(info.nGot), 4)
    var q: Request
    var rep: Reply
    if decodeRequest(buf.toOpenArray(0, int(info.n) - 1), q) and
       handles == ord(q.op.needsBuffer) and (handles == 0 or info.kind[0] == KindBuffer):
      rep = serve(q, if handles == 1: info.got[0] else: 0)
    else:
      rep = Reply(corr: q.corr, status: fsBadRequest)
    for i in 0 ..< handles: giveBack(info, i)       # before the answer, so that the program can use its buffer when it sees it
    let len = encodeReply(buf, rep)
    if writeRaw(h, buf.toOpenArray(0, len - 1)) != 0: return false   # it does not read its answers: end it, never wait for it
  true

proc readDispatcher(): bool =
  ## New sessions. False when the dispatcher is gone.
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
        for s in gSessions.mitems:
          if s.id == 0:
            s = Session(h: m.handle, id: m.session); placed = true
            break
      if not placed:
        discard nimixHandleClose(m.handle)     # the program sees its session closed
        # if this message is lost, the session counts for the program until it ends: no harm to anybody else
        discard sessionClosed(NimixBootstrap, m.session)
    of mkSessionRevoked:
      # access was taken away, or the program let go of the dispatcher: over at once. Requests still waiting are not served.
      for s in gSessions.mitems:
        if s.id == m.session:
          if s.h != 0: discard nimixHandleClose(s.h)
          s = Session()
    of mkRequest:
      discard answer(NimixBootstrap, m.corr, uint32(ord(fsBadRequest)), [])   # files need a session: a call cannot carry a buffer
    of mkBad, mkReply, mkOpened: write("files_server: unexpected message from the dispatcher\n")

proc appMain*() {.exportc.} =
  nimixAppInit()
  var args: array[256, char]
  let n = nimixGetArgs(addr args[0], args.len - 1)
  if not parseRules(args.toOpenArray(0, max(n, 0) - 1), gRules):
    write("files_server: the folder rules are wrong\n")
    nimixExit(2)
  if gRules.n == 0: write("files_server: no folder rules, so nobody may use any file\n")
  if not fatMount():
    write("files_server: no disk, or no file system on it\n")
    nimixExit(3)
  write("files_server: ready\n")
  while true:
    var items: array[MaxSessions + 1, WaitItem]
    items[0] = WaitItem(h: NimixBootstrap)
    var k = 1
    var ticks = 0xFFFF_FFFF'u32                    # for ever, unless something has to be said again
    for s in gSessions:
      if s.h != 0:
        items[k] = WaitItem(h: s.h); inc k
      elif s.id != 0: ticks = 5
    discard nimixWait(addr items[0], cint(k), ticks)
    if not readDispatcher(): break
    for s in gSessions.mitems:
      if s.h != 0 and not readSession(s.h):
        discard nimixHandleClose(s.h)
        s.h = 0
      if s.h == 0 and s.id != 0 and sessionClosed(NimixBootstrap, s.id) == 0: s = Session()
  write("files_server: the dispatcher is gone, stopping\n")
  nimixExit(0)
