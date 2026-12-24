# SPDX-License-Identifier: GPL-2.0
## Which files a ring-3 program may write (fs/protected_names.nim).
import std/unittest
import ../fs/protected_names

proc may(s: string): bool = ring3MayWrite(s.toOpenArray(0, s.len - 1))

suite "files a program may never write":
  test "policy, manifests and programs, in every spelling FatFs accepts":
    for name in ["system.pol", "keylog.mf", "ls.elf", "counter.wasm"]:
      for spelling in [name, "/" & name, "//" & name, "\\" & name, "0:" & name, name & ".", name & " ", name & " . .",
                       name & "/", name & "\\", "docs/" & name, "a.txt/" & name, "a b." & name]:
        checkpoint spelling
        check not may(spelling)
    check not may("SYSTEM.POL") and not may("KeyLog.Mf") and not may("KEYCLI~1.ELF") and not may("COUNTE~1.WAS")

  test "a control character ends a FatFs path early, so it is refused":
    check not may("keylog.mf\x01.txt")
    check not may("a.txt\n")

  test "no file name":
    for s in ["", "/", ".", "..", " ", "docs/..", "///"]: check not may(s)

  test "ordinary files are not affected":
    for s in ["/LCTEST.TXT", "notes", "docs/notes.txt", "my file.txt", "a.mfx", "mf", "pol", "x.elf.txt", "system.pol.bak",
              "dir.mf/notes", "a.m", "caf\xE9.txt"]:
      checkpoint s
      check may(s)
