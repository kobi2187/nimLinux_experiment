# SPDX-License-Identifier: GPL-2.0
## Writes the generated files of the contracts (ipc/ports/contract.nim, servers/dispatch/dispatch_contract.nim).
##   gen_contract header <path>     libnimix/nimix_contract.h
##   gen_contract vectors <path>    tests/libnimix/port_vectors.txt
##   gen_contract dispatch <path>   libnimix/nimix_dispatch_contract.h
import std/os
import ../ipc/ports/contract
import ../servers/dispatch/dispatch_contract

when isMainModule:
  if paramCount() == 2:
    case paramStr(1)
    of "header": writeFile(paramStr(2), generateHeader()); quit(0)
    of "vectors": writeFile(paramStr(2), generateVectors()); quit(0)
    of "dispatch": writeFile(paramStr(2), generateDispatchHeader()); quit(0)
    else: discard                       # any other word: the usage line
  quit("usage: gen_contract header|vectors|dispatch <path>", 2)
