# Developing NeonDojo

Start with [build and playback](README.md#build-and-play).
[build.sh](build.sh) assembles [neondojo.s](neondojo.s) into `neondojo.o`
and links `neondojo_intro` with `_main` as its entry point. The script writes
both files next to itself and rejects binaries of 65,536 bytes or more.
The limit applies to the complete Mach-O file, including alignment and
linker metadata. The gallery and exported media stay outside the binary.

The linker uses the build host’s major and minor macOS version for both
version fields. Check `minos` before moving a build to another Mac.

```sh
otool -l ./neondojo_intro | grep -A 6 LC_BUILD_VERSION
otool -L ./neondojo_intro
```

## From sound to picture

`_main` parses the mode before allocating a zero-filled 32 MiB arena. Its
base lives in `x28`. The `OFF_*` constants locate the buffers, and `ST_*`
offsets are relative to the runtime state at `x28 + OFF_STATE`. The audio
callback receives the arena pointer in `x0` on its own thread.

1. `init_sin_lut` builds a 4,096-entry sine table. `init_stars` uses a fixed
   seed so the stars and embers repeat across runs.
2. `synth_render_all` writes 1,920,000 interleaved stereo sample frames into
   `OFF_PCM`. Every 800 sample frames (48,000 / 60), it stores one kick peak
   in `OFF_KICK`. Any video frame can then react to the beat independently.
3. `render_frame` takes the frame index in `w0` and the destination address
   in `x1`. Its private passes share seconds in `s8` and kick level in `s9`.
   Keep both read-only. The caller saves `d8` through `d15` once, leaving
   `s10` through `s15` available for temporary values in each pass.
4. The scene passes draw into `OFF_HDR`. `pass_hdr_bloom` extracts bright
   pixels at 320 × 180 and blurs them horizontally and vertically twice.
   `pass_tonemap_bgra` adds bloom, transitions, and the ACES tone curve
   before packing each pixel into four BGRA bytes.

## Timeline and score

The score runs at 120 BPM. One sixteenth lasts 6,000 stereo sample frames,
one bar lasts two seconds, and a bar boundary lands every 120 video frames.
The first four scenes each last three bars. The last two get four bars each.

| Seconds | Bars, from zero | Scene and musical cue | Main passes |
| --- | --- | --- | --- |
| 0–6 | 0–2 | Sunrise and kick pickup | `pass_horizon_grid`, `pass_stars`, `pass_torii_gate` |
| 6–12 | 3–5 | Moving ridges and half-time melody | `pass_crossing`, `pass_stars` |
| 12–18 | 6–8 | Tunnel and sixteenth-note arpeggio | `pass_neon_tunnel`, `pass_tunnel_orbs` |
| 18–24 | 9–11 | Board and syncopated bass | `pass_bg_arena`, `pass_stars`, `pass_dice_31` |
| 24–32 | 12–15 | Rotating knot, breakdown, and drum fill | `pass_knot`, `pass_stars`, `pass_embers` |
| 32–40 | 16–19 | Title, full theme, and D minor resolution | Opening passes in mode 1, then `pass_neondojo_wordmark` and `pass_embers` |

Each `score` row holds eight 16-bit values. The first selects a chord and
bass root. The next five are kick, snare, hat, bass, and arpeggio masks.
Bit 0 fires on the first sixteenth. For example, `0x1111` plays all four
quarter notes. The last two values select a one-based `lead_phrases` row
(zero skips the melody) and a crash level in quarter units.

The first four cuts use brief dips in exposure. The flash and staggered
letter reveal start at frame 1920. Picture and sound fade over the last
bar. When moving a cut, update the dispatch in `render_frame`, the exposure
curve in `pass_tonemap_bgra`, the score, and the samples in `verify_frames`.

## Resolution and presentation

Scene geometry uses a 640 × 360 coordinate system. Pixel loops run at
1280 × 720. For example, `scvtf s0, w2, #1` converts pixel 641 to design
coordinate 320.5. This evaluates the geometry at every physical pixel.
`draw_glow` takes pixel coordinates directly. `pass_crossing` caches two
ridge heights per column in `OFF_RIDGES` and reuses them for the reflection.

`mac_init_window` sets the AppKit content size and layer scale. The default
uses 640 × 360 points at scale 2, while `--2x` uses 1280 × 720 points at
scale 1. Both present the same 1280 × 720 Core Graphics image. The embedded
`__info_plist` declares high-resolution support.

`mac_run_loop` alternates two framebuffers and selects the frame from the
hardware clock. It can skip late frames to stay on time. AudioToolbox
requests precomputed PCM in three rotating buffers via `aq_callback`.

## Offline rendering and verification

[export.sh](export.sh) writes a temporary WAV with `--wav` and pipes
`--frames` to FFmpeg. Each frame is 3,686,400 bytes of raw BGRA. Keep
diagnostics off stdout in this mode. The stream totals 8,847,360,000 bytes,
but only the temporary WAV and encoded movie need disk space. The exporter
checks the frame count with `ffprobe` before moving the file into place.

Run the following from the checkout to check the frame and audio formats.

```sh
./build.sh
intro="$PWD/neondojo_intro"
out="$(mktemp -d)"
(cd "$out" && "$intro" --verify)
wc -c "$out"/*
afinfo "$out/neondojo_audio.wav"
```

Expect seven 2,764,816-byte PPMs including the 16-byte P6 header and a
7,680,044-byte stereo WAV including the 44-byte header. `synth_ms` measures
full synthesis. `avg_frame_us` averages the seven `render_frame` calls and
excludes disk writes and live presentation. Both export modes that write
files exit with status 1 on an open, write, or close failure.

To refresh the README gallery after a visual change, reuse `out` from the
previous step. The PNGs preserve the original RGB pixels.

```sh
for pair in act1_torii:torii crossing:crossing act2_tunnel:tunnel \
            act3_arena:arena knot:knot act4_word:title; do
    ffmpeg -v error -y -i "$out/${pair%:*}.ppm" -frames:v 1 \
        -compression_level 9 "screenshots/${pair#*:}.png"
done
```

For a full export check, run `./export.sh "$out/intro.mp4"` and inspect the
encoded streams.

```sh
ffprobe -v error -show_entries \
  stream=codec_name,width,height,avg_frame_rate,nb_frames,duration,sample_rate,channels \
  "$out/intro.mp4"
```

Expect 2,400 H.264 frames at 1280 × 720 and 60 fps, with 48 kHz stereo AAC.
Both tracks should last 40 seconds. Finally, run both window sizes, check
the scene changes against the drums, and test Esc and the close button.
