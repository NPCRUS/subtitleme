#!/usr/bin/env bash
# Dev helper for visually calibrating dual-subtitle burn-in without re-encoding the whole film.
# Renders PNG stills at chosen film timestamps using the same combined-ASS style as `subtitleme burn`.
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
OUT="$ROOT/.tmp/burn-calibration"
rm -rf "$OUT"
mkdir -p "$OUT"
python3 - "$VIDEO" "$PRIMARY" "$SECONDARY" "$OUT/burn.ass" "$PRIMARY_SIZE" "$SECONDARY_SIZE" "$BOTTOM_MARGIN" "${FONT:-}" <<'PYEOF'
import re, subprocess, sys
video, primary_path, secondary_path, ass_path, ps, ss, bm, font = sys.argv[1:]
w, h = map(int, subprocess.check_output([
    "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
    "-of", "csv=p=0:s=x", video], text=True).strip().split("x"))
p_text = open(primary_path, encoding="utf-8-sig", errors="replace").read()
s_text = open(secondary_path, encoding="utf-8-sig", errors="replace").read()
if not font:
    cjk = any(("\u4e00" <= ch <= "\u9fff") or ("\u3040" <= ch <= "\u30ff") or ("\uac00" <= ch <= "\ud7a3") for ch in p_text + s_text)
    font = "Noto Sans CJK SC" if cjk else "DejaVu Sans"
ts_re = re.compile(r"(\d+):(\d+):(\d+)[,.>]+(\d+)\s*-->\s*(\d+):(\d+):(\d+)[,.>]+(\d+)")
def parse(path):
    out = []
    for block in re.split(r"\n\s*\n", open(path, encoding="utf-8-sig", errors="replace").read().strip()):
        lines = block.splitlines()
        idx = next((i for i, l in enumerate(lines[:3]) if "-->" in l), None)
        if idx is None:
            continue
        m = re.search(r"(\d+):(\d+):(\d+)[,.](\d+)\s*-->\s*(\d+):(\d+):(\d+)[,.](\d+)", lines[idx])
        if not m:
            continue
        g = [int(x) for x in m.groups()]
        st = ((g[0]*60+g[1])*60+g[2])*1000 + int(str(g[3]).ljust(3,"0")[:3])
        en = ((g[4]*60+g[5])*60+g[6])*1000 + int(str(g[7]).ljust(3,"0")[:3])
        out.append((st, en, "\n".join(lines[idx+1:]).strip()))
    return out
def ass_time(ms):
    cs = (ms // 10) % 100
    s = (ms // 1000) % 60
    m = (ms // 60000) % 60
    hh = ms // 3600000
    return f"{hh}:{m:02d}:{s:02d}.{cs:02d}"
def esc(raw):
    s = raw.replace("\r", "").replace("\\", "\\\\").replace("{", "\\{").replace("}", "\\}")
    s = s.replace("\n", "\\N")
    for a, b in [("<i>", "{\\i1}"), ("</i>", "{\\i0}"), ("<b>", "{\\b1}"), ("</b>", "{\\b0}"), ("<u>", "{\\u1}"), ("</u>", "{\\u0}")]:
        s = s.replace(a, b)
    return s
prx = max(1, (288 * w + h // 2) // h)
lines = [
    "[Script Info]",
    "ScriptType: v4.00+",
    f"PlayResX: {prx}",
    "PlayResY: 288",
    "WrapStyle: 0",
    "ScaledBorderAndShadow: yes",
    "",
    "[V4+ Styles]",
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
    f"Style: Primary,{font},{ps},&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1.0,0,2,12,12,{bm},1",
    f"Style: Secondary,{font},{ss},&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0.9,0,2,12,12,{bm},1",
    "",
    "[Events]",
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
]
for style, path in [("Primary", primary_path), ("Secondary", secondary_path)]:
    for st, en, text in parse(path):
        lines.append(f"Dialogue: 0,{ass_time(st)},{ass_time(en)},{style},,0,0,0,,{esc(text)}")
open(ass_path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PYEOF
cd "$OUT"
i=0
for t in "$@"; do
  i=$((i + 1))
  label="$(printf '%02d' "$i")-${t//:/_}s"
  ffmpeg -nostdin -v error -y -ss "$t" -copyts -i "$VIDEO" -frames:v 1 -vf "ass=burn.ass" "frame-${label}.png"
  echo "$OUT/frame-${label}.png"
done
