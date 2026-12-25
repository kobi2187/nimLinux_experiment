# SPDX-License-Identifier: GPL-2.0
## The file server's pure parts: which paths are accepted, what a folder rule covers, and the messages.
import std/[unittest, random, strutils]
import ../servers/files/[file_path, file_wire, program_rules]

proc path(s: string): FilePath = discard parsePath(s, result)
proc rules(s: string): FolderRules =
  ## "read:/docs change:/docs/out"
  for w in s.splitWhitespace:
    let parts = w.split(':')
    var allows = {parseEnum[Need]("need" & parts[0].capitalizeAscii)}
    for i in 0 ..< result.n:
      if result.r[i].folder.toString == parts[1]: allows = allows + result.r[i].allows
    doAssert result.setRule(path(parts[1]), allows), w
proc may(r: FolderRules; s: string; need: Need): bool =
  var p: FilePath
  parsePath(s, p) and r.mayUse(p, need)

proc fatReads(s: string): string =
  ## What FatFs opens for a path, written from create_name in vendor/fatfs/ff.c: both slashes separate, repeated
  ## separators count once, a control character ends it, trailing dots and spaces of a part are dropped, case is ignored.
  var part = ""
  proc flush(res: var string) =
    while part.len > 0 and part[^1] in {'.', ' '}: part.setLen(part.len - 1)
    if part.len > 0: res.add "/" & part.toLowerAscii
    part = ""
  for c in s:
    if c < ' ': break
    if c in {'/', '\\'}: flush(result) else: part.add c
  flush(result)

