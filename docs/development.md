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
scripts/pipeline-a-tests.sh --mode mock   # real clips, mock LLM (free)
scripts/pipeline-a-tests.sh --mode live   # real clips, real DeepSeek, baseline-checked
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
- ASR confidence propagation: `build_cues_from_transcript` groups subword tokens per word, keeps the minimum token probability, and attaches words below `LOW_ASR_PROB` (0.55) to `cue.low_asr`. After normal proofreading, `focused_target` selects a cue with a strongly uncertain (<0.40) lowercase word immediately after «давай/давайте»; `review_focused_cue` runs one deterministic (temperature 0) LLM call without the ASR-derived glossary, then `validate_focused_reply` accepts only a one-word change matching `best` with identical word order/count. Results cache under `refine/focus/<hash>.json`. Unresolved low-confidence words are logged (max 12 lines plus count) and shown in the dry-run report.
- Prompt/version ids: `REFINE_PROMPT_VERSION` (`refine-v1`, main proofreading prompt kept stable) and `FOCUS_PROMPT_VERSION` (`focus-v2`); both are part of cache keys.
- Generate cache invalidation is just two keys: `asr.key` (input/duration/audio stream/language/audio models/LLM) and `refine.key` (prompt version/language/LLM/temperature/no_refine/dialogue text). Translate cache invalidation is just `cache.key` per target folder.
- Whole-film Whisper remains forbidden; `generate` uses `transcribe_chunked` over VAD windows. Chunk tokens are not re-filtered against VAD during cue building.
- Diarization guard: collapse only if `n_spk > 40` or (`n_turns >= 20` and `n_spk*4 > n_turns`). Small clips (2 speakers/3 turns) are kept; full toy film (623 clusters/1780 turns) collapses to UNKNOWN.
- Generic content with a 3-token sentence like "a, da, chut-chut" no longer leaks into final subtitles via loop filters; classifier batches 12k chars.

## Observed runs

- **Smoke suite (`scripts/smoke.sh`)**: passes in ~15–25 s with mock LLM (generate refined + raw, translate generated + embedded, cache reuse, mux, preview).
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
- **Toy film confidence-aware rerun (Dec 27, cached ASR)**: dialogue rebuilt from cached transcript after the `low_asr` schema change (classifier rerun: 1362 kept, 165 dropped; slight classifier variance vs 1366/161 earlier), glossary 16,644 B, 18 refinement chunks/0 fallbacks, focused review 4 cues/1 changed. Cue 877 (`00:59:09,146–00:59:13,066`) now `Ну, ребята, давай, жги!` (was `беги`/`беги!`), remaining unresolved low-confidence QA: 830 total, 68 changed, 762 kept unchanged (first 12 logged). `translate --to en` rebuilt context 15,764 B + brief 9,869 B and translated cue 877 as `Come on, guys, let's go, light it up!` (1362 cues, 0 missing, 27 long). Rebuilt final `Gor...en.mkv` verified: mpeg4 + ac3, subrip `eng` default=1 “SubtitleMe English”, subrip `rus` default=0 “SubtitleMe Russian”, duration 6043.172 s; source untouched (2 streams). `scripts/pipeline-a-tests.sh --mode live` passes all 4 cases (zhgi 4/4 required, 0 forbidden), mock passes 3/3.

## Known limitations / next improvements

- Diarization on the full toy film is unreliable (623 clusters) and collapses to UNKNOWN; it is only used for cue boundaries and does not affect SRT output. Translation no longer uses diarization at all.
- VAD recall is the floor for generated subtitles; very quiet/overlapped speech missed by VAD is not transcribed.
- Mixed sung + spoken lines inside one cue can survive as dialogue (text-only filtering).
- `translate` of existing files preserves source text/annotations, but a real LLM can occasionally translate `<i>` markup inconsistently; validation covers IDs, non-empty text and dash-led layout only. QA flags overlength lines; no automatic shortening.
- `translate` output of an MKV input extracts the track via ffmpeg to SRT (format conversion); image subtitles are unsupported and no OCR exists.
- Token usage is not recorded; LLM cost is controlled by using `deepseek-chat` (lowest non-reasoning mode), 12k context sections and prompt-hash chunk caches.
