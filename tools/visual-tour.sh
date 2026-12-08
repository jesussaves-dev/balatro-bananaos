#!/bin/sh
# Render the scripted visual tour (compat/banana/tour.lua) on the PC and write one PNG per game state.
#
# Usage: tools/visual-tour.sh <out dir> [dual|single]
# Needs build/balatro-banana.love (scripts/package-balatro.sh) and the host LÖVE 11.5 (BANANA_HOST_LOVE).
# The game is unpacked once to a cache; compat/banana is copied over it on every run, so a layout change is
# checked without repackaging.
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
OUT="${1:?usage: visual-tour.sh <out dir> [dual|single]}"
MODE="${2:-dual}"
LOVE_HOST="${BANANA_HOST_LOVE:-/home/tom/balatro-port/squashfs-root/AppRun}"
CACHE="${TMPDIR:-/tmp}/balatro-banana-tour-game"

[ -f "$ROOT/build/balatro-banana.love" ] || { echo "run scripts/package-balatro.sh first" >&2; exit 1; }
if [ ! -f "$CACHE/main.lua" ] || [ "$ROOT/build/balatro-banana.love" -nt "$CACHE/main.lua" ]; then
    rm -rf "$CACHE"
    mkdir -p "$CACHE"
    python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' \
        "$ROOT/build/balatro-banana.love" "$CACHE"
fi
cp "$ROOT"/compat/banana/*.lua "$CACHE/banana/"

mkdir -p "$OUT"
OUT="$(CDPATH= cd -- "$OUT" && pwd)"
HOME_DIR="$(mktemp -d "${TMPDIR:-/tmp}/balatro-tour-home.XXXXXXXX")"
trap 'rm -rf "$HOME_DIR"' EXIT

if [ "$MODE" = dual ]; then H=1536; else H=768; fi
set +e
HOME="$HOME_DIR" XDG_DATA_HOME="$HOME_DIR/data" XDG_CONFIG_HOME="$HOME_DIR/config" \
LIBGL_ALWAYS_SOFTWARE=1 SDL_AUDIODRIVER=dummy SDL_VIDEODRIVER="${SDL_VIDEODRIVER:-offscreen}" \
BANANA_BOARD=rgds-plus BANANA_RUMBLE=off BANANA_DISPLAY_MODE="$MODE" BANANA_PANEL_W=1024 BANANA_PANEL_H=768 \
BANANA_TOUR="$OUT" BANANA_TOUR_H="$H" \
    timeout 300 "$LOVE_HOST" "$CACHE" > "$OUT/runtime.log" 2>&1
RC=$?
set -e
grep '^\[tour\]' "$OUT/runtime.log" | grep -v ' shot ' || true
echo "exit $RC, $(ls "$OUT"/*.png 2>/dev/null | wc -l) shots in $OUT"
[ "$RC" -eq 0 ]
