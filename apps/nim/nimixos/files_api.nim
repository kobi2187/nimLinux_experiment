# SPDX-License-Identifier: GPL-2.0
## Files for Nim programs, through the file server (grants `dispatcher` and `files`). One request at a time.
## Every call answers with a FileStatus; fsUnavailable means there is no file server, or it died.
import dispatch_api
import ../../../servers/files/file_wire
import ../../../servers/dispatch/dispatch_reg
export file_wire

type
  Files* = object
    h*: uint32             ## the session; 0 = none
    corr: uint32

const
  WaitTicks = 3000'u32     ## 30 s: a server that is alive answers long before

proc closeFiles*(f: var Files) =
  if f.h != 0: discard nimixHandleClose(f.h)
  f.h = 0

proc openFiles*(f: var Files): FileStatus =
  ## A session with the file server. The caller must not have other dispatcher requests waiting for an answer.
  f.closeFiles()
  inc f.corr
  case openSession(skFiles, f.corr, f.h)
  of soOpen: fsOk
  of soDenied: fsDenied
  of soUnavailable: fsUnavailable

proc request*(f: var Files; op: FileOp; path: openArray[char]; buffer: uint32 = 0; at = 0'u32; len = 0'u32;
              how = SendLend): Reply =
  ## One request and its answer. `buffer` is lent for the time of the request.
  result.status = fsUnavailable
  if f.h == 0: return
  inc f.corr
  var buf: array[256, byte]
  let n = encodeRequest(buf, op, f.corr, path, at, len)
  if n == 0:
    result.status = fsBadPath; return
  if writeWith(f.h, buf.toOpenArray(0, n - 1), buffer, how) != 0:
    # the channel is gone, or the kernel refused the buffer: only the first means that the server is
    if (nimixChanStatus(f.h) and 2) == 0: result.status = fsBadRequest
    return
  var it = WaitItem(h: f.h)
  while nimixWait(addr it, 1, WaitTicks) > 0:
    var info: Info
    if readRaw(f.h, buf, info) != 0: return                    # closed
    var r: Reply
    if decodeReply(buf.toOpenArray(0, int(info.n) - 1), r) and r.corr == f.corr: return r
