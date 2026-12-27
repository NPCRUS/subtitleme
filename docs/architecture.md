# Architecture

Four independent commands, no automatic chaining. Each command has its own inputs, outputs and internal behavior; the subtitle `.srt` is the contract between `generate`, `translate`, `mux` and `burn`.

```text
A. generate   video.mkv (audio) ──► refined, dialogue-only ORIGINAL-LANGUAGE SRT
B. translate  existing subtitles ──► TARGET-LANGUAGE SRT (as-is cues, context-driven translation)
C. mux        video.mkv + SRT    ──► verified MKV copy with the subtitle track added
D. burn       video.mkv + 2 SRTs ──► re-encoded MKV with both subtitles burned in
```

## `generate` — audio → original-language SRT

```text
probe + select audio
  → 16 kHz mono WAV
  → full analysis: VAD + diarization + audio tags
  → chunked ASR over VAD windows (≤27 s, non-overlapping, cached per window)
  → second-pass dense-window split (long/dense/noisy windows re-decoded as ~8–10 s overlapping sub-windows, stitched by segment core)
  → cue builder (segment/turn boundaries, no mid-word split, same-segment dangling-clause merge, timing clamp)
  → dialogue-only filter (loop guard + heuristics + LLM classifier; dropped reasons kept)
  → source glossary/context pass (names/terms/characters; map-reduce for long films)
  → source-language proofreading (chunked LLM; fixes ASR errors, names, punctuation, grammar)
  → focused low-confidence review (short colloquial slots after «давай/давайте»)
  → QA (unresolved low-confidence words) + <video-stem>.<source-lang>.srt
```

- `generate` never builds a target brief, never translates, never muxes.
- Chunked ASR is essential: whole-film Whisper looped on non-speech and lost real dialogue. VAD windows keep context small; tokens from chunked transcripts are not re-filtered against VAD (edge letters were lost otherwise).
- **Dense-window second pass:** a long (>12 s) first-pass window with many low-confidence words, no sentence punctuation or very dense words/sec is re-transcribed as balanced ~8–10 s sub-windows with 1 s overlap. Whisper segments are assigned to the sub-window whose midpoint core owns the segment midpoint, then tokens/segments are renumbered so phrases stay whole without overlap duplicates. First-pass chunks remain cached; sub-window transcripts cache under `asr/split_<start>_<end>.json`. `asr.key` includes the algorithm version.
- **Cue boundaries:** Whisper token `seg` indexes are preserved through stitching; `build_cues_from_transcript` splits at segment boundaries as well as sentence punctuation, pauses, speaker changes and width limits. `merge_dangling_cues` never merges across different segments or turns, so rapid chaotic exchanges become separate cues without speaker labels/dashes.
- Source proofreading preserves cue IDs/timings and never translates, filters, merges or splits cues. Invalid/truncated replies are retried/split; a failed single cue keeps its original text (fallback). Chunks are cached by prompt hash.
- ASR token probabilities are carried onto cues as `low_asr` words (min subword prob < 0.55). After normal proofreading, a focused single-cue review runs three deterministic (temperature 0) LLM samples for strongly uncertain lowercase words immediately after «давай/давайте» (a short colloquial imperative/exclamatory slot that plain proofreading tends to rationalize). It deliberately omits the ASR-derived glossary, asks the model to recall common colloquial expressions first, requires close phonetic similarity, majority-votes `best` across samples (ties prefer a changed repair), and a strict validator accepts only a one-word change with identical word order/count. Its results are cached under `refine/focus/`.
- Remaining unchanged low-confidence words are reported as QA warnings (first 12 in CLI logs; full list in `--dry-run` report) for human spot-checking before translation.
- `--no-refine` skips glossary + proofreading. `--refresh-refine` rebuilds glossary/refinement/preview while keeping audio/ASR/dialogue caches.
- `--dry-run` runs the same acquisition/filter/glossary/proofreading logic on VAD-dense sampled windows and emits source-language burned-in clips + `report.html`. It writes no full SRT and no MKV.

### Generate cache (`<video-dir>/.subtitleme/generate/<stem>/`)

```text
audio.wav  analysis.json  transcript.json  asr/   # raw ASR stage (asr.key)
dialogue.json                                     # filtered cues with dropped reasons
glossary.json  refined.json  refine/  refine/focus/ # refinement stage (refine.key)
preview/                                          # dry-run only (windows.sig, raw/final, clips, report)
vad.json                                          # dry-run VAD scan
```

- `asr.key` = hash(input, duration, audio stream, language hint, audio models, LLM model/temperature). Mismatch resets the generate cache.
- `refine.key` = hash(refine prompt version, detected language, LLM model/temperature, `--no-refine`, dialogue JSON). Mismatch resets only glossary/refined/refine/preview.
- `dialogue.json` carries each cue's low-confidence ASR words and Whisper segment index; an older dialogue cache without `low_asr`/`segment` is rebuilt from the cached transcript/analysis (classifier rerun, no ASR rerun).
- Preview resets its own `preview/` when windows/settings change; `vad.json` and `audio.wav` stay.

## `translate` — existing subtitles → target SRT

```text
input .srt / .ass|.ssa|.vtt / .mkv text track
  → source SRT snapshot parsed as-is (every cue, timing, order, annotation preserved)
  → source context from subtitle text (characters, glossary, notes; map-reduce for long files)
  → target brief (names, tone, register/formality/pronoun/address decisions, glossary)
  → chunked translation of every cue (JSON [{id,text}] input; annotations/lyrics/SDH/dashes preserved)
  → validation (exact IDs, non-empty, dash-line layout) + repair retry / split / cache
  → <input-stem>.<to>.srt
```

