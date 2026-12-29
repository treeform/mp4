## Progressive 4:2:0 in-loop filter, H.264 section 8.7.
import reconstruct, motion, profile

const alphaTable = [
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
  4, 4, 5, 6, 7, 8, 9, 10, 12, 13, 15, 17, 20, 22, 25, 28,
  32, 36, 40, 45, 50, 56, 63, 71, 80, 90, 101, 113, 127, 144, 162, 182,
  203, 226, 255, 255
]
const betaTable = [
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
  2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 6, 6, 7, 7, 8, 8,
  9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14, 15, 15, 16, 16,
  17, 17, 18, 18
]
const tc0Table = [
  [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0],
  [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 0],
  [0, 0, 0], [0, 0, 0], [0, 0, 0], [0, 0, 1], [0, 0, 1], [0, 0, 1], [0, 0, 1],
  [0, 1, 1], [0, 1, 1], [1, 1, 1], [1, 1, 1], [1, 1, 1], [1, 1, 1], [1, 1, 2],
  [1, 1, 2], [1, 1, 2], [1, 1, 2], [1, 2, 3], [1, 2, 3], [2, 2, 3], [2, 2, 4],
  [2, 3, 4], [2, 3, 4], [3, 3, 5], [3, 4, 6], [3, 4, 6], [4, 5, 7], [4, 5, 8],
  [4, 6, 9], [5, 7, 10], [6, 8, 11], [6, 8, 13], [7, 10, 14], [8, 11, 16], [9, 12, 18],
  [10, 13, 20], [11, 15, 23], [13, 17, 25]
]

type EdgePixels = ptr UncheckedArray[uint8]

# Each segment is bounded once by filterPicture. Pixel differences and filter
# sums fit in signed 32 bits, including the strongest intra filter.
{.push overflowChecks: off.}
proc edge(p: EdgePixels, pos, step, strength, ia, ib: int, chroma: bool) {.inline.} =
  template get(k: int): int = p[pos+k*step].int
  template put(k, v: int) = p[pos+k*step] = clamp(v, 0, 255).uint8
  let p0 = get(-1)
  let p1 = get(-2)
  let q0 = get(0)
  let q1 = get(1)
  let alpha = alphaTable[ia]
  let beta = betaTable[ib]
  if abs(p0-q0) >= alpha or abs(p1-p0) >= beta or abs(q1-q0) >= beta: return
  let p2 = get(-3)
  let q2 = get(2)
  let ap = not chroma and abs(p2-p0) < beta
  let aq = not chroma and abs(q2-q0) < beta
  if strength == 4:
    let small = abs(p0-q0) < (alpha shr 2)+2
    if ap and small:
      put(-1, (p2+2*p1+2*p0+2*q0+q1+4) shr 3)
      put(-2, (p2+p1+p0+q0+2) shr 2)
      put(-3, (2*get(-4)+3*p2+p1+p0+q0+4) shr 3)
    else: put(-1, (2*p1+p0+q1+2) shr 2)
    if aq and small:
      put(0, (q2+2*q1+2*q0+2*p0+p1+4) shr 3)
      put(1, (q2+q1+q0+p0+2) shr 2)
      put(2, (2*get(3)+3*q2+q1+q0+p0+4) shr 3)
    else: put(0, (2*q1+q0+p1+2) shr 2)
  else:
    let tc0 = tc0Table[ia][strength-1]
    let tc = tc0+ord(chroma)+ord(ap)+ord(aq)
    let delta = clamp((4*(q0-p0)+p1-q1+4) shr 3, -tc, tc)
    put(-1, p0+delta)
    put(0, q0-delta)
    let mid = (p0+q0+1) shr 1
    if ap: put(-2, p1+clamp((p2+mid-2*p1) shr 1, -tc0, tc0))
    if aq: put(1, q1+clamp((q2+mid-2*q1) shr 1, -tc0, tc0))

{.pop.}

proc filterRows*(planes: var array[3, Plane], grid: MotionGrid,
                    quantizers: seq[int], chromaOffset, alpha, beta, first, past: int) =
  profileScope("deblock")
  let across = grid.stride div 4
  for mb in first*across..<past*across:
    let qp = quantizers[mb]
    let mx = mb mod across
    let my = mb div across
    for horizontal in [false, true]:
      for k in 0..3:
        if k == 0 and (if horizontal: my == 0 else: mx == 0): continue
        let neighbor = if k != 0: mb elif horizontal: mb-across else: mb-1
        let lumaQ = (qp+quantizers[neighbor]+1) shr 1
        let chromaQ = (ChromaQp[clamp(qp+chromaOffset, 0, 51)] +
                       ChromaQp[clamp(quantizers[neighbor]+chromaOffset, 0, 51)]+1) shr 1
        # A zero alpha or beta threshold makes every comparison reject the edge.
        let minQ = 16 - min(alpha, beta)
        if lumaQ < minQ and ((k and 1) != 0 or chromaQ < minQ): continue
        for part in 0..3:
          let bx = 4*mx+(if horizontal: part else: k)
          let by = 4*my+(if horizontal: k else: part)
          let b = by*grid.stride+bx
          let a = b-(if horizontal: grid.stride else: 1)
          let m = grid.cells[a]
          let n = grid.cells[b]
          let strength = if not m.inter or not n.inter: (if k == 0: 4 else: 3)
            elif planes[0].counts[a] != 0 or planes[0].counts[b] != 0: 2
            elif abs(m.x.int-n.x.int) >= 4 or abs(m.y.int-n.y.int) >= 4: 1
            else: 0
          if strength == 0: continue
          for index, p in planes.mpairs:
            let chroma = index > 0
            if chroma and (k and 1) != 0: continue
            let size = if chroma: 2 else: 4
            let q = if chroma: chromaQ else: lumaQ
            if q < minQ: continue
            let step = if horizontal: p.stride else: 1
            let along = if horizontal: 1 else: p.stride
            let pos = by*size*p.stride+bx*size
            let first = pos-4*step
            let past = pos+(size-1)*along+3*step+1
            if first < 0 or past > p.pixels.len:
              raise newException(IndexDefect, "Invalid deblocking segment")
            let pixels = cast[EdgePixels](p.pixels[0].addr)
            let ia = clamp(q+alpha, 0, 51)
            let ib = clamp(q+beta, 0, 51)
            for i in 0..<size:
              pixels.edge(pos+i*along, step, strength, ia, ib, chroma)

proc filterPicture*(planes: var array[3, Plane], grid: MotionGrid,
                    quantizers: seq[int], chromaOffset, alpha, beta: int) =
  planes.filterRows(grid, quantizers, chromaOffset, alpha, beta, 0,
                    quantizers.len div (grid.stride div 4))
