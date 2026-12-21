# Synthetic decoder fixtures

Both MP4 files use FFmpeg's generated test pattern. The motion clip also has a generated sine wave. The fixtures and their reference checksums are dedicated to the public domain under CC0. Each line in a `.fnv` file is the 32-bit FNV-1a checksum of one reference frame, over the visible Y, Cb and Cr bytes in that order.

The original fixtures were encoded with FFmpeg 9.1 and libx264. These commands reproduce their coding settings. Encoded bytes can vary across encoder versions.

```sh
ffmpeg -f lavfi -i 'testsrc2=size=94x66:rate=8:duration=1' -c:v libx264 -profile:v baseline -x264-params keyint=1:slices=1:no-deblock=1:threads=1 -pix_fmt yuv420p -movflags +faststart intra.mp4
ffmpeg -f lavfi -i 'testsrc2=size=158x122:rate=12:duration=2' -f lavfi -i 'sine=frequency=440:duration=2' -vf 'select=not(eq(n\,5))' -fps_mode vfr -c:a aac -b:a 24k -c:v libx264 -profile:v baseline -x264-params ref=1:threads=1:keyint=8:scenecut=0 -pix_fmt yuv420p motion.mp4
```

Both frame sizes require cropping at macroblock boundaries. The first clip has eight independent pictures. The second has 23 pictures, holds its fifth picture for two ticks and crosses multiple IDR boundaries. The optional `tools/check_reference.nim` compares decoded frames with FFmpeg directly.
