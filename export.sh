#!/bin/bash
# Stream the assembly renderer directly to FFmpeg without a raw video file.
set -euo pipefail

if [[ $# -gt 1 || ${1:-} == --help ]]; then
    echo "Usage: ./export.sh [output.mp4]"
    exit "$(( $# > 1 ? 2 : 0 ))"
fi

root="$(cd "$(dirname "$0")" && pwd)"
output="${1:-neondojo_intro.mp4}"
[[ "$output" == /* ]] || output="$PWD/$output"
if [[ -e "$output" || -L "$output" ]]; then
    echo "Output already exists: $output" >&2
    exit 1
fi
for tool in ffmpeg ffprobe; do
    if ! command -v "$tool" >/dev/null; then
        echo "Missing $tool. Install FFmpeg with libx264 support." >&2
        exit 1
    fi
done

"$root/build.sh"
intro="$root/neondojo_intro"
tmp="$(mktemp -d "$(dirname "$output")/.neondojo.XXXXXXXX")"
trap 'rm -f "$tmp/neondojo_audio.wav" "$tmp/video.mp4"; rmdir "$tmp"' EXIT

(cd "$tmp" && "$intro" --wav)
"$intro" --frames | ffmpeg -hide_banner -loglevel warning -stats -nostdin \
    -f rawvideo -pixel_format bgra -video_size 1280x720 -framerate 60 -i pipe:0 \
    -i "$tmp/neondojo_audio.wav" -map 0:v:0 -map 1:a:0 \
    -vf "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p" \
    -c:v libx264 -preset fast -crf 15 -colorspace bt709 -color_trc bt709 \
    -color_primaries bt709 -c:a aac -b:a 256k -movflags +faststart \
    -metadata title="NeonDojo" "$tmp/video.mp4"

# EOF alone cannot distinguish a complete render from a truncated stream.
frames="$(ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames \
    -of default=nw=1:nk=1 "$tmp/video.mp4")"
if [[ "$frames" != 2400 ]]; then
    echo "Incomplete export: expected 2400 frames, got $frames" >&2
    exit 1
fi
mv -n "$tmp/video.mp4" "$output"
[[ ! -e "$tmp/video.mp4" ]] || exit 1
echo "Exported $output"
