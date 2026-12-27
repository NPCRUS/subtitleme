#!/usr/bin/env bash
# Dev helper for visually calibrating dual-subtitle burn-in without re-encoding the whole film.
# Renders PNG stills at chosen film timestamps using the same style defaults as `subtitleme burn`.
# Usage: scripts/burn-calibration.sh <video.mkv> <primary.srt> <secondary.srt> [seconds ...]
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
if [ "$#" -lt 3 ]; then
  echo "usage: $0 <video.mkv> <primary.srt> <secondary.srt> [seconds ...]" >&2
  exit 2
fi
VIDEO="$(realpath "$1")"
PRIMARY="$(realpath "$2")"
SECONDARY="$(realpath "$3")"
shift 3
if [ "$#" -eq 0 ]; then
  set -- 118.5 141.5 1992.7 3549.5
fi
PRIMARY_SIZE="${PRIMARY_SIZE:-18}"
SECONDARY_SIZE="${SECONDARY_SIZE:-14}"
BOTTOM_MARGIN="${BOTTOM_MARGIN:-8}"
GAP="${GAP:-4}"
SECONDARY_MARGIN=$((BOTTOM_MARGIN + PRIMARY_SIZE * 2 + GAP))
FONT="${FONT:-Noto Sans CJK SC}"
OUT="$ROOT/.tmp/burn-calibration"
rm -rf "$OUT"
mkdir -p "$OUT"
cp "$PRIMARY" "$OUT/primary.srt"
cp "$SECONDARY" "$OUT/secondary.srt"
cd "$OUT"
i=0
for t in "$@"; do
  i=$((i + 1))
  label="$(printf '%02d' "$i")-${t//:/_}s"
  ffmpeg -nostdin -v error -y -ss "$t" -copyts -i "$VIDEO" -frames:v 1 \
    -vf "subtitles=primary.srt:force_style='FontName=$FONT,FontSize=$PRIMARY_SIZE,Outline=1.0,Shadow=0,Alignment=2,MarginV=$BOTTOM_MARGIN,MarginL=12,MarginR=12,PrimaryColour=&H00FFFFFF,OutlineColour=&H00000000,BorderStyle=1',subtitles=secondary.srt:force_style='FontName=$FONT,FontSize=$SECONDARY_SIZE,Outline=0.9,Shadow=0,Alignment=2,MarginV=$SECONDARY_MARGIN,MarginL=12,MarginR=12,PrimaryColour=&H00FFFFFF,OutlineColour=&H00000000,BorderStyle=1'" \
    "frame-${label}.png"
  echo "$OUT/frame-${label}.png"
done
