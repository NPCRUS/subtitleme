#!/bin/sh
# Wrapper around clang for Blood builds in this repo. Adds an rpath to the local shared
# sherpa-onnx libs on link steps so Blood's test binaries (spawned from /tmp without
# LD_LIBRARY_PATH) can load them. Use: BLOOD_CC=$PWD/scripts/blood-cc.sh blood test ...
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
for a in "$@"; do
  case "$a" in
    -c|-E|-S) exec /usr/bin/clang "$@" ;;
  esac
done
exec /usr/bin/clang "$@" -Wl,-rpath,"$ROOT/vendor/audio/shared/lib"
