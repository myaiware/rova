#!/usr/bin/env bash
# Regenerates resources/Rova.icns from scripts/make_icon.c. The .icns is committed, so builds need neither step.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/rova_icon.XXXXXX")
clang -std=c2x -O2 -Wall -Wextra -Werror "$root/scripts/make_icon.c" -o "$work/make_icon" \
    -framework CoreFoundation -framework CoreGraphics -framework ImageIO
mkdir "$work/Rova.iconset"
"$work/make_icon" "$work/Rova.iconset"
iconutil -c icns -o "$root/resources/Rova.icns" "$work/Rova.iconset"
echo "wrote resources/Rova.icns, PNGs in $work/Rova.iconset"
