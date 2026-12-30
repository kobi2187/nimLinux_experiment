# SPDX-License-Identifier: GPL-2.0
## Say which check failed. Nim built with --os:any (the kernel, and programs that use a C library) ends on a failed check
## or an unhandled exception without a word unless the program installs a hook. The text goes to the C `stderr`: the
## serial console in the kernel (arch/x86_64/rtl_stubs.c), the program's console in a program (libnimix).
import system/ansi_c

proc sayFailedCheck(e: ref Exception) {.nimcall, tags: [], gcsafe, raises: [].} =
  # Nothing is allocated here: the failure may be about the heap.
  rawWrite(cstderr, "\nError: ")
  if e.msg.len > 0: rawWriteString(cstderr, cstring(e.msg), e.msg.len)
  rawWrite(cstderr, " [")
  if e.name != nil: rawWrite(cstderr, e.name)
  rawWrite(cstderr, "]\n")

proc reportFailedChecks*() =
  ## Call first thing.
  unhandledExceptionHook = sayFailedCheck
