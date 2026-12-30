# SPDX-License-Identifier: GPL-2.0
## Which pixels of the screen have to be painted again, and from which window.
##
## Pure geometry: no pixels, no allocation, no raylib. The render server tells it what happened (a window opened, moved,
## came to the front, was drawn into); once per frame it takes the dirty part of the screen and paints it:
##
##   let dirty = c.takeDirty()
##   for p in c.paints(dirty): ...         # copy this rectangle from that window, or the background
##   for r in dirty: ...                   # show this part of the screen
##
## Every dirty pixel comes exactly once in `paints`, from the topmost window there. A change nobody can see (under
## another window, off the screen) makes nothing dirty. Windows are opaque rectangles; how one looks inside is not
## known here.
## Host-tested against a full repaint, pixel for pixel (tests/test_compositor.nim).

const
  MaxWindows* = 32
  MaxDirty* = 32            ## more separate dirty rectangles than this are joined: some pixels too many, never too few
  MaxSide* = 16384          ## largest width or height of a window

type
  Rect* = object
    x*, y*, w*, h*: int32   ## empty if w or h is not above 0
  WinId* = distinct int8

  Region* = object          ## rectangles that do not overlap
    rects: array[MaxDirty, Rect]
    n: int

  Compositor* = object
    screen: Rect
    places: array[MaxWindows, Rect]
    order: array[MaxWindows, WinId]      ## the open windows, bottom first
    open: int
    dirty: Region

  PaintKind* = enum pkBackground, pkWindow
  Paint* = object
    at*: Rect                            ## on the screen
    case kind*: PaintKind
    of pkBackground: discard
    of pkWindow:
      win*: WinId
      srcX*, srcY*: int32                ## the same rectangle's corner inside the window

func `==`*(a, b: WinId): bool {.borrow.}

# ── rectangles ─────────────────────────────────────────────────────

# int is 64 bits: the sums cannot overflow, whatever a client sends.
func right(r: Rect): int = int(r.x) + int(r.w)
func bottom(r: Rect): int = int(r.y) + int(r.h)
func isEmpty*(r: Rect): bool = r.w <= 0 or r.h <= 0
func area*(r: Rect): int = (if r.isEmpty: 0 else: int(r.w) * int(r.h))

func span(x0, y0, x1, y1: int): Rect =
  ## From corner to corner; empty if they are the wrong way round.
  if x1 <= x0 or y1 <= y0: Rect()
  else: Rect(x: int32(x0), y: int32(y0), w: int32(x1 - x0), h: int32(y1 - y0))

func overlap(a, b: Rect): Rect =
  if a.isEmpty or b.isEmpty: Rect()
  else: span(max(int(a.x), int(b.x)), max(int(a.y), int(b.y)), min(a.right, b.right), min(a.bottom, b.bottom))

func around(a, b: Rect): Rect =
  ## The smallest rectangle that holds both.
  span(min(int(a.x), int(b.x)), min(int(a.y), int(b.y)), max(a.right, b.right), max(a.bottom, b.bottom))

func without(r, hole: Rect): array[4, Rect] =
  ## What is left of `r` around `hole` (which lies inside r): above, below, left, right. Some may be empty.
  [span(int(r.x), int(r.y), r.right, int(hole.y)),
   span(int(r.x), hole.bottom, r.right, r.bottom),
   span(int(r.x), int(hole.y), int(hole.x), hole.bottom),
   span(hole.right, int(hole.y), r.right, hole.bottom)]

# ── regions ────────────────────────────────────────────────────────

func len*(g: Region): int = g.n
iterator items*(g: Region): Rect =
  for i in 0 ..< g.n: yield g.rects[i]

proc removeAt(g: var Region; i: int) =
  dec g.n
  g.rects[i] = g.rects[g.n]

proc add(g: var Region; r: Rect) =
  if r.isEmpty: return
  for have in g:
    let both = overlap(r, have)
    if not both.isEmpty:
      for part in r.without(both): g.add(part)       # each part is smaller and misses `have`
      return
  if g.n < MaxDirty:
    g.rects[g.n] = r
    inc g.n
    return
  # Full: join it with the one that grows least by it, and with whatever the result then touches.
  var best = 0
  var bestCost = high(int)
  for i in 0 ..< g.n:
    let cost = around(r, g.rects[i]).area - g.rects[i].area
    if cost < bestCost: (best = i; bestCost = cost)
  var joined = around(r, g.rects[best])
  g.removeAt(best)
  var i = 0
  while i < g.n:
    if overlap(joined, g.rects[i]).isEmpty: inc i
    else:
      joined = around(joined, g.rects[i])
      g.removeAt(i)
      i = 0
  g.rects[g.n] = joined
  inc g.n

# ── windows ────────────────────────────────────────────────────────

func levelOf(c: Compositor; win: WinId): int =
  ## Its place in the order, 0 = bottom; -1 if it is not open.
  for i in 0 ..< c.open:
    if c.order[i] == win: return i
  -1

func isOpen*(c: Compositor; win: WinId): bool = c.levelOf(win) >= 0

func level(c: Compositor; win: WinId): int =
  result = c.levelOf(win)
  doAssert result >= 0, "compositor: the window is not open"

func place*(c: Compositor; win: WinId): Rect =
  doAssert c.isOpen(win), "compositor: the window is not open"
  c.places[int8(win)]

func placeAt(c: Compositor; level: int): Rect = c.places[int8(c.order[level])]

func isAllowed(r: Rect): bool = r.w in 1'i32 .. int32(MaxSide) and r.h in 1'i32 .. int32(MaxSide)

