import std/strutils
import ../src/mp4
from ../src/mp4/avc import parseConfig, decodeSample, visible, Surface

proc checksum(p: Picture): string =
  var h = 2166136261'u32
  for plane in p.planes:
    for value in plane: h = (h xor value.uint32)*16777619'u32
  h.toHex

template rejects(body: untyped) =
  block:
    var rejected = false
    try: body
    except Mp4Error: rejected = true
    doAssert rejected

proc check(data, sums: string, width, height: int) =
  let video = newMp4(data)
  let expected = sums.strip.splitLines
  doAssert video.width == width and video.height == height
  doAssert video.frameCount == expected.len and video.pixelAspect == 1
  doAssert video.frameAt(-1.0) == 0
  doAssert video.frameAt(video.duration) == expected.high
  let first = video.readFrame(0)
  for i in 0..<video.frameCount:
    doAssert video.readFrame(i).checksum == expected[i]
  for i in [expected.high div 2, 0, expected.high, 1, 1, 0]:
    doAssert video.readFrame(i).checksum == expected[i]
  doAssert first.checksum == expected[0]
  let pixels = first.rgba()
  doAssert pixels.len == width*height*4
  for i in 0..<width*height: doAssert pixels[i*4+3] == 255
  rejects: discard video.readFrame(-1)
  rejects: discard video.readFrame(video.frameCount)

proc checkRgba() =
  var p = Picture(width: 4, height: 4,
    planes: [@[0'u8, 16, 235, 255, 32, 64, 96, 128, 20, 60, 100, 140, 12, 34, 56, 78],
             @[16'u8, 128, 240, 89], @[240'u8, 128, 16, 183]])
  for full in [false, true]:
    for hd in [false, true]:
      p.fullRange = full
      p.bt709 = hd
      let coeff = if full and hd: [403, 48, 120, 475]
                  elif full: [359, 88, 183, 454]
                  elif hd: [459, 55, 136, 541]
                  else: [409, 100, 208, 516]
      var expected = newSeq[uint8](64)
      for i, sample in p.planes[0]:
        let c = (i div 8)*2 + (i mod 4) div 2
        let u = p.planes[1][c].int-128
        let v = p.planes[2][c].int-128
        let y = if full: 256*sample.int else: 298*(sample.int-16)
        for j, value in [y+coeff[0]*v, y-coeff[1]*u-coeff[2]*v, y+coeff[3]*u]:
          expected[4*i+j] = clamp((value+128) shr 8, 0, 255).uint8
        expected[4*i+3] = 255
      var storage: array[66, uint8]
      storage[0] = 9
      storage[65] = 10
      p.rgba(storage.toOpenArray(1, 64))
      doAssert storage[1..64] == expected and p.rgba() == expected
      doAssert storage[0] == 9 and storage[65] == 10
      rejects: p.rgba(storage)

proc checkSceneCut() =
  # x264 Baseline, 16x16: black IDR, white non-IDR I, then a skipped P
  # macroblock. FFmpeg decodes the last two pictures to identical white.
  let config = parseConfig(parseHexStr(
    "0142C00AFFE100156742C00ADA7B011000000300100000030320F1226A01000568CE0F2C80"))
  const samples = ["0000000A6588840AF2628000A7BE", "0000000A4188882FC98A0002A718",
                   "00000005419A402BD4"]
  var reference: Surface
  for i, sample in samples:
    reference = config.decodeSample(parseHexStr(sample), reference)
    let frame = config.visible(reference)
    for plane, pixels in frame.planes:
      let expected = if plane != 0: 128 else: [16, 235, 235][i]
      for pixel in pixels: doAssert pixel.int == expected

proc checkScaled() =
  let p = Picture(width: 4, height: 4, fullRange: true,
    planes: [@[0'u8, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28, 30],
             @[128'u8, 128, 128, 128], @[128'u8, 128, 128, 128]])
  var small: array[16, uint8]
  p.rgbaScaled(small, 2, 2)
  for i, v in [5'u8, 9, 21, 25]:
    doAssert small[i*4..i*4+3] == [v, v, v, 255'u8]
  var full: array[64, uint8]
  p.rgbaScaled(full, 4, 4)
  doAssert full == p.rgba()
  rejects: p.rgbaScaled(full, 0, 4)
  rejects: p.rgbaScaled(full, 4, 3)

checkSceneCut()
checkRgba()
checkScaled()

const
  Intra = staticRead("data/intra.mp4")
  Motion = staticRead("data/motion.mp4")
  IntraSums = staticRead("data/intra.fnv")
  MotionSums = staticRead("data/motion.fnv")
check(Intra, IntraSums, 94, 66)
check(Motion, MotionSums, 158, 122)
block:
  let threaded = newMp4(Motion, frameThreads = 4)
  let expected = MotionSums.strip.splitLines()
  for i in 0..expected.high:
    doAssert threaded.readFrame(i, playing = true).checksum == expected[i]
  for i in [0, 2, 5, 5, 9, 8, 19, 1]:
    doAssert threaded.readFrame(i, playing = i mod 2 == 1).checksum == expected[i]
  # Dropping a reader can leave speculative frames waiting on each other.
  discard threaded.readFrame(2, playing = true)
  var bad = Motion
  let s = videoTrack(bad).samples[2]
  for k in 0..<4: bad[s.offset+k] = '\xff'
  let broken = newMp4(bad, frameThreads = 4)
  rejects: discard broken.readFrame(2, playing = true)
  doAssert broken.readFrame(0).checksum == expected[0]
  let limited = newMp4(Motion, frameThreads = 4, maxLookaheadBytes = 0)
  doAssert limited.retainedBytes == newMp4(Motion).retainedBytes
  doAssert limited.readFrame(2, playing = true).checksum == expected[2]
let movie = newMp4(Motion)
doAssert movie.frameAt(5.0/12) == 4 # Frame 4 is held for two ticks.
doAssert movie.frameAt(6.0/12) == 5
doAssert movie.duration == 2 and movie.maxFrameRate == 12
for data in ["", "invalid", Intra[0..^2]]:
  rejects: discard newMp4(data)
for (tag, offset) in [("stsz", 8), ("stsc", 12), ("stco", 8), ("avcC", 0)]:
  var bad = Intra
  let pos = bad.find(tag) + 4 + offset
  for i in 0..<4: bad[pos+i] = '\xff'
  rejects: discard newMp4(bad)
let track = videoTrack(Intra)
var damaged = Intra
let offset = track.samples[0].offset
for i in 0..<4: damaged[offset+i] = '\xff'
rejects: discard newMp4(damaged).readFrame(0)
echo "MP4 decoding, reference pixels, seeking, timing, and rejection tests passed."
