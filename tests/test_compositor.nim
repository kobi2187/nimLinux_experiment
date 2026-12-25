# SPDX-License-Identifier: GPL-2.0
## gfx/compositor.nim against a full repaint. The model below knows nothing about rectangles: it paints every window
## from the bottom up, pixel by pixel. What the compositor repaints must turn the old picture into exactly that one.
import std/random
import ../gfx/compositor

const
  W = 60
  H = 40
  Side = 48                                     # largest window here, so its pixels fit the table below
type Picture = array[H, array[W, uint32]]

var
  c: Compositor
  inside: array[MaxWindows, array[Side, array[Side, uint32]]]   # each window's own pixels
  stack: seq[tuple[win: WinId; at: Rect]]       # the model's windows, bottom first
  shown: Picture                                # what the compositor's paints have made
  nextColour = 1'u32

func R(x, y, w, h: int): Rect = Rect(x: int32(x), y: int32(y), w: int32(w), h: int32(h))

proc drawIn(win: WinId; part: Rect) =
  for y in max(0, int(part.y)) ..< min(Side, int(part.y) + int(part.h)):
    for x in max(0, int(part.x)) ..< min(Side, int(part.x) + int(part.w)):
      inside[int8(win)][y][x] = nextColour
      inc nextColour

proc fullRepaint(): Picture =
  for (win, at) in stack:
    for y in 0 ..< int(at.h):
      for x in 0 ..< int(at.w):
        let (sx, sy) = (int(at.x) + x, int(at.y) + y)
        if sx in 0 ..< W and sy in 0 ..< H: result[sy][sx] = inside[int8(win)][y][x]

proc frame(): int =
  ## Paint what the compositor says and compare. Returns the number of pixels painted.
  c.checkInvariants()
  let dirty = c.takeDirty()
  var times: array[H, array[W, int]]
  for p in c.paints(dirty):
    for y in 0 ..< int(p.at.h):
      for x in 0 ..< int(p.at.w):
        let (sx, sy) = (int(p.at.x) + x, int(p.at.y) + y)
        inc times[sy][sx]
        inc result
        shown[sy][sx] = case p.kind
          of pkBackground: 0'u32
          of pkWindow: inside[int8(p.win)][int(p.srcY) + y][int(p.srcX) + x]
  var asked = 0
  for r in dirty: asked += r.area
  doAssert asked == result, "the dirty region and the paints do not cover the same pixels"
  for row in times:
    for t in row: doAssert t <= 1, "a pixel was painted twice in one frame"
  doAssert shown == fullRepaint(), "the picture differs from a full repaint"
  doAssert c.takeDirty().len == 0, "a frame leaves nothing dirty"

proc start() =
  c = initCompositor(W, H)
  stack.setLen(0)
  for row in shown.mitems:
    for px in row.mitems: px = 0xFFFFFFFF'u32   # rubbish: the first frame must paint everything
  doAssert frame() == W * H

proc open(at: Rect): WinId =
  doAssert c.openWindow(at, result)
  drawIn(result, R(0, 0, Side, Side))
  stack.add (result, at)

proc indexOf(win: WinId): int =
  for i, s in stack: (if s.win == win: return i)
  doAssert false

proc put(win: WinId; at: Rect) =
  doAssert c.putWindow(win, at)
  stack[indexOf(win)].at = at

proc front(win: WinId) =
  c.toFront(win)
  let i = indexOf(win)
  let s = stack[i]
  stack.delete(i)
  stack.add s

proc back(win: WinId) =
  c.toBack(win)
  let i = indexOf(win)
  let s = stack[i]
  stack.delete(i)
  stack.insert(s, 0)

proc close(win: WinId) =
  c.closeWindow(win)
  stack.delete(indexOf(win))

proc draw(win: WinId; part: Rect) =
  drawIn(win, part)
  c.drawnInto(win, part)

block onlyWhatChanged:
  start()
  let a = open(R(5, 5, 20, 10))
  doAssert frame() == 200
  let b = open(R(15, 10, 20, 10))                 # covers 10 x 5 of a
  doAssert frame() == 200
  doAssert frame() == 0, "nothing happened, nothing is painted"
  draw(a, R(12, 6, 3, 3))
  doAssert frame() == 0, "a change under another window paints nothing"
  draw(a, R(8, 0, 4, 10))                         # half of it under b, from its row 5 down
  doAssert frame() == 4 * 10 - 2 * 5
  front(a); doAssert frame() == 50, "only what was covered"
  front(a); doAssert frame() == 0
  back(a); doAssert frame() == 50
  put(b, R(16, 10, 20, 10)); doAssert frame() == 210, "old and new place together"
  put(b, R(16, 10, 20, 10)); doAssert frame() == 0
  put(b, R(100, 100, 20, 10)); doAssert frame() == 200
  draw(b, R(0, 0, 20, 10)); doAssert frame() == 0, "off the screen"
  close(b); doAssert frame() == 0
  close(a); doAssert frame() == 200

