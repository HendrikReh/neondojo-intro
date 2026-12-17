# Developing NeonDojo

Start with the [build and playback instructions](README.md#build-and-play).
[build.sh](build.sh) assembles [neondojo.s](neondojo.s) into `neondojo.o`
and links `neondojo_intro` with `_main` as its entry point. The script writes
both files next to itself, rejects executables over 65,536 bytes, and prints
the direct dependencies with `otool -L`.

The linker takes the deployment target and SDK version fields from
`sw_vers` on the build host. Check the resulting `minos` field before
copying a build to another Mac.

```sh
otool -l ./neondojo_intro | grep -A 6 LC_BUILD_VERSION
```

## From sound to picture

`_main` maps a zero-filled 16 MiB arena and keeps its base in `x28`.
The `OFF_*` constants at the top of the source locate the buffers.
`ST_*` offsets are relative to the runtime state at `x28 + OFF_STATE`.
The audio callback receives its own arena pointer in `x0`.

1. `init_sin_lut` builds a 4,096-entry sine table. `init_stars` uses a fixed
   seed so the stars and embers repeat across runs.
2. `synth_render_all` writes interleaved stereo PCM to `OFF_PCM`. Every
   800 stereo samples (48,000 / 60), it stores one peak kick value in
   `OFF_KICK`. This lets any frame react to the beat even when rendered
   out of order.
3. `render_frame` takes the frame index in `w0` and the destination address
   in `x1`. Its private passes share elapsed seconds in `s8` and kick level
   in `s9`. Keep both read-only. The caller saves `d8` through `d15` once,
   leaving `s10` through `s15` available for temporary values in each pass.
4. The scene passes draw into `OFF_HDR`. `pass_hdr_bloom` extracts bright
   pixels at 160 × 90 and blurs them horizontally and vertically twice.
   `pass_tonemap_bgra` combines the glow and scene, applies the fades and
   ACES tone curve, and packs the result into BGRA8.

During playback, `mac_run_loop` uses elapsed hardware ticks to select the
frame. A late render can skip a frame to keep the timeline moving. AppKit
handles events, and Core Graphics wraps alternating framebuffers for a
Core Animation layer. AudioToolbox calls `aq_callback` to refill three
queued buffers from the precomputed PCM.

## Scene and music edits

Search for these labels in `neondojo.s`. The final two snapshots use the
same scene passes. The visual fade starts at 37 seconds.

| Time | Main passes | Verification sample |
| --- | --- | --- |
| 0–8 s | `pass_horizon_grid`, `pass_stars`, `pass_torii_gate` | 180 · 3 s · `act1_torii.ppm` |
| 8–16 s | `pass_neon_tunnel`, `pass_tunnel_orbs` | 660 · 11 s · `act2_tunnel.ppm` |
| 16–24 s | `pass_bg_arena`, `pass_stars`, `pass_dice_31` | 1140 · 19 s · `act3_arena.ppm` |
| 24–40 s | Opening passes in mode 1, then `pass_neondojo_wordmark` and `pass_embers` | 1680 · 28 s · `act4_word.ppm` and 2190 · 36.5 s · `act5_outro.ppm` |

- **Lettering.** Each entry in `wordmark_letters` gives a starting segment
  index and count in `wordmark_segs`. Each segment stores two endpoints as
  four floats. Editing the shared O changes all three occurrences.
- **Score.** At 120 BPM a sixteenth note lasts 6,000 stereo samples. Four
  bars take eight seconds, so bars 4, 8, and 12 line up with the scene
  changes. Edit `synth_bass_hz`, `synth_chords`, `synth_arp_pat`, and
  `synth_lead_hz` for notes. The step triggers in `synth_render_all` control
  when instruments enter and leave.
- **Timing and resolution.** The constants at the top determine buffer
  lengths, but the arena offsets, pixel coordinates, floating-point time
  factors, and PPM header are fixed. Check those together when changing
  dimensions or rates. The audio copy loop assumes 16-byte chunks.

## Check a change

Run this from the checkout before and after a change. Save the first
directory as `before="$out"` and compare it with the second using
`diff -qr "$before" "$out"` when the expected output is unchanged.

```sh
./build.sh
intro="$PWD/neondojo_intro"
out="$(mktemp -d)"
(cd "$out" && "$intro" --verify)
wc -c "$out"/*
afinfo "$out/neondojo_audio.wav"
```

Each PPM should contain 691,215 bytes, including its 15-byte P6 header.
The 40-second WAV should contain 7,680,044 bytes, including its 44-byte
header. The exporter exits with status 1 if it cannot create or fully
write an output file.

`synth_ms` measures full soundtrack synthesis in milliseconds.
`avg_frame_us` averages just the five calls to `render_frame` in
microseconds. It excludes file output and window presentation. To inspect
a transition, replace an entry in `verify_frames` temporarily, rebuild,
and export again. Frame 1440 captures the title flash.

Finish by running `./neondojo_intro` without arguments. Check the scene
cuts against the music, the final fade, and early exit with Esc or the
window close button. Headless verification skips the live window and
audio queue.
