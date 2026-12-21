import std/strutils
import ../src/mp4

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

const
  Intra = staticRead("data/intra.mp4")
  Motion = staticRead("data/motion.mp4")
  IntraSums = staticRead("data/intra.fnv")
  MotionSums = staticRead("data/motion.fnv")
check(Intra, IntraSums, 94, 66)
check(Motion, MotionSums, 158, 122)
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
