# Development notes

## Environment (bootstrap snapshot)

Host: Fedora 44, x86-64, AMD GPU with working Vulkan (RADV), 32 GB RAM. `clang` 22, `lld`, `cmake`, `ninja`, `gcc-c++`, Vulkan headers/loader/glslc, `mkvtoolnix` 104, `ffmpeg` 8.1, `curl`, `git`, `python3` (dev/smoke only).

Everything SubtitleMe needs is local to this checkout:

- Blood 0.0.23: `.toolchain/blood` (installer `--root "$PWD/.toolchain/blood"`).
- Compiled binary: `bin/subtitleme` (gitignored), launched through `./subtitleme`. Launcher sets `SUBTITLEME_HOME`, prepends `vendor/audio/shared/lib` to `LD_LIBRARY_PATH`, loads `./.env` only if `DEEPSEEK_API_KEY` is unset, execs `bin/subtitleme`.
- Native libs: `vendor/audio/lib/libsmwhisper.a` (shim + whisper/ggml static, Vulkan) and `vendor/audio/shared/lib/{libsherpa-onnx-c-api.so,libonnxruntime.so}`. Static sherpa/ONNX Runtime crashes at env init (`GetPciBusId` invalid free); shared sherpa works. Do not put static sherpa archives in `vendor/audio/lib` (linker would pick them).
- Models under `models/`: `whisper/ggml-large-v3-q5_0.bin`, `vad/silero_vad.onnx`, `diarization/{embedding.onnx,sherpa-onnx-pyannote-segmentation-3-0/model.onnx}`, `tagging/sherpa-onnx-ced-mini-audio-tagging-2024-04-19/{model.onnx,class_labels_indices.csv}`.
- `scripts/bootstrap.sh` reproduces all of the above with pinned versions and SHA-256 checks for downloads; it does not create `.env`.
- `.env` (mode 0600, gitignored) holds `DEEPSEEK_API_KEY`; never commit/print it.

Blood cache dirs must be outside the checkout:

```sh
export PATH="$PWD/.toolchain/blood/bin:$PATH"
export BLOOD_DB=/tmp/opencode/subtitleme-blood-db
export BLOOD_PKG_CACHE=/tmp/opencode/subtitleme-pkg-cache
export BLOOD_CC="$PWD/scripts/blood-cc.sh"
unset LD_LIBRARY_PATH
```

## Commands (v0.2, separated concerns)

```sh
./subtitleme generate <video.mkv> --from ru [--dry-run] [--no-refine] [--refresh-refine]
./subtitleme translate <subs.srt|ass|vtt|mkv> --to en [--from ru] [--track <idx|lang>]
./subtitleme mux <video.mkv> <subtitle.srt> --lang en [-o out.mkv | --in-place] [--overwrite]
./subtitleme doctor
```

No automatic routing between commands. `generate` = audio → refined original-language SRT (voice-only, no translation/mux). `translate` = existing subtitles → target SRT (no audio/filtering/proofreading; all cues/annotations preserved; context+brief built from subtitle text). `mux` = delivery only.

## Build and test loop

```sh
blood check
BLOOD_NO_VERDICT_CACHE=1 blood test     # 35 tests, all native
blood lint                              # 0 findings (blood-lint.json allows noisy style rules)
blood build subtitleme.main -o ./bin/subtitleme
scripts/smoke.sh
scripts/pipeline-a-tests.sh               # WAV audio-core regression, parallel, no LLM/Python
scripts/golden.sh                         # golden benchmark: final RU SRT vs HQCLUB dialogue reference (>=90% green)
```

