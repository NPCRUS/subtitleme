# Native audio layer

All speech/audio inference runs in-process in the Blood binary. There is no Python runtime and no per-stage CLI subprocess.

## Components

| Component | Version / model | Role |
|---|---|---|
| `whisper.cpp` | v1.9.6 tag, built static with `GGML_VULKAN=1` and `WHISPER_BUILD_EXAMPLES=OFF` | Speech-to-text, word/segment timestamps, language detection/hint |
| Whisper model | `ggml-large-v3-q5_0.bin` (~1.1 GB) | Multilingual ASR (RU/EN/ZH) |
| `sherpa-onnx` | v2.0.4 `linux-x64-shared-no-tts-lib` | VAD, speaker diarization, audio tagging |
| Silero VAD | `silero_vad.onnx` | Speech regions |
| Diarization segmentation | `sherpa-onnx-pyannote-segmentation-3-0/model.onnx` | Speaker change detection |
| Speaker embeddings | `3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx` | Speaker clustering |
| Audio tagging | CED-mini (`model.onnx` + `class_labels_indices.csv`) | Coarse music/singing/speech evidence for dialogue-only filtering |
| SPIRV-Headers | vulkan-sdk-1.4.341.0 | Needed at build time by ggml-vulkan CMake (system package was absent) |

## Layout

```
native/sm_audio.h             public C ABI used by the shim
native/sm_audio.c             C shim implementation (C11)
vendor/audio/include/         headers (sherpa-onnx C API, whisper/ggml, spirv)
vendor/audio/lib/             static whisper/ggml archives + SPIRV cmake configs
vendor/audio/shared/lib/      shared libs: libsherpa-onnx-c-api.so, libonnxruntime.so, libsherpa-onnx-cxx-api.so
models/whisper/               ggml-large-v3-q5_0.bin
models/vad/                   silero_vad.onnx
models/diarization/           pyannote segmentation + embedding.onnx
models/tagging/               CED-mini model + labels
```

## C shim ABI

```c
int32_t sm_abi_version(void);

int32_t sm_analyze(const char *wav_path,
                   const char *vad_model,
                   const char *seg_model,
                   const char *emb_model,
                   const char *tag_model,
                   const char *tag_labels,
                   int32_t num_speakers,   // 0 = auto clustering
                   int32_t n_threads,
                   int32_t run_tags,
                   const char *out_path);

int32_t sm_transcribe(const char *wav_path,
                      const char *whisper_model,
                      const char *language,  // "" or "auto" = detect, else ISO code like "ru"
                      int32_t n_threads,
                      int32_t use_gpu,
                      const char *initial_prompt,
                      const char *out_path);
```

- Input WAV must be 16 kHz mono PCM16 (Blood extracts it with `ffmpeg`).
- Output JSON is written to `out_path`; the return code is `0` on success. On failure the file contains `{"ok":false,"error":"..."}`.
- Blood calls these with `extern service` + `std.ffi.CStr` (built inside `provide { std.mem.Arena }`), so only scalar/string arguments cross the boundary.
- All subtitle logic stays in Blood. C only loads audio, calls C libraries, and serializes JSON.

### `sm_analyze` result shape

```json
{
  "ok": true,
  "analysis": {
    "duration_ms": 13266,
    "speech": [{"start_ms": 230, "end_ms": 3618}],
    "diarization": {
      "num_speakers": 2,
      "turns": [{"start_ms": 200, "end_ms": 3625, "speaker": "SPEAKER_01", "confidence": 0.971}]
    },
    "tags": [{"start_ms": 0, "end_ms": 10000, "events": [{"name": "Speech synthesizer", "prob": 0.8655}]}],
    "warnings": []
  }
}
```

### `sm_transcribe` result shape

```json
{
  "ok": true,
  "language": "ru",
  "duration_ms": 13266,
  "segments": [{"start_ms": 0, "end_ms": 3260, "text": " ...", "no_speech_prob": 0.0}],
  "tokens": [{"start_ms": 220, "end_ms": 220, "p": 0.9918, "seg": 0, "text": "обр"}]
}
```

Token timings come from whisper token timestamps (`t0*10`, `t1*10` → ms); `seg` is the owning Whisper segment index. Whisper subword tokens are grouped into words/cues in Blood, and segment boundaries are used as cue/turn boundaries. `sm_transcribe` currently returns ASR only; `sm_analyze` is called separately for VAD/diarization/tags. `sm_transcribe` caches one `whisper_context` per process (keyed by model path + `use_gpu`, freed via `atexit`) across ASR windows/dense-split sub-windows; `wparams.no_context = true` clears prior prompt state at the start of each call so windows remain independent (`no_context=false` with reused context changes transcripts).

