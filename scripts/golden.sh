#!/usr/bin/env bash
# Golden benchmark: score final generated dialogue-only SRT against the cleaned HQCLUB dialogue reference.
# Green (exit 0) at >= 90.0% golden dialogue words matched; red (exit 1) below.
# Usage: scripts/golden.sh [--srt PATH] [--generate [--media PATH] [--work-dir DIR] [--refresh-refine] [--asr-engine ENGINE]]
#        [--golden JSON] [--report PATH]
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"

# Keep local Blood toolchain/caches inside the repo workflow when not already configured.
if ! command -v blood >/dev/null 2>&1 && [ -x "$ROOT/.toolchain/blood/bin/blood" ]; then
  export PATH="$ROOT/.toolchain/blood/bin:$PATH"
fi
export BLOOD_DB="${BLOOD_DB:-/tmp/opencode/subtitleme-blood-db}"
export BLOOD_PKG_CACHE="${BLOOD_PKG_CACHE:-/tmp/opencode/subtitleme-pkg-cache}"
export BLOOD_CC="${BLOOD_CC:-$ROOT/scripts/blood-cc.sh}"

default_srt='Gor`ko_2013_BDRip_by_Dalemake.ru.srt'
default_media='golden/Gor`ko_2013_BDRip_by_Dalemake.mkv'
candidate="${GOLDEN_SRT:-$default_srt}"
media="${GOLDEN_MEDIA:-$default_media}"
golden="tests/golden/gorko.ru.json"
report=".tmp/golden/report.txt"
do_generate=0
refresh_refine=0
work_dir=""
asr_engine=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --srt)
      [ "$#" -ge 2 ] || { echo "missing value for --srt" >&2; exit 2; }
      candidate="$2"
      shift 2
      ;;
    --golden)
      [ "$#" -ge 2 ] || { echo "missing value for --golden" >&2; exit 2; }
      golden="$2"
      shift 2
      ;;
    --report)
      [ "$#" -ge 2 ] || { echo "missing value for --report" >&2; exit 2; }
      report="$2"
      shift 2
      ;;
    --generate)
      do_generate=1
      shift
      ;;
    --media)
      [ "$#" -ge 2 ] || { echo "missing value for --media" >&2; exit 2; }
      media="$2"
      shift 2
      ;;
    --work-dir)
      [ "$#" -ge 2 ] || { echo "missing value for --work-dir" >&2; exit 2; }
      work_dir="$2"
      shift 2
      ;;
    --refresh-refine)
      refresh_refine=1
      shift
      ;;
    --asr-engine)
      [ "$#" -ge 2 ] || { echo "missing value for --asr-engine" >&2; exit 2; }
      asr_engine="$2"
      shift 2
      ;;
    --help|-h)
      sed -n '2,5p' "$0" | sed 's/^# //'
      exit 0
      ;;
    -*)
      echo "unknown option: $1" >&2
      exit 2
      ;;
    *)
      if [ "$candidate" != "$default_srt" ] && [ "$candidate" != "$1" ]; then
        echo "unexpected argument: $1" >&2
        exit 2
      fi
      candidate="$1"
      shift
      ;;
  esac
done

if [ "$do_generate" -eq 1 ]; then
  args=(generate "$media" --from ru -o "$candidate")
  if [ -n "$work_dir" ]; then args+=(--work-dir "$work_dir"); fi
  if [ "$refresh_refine" -eq 1 ]; then args+=(--refresh-refine); fi
  if [ -n "$asr_engine" ]; then args+=(--asr-engine "$asr_engine"); fi
  "$ROOT/subtitleme" "${args[@]}"
fi

if [ ! -f "$candidate" ]; then
  echo "golden: candidate SRT not found: $candidate (run with --generate or pass --srt PATH)" >&2
  exit 2
fi
if [ ! -f "$golden" ]; then
  echo "golden: golden JSON not found: $golden" >&2
  exit 2
fi
if [ ! -x "$ROOT/bin/golden-eval" ]; then
  blood build subtitleme.golden_eval.main -o "$ROOT/bin/golden-eval" >/dev/null
fi
exec "$ROOT/bin/golden-eval" "$golden" "$candidate" --report "$report"