- Tests use fake `LlmBackend` layers (`FakeLlm.Stateless`, `FakeRefiner.Good/Bad`), `MemFs`, pure parsers/validators, sample-selection/report tests. No live API in unit tests.
- `BLOOD_CC=scripts/blood-cc.sh` wraps `/usr/bin/clang` and appends `-Wl,-rpath,$ROOT/vendor/audio/shared/lib` only on link steps. Blood spawns test binaries from `/tmp` without inheriting `LD_LIBRARY_PATH`; without the wrapper, tests whose binaries link NativeAudio failed to load `libsherpa-onnx-c-api.so`. Blood's manifest policy refuses non-system `-Wl,-rpath` in `Ffi.Link`, so the wrapper is the clean solution.
- `scripts/smoke.sh` uses `tools/mock_llm.py` (dev-only) on port 8877 and checks: generate refined (3 cues, glossary+refine artifacts), generate `--no-refine`, translate generated SRT (RU, no audio work), translate cache reuse (chunk hashes unchanged), mux (stream/track verification, source checksum unchanged), translate embedded MKV track (SDH `<i>`/brackets/dash-led source snapshot preserved, 3 cues), generate `--dry-run` (source preview report + MP4, no full SRT, source untouched).

## Refactor notes / gotchas

- Blood does not allow uninitialized `let x: T;`; use if-expressions or helper functions returning structs/tuples.
- In generated Blood source, literal quotes inside double-quoted strings are `\"` (single backslash). Avoid quote-heavy log strings.
- `parse_srt_asis` (translate) preserves cue text/annotations/timings exactly; do not reuse the legacy normalizing SRT parser for translation input.
- `translate_system_prompt` is existing-subtitle mode (`translate-v3`): translate every cue including SDH/lyrics/signs/labels; preserve bracket/note/dash conventions and `<i>` tags; do not claim source was filtered. Cues are sent as JSON `[{id,text}]` (handles newlines/SDH safely); repair retry message.
- Dash-led multi-speaker cues: `validate_translation_items` requires N target lines each starting with `-` (accepts en/em dash) and rejects inline `" - "` or lone dash; `wrap_text` keeps one output line per speaker without wrapping/merging (long lines are QA-flagged). Real DeepSeek EN→ZH test initially packed two speakers inline and split a dash alone; validation + wrapping now keeps:
  ```text
  - 不。你已经有过机会了。
  - 而且你骗了我。
  ```
