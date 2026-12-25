# SPDX-License-Identifier: GPL-2.0
## What the user has approved: which program may read or change which folder (rulings of 2026-12-24 in DECISIONS.md).
## Pure, no allocation. It decides nothing about HOW the user is asked, and it has no notion of a "no": whoever holds a
## store calls `approve` only after the user said yes.
##
##  * An approval is for one program (its file, not a name it tells us) and one folder with everything below it.
##  * Reading and changing are approved one by one; neither includes the other.
##  * The root folder can never be approved: programs, manifests and the policy live there.
##  * It stays until it is revoked. Revoking says so when a wider approval still lets the program in.
##
## AS TEXT, one approval per line:   read|/paint.elf|/pictures
## `|` cannot occur in a path. Any mistake makes the whole text worth nothing, so damage can only take access away. The
## last line must end in a newline too: a text cut off inside a line would turn /docs/out into /docs, which is more.
import file_path

const MaxApprovals* = 64             ## folders, over all programs; a store is about 25 KB

type
  ProgramFile* = object              ## which program; its own type, so that it cannot be mixed up with the folder
    path: FilePath

  Approval = object
    program: ProgramFile
    folder: FilePath
    allows: set[Need]                ## never empty

  Approvals* = object
    n: int
    a: array[MaxApprovals, Approval]

  ApproveResult* = enum
    apAdded
    apAlready                        ## this, or a folder above it, is approved already
    apNotOffered                     ## the root folder, or no folder at all
    apProgramFull                    ## the program has MaxFolders folders
    apStoreFull

  RevokeResult* = enum
    rvRevoked
    rvStillAllowed                   ## taken away, or never there; but a folder above it is approved, so the program still gets in
    rvNotThere

func parseProgram*(s: openArray[char]; p: var ProgramFile): bool =
  ## The program's file on the disk: /paint.elf
  parsePath(s, p.path) and not p.path.isRoot

func valid(p: ProgramFile): bool = p.path.valid
func same*(a, b: ProgramFile): bool = same(a.path, b.path)
func toString*(p: ProgramFile): string = p.path.toString

func folderToOffer*(p: FilePath; isFolder: bool; folder: var FilePath): bool =
  ## The folder to ask the user about when a program wants p: p itself if it is a folder, else the one it is in. False if
  ## it is the root folder, which is never offered.
  folder = FilePath()
  if not p.valid: return false
  let s = p.toString
  var e = s.len
  if not isFolder:
    while e > 0 and s[e - 1] != '/': dec e
    dec e                                                    # without the slash; 0 = directly in the root folder
  e > 1 and parsePath(s.toOpenArray(0, e - 1), folder)

func find(s: Approvals; program: ProgramFile; folder: FilePath): int =
  for i in 0 ..< s.n:
    if same(s.a[i].program, program) and same(s.a[i].folder, folder): return i
  -1

func covered(s: Approvals; program: ProgramFile; folder: FilePath; need: Need): bool =
  ## An approval for this folder or one above it.
  for i in 0 ..< s.n:
    if need in s.a[i].allows and same(s.a[i].program, program) and
       (same(folder, s.a[i].folder) or folder.isBelow(s.a[i].folder)): return true
  false

func insert(s: var Approvals; program: ProgramFile; folder: FilePath; need: Need): ApproveResult =
  if not program.valid or not folder.valid or folder.isRoot: return apNotOffered
  let i = s.find(program, folder)
  if i >= 0:
    if need in s.a[i].allows: return apAlready
    s.a[i].allows.incl need
    return apAdded
  var folders = 0
  for k in 0 ..< s.n:
    if same(s.a[k].program, program): inc folders
  if folders == MaxFolders: return apProgramFull
  if s.n == MaxApprovals: return apStoreFull
  s.a[s.n] = Approval(program: program, folder: folder, allows: {need})
  inc s.n
  apAdded

func approve*(s: var Approvals; program: ProgramFile; folder: FilePath; need: Need): ApproveResult =
  ## The user said yes.
  if s.covered(program, folder, need): apAlready else: s.insert(program, folder, need)

