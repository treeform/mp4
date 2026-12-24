import bitstream, container, cavlc, reconstruct, motion, deblock, profile

type
  AvcConfig* = object
    nalBytes*: int
    mbWidth, mbHeight, frameBits, pocType, pocBits: int
    aspect*: float64
    ppsId, initialQp, chromaOffset: int
    bottomPoc, deblockControl, weightedPred, constrainedIntra: bool
    defaultRefs: int
    cropX, cropY, width*, height*: int
    fullRange*, bt709*: bool
  Surface* = ref object
    planes: array[3, Plane]
  Picture* = object
    width*, height*: int
    planes*: array[3, seq[uint8]]
    fullRange*, bt709*: bool

proc nextNal*(data: string, pos: var int, lengthBytes: int): string =
  require(lengthBytes in 1..4 and lengthBytes <= data.len-pos, "Truncated NAL length")
  var size = 0'i64
  for i in 0..<lengthBytes:
    size = size*256+data[pos].ord
    inc pos
  require(size in 1'i64..(data.len-pos).int64, "Invalid H.264 NAL size")
  result = data[pos..<pos+size.int]
  pos += size.int

proc parseConfig*(data: string): AvcConfig =
  require(data.len >= 7 and data[0].ord == 1, "Missing AVC configuration")
  result.nalBytes = (data[4].ord and 3)+1
  require(result.nalBytes != 3 and (data[5].ord and 31) == 1, "Unsupported AVC configuration")
  var pos = 6
  let sps = data.nextNal(pos, 2)
  require((sps[0].ord and 31) == 7, "Missing AVC sequence header")
  var s = rbsp(sps)
  require(s.bits(8) == 66, "MP4 preview requires H.264 Baseline profile")
  discard s.bits(16) # Constraint flags and level.
  let spsId = s.ue(31)
  result.frameBits = s.ue(12)+4
  result.pocType = s.ue(2)
  if result.pocType == 0: result.pocBits = s.ue(12)+4
  require(result.pocType != 1, "Unsupported AVC picture order mode")
  discard s.ue(16)
  discard s.bit()
  result.mbWidth = s.ue(1023)+1
  result.mbHeight = s.ue(1023)+1
  require(result.mbWidth*result.mbHeight <= 65_536, "AVC picture exceeds pixel limit")
  require(s.bit() == 1, "Interlaced AVC is unsupported")
  discard s.bit()
  result.width = result.mbWidth*16
  result.height = result.mbHeight*16
  if s.bit() != 0:
    result.cropX = 2*s.ue(result.width div 2)
    let right = 2*s.ue(result.width div 2)
    result.cropY = 2*s.ue(result.height div 2)
    let bottom = 2*s.ue(result.height div 2)
    result.width -= result.cropX+right
    result.height -= result.cropY+bottom
    require(result.width > 0 and result.height > 0, "Invalid AVC crop")
  result.aspect = 1
  if s.bit() != 0: # VUI aspect ratio and colour metadata.
    if s.bit() != 0:
      const ratios = [(1, 1), (1, 1), (12, 11), (10, 11), (16, 11), (40, 33),
        (24, 11), (20, 11), (32, 11), (80, 33), (18, 11), (15, 11), (64, 33),
        (160, 99), (4, 3), (3, 2), (2, 1)]
      let id = s.bits(8)
      if id == 255:
        let w = s.bits(16)
        let h = s.bits(16)
        require(w > 0 and h > 0, "Invalid AVC aspect ratio")
        result.aspect = w.float64/h.float64
      else:
        require(id < ratios.len, "Unsupported AVC aspect ratio")
        result.aspect = ratios[id][0].float64/ratios[id][1].float64
    if s.bit() != 0: discard s.bit()
    if s.bit() != 0:
      discard s.bits(3)
      result.fullRange = s.bit() != 0
      if s.bit() != 0:
        discard s.bits(16)
        let matrix = s.bits(8)
        require(matrix in [1, 2, 5, 6], "Unsupported AVC colour matrix")
        result.bt709 = matrix == 1
  require(pos < data.len and data[pos].ord == 1, "Expected one AVC picture header")
  inc pos
  let pps = data.nextNal(pos, 2)
  require((pps[0].ord and 31) == 8, "Missing AVC picture header")
  s = rbsp(pps)
  result.ppsId = s.ue(255)
  require(s.ue(31) == spsId and s.bit() == 0, "Unsupported AVC entropy coding")
  result.bottomPoc = s.bit() != 0
  require(s.ue(7) == 0, "AVC slice groups are unsupported")
  result.defaultRefs = s.ue(31)+1
  discard s.ue(31)
  result.weightedPred = s.bit() != 0
  discard s.bits(2)
  result.initialQp = 26+s.se(26)
  discard s.se(26)
  result.chromaOffset = s.se(12)
  result.deblockControl = s.bit() != 0
  result.constrainedIntra = s.bit() != 0
  require(s.bit() == 0, "Redundant AVC pictures are unsupported")
  s.finish()

const IntraPattern = [47, 31, 15, 0, 23, 27, 29, 30, 7, 11, 13, 14, 39, 43, 45, 46,
  16, 3, 5, 10, 12, 19, 21, 26, 28, 35, 37, 42, 44, 1, 2, 4, 8, 17, 18, 20, 24, 6, 9, 22,
  25, 32, 33, 34, 36, 40, 38, 41]

func blockX(i: int): int = 4*(i and 1)+8*((i shr 2) and 1)
func blockY(i: int): int = 4*((i shr 1) and 1)+8*(i shr 3)

const InterPattern = [0, 16, 1, 2, 4, 8, 32, 3, 5, 10, 12, 15, 47, 7, 11, 13,
  14, 6, 9, 31, 35, 37, 42, 44, 33, 34, 36, 40, 39, 43, 45, 46, 17, 18, 20, 24,
  19, 21, 26, 28, 23, 27, 29, 30, 22, 25, 38, 41]

proc macroblock(s: var Bits, planes: var array[3, Plane], x, y, kind: int,
                qp: var int, chromaOffset: int) =
  profileScope("macroblock", detail = true)
  # A negative kind denotes an already motion-compensated macroblock.
  if kind == 25:
    while (s.pos and 7) != 0: require(s.bit() == 0, "Invalid PCM alignment")
    for n, p in planes.mpairs:
      let scale = if n == 0: 1 else: 2
      let size = 16 div scale
      for j in 0..<size:
        for i in 0..<size:
          let px = x div scale+i
          let py = y div scale+j
          p.pixels[py*p.stride+px] = s.bits(8).uint8
          p.counts[p.cell(px, py)] = 16
          if n == 0: p.modes[p.cell(px, py)] = 2
    return
  template luma: untyped = planes[0]
  let big = kind > 0
  for i in 0..15:
    let px = x+blockX(i)
    let py = y+blockY(i)
    let cell = luma.cell(px, py)
    var mode = 2
    if kind == 0:
      if px > 0 and py > 0:
        mode = min(luma.modes[cell-1], luma.modes[cell-luma.stride div 4]).int
      if s.bit() == 0:
        let rest = s.bits(3)
        mode = rest + ord(rest >= mode)
    luma.modes[cell] = mode.int8
  let chromaMode = if kind >= 0: [2, 1, 0, 3][s.ue(3)] else: 0
  let pattern = if big: 15*((kind-1) div 12) + 16*(((kind-1) div 4) mod 3)
                elif kind == 0: IntraPattern[s.ue(47)]
                else: InterPattern[s.ue(47)]
  if big or pattern != 0:
    qp = (qp+s.se(26)+52) mod 52
  var dc: Coeffs
  if big:
    discard s.residual(luma.context(x, y), 16, dc)
    dc.scaleDc(qp, false)
    luma.predict(x, y, 16, (kind-1) mod 4)
  for i in 0..15:
    let px = x+blockX(i)
    let py = y+blockY(i)
    let cell = luma.cell(px, py)
    var b: Coeffs
    if (pattern and (1 shl (i div 4))) != 0:
      luma.counts[cell] = s.residual(luma.context(px, py), 16-ord(big), b).int8
    if kind == 0:
      let topRight = (py mod 16 == 0 or px mod 16 != 12) and i notin [3, 11]
      luma.predict(px, py, 4, luma.modes[cell].int, topRight)
    luma.addResidual(px, py, qp, b, luma.counts[cell].int, big, dc[blockY(i)+blockX(i) div 4])
  let cq = ChromaQp[clamp(qp+chromaOffset, 0, 51)]
  var chromaDc: array[2, Coeffs]
  if pattern >= 16:
    for cd in chromaDc.mitems:
      discard s.residual(-1, 4, cd)
      cd.scaleDc(cq, true)
  for n in 1..2:
    template p: untyped = planes[n]
    if kind >= 0: p.predict(x div 2, y div 2, 8, chromaMode)
    for i in 0..3:
      let px = x div 2 + 4*(i and 1)
      let py = y div 2 + 4*(i shr 1)
      var b: Coeffs
      let cell = p.cell(px, py)
      if pattern >= 32:
        p.counts[cell] = s.residual(p.context(px, py), 15, b).int8
      p.addResidual(px, py, cq, b, p.counts[cell].int, true, chromaDc[n-1][i])

proc picture(config: AvcConfig, nal: string, reference: Surface): Surface =
  profileScope("picture")
  var s = rbsp(nal)
  let idr = (nal[0].ord and 31) == 5
  require(s.ue(65535) == 0, "Multiple AVC slices are unsupported")
  let kind = s.ue(9) mod 5
  require((kind == 2 and idr) or (kind == 0 and not idr and reference != nil),
    "Expected an AVC IDR or single-reference P picture")
  require((nal[0].ord and 96) != 0, "Non-reference pictures are unsupported")
  require(s.ue(255) == config.ppsId, "Unknown AVC picture header")
  discard s.bits(config.frameBits)
  if idr: discard s.ue(65535) # idr_pic_id
  if config.pocType == 0:
    discard s.bits(config.pocBits)
    if config.bottomPoc: discard s.se(65535)
  if kind == 0:
    let refs = if s.bit() != 0: s.ue(31)+1 else: config.defaultRefs
    require(refs == 1 and s.bit() == 0, "Multiple or reordered AVC references are unsupported")
    require(not config.weightedPred and not config.constrainedIntra,
      "Unsupported AVC weighted or constrained prediction")
  if idr:
    discard s.bit()
    require(s.bit() == 0, "Long-term AVC references are unsupported")
  else:
    require(s.bit() == 0, "Adaptive AVC reference marking is unsupported")
  var qp = config.initialQp+s.se(51)
  require(qp in 0..51, "Invalid AVC picture quantizer")
  let filter = if config.deblockControl: s.ue(2) else: 0
  var alpha, beta: int
  if filter != 1 and config.deblockControl:
    alpha = 2*s.se(6)
    beta = 2*s.se(6)
  var quantizers = newSeq[int](config.mbWidth*config.mbHeight)
  var grid = MotionGrid(stride: config.mbWidth*4,
    cells: newSeq[Motion](quantizers.len*16))
  var planes: array[3, Plane]
  for n, p in planes.mpairs:
    let size = if n == 0: 16 else: 8
    p = initPlane(config.mbWidth*size, config.mbHeight*size, n == 0)
  var mb = 0
  while mb < quantizers.len:
    if kind == 0:
      let run = s.ue(quantizers.len-mb)
      for i in 0..<run:
        let x = 16*(mb mod config.mbWidth)
        let y = 16*(mb div config.mbWidth)
        s.compensate(grid, planes, reference.planes, x, y, 0, true)
        for j in 0..3:
          for k in 0..3: planes[0].modes[planes[0].cell(x+k*4, y+j*4)] = 2
        quantizers[mb] = qp
        inc mb
      if mb == quantizers.len: break
    let x = 16*(mb mod config.mbWidth)
    let y = 16*(mb div config.mbWidth)
    var mbType = s.ue(if kind == 0: 30 else: 25)
    if kind == 0:
      if mbType < 5:
        s.compensate(grid, planes, reference.planes, x, y, mbType, false)
        mbType = -1
      else: mbType -= 5
    if mbType >= 0:
      for j in 0..3:
        for k in 0..3: grid.cells[(y div 4+j)*grid.stride+x div 4+k].known = true
    s.macroblock(planes, x, y, mbType, qp, config.chromaOffset)
    quantizers[mb] = if mbType == 25: 0 else: qp
    inc mb
  s.finish()
  if filter != 1: planes.filterPicture(grid, quantizers, config.chromaOffset, alpha, beta)
  for p in planes.mitems:
    reset(p.counts)
    reset(p.modes)
  Surface(planes: move(planes))

proc referenceBytes*(config: AvcConfig): int = config.mbWidth*config.mbHeight*384

proc visible*(config: AvcConfig, surface: Surface): Picture =
  profileScope("visible")
  result = Picture(width: config.width, height: config.height,
    bt709: config.bt709, fullRange: config.fullRange)
  for n, p in surface.planes:
    let scale = if n == 0: 1 else: 2
    let w = config.width div scale
    let h = config.height div scale
    if w == p.stride and h*w == p.pixels.len:
      result.planes[n] = p.pixels
    else:
      result.planes[n].setLen(w*h)
      for y in 0..<h:
        let start = (config.cropY div scale+y)*p.stride+config.cropX div scale
        copyMem(addr result.planes[n][y*w], addr p.pixels[start], w)

proc decodeSample*(config: AvcConfig, sample: string, reference: Surface): Surface =
  var pos = 0
  while pos < sample.len:
    let nal = sample.nextNal(pos, config.nalBytes)
    case nal[0].ord and 31
    of 1, 5:
      require(result == nil, "Multiple AVC slices are unsupported")
      result = picture(config, nal, reference)
    of 6, 9, 10, 11, 12: discard # Supplemental information, delimiters and filler.
    else: raise newException(Mp4Error, "Unsupported NAL unit in AVC video sample")
  require(result != nil, "No AVC picture in video sample")

proc rgba*(p: Picture, dest: var openArray[uint8]) =
  ## Writes opaque row-major RGBA into caller-owned storage.
  require(dest.len == p.width*p.height*4, "Wrong size for RGBA destination")
  profileScope("rgba")
  let
    coeff = if p.fullRange:
              (if p.bt709: [403, 48, 120, 475] else: [359, 88, 183, 454])
            elif p.bt709: [459, 55, 136, 541]
            else: [409, 100, 208, 516]
    scale = if p.fullRange: 256 else: 298
    bias = if p.fullRange: 128 else: 128-16*298

  for j in countup(0, p.height-1, 2):
    for i in countup(0, p.width-1, 2):
      let
        k = j*p.width+i
        c = (j div 2)*(p.width div 2)+i div 2
        cb = p.planes[1][c].int-128
        cr = p.planes[2][c].int-128
        red = bias + coeff[0]*cr
        green = bias - coeff[1]*cb - coeff[2]*cr
        blue = bias + coeff[3]*cb
      template writePixel(index: int) =
        let y = scale*p.planes[0][index].int
        dest[index*4] = clamp((y+red) shr 8, 0, 255).uint8
        dest[index*4+1] = clamp((y+green) shr 8, 0, 255).uint8
        dest[index*4+2] = clamp((y+blue) shr 8, 0, 255).uint8
        dest[index*4+3] = 255
      writePixel(k)
      if i+1 < p.width: writePixel(k+1)
      if j+1 < p.height:
        writePixel(k+p.width)
        if i+1 < p.width: writePixel(k+p.width+1)

proc rgba*(p: Picture): seq[uint8] =
  ## Converts visible 4:2:0 planes to opaque RGBA in row-major order.
  result = newSeqUninit[uint8](p.width*p.height*4)
  p.rgba(result)
