## Generate the optional one-second 720p motion workload with FFmpeg/libx264.
import std/[os, osproc]

let path = if paramCount() == 1: paramStr(1) else: "tmp/bench-720p.mp4"
if paramCount() > 1: quit("Usage: make_bench_clip [OUTPUT.mp4]", 1)
if path.parentDir.len > 0: createDir(path.parentDir)
let child = startProcess("ffmpeg", args = ["-nostdin", "-v", "error", "-y",
  "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30", "-frames:v", "30",
  "-an", "-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p",
  "-crf", "23", "-x264-params", "ref=1:slices=1:threads=1:keyint=15:min-keyint=15:scenecut=0",
  "-movflags", "+faststart", path], options = {poUsePath, poParentStreams})
let code = child.waitForExit()
child.close()
quit(code)
