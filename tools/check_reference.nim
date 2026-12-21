## Compare the decoder's Y, Cb, and Cr output with an independent FFmpeg decode.
import std/[os, osproc, streams]
import ../src/mp4

proc check(path: string) =
  let video = openMp4(path)
  let child = startProcess("ffmpeg", args = ["-nostdin", "-v", "error",
    "-f", "mov", "-i", absolutePath(path), "-map", "0:v:0", "-an",
    "-fps_mode", "passthrough", "-pix_fmt", "yuv420p", "-f", "rawvideo",
    "pipe:1"], options = {poUsePath})
  defer:
    if child.running: child.kill()
    discard child.waitForExit()
    child.close()
  let stream = child.outputStream
  for i in 0..<video.frameCount:
    let picture = video.readFrame(i)
    for n, plane in picture.planes:
      var expected = newString(plane.len)
      var offset = 0
      while offset < expected.len:
        let n = stream.readData(addr expected[offset], expected.len-offset)
        if n <= 0: raise newException(ValueError, "Truncated reference frame")
        offset += n
      if not equalMem(unsafeAddr plane[0], unsafeAddr expected[0], plane.len):
        raise newException(ValueError, path & " differs at frame " & $i & ", plane " & $n)
  if stream.readStr(1).len != 0 or child.waitForExit() != 0:
    raise newException(ValueError, "Reference frame count or decoder exit status differs")
  echo path, ": ", video.frameCount, " frames matched byte for byte"

if paramCount() == 0: quit("Pass one or more MP4 paths", 1)
for path in commandLineParams(): check(path)