- `generate` refinement: glossary/context generated from filtered dialogue (`generate_context`), then `refine_source_cues` with 12k-char/80-cue chunks + 3 neighbours before/after; exact ID validation, one repair retry, recursive split on truncation/invalid JSON, per-cue original-text fallback. Valid chunks cached under `refine/<hash>.json`; fallback chunks not cached. `--no-refine` skips glossary+refine; `--refresh-refine` clears glossary/refined/refine/preview and keeps audio/ASR.
- ASR confidence propagation: `build_cues_from_transcript` groups subword tokens per word, keeps the minimum token probability, and attaches words below `LOW_ASR_PROB` (0.55) to `cue.low_asr`. After normal proofreading, `focused_target` selects a cue with a strongly uncertain (<0.40) lowercase word immediately after «давай/давайте»; `review_focused_cue` runs three deterministic (temperature 0) focused LLM samples without the ASR-derived glossary, majority-votes `best` (ties prefer a changed repair), then `validate_focused_reply` accepts only a one-word change matching `best` with identical word order/count. Results cache under `refine/focus/<hash>.json`. Unresolved low-confidence words are logged (max 12 lines plus count) and shown in the dry-run report.
- Prompt/version ids: `REFINE_PROMPT_VERSION` (`refine-v1`, main proofreading prompt kept stable) and `FOCUS_PROMPT_VERSION` (`focus-v3`); both are part of cache keys. Focused repair samples `FOCUS_SAMPLES=3` deterministic calls and majority-votes `best` (ties prefer a changed word), then applies `validate_focused_reply`.
- Dense-window ASR second pass: `window_needs_split` flags long (>12 s) windows with low-confidence ratio ≥35%, ≥5 very-low (<0.35) words, or no punctuation and ≥2 words/s. `split_asr_window` balances them into ≤10 s pieces with 1 s overlap. `merge_split_transcripts` assigns whole Whisper segments by midpoint core, clips segment bounds, renumbers tokens' `seg`, and deduplicates overlap without token-level boundary cuts. Transcripts carry native token `seg` (`sm_audio.c` → `AsrToken.seg`); `build_cues_from_transcript` splits on segment changes and `merge_dangling_cues` only merges within the same segment. `asr.key` prefix is `generate-asr-v2-dense-split`; sub-window caches are `asr/split_<start>_<end>.json`.
- Whisper context reuse: `native/sm_audio.c` caches one model context per process across `sm_transcribe` calls with `no_context=true` reset per call; chaotic audio-core WAV 24.8s→18.8s standalone; parallel 2-case walls ~13.2/29.0s→11.6/21.9s; transcripts/baseline unchanged (49 native tests incl. pipeline-a suite pass; smoke passes).
- Pipeline A audio-core suite (`src/pipeline_a_tests.blood`, `src/audio_eval*.blood`, `scripts/pipeline-a-tests.sh`): tests the WAV → VAD/diarization/tags → chunked Whisper/dense split → cue builder/deterministic prefilter/loop guard → raw SRT path directly via Blood dev program `bin/audio-eval`, with **no LLM/classifier/glossary/proofreading/translation/mock server/Python**. WAV fixtures (16 kHz mono PCM16) are cached in gitignored `tests/pipeline-a/wav/` (extracted once from toy media via ffmpeg when missing, `--refresh-wavs` optional); cases/baseline schema v2 under `tests/pipeline-a/`; two audio-core cases: `missing-dialogue-0350` (7 required, 17 cues) and `chaotic-overlap-0130` (12 required, 27 cues, min_cues/max_cue_ms/max_cue_chars/separate). Runner uses `std.sys.run_batch` parallel by default (`PIPELINE_A_JOBS`, default min(4,cases)); part of `blood test` (`blood test -k "pipeline-a" --show-output`); artifacts `.tmp/pipeline-a/<case>/` (out.srt, work/analysis/transcript/cues, audio-eval.log). LLM-dependent cases (`zhgi-low-confidence`, `credits-song-end`, `opening-credits`) are not in this suite. `scripts/smoke.sh` still uses dev-only Python `tools/mock_llm.py` for the synthetic full chain.
- Golden benchmark (`tests/golden/gorko.ru.json`, `src/golden_core.blood` + `src/golden_eval.blood`, `scripts/golden.sh`): standalone scorer (not in `blood test`/pipeline-a) for the **final RU SRT with all post-processing** vs the HQCLUB human reference cleaned to dialogue-only (1,198 cues / 6,670 words; 60 song/lyric/sign cues removed incl. songs and ZAGS text, `Да!`+title-card trimmed to `Да!`; chants/shouts kept; reference ends 1:35:17, credits/blooper speech = extra). Score = % golden dialogue words matched within ±2.5 s after lowercase/`ё→е`/punctuation normalization and 4-char stem matching (inflection tolerant, one-to-one greedy nearest-time); ≥90.0% (`threshold_pm=900`) = GREEN exit 0, below = RED exit 1. Console/report lists every MISSING/WRONG/PARTIAL golden cue with expected/got/missing words and extraneous candidate cues; extras reported separately and not in pass score. Default candidate `Gor`ko_2013_BDRip_by_Dalemake.ru.srt`; `--srt PATH` scores any final SRT; `--generate` runs full generate first. Current baseline **85.4% RED** (5,701/6,670; mismatch cues missing=37 wrong=57 partial=432; 174 extra candidate cues; 969 missing golden words). `bin/golden-eval` also built by `scripts/bootstrap.sh`.
- Golden benchmark Phase 0 cleanup + Phase 2 ASR experiments: HQCLUB reference cleaned (obvious reference typos fixed; canonical colloquial/name-form aliases; 1,198 cues / 6,688 words); existing final `.ru.srt` baseline moved 85.4%→86.6% (5,796/6,688) without extraction changes. Worst-clip suite (12 clips, 474 golden words, raw `bin/audio-eval` no LLM): baseline q5/greedy/primary VAD = 297/474 (62.7%). Global VAD sweep: threshold 0.40/0.35/0.30 → 62.4/63.3/67.7%; 0.30 + min_silence 0.20/min_speech 0.15 → 69.0%; 0.25 fast → 69.2%; pad 600ms → 68.6%. Global lowering broke Pipeline A `chaotic-overlap-0130` (8/12, max cue 6630ms) by changing dense-split window grouping. Safer **VAD fallback** (primary 0.5/0.35/0.25 unchanged; secondary 0.30/0.20/0.15 adds only segments wholly outside primary speech) → 64.6% (0.25: 64.8%), passes Pipeline A. Rejected: beam5 62.2% (slower), global initial-prompt names 60.8%, beam5+prompt 63.1%, f16 large-v3 302/474 vs q5 fallback 306/474 (slower), aggressive dense split min6s/max6s/overlap1.2s 58.4% (-4.3). Added invalid-UTF-8 token replacement in native JSON (short low-confidence windows previously failed with "native transcription produced no output"); loop guard now preserves repeated short one-word chants/vocatives like «Наташа!»/«Горько!» (only ≥12-char, ≥3-word repeated lines are dropped); audio-eval gained `--initial-prompt`/`--whisper-model`; env knobs for experiments; `asr.key` includes initial_prompt + v3 VAD fallback prefix. Fresh full generate with VAD fallback + loop guard (450 ASR windows, 18 dense splits, 20 proofreading chunks/0 fallbacks, 1,589 cues): **87.0% RED** (5,825/6,688; old final 86.6%, 5,796/6,688); MISSING cues 44→22, WRONG 46→49, PARTIAL 395→392, extra cues 170→199, missing golden words 882→855.
- GigaAM v4 CTC E2E (RU/EN int8 ONNX, 231MB, sherpa-onnx offline NeMo CTC, CPU) tested as optional `--asr-engine gigaam`: standalone worst-clip raw 340/474=71.7% (Whisper fallback 64.6%, 11s vs 38s for 12 clips); integrated VAD-window full generate final 88.9% (5,948/6,688; 1,500 cues; MISSING 32/WRONG 55/PARTIAL 345/extra 140); full-coverage 30s/28s-step windows full generate 88.7% (1,529 cues; MISSING 24/extra 166); hybrid VAD windows + gap-coverage windows full generate **90.4% GREEN** (6,048/6,688; 1,690 cues; MISSING 19/WRONG 42/PARTIAL 331/extra 282; 22 proofreading chunks/0 fallbacks). GigaAM v4 transducer punct standalone clips 324/474=68.4% (worse than CTC, not adopted). GigaAM has much noisier extras from gap music/backchannels; default still Whisper.
- Generate cache invalidation is just two keys: `asr.key` (input/duration/audio stream/language/audio models/LLM) and `refine.key` (prompt version/language/LLM/temperature/no_refine/dialogue text). Translate cache invalidation is just `cache.key` per target folder.
- Whole-film Whisper remains forbidden; `generate` uses `transcribe_chunked` over VAD windows. Chunk tokens are not re-filtered against VAD during cue building.
- Diarization guard: collapse only if `n_spk > 40` or (`n_turns >= 20` and `n_spk*4 > n_turns`). Small clips (2 speakers/3 turns) are kept; full toy film (623 clusters/1780 turns) collapses to UNKNOWN.
- Generic content with a 3-token sentence like "a, da, chut-chut" no longer leaks into final subtitles via loop filters; classifier batches 12k chars.

- `burn` command (`src/burn.blood`): explicit `<video> <primary.srt> <secondary.srt>`, MKV only, no LLM/audio; `.ass/.ssa/.vtt` converted with existing ffmpeg helper; generates one combined ASS (`PlayResY=288`, aspect-correct `PlayResX`, `PlayResX=(288*W+H/2)/H`; `Primary` 18/MarginV 8 and `Secondary` 14/MarginV 8, primary events first); libass collision stacking tightens the gap to actual primary rendered height; `libx264 -preset veryfast -crf 20 -pix_fmt yuv420p`, audio `-c:a copy`, `-sn -dn`, chapters/metadata preserved; temp `.subtitleme.tmp.mkv` verified via ffprobe (H.264, audio count, duration within 2s, no subtitle streams) then renamed; staging `.subtitleme/burn/<out-stem>/`. `scripts/burn-calibration.sh` renders PNG stills from a matching combined ASS for visual sign-off; smoke runs a black synthetic 6s clip with one-line and two-line primary cues, checking compact 12px gaps both ways, secondary moving upward ~22px for two-line primary, both bands on black source, no soft subtitles and overwrite refusal.

## Observed runs

- **Smoke suite (`scripts/smoke.sh`)**: passes in ~25–35 s with mock LLM (generate refined + raw, translate generated + embedded, cache reuse, mux, burn with band/layout pixel check, preview).
- **Synthetic live DeepSeek (new commands)**:
  - `generate synth.mkv --from en`: ~8 s; 3 cues; glossary 1925 bytes; proofreading 1 chunk; refined English SRT (`Good evening, we need to talk about what happened yesterday.`).
  - `translate synth.en.srt --to ru`: ~6 s; context 1674 B; brief 3712 B; natural Russian (e.g. `Добрый вечер, нам нужно поговорить о том, что произошло вчера.`).
  - `translate synth-embedded.mkv --to zh-Hans`: ~6 s; SDH `[laughs]` → `[轻笑]`, `<i>I am sorry</i>` → `<i>对不起</i>` kept; dash-led cue stays two dash lines; 1 long line flagged. Source snapshot in work dir matches original including tags/dashes.
- **Toy full film (previous combined pipeline, Dec 26)**: cold run ≈25 min (~9 min analysis with diarization/tagging, ~13 min chunked ASR for 416 windows, LLM+mux ~3–4 min), 1365 kept cues, 162 dropped (127 song, 18 sign, 13 hallucination, 4 SDH), 3:50–4:20 restored. Old root artifacts `Gor`ko_2013_BDRip_by_Dalemake.en.{srt,mkv}` are from that pipeline and predate the separated commands.
- **Toy film, separated commands (Dec 27, cold cache, real DeepSeek)**:
  - `generate Gor...mkv --from ru --work-dir .tmp/toy-new/work` (launched 11:33, finished 11:56 UTC; ~23 min cold): ~10.5 min analysis (VAD+diarization+tagging; 623 clusters/1780 turns collapsed to UNKNOWN, 633 speech regions), ~9 min chunked ASR (416 windows, 17365 tokens), classifier `1366 kept, 161 dropped` (125 song, 13 hallucination, 13 SDH, 10 sign), source glossary 15,086 bytes, **proofreading 18 chunks, 0 fallbacks**, 149 of 1366 cues changed (e.g. `Да не поедай никуда.` → `Да не поеду я никуда.`, `Никого этом не знали.` → `Никого там не знали.`, names/quotes/punctuation fixed). Wrote `Gor`ko_2013_BDRip_by_Dalemake.ru.srt` (118 KB, 1366 cues). 3:43–4:25 preserved and clean.
  - `translate Gor...ru.srt --to en` (real DeepSeek): 2m39s; parsed 1366 existing cues as-is; context 17,603 bytes (characters e.g. Рома/Наташа/Борис Иванович/Татьяна/Дима…, glossary/notes), target brief 9,058 bytes; 1366 target cues, 0 missing, 26 long flagged; output `Gor`ko_2013_BDRip_by_Dalemake.ru.en.srt` (93 KB). Work cache at `.subtitleme/translate/Gor...ru-en/` (`cache.key`, `source.srt`, `context.json`, `brief.json`, `chunks/`, `final.json`).
  - `mux` delivery: `mux source.mkv Gor...ru.en.srt --lang en --default-track --overwrite` then `mux Gor...en.mkv Gor...ru.srt --lang ru --in-place` (~2 s each); output `Gor`ko_2013_BDRip_by_Dalemake.en.mkv` (1.5 GB): mpeg4 video, ac3 audio, subrip `eng` track titled "SubtitleMe English" (default=1), subrip `rus` track titled "SubtitleMe Russian" (default=0), duration 6043.172 s; source still 2 streams, untouched. Mux now always passes `--default-track-flag 0:yes/no` so the new track is default only with `--default-track` (previously mkvmerge auto-marked it default).
  - Translation sample around the previous issue: `51 00:03:50,234 --> 00:03:52,234 Tanya, get me some Russian diamond.`; `53 ... You thought wrong.`; `55 ... We gotta drink to the reunion right away!`; `57 ... Take off your glasses, I'm telling you.`
  - Cache reuse: rerunning `generate` with the same work dir logs `reusing cached source glossary + proofreading` and writes the SRT immediately; `translate` reruns reuse `cache.key`/chunk hashes; `generate --refresh-refine` redoes glossary+proofreading (keeping audio/ASR/dialogue) and clears preview.
