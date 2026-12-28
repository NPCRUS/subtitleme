# AGENTS.md — SubtitleMe

Instructions for coding agents working in this repository.

## Read first

1. This file and `README.md`.
2. `docs/architecture.md`, `docs/providers.md`, `docs/audio-native.md`, `docs/development.md`, `docs/toy-run.md`.
3. The Blood skill shipped with the local compiler: `.toolchain/blood/toolchains/v0.0.23/share/skill/SKILL.md` (also at https://github.com/anomalyco/blood/blob/dev/skills/blood/SKILL.md). Do not code Blood from memory; check `blood guide`, `blood show`, and existing examples.

## Architecture (do not regress into a combined pipeline)

Four independent commands with **no automatic routing between them**:

- **`generate`** — audio → refined, dialogue-only **original-language SRT**. Owns all audio work: probe/audio selection, VAD, chunked Whisper, audio tagging, best-effort diarization, cue builder, dialogue-only filtering, source glossary, source proofreading. Never translates, never builds a target brief, never muxes.
- **`translate`** — existing subtitles → **target-language SRT**. No VAD/audio/diarization/ASR; no filtering, SDH stripping, song/sign classification, loop guard, or source proofreading. Parses existing cues as-is and translates every cue. Inputs: `.srt`, `.ass/.ssa/.vtt` (ffmpeg format conversion only), or embedded text track in `.mkv` (`--track <index|lang>`; auto if exactly one text track; image tracks error).
  - Translation context **is** built for existing subtitles too (source context → target brief → chunked translation), purely from subtitle text, because that is what makes translation quality good. This is not "processing the source": every cue/timing/annotation is preserved.
  - Existing SDH `[laughs]`/`(sighs)`, lyrics `♪`, signs, speaker labels (`NAME:`), `<i>` tags and dash-led multi-speaker cues must be translated/preserved, not dropped.
  - Dash-led multi-speaker cues: validation requires one dash-led target line per source dash line; `wrap_text` keeps one output line per speaker (may slightly exceed column width, QA flags it). Do not let wrapping merge dash lines or leave a lone dash.
- **`mux`** — delivery only: `<video> <srt> --lang <lang>` → verified MKV copy. No audio, no LLM.
- **`burn`** — delivery only: `<video.mkv> <primary.srt> <secondary.srt> [--langs a,b]` → re-encoded MKV with two subtitle languages hardcoded (primary bottom, secondary above with smaller font). No audio/LLM; accepts `.srt/.ass/.ssa/.vtt`; MKV only; explicit files only. Default style: primary 18/MarginV 8, secondary 14/above (one combined ASS; both styles share bottom anchor so libass collision stacking places secondary tightly above the actual rendered primary height; primary events listed first), Noto Sans CJK SC when CJK/Cyrillic combo else DejaVu Sans; `libx264 veryfast crf 20`, audio copy, temp+verify+atomic rename; no soft subtitle tracks.
- **Caches/artifacts are internal per command** and simplified to two key files for generate (`asr.key`, `refine.key`) and one for translate (`cache.key`). Commands share no work dirs; the SRT is the contract between `generate` and `translate`.

## Key implementation facts / gotchas

- The tool takes Matroska `.mkv` (original request's `.mkf` = `.mkv`).
- **Source refinement (generate)**: default ON. A source glossary/context pass (`generate_context`, map-reduce for long films) feeds chunked proofreading (`src/refine.blood`, 12k chars, max 80 cues). Fixes ASR errors/names/punctuation/grammar; preserves IDs/timings, never translates/merges/splits. Validates exact IDs, one repair retry, splits on truncation/invalid JSON, falls back to original text per failed chunk. Chunk cache keyed by prompt hash; failed chunks not cached. `--no-refine` skips glossary+proofreading; `--refresh-refine` rebuilds glossary/refinement/preview while keeping audio/ASR cache.
- **Confidence-aware repair (generate)**: cue builder attaches low-confidence ASR words (`low_asr`, min subword prob < 0.55; `LOW_ASR_PROB`) to `Cue`; `dialogue.json` caches carry it (old caches without `low_asr` rebuild from cached transcript/analysis, no ASR rerun). After normal proofreading, `focused_target` picks strongly uncertain (<0.40) lowercase words immediately after «давай/давайте» (short colloquial imperative slot); `review_focused_cue` runs three deterministic (temperature 0) focused LLM samples without the ASR-derived glossary, requiring close phonetic similarity, majority-votes `best` (ties prefer a changed repair), and `validate_focused_reply` accepts only a one-word change matching `best` with identical word order/count. Focus cache under `refine/focus/`; prompt version `FOCUS_PROMPT_VERSION` (`focus-v3`, `FOCUS_SAMPLES=3`). Unresolved low-confidence words are QA-logged (first 12) and listed in dry-run report. Keep main `REFINE_PROMPT_VERSION` (`refine-v1`) prompt unchanged unless verified against Pipeline A/full film; adding low_confidence to the main prompt caused full-film regressions.
- **Whisper context reuse**: `native/sm_audio.c` caches one `whisper_context` per process keyed by model path + `use_gpu`, reusing it across ASR windows and dense-split sub-windows (`atexit` frees it). `wparams.no_context = true` clears prior prompt state at the start of every `sm_transcribe` call so windows remain independent (without this, reused context leaks context across windows and changes transcripts). Benchmark: chaotic WAV 24.8s→18.8s standalone; parallel Pipeline A walls ~13.2/29.0s→11.6/21.9s; baselines unchanged.
- **GigaAM v4 ASR engine (default)**: `native/sm_audio.c` has `sm_transcribe_gigaam` using sherpa-onnx offline NeMo CTC (`GigaAM v4 CTC E2E RU/EN int8`, feature_dim 64, greedy; char tokens grouped into word tokens with timestamps/punctuation; recognizer cached per process). Config `asr_engine` (`gigaam` default, `whisper` GPU fallback), `gigaam_model`, `gigaam_tokens`; CLI `--asr-engine`, `--gigaam-model`, `--gigaam-tokens`; model checksum-pinned in `scripts/bootstrap.sh` under `models/gigaam/gigaam-v4-ctc-e2e/`. GigaAM hybrid windows = VAD speech windows + 30s/28s-step gap coverage windows merged at segment/token boundaries (`merge_split_transcripts`), avoiding Silero gaps. Golden benchmark: GigaAM v4 CTC standalone worst-clips 71.7% vs Whisper fallback 64.6%; VAD-only final 88.9%, full-coverage 88.7%, hybrid **90.4% GREEN** (6,048/6,688; 1,690 cues, MISSING 19, WRONG 42, PARTIAL 331, extra cues 282) vs Whisper fresh 87.0%. RNNT v4 standalone clips 68.4% (not used). Default ASR engine is now GigaAM v4; `audio-eval`/Pipeline A still explicitly use Whisper to preserve audio-core baselines; `--asr-engine whisper` remains available.
- **VAD sensitivity fallback + loop guard**: primary Silero VAD stays `0.5/0.35/0.25`; a secondary VAD pass (`0.30/0.20/0.15`) adds only speech segments wholly outside primary speech, recovering missed crowd/shouted/overlapping lines without changing dense-split windows (env overrides `SUBTITLEME_VAD_*`, `SUBTITLEME_VAD_FALLBACK*`; `SUBTITLEME_WHISPER_BEAM`/`BEST_OF` exist for experiments only). Global VAD lowering and beam/f16/prompt/aggressive-dense-split experiments were rejected (see docs/development.md). Loop guard only drops long multi-word repeated lines (`>=12` chars and `>=3` words) so repeated short calls like «Наташа!»/«Горько!» survive. Native JSON writer replaces invalid UTF-8 token fragments with U+FFFD instead of producing unreadable JSON on short low-confidence windows.
- **Whole-film Whisper is forbidden**: feeding a 100-minute WAV to whisper.cpp caused repetition loops and lost 3:50–4:20. `run_generate` uses `transcribe_chunked` over VAD windows (≤27 s, padded, non-overlapping, cached in `asr/`). Chunked tokens must NOT be re-filtered against VAD when building cues (`cue_analysis.speech = []`); edge tokens lost first letters (`Таня` → `аня`) otherwise.
- **Dense-window second pass**: long (>12 s), unpunctuated or low-confidence first-pass windows are flagged and re-transcribed as balanced ≤10 s sub-windows with 1 s overlap (`split_asr_window`), stitched at Whisper-segment level by midpoint core (`merge_split_transcripts`) to avoid token-boundary losses/duplicates. Native `sm_transcribe` emits token `seg`; `AsrToken.seg` is preserved through stitching and cue building splits at segment/turn boundaries; `merge_dangling_cues` only merges within the same segment (no speaker labels/dashes — option A). `asr.key` has algorithm prefix `generate-asr-v3-vad-fallback030` (includes `initial_prompt`); sub-window caches `asr/split_<start>_<end>.json`. `dialogue.json` schema includes `low_asr` and `segment`; old caches without them rebuild from cached transcript/analysis.
- **Pipeline A audio-core suite (Blood, no LLM/Python)**: `src/audio_eval_core.blood` + `src/audio_eval.blood` build `bin/audio-eval` (WAV → analysis → chunked ASR/dense split → cue builder/deterministic prefilter/loop guard → raw SRT, no LLM/network/video). `src/pipeline_a_tests.blood` is part of `blood test`: loads `tests/pipeline-a/cases.json`, extracts missing WAV fixtures from toy media into gitignored `tests/pipeline-a/wav/`, runs `bin/audio-eval` in parallel via `std.sys.run_batch` (`PIPELINE_A_JOBS` default min(4,cases)), checks required/forbidden (`text`/`word`/`any` normalized, no regex)/structure/`separate`/wall/baseline, writes artifacts `.tmp/pipeline-a/<case>/`. `scripts/pipeline-a-tests.sh` is a thin flag→env wrapper around `blood test -k "pipeline-a" --show-output`. LLM-dependent cases (`zhgi-low-confidence`, `credits-song-end`, `opening-credits`) are not part of audio-core suite. `scripts/smoke.sh` still uses the dev-only Python mock server for the synthetic full chain and pins `--asr-engine whisper` for its deterministic 3-cue English flite fixture.
- **Golden benchmark (standalone, not `blood test`)**: `tests/golden/gorko.ru.json` is the HQCLUB reference cleaned to dialogue-only (1,198 cues / 6,688 words; songs/lyrics + on-screen signs removed, obvious reference typos fixed, shouts/chants kept, ends 1:35:17); `src/golden_core.blood` + `src/golden_eval.blood` build `bin/golden-eval`; `scripts/golden.sh [--srt PATH] [--generate [--media PATH] [--work-dir DIR] [--refresh-refine]]` scores the final generated RU SRT (all post-processing) and writes `.tmp/golden/report.txt`. Primary score = % golden dialogue words matched within ±2.5 s after lowercase/`ё→е`/punctuation normalization and 4-char stem matching (inflection tolerant) plus canonical colloquial/name-form aliases (`че`/`чо`→`что`, `чтоли`→`что ли`, `Рома`/`Ромка`→`Ром`, etc.); **≥90.0% = GREEN exit 0, below = RED exit 1**; extras reported separately (not in pass score). Reports all `MISSING`/`WRONG`/`PARTIAL` golden cues with expected/got/missing words + extra candidate cues. `bin/golden-eval` also supports `--from-ms`, `--to-ms`, `--candidate-offset-ms` for fast worst-clip ASR experiments. Never add golden benchmark to `blood test`/pipeline-a. Baseline on current final `.ru.srt`: 86.6% RED (5,796/6,688); fresh Whisper after VAD fallback + loop guard (`.tmp/golden-full/out.ru.srt`, 1,589 cues): 87.0% RED (5,825/6,688; MISSING cues 44→22, extra cues 199); GigaAM hybrid (`.tmp/giga-hybrid/out.ru.srt`, 1,690 cues): 90.4% GREEN (6,048/6,688; MISSING 19, WRONG 42, PARTIAL 331, extra cues 282).
- `generate --dry-run` is **source-language only**: sampled VAD-dense windows → source clips + report.html (raw ASR vs refined, dropped lines, QA, glossary). No full SRT, no translation, no MKV. `vad.json` (VAD-only scan) and `audio.wav` live in the generate work dir; preview caches live in `preview/` and reset via `windows.sig`.
- `classify_voice_only` (generate only) calls the repetition-loop guard (only long multi-word lines: ≥12 chars and ≥3 words, normalized line ≥4× in 3 min or ≥8× total; short vocatives/chants survive), uses 12k-char batches, splits on truncation/invalid, keeps a single unclassifiable cue. `sanitize_analysis` collapses pathological diarization (`n_spk > 40` or `n_turns >= 20 && n_spk*4 > n_turns`) to UNKNOWN; small clips (e.g. 2 speakers/3 turns) are kept.
- **Context generation**: generated-dialogue prompts for generate's source glossary; `generate_subtitle_context` (subtitle-mode prompts, no diarization assumption) for translate. Both single-call for ≤12k chars, map-reduce section (≤3500 tokens) → synthesis (8192) for longer, with deterministic sectioned-JSON fallback if synthesis truncates/fails. Existing-subtitle context includes characters, glossary, notes; no speaker_map required.
- **Translation prompts** (`translate-v3`) take cues as JSON `[{id,text}]` (safe for SDH/lyrics/newlines), preserve all cues/annotations, and must not claim the source was filtered. Dash validation lives in `validate_translation_items`; `wrap_text` handles dash-led cues separately.
- **Diarization quality** remains best-effort; full toy film produced 623 clusters and is collapsed to UNKNOWN. Do not build translation features on reliable speakers. Diarization is not used by `translate`.
- **Service isolation**: `dispatch_translate` provides only HTTP + LLM (+ Host Fs/Process/Stdio). It must never provide/need `AudioIntel`, `NativeAudio`, or `Arena`; `dispatch_generate` provides NativeAudio/Arena/ClientFetch/Llm/AudioIntel.Native; `mux` and `burn` provide no LLM (burn also no AudioIntel). Adding AudioIntel to translate or target translation to generate breaks the separation.
- **Deep Seek/auth config**: `Llm.OpenAiCompat` on Blood `pkg/http`, DeepSeek preset `https://api.deepseek.com`, `deepseek-chat`, key env `DEEPSEEK_API_KEY`. Use lowest-cost chat mode; do not switch to `deepseek-reasoner` unasked.

## Environment and toolchain (stay inside the repo)

- Blood 0.0.23 at `.toolchain/blood`; never install deliverables to `~/.local/bin`/`~/.local/share`.
- Blood caches must be outside the checkout:
  - `BLOOD_DB=/tmp/opencode/subtitleme-blood-db`
  - `BLOOD_PKG_CACHE=/tmp/opencode/subtitleme-pkg-cache`
- Use the local compiler:
  ```sh
  export PATH="$PWD/.toolchain/blood/bin:$PATH"
  export BLOOD_DB=/tmp/opencode/subtitleme-blood-db
  export BLOOD_PKG_CACHE=/tmp/opencode/subtitleme-pkg-cache
  export BLOOD_CC="$PWD/scripts/blood-cc.sh"
  unset LD_LIBRARY_PATH
  ```
- Host packages installed: `clang` 22, `lld`, `cmake`, `ninja`, `gcc-c++`, Vulkan headers/loader/glslc, `mkvtoolnix` 104, `ffmpeg` 8.1. No sudo needed for routine work.
- Launcher: `./subtitleme` sets `SUBTITLEME_HOME`, prepends `vendor/audio/shared/lib` to `LD_LIBRARY_PATH`, loads `./.env` only when `DEEPSEEK_API_KEY` is unset, and execs `bin/subtitleme`.
- Models/libs are pinned and checksum-verified by `scripts/bootstrap.sh`; binary output is `bin/subtitleme` (gitignored). `scripts/smoke.sh` uses `tools/mock_llm.py` (dev-only Python mock) on port 8877; no real key needed.

## Build, test, finish gates

```sh
blood check
BLOOD_NO_VERDICT_CACHE=1 blood test     # 50 tests incl. pipeline-a audio suite (all native)
blood lint                              # 0 findings (blood-lint.json allows noisy style rules)
blood build subtitleme.main -o ./bin/subtitleme
scripts/smoke.sh                                  # synthetic full chain (generate/translate/mux/burn), mock LLM
blood build subtitleme.audio_eval.main -o ./bin/audio-eval
scripts/pipeline-a-tests.sh                       # WAV audio-core regression, parallel, no LLM/Python
blood build subtitleme.golden_eval.main -o ./bin/golden-eval
scripts/golden.sh                                 # golden benchmark (standalone; >=90% green, else red + missing report)
```

- Burn calibration/test: `scripts/burn-calibration.sh <video> <primary> <secondary> [seconds ...]` renders PNG stills with the same default style; smoke burns a black synthetic clip and checks both text bands + no soft subtitles. Do not encode the full toy film without the user's final style sign-off.
- Pipeline A audio-core set lives in `tests/pipeline-a/` (`cases.json` schema v2, `baseline.json`, README). WAV fixtures live in gitignored `tests/pipeline-a/wav/` (extracted once on demand; `--refresh-wavs` forces re-extraction) and are the test inputs; source MKV is needed only to prepare missing WAVs. `scripts/pipeline-a-tests.sh` flags: `--case`, `--jobs`, `--update-baseline` (refused if any case fails), `--strict-known`, `--refresh-wavs`, `--require-media`. Known issues (`known_issue`) report `KNOWN` and are non-fatal until fixed.

- Tests live in sibling `*_tests.blood` files. Use fake `LlmBackend` layers (`FakeLlm.Stateless`, `FakeRefiner.Good/Bad`) and `MemFs`/Mock server; no live API in unit tests.
- `BLOOD_CC=scripts/blood-cc.sh` adds `-Wl,-rpath,$ROOT/vendor/audio/shared/lib` on link steps so Blood test binaries spawned from `/tmp` (without `LD_LIBRARY_PATH`) load shared sherpa/ONNX Runtime libs. Always use it for `blood test`/`blood build`.
- `blood lint` must exit 0; do not add new lint overrides without reason.

## Secrets

- DeepSeek key lives only in `./.env` (mode 0600, gitignored). It was supplied by the owner. Never print it, copy it into docs/tests/config, or pass it on CLI args.
- For live checks, prefer small synthetic MKVs first; toy full generation is long (~25 min cold: ~9 min analysis + ~13 min chunked ASR + glossary/refinement). Mock-LLM smoke tests are free and cover mechanics.
- Toy separated-command run completed Dec 27 with real DeepSeek, refreshed after confidence-aware fix (cached ASR): `Gor`ko_2013_BDRip_by_Dalemake.ru.srt` (1543 cues; `00:59:09` is `Ну, ребята, давай, жги!`; 20 refinement chunks/0 fallbacks), `Gor`ko_2013_BDRip_by_Dalemake.ru.en.srt` (1543 cues, 0 missing; `00:59:09` `Come on, guys, let's go, light it up!`), `Gor`ko_2013_BDRip_by_Dalemake.en.mkv` (verified; source untouched; English default + Russian non-default tracks). Generate cache `.tmp/toy-new/work/`; translate cache `.subtitleme/translate/Gor...ru-en/`. Old combined-pipeline `.en.*` artifacts were removed.
- Live DeepSeek was verified under the new commands on synthetic path: `generate` (glossary + proofreading) → `translate` (EN→RU) and embedded-track EN→ZH (SDH/italics preserved; dash-led layout enforced by validation + wrapping).

## Style

- Blood conventions: `pub`/`priv`, `let` immutable bindings (no `let mut`), services for effects, explicit `fails`, `?`/`??`, one statement per line, no trailing semicolons. Locals are mutable unless borrowed; uninitialized `let x: T;` is not allowed — use if-expressions/helpers.
- Do not put literal `\"` incorrectly in generated Blood strings (escaped double quotes inside double-quoted strings); avoid backslash-quote-heavy logs by using plain paths.
- Keep prompts versioned (`CONTEXT_PROMPT_VERSION`, `SUBTITLE_CONTEXT_PROMPT_VERSION`, `BRIEF_PROMPT_VERSION`, `TRANSLATE_PROMPT_VERSION`, `REFINE_PROMPT_VERSION`); cache keys include prompt content/version.
- Never log API keys or full request headers.
