# SPDX-License-Identifier: GPL-2.0
## filesclient — a program that uses the file server and also attacks it (tests/qemu_devices.py, test_files). The server is
## told that this program may read /docs and change /docs/out. Prints "filesclient: FAIL <what>" for each broken expectation.
##   filesclient         waits for the server, checks everything, then waits for the server to die
##   filesclient loses   works with two sessions until its access is taken away; then nothing may work any more
##   filesclient dodges  closes its dispatcher channel and tries to keep its session
##   filesclient asks    (as filesother.elf) has a session but no approval; gets one, and loses it, while it runs
##   filesclient rogue   floods the server and never reads an answer, gives buffers away, and dies in the middle of it
import nimix_common
import nimix_entry
import nimixos/dispatch_api
import nimixos/files_api

type PairReq {.packed.} = object
  size, rights0, rights1, pad: uint32
  badge0, badge1: uint64
  h0, h1: uint32

proc nimixSleep(ticks: uint64) {.importc, cdecl.}
proc nimixBufCreate(size: cint): cint {.importc, cdecl.}
proc nimixBufMap(h: uint32): pointer {.importc, cdecl.}
proc nimixBufSeal(h: uint32): cint {.importc, cdecl.}
proc nimixBufSize(h: uint32; write: cint): cint {.importc, cdecl.}
proc nimixChanPair(q: ptr PairReq): cint {.importc, cdecl.}

const Chunk = 65536
type Bytes = ptr UncheckedArray[byte]
var fails = 0

proc check(ok: bool; what: string) =
  if not ok:
    inc fails
    write("filesclient: FAIL " & what & "\n")

proc hex(v: uint32): string =
  const digits = "0123456789abcdef"
  for i in countdown(7, 0): result.add digits[int((v shr (4 * i)) and 15)]

proc rogue() =
  var sess: array[4, Files]
  for s in sess.mitems:
    for _ in 0 ..< 200:
      if openFiles(s) == fsOk: break
      nimixSleep(10)
  var buf: array[256, byte]
  for round in 0 ..< 200:
    for s in sess.mitems:
      let n = encodeRequest(buf, foStat, 1, "/docs/notes.txt", 0, 0)
      discard writeRaw(s.h, buf.toOpenArray(0, n - 1))                       # never reads the answers
      if (round and 15) == 0:
        let b = nimixBufCreate(4096)
        let k = encodeRequest(buf, foRead, 2, "/docs/big.bin", 0, 0)
        if b > 0: discard writeWith(s.h, buf.toOpenArray(0, k - 1), uint32(b), SendMove)
    if (round and 7) == 0: nimixSleep(1)
  # die with a buffer lent out and the request on its way
  var last: Files
  sess[0].closeFiles()
  for _ in 0 ..< 100:                                    # the session it closed must stop counting
    if openFiles(last) == fsOk: break
    nimixSleep(2)
  check last.h != 0, "rogue: no session after closing one"
  if last.h != 0:
    let b = nimixBufCreate(1 shl 20)
    let k = encodeRequest(buf, foRead, 3, "/docs/big.bin", 0, 0)
    discard writeWith(last.h, buf.toOpenArray(0, k - 1), uint32(b), SendLend)
  write("filesrogue: done\n")
  nimixExit(0)

proc untilRefused(f: var Files): tuple[worked: int, last: FileStatus] =
  ## Keep asking (for 15 s at most); how often it worked, and what ended it.
  for _ in 0 ..< 1500:
    result.last = f.request(foStat, "/docs/notes.txt").status
    if result.last != fsOk: return
    inc result.worked
    nimixSleep(1)

proc loses() =
  var a, b: Files
  check openFiles(a) == fsOk and openFiles(b) == fsOk, "loses: no session"
  check b.request(foStat, "/docs").status == fsOk, "loses: the second session"
  let r = a.untilRefused()
  check r.last == fsUnavailable, "loses: the session went on: " & $ord(r.last)
  check r.worked > 5, "loses: it hardly worked before: " & $r.worked
  nimixSleep(5)                                          # both sessions end, one message after the other
  check b.request(foStat, "/docs").status == fsUnavailable, "loses: the other session still works"
  check openFiles(a) == fsDenied, "loses: a new session"
  write(if fails == 0: "filesloses: ok\n" else: "filesloses: FAILED\n")

proc dodges() =
  var a: Files
  check openFiles(a) == fsOk and a.request(foStat, "/docs").status == fsOk, "dodges: no session"
  discard nimixHandleClose(NimixBootstrap)
  let r = a.untilRefused()
  check r.last == fsUnavailable, "dodges: it kept its session without the dispatcher"
  write(if fails == 0: "filesdodges: ok\n" else: "filesdodges: FAILED\n")