proc initCompositor*(width, height: int32): Compositor =
  ## No windows, and the whole screen to paint.
  result.screen = Rect(w: width, h: height)
  doAssert result.screen.isAllowed, "compositor: no such screen size"
  result.dirty.add(result.screen)

proc spoil(c: var Compositor; r: Rect; above: int) =
  ## The part of `r` that no window from level `above` upwards covers is dirty.
  let r = overlap(r, c.screen)
  if r.isEmpty: return
  for i in above ..< c.open:
    let hidden = overlap(r, c.placeAt(i))
    if not hidden.isEmpty:
      for part in r.without(hidden): c.spoil(part, i + 1)
      return
  c.dirty.add(r)

proc openWindow*(c: var Compositor; at: Rect; win: var WinId): bool =
  ## A new window, in front of all others. False: too many windows, or no such size.
  if c.open == MaxWindows or not at.isAllowed: return false
  for slot in 0 ..< MaxWindows:
    if not c.isOpen(WinId(slot)):
      win = WinId(slot)
      break
  c.places[int8(win)] = at
  c.order[c.open] = win
  inc c.open
  c.spoil(at, c.open)
  true

proc closeWindow*(c: var Compositor; win: WinId) =
  let level = c.level(win)
  c.spoil(c.place(win), level + 1)
  for i in level ..< c.open - 1: c.order[i] = c.order[i + 1]
  dec c.open

proc putWindow*(c: var Compositor; win: WinId; at: Rect): bool =
  ## Move it, resize it, or both. False: no such size.
  if not at.isAllowed: return false
  let level = c.level(win)
  if at == c.place(win): return true
  c.spoil(c.place(win), level + 1)
  c.places[int8(win)] = at
  c.spoil(at, level + 1)
  true

proc toFront*(c: var Compositor; win: WinId) =
  let level = c.level(win)
  for i in level + 1 ..< c.open:             # what covered it no longer does
    c.spoil(overlap(c.place(win), c.placeAt(i)), c.open)
  for i in level ..< c.open - 1: c.order[i] = c.order[i + 1]
  c.order[c.open - 1] = win

proc toBack*(c: var Compositor; win: WinId) =
  let level = c.level(win)
  for i in 0 ..< level:                      # those now cover it, where nothing else does
    c.spoil(overlap(c.place(win), c.placeAt(i)), level + 1)
  for i in countdown(level, 1): c.order[i] = c.order[i - 1]
  c.order[0] = win

proc drawnInto*(c: var Compositor; win: WinId; part: Rect) =
  ## The window's own pixels changed there (in its coordinates; what lies outside it is ignored).
  let level = c.level(win)
  let at = c.place(win)
  let inside = overlap(part, Rect(w: at.w, h: at.h))
  if inside.isEmpty: return
  let x = int(at.x) + int(inside.x)
  let y = int(at.y) + int(inside.y)
  # Cut to the screen before it is a Rect again: the corner may not fit in one.
  c.spoil(span(max(x, 0), max(y, 0), min(x + int(inside.w), c.screen.right), min(y + int(inside.h), c.screen.bottom)),
          level + 1)

func windowAt*(c: Compositor; x, y: int32; win: var WinId): bool =
  ## The window seen at this pixel. False: the background, or off the screen.
  let pixel = overlap(Rect(x: x, y: y, w: 1, h: 1), c.screen)
  for i in countdown(c.open - 1, 0):
    if not overlap(pixel, c.placeAt(i)).isEmpty:
      win = c.order[i]
      return true
  false

# ── painting ───────────────────────────────────────────────────────

proc takeDirty*(c: var Compositor): Region =
  ## What has to be painted now. What changes from here on belongs to the next frame.
  result = c.dirty
  c.dirty.n = 0

iterator paints*(c: Compositor; dirty: Region): Paint =
  ## Every pixel of `dirty` once, from whatever is on top there.
  # Each step takes one entry and puts back at most four, one level lower.
  var todo: array[3 * MaxWindows + 1, tuple[r: Rect; level: int]]
  for whole in dirty:
    var n = 1
    todo[0] = (whole, c.open - 1)
    while n > 0:
      dec n
      let (r, top) = todo[n]
      var level = top
      while level >= 0 and overlap(r, c.placeAt(level)).isEmpty: dec level
      if level < 0: yield Paint(at: r, kind: pkBackground)
      else:
        let at = c.placeAt(level)
        let seen = overlap(r, at)
        for part in r.without(seen):
          if not part.isEmpty:
            todo[n] = (part, level - 1)
            inc n
        yield Paint(at: seen, kind: pkWindow, win: c.order[level],
                    srcX: int32(int(seen.x) - int(at.x)), srcY: int32(int(seen.y) - int(at.y)))

proc checkInvariants*(c: Compositor) =
  for i in 0 ..< c.open:
    doAssert int8(c.order[i]) in 0'i8 ..< int8(MaxWindows), "compositor: an impossible window in the order"
    doAssert c.levelOf(c.order[i]) == i, "compositor: a window is in the order twice"
    doAssert c.placeAt(i).isAllowed, "compositor: a window without a size"
  for i in 0 ..< c.dirty.n:
    let r = c.dirty.rects[i]
    doAssert not r.isEmpty and overlap(r, c.screen) == r, "compositor: a dirty rectangle is empty or off the screen"
    for j in 0 ..< i: doAssert overlap(r, c.dirty.rects[j]).isEmpty, "compositor: two dirty rectangles overlap"