block pointer:
  start()
  let a = open(R(5, 5, 20, 10))
  let b = open(R(15, 10, 20, 10))
  var w: WinId
  doAssert c.windowAt(15, 10, w) and w == b
  doAssert c.windowAt(14, 10, w) and w == a
  doAssert not c.windowAt(4, 5, w) and not c.windowAt(-1, -1, w) and not c.windowAt(high(int32), 0, w)

block refusals:
  start()
  var w: WinId
  for bad in [R(0, 0, 0, 5), R(0, 0, 5, -1), R(0, 0, MaxSide + 1, 5), R(0, 0, 5, int(high(int32)))]:
    doAssert not c.openWindow(bad, w)
  let a = open(R(1, 1, 5, 5))
  doAssert not c.putWindow(a, R(0, 0, 0, 0)) and c.place(a) == R(1, 1, 5, 5)
  for _ in 1 ..< MaxWindows: discard open(R(2, 2, 5, 5))
  doAssert not c.openWindow(R(0, 0, 5, 5), w), "one window too many"
  close(a)
  discard open(R(0, 0, 5, 5))
  discard frame()

block hugeNumbers:
  # Whatever a client sends as "the part I drew".
  start()
  let a = open(R(50, 30, 20, 20))
  discard frame()
  const Lo = int(low(int32))
  const Hi = int(high(int32))
  for part in [R(Lo, Lo, Hi, Hi), R(Hi, Hi, Hi, Hi), R(0, 0, Lo, Lo), R(5, 5, -1, 3)]:
    c.drawnInto(a, part)
    doAssert frame() == 0
  c.drawnInto(a, R(-5, -5, Hi, Hi))
  doAssert frame() == 100, "clipped to the window and the screen"
  for at in [R(Hi, Hi, 48, 48), R(Lo, Lo, 48, 48), R(-10, -10, 48, 48)]:
    put(a, at)
    c.drawnInto(a, R(0, 0, Hi, Hi))
    c.drawnInto(a, R(40, 40, 8, 8))             # its corner lies beyond the largest number
    discard frame()

block moreDirtyRectanglesThanFit:
  start()
  let a = open(R(0, 0, 48, 40))
  discard frame()
  for y in 0 ..< 13:
    for x in 0 ..< 16: draw(a, R(x * 3, y * 3, 1, 1))     # 208 single pixels
  discard frame()

block random:
  var painted, full = 0
  for seed in 1 .. 10:
    var r = initRand(seed)
    proc place(): Rect =
      R(r.rand(-30 .. W + 5), r.rand(-30 .. H + 5), 1 + r.rand(Side - 1), 1 + r.rand(Side - 1))
    start()
    let most = 1 + r.rand(MaxWindows - 1)
    for step in 0 ..< 100:
      for _ in 0 .. r.rand([0, 3, 20][r.rand(2)]):
        if stack.len == 0 or (stack.len < most and r.rand(3) == 0):
          discard open(place())
          continue
        let s = stack[r.rand(stack.high)]
        case r.rand(9)
        of 0: put(s.win, place())
        of 1: put(s.win, R(int(s.at.x) + r.rand(-2 .. 2), int(s.at.y) + r.rand(-2 .. 2), int(s.at.w), int(s.at.h)))
        of 2: front(s.win)
        of 3: back(s.win)
        of 4: close(s.win)
        else: draw(s.win, R(r.rand(-3 .. Side), r.rand(-3 .. Side), r.rand(12), r.rand(12)))
      painted += frame()
      full += W * H
      let (x, y) = (r.rand(W - 1), r.rand(H - 1))
      var w: WinId
      var want = -1
      for i, s in stack:
        if x in int(s.at.x) ..< int(s.at.x) + int(s.at.w) and y in int(s.at.y) ..< int(s.at.y) + int(s.at.h): want = i
      doAssert c.windowAt(int32(x), int32(y), w) == (want >= 0)
      if want >= 0: doAssert w == stack[want].win
  echo "random layouts: painted ", painted * 100 div full, " % of the pixels a full repaint would"

echo "PASS: compositor equals a full repaint, and paints no pixel twice"
