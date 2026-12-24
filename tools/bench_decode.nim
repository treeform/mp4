## Release benchmark for the MP4 reader. Each worker times one preloaded clip.
import std/[algorithm, json, jsonutils, monotimes, os, osproc, streams,
            strformat, strutils, times]
import ../src/mp4

when not defined(release):
  {.error: "Build the benchmark with -d:release.".}
when defined(mp4Profile):
  {.error: "Use tools/profile_decode.nim for instrumented builds.".}

const DataDir = currentSourcePath().parentDir.parentDir / "tests/data"

type
  Work = enum
    Open = "open (ms/clip)", Poster = "poster (ms/frame)",
    Decode = "decode (ms/frame)", Convert = "RGBA (ms/frame)",
    Playback = "decode + RGBA (ms/frame)", Seek = "scrub + RGBA (ms/target)"
  Batch = object
    width, height, frames: int
    seconds, frameP95: float64
    pixels: string
    means: array[Work, float64]

proc extend(h: var uint32, bytes: openArray[uint8]) =
  for b in bytes: h = (h xor b.uint32) * 16777619'u32

proc runBatch(path: string, batchMs: int): Batch =
  let
    data = readFile(path)
    reader = newMp4(data)
    n = reader.frameCount
    representative = reader.readFrame(n div 2)
    targets = [n-1, n div 4, n div 2, 0, 3*n div 4, 0]
  result = Batch(width: reader.width, height: reader.height,
                 frames: n, seconds: reader.duration)
  # Verify the entire output outside the timed region. The standard fixtures
  # also carry per-frame YUV checksums from an independent decoder.
  let expected = if fileExists(path.changeFileExt("fnv")):
                   readFile(path.changeFileExt("fnv")).strip.splitLines()
                 else: newSeq[string]()
  if expected.len != 0: doAssert expected.len == n
  var fingerprint = 2166136261'u32
  for i in 0..<n:
    let picture = reader.readFrame(i)
    if expected.len > 0:
      var h = 2166136261'u32
      for plane in picture.planes: h.extend(plane)
      doAssert h.toHex == expected[i], "Reference pixels differ at frame " & $i
    for plane in picture.planes: fingerprint.extend(plane)
    fingerprint.extend(picture.rgba())
  result.pixels = fingerprint.toHex

  var sink {.volatile.}: uint32
  var latencies: seq[int64]
  proc pass(work: Work): int =
    case work
    of Open:
      sink = newMp4(data).frameCount.uint32
      return 1
    of Poster:
      sink = newMp4(data).readFrame(0).rgba()[0]
      return 1
    of Decode:
      # A fresh reader guarantees a real first decode even for one-frame clips.
      let video = newMp4(data)
      for i in 0..<n: sink = video.readFrame(i).planes[0][0]
      return n
    of Convert:
      sink = representative.rgba()[0]
      return 1
    of Playback:
      let video = newMp4(data)
      for i in 0..<n:
        let start = getMonoTime()
        sink = video.readFrame(i).rgba()[0]
        latencies.add((getMonoTime()-start).inNanoseconds)
      return n
    of Seek:
      for i in targets: sink = reader.readFrame(i).rgba()[0]
      return targets.len

  for work in Work:
    discard pass(work)
    latencies.setLen(0)
    var units = 0
    var ns = 0'i64
    let start = getMonoTime()
    while ns < batchMs.int64 * 1_000_000:
      units += pass(work)
      ns = (getMonoTime()-start).inNanoseconds
    result.means[work] = float64(ns) / (1e6 * units.float64)
    if work == Playback:
      latencies.sort()
      result.frameP95 = latencies[(95*latencies.len-1) div 100].float64 / 1e6

