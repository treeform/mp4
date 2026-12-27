# mp4

A pure Nim reader for silent MP4 video previews. It indexes the video track, decodes H.264 pictures, and seeks to a frame or media timestamp. The library uses the Nim standard library and runs without FFmpeg, native codec libraries, or a platform media framework.

```nim
import mp4

let video = openMp4("clip.mp4")  # newMp4(data) accepts a string of bytes.
let frame = video.readFrame(video.frameAt(0.5))
let pixels = frame.rgba()        # Owned, top-down RGBA8.
echo frame.width, " x ", frame.height, ", ", pixels.len, " bytes"
```

## Supported video

The first release supports progressive 8-bit 4:2:0 H.264 Baseline video in self-contained, unfragmented MP4 files with an `avc1` sample entry. It decodes I pictures (IDR and non-IDR) and single-reference P pictures, CAVLC residuals, quarter-pixel motion compensation and the in-loop deblocking filter. Each picture uses one slice and P pictures use the previous picture as their single reference. Audio tracks are skipped.

The sample index supports variable frame durations, multiple chunks, 32-bit and 64-bit chunk offsets and seeking from sync samples. The output contains the visible cropped picture and exposes the AVC pixel aspect ratio. A reader owns its current reference picture. Use a separate reader per decoding thread.

Main and High profiles, B pictures, multiple references, CABAC, interlacing, fragmented MP4, nontrivial edit lists, and audio playback are outside this release. Unsupported coding features raise `Mp4Error` when opening the track or decoding the affected picture. Container display matrices are not applied.

To produce a compatible clip with x264:

```sh
ffmpeg -i input -an -c:v libx264 -profile:v baseline -pix_fmt yuv420p -x264-params ref=1:slices=1:threads=1 -movflags +faststart clip.mp4
```

## Verification

With Nim 2.2 or newer, run `nim r -d:release tests/tests.nim`. The tests contain small synthetic fixtures and independent per-frame pixel checksums, including a variable-rate clip with interleaved audio. The optional reference tool compares every visible Y, Cb and Cr sample against FFmpeg:

```sh
nim r -d:release tools/check_reference.nim tests/data/intra.mp4 tests/data/motion.mp4
```

To build the same tests for the ARM64 iOS Simulator with Xcode installed:

```sh
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
target="-target arm64-apple-ios16.0-simulator -isysroot $sdk"
nim c --os:ios --cpu:arm64 --cc:clang --passC:"$target" --passL:"$target" --nimcache:tmp/ios -o:tmp/check_ios tests/tests.nim
```

## Benchmarking

Build a release executable on the revision you want to measure. For an A/B comparison, keep the first executable, change revisions, and build the second with the same compiler and flags.

```sh
nim c -d:release -o:tmp/bench-before tools/bench_decode.nim
# On the candidate revision
nim c -d:release -o:tmp/bench-after tools/bench_decode.nim
tmp/bench-after --baseline=tmp/bench-before
```

The default corpus covers cropped intra pictures and variable-rate predicted pictures. It also includes the 30-frame 720p motion clip when present. Generate it once with FFmpeg/libx264 and use the same file for both revisions. Pass paths to measure other compatible clips.

```sh
nim r -d:release tools/make_bench_clip.nim
tmp/bench-after --baseline=tmp/bench-before tests/data/intra.mp4 tests/data/motion.mp4 tmp/bench-720p.mp4
```

Each fresh worker preloads a clip, verifies its output, and warms each operation. The driver alternates the order of the two binaries and reports medians over six batches of at least 125 ms. Use `--rounds=N` and `--batch-ms=N` to change the sampling time. All frames contribute to a YUV and RGBA fingerprint that must match across workers. Checked-in fixtures also have independent per-frame YUV checksums.

Open measures in-memory indexing. Poster includes open, first decode and conversion. Sequential decode and playback each open a fresh reader per pass. RGBA alone repeats conversion of the middle frame. Playback includes conversion and records individual frame latencies for p95. Scrubbing alternates six forward and backward targets on an open reader. Display, resizing, file reads and verification fall outside the timed workloads. The driver uses the shared benchmark lock when available in a sibling `nifty-perf-astra` checkout. Set `MP4_BENCH_LOCK_HELPER` to use a helper elsewhere.

For a Chrome trace, put Fluffy and its jsony dependency on the Nim import path and trace a single frame. Add `-d:mp4ProfileDetail` to include per-macroblock reconstruction and motion prediction. Trace timings include instrumentation overhead. Use the release benchmark for speed comparisons.

```sh
nim r -d:release -d:mp4Profile -d:mp4ProfileDetail tools/profile_decode.nim tmp/bench-720p.mp4 8 tmp/frame.json
```

The AVC reconstruction code and codebooks draw on the MIT-licensed Go AVC decoder at revision `d76ef921e30ff8291c258ef728b5ceef85f58b29`. The Nim implementation has no Go build or runtime dependency. [Upstream source](https://github.com/gen2brain/h264/tree/d76ef921e30ff8291c258ef728b5ceef85f58b29/avc) · [Upstream license](LICENSE-h264)
