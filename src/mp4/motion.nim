## Single-reference P-slice motion-vector prediction and interpolation.
import reconstruct, bitstream, profile

type
  Motion* = object
    known*, inter*: bool
    x*, y*: int16
  MotionGrid* = object
    stride*: int
    cells*: seq[Motion]

func neighbor(grid: MotionGrid, x, y: int): Motion =
  if x >= 0 and x < grid.stride and y >= 0 and y < grid.cells.len div grid.stride:
    result = grid.cells[y*grid.stride+x]

func median(a, b, c: int16): int16 =
  max(min(a, b), min(max(a, b), c))

func predict(grid: MotionGrid, x, y, w, h: int, skip: bool): Motion =
  let a = grid.neighbor(x-1, y)
  var b = grid.neighbor(x, y-1)
  if skip and (not a.known or not b.known or
      (a.inter and a.x == 0 and a.y == 0) or (b.inter and b.x == 0 and b.y == 0)):
    return
  var c = grid.neighbor(x+w, y-1)
  if not c.known: c = grid.neighbor(x-1, y-1)
  if not b.known and not c.known: return a
  if w == 4 and h == 2:
    if y mod 4 == 0 and b.inter: return b
    if y mod 4 != 0 and a.inter: return a
  if w == 2 and h == 4:
    if x mod 4 == 0 and a.inter: return a
    if x mod 4 != 0 and c.inter: return c
  if ord(a.inter)+ord(b.inter)+ord(c.inter) == 1:
    if a.inter: return a
    if b.inter: return b
    return c
  result.x = median(a.x, b.x, c.x)
  result.y = median(a.y, b.y, c.y)

func pixel(p: Plane, x, y: int): int {.inline.} =
  p.pixels[clamp(y, 0, p.pixels.len div p.stride-1)*p.stride+clamp(x, 0, p.stride-1)].int

template six(a, b, c, d, e, f: int): int = a-5*b+20*c+20*d-5*e+f

func horizontal(p: Plane, x, y: int): int =
  six(p.pixel(x-2, y), p.pixel(x-1, y), p.pixel(x, y), p.pixel(x+1, y), p.pixel(x+2, y),
      p.pixel(x+3, y))

func halfX(p: Plane, x, y: int): int = clamp((p.horizontal(x, y)+16) shr 5, 0, 255)

func halfY(p: Plane, x, y: int): int =
  clamp((six(p.pixel(x, y-2), p.pixel(x, y-1), p.pixel(x, y), p.pixel(x, y+1),
    p.pixel(x, y+2), p.pixel(x, y+3))+16) shr 5, 0, 255)

func luma(p: Plane, xq, yq: int): int =
  let x = xq shr 2
  let y = yq shr 2
  let dx = xq and 3
  let dy = yq and 3
  if dx == 0 and dy == 0: return p.pixel(x, y)
  if dy == 0:
    let b = p.halfX(x, y)
    if dx == 2: return b
    return (b+p.pixel(x+dx div 2, y)+1) div 2
  if dx == 0:
    let h = p.halfY(x, y)
    if dy == 2: return h
    return (h+p.pixel(x, y+dy div 2)+1) div 2
  if (dx and dy and 1) != 0:
    return (p.halfX(x, y+dy div 2)+p.halfY(x+dx div 2, y)+1) div 2
  let j = clamp((six(p.horizontal(x, y-2), p.horizontal(x, y-1), p.horizontal(x, y),
    p.horizontal(x, y+1), p.horizontal(x, y+2), p.horizontal(x, y+3))+512) shr 10, 0, 255)
  if dx == 2 and dy == 2: return j
  if dx == 2: return (j+p.halfX(x, y+dy div 2)+1) div 2
  (j+p.halfY(x+dx div 2, y)+1) div 2

func chroma(p: Plane, xq, yq: int): int =
  let x = xq shr 3
  let y = yq shr 3
  let dx = xq and 7
  let dy = yq and 7
  ((8-dy)*((8-dx)*p.pixel(x, y)+dx*p.pixel(x+1, y)) +
    dy*((8-dx)*p.pixel(x, y+1)+dx*p.pixel(x+1, y+1))+32) shr 6

proc partition(s: var Bits, grid: var MotionGrid, planes: var array[3, Plane],
               reference: array[3, Plane], x, y, w, h: int, skip: bool) =
  var mv = grid.predict(x div 4, y div 4, w div 4, h div 4, skip)
  mv.inter = true
  mv.known = true
  if not skip:
    mv.x = cast[int16](mv.x.int+s.se(32768))
    mv.y = cast[int16](mv.y.int+s.se(32768))
  for row in y div 4..<(y+h) div 4:
    for col in x div 4..<(x+w) div 4:
      grid.cells[row*grid.stride+col] = mv
  for n, p in planes.mpairs:
    let scale = if n == 0: 1 else: 2
    for row in y div scale..<(y+h) div scale:
      for col in x div scale..<(x+w) div scale:
        let value = if n == 0: reference[n].luma(4*col+mv.x.int, 4*row+mv.y.int)
                    else: reference[n].chroma(8*col+mv.x.int, 8*row+mv.y.int)
        p.pixels[row*p.stride+col] = value.uint8

proc compensate*(s: var Bits, grid: var MotionGrid, planes: var array[3, Plane],
                 reference: array[3, Plane], x, y, kind: int, skip: bool) =
  profileScope("motion", detail = true)
  if kind < 3:
    let w = if kind == 2: 8 else: 16
    let h = if kind == 1: 8 else: 16
    for j in countup(0, 15, h):
      for i in countup(0, 15, w):
        s.partition(grid, planes, reference, x+i, y+j, w, h, skip)
  else:
    var types: array[4, int]
    for t in types.mitems: t = s.ue(3)
    for k, t in types:
      let w = if t in [2, 3]: 4 else: 8
      let h = if t in [1, 3]: 4 else: 8
      for j in countup(0, 7, h):
        for i in countup(0, 7, w):
          s.partition(grid, planes, reference, x+8*(k and 1)+i, y+8*(k div 2)+j, w, h, false)
