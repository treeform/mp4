import bitstream, container
include cavlctables

type
  CodeTree = object
    nodes: seq[array[2, int16]]
    prefix: array[256, tuple[node: int16, length: uint8]]
  Coeffs* = array[16, int]

func tree(lengths, codes: openArray[int]): CodeTree =
  result.nodes.add([0'i16, 0'i16])
  for symbol, length in lengths:
    if length == 0: continue
    var node = 0
    for i in countdown(length-1, 0):
      let b = (codes[symbol] shr i) and 1
      if i == 0:
        result.nodes[node][b] = int16(-symbol-1)
      else:
        if result.nodes[node][b] == 0:
          result.nodes[node][b] = result.nodes.len.int16
          result.nodes.add([0'i16, 0'i16])
        node = result.nodes[node][b]

  for prefix in 0..255:
    var node = 0'i16
    for n in 1..8:
      node = result.nodes[node][(prefix shr (8-n)) and 1]
      if node <= 0 or n == 8:
        result.prefix[prefix] = (node, n.uint8)
        break

func trees[N, M: static int](lengths, codes: array[N, array[M, int]]): array[N, CodeTree] =
  for i in 0..<N: result[i] = tree(lengths[i], codes[i])

const
  Tokens = trees(coeffTokenLen, coeffTokenBits)
  ChromaTokens = tree(chromaDCTokenLen[0], chromaDCTokenBits[0])
  Zeros = trees(totalZerosLen, totalZerosBits)
  ChromaZeros = trees(chromaDCTotalZerosLen, chromaDCTotalZerosBits)
  Runs = trees(runLen, runBits)
  Scan = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15]

proc symbol(s: var Bits, t: CodeTree): int =
  var node = 0
  if (s.pos shr 3) < s.data.len-1:
    let entry = t.prefix[s.peekByte]
    s.pos += entry.length.int
    if entry.node < 0: return -entry.node.int-1
    require(entry.node != 0, "Invalid CAVLC code")
    node = entry.node
  while true:
    node = t.nodes[node][s.bit()]
    if node < 0: return -node-1
    require(node != 0, "Invalid CAVLC code")

proc residual*(s: var Bits, context, capacity: int, dst: var Coeffs): int =
  ## Reads signed transform coefficients into raster order.
  let token = if context < 0: s.symbol(ChromaTokens)
              else: s.symbol(Tokens[ord(context >= 2)+ord(context >= 4)+ord(context >= 8)])
  result = token shr 2
  let trailing = token and 3
  require(result <= capacity and trailing <= result, "Invalid coefficient count")
  if result == 0: return
  var levels: Coeffs
  var suffix = ord(result > 10 and trailing < 3)
  for i in 0..<trailing: levels[i] = 1 - 2*s.bit()
  for i in trailing..<result:
    let prefix = s.unary(20)
    let width = if prefix >= 15: prefix-3
                elif prefix == 14 and suffix == 0: 4
                else: suffix
    var code = (min(prefix, 15) shl suffix) + s.bits(width)
    if prefix >= 15 and suffix == 0: code += 15
    if prefix >= 16: code += (1 shl (prefix-3))-4096
    if i == trailing and trailing < 3: code += 2
    levels[i] = if (code and 1) == 0: (code+2) div 2 else: -((code+1) div 2)
    require(abs(levels[i]) <= 32767, "Unsupported AVC coefficient magnitude")
    suffix = max(suffix, 1)
    if suffix < 6 and abs(levels[i]) > (3 shl (suffix-1)): inc suffix
  var zeros = 0
  if result < capacity:
    zeros = if capacity == 4: s.symbol(ChromaZeros[result-1])
            else: s.symbol(Zeros[result-1])
  var pos = zeros+result-1
  require(pos < capacity, "Invalid CAVLC zero count")
  for i in 0..<result:
    let index = if capacity == 4: pos else: Scan[pos+ord(capacity == 15)]
    dst[index] = levels[i]
    dec pos
    if i+1 < result and zeros > 0:
      let run = s.symbol(Runs[min(zeros, 7)-1])
      require(run <= zeros, "Invalid CAVLC run")
      zeros -= run
      pos -= run
