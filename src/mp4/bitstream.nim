import container

type Bits* = object
  data*: string
  pos*: int

proc bit*(s: var Bits): int {.inline.} =
  let i = s.pos shr 3
  require(i < s.data.len, "Truncated H.264 bitstream")
  result = (s.data[i].ord shr (7 - (s.pos and 7))) and 1
  inc s.pos

func peekByte*(s: Bits): int {.inline.} =
  ## The caller has checked that two bytes remain.
  let i = s.pos shr 3
  let pair = (s.data[i].ord shl 8) or s.data[i+1].ord
  (pair shr (8 - (s.pos and 7))) and 255

proc bits*(s: var Bits, n: int): int {.inline.} =
  var remaining = n
  while remaining > 0 and (s.pos shr 3) < s.data.len-1:
    let take = min(remaining, 8)
    result = (result shl take) or (s.peekByte shr (8-take))
    s.pos += take
    remaining -= take
  for i in 0..<remaining:
    result = result shl 1 or s.bit()

proc unary*(s: var Bits, limit: int): int =
  while s.bit() == 0:
    inc result
    require(result <= limit, "Invalid H.264 prefix")

proc ue*(s: var Bits, maximum: int): int =
  let n = s.unary(26)
  result = (1 shl n) - 1 + s.bits(n)
  require(result <= maximum, "H.264 syntax value exceeds limit")

proc se*(s: var Bits, limit: int): int =
  let code = s.ue(limit*2)
  if (code and 1) != 0: (code+1) div 2 else: -(code div 2)

proc rbsp*(nal: string): Bits =
  require(nal.len >= 2 and nal[0].ord < 128, "Invalid H.264 NAL unit")
  var zeros = 0
  result.data = newStringOfCap(nal.len-1)
  for i in 1..<nal.len:
    if zeros == 2 and nal[i].ord == 3:
      require(i+1 < nal.len and nal[i+1].ord <= 3, "Invalid emulation prevention")
      zeros = 0
    else:
      result.data.add(nal[i])
      zeros = if nal[i].ord == 0: zeros+1 else: 0

proc finish*(s: var Bits) =
  require(s.bit() == 1, "Missing rbsp stop bit")
  while (s.pos and 7) != 0: require(s.bit() == 0, "Invalid rbsp padding")
  require((s.pos shr 3) == s.data.len, "Unexpected data after picture")
