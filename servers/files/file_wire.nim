# SPDX-License-Identifier: GPL-2.0
## What a program and the file server say to each other, on a session the dispatcher opened (docs in dispatch2.nim).
## MsgPack arrays, read strictly (servers/dispatch/mp_strict.nim). One shape for every request and one for every reply:
##   request [op, corr, path, at, len]            reply [corr, status, kind, count, size]
## File contents never travel in a message: a request that needs them LENDS one buffer, and the server gives it back
## before it replies.
##
##   op          buffer               at / len                    reply
##   stat        -                    0 / 0                       kind, size
##   read        server writes it     first byte / 0              count = bytes put in the buffer, size = of the file
##   list        server writes it     first entry / 0             count = bytes put in, size = entry to go on from (0 = done)
##   replace     server reads it      0 / bytes to write          the file is created, or emptied first
##   append      server reads it      0 / bytes to write          the file is created if missing
##   makeFolder  -                    0 / 0
##   remove      -                    0 / 0                       a file or an empty folder
##
## A list puts one array per entry in the buffer, back to back: [kind, size, name].
import ../dispatch/mp_strict
import file_path

type
  FileOp* = enum
    foStat = 1, foRead, foList, foReplace, foAppend, foMakeFolder, foRemove

  FileStatus* = enum
    fsOk
    fsNotFound
    fsDenied           ## outside the folders this program may use this way (said the same whether it exists or not)
    fsBadPath          ## not a path this system accepts (see file_path.nim)
    fsBadRequest       ## malformed, or the buffer is missing, too small or not usable this way
    fsWrongKind        ## a folder where a file is needed, or the other way round
    fsExists
    fsNotEmpty         ## a folder with something in it, or a read-only file
    fsNoSpace
    fsDiskError
    fsUnavailable      ## never sent: the client's own word for "there is no file server, or it died"

  FileKind* = enum
    fkNone, fkFile, fkFolder

  Request* = object
    op*: FileOp
    corr*: uint32
    pathLen*: int
    path*: array[MaxPathBytes, char]        ## as sent, not checked yet
    at*, len*: uint32

  Reply* = object
    corr*: uint32
    status*: FileStatus
    kind*: FileKind
    count*, size*: uint32

  Entry* = object
    kind*: FileKind
    size*: uint32
    nameLen*: int
    name*: array[255, char]

func needsBuffer*(op: FileOp): bool =
  case op
  of foRead, foList, foReplace, foAppend: true
  of foStat, foMakeFolder, foRemove: false

func fillsBuffer*(op: FileOp): bool =
  ## The server writes into the lent buffer (so the program must have been able to).
  case op
  of foRead, foList: true
  of foStat, foReplace, foAppend, foMakeFolder, foRemove: false

const U32 = 0xffff_ffff'u64

proc encodeRequest*(buf: var openArray[byte]; op: FileOp; corr: uint32; path: openArray[char]; at, len: uint32): int =
  ## Bytes written, or 0 if it does not fit.
  if path.len > MaxPathBytes: return 0
  var w = initWriter(buf)
  w.arrayHeader(5)
  w.putUint(uint64(ord(op))); w.putUint(corr)
  w.putBin(path.toOpenArrayByte(0, path.len - 1))
  w.putUint(at); w.putUint(len)
  if w.ok: w.len else: 0

proc decodeRequest*(data: openArray[byte]; q: var Request): bool =
  ## False on any deviation. `corr` is filled in when it could be read, so that a refusal can name the request.
  q = Request(op: foStat)
  var r = initReader(data)
  r.arrayOf(5)
  let op = r.uintv(uint64(ord(high(FileOp))))
  let corr = uint32(r.uintv(U32))
  if r.ok: q.corr = corr
  var start, n: int
  r.binv(MaxPathBytes, start, n)
  q.at = uint32(r.uintv(U32)); q.len = uint32(r.uintv(U32))
  if not r.finished or op < uint64(ord(low(FileOp))): return false
  q.op = FileOp(op)
  q.pathLen = n
  for i in 0 ..< n: q.path[i] = char(data[start + i])
  true

proc encodeReply*(buf: var openArray[byte]; r: Reply): int =
  doAssert r.status != fsUnavailable, "fsUnavailable is the client's word, a server never says it"
  var w = initWriter(buf)
  w.arrayHeader(5)
  w.putUint(r.corr); w.putUint(uint64(ord(r.status))); w.putUint(uint64(ord(r.kind)))
  w.putUint(r.count); w.putUint(r.size)
  if w.ok: w.len else: 0

proc decodeReply*(data: openArray[byte]; q: var Reply): bool =
  var r = initReader(data)
  r.arrayOf(5)
  let corr = r.uintv(U32)
  let status = r.uintv(uint64(ord(fsDiskError)))
  let kind = r.uintv(uint64(ord(high(FileKind))))
  let count = r.uintv(U32)
  let size = r.uintv(U32)
  if not r.finished: return false
  q = Reply(corr: uint32(corr), status: FileStatus(status), kind: FileKind(kind), count: uint32(count), size: uint32(size))
  true

proc encodeEntry*(buf: var openArray[byte]; kind: FileKind; size: uint32; name: openArray[char]): int =
  ## One list entry; 0 if it does not fit.
  var w = initWriter(buf)
  w.arrayHeader(3)
  w.putUint(uint64(ord(kind))); w.putUint(size)
  w.putBin(name.toOpenArrayByte(0, name.len - 1))
  if w.ok: w.len else: 0

proc decodeEntry*(data: openArray[byte]; e: var Entry): int =
  ## The entry at the start of data and how many bytes it took; 0 when there is none or it is malformed.
  var r = initReader(data)
  r.arrayOf(3)
  let kind = r.uintv(uint64(ord(high(FileKind))))
  let size = r.uintv(U32)
  var start, n: int
  r.binv(e.name.len, start, n)
  if not r.ok: return 0
  e.kind = FileKind(kind); e.size = uint32(size); e.nameLen = n
  for i in 0 ..< n: e.name[i] = char(data[start + i])
  start + n
