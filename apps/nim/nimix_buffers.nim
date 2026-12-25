# NimixOS buffers — client side of ipc/buffers for ELF apps.
# Big data moves by handle; mutable memory is never shared (bulk_data.md). To send one, attach it to a message on a
# channel (nimixos/dispatch_api.writeWith). Errors are negative (-ord(BufError)); handles are per-task values.

proc nimixBufCreate*(size: int): int {.importc, cdecl.}
proc nimixBufMap*(h: uint32): pointer {.importc, cdecl.}
proc nimixBufClose*(h: uint32): int {.importc, cdecl.}
proc nimixBufSeal*(h: uint32): int {.importc, cdecl.}
proc nimixBufReturn*(h: uint32): int {.importc, cdecl.}
