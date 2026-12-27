# Pipeline A audio-core regression tests (WAV → VAD/ASR → cues)

These tests focus only on the **audio extraction/ASR/cue-building core**: a pre-extracted 16 kHz mono WAV goes through the real local audio stack (`analyze_audio`: VAD/diarization/tags → `transcribe_chunked` with dense-window second pass → cue builder + deterministic prefilter + repetition-loop guard), then the raw cues are checked against audio-only assertions.

**Skipped by design:** movie/MKV cutting on every run, LLM dialogue classifier, glossary/context, proofreading/focused repair, translation, mux/burn, DeepSeek/`.env`, mock HTTP server, Python. The runner and assertions are Blood.

## Layout

- `cases.json` — case declarations: `id`, `wav` filename, clip `start_ms`/`end_ms` (for initial WAV extraction + timing mapping), required phrases with film-absolute `at_ms`, forbidden rules (`text`/`word`/`any` normalized patterns), optional `max_cue_ms`/`max_cue_chars`/`min_cues`/`separate` pairs, wall budget, `known_issue`.
- `baseline.json` — recorded per-case metrics (`required_found`, `required_total`, `forbidden_hits`, `cues`, `wall_ms`) compared on every run; update only with `--update-baseline` after inspecting results.
- `wav/` — local ignored WAV fixtures (16 kHz mono PCM16), e.g. `missing-dialogue-0350.wav`, `chaotic-overlap-0130.wav`. Extracted once from `SUBTITLEME_TEST_MEDIA` or the default toy MKV via `ffmpeg`; reused across runs. Can be placed manually / set `PIPELINE_A_WAV_DIR`. If a WAV and the source media are both missing, the case is skipped unless `--require-media`.

## Implementation

- `src/audio_eval_core.blood` + `src/audio_eval.blood` — Blood dev program `bin/audio-eval <wav> --from ru --out <srt> --work-dir <dir>` (built by `scripts/bootstrap.sh` or the wrapper). Runs analysis → transcript → cues → raw SRT/diagnostics; no LLM/network/video.
- `src/pipeline_a_tests.blood` — Blood test-suite runner/integration (`blood test -k "pipeline-a"`), also runs in default `blood test` when inputs are present. Loads cases/baseline, extracts missing WAVs in parallel, runs `bin/audio-eval` for all selected cases **in parallel by default** via `std.sys.run_batch` (`PIPELINE_A_JOBS`, default `min(4, cases)`), evaluates assertions/baseline, writes artifacts/logs under `.tmp/pipeline-a/<case>/`.
- `scripts/pipeline-a-tests.sh` — thin wrapper mapping flags to env vars and invoking `blood test -k "pipeline-a" --show-output`.

## Run

```sh
# all audio-core cases (parallel; WAV fixtures prepared if needed)
scripts/pipeline-a-tests.sh

# one case / choose parallelism
scripts/pipeline-a-tests.sh --case chaotic-overlap-0130 --jobs 1

# force re-extracting WAV fixtures from movie audio
scripts/pipeline-a-tests.sh --refresh-wavs

# record baseline after inspecting results
scripts/pipeline-a-tests.sh --update-baseline

# enforce media presence instead of skip
scripts/pipeline-a-tests.sh --require-media

# or through the Blood test suite directly (mock/offline; no key needed)
blood test -k "pipeline-a" --show-output
```

Useful env vars: `PIPELINE_A_WAV_DIR`, `PIPELINE_A_JOBS`, `PIPELINE_A_CASES`, `PIPELINE_A_UPDATE_BASELINE=1`, `PIPELINE_A_REFRESH_WAVS=1`, `PIPELINE_A_REQUIRE_MEDIA=1`, `PIPELINE_A_STRICT_KNOWN=1`, `SUBTITLEME_TEST_MEDIA`, `SUBTITLEME_ROOT`.

## Assertions

- **Required phrases:** normalized (case/punctuation-insensitive, `ё→е`) substring in a cue overlapping the expected time (±2500 ms, clip-relative conversion from film-absolute `at_ms`).
- **Forbidden:** normalized substring `text`, standalone `word` token, or `any` list.
- **Structure:** valid cues, non-overlapping monotonic timings, no empty cues, duration ≤ `max_cue_ms`, optional `max_cue_chars`/`min_cues`, no normalized cue text repeated ≥4 times.
- **Separate turns:** `separate` phrase pairs must not appear together in one cue.
- **Performance / baseline:** `max_wall_s` budget enforced; baseline `required_found` must not drop and `forbidden_hits` must not rise. `--update-baseline` is explicit and refuses to write if any case fails.

## Cases

| id | WAV | guards |
|---|---|---|
| `missing-dialogue-0350` | 3:40–4:25 | whole-film Whisper loop-loss regression at 3:50–4:20; chunk-edge `Таня` → `аня` truncation |
| `chaotic-overlap-0130` | 1:30–2:30 | dense-window second pass, per-turn cue separation, recovered phrases, forbidden old garbled ASR, cue length/count limits |

LLM-dependent cases (`zhgi-low-confidence`, `credits-song-end`, `opening-credits`) are not part of this audio-core suite; they exercised classifier/proofreading behavior outside this scope.
