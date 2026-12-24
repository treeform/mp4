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

template six(a, b, c, d, e, f: int): int = a-5*b+20*c+20*d-5*e+f

func horizontal(src: openArray[uint8], i: int): int {.inline.} =
  six(src[i-2].int, src[i-1].int, src[i].int, src[i+1].int, src[i+2].int, src[i+3].int)

func halfX(src: openArray[uint8], i: int): int {.inline.} =
  clamp((horizontal(src, i)+16) shr 5, 0, 255)

func halfY(src: openArray[uint8], i, stride: int): int {.inline.} =
  clamp((six(src[i-2*stride].int, src[i-stride].int, src[i].int, src[i+stride].int,
    src[i+2*stride].int, src[i+3*stride].int)+16) shr 5, 0, 255)

func luma(src: openArray[uint8], i, stride, dx, dy: int): int =
  if dy == 0:
    let b = halfX(src, i)
    if dx == 2: return b
    return (b+src[i+dx div 2].int+1) shr 1
  if dx == 0:
    let h = halfY(src, i, stride)
    if dy == 2: return h
    return (h+src[i+(dy div 2)*stride].int+1) shr 1
  if (dx and dy and 1) != 0:
    return (halfX(src, i+(dy div 2)*stride)+halfY(src, i+dx div 2, stride)+1) shr 1
  let j = clamp((six(horizontal(src, i-2*stride), horizontal(src, i-stride),
    horizontal(src, i), horizontal(src, i+stride), horizontal(src, i+2*stride),
    horizontal(src, i+3*stride))+512) shr 10, 0, 255)
  if dx == 2 and dy == 2: return j
  if dx == 2: return (j+halfX(src, i+(dy div 2)*stride)+1) shr 1
  (j+halfY(src, i+dx div 2, stride)+1) shr 1

proc predictBlock(dst: var Plane, reference: Plane, x, y, w, h: int,
                  mv: Motion, isLuma: static bool) =
  const shift = when isLuma: 2 else: 3
  const mask = (1 shl shift)-1
  let
    sx = x + (mv.x.int shr shift)
    sy = y + (mv.y.int shr shift)
    dx = mv.x.int and mask
    dy = mv.y.int and mask
    width = reference.stride
    height = reference.pixels.len div width
  if dx == 0 and dy == 0:
    let inside = sx >= 0 and sx+w <= width
    for row in 0..<h:
      let src = clamp(sy+row, 0, height-1)*width
      let dest = (y+row)*dst.stride+x
      if inside:
        copyMem(addr dst.pixels[dest], addr reference.pixels[src+sx], w)
      else:
        for col in 0..<w:
          dst.pixels[dest+col] = reference.pixels[src+clamp(sx+col, 0, width-1)]
    return

  template interpolate(src: untyped, origin, srcStride: int) =
    for row in 0..<h:
      let source = origin+row*srcStride
      let dest = (y+row)*dst.stride+x
      for col in 0..<w:
        let i = source+col
        when isLuma:
          dst.pixels[dest+col] = luma(src, i, srcStride, dx, dy).uint8
        else:
          let upper = (8-dx)*src[i].int + dx*src[i+1].int
          let lower = (8-dx)*src[i+srcStride].int + dx*src[i+srcStride+1].int
          dst.pixels[dest+col] = (((8-dy)*upper+dy*lower+32) shr 6).uint8

  # The six-tap luma filter needs two samples before and three after.
  # Extend the reference edge once per partition when the filter crosses it.
  const before = when isLuma: 2 else: 0
  const after = when isLuma: 3 else: 1
  if sx >= before and sy >= before and sx+w+after <= width and sy+h+after <= height:
    interpolate(reference.pixels, sy*width+sx, width)
  else:
    const maxStride = (when isLuma: 16 else: 8) + before + after
    var patch {.noinit.}: array[maxStride*maxStride, uint8]
    let stride = w+before+after
    for row in 0..<h+before+after:
      let source = clamp(sy+row-before, 0, height-1)*width
      for col in 0..<stride:
        patch[row*stride+col] = reference.pixels[source+clamp(sx+col-before, 0, width-1)]
    interpolate(patch, before*stride+before, stride)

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
  predictBlock(planes[0], reference[0], x, y, w, h, mv, true)
  for n in 1..2:
    predictBlock(planes[n], reference[n], x div 2, y div 2, w div 2, h div 2, mv, false)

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
