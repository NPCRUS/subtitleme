# Providers

SubtitleMe has two pluggable Blood service seams. The four commands use them independently:

| Command | Needs `AudioIntel` | Needs `LlmBackend` | Needs neither |
|---|---|---|---|
| `generate` | yes (VAD, ASR, diarization, tagging) | yes (dialogue classifier, source glossary/context, source proofreading) | — |
| `translate` | **no** | yes (source context, target brief, chunk translation) | — |
| `mux` | no | no | ffprobe/ffmpeg/mkvmerge only |
| `burn` | no | no | ffprobe/ffmpeg only |

`dispatch_translate` provides only `http` + `Llm.OpenAiCompat`; it does not wire NativeAudio, Arena or AudioIntel. This is the compile/runtime guarantee that translation never touches audio.

## Audio: `AudioIntel`

Defined in `src/audio.blood`:

```blood
service AudioIntel {
    fn transcribe(wav: str, opts: TranscribeOptions) -> Transcript fails { AudioError }
    fn analyze(wav: str, opts: AnalyzeOptions) -> AudioAnalysis fails { AudioError }
}
```

- `transcribe` returns timed segments/tokens + detected language (whisper.cpp).
- `analyze` returns VAD speech regions, diarization turns, audio tags and warnings. With empty segmentation/embedding models and `run_tags=false` it is a fast VAD-only pass (used by `generate --dry-run` sample selection).
- First implementation `AudioIntel.Native` (`src/audio_native.blood`): `needs { NativeAudio, std.mem.Arena, std.sys.Fs }`; calls `sm_transcribe`/`sm_analyze` in `native/sm_audio.c` and decodes the JSON files into typed structs. ABI version 1.
- Adding another audio provider: implement the service module/layer, validate its config name and provide it in `main.blood`'s `dispatch_generate`; pipeline code stays unchanged. Cloud ASR is not implemented.

## LLM: `LlmBackend`

Defined in `src/llm.blood`:

```blood
service LlmBackend {
    fn complete(req: ChatRequest) -> ChatResponse fails { LlmError }
}
```

Prompts, parsing, validation, retries, caching and fallbacks live in provider-independent Blood code:

- `generate`: dialogue-only classifier (`dialogue.blood`), source glossary via `generate_context` (`context.blood`), proofreading via `refine_source_cues` (`refine.blood`).
- `translate`: source context via `generate_subtitle_context` (`context.blood`), target brief via `generate_brief`, chunk translation via `translate_chunk` / `translate_cues_cached` (`translate.blood`, `subtitles.blood`).

### First implementation: `Llm.OpenAiCompat` (`src/llm_openai.blood`)

- `layer Llm.OpenAiCompat(cfg: LlmConfig): LlmBackend needs { http.Client, std.sys.Clock }`.
- Uses Blood `pkg/http` (no `curl`). `chat_endpoint`: `https://api.deepseek.com` → `/chat/completions`; `.../v1` → `.../v1/chat/completions`; already-ending URL is used as-is.
- DeepSeek preset defaults: `base_url=https://api.deepseek.com`, `model=deepseek-chat` (cheapest non-reasoning mode), `api_key_env=DEEPSEEK_API_KEY`, `json_mode=true`.
- Request: POST with `Authorization: Bearer <key>` via `with_bearer` (never logged), JSON body with messages/temperature/max_tokens/stream=false and `response_format:{"type":"json_object"}` when `json_mode`.
- Timeouts: connect 15 s, headers 60 s, idle 60 s, total `timeout_seconds` (180); max response 16 MiB. Retries transport failures, 429 and 5xx up to `max_retries` (delays 1/2/4/8/15 s, capped 60 s, honors `Retry-After` seconds). Other non-2xx fail with the API error message (e.g. 401 text).
- Response parsing (`parse_completion`) is defensive; `finish_reason=length` is surfaced so callers can retry/split/fallback instead of accepting truncation.

### Context, brief, proofreading and translation prompts

- **Generated-dialogue context** (`generate_context`, used by generate for glossary): source dialogue + noisy/UNKNOWN clusters; characters, speaker map, glossary, notes. Single call ≤12k chars; map-reduce for longer: compact section calls (≤3500 output tokens) → concise synthesis (8192 max tokens), deterministic sectioned fallback on synthesis failure.
- **Existing-subtitle context** (`generate_subtitle_context`, used by translate): subtitle-mode prompts, no diarization/speaker assumptions; explicitly knows the text may include SDH, lyrics, signs, labels, markup and must not be filtered. Same single-call / map-reduce / sectioned fallback.
- **Target brief** (`generate_brief`): per-target names/script, voice/register, address/formality decisions, glossary, notes; uses `llm_max_tokens` (8192).
- **Source proofreading** (`refine.blood`): JSON cue array in, `{"refined":[{id,text}]}` out; fixes ASR errors/names/punctuation/grammar using glossary + neighbouring cues; no translation/filtering/merging; exact ID validation; repair retry, split on truncation/invalid, original-text fallback per failed chunk. Valid chunks cached by prompt hash; failed chunks not cached.
- **Translation** (`translate.blood`, `translate-v3`): cues sent as JSON `[{id,text}]`; translates every cue including SDH/lyrics/signs/labels, preserves bracket/note/dash conventions and `<i>` markup; exact ID validation, dash-layout validation (N dash-led source lines → N dash-led target lines, no inline dashes/lone dash), repair retry, split-on-truncation note, cached per prompt hash.

### Switching/adding an LLM

- Another OpenAI-compatible endpoint (cloud or local Ollama/llama.cpp): change `[llm] base_url`, `model`, `api_key_env`, or pass `--llm-url` / `--llm-model`. `ClientFetchConfig` allows cleartext/private IPs for localhost.
- Native non-compatible API: add an `LlmBackend` module/layer, wire it in `dispatch_generate` (and/or `dispatch_translate`), add fake-layer tests.
- Fake layers in tests: `FakeLlm.Stateless` (`provider_tests.blood`), `FakeRefiner.Good/Bad` (`refine_tests.blood`); `tools/mock_llm.py` serves the smoke tests.

## Config (`./subtitleme.toml` or `--config`; CLI overrides; see `config.example.toml`)

```toml
[audio]
provider = "native"
whisper_model = "models/whisper/ggml-large-v3-q5_0.bin"
vad_model = "models/vad/silero_vad.onnx"
segmentation_model = "models/diarization/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
embedding_model = "models/diarization/embedding.onnx"
tag_model = "models/tagging/sherpa-onnx-ced-mini-audio-tagging-2024-04-19/model.onnx"
tag_labels = "models/tagging/sherpa-onnx-ced-mini-audio-tagging-2024-04-19/class_labels_indices.csv"
num_threads = 8
use_gpu = true
num_speakers = 0
initial_prompt = ""

[llm]
base_url = "https://api.deepseek.com"
model = "deepseek-chat"
api_key_env = "DEEPSEEK_API_KEY"
json_mode = true
temperature = 0.2
max_tokens = 8192
timeout_seconds = 180
max_retries = 4
max_chunk_chars = 6500

[subtitle]
max_columns = 0   # 0 = auto: 42 Latin/Cyrillic, 22 CJK
```

Relative model paths resolve against the checkout when launched via `./subtitleme` (`SUBTITLEME_HOME`). Secrets live only in `./.env` or the environment, never in `subtitleme.toml`.
