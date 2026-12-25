# NimixOS cat app — print a file. Like ls it still uses the old file calls, which are open to every program;
# both move to the file server when those calls go (ROADMAP 7).
import nimix_common
import nimix_entry

proc nimixFsRead(path: cstring; buf: pointer; len: int): int {.importc, cdecl.}

var data: array[64 * 1024, char]

proc appMain*() {.exportc.} =
  nimixAppInit()   # module init first: --noMain skips it (nimix_entry)
  var path: array[256, char]
  if nimixGetArgs(addr path[0], path.len - 1) <= 0 or path[0] == '\0':
    write("usage: cat <file>\n"); nimixExit(1)
  let n = nimixFsRead(cast[cstring](addr path[0]), addr data[0], data.len)
  if n < 0:
    write("cat: "); write($cast[cstring](addr path[0])); write(": not found\n"); nimixExit(1)
  if n > 0: nimixWrite(addr data[0], n)
  if n == data.len: write("\ncat: only the first 64 KB are shown\n")
  nimixExit(0)
