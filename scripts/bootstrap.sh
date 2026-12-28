#!/usr/bin/env bash
# Idempotent local bootstrap for SubtitleMe. Everything stays inside this checkout:
#   .toolchain/blood      Blood 0.0.23
#   vendor/audio          static whisper/ggml libs, shared sherpa-onnx libs, headers
#   vendor/src            build trees
#   models                Whisper + VAD + diarization + tagging models
#   bin/subtitleme        compiled Blood binary (launched through ./subtitleme)
# Tool caches required by Blood live outside the checkout (in /tmp/opencode by default).
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
mkdir -p .bootstrap .tmp vendor/audio/lib vendor/audio/include vendor/audio/shared/lib vendor/src models/whisper models/vad models/diarization models/tagging bin

say() { printf '\n== %s\n' "$*"; }

say "checking host tools"
missing=0
for c in clang clang++ cmake ninja gcc g++ curl tar bzip2 sha256sum ffmpeg ffprobe mkvmerge git; do
  if ! command -v "$c" >/dev/null 2>&1; then echo "missing: $c" >&2; missing=1; fi
done
if [ "$missing" -ne 0 ]; then
  echo "Install the missing host packages first, e.g. on Fedora 44:" >&2
  echo "  sudo dnf install -y clang lld cmake ninja-build gcc-c++ vulkan-loader-devel vulkan-headers glslc mkvtoolnix ffmpeg" >&2
  exit 1
fi
if ! vulkaninfo --summary 2>/dev/null | grep -q 'deviceName'; then
  echo "warning: vulkaninfo did not report a GPU; native ASR will fall back to CPU or fail" >&2
fi

say "Blood 0.0.23 (local toolchain)"
if [ ! -x .toolchain/blood/bin/blood ]; then
  curl -fsSL https://raw.githubusercontent.com/anomalyco/blood/HEAD/tools/install/install.sh -o .bootstrap/install-blood.sh
  sh .bootstrap/install-blood.sh --version 0.0.23 --root "$ROOT/.toolchain/blood"
fi
export PATH="$ROOT/.toolchain/blood/bin:$PATH"
export BLOOD_DB="${BLOOD_DB:-/tmp/opencode/subtitleme-blood-db}"
export BLOOD_PKG_CACHE="${BLOOD_PKG_CACHE:-/tmp/opencode/subtitleme-pkg-cache}"
export BLOOD_CC="$ROOT/scripts/blood-cc.sh"
mkdir -p "$BLOOD_DB" "$BLOOD_PKG_CACHE"
blood --version

say "SPIRV-Headers (needed by ggml-vulkan CMake)"
if [ ! -f vendor/audio/share/cmake/SPIRV-Headers/SPIRV-HeadersConfig.cmake ]; then
  rm -rf vendor/src/spirv-headers
  git clone --depth 1 --branch vulkan-sdk-1.4.341.0 https://github.com/KhronosGroup/SPIRV-Headers.git vendor/src/spirv-headers
  cmake -S vendor/src/spirv-headers -B vendor/src/spirv-headers/build -G Ninja -DCMAKE_INSTALL_PREFIX="$ROOT/vendor/audio" > .bootstrap/spirv-cmake.log 2>&1
  cmake --install vendor/src/spirv-headers/build > .bootstrap/spirv-install.log 2>&1
fi

say "sherpa-onnx v2.0.4 shared libraries + C header"
SHERPA_ARCHIVE=".bootstrap/sherpa-onnx-v2.0.4-linux-x64-shared-no-tts-lib.tar.bz2"
SHERPA_SHA="dcf27991f0c4becbc631087df6bb7459ebd9a87cbf7d92d5fbd4c77a7ba61293"
if [ ! -f vendor/audio/shared/lib/libsherpa-onnx-c-api.so ] || [ ! -f vendor/audio/shared/lib/libonnxruntime.so ]; then
  if [ ! -f "$SHERPA_ARCHIVE" ] || ! printf '%s  %s\n' "$SHERPA_SHA" "$SHERPA_ARCHIVE" | sha256sum -c - >/dev/null 2>&1; then
    curl -fsSL --retry 5 -o "$SHERPA_ARCHIVE" "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-linux-x64-shared-no-tts-lib.tar.bz2"
    printf '%s  %s\n' "$SHERPA_SHA" "$SHERPA_ARCHIVE" | sha256sum -c -
  fi
  rm -rf vendor/audio/shared && mkdir -p vendor/audio/shared
  tar -xjf "$SHERPA_ARCHIVE" -C vendor/audio/shared --strip-components=1
fi
if [ ! -f vendor/audio/include/sherpa-onnx/c-api/c-api.h ]; then
  mkdir -p vendor/audio/include/sherpa-onnx/c-api
  curl -fsSL -o vendor/audio/include/sherpa-onnx/c-api/c-api.h "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.4/sherpa-onnx/c-api/c-api.h"
fi

say "whisper.cpp v1.9.6 static libraries with Vulkan"
if [ ! -f vendor/audio/lib/libwhisper.a ] || [ ! -f vendor/audio/lib/libggml-vulkan.a ] || [ ! -f vendor/src/whisper.cpp/include/whisper.h ]; then
  rm -rf vendor/src/whisper.cpp
  git clone --depth 1 --branch v1.9.6 https://github.com/ggml-org/whisper.cpp.git vendor/src/whisper.cpp
  cmake -S vendor/src/whisper.cpp -B vendor/src/whisper.cpp/build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DGGML_VULKAN=1 -DBUILD_SHARED_LIBS=OFF \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_SERVER=OFF \
    -DCMAKE_PREFIX_PATH="$ROOT/vendor/audio" \
    -DCMAKE_CXX_FLAGS="-I$ROOT/vendor/audio/include" > .bootstrap/whisper-cmake.log 2>&1
  cmake --build vendor/src/whisper.cpp/build -j "$(nproc)" > .bootstrap/whisper-build.log 2>&1
