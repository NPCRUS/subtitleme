#!/usr/bin/env bash
# End-to-end smoke test for the separated commands:
#   generate (audio -> source SRT) -> translate (existing SRT -> target SRT) -> mux (SRT -> MKV)
# plus embedded-track translation, generate --dry-run, and cache reuse. Uses a local mock LLM.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
for c in ffmpeg ffprobe mkvmerge curl python3; do command -v "$c" >/dev/null || { echo "$c missing" >&2; exit 1; }; done
[ -f bin/subtitleme ] || { echo "run scripts/bootstrap.sh first (bin/subtitleme missing)" >&2; exit 1; }

SMOKE="$ROOT/.tmp/smoke-run"
rm -rf "$SMOKE"
mkdir -p "$SMOKE"
PORT="${SMOKE_PORT:-8877}"
python3 tools/mock_llm.py "$PORT" > "$SMOKE/mock.log" 2>&1 &
MOCK_PID=$!
cleanup() { kill "$MOCK_PID" 2>/dev/null || true; wait "$MOCK_PID" 2>/dev/null || true; }
trap cleanup EXIT
for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then break; fi
  sleep 0.2
done
curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null || { echo "mock LLM failed to start" >&2; cat "$SMOKE/mock.log" >&2; exit 1; }
LLM_URL="http://127.0.0.1:$PORT/v1"

echo "== building synthetic audio + video"
ffmpeg -v error -y -f lavfi -i "flite=text='Good evening. We need to talk about what happened yesterday.':voice=slt" -ar 16000 -ac 1 "$SMOKE/a.wav"
ffmpeg -v error -y -f lavfi -i "flite=text='I know. I am sorry, but you have to listen to me first.':voice=kal" -ar 16000 -ac 1 "$SMOKE/b.wav"
ffmpeg -v error -y -f lavfi -i "flite=text='No. You had your chance, and you lied to me.':voice=slt" -ar 16000 -ac 1 "$SMOKE/c.wav"
ffmpeg -v error -y -f lavfi -i "anullsrc=r=16000:cl=mono" -t 1.0 "$SMOKE/s.wav"
printf "file '%s'\n" "$SMOKE/a.wav" "$SMOKE/s.wav" "$SMOKE/b.wav" "$SMOKE/s.wav" "$SMOKE/c.wav" > "$SMOKE/list.txt"
ffmpeg -v error -y -f concat -safe 0 -i "$SMOKE/list.txt" -ar 16000 -ac 1 -c:a pcm_s16le "$SMOKE/speech.wav"
DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$SMOKE/speech.wav")
ffmpeg -v error -y -f lavfi -i "testsrc2=size=640x360:rate=25:duration=$DUR" -i "$SMOKE/speech.wav" -shortest \
  -c:v libx264 -preset ultrafast -crf 30 -pix_fmt yuv420p -c:a aac -b:a 96k "$SMOKE/synth.mkv"
cat > "$SMOKE/sub.srt" <<'EOF'
1
00:00:00,000 --> 00:00:04,000
Good evening. We need to talk about what happened yesterday.

2
00:00:05,000 --> 00:00:09,000
[laughs] I know. <i>I am sorry</i>, but you have to listen to me first.

3
00:00:10,000 --> 00:00:14,000
- No. You had your chance.
- And you lied to me.
EOF
mkvmerge -q -o "$SMOKE/synth-embedded.mkv" "$SMOKE/synth.mkv" --language 0:eng --track-name 0:English "$SMOKE/sub.srt"
SRC_SUM=$(sha256sum "$SMOKE/synth.mkv" | awk '{print $1}')
EMB_SUM=$(sha256sum "$SMOKE/synth-embedded.mkv" | awk '{print $1}')

