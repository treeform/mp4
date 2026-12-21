## Indexed video samples in self-contained, unfragmented ISO base media files.
import std/algorithm

type
  Mp4Error* = object of CatchableError
  Box = object
    kind: string
    start, finish: int
  Sample* = object
    offset*, size*, sync*: int
    time*, duration*: int64
  VideoTrack* = object
    codec*, config*: string
    width*, height*, timescale*: int
    samples*: seq[Sample]
    ticks*: int64

proc require*(ok: bool, message: string) {.inline.} =
  if not ok: raise newException(Mp4Error, message)

proc number(data: string, pos, count, limit: int): uint64 =
  require(pos >= 0 and count <= limit - pos, "Truncated MP4 field")
  for i in pos ..< pos + count:
    result = (result shl 8) or data[i].uint64

proc integer(data: string, pos, count, limit: int): int =
  let n = number(data, pos, count, limit)
  require(n <= high(int).uint64, "MP4 value exceeds address space")
  n.int

iterator boxes(data: string, start, finish: int): Box =
  var pos = start
  while pos < finish:
    require(finish - pos >= 8, "Truncated MP4 box")
    var size = number(data, pos, 4, finish)
    var header = 8
    let kind = data[pos+4 .. pos+7]
    if size == 1:
      size = number(data, pos+8, 8, finish)
      header = 16
    elif size == 0:
      size = (finish - pos).uint64
    require(size >= header.uint64 and size <= (finish - pos).uint64,
      "Invalid size for " & kind)
    yield Box(kind: kind, start: pos+header, finish: pos+size.int)
    pos += size.int

proc child(data: string, parent: Box, kind: string, optional = false): Box =
  for box in boxes(data, parent.start, parent.finish):
    if box.kind == kind: return box
  require(optional, "Missing " & kind & " box")

proc field(data: string, box: Box, offset: int, bytes = 4): int =
  integer(data, box.start + offset, bytes, box.finish)

proc rows(data: string, box: Box, stride: int): int =
  require(data.field(box, 0) == 0, "Unsupported " & box.kind & " version")
  result = data.field(box, 4)
  require(result <= (box.finish - box.start - 8) div stride,
    "Truncated " & box.kind & " table")

proc checkEdits(data: string, moov, track: Box, video: VideoTrack) =
  let edits = data.child(track, "edts", true)
  if edits.kind.len == 0: return
  let list = data.child(edits, "elst")
  let version = data.field(list, 0, 1)
  require(version in 0..1 and data.field(list, 4) == 1, "Unsupported video edit list")
  let size = if version == 0: 4 else: 8
  require(data.field(list, 8+size, size) == 0 and data.field(list, 8+size*2) == 65536,
    "Trimmed or retimed MP4 video is unsupported")
  let mvhd = data.child(moov, "mvhd")
  let scale = data.field(mvhd, if data.field(mvhd, 0, 1) == 1: 20 else: 12)
  let duration = data.field(list, 8, size)
  require(scale > 0 and abs(duration.float64 - video.ticks.float64 /
    video.timescale.float64 * scale.float64) <= 1.0, "Trimmed MP4 video is unsupported")

