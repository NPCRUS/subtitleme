#!/usr/bin/env bash
# Pipeline A regression tests (real audio clips -> subtitleme generate).
# Usage: scripts/pipeline-a-tests.sh [--mode live|mock] [--case ID] [--update-baseline] [--strict-known] [--require-media]
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
exec python3 "$ROOT/scripts/pipeline-a-tests.py" "$@"
