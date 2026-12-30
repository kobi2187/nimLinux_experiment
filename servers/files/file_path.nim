# SPDX-License-Identifier: GPL-2.0
## Which paths exist at all, and which folder a program may use how. Pure, no allocation.
##
## A path starts at the root of the disk: /docs/notes.txt. It is accepted or refused as written, NEVER repaired: `..`, `.`,
## empty parts, `\`, `:`, wildcards, control characters, characters outside ASCII, and names that begin with a space or
## end in a space or a dot are refused. FatFs reads several of those as something else (it treats `\` as `/`, drops
## trailing dots and spaces, stops at a control character), and then what we checked would not be what is opened.
##
## A folder rule covers everything below the folder, and the folder itself for reading; letter case does not matter, as on
## the disk. An old short name (DOCUME~1) is a different name here, so it never matches a rule for the long one.
import ../../fs/protected_names

const
  MaxPathBytes* = 180                ## a request with it still fits one channel message
  MaxFolders* = 8                    ## folder rules one program can have

type
  FilePath* = object
    len: int
    c: array[MaxPathBytes + 1, char] ## always NUL-terminated, for C

  Need* = enum
    needRead, needChange

  FolderRule* = object
    folder*: FilePath
    allows*: set[Need]

  FolderRules* = object
    n*: int
    r*: array[MaxFolders, FolderRule]

func lower(c: char): char = (if c in {'A'..'Z'}: chr(ord(c) + 32) else: c)

func parsePath*(s: openArray[char]; p: var FilePath): bool =
  ## False when s is not a path this system accepts; p is then empty and matches nothing.
  p = FilePath()
  if s.len == 0 or s.len > MaxPathBytes or s[0] != '/': return false
  if s.len > 1:
    var start = 1
    for i in 1 .. s.len:
      if i == s.len or s[i] == '/':
        if i == start: return false                                        # an empty part, or a trailing /
        if s[start] == ' ' or s[i - 1] in {' ', '.'}: return false         # covers . and ..
        start = i + 1
      elif s[i] < ' ' or s[i] > '~' or s[i] in {'\\', ':', '*', '?', '"', '<', '>', '|'}: return false
  for i in 0 ..< s.len: p.c[i] = s[i]
  p.len = s.len
  true

func len*(p: FilePath): int = p.len
func isRoot*(p: FilePath): bool = p.len == 1
func valid*(p: FilePath): bool = p.len > 0
proc cstr*(p: var FilePath): cstring = cast[cstring](addr p.c[0])
func toString*(p: FilePath): string =
  for i in 0 ..< p.len: result.add p.c[i]

func same*(a, b: FilePath): bool =
  if a.len != b.len: return false
  for i in 0 ..< a.len:
    if lower(a.c[i]) != lower(b.c[i]): return false
  true

func isBelow*(p, folder: FilePath): bool =
  ## p is strictly inside folder.
  if not p.valid or not folder.valid: return false
  if folder.isRoot: return not p.isRoot
  if p.len <= folder.len or p.c[folder.len] != '/': return false           # /docs does not cover /docs2
  for i in 0 ..< folder.len:
    if lower(p.c[i]) != lower(folder.c[i]): return false
  true

func mayUse*(rules: FolderRules; p: FilePath; need: Need): bool =
  ## Reading covers the folder itself (to list it); changing covers only what is inside it. Programs, manifests and the
  ## system policy can never be changed through a rule, whatever it says.
  if not p.valid: return false
  if need == needChange and not ring3MayWrite(p.c.toOpenArray(0, p.len - 1)): return false
  for i in 0 ..< rules.n:
    if need in rules.r[i].allows and (p.isBelow(rules.r[i].folder) or (need == needRead and same(p, rules.r[i].folder))):
      return true
  false

func setRule*(rules: var FolderRules; folder: FilePath; allows: set[Need]): bool =
  ## From now on exactly this for exactly this folder; {} removes its rule. False (and nothing changed) if there is no room.
  if not folder.valid: return false
  for i in 0 ..< rules.n:
    if same(rules.r[i].folder, folder):
      if allows == {}:
        dec rules.n
        rules.r[i] = rules.r[rules.n]
        rules.r[rules.n] = FolderRule()
      else: rules.r[i].allows = allows
      return true
  if allows == {}: return true
  if rules.n == MaxFolders: return false
  rules.r[rules.n] = FolderRule(folder: folder, allows: allows)
  inc rules.n
  true