suite "file server, pure parts":
  test "accepted paths":
    for s in ["/", "/a", "/docs/notes.txt", "/My Files/a b.txt", "/.hidden", "/a/b/c/d/e", "/x~1", "/" & repeat('a', MaxPathBytes - 1)]:
      checkpoint s
      check path(s).valid and path(s).toString == s

  test "refused paths":
    for s in ["", "a", "docs/a", "//", "/a/", "/a//b", "/..", "/../a", "/docs/..", "/docs/../a", "/.", "/a/./b", "/a/...", "/a.",
              "/a ", "/a /b", "/ a", "/a\\b", "\\a", "/0:/a", "0:/a", "/a*", "/a?", "/a\"", "/a<", "/a>", "/a|", "/a\0b", "/a\nb",
              "/\x7f", "/\xc3\xa9", "/" & repeat('a', MaxPathBytes)]:
      checkpoint s.escape
      check not path(s).valid

  test "a rule covers what is inside its folder and nothing beside it":
    let r = rules("read:/docs change:/docs/out")
    check r.may("/docs", needRead) and r.may("/docs/a", needRead) and r.may("/DOCS/a/b", needRead)
    check not r.may("/", needRead) and not r.may("/docs2", needRead) and not r.may("/docs2/a", needRead)
    check not r.may("/doc", needRead) and not r.may("/docs.txt", needRead) and not r.may("/DOCUME~1/a", needRead)
    check r.may("/docs/out/x", needChange) and not r.may("/docs/x", needChange)
    check not r.may("/docs/out", needChange)                  # not the folder itself: it cannot be removed or replaced
    check not r.may("/docs/outside", needChange)

  test "reading and changing are separate":
    check not rules("change:/a").may("/a/b", needRead) and not rules("read:/a").may("/a/b", needChange)

  test "programs, manifests and the policy cannot be changed, whatever the rule":
    let r = rules("read:/ change:/")
    check r.may("/notes.txt", needChange) and r.may("/", needRead) and not r.may("/", needChange)
    for s in ["/system.pol", "/SYSTEM.POL", "/ls.elf", "/a/b.mf", "/cat.wasm", "/CAT~1.WAS"]:
      check not r.may(s, needChange) and r.may(s, needRead)

  test "no rules: nothing; a folder's rule is set, replaced and removed":
    check not rules("").may("/", needRead) and not rules("").may("/a", needChange)
    var r = rules("read:/a read:/b read:/c")
    check r.setRule(path("/A"), {needChange}) and r.n == 3 and not r.may("/a/x", needRead) and r.may("/a/x", needChange)
    check r.setRule(path("/a"), {}) and r.n == 2 and not r.may("/a/x", needChange) and r.may("/b/x", needRead) and r.may("/c/x", needRead)
    check r.setRule(path("/none"), {}) and r.n == 2
    check not r.setRule(FilePath(), {needRead})
    for i in r.n ..< MaxFolders: check r.setRule(path("/f" & $i), {needRead})
    let full = r
    check not r.setRule(path("/more"), {needRead}) and r == full
    check r.setRule(path("/b"), {needRead, needChange}) and r.may("/b/x", needChange)

  test "whatever is allowed is what FatFs would open, and it is inside the folder":
    # random paths from the pieces that make escapes
    var rnd = initRand(20261224)
    const pieces = ["/", "/", "\\", ".", "..", " ", "docs", "DOCS", "out", "docs2", "a", "\0", "\x01", ":", "~1", "system.pol", ".elf"]
    let r = rules("read:/docs change:/docs/out")
    var allowed = 0
    for _ in 0 ..< 300_000:
      var s = if rnd.rand(1) == 0: "/docs/" else: "/"
      for _ in 0 ..< rnd.rand(6): s.add pieces[rnd.rand(pieces.high)]
      for need in Need:
        if r.may(s, need):
          inc allowed
          let real = fatReads(s)
          doAssert real == s.toLowerAscii, s.escape
          doAssert (if need == needRead: real == "/docs" or real.startsWith("/docs/") else: real.startsWith("/docs/out/")), s.escape
          doAssert ".." notin real.split('/')
          if need == needChange: doAssert not real.endsWith(".pol") and not real.endsWith(".elf"), s.escape
    check allowed > 5_000

  test "requests and replies round-trip, and every damaged one is refused or still in range":
    var rnd = initRand(7)
    var buf: array[256, byte]
    for op in FileOp:
      for p in ["/", "/docs/notes.txt", "/" & repeat('b', MaxPathBytes - 1), ""]:
        for v in [0'u32, 1, 127, 128, 65535, 65536, high(uint32)]:
          let n = encodeRequest(buf, op, v, p, v, high(uint32) - v)
          var q: Request
          doAssert n > 0 and decodeRequest(buf.toOpenArray(0, n - 1), q)
          doAssert q.op == op and q.corr == v and q.at == v and q.len == high(uint32) - v and q.pathLen == p.len
          for i in 0 ..< p.len: doAssert q.path[i] == p[i]
          for cut in 0 ..< n: doAssert not decodeRequest(buf.toOpenArray(0, cut - 1), q)
          doAssert not decodeRequest(buf.toOpenArray(0, n), q)            # one byte too many
          for _ in 0 ..< 20:
            var bad = buf
            bad[rnd.rand(n - 1)] = byte(rnd.rand(255))
            if decodeRequest(bad.toOpenArray(0, n - 1), q): doAssert q.pathLen in 0 .. MaxPathBytes
    check encodeRequest(buf, foStat, 1, repeat('a', MaxPathBytes + 1), 0, 0) == 0
    for st in FileStatus:
      if st == fsUnavailable: continue
      let r = Reply(corr: 9, status: st, kind: fkFolder, count: 300, size: high(uint32))
      let n = encodeReply(buf, r)
      var back: Reply
      check n > 0 and decodeReply(buf.toOpenArray(0, n - 1), back) and back == r
    var back: Reply
    check not decodeReply([0x95'u8, 1, byte(ord(fsUnavailable)), 0, 0, 0], back)      # a server cannot claim to be gone

  test "list entries follow each other in the buffer; one that does not fit is not half written into the count":
    var buf: array[64, byte]
    let a = encodeEntry(buf, fkFolder, 0, "docs")
    let b = encodeEntry(buf.toOpenArray(a, buf.high), fkFile, 70_000, "notes.txt")
    var e: Entry
    check decodeEntry(buf.toOpenArray(0, a + b - 1), e) == a and e.kind == fkFolder and e.nameLen == 4
    check decodeEntry(buf.toOpenArray(a, a + b - 1), e) == b and e.kind == fkFile and e.size == 70_000 and e.name[8] == 't'
    check encodeEntry(buf.toOpenArray(a + b, buf.high), fkFile, 1, repeat('n', 60)) == 0
    check decodeEntry(buf.toOpenArray(a, a + b - 2), e) == 0

  test "rules per program: each has its own, also when they change":
    var buf: array[RuleMsgBytes, byte]
    var p: ProgramRules
    proc tell(who: uint32; folder: string; allows: set[Need]): bool =
      let n = encodeFolder(buf, who, path(folder), allows)
      n > 0 and p.apply(decodeRuleMsg(buf.toOpenArray(0, n - 1)))
    proc gone(who: uint32): bool =
      let n = encodeGone(buf, who)
      p.apply(decodeRuleMsg(buf.toOpenArray(0, n - 1)))
    check tell(7, "/docs", {needRead}) and tell(70_000, "/docs/out", {needChange})
    check p.mayUse(7, path("/docs/a"), needRead) and not p.mayUse(7, path("/docs/out/a"), needChange)
    check p.mayUse(70_000, path("/docs/out/a"), needChange) and not p.mayUse(70_000, path("/docs/a"), needRead)
    for who in [0'u32, 1, 8]: check not p.mayUse(who, path("/docs/a"), needRead)
    check tell(7, "/docs", {}) and not p.mayUse(7, path("/docs/a"), needRead)
    check gone(70_000) and gone(5) and p == ProgramRules()
    for who in 1'u32 .. MaxPrograms: check tell(who, "/" & repeat('a', MaxPathBytes - 1), {needRead, needChange})
    check not tell(99, "/docs", {needRead}) and not p.mayUse(99, path("/docs/a"), needRead)
    check gone(3) and tell(99, "/docs", {needRead}) and p.mayUse(99, path("/docs/a"), needRead)

  test "a damaged rule message is refused or is another whole rule, never a crash":
    var rnd = initRand(3)
    var buf: array[RuleMsgBytes, byte]
    let msgs = [encodeFolder(buf, 9, path("/docs/out"), {needChange}), encodeGone(buf, 9), encodeComplete(buf)]
    for k, n in msgs:
      let m = case k
        of 0: encodeFolder(buf, 9, path("/docs/out"), {needChange})
        of 1: encodeGone(buf, 9)
        else: encodeComplete(buf)
      check m == n and decodeRuleMsg(buf.toOpenArray(0, n - 1)).kind == [rmFolder, rmGone, rmComplete][k]
      for cut in 0 ..< n: check decodeRuleMsg(buf.toOpenArray(0, cut - 1)).kind == rmBad
      check decodeRuleMsg(buf.toOpenArray(0, n)).kind == rmBad
      for _ in 0 ..< 2000:
        var bad = buf
        bad[rnd.rand(n - 1)] = byte(rnd.rand(255))
        let d = decodeRuleMsg(bad.toOpenArray(0, n - 1))
        if d.kind == rmFolder: doAssert d.folder.valid and d.program != 0
    check decodeRuleMsg([0x94'u8, 1, 0, 0xc4, 2, 0x2f, 0x61, 1]).kind == rmBad       # nobody
    check decodeRuleMsg([0x94'u8, 1, 1, 0xc4, 2, 0x2f, 0x61, 4]).kind == rmBad       # an unknown use
    check decodeRuleMsg([0x94'u8, 1, 1, 0xc4, 2, 0x61, 0x61, 1]).kind == rmBad       # not a path
