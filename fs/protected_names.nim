# SPDX-License-Identifier: GPL-2.0
## Files a ring-3 program may never write: programs, their manifests and the system policy.
##
## The launcher decides what a program is granted from `NAME.mf` and `system.pol`, so a program that can write
## them grants itself anything. STOPGAP: the file syscalls have no caller identity, so this refuses by name for
## everyone in ring 3 (reads stay open). It goes away with the syscalls when files move behind the file server
## (ROADMAP tasks 6 and 7); user approvals never offer these files either (DECISIONS 2026-12-24).
##
## Pure, tested in tests/test_protected_names.nim. The name is read the way FatFs reads it (create_name in
## vendor/fatfs/ff.c): `/` and `\` both separate, trailing separators, dots and spaces are ignored, case does not
## matter, and a control character ends the path. FatFs would silently stop there, so such a path is refused.

const ProtectedExts = ["mf", "pol", "elf", "wasm", "was"]
  ## "was" is the 8.3 alias of .wasm (NAME~1.WAS); the other extensions are the same in both forms.

func lower(c: char): char = (if c in {'A'..'Z'}: chr(ord(c) + 32) else: c)

func ring3MayWrite*(path: openArray[char]): bool =
  ## `path` without its terminating NUL.
  for c in path:
    if c < ' ': return false
  var last = path.len - 1
  while last >= 0 and path[last] in {'/', '\\'}: dec last
  while last >= 0 and path[last] in {'.', ' '}: dec last
  if last < 0 or path[last] in {'/', '\\'}: return false        # no file name at all
  var dot = last
  while dot >= 0 and path[dot] notin {'.', '/', '\\'}: dec dot
  if dot < 0 or path[dot] != '.': return true                    # no extension
  for ext in ProtectedExts:
    if last - dot == ext.len:
      var same = true
      for i in 0 ..< ext.len:
        if lower(path[dot + 1 + i]) != ext[i]: same = false
      if same: return false
  true
