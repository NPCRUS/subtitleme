# SubtitleMe

Personal CLI tools written in **Blood** for subtitles, split into **independent commands** with no hidden chaining:

| Command | Input | Output | Does |
|---|---|---|---|
| `generate` | video with audio | **refined original-language dialogue-only `.srt`** | Audio → best source subtitles: VAD-windowed Whisper, dialogue-only filtering, source glossary + LLM proofreading. No translation, no muxing. |
| `translate` | existing subtitles (`.srt`, `.ass/.ssa/.vtt`, or embedded text track in `.mkv`) | **translated `.srt`** | Translates every existing cue as-is. No audio analysis, no filtering, no SDH stripping, no proofreading. Builds source context + target brief purely from subtitle text to translate as well as possible. No muxing. |
| `mux` | video + subtitle `.srt` + language | verified MKV copy | Delivery only: adds the SRT as a track, preserves streams/chapters/attachments, verifies, atomic publish. No audio/LLM. |
| `burn` | video + two subtitle files | re-encoded MKV with burned subtitles | Delivery only: burns primary subtitles at the bottom and secondary subtitles above them (smaller fonts), H.264 video + copied audio, atomic publish. No audio/LLM. |
| `clean` | working file or current folder | removes intermediate caches/staging only | Maintenance: deletes `.subtitleme` work caches/temp staging beside the working file; keeps inputs/final outputs and everything inside the repo. |

The generated `.srt` is an ordinary subtitle file: feed it to `translate`, edit it first, or use it elsewhere. If subtitles already exist (sidecar or embedded), skip `generate` entirely.

## Quick start

Fresh clone setup (host packages, bootstrap, API key, global `subtitleme` command, clean/artifacts) is in **[docs/setup.md](docs/setup.md)**. Everything is assembled inside this repository. `./subtitleme` is a launcher that sets the local library path and loads `./.env` (gitignored, mode 0600) when `DEEPSEEK_API_KEY` is not already exported.

```sh
# Step A: audio -> refined original-language SRT (dialogue only)
./subtitleme generate 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' --from ru
# -> Gor`ko_2013_BDRip_by_Dalemake.ru.srt

# Step A preview: sampled source-language windows -> burned-in clips + report only
./subtitleme generate 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' --from ru --dry-run
# -> .tmp/.../preview/report.html + sample-*.mp4; no full SRT, no MKV

# Step B: existing subtitles -> translated SRT
./subtitleme translate 'Gor`ko_2013_BDRip_by_Dalemake.ru.srt' --to en
# -> Gor`ko_2013_BDRip_by_Dalemake.ru.en.srt

# Or translate an embedded text track directly (no audio work)
./subtitleme translate film.mkv --to zh-Hans --track 2
# -> film.zh-Hans.srt

# Delivery: put an SRT into an MKV copy
./subtitleme mux 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' 'Gor`ko_2013_BDRip_by_Dalemake.ru.en.srt' --lang en
# -> Gor`ko_2013_BDRip_by_Dalemake.en.mkv (source untouched)

# Delivery: burn two subtitle languages into a re-encoded MKV (primary bottom, secondary above)
./subtitleme burn 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' 'Gor`ko_2013_BDRip_by_Dalemake.ru.srt' 'Gor`ko_2013_BDRip_by_Dalemake.ru.zh-Hans.srt' --langs ru,zh-Hans
# -> Gor`ko_2013_BDRip_by_Dalemake.ru.zh-Hans.burn.mkv

