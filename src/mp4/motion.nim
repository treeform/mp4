## Single-reference P-slice motion-vector prediction and interpolation.
import reconstruct, bitstream, profile, rowprogress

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

# The caller supplies either an interior rectangle or an edge-extended patch.
# All taps lie in that rectangle. Six byte taps fit in a signed 16-bit sum,
# and the vertical pass over those sums fits in a signed 32-bit accumulator.
type Pixels = ptr UncheckedArray[uint8]

{.push overflowChecks: off.}
template six(a, b, c, d, e, f: int32): int32 =
  (a+f) - 5*(b+e) + 20*(c+d)

func tap(src: Pixels, i, step: int): int32 {.inline.} =
  six(src[i-2*step].int32, src[i-step].int32, src[i].int32,
      src[i+step].int32, src[i+2*step].int32, src[i+3*step].int32)

func half(sum: int32): int32 {.inline.} =
  clamp((sum+16) shr 5, 0'i32, 255'i32)

proc lumaBlock(src, dst: Pixels, origin, stride, dest, pitch, w, h, dx, dy: int) =
  template fill(value: untyped) =
    for row in 0..<h:
      for col in 0..<w:
        let i {.inject.} = origin + row*stride + col
        dst[dest + row*pitch + col] = value.uint8
  if dx == 0 or dy == 0:
    let step = if dx == 0: stride else: 1
    let phase = dx+dy
    if phase == 2:
      fill(half(tap(src, i, step)))
    else:
      let offset = (phase div 2)*step
      fill((half(tap(src, i, step)) + src[i+offset].int32 + 1) shr 1)
  elif (dx and dy and 1) != 0:
    let xOffset = dx div 2
    let yOffset = (dy div 2)*stride
    fill((half(tap(src, i+yOffset, 1)) + half(tap(src, i+xOffset, stride)) + 1) shr 1)
  else:
    # Neighbouring diagonal samples reuse five of six horizontal filter rows.
    var sums {.noinit.}: array[21*16, int16]
    for row in 0..<h+5:
      for col in 0..<w:
        sums[row*16+col] = tap(src, origin+(row-2)*stride+col, 1).int16
    for row in 0..<h:
      for col in 0..<w:
        let k = row*16+col
        template at(r: int): int32 = sums[k+r*16].int32
        let middle = clamp((six(at(0), at(1), at(2), at(3), at(4), at(5))+512) shr 10,
                           0'i32, 255'i32)
        let pixel = if dx != 2:
            (middle + half(tap(src, origin+row*stride+col+dx div 2, stride))+1) shr 1
          elif dy != 2:
            (middle + half(at(2+dy div 2))+1) shr 1
          else: middle
        dst[dest+row*pitch+col] = pixel.uint8

proc chromaBlock(src, dst: Pixels, origin, stride, dest, pitch, w, h, dx, dy: int) =
  let ax = dx.int32
  let ay = dy.int32
  for row in 0..<h:
    for col in 0..<w:
      let i = origin+row*stride+col
      let upper = (8-ax)*src[i].int32 + ax*src[i+1].int32
      let lower = (8-ax)*src[i+stride].int32 + ax*src[i+stride+1].int32
      dst[dest+row*pitch+col] = (((8-ay)*upper+ay*lower+32) shr 6).uint8
{.pop.}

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

  # The unchecked pixel kernels operate only within this validated partition.
  const maxBlock = when isLuma: 16 else: 8
  if w notin 1..maxBlock or h notin 1..maxBlock or dst.stride <= 0 or x < 0 or y < 0 or
      x > dst.stride-w or y > dst.pixels.len div dst.stride-h:
    raise newException(IndexDefect, "Invalid motion partition")

  template interpolate(src: untyped, origin, srcStride: int) =
    let source = cast[Pixels](src[0].addr)
    let target = cast[Pixels](dst.pixels[0].addr)
    when isLuma:
      lumaBlock(source, target, origin, srcStride, y*dst.stride+x, dst.stride, w, h, dx, dy)
    else:
      chromaBlock(source, target, origin, srcStride, y*dst.stride+x, dst.stride, w, h, dx, dy)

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
               reference: array[3, Plane], x, y, w, h: int, skip: bool, ready: ptr RowProgress) =
  var mv = grid.predict(x div 4, y div 4, w div 4, h div 4, skip)
  mv.inter = true
  mv.known = true
  if not skip:
    mv.x = cast[int16](mv.x.int+s.se(32768))
    mv.y = cast[int16](mv.y.int+s.se(32768))
  for row in y div 4..<(y+h) div 4:
    for col in x div 4..<(x+w) div 4:
      grid.cells[row*grid.stride+col] = mv
  # The six-tap filter reads up to three lines below the displaced block.
  if ready != nil:
    let height = planes[0].pixels.len div planes[0].stride
    ready.waitForLines(clamp(y+h+(mv.y.int shr 2)+3, 1, height))
  predictBlock(planes[0], reference[0], x, y, w, h, mv, true)
  for n in 1..2:
    predictBlock(planes[n], reference[n], x div 2, y div 2, w div 2, h div 2, mv, false)

proc compensate*(s: var Bits, grid: var MotionGrid, planes: var array[3, Plane],
                 reference: array[3, Plane], x, y, kind: int, skip: bool, ready: ptr RowProgress = nil) =
  profileScope("motion", detail = true)
  if kind < 3:
    let w = if kind == 2: 8 else: 16
    let h = if kind == 1: 8 else: 16
    for j in countup(0, 15, h):
      for i in countup(0, 15, w):
        s.partition(grid, planes, reference, x+i, y+j, w, h, skip, ready)
  else:
    var types: array[4, int]
    for t in types.mitems: t = s.ue(3)
    for k, t in types:
      let w = if t in [2, 3]: 4 else: 8
      let h = if t in [1, 3]: 4 else: 8
      for j in countup(0, 7, h):
        for i in countup(0, 7, w):
          s.partition(grid, planes, reference, x+8*(k and 1)+i, y+8*(k div 2)+j, w, h, false, ready)
