#!/bin/sh
set -eu

DIR="$(cd "$(dirname "$0")" && pwd)"
INTRO="$DIR/neondojo_intro"
LIMIT=65536
SDK="$(xcrun --show-sdk-path)"
# Match the deployment target to the build host's major.minor version.
MACOS_VER="$(sw_vers -productVersion | awk -F. '{print $1 "." $2}')"

as -arch arm64 "$DIR/neondojo.s" -o "$DIR/neondojo.o"
ld -arch arm64 \
   -platform_version macos "$MACOS_VER" "$MACOS_VER" \
   -syslibroot "$SDK" \
   -e _main \
   -dead_strip \
   -S -x \
   -o "$INTRO" \
   "$DIR/neondojo.o" \
   -framework AppKit \
   -framework CoreGraphics \
   -framework QuartzCore \
   -framework AudioToolbox \
   -lobjc

SIZE="$(stat -f%z "$INTRO")"
echo "Built: $INTRO ($SIZE bytes / $LIMIT byte limit)"
if [ "$SIZE" -ge "$LIMIT" ]; then
    echo "ERROR: Binary must be smaller than 64 KiB!" >&2
    exit 1
fi
otool -L "$INTRO"
