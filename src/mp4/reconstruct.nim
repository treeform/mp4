## Frame reconstruction for progressive 8-bit AVC intra pictures.
import std/algorithm
import cavlc, container

type Plane* = object
  stride*: int
  pixels*: seq[uint8]
  counts*, modes*: seq[int8]

proc initContexts*(p: var Plane, luma: bool) =
  p.counts.setLen(p.pixels.len div 16)
  if luma:
    p.modes.setLen(p.counts.len)
    p.modes.fill(2'i8) # Default for inter, skipped, PCM and intra16 neighbours.

proc initPlane*(width, height: int, luma: bool): Plane =
  result.stride = width
  result.pixels.setLen(width*height)
  result.initContexts(luma)

func cell*(p: Plane, x, y: int): int {.inline.} =
  (y div 4)*(p.stride div 4) + x div 4

func context*(p: Plane, x, y: int): int {.inline.} =
  let i = p.cell(x, y)
  let left = if x > 0: int(p.counts[i-1]) else: 0
  let top = if y > 0: int(p.counts[i-p.stride div 4]) else: 0
  if x > 0 and y > 0: (left+top+1) div 2 else: left+top

const
  Factors = [[10, 13, 16], [11, 14, 18], [13, 16, 20],
             [14, 18, 23], [16, 20, 25], [18, 23, 29]]
  ChromaQp* = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
    20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 29, 30, 31, 32, 32, 33, 34, 34, 35, 35,
    36, 36, 37, 37, 37, 38, 38, 38, 39, 39, 39, 39]

proc transform(b: var Coeffs, base, step: int, hadamard: bool) =
  let
    a = b[base]
    c = b[base+2*step]
    v = b[base+step]
    w = b[base+3*step]
  if hadamard:
    b[base] = a+v+c+w
    b[base+step] = a+v-c-w
    b[base+2*step] = a-v-c+w
    b[base+3*step] = a-v+c-w
  else:
    let lo = (v shr 1)-w
    let hi = v+(w shr 1)
    b[base] = a+c+hi
    b[base+step] = a-c+lo
    b[base+2*step] = a-c-lo
    b[base+3*step] = a+c-hi

proc scaleDc*(dc: var Coeffs, qp: int, chroma: bool) =
  let scale = Factors[qp mod 6][0] shl (qp div 6)
  if chroma:
    let a = dc[0]+dc[1]
    let b = dc[0]-dc[1]
    let c = dc[2]+dc[3]
    let d = dc[2]-dc[3]
    for i, v in [a+c, b+d, a-c, b-d]: dc[i] = (v*scale) shr 1
  else:
    for i in 0..3: dc.transform(i*4, 1, true)
    for i in 0..3: dc.transform(i, 4, true)
    for v in dc.mitems: v = (v*scale+2) shr 2

proc addResidual*(p: var Plane, x, y, qp: int, b: var Coeffs, count: int,
                  separateDc: bool, dc: int) =
  # A DC-only inverse transform adds the same amount to all sixteen pixels.
  if count == 0 or (count == 1 and not separateDc and b[0] != 0):
    let level = if separateDc: dc else: (b[0]*Factors[qp mod 6][0]) shl (qp div 6)
    let delta = (level+32) shr 6
    if delta != 0:
      for row in 0..<4:
        let start = (y+row)*p.stride+x
        for col in 0..<4:
          p.pixels[start+col] = clamp(p.pixels[start+col].int+delta, 0, 255).uint8
    return
  for i in 0..15:
    let factor = Factors[qp mod 6][(i and 1)+((i shr 2) and 1)]
    b[i] = (b[i]*factor) shl (qp div 6)
  if separateDc: b[0] = dc
  for i in 0..3: b.transform(i*4, 1, false)
  for i in 0..3: b.transform(i, 4, false)
  for j in 0..3:
    for i in 0..3:
      let off = (y+j)*p.stride+x+i
      p.pixels[off] = clamp(p.pixels[off].int + ((b[j*4+i]+32) shr 6), 0, 255).uint8