./subtitleme doctor
./subtitleme --help
```

Old combined invocation (`subtitleme film.mkv --to en` guessing audio vs subtitles) is gone.

## `generate` — audio → best original-language SRT

- Audio selection: default audio stream (or `--audio <index|lang>`); 16 kHz mono WAV extraction.
- Full audio analysis: VAD, chunked ASR over non-overlapping VAD windows (≤27 s, cached per window; avoids whole-film Whisper repetition loops), audio tagging, best-effort diarization for cue boundaries.
- Dense-window second pass: long unpunctuated/low-confidence windows are re-transcribed as balanced ~8–10 s overlapping sub-windows and stitched by Whisper segment ownership; this restores words in rapid chaotic exchanges (e.g. the toy film around 1:30–2:30).
- Cue builder: splits at Whisper segment/turn boundaries, sentence/pause/width limits; no mid-word splits; dangling-clause merge only within the same segment; timing clamp. No speaker labels/dashes are added.
- Dialogue-only filtering: repetition-loop guard, SDH/sign heuristics, audio-tag song candidates, LLM classifier with split-on-truncation and safe fallback; dropped cues are recorded with reasons.
- **ASR engine**: `--asr-engine gigaam` (default: GigaAM v4 CTC E2E RU/EN int8 ONNX via sherpa-onnx CPU; very fast; VAD windows + gap-coverage hybrid windows) or `--asr-engine whisper` (whisper.cpp large-v3 q5 GPU fallback). Models auto-downloaded by `scripts/bootstrap.sh`.
- **Source glossary pass**: reuses the context generator on filtered dialogue to get names/terms/characters (map-reduce for long films).
- **Source-language proofreading** (new, default ON): chunked LLM pass using the glossary + neighbouring cues; fixes ASR mishearings/homophones/proper names/punctuation/grammar, keeps meaning/register/voice and dash-led structure, never translates/filters/changes IDs or timings. Validation + repair retry + split + original-text fallback per failed chunk. `--no-refine` skips glossary+proofreading; `--refresh-refine` rebuilds them while keeping audio/ASR cache.
- **Confidence-aware repair + QA**: Whisper token probabilities are carried onto cues. After normal proofreading, a focused single-cue review (3 deterministic temperature-0 samples, majority vote) re-checks strongly low-confidence words in the colloquial slot after «давай/давайте» (where short imperatives are easily misheard, e.g. `беги`/`скинь` → `жги`), using close phonetic matching and a strict one-word-change validator. Unchanged low-confidence words are logged as QA warnings and listed in `--dry-run` report for spot-checking before translation.
- Output: `<video-stem>.<source-lang>.srt` beside the video (or `-o`); default language from `--from` or Whisper auto-detect.
- `--dry-run`: VAD-dense sampled windows → source-language filtered + refined cues → burned-in 720p MP4 clips + `report.html` (raw ASR vs refined, dropped lines, QA flags, source glossary). No full SRT, no translation, no MKV.

Cache (simplified; `<video-dir>/.subtitleme/generate/<stem>/`):

```text
audio.wav  analysis.json  transcript.json  asr/      # raw ASR stage
dialogue.json  glossary.json  refined.json  refine/  # refinement stage
asr.key  refine.key                                  # cache invalidation keys
preview/                                             # only for --dry-run (clips, report, sample caches)
vad.json                                             # VAD-only scan used by --dry-run
```

- `asr.key` covers input, duration, audio stream, language hint, audio models and LLM model/temperature; a mismatch wipes the generate cache and rebuilds.
- `refine.key` covers prompt version, language, model, temperature, `--no-refine` and filtered dialogue; a mismatch rebuilds only glossary/refinement/preview, keeping audio/ASR/dialogue.
- No per-stage sidecar hashes; two key files.

## `translate` — existing subtitles → target SRT

**Yes: translation context is built for existing subtitles too** — that is how it translates as well as possible. Translation never touches audio or rewrites the source.

- Input:
  - `.srt` parsed **as-is**: every cue's timing, order, text and annotations (`[laughs]`, `♪ lyrics ♪`, `<i>`, `NAME:` speaker labels, dash-led multi-speaker lines) is preserved as input to translation. No VAD, no SDH stripping, no song/sign/hallucination classification, no loop guard, no proofreading.
  - `.ass`/`.ssa`/`.vtt` converted to SRT with `ffmpeg` (format conversion only), then parsed as-is.
  - `.mkv` embedded **text** subtitle track: auto-selected if exactly one text track, otherwise `--track <index|lang>`; image tracks error clearly. No ASR fallback; if there is no text track, run `generate` first.
- Translation quality pipeline (text-only):
  1. **Source context** from the full subtitle text: premise, characters, importance, tone/register, relationships, address forms, glossary, notes; map-reduce for long files with sectioned fallback. Uses a subtitle-mode prompt that knows the file may contain SDH/lyrics/signs/formatting.
  2. **Target brief** per target language: names/script, glossary, formality/pronoun/address decisions, tone.
  3. **Chunked translation** of every cue with exact ID validation, one schema-repair retry, split-on-truncation, cached per prompt hash. Prompt requires translating SDH/lyrics/signs/labels too, preserving bracket/note/dash conventions and character voice. Dash-led multi-speaker cues are validated to stay one dash line per speaker; the SRT renderer keeps one line per speaker (overlong lines are QA-flagged, never truncated).
- Output default naming:
  - `movie.ru.srt` → `movie.ru.en.srt`
  - `movie.srt` → `movie.en.srt`
  - `movie.mkv` → `movie.en.srt` beside the video
  - `-o <path>` overrides.
- Options: `--from` optional source hint (LLM infers from text), `--to` required, `--track`, `--context <json>` override, `--refresh-context`, `--llm-url`, `--llm-model`.
- Command isolation: the `translate` dispatch provides **only** LLM + HTTP + filesystem/process services — no `AudioIntel`, no native audio, no model files needed.
- No `--dry-run`/video preview here: translation is fast and cheap; inspect the SRT directly (then optional `mux`).

Cache (simplified; `<input-dir>/.subtitleme/translate/<input-stem>-<to>/`):

```text
cache.key        # content/model/prompt/context key; mismatch wipes and rebuilds this folder
source.srt       # exact SRT snapshot used as input
context.json  brief.json
chunks/<hash>.json
final.json
```

One key file per target; changing target only affects that target folder; `--refresh-context` forces a rebuild.

## `mux` — delivery only

```sh
./subtitleme mux <video.mkv> <subtitle.srt> --lang <lang> [-o out.mkv | --in-place]
              [--overwrite] [--default-track] [--track-title <text>]