- No `AudioIntel` (the translate dispatch provides only HTTP + LLM + filesystem/process services).
- No filtering, SDH stripping, song/sign classification, loop guard, proofreading, timing fixes, or speaker attribution.
- Existing annotations are translated and preserved:`[laughs]`, `(sighs)`, `♪ lyrics ♪`, signs, `<i>...</i>`, `NAME:` labels, dash-led multi-speaker cues.
- Source context/brief are built from subtitle text only; speaker clusters do not exist here. The subtitle-mode prompts explicitly allow SDH/lyrics/signs.
- If the input is MKV, only an embedded **text** subtitle track is extracted (ffmpeg format conversion to SRT); auto-picked if exactly one text track, otherwise `--track <index|lang>`. Image tracks error; there is no ASR fallback.
- Dash-led validation: N source lines starting with `-` require N target lines each starting with `-`; wrapping keeps one line per speaker (QA flags overlength).

### Translate cache (`<input-dir>/.subtitleme/translate/<input-stem>-<to>/`)

```text
cache.key        # hash(input SRT text, source hint, target, LLM model/temperature/limits, context override, prompt versions)
source.srt       # exact parsed input snapshot
context.json  brief.json
chunks/<hash>.json
final.json
```

- One key per target folder. Key mismatch (or `--refresh-context`) wipes that folder and rebuilds context/brief/translation.
- `--context FILE` overrides source context; its content is part of the key.
- No audio artifacts and no shared state with `generate`.

## `mux` — delivery only

- Validates SRT, probes video, writes to a temp MKV beside the destination with `mkvmerge`, verifies stream count / new track language+codec / extracted subtitle text round-trip, then renames atomically.
- Default output `<video-stem>.<lang>.mkv`; `--in-place` replaces the source only after verification; `--overwrite` allows replacing an existing output; `--default-track`, `--track-title`.
- No audio analysis, no LLM, no translation.

## `burn` — two subtitle languages hardcoded

```text
video.mkv + primary.srt + secondary.srt
  → validate inputs / convert .ass/.ssa/.vtt to staged SRT (ffmpeg)
  → generate one combined ASS (Primary bottom, Secondary above) and render via libass `ass` filter
  → libx264 re-encode + audio stream copy (MKV)
  → verify H.264, stream inventory, duration, no soft subtitle tracks
  → atomic publish (temp file → rename)
```

- No `AudioIntel`, no `LlmBackend`, no network; only ffmpeg/ffprobe + filesystem. Same service isolation as `mux`.
- Defaults: primary font 18 at bottom (`MarginV=8`), secondary font 14 above with the same bottom anchor, white text with black outline, auto font `Noto Sans CJK SC` if either language/subtitles contains CJK else `DejaVu Sans`. SRTs are converted into one combined ASS script (PlayResY=288, aspect-correct PlayResX, Primary events before Secondary); libass collision stacking places Secondary tightly above the actual rendered Primary block (tight one-line gap, automatically higher for wrapped/two-line lines). Overridable via `--primary-size`, `--secondary-size`, `--bottom-margin`; explicit files only (no embedded track selection); MKV only.
- Supports `.srt`, `.ass`/`.ssa`, `.vtt` inputs; output has original video re-encoded and all source audio streams copied, no soft sub/data streams, chapters/metadata preserved where ffmpeg supports.
- Calibration helper `scripts/burn-calibration.sh` renders stills with the same default style for visual review.

## Services and providers

- `AudioIntel` (VAD/ASR/diarization/tagging): only `generate`. First layer `AudioIntel.Native` via Blood FFI → `native/sm_audio.c` → whisper.cpp Vulkan + sherpa-onnx CPU.
- `LlmBackend` (chat completions): `generate` (classifier, glossary/context, proofreading) and `translate` (context, brief, chunk translation). First layer `Llm.OpenAiCompat` over Blood `pkg/http`, DeepSeek preset (`https://api.deepseek.com`, `deepseek-chat`, `DEEPSEEK_API_KEY`). Changing base URL/model reaches other OpenAI-compatible endpoints including local models.
- `mux` uses no provider layers.
- Details: [providers.md](providers.md), [audio-native.md](audio-native.md).

## Shared code

| Module | Role |
|---|---|
| `srt.blood` | SRT render/wrap/timing helpers (generate writes; translate renders) |
| `subtitles.blood` | `parse_srt_asis`, MKV text-track selection/extraction, `run_translate`, translation chunk cache |
| `generate.blood` | audio/ASR helpers, source glossary+refinement orchestration, `run_generate` |
| `dryrun.blood` | `generate --dry-run` source preview + report |
| `refine.blood` | proofreading prompts, parsing/validation, split/fallback, focused low-confidence review, chunk caches |
| `dialogue.blood` | cue building + dialogue-only filtering (generate only) |
| `context.blood` | generated-dialogue + existing-subtitle context/brief prompts and map-reduce drivers |
| `translate.blood` | translation prompts, parsing, validation (incl. dash layout) |
| `media.blood`, `mux.blood`, `burn.blood` | probe/extraction + mux/verify + dual-subtitle burn-in |
| `config.blood`, `main.blood` | CLI parsing/help/paths and per-command service wiring |
| `audio*.blood`, `llm*.blood` | service seams and current providers |