- **Toy film confidence-aware rerun (Dec 27, cached ASR)** and subsequent dense-window split rerun: cached first-pass windows restored/migrated with token `seg`; 18 long/dense/noisy windows re-transcribed as overlapping sub-windows, 1543 kept cues / 193 dropped (more cues from segment/turn splitting), glossary + 20 refinement chunks/0 fallbacks, focused review 2 cues/1 changed. Cue at `00:59:09,146–00:59:13,066` remains `Ну, ребята, давай, жги!`; 1:30–2:30 now yields 20+ short per-turn cues (`Ром, ну ты же не гей!`, `Чего ты обижаешься?`, `Ну Ром, это смешно!`, `Да ничё смешного!`, `Мы с Стэмом танцевали на пенной вечеринке.`, `Наташа, всё, давай закрыли тему.`, `Про геев мы больше не говорим.`, `Хватит.`) instead of five multi-speaker blocks with `соленей/чаром/убьёшь зону`. QA: 841 low-confidence words, 68 changed, 773 unchanged. `translate --to en` rebuilt context 15,610 B + brief 12,223 B (1543 cues, 0 missing, 15 long); cue at 1:54 is `Rom, come on, you're not gay!`, 59:09 is `Come on, guys, let's go, light it up!`. Final `Gor...en.mkv` rebuilt and verified (mpeg4+ac3, 1543-cue `eng` default + `rus` non-default tracks; duration 6043.172 s; source untouched). `scripts/pipeline-a-tests.sh` (audio-core Blood suite, parallel default) passes both audio-core cases (`missing-dialogue-0350` 7/7 required, 17 cues; `chaotic-overlap-0130` 12/12 required, 27 cues, 0 forbidden).

## Known limitations / next improvements

- Diarization on the full toy film is unreliable (623 clusters) and collapses to UNKNOWN; it is only used for cue boundaries and does not affect SRT output. Translation no longer uses diarization at all.
- VAD recall is the floor for generated subtitles; very quiet/overlapped speech missed by VAD is not transcribed.
- Mixed sung + spoken lines inside one cue can survive as dialogue (text-only filtering).
- `translate` of existing files preserves source text/annotations, but a real LLM can occasionally translate `<i>` markup inconsistently; validation covers IDs, non-empty text and dash-led layout only. QA flags overlength lines; no automatic shortening.
- `translate` output of an MKV input extracts the track via ffmpeg to SRT (format conversion); image subtitles are unsupported and no OCR exists.
- Token usage is not recorded; LLM cost is controlled by using `deepseek-chat` (lowest non-reasoning mode), 12k context sections and prompt-hash chunk caches.