echo "== generate: audio -> refined original-language SRT"
DEEPSEEK_API_KEY=mock ./subtitleme generate "$SMOKE/synth.mkv" --from en --llm-url "$LLM_URL" --work-dir "$SMOKE/work-gen" > "$SMOKE/gen.log" 2>&1 || { cat "$SMOKE/gen.log"; exit 1; }
[ -s "$SMOKE/synth.en.srt" ] || { echo "generate SRT missing"; exit 1; }
grep -q "source proofreading complete" "$SMOKE/gen.log" || { echo "expected source proofreading stage"; cat "$SMOKE/gen.log"; exit 1; }
[ -s "$SMOKE/work-gen/glossary.json" ] || { echo "source glossary missing"; exit 1; }
[ -d "$SMOKE/work-gen/refine" ] || { echo "refinement cache missing"; exit 1; }
[ "$(grep -c -- '-->' "$SMOKE/synth.en.srt")" = "3" ] || { echo "expected 3 generated cues"; cat "$SMOKE/synth.en.srt"; exit 1; }
[ "$SRC_SUM" = "$(sha256sum "$SMOKE/synth.mkv" | awk '{print $1}')" ] || { echo "generate modified source video!"; exit 1; }
! grep -q "target brief" "$SMOKE/gen.log" || { echo "generate must not translate"; exit 1; }

echo "== generate --no-refine: skips glossary/proofreading"
DEEPSEEK_API_KEY=mock ./subtitleme generate "$SMOKE/synth.mkv" --from en --no-refine --output "$SMOKE/synth.raw.srt" --llm-url "$LLM_URL" --work-dir "$SMOKE/work-gen-raw" > "$SMOKE/gen-raw.log" 2>&1 || { cat "$SMOKE/gen-raw.log"; exit 1; }
grep -q "source refinement skipped" "$SMOKE/gen-raw.log" || { echo "expected --no-refine skip"; cat "$SMOKE/gen-raw.log"; exit 1; }
[ ! -e "$SMOKE/work-gen-raw/glossary.json" ] || { echo "--no-refine should not build glossary"; exit 1; }
[ -s "$SMOKE/synth.raw.srt" ] || { echo "raw generate SRT missing"; exit 1; }

echo "== translate: generated source SRT -> Russian SRT (no audio work)"
DEEPSEEK_API_KEY=mock ./subtitleme translate "$SMOKE/synth.en.srt" --to ru --llm-url "$LLM_URL" > "$SMOKE/tr.log" 2>&1 || { cat "$SMOKE/tr.log"; exit 1; }
[ -s "$SMOKE/synth.en.ru.srt" ] || { echo "translated SRT missing"; exit 1; }
[ "$(grep -c -- '-->' "$SMOKE/synth.en.ru.srt")" = "3" ] || { echo "translate changed cue count"; cat "$SMOKE/synth.en.ru.srt"; exit 1; }
grep -q '\[MOCK\]' "$SMOKE/synth.en.ru.srt" || { echo "translated SRT lacks mock translation"; exit 1; }
grep -q "existing subtitles only; no audio analysis" "$SMOKE/tr.log" || { echo "translate should not do audio analysis"; cat "$SMOKE/tr.log"; exit 1; }
TW="$SMOKE/.subtitleme/translate/synth.en-ru"
[ -s "$TW/context.json" ] && [ -s "$TW/brief.json" ] || { echo "translate context/brief missing"; exit 1; }
[ -f "$TW/chunks/$(ls "$TW/chunks" | head -1)" ] || { echo "translation chunks missing"; exit 1; }

echo "== translate cache reuse: rerun keeps chunk files unchanged"
CHUNKS_BEFORE=$(find "$TW/chunks" -type f -name '*.json' -print0 | sort -z | xargs -0 sha256sum | sha256sum)
DEEPSEEK_API_KEY=mock ./subtitleme translate "$SMOKE/synth.en.srt" --to ru --llm-url "$LLM_URL" > "$SMOKE/tr2.log" 2>&1 || { cat "$SMOKE/tr2.log"; exit 1; }
CHUNKS_AFTER=$(find "$TW/chunks" -type f -name '*.json' -print0 | sort -z | xargs -0 sha256sum | sha256sum)
[ "$CHUNKS_BEFORE" = "$CHUNKS_AFTER" ] || { echo "expected cached translation chunks to be reused"; exit 1; }