```

- Validates the SRT, adds one track with language/title, preserves source streams/chapters/attachments, verifies stream inventory + extracted subtitle text round-trip, publishes atomically.
- Default output `<video-stem>.<lang>.mkv` beside the video; `--in-place` replaces only after verification; `--overwrite` allows replacing an existing output.

## `burn` — two subtitle languages burned into the video

```sh
./subtitleme burn <video.mkv> <primary.srt> <secondary.srt> \
  [--langs <primary>,<secondary>] [-o out.mkv] [--overwrite] \
  [--primary-size 18] [--secondary-size 14] [--bottom-margin 8]
```

- **Primary** subtitles are rendered at the bottom; **secondary** subtitles are stacked above them with smaller fonts using one combined ASS script. libass collision stacking adapts the gap to the actual rendered primary height (compact for one-line cues, higher for two-line cues). Output has **no soft subtitle tracks**.
- Accepts `.srt`, `.ass`/`.ssa`, `.vtt` inputs (non-SRT converted to staged SRT via ffmpeg first).
- Re-encodes video with `libx264` (`veryfast`, CRF 20) and copies audio streams; MKV only. Writes a temp file, verifies streams/duration/H.264/absence of soft subtitles, then atomically publishes; source video is untouched.
- Font auto-selects `Noto Sans CJK SC` when either language/subtitle contains CJK (also covers Cyrillic/Latin), else `DejaVu Sans`.
- Default output `<video-stem>.<primary>.<secondary>.burn.mkv` when `--langs` is given, else `<video-stem>.burn.mkv`.
- Layout calibration: `scripts/burn-calibration.sh <video> <primary.srt> <secondary.srt> [seconds ...]` renders stills from the combined ASS with the same style defaults without encoding the full film.

## Backend and providers

| Seam | First implementation | Alternatives |
|---|---|---|
| `AudioIntel` (used **only** by `generate`) | `AudioIntel.Native`: in-process FFI to whisper.cpp (Vulkan) + sherpa-onnx (CPU VAD/diarization/tagging) | Add a module implementing `AudioIntel`, select via `[audio] provider = "..."` |
| `LlmBackend` (used by `generate` for glossary/proofreading/filter and by `translate` for context/brief/translation) | `Llm.OpenAiCompat` over Blood `pkg/http`; DeepSeek preset (`https://api.deepseek.com`, `deepseek-chat`, `DEEPSEEK_API_KEY`) | Change `base_url`/`model` (includes local Ollama/llama.cpp), or implement another `LlmBackend` |

