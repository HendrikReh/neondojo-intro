# NeonDojo

NeonDojo is a 40-second audiovisual intro for Apple Silicon Macs. A striped
sun rises behind a torii gate, a neon tunnel leads to a backgammon board,
and a pair of dice shows 3–1 before the title lights up over water.

The entire intro fits in a **64 KiB executable**. ARM64 assembly generates
the graphics, lettering, and stereo synthwave soundtrack without external
assets. The renderer targets 640 × 360 at 60 frames per second.

## Build and play

Use an Apple Silicon Mac running macOS 14 or later with Xcode or the Xcode
Command Line Tools. If the tools are missing, run `xcode-select --install`.

```sh
git clone https://github.com/HendrikReh/neondojo-intro.git
cd neondojo-intro
./build.sh
./neondojo_intro
```

The build targets your Mac’s current macOS major and minor version. Build
on the Mac you plan to use for playback.

The intro plays once and exits. Press **Esc** or close the window to stop
early. The soundtrack is synthesized before the window opens.

## Export stills and audio

Run these commands from the project directory to save five images and the
complete soundtrack without opening a window or playing audio.

```sh
intro="$PWD/neondojo_intro"
out="$(mktemp -d)"
(cd "$out" && "$intro" --verify)
ls -lh "$out"
echo "$out"
```

The export writes five binary PPM images and `neondojo_audio.wav` (48 kHz,
16-bit stereo). **Any command-line argument** selects this mode, including
`--help`. The program replaces files with the same names in its working
directory, so the example creates a fresh directory.

See the [developer guide](DEVELOPER.md) for the scene timeline, the link
between sound and animation, and how to check a change.