## Linking (important)

- **Use shared sherpa-onnx**, not the static archive. The static `libonnxruntime.a` from `sherpa-onnx-v2.0.4-linux-x64-static-no-tts-lib.tar.bz2` repeatedly crashed during ONNX Runtime initialization (`free(): invalid pointer` inside `std::regex`/`GetPciBusId`) when linked into the test binary. The shared `sherpa-onnx-v2.0.4-linux-x64-shared-no-tts-lib` libraries work and were verified with VAD, diarization, and tagging.
- whisper.cpp/ggml static archives work: link order matters (`-lwhisper` before `-lggml`, group archives).
- Working standalone link command (used to verify the shim):
  ```sh
  clang ... -Lvendor/audio/shared/lib -lsherpa-onnx-c-api \
    -Wl,--start-group -Lvendor/audio/lib \
      -lwhisper -lggml -lggml-vulkan -lggml-cpu -lggml-base \
    -Wl,--end-group \
    -lstdc++ -lvulkan -lgomp -lm -ldl -lpthread -lrt \
    -Wl,-rpath,"$PWD/vendor/audio/shared/lib"
  ```
- Blood's manifest policy refuses `-Wl,-rpath` except for system directories, so `package.blood` does **not** set an rpath. Instead the `./subtitleme` launcher exports `LD_LIBRARY_PATH=$DIR/vendor/audio/shared/lib` before exec'ing `bin/subtitleme`. Run the binary through the launcher (not `bin/subtitleme` directly from another directory) so the shared sherpa libs and models resolve.
- `libs` in `package.blood`: `["smwhisper", "sherpa-onnx-c-api", "stdc++", "vulkan", "gomp", "m", "dl", "pthread", "rt"]`; `lib_dirs`: `["vendor/audio/lib", "vendor/audio/shared/lib"]`. `libsmwhisper.a` is a merged archive of `sm_audio.o` + whisper/ggml static libs built by `scripts/bootstrap.sh`. Static sherpa archives are not used and should not sit in `vendor/audio/lib` (the linker would prefer them over the shared lib).

## Verified behavior

- Synthetic two-voice English audio (ffmpeg `flite`, then extracted to 16 kHz mono WAV):
  - VAD found 3 speech regions.
  - Diarization found 2 speakers and correctly alternated `SPEAKER_01`/`SPEAKER_00`/`SPEAKER_01`.
  - Tagging returned top-5 events per speech window.
  - Whisper loaded and ran on the Vulkan GPU; a 13 s clip finished in ~3 s including model load.
- Forcing a wrong language (`ru` on English audio) yields nonsense Russian transcript — always use `--from <lang>` correctly or `auto`.
- Real toy film, speaker-bearing 20 s clip: Whisper large-v3 produced correct Russian dialogue lines quickly on Vulkan; VAD found 3 speech regions; diarization on the 14 s English synthetic clip found 2 speakers and 3 alternating turns. On a real 20 s film clip with several similar male voices, threshold 0.5 merged everyone into one `SPEAKER_00` cluster (threshold 0.25 split into 2 overlapping clusters; CAM++ embedding was no better). Speaker attribution is therefore best-effort; translation context still identifies characters from dialogue. A future improvement is a better Russian/multilingual embedding and overlap-aware attribution.
- CAM++ embedding was also tried during threshold experiments and merged speakers even more; `embedding.onnx` (3D-Speaker ERes2Net base) is the default. The experimental CAM++ file was removed.
- Audio tagging (CED-mini) runs on 10 s windows overlapping speech; it is used only as evidence for the voice-only filter/song candidates, not as a hard drop by itself (background film score is common). The LLM dialogue classifier makes the final keep/drop decision; a real toy dry run kept 40 cues and dropped 0 in its sampled dialogue windows.

## Dependencies not installed system-wide

- `SPIRV-Headers`: cloned and CMake-installed into `vendor/audio` (`CMAKE_PREFIX_PATH=$PWD/vendor/audio`). ggml-vulkan compile line also needed `-I$PWD/vendor/audio/include` for `spirv/unified1/spirv.hpp`.
- `uv` is not needed for runtime.
- System `ffmpeg`/`ffprobe` and `mkvmerge`/`mkvextract` are used as external tools for decoding, clip rendering, muxing, and probing.
