## Silent video decoding from an immutable MP4 snapshot.
import mp4/[container, avc]
export container, Picture, rgba

type Mp4Video* = ref object
  data: string
  track: VideoTrack
  config: AvcConfig
  current: Surface
  index: int

proc newMp4*(data: sink string): Mp4Video =
  let track = videoTrack(data)
  require(track.codec == "avc1", "Unsupported MP4 video codec: " & track.codec)
  let config = parseConfig(track.config)
  require(track.width == config.width and track.height == config.height,
    "MP4 and AVC dimensions disagree")
  Mp4Video(data: data, track: track, config: config, index: -1)

proc openMp4*(path: string): Mp4Video =
  newMp4(readFile(path))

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
  video.data.len + video.frameCount*sizeof(Sample) + video.track.config.len +
      video.config.referenceBytes

proc frameAt*(video: Mp4Video, seconds: float64): int =
  if seconds >= video.duration: return video.frameCount-1
  if not (seconds > 0): return 0
  video.track.frameAt(int64(seconds*video.track.timescale.float64+1e-7))

proc readFrame*(video: Mp4Video, index: int): Picture =
  require(index in 0..<video.frameCount, "Frame index outside MP4 video")
  let sync = video.track.samples[index].sync
  if video.index > index or video.index < sync:
    video.index = sync-1
    video.current = nil
  while video.index < index:
    let sample = video.track.samples[video.index+1]
    video.current = video.config.decodeSample(
      video.data[sample.offset..<sample.offset+sample.size], video.current)
    inc video.index
  video.config.visible(video.current)