proc asks() =
  var a: Files
  check openFiles(a) == fsOk, "asks: no session"
  check a.request(foStat, "/docs/notes.txt").status == fsDenied, "asks: it was let in on another program's approval"
  for _ in 0 ..< 1500:
    if a.request(foStat, "/docs/notes.txt").status == fsOk: break
    nimixSleep(1)
  check a.request(foStat, "/docs/notes.txt").status == fsOk, "asks: the approval did not arrive"
  check a.request(foMakeFolder, "/docs/out/mine").status == fsDenied, "asks: reading was approved, not changing"
  let r = a.untilRefused()
  check r.last == fsDenied, "asks: after the approval was taken back: " & $ord(r.last)
  check r.worked > 5, "asks: it hardly worked before: " & $r.worked
  check a.request(foStat, "/docs").status == fsDenied, "asks: the folder itself"
  write(if fails == 0: "filesasks: ok\n" else: "filesasks: FAILED\n")

proc main() =
  var f: Files
  check openFiles(f) == fsUnavailable, "with no file server the answer must be: unavailable"
  write("filesclient: waiting\n")
  var tries = 0
  while openFiles(f) != fsOk and tries < 600:
    nimixSleep(5); inc tries
  check f.h != 0, "no session with the file server"
  if f.h == 0: return
  let b = uint32(nimixBufCreate(Chunk))
  let mem = cast[Bytes](nimixBufMap(b))
  proc mine(what: string) = check nimixBufSize(b, 1) == Chunk, "the buffer did not come back after " & what
  template expect(r: Reply; s: FileStatus; what: string) =
    let got = r.status
    check got == s, what & ": " & $ord(got)
    mine(what)

  # what is allowed
  var r = f.request(foStat, "/docs")
  check r.status == fsOk and r.kind == fkFolder, "stat of the folder"
  r = f.request(foStat, "/DOCS/Notes.TXT")
  check r.status == fsOk and r.kind == fkFile and r.size == 20, "stat of a file"
  r = f.request(foRead, "/docs/notes.txt", b)
  mine("a read")
  const Text = "hello from the host\n"
  check r.status == fsOk and r.count == uint32(Text.len) and r.size == uint32(Text.len), "read a small file"
  for i in 0 ..< Text.len: check mem[i] == byte(Text[i]), "the text is wrong"
  r = f.request(foRead, "/docs/notes.txt", b, at = 15)
  check r.status == fsOk and r.count == 5 and mem[0] == byte('h'), "read from the middle"
  r = f.request(foRead, "/docs/notes.txt", b, at = 20)
  check r.status == fsOk and r.count == 0 and r.size == 20, "read at the end"
  # a big file, piece by piece, summed (the host compares) and copied into the folder we may change
  var at, sum = 0'u32
  sum = 2166136261'u32
  while true:
    r = f.request(foRead, "/docs/big.bin", b, at = at)
    if r.status != fsOk or r.count == 0: break
    for i in 0 ..< int(r.count): sum = (sum xor uint32(mem[i])) * 16777619'u32
    let w = f.request(if at == 0: foReplace else: foAppend, "/docs/out/copy.bin", b, len = r.count)
    check w.status == fsOk, "write a piece"
    at += r.count
  check r.status == fsOk and at == r.size, "the big file was read to its end"
  write("filesclient: big.bin " & $at & " bytes, sum " & hex(sum) & "\n")
  # a folder listed through a buffer that holds two entries at most
  let small = uint32(nimixBufCreate(4096))
  var names = ""
  var next = 0'u32
  for _ in 0 ..< 10:
    r = f.request(foList, "/docs", small, at = next)
    check r.status == fsOk, "list"
    let m = cast[Bytes](nimixBufMap(small))
    var p = 0
    while p < int(r.count):
      var e: Entry
      let k = decodeEntry(m.toOpenArray(p, int(r.count) - 1), e)
      if k == 0: check false, "a list entry is malformed"; break
      p += k
      names.add(if e.kind == fkFolder: 'D' else: 'F')
      for i in 0 ..< e.nameLen: names.add e.name[i]
      names.add ' '
    next = r.size
    if next == 0 or r.status != fsOk: break
  write("filesclient: list " & names & "\n")
  # making and removing
  expect f.request(foMakeFolder, "/docs/out/sub"), fsOk, "make a folder"
  expect f.request(foMakeFolder, "/docs/out/sub"), fsExists, "make it again"
  expect f.request(foReplace, "/docs/out/sub/a b.txt", b, len = 3), fsOk, "write into it"
  expect f.request(foRemove, "/docs/out/sub"), fsNotEmpty, "remove a folder with a file in it"
  expect f.request(foRemove, "/docs/out/sub/a b.txt"), fsOk, "remove the file"
  expect f.request(foRemove, "/docs/out/sub"), fsOk, "remove the folder"
  expect f.request(foStat, "/docs/out/sub"), fsNotFound, "it is gone"
  expect f.request(foRead, "/docs", b), fsWrongKind, "read a folder"
  expect f.request(foList, "/docs/notes.txt", b), fsWrongKind, "list a file"
  expect f.request(foReplace, "/docs/out/no/x", b, len = 1), fsNotFound, "write into a folder that does not exist"
  # what is not allowed
  for p in ["/secret.txt", "/nothing-here", "/", "/docs2/x", "/system.pol"]:
    expect f.request(foRead, p, b), fsDenied, "read " & p
    expect f.request(foStat, p), fsDenied, "stat " & p
    expect f.request(foList, p, b), fsDenied, "list " & p
  for p in ["/docs/../secret.txt", "/docs/out/../../secret.txt", "/docs/..", "../secret.txt", "secret.txt", "/docs\\..\\secret.txt",
            "/docs/.. /secret.txt", "/docs/./notes.txt", "//secret.txt", "0:/secret.txt", "/docs/\x01", ""]:
    expect f.request(foRead, p, b), fsBadPath, "escape " & p
    expect f.request(foReplace, p, b, len = 1), fsBadPath, "escape and write " & p
  for p in ["/docs/notes.txt", "/docs/new.txt", "/system.pol", "/docs/out/evil.elf", "/docs/out/evil.MF", "/docs/out"]:
    expect f.request(foReplace, p, b, len = 1), fsDenied, "replace " & p
    expect f.request(foAppend, p, b, len = 1), fsDenied, "append to " & p
    expect f.request(foRemove, p), fsDenied, "remove " & p
    expect f.request(foMakeFolder, p), fsDenied, "make folder " & p
  # lies about the buffer
  expect f.request(foRead, "/docs/notes.txt"), fsBadRequest, "read with no buffer"
  expect f.request(foStat, "/docs/notes.txt", b), fsBadRequest, "a buffer nobody asked for"
  expect f.request(foReplace, "/docs/out/x", b, len = Chunk + 1), fsBadRequest, "write more than the buffer holds"
  expect f.request(foReplace, "/docs/out/x", b, len = high(uint32)), fsBadRequest, "write 4 GB"
  let sealed = uint32(nimixBufCreate(4096))
  discard nimixBufSeal(sealed)
  expect f.request(foRead, "/docs/notes.txt", sealed, how = SendShare), fsBadRequest, "read into a buffer that is read-only"
  expect f.request(foReplace, "/docs/out/shared.txt", sealed, len = 4096, how = SendShare), fsOk, "write from a read-only buffer"
  expect f.request(foRemove, "/docs/out/shared.txt"), fsOk, "remove what it wrote"
  var pair = PairReq(size: uint32(sizeof(PairReq)))
  check nimixChanPair(addr pair) == 0, "no channel pair"
  expect f.request(foRead, "/docs/notes.txt", pair.h0, how = 0), fsBadRequest, "a channel in place of the buffer"
  # sessions that are closed stop counting (a program may have only a few at a time)
  for _ in 0 ..< 12:
    var g: Files
    for _ in 0 ..< 50:
      if openFiles(g) == fsOk: break
      nimixSleep(1)
    check g.h != 0 and g.request(foStat, "/docs").status == fsOk, "opening and closing sessions"
    g.closeFiles()
  # bytes that are no request
  var buf: array[256, byte]
  for junk in [@[0xff'u8], @[0x95'u8, 1, 1], @[0x95'u8, 0, 1, 0xc4, 1, 0x2f, 0, 0], @[0x95'u8, 9, 1, 0xc4, 1, 0x2f, 0, 0]]:
    discard writeRaw(f.h, junk)
    var it = WaitItem(h: f.h)
    var info: Info
    var a: Reply
    check nimixWait(addr it, 1, 500) > 0 and readRaw(f.h, buf, info) == 0 and
      decodeReply(buf.toOpenArray(0, int(info.n) - 1), a) and a.status == fsBadRequest, "junk is answered with: bad request"
  expect f.request(foRead, "/docs/notes.txt", b), fsOk, "it still works after all that"
  write(if fails == 0: "filesclient: all as expected, waiting for the server to die\n" else: "filesclient: FAILED\n")
  # the server dies while we hold a session
  tries = 0
  while f.request(foStat, "/docs").status == fsOk and tries < 2000:
    nimixSleep(5); inc tries
  expect f.request(foRead, "/docs/notes.txt", b), fsUnavailable, "a request after the server died"
  # a server can always die just after a session was opened, so the promise is: refused now, or at the first request
  check openFiles(f) == fsUnavailable or f.request(foStat, "/docs").status == fsUnavailable, "a new session after the server died"
  if fails == 0: write("filesclient: ok\n") else: write("filesclient: FAILED\n")

proc appMain*() {.exportc.} =
  nimixAppInit()
  var arg: array[16, char]
  let n = nimixGetArgs(addr arg[0], 15)
  case (if n > 0: arg[0] else: ' ')
  of 'r': rogue()
  of 'l': loses()
  of 'd': dodges()
  of 'a': asks()
  else: main()                                           # any other argument, or none
  nimixExit(if fails == 0: 0 else: 1)