- No Python at runtime. `tools/mock_llm.py` is development-only for smoke tests.
- The DeepSeek key lives only in the gitignored `./.env` or the environment; never commit/echo it. `deepseek-chat` is the cheapest non-reasoning DeepSeek mode and the default.

Details: [docs/architecture.md](docs/architecture.md), [docs/providers.md](docs/providers.md), [docs/audio-native.md](docs/audio-native.md), [docs/development.md](docs/development.md), [docs/toy-run.md](docs/toy-run.md).

## Repository layout

```
subtitleme                       launcher (local libs + .env + bin/subtitleme)
bin/subtitleme                   compiled Blood binary (gitignored, built by bootstrap.sh)
package.blood  package.lock      Blood package (dep http, FFI link for native audio)
src/
  config.blood                   command parser/help/cache paths
  generate.blood                 Step A: audio -> glossary -> refined source SRT
  refine.blood                   source-language proofreading (prompts/validation/cache/fallback)
  dryrun.blood                   generate --dry-run source-language preview + report
  subtitles.blood                Step B: existing-subtitle input + translate command + chunk cache
  context.blood                  generated-dialogue + existing-subtitles context/brief prompts
  translate.blood                translation prompts/parsing/validation (SDH/lyrics/dash aware)
  dialogue.blood                 ASR cue building + dialogue-only filtering (generate only)
  media.blood  mux.blood  burn.blood  probe/extract + mux/verify + burn-in
  audio*.blood  llm*.blood       AudioIntel / LlmBackend services + providers
  audio_eval*.blood  pipeline_a_tests.blood  test-only WAV audio-core helper + Pipeline A Blood suite
  srt.blood  util.blood  *_tests.blood
native/sm_audio.{h,c}            C shim for whisper.cpp + sherpa-onnx
scripts/bootstrap.sh  scripts/smoke.sh  scripts/blood-cc.sh  scripts/burn-calibration.sh
tools/mock_llm.py                dev-only mock OpenAI server for smoke tests
config.example.toml  blood-lint.json  README.md  AGENTS.md  docs/
```

## Tests

```sh
export PATH="$PWD/.toolchain/blood/bin:$PATH"
export BLOOD_DB=/tmp/opencode/subtitleme-blood-db
export BLOOD_PKG_CACHE=/tmp/opencode/subtitleme-pkg-cache
export BLOOD_CC="$PWD/scripts/blood-cc.sh"      # adds local rpath on link steps
unset LD_LIBRARY_PATH
blood check
BLOOD_NO_VERDICT_CACHE=1 blood test             # all native tests incl. pipeline-a audio suite
blood lint                                      # 0 findings
blood build subtitleme.main -o ./bin/subtitleme
scripts/smoke.sh                                # synthetic chain: generate -> translate -> mux -> burn + embedded + preview + cache
scripts/pipeline-a-tests.sh                    # audio-core WAV -> VAD/ASR/cues regression, parallel, no LLM/Python runner
scripts/golden.sh                              # golden benchmark: final RU SRT vs HQCLUB dialogue reference (>=90% green)
```

