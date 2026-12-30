# SPDX-License-Identifier: GPL-2.0
## nimrl: the render server's command executor (bridge/rl_server.nim) as a program on NimixOS. The first program that is
## Nim, picolibc and raylib in one (ROADMAP 11); it answers whether the render server can be written in Nim.
##   nimrl         record the rldemo scene as draw commands, let the executor play them, present it
##   nimrl hold    ... and keep the screen for 8 s (the test takes a screendump)
##   nimrl bad     cut-off and invalid commands: refused, and nothing else happens
##   nimrl heap    50,000 strings and sequences come and go: the heap must not grow after the first round
##   nimrl crash   index past the end of a sequence: a message and exit code 1, not a wild read
import ../../../core/failed_check
import ../../../bridge/[rl_types, rl_protocol, rl_server]
import ../../../bridge/rl_c except Color, Vector2, Rectangle

proc printf(f: cstring) {.importc, header: "<stdio.h>", varargs.}
proc exitNow(code: cint) {.importc: "exit", header: "<stdlib.h>", noreturn.}
proc sbrk(n: int): pointer {.importc, header: "<unistd.h>".}
proc nimixSleep(ticks: culong) {.importc, header: "nimix_abi.h".}
proc IsWindowReady(): bool {.importc, cdecl.}
var argc {.importc: "cmdCount".}: cint
var argv {.importc: "cmdLine".}: cstringArray

const
  W = 640
  H = 400

func rgb(r, g, b: uint8): Color = Color(r: r, g: g, b: b, a: 255)

proc scene(b: var CmdBuf) =
  ## apps/c/rldemo/rldemo_scene.h, as records.
  template ints(xs: varargs[int]) = (for x in xs: b.putI(int32(x)))
  template v(px, py: float32) = b.putV(Vector2(x: px, y: py))
  b.rec(opBeginFrame): b.putU(0)
  b.rec(opClear): b.putC(rgb(245, 245, 245))
  b.rec(opRectI): (ints(20, 20, 200, 120); b.putC(rgb(102, 191, 255)))
  b.rec(opRectLinesI): (ints(20, 20, 200, 120); b.putC(rgb(0, 82, 172)))
  b.rec(opRectGradV): (ints(240, 20, 160, 120); b.putC(rgb(255, 161, 0)); b.putC(rgb(230, 41, 55)))
  b.rec(opCircleI): (ints(120, 260); b.putF(70); b.putC(rgb(0, 228, 48)))
  b.rec(opCircleLinesI): (ints(120, 260); b.putF(70); b.putC(rgb(0, 117, 44)))
  b.rec(opRectRounded):
    b.putR(Rectangle(x: 240, y: 170, width: 200, height: 110)); b.putF(0.3); ints(8); b.putC(rgb(200, 122, 255))
  b.rec(opTriangle): (v(520, 40); v(440, 160); v(600, 160); b.putC(rgb(190, 33, 55)))
  b.rec(opLine): (v(20, 360); v(620, 330); b.putF(3); b.putC(rgb(0, 0, 0)))
  b.rec(opRing):
    v(540, 260); b.putF(30); b.putF(60); b.putF(0); b.putF(270); ints(24); b.putC(rgb(255, 203, 0))
  b.rec(opText): (ints(30, 160, 20); b.putC(rgb(80, 80, 80)); b.putS("NimixOS + raylib"))
  b.rec(opText): (ints(30, 182, 10); b.putC(rgb(130, 130, 130)); b.putS("rlsw software renderer"))
  b.rec(opEndFrame): discard

proc window() =
  InitWindow(W, H, "nimrl")
  if not IsWindowReady():
    printf("nimrl: FAIL window\n")
    exitNow(1)

proc draw(hold: bool) =
  window()
  var b: CmdBuf
  var s: Session
  for _ in 0 ..< 3:
    b.reset()
    b.scene()
    s.execute(b)
    if not s.ok:
      printf("nimrl: FAIL the executor refused the scene\n")
      exitNow(1)
  printf("nimrl: presented %d records, %d bytes\n", cint(b.records), cint(b.data.len))
  if hold: nimixSleep(800)
  CloseWindow()

proc bad() =
  window()
  var whole: CmdBuf
  whole.rec(opClear): whole.putC(rgb(1, 2, 3))
  whole.rec(opRectI): (for x in 0 ..< 4: whole.putI(int32(x)); whole.putC(rgb(4, 5, 6)))
  var wrong = 0
  proc refused(b: CmdBuf): bool =
    var s: Session
    s.execute(b)
    not s.ok
  if refused(whole): inc wrong
  for cut in 1 ..< whole.data.len:
    if cut == 8: continue                       # exactly after the first record: a valid stream
    var b = whole
    b.data.setLen(cut)
    # fewer than 4 bytes left over are ignored by the executor, more are a cut-off record
    if refused(b) != ((if cut > 8: cut - 8 else: cut) >= 4): inc wrong
  var b: CmdBuf
  b.rec(opBeginTarget): b.putU(77)              # an id nobody created
  if not refused(b): inc wrong
  b.reset()
  b.rec(opCreateTarget): (b.putU(high(uint32)); b.putI(8); b.putI(8))
  if not refused(b): inc wrong
  CloseWindow()
  if wrong == 0: printf("nimrl: bad ok\n") else: printf("nimrl: FAIL %d wrong answers\n", cint(wrong))

proc heap() =
  var top: array[2, uint]
  var sum = 0
  for round in 0 .. 1:
    for i in 0 ..< 25_000:
      var words: seq[string]
      for j in 0 ..< i mod 7: words.add "word " & $(i * j)
      for w in words: sum += w.len
    top[round] = cast[uint](sbrk(0))
  if top[0] == top[1] and sum > 0: printf("nimrl: heap ok\n")
  else: printf("nimrl: FAIL the heap grew by %d bytes\n", cint(top[1] - top[0]))

proc crash() =
  var xs = @[1, 2, 3]
  let i = int(argc) + 4                         # 6; not a constant, so the compiler cannot refuse it
  printf("nimrl: FAIL read %d\n", cint(xs[i]))

reportFailedChecks()
let mode = if argc > 1: $argv[1] else: ""
case mode
of "", "hold": draw(hold = mode == "hold")
of "bad": bad()
of "heap": heap()
of "crash": crash()
else:                                           # whatever the user typed
  printf("nimrl [hold|bad|heap|crash]\n")
  exitNow(1)
printf("nimrl: ok\n")
