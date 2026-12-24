# SPDX-License-Identifier: GPL-2.0
## Which program may use which folders, as the file server knows it, and the messages that tell it. Pure, no allocation.
##
## Whoever starts the file server gives it, beside the dispatcher's channel, a second one that only carries these messages.
## The server knows a program by the number the launcher gave it (never used twice; the dispatcher names the same number when
## it opens a session). It does not know what an approval is, or who the user is: it gets rules and applies them.
## MsgPack arrays, read strictly:
##   [1, who, folder, uses]   this program may use this folder so (bit 0 read, bit 1 change); 0 takes the folder away
##   [2, who]                 the program is gone, or may use nothing any more
##   [3]                      every rule there was when the server started has been sent
## The server serves nobody before [3], and stops when this channel is closed: whoever cannot tell it that an access was
## taken away hangs up, and then nobody has access.
import ../dispatch/mp_strict
import file_path

const
  MaxPrograms* = 32
  RuleMsgBytes* = 256

type
  RuleMsgKind* = enum rmBad, rmFolder, rmGone, rmComplete
  RuleMsg* = object
    case kind*: RuleMsgKind
    of rmFolder:
      program*: uint32
      folder*: FilePath
      allows*: set[Need]
    of rmGone: gone*: uint32
    of rmBad, rmComplete: discard

  ProgramRules* = object
    a: array[MaxPrograms, tuple[who: uint32, rules: FolderRules]]       ## who 0 = free

proc encodeFolder*(buf: var openArray[byte]; who: uint32; folder: FilePath; allows: set[Need]): int =
  ## Length of the message in buf, or 0 if it does not fit (it does in RuleMsgBytes).
  var bits = 0'u64
  for n in allows: bits = bits or (1'u64 shl ord(n))
  let path = folder.toString
  var w = initWriter(buf)
  w.arrayHeader(4); w.putUint(1); w.putUint(who)
  w.putBin(path.toOpenArrayByte(0, path.len - 1))
  w.putUint(bits)
  if w.ok: w.len else: 0

proc encodeGone*(buf: var openArray[byte]; who: uint32): int =
  var w = initWriter(buf)
  w.arrayHeader(2); w.putUint(2); w.putUint(who)
  if w.ok: w.len else: 0

proc encodeComplete*(buf: var openArray[byte]): int =
  var w = initWriter(buf)
  w.arrayHeader(1); w.putUint(3)
  if w.ok: w.len else: 0

proc decodeRuleMsg*(data: openArray[byte]): RuleMsg =
  ## rmBad on any deviation.
  var r = initReader(data)
  let n = r.arrayAny()
  let tag = r.uintv(3)
  if tag == 1 and n == 4:
    let who = uint32(r.uintv(0xffff_ffff'u64))
    var at, len: int
    r.binv(MaxPathBytes, at, len)
    let bits = r.uintv((1'u64 shl (ord(high(Need)) + 1)) - 1)
    if not r.finished or who == 0: return
    var path: array[MaxPathBytes, char]
    for i in 0 ..< len: path[i] = char(data[at + i])
    var folder: FilePath
    if not parsePath(path.toOpenArray(0, len - 1), folder): return
    var allows: set[Need]
    for need in Need:
      if (bits and (1'u64 shl ord(need))) != 0: allows.incl need
    result = RuleMsg(kind: rmFolder, program: who, folder: folder, allows: allows)
  elif tag == 2 and n == 2:
    let who = uint32(r.uintv(0xffff_ffff'u64))
    if r.finished and who != 0: result = RuleMsg(kind: rmGone, gone: who)
  elif tag == 3 and n == 1:
    if r.finished: result = RuleMsg(kind: rmComplete)

func find(p: ProgramRules; who: uint32): int =
  for i in 0 ..< MaxPrograms:
    if p.a[i].who == who: return i
  -1

func apply*(p: var ProgramRules; m: RuleMsg): bool =
  ## False if a message made no sense or a table is full: the program then has less than it was meant to have, never more.
  case m.kind
  of rmBad: false
  of rmComplete: true
  of rmGone:
    let i = p.find(m.gone)
    if i >= 0: reset p.a[i]
    true
  of rmFolder:
    var i = p.find(m.program)
    if i < 0:
      if m.allows == {}: return true
      i = p.find(0)
      if i < 0: return false
      p.a[i].who = m.program
    let ok = p.a[i].rules.setRule(m.folder, m.allows)
    if p.a[i].rules.n == 0: reset p.a[i]
    ok

func mayUse*(p: ProgramRules; who: uint32; path: FilePath; need: Need): bool =
  let i = if who == 0: -1 else: p.find(who)
  i >= 0 and p.a[i].rules.mayUse(path, need)