fi
W=vendor/src/whisper.cpp
cp -f "$W/build/src/libwhisper.a" "$W/build/ggml/src/libggml.a" "$W/build/ggml/src/libggml-base.a" "$W/build/ggml/src/libggml-cpu.a" "$W/build/ggml/src/ggml-vulkan/libggml-vulkan.a" vendor/audio/lib/
cp -f "$W/include/whisper.h" vendor/audio/include/
mkdir -p vendor/audio/include/ggml && cp -f "$W"/ggml/include/*.h vendor/audio/include/ggml/

say "native audio shim (sm_audio.c -> libsmwhisper.a)"
if [ ! -f .bootstrap/sm_audio.o ] || [ native/sm_audio.c -nt .bootstrap/sm_audio.o ] || [ native/sm_audio.h -nt .bootstrap/sm_audio.o ] || [ ! -f vendor/audio/lib/libsmwhisper.a ]; then
  clang -O2 -fPIC -c native/sm_audio.c -o .bootstrap/sm_audio.o \
    -I native -I vendor/audio/include -I "$W/include" -I "$W/ggml/include"
  rm -f vendor/audio/lib/libsmwhisper.a
  {
    echo "CREATE vendor/audio/lib/libsmwhisper.a"
    echo "ADDMOD .bootstrap/sm_audio.o"
    for l in libggml.a libggml-vulkan.a libggml-cpu.a libggml-base.a libwhisper.a; do echo "ADDLIB vendor/audio/lib/$l"; done
    echo "SAVE"
    echo "END"
  } > .bootstrap/merge-whisper.mri
  ar -M < .bootstrap/merge-whisper.mri
fi

say "models (checksum-verified)"
fetch() { # url dest sha
  local url="$1" dest="$2" sha="$3"
  if [ -f "$dest" ] && printf '%s  %s\n' "$sha" "$dest" | sha256sum -c - >/dev/null 2>&1; then
    echo "ok (cached): $dest"
    return 0
  fi
  echo "downloading: $dest"
  curl -fsSL --retry 5 -C - -o "$dest" "$url"
  printf '%s  %s\n' "$sha" "$dest" | sha256sum -c -
}
fetch "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-q5_0.bin" "models/whisper/ggml-large-v3-q5_0.bin" "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1"
fetch "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx" "models/vad/silero_vad.onnx" "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6"
fetch "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx" "models/diarization/embedding.onnx" "f1ee61be04000b50392a63442e5dd9feaea7e81dddd494d3647cf1c3d88a1498"
if [ ! -f models/diarization/sherpa-onnx-pyannote-segmentation-3-0/model.onnx ]; then
  fetch "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2" "models/diarization/pyannote.tar.bz2" "24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488"
  tar -xjf models/diarization/pyannote.tar.bz2 -C models/diarization
fi
if [ ! -f models/tagging/sherpa-onnx-ced-mini-audio-tagging-2024-04-19/model.onnx ]; then
  fetch "https://github.com/k2-fsa/sherpa-onnx/releases/download/audio-tagging-models/sherpa-onnx-ced-mini-audio-tagging-2024-04-19.tar.bz2" "models/tagging/ced-mini.tar.bz2" "bec8bfa0af2c20ec3a9e7c6dd6c92d0fb6e96d6b25370ebe7a48e7283a60a02c"
  tar -xjf models/tagging/ced-mini.tar.bz2 -C models/tagging
fi
mkdir -p models/gigaam/gigaam-v4-ctc-e2e
GIGAAM_WEIGHTS="https://huggingface.co/ai-babai/gigaam-v4-onnx/resolve/d39e2a200f596315acef7003d246b65a73e9a327/ctc-e2e"
fetch "$GIGAAM_WEIGHTS/model.int8.onnx" "models/gigaam/gigaam-v4-ctc-e2e/model.int8.onnx" "0f61ec8ca69517cb68e24531c5000053b80ab84cf7071cc294571edfae493462"
fetch "$GIGAAM_WEIGHTS/tokens.txt" "models/gigaam/gigaam-v4-ctc-e2e/tokens.txt" "c6a37fab667d53c37e66835c90083808daa116c3993c5e93ce518b5a3896de6e"

say "Blood package dependencies + binary"
if [ -f package.lock ]; then blood pkg lock --frozen >/dev/null 2>&1 || blood pkg lock >/dev/null; else blood pkg lock >/dev/null; fi
blood build subtitleme.main -o ./bin/subtitleme
blood build subtitleme.audio_eval.main -o ./bin/audio-eval
blood build subtitleme.golden_eval.main -o ./bin/golden-eval

say "doctor"
if [ -z "${DEEPSEEK_API_KEY:-}" ] && [ ! -f .env ]; then
  echo "note: no DEEPSEEK_API_KEY and no .env yet. Add DEEPSEEK_API_KEY=... to ./.env (gitignored) or export it."
fi
./subtitleme doctor || true
echo
echo "Bootstrap complete. Run:"
echo "  ./subtitleme generate '<film.mkv>' --from <src>"
echo "  ./subtitleme generate '<film.mkv>' --from <src> --dry-run    # source-language preview"
echo "  ./subtitleme translate '<film>.<src>.srt' --to <dst>"
echo "  ./subtitleme mux '<film.mkv>' '<film>.<src>.<dst>.srt' --lang <dst>"