**Pipeline A audio-core regression tests** (`tests/pipeline-a/`, `scripts/pipeline-a-tests.sh`, `src/pipeline_a_tests.blood`): pre-extracted 16 kHz WAV fixtures (cached in gitignored `tests/pipeline-a/wav/`, generated once from the toy MKV on demand) go through the real Blood audio core via `bin/audio-eval` (VAD/diarization/tags → chunked Whisper + dense split → cue builder/deterministic prefilter) with **no LLM/classifier/glossary/proofreading/translation**. Runs **in parallel by default** (`PIPELINE_A_JOBS`, default min(4, cases)) through `std.sys.run_batch` as part of `blood test` (`-k "pipeline-a"`). `cases.json` defines required/forbidden phrases, timing windows, structural QA and wall budgets; `baseline.json` records metrics so regressions fail. `missing-dialogue-0350` guards 3:50–4:20 and `Таня` truncation; `chaotic-overlap-0130` guards 1:30–2:30 dense splitting/turns. See `tests/pipeline-a/README.md`.

**Golden benchmark** (`tests/golden/`, `scripts/golden.sh`, `src/golden_core.blood` + `src/golden_eval.blood`): standalone (not a `blood test` test) scorer for the **final generated dialogue-only SRT with all post-processing** against `tests/golden/gorko.ru.json` — HQCLUB dialogue reference with songs/lyrics/on-screen text removed, obvious reference typos fixed, canonical colloquial/name-form aliases (1,198 cues / 6,688 dialogue words; shouts/chants kept; credits/blooper speech reported as extra). Primary score = % golden dialogue words matched within ±2.5 s after lowercase/`ё→е`/punctuation normalization, 4-char stem matching (inflection tolerant) and canonical aliases (`че`/`чо`→`что`, `чтоли`→`что ли`, `Рома`/`Ромка`→`Ром`, etc.). **≥90.0% = GREEN (exit 0), below = RED (exit 1)**. Reports every `MISSING`/`WRONG`/`PARTIAL` golden cue with expected/got/missing words and extra candidate cues (full `.tmp/golden/report.txt`, console first 40 extras). Default scores `Gor`ko_2013_BDRip_by_Dalemake.ru.srt`; `--srt PATH` scores any final SRT; `--generate` runs full `generate` first (`--media`, `--work-dir`, `--refresh-refine` optional). Current final `.ru.srt` (default GigaAM v4 hybrid, 1,690 cues): **90.4% GREEN** (6,048/6,688; MISSING 19, extra cues 282); historical Whisper runs were 86.6% / 87.0% RED. See `tests/golden/README.md`.

`BLOOD_CC=scripts/blood-cc.sh` wraps `clang` and appends `-Wl,-rpath,$ROOT/vendor/audio/shared/lib` on link steps so Blood's test binaries (spawned from `/tmp` without `LD_LIBRARY_PATH`) can load the local shared sherpa/ONNX Runtime libs. The `./subtitleme` launcher sets `LD_LIBRARY_PATH` for normal runs.

## Toy film

`golden/Gor`ko_2013_BDRip_by_Dalemake.mkv`: ~100 min, MPEG-4 video + AC3 5.1 audio, no subtitles, originally Russian. The golden reference `golden/Gorko. (2013) BDRip от HQCLUB.srt` is kept alongside it locally (both gitignored).

- `generate --from ru` (default GigaAM v4): **`Gor`ko_2013_BDRip_by_Dalemake.ru.srt`** — 1,690 dialogue cues; golden benchmark 90.4% GREEN.
- `mux`: **`Gor`ko_2013_BDRip_by_Dalemake.ru.mkv`** — source copy with `SubtitleMe Russian` soft subtitle track (default); source untouched.
- Old Whisper-era translations/burned MKVs and local caches were cleaned up; regenerate with `translate`/`burn` as needed.

Details and earlier findings (including the 3:50–4:20 whole-film Whisper-loop fix): [docs/toy-run.md](docs/toy-run.md), [docs/development.md](docs/development.md).