proc indexTrack(data: string, mdia: Box, media: seq[Box]): VideoTrack =
  let
    mdhd = data.child(mdia, "mdhd")
    version = data.field(mdhd, 0, 1)
    minf = data.child(mdia, "minf")
    table = data.child(minf, "stbl")
    desc = data.child(table, "stsd")
    sizes = data.child(table, "stsz")
    times = data.child(table, "stts")
    mapping = data.child(table, "stsc")
  let refs = data.child(data.child(minf, "dinf"), "dref")
  require(data.field(refs, 4) == 1, "Multiple MP4 data references are unsupported")
  var local = false
  for entry in boxes(data, refs.start+8, refs.finish):
    local = entry.kind == "url " and data.field(entry, 0) == 1
  require(local, "External MP4 data references are unsupported")
  require(version in 0..1, "Unsupported media header version")
  result.timescale = data.field(mdhd, if version == 0: 12 else: 20)
  require(result.timescale > 0, "Invalid media timescale")
  require(data.field(desc, 4) == 1, "Multiple video descriptions")
  for entry in boxes(data, desc.start+8, desc.finish):
    require(result.codec.len == 0, "Unexpected sample description")
    result.codec = entry.kind
    result.width = data.field(entry, 24, 2)
    result.height = data.field(entry, 26, 2)
    require(data.field(entry, 6, 2) == 1, "External video data reference")
    for ext in boxes(data, entry.start+78, entry.finish):
      if ext.kind == "avcC": result.config = data[ext.start ..< ext.finish]
  require(result.codec.len > 0, "Empty video description")
  let
    fixedSize = data.field(sizes, 4)
    count = data.field(sizes, 8)
  require(count in 1..1_000_000 and count <= data.len, "Invalid video sample count")
  require(fixedSize > 0 or count <= (sizes.finish-sizes.start-12) div 4,
    "Truncated video sample sizes")
  result.samples.setLen(count)
  var sample = 0
  for row in 0 ..< data.rows(times, 8):
    let
      repeat = data.field(times, 8+row*8)
      delta = data.field(times, 12+row*8)
    require(repeat in 1..count-sample and delta > 0, "Invalid sample timing")
    for i in sample ..< sample + repeat:
      result.samples[i].time = result.ticks
      result.samples[i].duration = delta.int64
      result.ticks += delta.int64
    sample += repeat
  require(sample == count, "Incomplete sample timing")
  var offsets = data.child(table, "stco", true)
  var stride = 4
  if offsets.kind.len == 0:
    offsets = data.child(table, "co64")
    stride = 8
  let chunks = data.rows(offsets, stride)
  let maps = data.rows(mapping, 12)
  require(maps in 1..chunks and data.field(mapping, 8) == 1, "Invalid first chunk")
  var starts: seq[int]
  for box in media: starts.add(box.start)
  sample = 0
  for row in 0 ..< maps:
    let
      first = data.field(mapping, 8+row*12) - 1
      past = if row+1 < maps: data.field(mapping, 20+row*12)-1 else: chunks
      perChunk = data.field(mapping, 12+row*12)
    require(first >= 0 and past in first+1..chunks and perChunk > 0 and
      data.field(mapping, 16+row*12) == 1, "Invalid chunk mapping")
    for chunk in first ..< past:
      var pos = data.field(offsets, 8+chunk*stride, stride)
      let region = starts.upperBound(pos)-1
      require(region >= 0 and perChunk <= count-sample, "Invalid video chunk")
      for i in sample ..< sample+perChunk:
        let size = if fixedSize > 0: fixedSize else: data.field(sizes, 12+i*4)
        require(size > 0 and size <= media[region].finish-pos, "Video sample outside mdat")
        result.samples[i].offset = pos
        result.samples[i].size = size
        pos += size
      sample += perChunk
  require(sample == count, "Incomplete video chunk mapping")
  let sync = data.child(table, "stss", true)
  if sync.kind.len == 0:
    for i in 0..<count: result.samples[i].sync = i
  else:
    let entries = data.rows(sync, 4)
    require(entries in 1..count and data.field(sync, 8) == 1, "Missing initial sync sample")
    var next = 0
    var previous = 0
    for i in 0..<count:
      if next < entries and data.field(sync, 8+next*4) == i+1:
        previous = i
        inc next
      result.samples[i].sync = previous
    require(next == entries, "Invalid sync sample table")
  # This timeline is in decode order. Reject reordered pictures until implemented.
  let ctts = data.child(table, "ctts", true)
  if ctts.kind.len > 0:
    for row in 0 ..< data.rows(ctts, 8):
      require(data.field(ctts, 12+row*8) == 0, "Reordered video is unsupported")

proc videoTrack*(data: string): VideoTrack =
  ## Reads the first video track. Offsets refer to the original byte string.
  var moov: Box
  var media: seq[Box]
  for box in boxes(data, 0, data.len):
    case box.kind
    of "moof": raise newException(Mp4Error, "Fragmented MP4 is unsupported")
    of "moov": moov = box
    of "mdat": media.add(box)
    else: discard
  require(moov.kind.len > 0 and media.len > 0, "Missing movie or media data")
  for track in boxes(data, moov.start, moov.finish):
    if track.kind != "trak": continue
    let mdia = data.child(track, "mdia")
    let handler = data.child(mdia, "hdlr")
    if data.field(handler, 8) == 0x76696465: # vide
      result = indexTrack(data, mdia, media)
      data.checkEdits(moov, track, result)
      return
  raise newException(Mp4Error, "No MP4 video track")

proc frameAt*(track: VideoTrack, tick: int64): int =
  ## Finds the sample displayed at a media timestamp, clamped at either end.
  var low = 0
  var high = track.samples.len
  while low < high:
    let mid = low + (high-low) div 2
    if track.samples[mid].time <= tick: low = mid+1
    else: high = mid
  max(0, low-1)
