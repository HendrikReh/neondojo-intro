# NeonDojo

[![Latest GitHub release](https://img.shields.io/github/v/release/HendrikReh/neondojo-intro?logo=github&color=ff77b0)](https://github.com/HendrikReh/neondojo-intro/releases/latest)
[![Total GitHub release downloads](https://img.shields.io/github/downloads/HendrikReh/neondojo-intro/total?color=59e4fa)](https://github.com/HendrikReh/neondojo-intro/releases)
[![macOS on Apple Silicon](https://img.shields.io/badge/macOS-Apple%20Silicon-59e4fa?logo=apple&logoColor=white)](#build-and-play)
[![Executable under 64 KiB](https://img.shields.io/badge/executable-%3C%2064%20KiB-ff77b0)](build.sh)
[![Last commit](https://img.shields.io/github/last-commit/HendrikReh/neondojo-intro?color=59e4fa)](https://github.com/HendrikReh/neondojo-intro/commits/master/)
[![GitHub stars](https://img.shields.io/github/stars/HendrikReh/neondojo-intro?style=flat&color=ff77b0)](https://github.com/HendrikReh/neondojo-intro/stargazers)

**Six scenes, 40 seconds, under 64 KiB.** NeonDojo is a demoscene intro for
Apple Silicon Macs. A single [ARM64 assembly file](neondojo.s) draws every
frame and synthesizes the stereo soundtrack. Even the lettering is made
from line segments. Playback needs no external images, fonts, or audio files.

[**NeonDojo v1.0.0**](https://github.com/HendrikReh/neondojo-intro/releases/tag/v1.0.0) · [Build and play](#build-and-play) · [Export an MP4](#export-an-mp4) · [Developer guide](DEVELOPER.md)

## Downloads

- [**Apple Silicon executable (ZIP)**](https://github.com/HendrikReh/neondojo-intro/releases/download/v1.0.0/neondojo_intro.zip) · 12.1 KiB · macOS 14 or later
  [![ZIP downloads](https://img.shields.io/github/downloads/HendrikReh/neondojo-intro/neondojo_intro.zip?displayAssetName=false&label=ZIP%20downloads&color=59e4fa)](https://github.com/HendrikReh/neondojo-intro/releases)
- [Full intro as MP4](https://github.com/HendrikReh/neondojo-intro/releases/download/v1.0.0/NeonDojo-Retina.mp4) · 35.2 MiB · 720p at 60 fps with stereo audio
  [![MP4 downloads](https://img.shields.io/github/downloads/HendrikReh/neondojo-intro/NeonDojo-Retina.mp4?displayAssetName=false&label=MP4%20downloads&color=ff77b0)](https://github.com/HendrikReh/neondojo-intro/releases)

### Run the downloaded executable

Double-click `neondojo_intro.zip` in Finder unless your browser already
extracted it. The ZIP preserves execute permissions.

In Terminal, switch to the folder containing `neondojo_intro` (for example,
`cd ~/Downloads`). Check the extracted executable’s SHA-256 checksum.

```sh
echo '414eccb9a4b92f5f15ff083b7f7e823a4f0637698ec83fd23110464c5dc1e28a  neondojo_intro' | shasum -a 256 -c -
```

Run the intro only if you trust the source and see `neondojo_intro: OK`.

```sh
./neondojo_intro
```

### If macOS Gatekeeper blocks the first launch

The executable has an ad hoc signature and Apple hasn’t notarized it.
Use [Apple’s per-file exception](https://support.apple.com/en-us/102445)
only if macOS can’t verify the developer or check the file for malware.
**Stop if macOS detects malware, reports damage, or says the file will harm your Mac.**

1. Dismiss the alert without moving the file to the Trash.
2. Within an hour, open **System Settings → Privacy & Security** and scroll
   to **Security**.
3. Next to `neondojo_intro`, choose **Open Anyway**. On some macOS versions,
   click **Open** first. Confirm the prompt and authenticate if asked.
4. If the intro doesn’t start, run `./neondojo_intro` again in Terminal.

If **Open Anyway** is unavailable, you can [build from source](#build-and-play)
or watch the MP4.

## Screenshots

Select a frame to see the full **1280 × 720** render.

| [![A torii gate reflected in a neon grid at sunrise](screenshots/torii.png)](screenshots/torii.png) | [![A glowing eclipse above two ridgelines and their reflection](screenshots/crossing.png)](screenshots/crossing.png) |
| :---: | :---: |
| **00:03 · Sunrise** | **00:09 · Moonlit crossing** |
| [![Cyan and coral chevrons spiraling toward the center of the tunnel](screenshots/tunnel.png)](screenshots/tunnel.png) | [![A three and a one floating above a backgammon board](screenshots/arena.png)](screenshots/arena.png) |
| **00:15 · Warp tunnel** | **00:21 · Opening roll** |
| [![Twelve luminous strands forming a rotating trefoil knot](screenshots/knot.png)](screenshots/knot.png) | [![The NeonDojo title and torii crest reflected in rippling water](screenshots/title.png)](screenshots/title.png) |
| **00:28 · Torus knot** | **00:35 · NeonDojo** |

## Build and play

Use an Apple Silicon Mac with macOS 14 or later and Xcode or the Xcode
Command Line Tools. If the tools are missing, run `xcode-select --install`.

```sh
git clone https://github.com/HendrikReh/neondojo-intro.git
cd neondojo-intro
./build.sh
./neondojo_intro
```

The build prints the executable size and fails at 65,536 bytes or more.
It sets the minimum macOS version to the build Mac’s major and minor
release, so build locally for the Mac you plan to use.

The intro plays once at a target of **60 fps**. Press **Esc** or close the
window to stop early. Both window sizes use the same native 1280 × 720 render.

| Command | Window size | Best fit |
| --- | --- | --- |
| `./neondojo_intro` | 640 × 360 points | One rendered pixel per backing pixel on a 2× Retina display |
| `./neondojo_intro --2x` | 1280 × 720 points | A larger window or pixel-for-pixel playback on a 1× display |

## Export an MP4

Install FFmpeg with `libx264`, AAC, and `ffprobe` support. With Homebrew,
run `brew install ffmpeg`. Then run the exporter from the checkout.

```sh
./export.sh
```

This builds the intro and creates `neondojo_intro.mp4` in the current
directory. To choose another destination, run `./export.sh "My intro.mp4"`.
The exporter leaves existing files untouched.

The MP4 contains all **2,400 frames at 60 fps** and 48 kHz stereo audio.
The renderer streams directly to FFmpeg without opening a window. Even
if encoding takes longer than playback, every frame makes it into the file.

## Export stills and sound

```sh
intro="$PWD/neondojo_intro"
out="$(mktemp -d)"
(cd "$out" && "$intro" --verify)
echo "$out"
```

This writes one binary PPM per scene, a seventh during the fade, and the
full 16-bit stereo WAV. The terminal shows synthesis and frame timings.
Use `--wav` for the soundtrack alone. Both modes replace matching files
in the working directory. Run `./neondojo_intro --help` for all options.

The [developer guide](DEVELOPER.md) maps the music and scene cuts to the
assembly and explains how to verify changes.