echo "== mux: generated+translated SRT -> MKV copy"
DEEPSEEK_API_KEY=mock ./subtitleme mux "$SMOKE/synth.mkv" "$SMOKE/synth.en.ru.srt" --lang ru > "$SMOKE/mux.log" 2>&1 || { cat "$SMOKE/mux.log"; exit 1; }
ffprobe -v error -show_entries stream=index,codec_type,codec_name:stream_tags=language,title -of compact "$SMOKE/synth.ru.mkv" > "$SMOKE/probe-a.txt"
grep -q 'codec_name=subrip|codec_type=subtitle|tag:language=rus|tag:title=SubtitleMe Russian' "$SMOKE/probe-a.txt" || { cat "$SMOKE/probe-a.txt"; echo "muxed subtitle track missing"; exit 1; }
[ "$SRC_SUM" = "$(sha256sum "$SMOKE/synth.mkv" | awk '{print $1}')" ] || { echo "mux modified source video!"; exit 1; }

echo "== translate embedded MKV track as-is (SDH/markup/dash lines preserved)"
DEEPSEEK_API_KEY=mock ./subtitleme translate "$SMOKE/synth-embedded.mkv" --to ru --llm-url "$LLM_URL" --work-dir "$SMOKE/work-embed" --output "$SMOKE/embedded.ru.srt" > "$SMOKE/tr-embed.log" 2>&1 || { cat "$SMOKE/tr-embed.log"; exit 1; }
SNAP="$SMOKE/work-embed/source.srt"
grep -q '\[laughs\] I know. <i>I am sorry</i>, but you have to listen to me first.' "$SNAP" || { echo "SDH/markup not preserved in source snapshot"; cat "$SNAP"; exit 1; }
grep -q '^- No. You had your chance.$' "$SNAP" || { echo "dash-led line not preserved in source snapshot"; cat "$SNAP"; exit 1; }
[ "$(grep -c -- '-->' "$SMOKE/embedded.ru.srt")" = "3" ] || { echo "embedded translation dropped cues"; cat "$SMOKE/embedded.ru.srt"; exit 1; }
[ "$EMB_SUM" = "$(sha256sum "$SMOKE/synth-embedded.mkv" | awk '{print $1}')" ] || { echo "translate modified MKV!"; exit 1; }

echo "== generate --dry-run: source-language preview clips + report only"
DEEPSEEK_API_KEY=mock ./subtitleme generate "$SMOKE/synth-embedded.mkv" --from en --dry-run --samples 1 --sample-seconds 10 --llm-url "$LLM_URL" --work-dir "$SMOKE/work-prev" > "$SMOKE/prev.log" 2>&1 || { cat "$SMOKE/prev.log"; exit 1; }
[ -s "$SMOKE/work-prev/preview/report.html" ] || { echo "preview report missing"; exit 1; }
[ -s "$SMOKE/work-prev/preview/sample-01.mp4" ] || { echo "preview clip missing"; exit 1; }
grep -q "generate preview" "$SMOKE/work-prev/preview/report.html" || { echo "report does not look like generate preview"; exit 1; }
[ ! -e "$SMOKE/synth-embedded.en.srt" ] || { echo "dry-run must not write a full source SRT"; exit 1; }
ffprobe -v error -show_entries stream=codec_name,width,height -of compact "$SMOKE/work-prev/preview/sample-01.mp4" | grep -q 'codec_name=h264' || { echo "preview clip is not h264"; exit 1; }
[ "$EMB_SUM" = "$(sha256sum "$SMOKE/synth-embedded.mkv" | awk '{print $1}')" ] || { echo "preview modified source!"; exit 1; }

echo
echo "PASS smoke: generate (refined/no-refine), translate (generated/embedded/cache), mux, generate --dry-run"
echo "artifacts: $SMOKE"