type Edge = array[-1..15, int]

func half(a, b: int): int = (a+b+1) shr 1
func quarter(a, b, c: int): int = (a+2*b+c+2) shr 2

func verticalRight(x, y: int, top, left: Edge): int =
  let z = 2*x-y
  let n = x-(y shr 1)
  if z == -1: quarter(left[0], top[-1], top[0])
  elif z < -1: quarter(left[y-1], left[y-2], left[y-3])
  elif (z and 1) == 0: half(top[n-1], top[n])
  else: quarter(top[n-2], top[n-1], top[n])

func verticalLeft(x, y: int, e: Edge, last: int): int =
  let n = x+(y shr 1)
  if (y and 1) == 0: half(e[min(n, last)], e[min(n+1, last)])
  else: quarter(e[min(n, last)], e[min(n+1, last)], e[min(n+2, last)])

proc predict*(p: var Plane, x, y, size, mode: int, topRight = true) =
  ## Modes 0, 1 and 2 are vertical, horizontal and DC on all planes.
  let hasTop = y > 0
  let hasLeft = x > 0
  require((mode notin [0, 3, 7] or hasTop) and
    (mode notin [1, 8] or hasLeft) and
    (mode notin [4, 5, 6] or (hasTop and hasLeft)) and
    (size == 4 or mode != 3 or hasLeft), "Unavailable intra prediction edge")
  var top, left: Edge
  if hasTop and hasLeft:
    top[-1] = int(p.pixels[(y-1)*p.stride+x-1])
    left[-1] = top[-1]
  for i in 0..<size:
    if hasTop: top[i] = int(p.pixels[(y-1)*p.stride+x+i])
    if hasLeft: left[i] = int(p.pixels[(y+i)*p.stride+x-1])
  if size == 4:
    for i in 4..7:
      top[i] = if hasTop and topRight and x+i < p.stride:
                 int(p.pixels[(y-1)*p.stride+x+i]) else: top[3]
  var dc: array[2, array[2, int]]
  if mode == 2:
    for by in 0..ord(size == 8):
      for bx in 0..ord(size == 8):
        let n = if size == 8: 4 else: size
        var sum, count: int
        if hasTop and (size != 8 or bx >= by or not hasLeft):
          for k in 0..<n: sum += top[4*bx+k]
          count += n
        if hasLeft and (size != 8 or by >= bx or not hasTop):
          for k in 0..<n: sum += left[4*by+k]
          count += n
        dc[by][bx] = if count == 0: 128 else: (sum+count div 2) div count
  var a, b, c: int
  let mid = size div 2-1
  if mode == 3 and size != 4:
    for k in 1..mid+1:
      b += k*(top[mid+k]-top[mid-k])
      c += k*(left[mid+k]-left[mid-k])
    let factor = if size == 8: 34 else: 5
    b = (b*factor+32) shr 6
    c = (c*factor+32) shr 6
    a = 16*(left[size-1]+top[size-1])+16
  for j in 0..<size:
    for i in 0..<size:
      var v: int
      case mode
      of 0: v = top[i]
      of 1: v = left[j]
      of 2: v = if size == 8: dc[j div 4][i div 4] else: dc[0][0]
      of 3:
        if size == 4:
          let k = i+j
          v = quarter(top[k], top[k+1], top[min(k+2, 7)])
        else: v = clamp((a+b*(i-mid)+c*(j-mid)) shr 5, 0, 255)
      of 4:
        let k = i-j
        if k > 0: v = quarter(top[k-2], top[k-1], top[k])
        elif k < 0: v = quarter(left[-k-2], left[-k-1], left[-k])
        else: v = quarter(top[0], top[-1], left[0])
      of 5: v = verticalRight(i, j, top, left)
      of 6: v = verticalRight(j, i, left, top)
      of 7: v = verticalLeft(i, j, top, 7)
      of 8: v = verticalLeft(j, i, left, 3)
      else: raise newException(Mp4Error, "Invalid intra prediction mode")
      p.pixels[(y+j)*p.stride+x+i] = v.uint8
