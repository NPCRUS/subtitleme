#!/usr/bin/env bash
# Pipeline A audio-core regression tests (pre-extracted WAV -> VAD/ASR/cues, no LLM/Python runner).
# Usage: scripts/pipeline-a-tests.sh [--case ID]... [--jobs N] [--update-baseline]
#        [--strict-known] [--refresh-wavs] [--require-media]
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
export BLOOD_NO_VERDICT_CACHE=1

cases=""
jobs=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --case)
      [ "$#" -ge 2 ] || { echo "missing value for --case" >&2; exit 2; }
      if [ -n "$cases" ]; then cases="$cases,$2"; else cases="$2"; fi
      shift 2
      ;;
    --job|--jobs)
      [ "$#" -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
      jobs="$2"
      shift 2
      ;;
    --update-baseline)
      export PIPELINE_A_UPDATE_BASELINE=1
      shift
      ;;
    --strict-known)
      export PIPELINE_A_STRICT_KNOWN=1
      shift
      ;;
    --refresh-wavs)
      export PIPELINE_A_REFRESH_WAVS=1
      shift
      ;;
    --require-media)
      export PIPELINE_A_REQUIRE_MEDIA=1
      shift
      ;;
    --help|-h)
      sed -n '2,5p' "$0" | sed 's/^# //'
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 2
      ;;
  esac
done
if [ -n "$cases" ]; then export PIPELINE_A_CASES="$cases"; fi
if [ -n "$jobs" ]; then export PIPELINE_A_JOBS="$jobs"; fi
if [ ! -x "$ROOT/bin/audio-eval" ]; then
  blood build subtitleme.audio_eval.main -o "$ROOT/bin/audio-eval" >/dev/null
fi
exec blood test -k "pipeline-a" --show-output
