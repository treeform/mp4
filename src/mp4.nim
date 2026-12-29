## Silent video decoding from an immutable MP4 snapshot.
import mp4/[container, avc]
export container, Picture, rgba, rgbaScaled

const FrameThreadsAvailable = compileOption("threads") and defined(gcDestructors) and
  not defined(mp4Profile)

when FrameThreadsAvailable:
  import mp4/playback

type Mp4Video* = ref object
  data: string
  track: VideoTrack
  config: AvcConfig
  current: Surface
  index: int
  when FrameThreadsAvailable:
    frameThreads, lookaheadBytes: int
    queue: PlaybackQueue

proc newMp4*(data: sink string, frameThreads: range[1..8] = 1,
             maxLookaheadBytes = high(int)): Mp4Video =
  ## Opt into bounded frame-parallel decoding with frameThreads and readFrame(playing = true).
  let track = videoTrack(data)
  require(track.codec == "avc1", "Unsupported MP4 video codec: " & track.codec)
  let config = parseConfig(track.config)
  require(track.width == config.width and track.height == config.height,
    "MP4 and AVC dimensions disagree")
  result = Mp4Video(data: data, track: track, config: config, index: -1)
  when FrameThreadsAvailable:
    result.frameThreads = 1
    if frameThreads > 1:
      var largest = 0
      for sample in track.samples: largest = max(largest, sample.size)
      # Budget each reference and its temporary motion grid, residual
      # contexts, compressed sample, NAL and emulation-prevention copy.
      let slot = config.referenceBytes.int64 * 3 div 2 + 3*largest.int64
      let count = min(frameThreads.int64, maxLookaheadBytes.int64 div slot)
      if count >= 2:
        result.frameThreads = count.int
        result.lookaheadBytes = (count*slot).int

proc openMp4*(path: string, frameThreads: range[1..8] = 1,
              maxLookaheadBytes = high(int)): Mp4Video =
  newMp4(readFile(path), frameThreads, maxLookaheadBytes)

proc width*(video: Mp4Video): int = video.config.width
proc height*(video: Mp4Video): int = video.config.height
proc frameCount*(video: Mp4Video): int = video.track.samples.len
proc pixelAspect*(video: Mp4Video): float64 = video.config.aspect
proc duration*(video: Mp4Video): float64 = video.track.ticks.float64/video.track.timescale.float64
proc maxFrameRate*(video: Mp4Video): float64 =
  ## Returns the presentation rate of the shortest video sample.
  var shortest = high(int64)
  for sample in video.track.samples: shortest = min(shortest, sample.duration)
  video.track.timescale.float64 / shortest.float64

proc retainedBytes*(video: Mp4Video): int =
  result = video.data.len + video.frameCount*sizeof(Sample) + video.track.config.len +
      video.config.referenceBytes
  when FrameThreadsAvailable:
    result += video.lookaheadBytes

proc frameAt*(video: Mp4Video, seconds: float64): int =
  if seconds >= video.duration: return video.frameCount-1
  if not (seconds > 0): return 0
  video.track.frameAt(int64(seconds*video.track.timescale.float64+1e-7))

proc readFrame*(video: Mp4Video, index: int, playing = false): Picture =
  require(index in 0..<video.frameCount, "Frame index outside MP4 video")
  let sync = video.track.samples[index].sync
  var queuedThrough = video.index
  when FrameThreadsAvailable: queuedThrough += video.queue.len
  if video.index > index or queuedThrough < sync:
    when FrameThreadsAvailable: video.queue.clear()
    video.index = sync-1
    video.current = nil
  while video.index < index:
    when FrameThreadsAvailable:
      if playing and video.frameThreads > 1:
        while video.queue.len < video.frameThreads:
          let next = video.index+video.queue.len+1
          if next >= video.frameCount: break
          let s = video.track.samples[next]
          if not video.queue.submit(video.config, video.data[s.offset..<s.offset+s.size],
                                    video.current, s.sync == next):
            video.frameThreads = 1
            break
      if video.queue.len > 0:
        video.current = video.queue.take()
        inc video.index
        continue
    let sample = video.track.samples[video.index+1]
    video.current = video.config.decodeSample(
      video.data[sample.offset..<sample.offset+sample.size], video.current)
    inc video.index
  video.config.visible(video.current)
