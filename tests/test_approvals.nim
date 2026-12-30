# SPDX-License-Identifier: GPL-2.0
## The store of what the user approved: against a simple model, as text, and with damaged text.
import std/[unittest, random, strutils, sets, sequtils]
import ../servers/files/[file_path, approvals]

proc path(s: string): FilePath = doAssert parsePath(s, result), s
proc prog(s: string): ProgramFile = doAssert parseProgram(s, result), s
proc may(s: Approvals; p, file: string; need: Need): bool = s.rulesFor(prog(p)).mayUse(path(file), need)
proc text(s: Approvals): string =
  var buf = newSeq[char](50_000)
  let n = s.write(buf)
  doAssert n >= 0
  for i in 0 ..< n: result.add buf[i]
proc offered(p: string; isFolder = false): string =
  var f: FilePath
  if folderToOffer(path(p), isFolder, f): f.toString else: "never"

suite "approvals":
  test "an approval is for one program, one folder and one kind of use":
    var s: Approvals
    check not s.may("/paint.elf", "/pictures/a.png", needRead)
    check s.approve(prog("/paint.elf"), path("/pictures"), needRead) == apAdded
    check s.may("/paint.elf", "/pictures/a.png", needRead) and s.may("/PAINT.ELF", "/Pictures/x/b.png", needRead)
    check not s.may("/paint.elf", "/pictures/a.png", needChange)
    check not s.may("/paint.elf", "/docs/a", needRead) and not s.may("/other.elf", "/pictures/a.png", needRead)
    check not s.may("/games/paint.elf", "/pictures/a.png", needRead)      # the same name elsewhere is another program
    check s.approve(prog("/paint.elf"), path("/pictures"), needRead) == apAlready
    check s.approve(prog("/paint.elf"), path("/pictures/old"), needRead) == apAlready
    check s.approve(prog("/paint.elf"), path("/pictures/new"), needChange) == apAdded
    check s.may("/paint.elf", "/pictures/new/c.png", needChange) and not s.may("/paint.elf", "/pictures/c.png", needChange)
    s.checkInvariants()

  test "the folder to ask about; never the root folder":
    check offered("/docs/notes.txt") == "/docs" and offered("/docs/a/b.txt") == "/docs/a"
    check offered("/docs", isFolder = true) == "/docs"
    check offered("/system.pol") == "never" and offered("/") == "never" and offered("/", isFolder = true) == "never"
    var s: Approvals
    var f: FilePath
    check not folderToOffer(f, true, f)
    for need in Need:
      check s.approve(prog("/a.elf"), path("/"), need) == apNotOffered
      check s.approve(prog("/a.elf"), FilePath(), need) == apNotOffered
      check s.approve(ProgramFile(), path("/docs"), need) == apNotOffered
    var p: ProgramFile
    check not parseProgram("/", p) and not parseProgram("paint.elf", p)
    check s.len == 0

  test "revoking":
    var s: Approvals
    let p = prog("/a.elf")
    check s.revoke(p, path("/docs"), needRead) == rvNotThere
    discard s.approve(p, path("/docs/out"), needRead)
    discard s.approve(p, path("/docs"), needRead)
    discard s.approve(p, path("/docs"), needChange)
    check s.revoke(p, path("/docs/out"), needRead) == rvStillAllowed and s.may("/a.elf", "/docs/out/x", needRead)
    check s.revoke(p, path("/docs/out"), needRead) == rvStillAllowed      # it is not there any more, but the program still gets in
    check s.revoke(p, path("/DOCS"), needRead) == rvRevoked and not s.may("/a.elf", "/docs/x", needRead)
    check s.may("/a.elf", "/docs/x", needChange)
    discard s.approve(prog("/b.elf"), path("/docs"), needRead)
    check s.revokeAll(p) == 1 and s.revokeAll(p) == 0 and s.len == 1 and s.may("/b.elf", "/docs/x", needRead)
    s.checkInvariants()

  test "full":
    var s: Approvals
    for i in 0 ..< MaxFolders: check s.approve(prog("/a.elf"), path("/d" & $i), needRead) == apAdded
    check s.approve(prog("/a.elf"), path("/more"), needRead) == apProgramFull
    check s.approve(prog("/a.elf"), path("/d0"), needChange) == apAdded    # needs no new place
    for i in MaxFolders ..< MaxApprovals: check s.approve(prog("/p" & $i), path("/d"), needRead) == apAdded
    check s.approve(prog("/z.elf"), path("/d"), needRead) == apStoreFull
    s.checkInvariants()
    check s.rulesFor(prog("/a.elf")).n == MaxFolders
    var back: Approvals
    check read(s.text, back) and back == s
    var small: array[100, char]
    check s.write(small) == -1

  test "wrong text gives nothing at all":
    var s: Approvals
    check read("", s) and s.len == 0
    check read("read|/a.elf|/docs\nchange|/a.elf|/docs\n", s) and s.len == 1
    for t in ["read|/a.elf|/docs", "\n", "read|/a.elf\n", "read|/a.elf|/docs|\n", "Read|/a.elf|/docs\n", "|/a.elf|/docs\n",
              "all|/a.elf|/docs\n", "read|a.elf|/docs\n", "read|/|/docs\n", "read|/a.elf|/\n", "read|/a.elf|/docs/\n",
              "read|/a.elf|/docs/..\n", "read|/a.elf|/docs\r\n", "read| /a.elf|/docs\n", "read|/a.elf|/x\nread|/A.ELF|/X\n",
              "read|/a.elf|/docs\n\n", "read|/a.elf|/docs\0\n"]:
      checkpoint t.escape
      check read("read|/b.elf|/b\n", s) and s.len == 1
      check not read("read|/ok.elf|/ok\n" & t, s) and s.len == 0

  test "text that is cut off anywhere never allows more":
    var s: Approvals
    for (p, f, need) in [("/a.elf", "/docs/out", needChange), ("/a.elf", "/docs/out/x y", needRead), ("/b.elf", "/pictures", needRead)]:
      discard s.approve(prog(p), path(f), need)
    let t = s.text
    var accepted = 0
    for cut in 0 ..< t.len:
      var c: Approvals
      if read(t[0 ..< cut], c):
        inc accepted
        for x in c:
          for need in x.allows: check s.approve(x.program, x.folder, need) == apAlready
    check accepted == 3                                                    # nothing, one line, two lines

  test "random approvals and revokes against a model":
    var rnd = initRand(14)
    const progs = ["/a.elf", "/b.elf", "/c.elf", "/x/a.elf"]
    const folders = ["/d", "/d/e", "/d/e/f", "/d2", "/g", "/h", "/i", "/j", "/k", "/l", "/m"]
    type Key = tuple[p, f: string, need: Need]
    var model: seq[Key]
    var s: Approvals
    var seen: set[ApproveResult]
    proc above(f, g: string): bool = f == g or f.startsWith(g & "/")       # g is f or a folder above it
    for step in 0 ..< 20_000:
      let k: Key = (progs[rnd.rand(3)], folders[rnd.rand(folders.high)], Need(rnd.rand(1)))
      let shown = if rnd.rand(1) == 0: k.f.toUpperAscii else: k.f
      let cov = model.anyIt(it.p == k.p and it.need == k.need and above(k.f, it.f))
      case rnd.rand(20)
      of 0:
        discard s.revokeAll(prog(k.p))
        model = model.filterIt(it.p != k.p)
      of 1 .. 7:
        let there = k in model
        model.keepIf(proc(x: Key): bool = x != k)
        let still = model.anyIt(it.p == k.p and it.need == k.need and above(k.f, it.f))
        let want = if still: rvStillAllowed elif there: rvRevoked else: rvNotThere
        doAssert s.revoke(prog(k.p), path(shown), k.need) == want
      else:
        let mine = model.filterIt(it.p == k.p).mapIt(it.f).toHashSet
        let want = if cov: apAlready elif k.f notin mine and mine.len == MaxFolders: apProgramFull else: apAdded
        let got = s.approve(prog(k.p), path(shown), k.need)
        doAssert got == want, $got & " " & $want
        seen.incl got
        if got == apAdded: model.add k
      s.checkInvariants()
      let q: Key = (progs[rnd.rand(3)], folders[rnd.rand(folders.high)] & "/file", Need(rnd.rand(1)))
      doAssert s.may(q.p, q.f, q.need) == model.anyIt(it.p == q.p and it.need == q.need and above(q.f, it.f))
      if step mod 50 == 0:
        var back: Approvals
        doAssert read(s.text, back) and back == s, "the text does not give the same store"
    check seen == {apAdded, apAlready, apProgramFull}
