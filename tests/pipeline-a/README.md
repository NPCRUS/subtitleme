# Pipeline A regression tests (audio → source subtitles)

These are **Pipeline A** tests, not full-chain E2E: real audio clips are extracted from the toy film and pushed through the actual local audio pipeline (`ffmpeg` → VAD → chunked Whisper → cue building → dialogue filtering → glossary → source proofreading → SRT), then checked for required/forbidden subtitle content and structural QA.

The full chain `generate → translate → mux` is covered separately by `scripts/smoke.sh` with a synthetic MKV and mock LLM.

## Layout

- `cases.json` — clips (film-absolute `start_ms`/`end_ms`), required phrases with times, forbidden patterns, live-only assertions, known issues, wall budgets.
- `baseline.json` — recorded per-case metrics (`required_found`, `forbidden_hits`, `cues`, `wall_s`) for mock and live modes. Regressions fail; improvements are allowed. Only update with `--update-baseline` after inspecting diffs.
- Audio clips are **not committed**: the runner extracts audio-only 16 kHz PCM16 MKVs into `.tmp/pipeline-a/<mode>/<case>/` on demand from `SUBTITLEME_TEST_MEDIA` or `Gor`ko_2013_BDRip_by_Dalemake.mkv`. If the media file is absent the suite reports `SKIP` (exit 0) unless `--require-media` is passed.

## Run

```sh
# full quality check with real DeepSeek (needs .env or DEEPSEEK_API_KEY; a few cents per run)
scripts/pipeline-a-tests.sh --mode live

# free deterministic audio/cue checks with the mock LLM
scripts/pipeline-a-tests.sh --mode mock

# one case, inspect artifacts
scripts/pipeline-a-tests.sh --mode live --case zhgi-low-confidence

# record new baseline after reviewing results
scripts/pipeline-a-tests.sh --mode live --update-baseline
```

Artifacts (clip MKV, generated SRT, generate work dir, logs) are kept under `.tmp/pipeline-a/<mode>/<case>/`.

## Assertions

- **Required phrases**: normalized (case/punctuation-insensitive, ё→е) substring match in a kept cue overlapping the expected time (±2500 ms, film-absolute converted to clip-relative).
- **Forbidden patterns/text**: regex or normalized text must not appear in any kept cue.
- `live_only_*` assertions are skipped in mock mode because classifier/proofreading behavior is replaced by the mock LLM.
- **Structure**: valid cues, non-overlapping monotonic timings, no empty cues, cue duration ≤ `max_cue_ms`, optional `max_cue_chars`/`min_cues`, no normalized cue text repeated ≥4 times.
- **Separate turns** (`separate`): listed phrase pairs must not appear together in one cue; guards per-turn splitting in chaotic dialogue.
- **Known issues**: a case with `known_issue` reports `KNOWN` (not a failure) while unmet; its metrics are still baseline-checked so it cannot silently get worse. Remove `known_issue` once fixed.

## Cases

| id | clip | purpose |
|---|---|---|
| `missing-dialogue-0350` | 03:40–04:25 | 3:50–4:20 loop-loss regression; chunk-edge `Таня` truncation |
| `zhgi-low-confidence` | 58:55–59:25 | low-confidence `беги`/`скинь` → `жги`; focused colloquial-slot review after `давай` |
| `chaotic-overlap-0130` | 1:30–2:30 | long dense window split into shorter overlapping ASR passes; rapid turns stay separate cues; no lost/garbled words |
| `credits-song-end` | 1:39:55–1:40:35 | credits/sung-lyric filtering and no repetition loop |
| `opening-credits` | 00:00:25–00:00:45 | opening credit sign dropped, spoken lines retained |
