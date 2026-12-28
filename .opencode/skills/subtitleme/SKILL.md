---
name: subtitleme
description: "Use the SubtitleMe CLI to generate refined original-language dialogue-only subtitles from video/audio, translate existing subtitle files, add soft subtitle tracks to MKV copies, and burn two subtitle languages into an MKV. Triggers when the user asks to create or refine subtitles from a video, translate SRT/ASS/VTT or embedded MKV subtitle tracks, mux subtitles into a movie, or burn hardcoded dual-language subtitles."
---

# SubtitleMe CLI

SubtitleMe is a local CLI with independent commands. Commands never chain automatically and never modify the input media.

Requirements:
- `subtitleme` must be on `PATH` (`subtitleme doctor` checks models, tools, and API key).
- `generate` and `translate` need `DEEPSEEK_API_KEY` in the environment (or in `.env` loaded by the `subtitleme` launcher).
- `mux`, `burn`, `clean`, and `doctor` do not need an API key.

## Command selection

| Task | Command |
|---|---|
| Video/audio → original-language dialogue-only SRT | `subtitleme generate <video.mkv> --from <lang>` |
| Translate existing subtitles as-is | `subtitleme translate <subs.srt\|ass\|ssa\|vtt\|video.mkv> --to <lang>` |
| Add soft subtitle track to MKV copy | `subtitleme mux <video.mkv> <subtitle.srt> --lang <lang>` |
| Hardcode two subtitle languages into re-encoded MKV | `subtitleme burn <video.mkv> <primary.srt> <secondary.srt> --langs <a>,<b>` |
| Remove intermediate `.subtitleme` caches/staging | `subtitleme clean [file] [--dry-run]` |
| Check installation | `subtitleme doctor` |

## `generate` — audio → refined original-language SRT

```sh
subtitleme generate movie.mkv --from ru
# -> movie.ru.srt beside the input

subtitleme generate movie.mkv --from ru -o out.srt
subtitleme generate movie.mkv --from ru --dry-run       # sampled preview only
```

- Outputs dialogue-only original-language SRT with source glossary + LLM proofreading.
- Default ASR engine is **GigaAM v4** (fast CPU, Russian/English). For non-Russian audio or if GigaAM is unsuitable, pass `--asr-engine whisper` (whisper.cpp, GPU if available).
- Useful flags: `--from <lang>` (e.g. `ru`, `en`), `--audio <index|lang>`, `-o/--output`, `--no-refine`, `--refresh-refine`, `--dry-run`, `--work-dir <dir>`.
- Default work cache: `<input-dir>/.subtitleme/generate/<input-stem>/`.

## `translate` — existing subtitles → target SRT

```sh
subtitleme translate movie.ru.srt --to en
# -> movie.ru.en.srt

subtitleme translate movie.mkv --to zh-Hans --track 2
# -> movie.zh-Hans.srt
```

- Translates every existing cue as-is: no audio analysis, no filtering/SDH stripping, no proofreading of source.
- Preserves timings, markup, SDH annotations, lyrics, speaker labels, and dash-led multi-speaker lines.
- Inputs: `.srt`, `.ass/.ssa/.vtt`, or embedded text subtitle track in `.mkv` (auto-selected if exactly one; use `--track` otherwise).
- Useful flags: `--to <lang>` (required), `--from <lang>`, `--track <index|lang>`, `-o/--output`, `--context <file>`, `--refresh-context`, `--work-dir <dir>`.
- Default work cache: `<input-dir>/.subtitleme/translate/<input-stem>-<to>/`.

## `mux` — SRT into verified MKV copy

```sh
subtitleme mux movie.mkv movie.ru.srt --lang ru --default-track
# -> movie.ru.mkv beside the video (source untouched)
```

- MKV output only; preserves video/audio/chapters/attachments, verifies streams and subtitle round-trip, atomic publish.
- Flags: `--lang <lang>` (required), `-o/--output`, `--in-place` (replace source after verification), `--overwrite`, `--default-track`, `--track-title <title>`.

## `burn` — two subtitle languages hardcoded into MKV

```sh
subtitleme burn movie.mkv movie.ru.srt movie.ru.zh-Hans.srt --langs ru,zh-Hans
# -> movie.ru.zh-Hans.burn.mkv beside the video
```

- Primary bottom, secondary stacked above; H.264 re-encode, audio copied, no soft subtitle tracks, source untouched.
- Accepts `.srt/.ass/.ssa/.vtt`; explicit files only; MKV input/output only.
- Flags: `--langs <primary>,<secondary>`, `-o/--output`, `--overwrite`, `--primary-size`, `--secondary-size`, `--bottom-margin`.

## `clean` — remove intermediate artifacts

Artifacts stay beside the working file, never in the repo/runtime:

- `generate`: `<input-dir>/.subtitleme/generate/<stem>/`
- `translate`: `<input-dir>/.subtitleme/translate/<stem>-<to>/`
- `burn`: `<out-dir>/.subtitleme/burn/<out-stem>/`
- leftovers: `<output>.subtitleme.tmp.mkv`, `.subtitleme-preview/`

```sh
subtitleme clean movie.mkv            # remove intermediates related to movie.mkv
subtitleme clean movie.ru.srt         # remove translate intermediates for that SRT
subtitleme clean                      # remove all .subtitleme artifacts in current dir
subtitleme clean movie.mkv --dry-run  # show what would be removed
```

- Removes only intermediate caches/staging; final `.srt`/`.mkv` outputs are kept.
- Never touches input media, models, binaries, vendor libraries, or `.env`.

## Notes

- `generate`/`translate` output paths default beside the input; use `-o` to override.
- `mux` and `burn` require Matroska `.mkv` video; other containers are rejected.
- Use `subtitleme --help` for the complete option list.
