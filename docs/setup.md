# Setup and usage

This guide prepares SubtitleMe from a fresh clone and installs the `subtitleme`
command into your user PATH.

## 1. Host packages

Fedora 44 example:

```sh
sudo dnf install -y clang lld cmake ninja-build gcc-c++ \
  vulkan-loader-devel vulkan-headers glslc mkvtoolnix ffmpeg \
  git curl tar bzip2
```

- `ffmpeg`/`ffprobe` and `mkvmerge` are used at runtime for audio extraction, format conversion, muxing/verification, and burning.
- Vulkan development packages are required to build whisper.cpp/ggml with Vulkan. GigaAM (the default ASR engine) runs on CPU via ONNX Runtime; Whisper is the GPU-capable fallback.
- Python 3 is only needed for `scripts/smoke.sh` (dev mock LLM), not by the binary.

## 2. Clone and bootstrap

```sh
git clone <repo-url> subtitleme
cd subtitleme
scripts/bootstrap.sh
```

`scripts/bootstrap.sh` is idempotent and keeps downloads/builds inside the checkout:

- installs Blood 0.0.23 into `.toolchain/blood/`
- downloads/builds sherpa-onnx v2.0.4 shared libs, whisper.cpp v1.9.6 static libs with Vulkan, and builds `native/sm_audio.c` into `vendor/audio/lib/libsmwhisper.a`
- downloads checksum-verified models into `models/`:
  - GigaAM v4 CTC E2E RU/EN int8 + tokens (~231 MB) — default engine
  - Whisper large-v3 q5_0 (~1.1 GB) — fallback engine
  - Silero VAD, diarization segmentation/embedding, CED-mini audio tagging
- builds `bin/subtitleme`, `bin/audio-eval`, and `bin/golden-eval`
- runs `./subtitleme doctor`

## 3. API key

Create `./.env` in the checkout (gitignored; mode 0600):

```sh
printf 'DEEPSEEK_API_KEY=...\n' > .env
chmod 600 .env
```

`generate` (dialogue classifier/glossary/proofreading) and `translate` need this key.
`mux`, `burn`, `clean`, and `doctor` do not need it.

## 4. Install the `subtitleme` command (pointer to this checkout)

This does **not** copy the runtime or models. It creates user-space symlinks
pointing back to this checkout:

```sh
scripts/install.sh
```

By default it creates:

- `~/.local/bin/subtitleme` → `<repo>/subtitleme`
- `~/.agents/skills/subtitleme` → `<repo>/.opencode/skills/subtitleme` (agent skill)

Options:

```sh
scripts/install.sh --prefix ~/.local   # custom prefix for bin/subtitleme
scripts/install.sh --no-skill          # command link only
scripts/install.sh --force             # replace an existing unrelated symlink/file
scripts/install.sh --uninstall         # remove the installed links (runtime stays in repo)
```

Ensure `~/.local/bin` is in your `PATH`. Because the command points into this
checkout, move/delete the checkout only after `scripts/install.sh --uninstall`;
if you move the repo, re-run `scripts/install.sh` from the new path.

The launcher resolves its symlink back to the checkout, sets `SUBTITLEME_HOME`
for models/libs, loads the repo `.env`, and works from any current directory:

```sh
cd /some/other/folder
subtitleme doctor
```

## 5. Basic usage from any folder

```sh
# Audio -> refined original-language dialogue-only SRT
subtitleme generate /path/to/movie.mkv --from ru
# -> /path/to/movie.ru.srt

# Existing subtitles -> translation
subtitleme translate /path/to/movie.ru.srt --to en
# -> /path/to/movie.ru.en.srt

# Add a soft subtitle track to an MKV copy
subtitleme mux /path/to/movie.mkv /path/to/movie.ru.srt --lang ru --default-track
# -> /path/to/movie.ru.mkv

# Burn two subtitle languages into the video
subtitleme burn /path/to/movie.mkv primary.srt secondary.srt --langs ru,zh-Hans
# -> /path/to/movie.ru.zh-Hans.burn.mkv
```