func removeAt(s: var Approvals; i: int) =
  for k in i ..< s.n - 1: s.a[k] = s.a[k + 1]                # keeps the order the user approved in
  dec s.n
  s.a[s.n] = Approval()

func revoke*(s: var Approvals; program: ProgramFile; folder: FilePath; need: Need): RevokeResult =
  result = rvNotThere
  let i = s.find(program, folder)
  if i >= 0 and need in s.a[i].allows:
    s.a[i].allows.excl need
    if s.a[i].allows == {}: s.removeAt(i)
    result = rvRevoked
  if s.covered(program, folder, need): result = rvStillAllowed

func revokeAll*(s: var Approvals; program: ProgramFile): int =
  ## Everything this program was allowed. Returns how many folders it was.
  for i in countdown(s.n - 1, 0):
    if same(s.a[i].program, program):
      s.removeAt(i)
      inc result

func rulesFor*(s: Approvals; program: ProgramFile): FolderRules =
  ## What the file server needs to judge this program's requests (file_path.mayUse).
  for i in 0 ..< s.n:
    if same(s.a[i].program, program):
      result.r[result.n] = FolderRule(folder: s.a[i].folder, allows: s.a[i].allows)
      inc result.n

iterator items*(s: Approvals): tuple[program: ProgramFile, folder: FilePath, allows: set[Need]] =
  ## To show them to the user, oldest first.
  for i in 0 ..< s.n: yield (s.a[i].program, s.a[i].folder, s.a[i].allows)

func len*(s: Approvals): int = s.n

func word(n: Need): string =
  case n
  of needRead: "read"
  of needChange: "change"

func write*(s: Approvals; buf: var openArray[char]): int =
  ## The store as text; its length, or -1 if buf is too small (what is in buf is then worth nothing).
  var n = 0
  for i in 0 ..< s.n:
    for need in Need:
      if need notin s.a[i].allows: continue
      let line = need.word & "|" & s.a[i].program.toString & "|" & s.a[i].folder.toString & "\n"
      if line.len > buf.len - n: return -1
      for c in line:
        buf[n] = c; inc n
  n

func read*(text: openArray[char]; s: var Approvals): bool =
  ## False, and an empty store, when anything in the text is wrong. An empty text is a store without approvals.
  s = Approvals()
  template refuse() =
    s = Approvals()
    return false
  var i = 0
  while i < text.len:
    var bars: array[2, int]
    var nBars = 0
    var e = i
    while e < text.len and text[e] != '\n':
      if text[e] == '|':
        if nBars == 2: refuse()
        bars[nBars] = e; inc nBars
      inc e
    if e == text.len or nBars != 2: refuse()                 # cut off, or not three parts
    var known = false
    var need: Need
    for k in Need:
      let w = k.word
      if w.len == bars[0] - i:
        var eq = true
        for j in 0 ..< w.len:
          if text[i + j] != w[j]: eq = false
        if eq: need = k; known = true
    var program: ProgramFile
    var folder: FilePath
    if not known or not parseProgram(text.toOpenArray(bars[0] + 1, bars[1] - 1), program) or
       not parsePath(text.toOpenArray(bars[1] + 1, e - 1), folder): refuse()
    if s.insert(program, folder, need) != apAdded: refuse()  # the root folder, the same line twice, too many
    i = e + 1
  true

proc checkInvariants*(s: Approvals) =
  doAssert s.n in 0 .. MaxApprovals, "more approvals than places"
  for i in 0 ..< s.n:
    doAssert s.a[i].allows != {}, "an approval that allows nothing"
    doAssert s.a[i].program.valid and s.a[i].folder.valid, "an approval without a program or a folder"
    doAssert not s.a[i].folder.isRoot, "the root folder is approved"
    doAssert s.find(s.a[i].program, s.a[i].folder) == i, "two entries for one program and folder"
    var folders = 0
    for k in 0 ..< s.n: folders += ord(same(s.a[k].program, s.a[i].program))
    doAssert folders <= MaxFolders, "a program has more folders than its rules can hold"
  for i in s.n ..< MaxApprovals: doAssert not s.a[i].program.valid, "a revoked approval is still in the table"
