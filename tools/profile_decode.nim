## Trace one numbered frame after warming the decoder.
when not defined(mp4Profile):
  {.error: "Compile with -d:mp4Profile and Fluffy on the import path.".}

import std/[os, strutils], fluffy/measure
import ../src/mp4

if paramCount() notin 1..3: quit("Usage: profile_decode CLIP [FRAME [TRACE.json]]", 1)
let
  data = readFile(paramStr(1))
  video = newMp4(data)
  frame = if paramCount() >= 2: parseInt(paramStr(2)) else: min(1, video.frameCount-1)
  trace = if paramCount() >= 3: paramStr(3) else: "tmp/mp4-profile.json"
if frame notin 0..<video.frameCount: quit("Frame is outside this clip.", 1)
discard newMp4(data).readFrame(0).rgba()
if frame > 0: discard video.readFrame(frame-1)
if trace.parentDir.len > 0: createDir(trace.parentDir)
startTrace()
discard video.readFrame(frame).rgba()
endTrace()
dumpMeasures(trace)