ASR engine behavior:

- Default `--asr-engine gigaam` (GigaAM v4 CTC E2E RU/EN, fast CPU; used with
  VAD windows + gap-coverage windows).
- Use `--asr-engine whisper` for non-Russian audio or when you prefer the
  whisper.cpp large-v3 GPU/CPU engine.
- There is no automatic language-based routing; pass `--from <lang>` and
  optionally `--asr-engine whisper`.

## 6. Where artifacts live (per working folder)

Runtime (`models/`, shared libs, binary) stays in the repo checkout. Per-file
work caches and outputs live beside the file you are working on:

| Operation | Output (default) | Intermediate artifacts |
|---|---|---|
| `generate movie.mkv --from ru` | `movie.ru.srt` beside input | `<input-dir>/.subtitleme/generate/movie/` |
| `generate movie.mkv --from ru --dry-run` | preview only under `preview/` | `<input-dir>/.subtitleme/generate/movie/preview/` (transient `.subtitleme-preview/` in cwd is cleaned after success) |
| `translate movie.ru.srt --to en` | `movie.ru.en.srt` beside input | `<input-dir>/.subtitleme/translate/movie.ru-en/` |
| `mux movie.mkv movie.ru.srt --lang ru` | `movie.ru.mkv` beside input | temporary `movie.ru.mkv.subtitleme.tmp.mkv` beside output (removed on success) |
| `burn movie.mkv p.srt s.srt` | `movie.<langs>.burn.mkv` beside input | `<out-dir>/.subtitleme/burn/<out-stem>/` and `<out>.subtitleme.tmp.mkv` (staging removed on success) |

Use `--work-dir <dir>` to override a command's cache directory; use `-o` to
override output paths.

## 7. Clean intermediate artifacts

`subtitleme clean` removes only intermediate work/cache/staging files related
to your working file; final `.srt`/`.mkv` outputs and all inputs are kept. It
never touches repo models/vendor/binaries/`.env`.

```sh
# clean intermediates related to one file
subtitleme clean /path/to/movie.mkv
subtitleme clean /path/to/movie.ru.srt

# clean all intermediate artifacts in the current directory
cd /path/to/work
subtitleme clean

# preview removals without deleting anything
subtitleme clean movie.mkv --dry-run
```

`clean <file>` removes matching entries under `<file-dir>/.subtitleme/`
(`generate/<stem>`, `translate/<stem>-*`, `burn/<stem>*`), leftover
`<name>.subtitleme.tmp.mkv` files, and `<file-dir>/.subtitleme-preview/`.
`clean` without a file removes `.subtitleme/`, `.subtitleme-preview/`, and
leftover `*.subtitleme.tmp.mkv` in the current directory.

## 8. Optional golden media

`golden/` is local and gitignored (not downloaded by bootstrap). Place these
files there if you want to run the golden benchmark or extract Pipeline A WAV
fixtures from the film:

- `golden/Gor`ko_2013_BDRip_by_Dalemake.mkv`
- `golden/Gorko. (2013) BDRip от HQCLUB.srt`

The golden reference fixture `tests/golden/gorko.ru.json` is tracked, so
`bin/golden-eval` can score any existing SRT without the media.

## 9. Verify

```sh
subtitleme doctor        # from any folder after install
./subtitleme doctor      # repo launcher
blood check
blood test
scripts/smoke.sh         # dev mock-LLM synthetic chain (needs python3)
```

## Troubleshooting

- `subtitleme: command not found`: ensure `~/.local/bin` is in `PATH` (or your custom `--prefix/bin`), then re-run `scripts/install.sh`.
- `bin/subtitleme missing`: run `scripts/bootstrap.sh` in the checkout.
- `missing API key`: set `DEEPSEEK_API_KEY` in the environment or `.env` in the checkout.
- No Vulkan/GPU: install Vulkan dev packages for building whisper.cpp; GigaAM remains usable on CPU.
- Moving the repo: re-run `scripts/install.sh` from the new checkout path.