proc sample(exe, path: string, ms: int): Batch =
  var command = exe
  var args = @["--sample", path, $ms]
  let sharedHelper = DataDir.parentDir.parentDir.parentDir / "nifty-perf-astra/benchmarks/benchmark_lock.py"
  let helper = getEnv("MP4_BENCH_LOCK_HELPER", if fileExists(sharedHelper): sharedHelper else: "")
  if helper.len > 0:
    command = findExe("python")
    args = @[helper, "--", exe] & args
  let worker = startProcess(command, args = args, options = {poUsePath, poStdErrToStdOut})
  defer: worker.close()
  var output, line: string
  while worker.outputStream.readLine(line):
    output.add(line & "\n")
  if worker.waitForExit() != 0: raise newException(IOError, "Benchmark worker failed:\n" & output)
  # The optional lock helper announces a wait before forwarding worker stdout.
  parseJson(output.strip.splitLines()[^1]).jsonTo(Batch)

proc median(values: seq[float64]): float64 =
  let ordered = values.sorted()
  (ordered[(ordered.len-1) div 2] + ordered[ordered.len div 2]) / 2

proc summarize(runs: seq[Batch], metric: int): float64 =
  var values: seq[float64]
  for run in runs:
    values.add(if metric > ord(high(Work)): run.frameP95 else: run.means[Work(metric)])
  median(values)

proc main() =
  let args = commandLineParams()
  if args.len == 3 and args[0] == "--sample":
    let ms = parseInt(args[2])
    if ms < 1: quit("Batch milliseconds must be positive.", 1)
    echo runBatch(args[1], ms).toJson()
    return
  var rounds = 6
  var ms = 125
  var baseline: string
  var paths: seq[string]
  for arg in args:
    if arg.startsWith("--baseline="): baseline = absolutePath(arg[11..^1])
    elif arg.startsWith("--rounds="): rounds = parseInt(arg[9..^1])
    elif arg.startsWith("--batch-ms="): ms = parseInt(arg[11..^1])
    elif arg.startsWith("--"): quit("Usage: bench_decode [--baseline=EXE] [--rounds=N] [--batch-ms=N] [CLIP ...]", 1)
    else: paths.add(absolutePath(arg))
  if rounds < 1 or ms < 1: quit("Rounds and batch milliseconds must be positive.", 1)
  if paths.len == 0:
    paths = @[DataDir / "intra.mp4", DataDir / "motion.mp4"]
    let hd = DataDir.parentDir.parentDir / "tmp/bench-720p.mp4"
    if fileExists(hd): paths.add(hd)
    else: echo "Generate the optional 720p fixture with nim r tools/make_bench_clip.nim."
  echo &"Nim {NimVersion}, {hostOS}/{hostCPU}, release"
  echo &"Median of {rounds} warmed batches, at least {ms} ms per workload."
  for path in paths:
    var old, current: seq[Batch]
    for round in 0..<rounds:
      if baseline.len > 0 and round mod 2 == 0: old.add(sample(baseline, path, ms))
      current.add(sample(getAppFilename(), path, ms))
      if baseline.len > 0 and round mod 2 != 0: old.add(sample(baseline, path, ms))
    let clip = current[0]
    for run in current & old:
      if (run.width, run.height, run.frames, run.seconds, run.pixels) !=
          (clip.width, clip.height, clip.frames, clip.seconds, clip.pixels):
        quit("Worker output mismatch for " & path, 1)
    echo &"\n{path.extractFilename}: {clip.width}x{clip.height}, {clip.frames} frames, {clip.seconds:.3f} s, pixels {clip.pixels}"
    echo "Workload                         Current ms", (if old.len > 0: "    Base ms   Speedup" else: "")
    for i in 0..ord(high(Work))+1:
      let name = if i > ord(high(Work)): "playback frame p95 (ms)" else: $Work(i)
      let value = current.summarize(i)
      var line = &"{name:<31} {value:>10.4f}"
      if old.len > 0:
        let previous = old.summarize(i)
        line.add(&" {previous:>10.4f} {previous/value:>8.2f}x")
      echo line
    let fps = 1000/current.summarize(ord(Playback))
    echo &"Playback {fps:.1f} fps ({fps * clip.seconds / clip.frames.float64:.2f}x source rate)"

main()
