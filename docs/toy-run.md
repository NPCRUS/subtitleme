# Toy film dry run (RU → EN)

Input: `golden/Gor`ko_2013_BDRip_by_Dalemake.mkv` (local gitignored golden media; historical Whisper-era notes below; old local artifacts/caches were cleaned on Dec 28, current outputs are GigaAM-based `.ru.srt` + muxed `.ru.mkv`).

Probed facts: Matroska, 1:40:43, two streams — MPEG-4 video, AC3 5.1 audio, **no subtitles**, no language tags. Original language is Russian, so the run uses `--from ru`.

## Current commands (v0.2, separated concerns)

```sh
# A. audio -> refined original-language dialogue-only SRT
./subtitleme generate 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' --from ru

# B. existing source SRT -> target-language SRT (context + target brief built from subtitle text)
./subtitleme translate 'Gor`ko_2013_BDRip_by_Dalemake.ru.srt' --to en

# C. delivery
./subtitleme mux 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' 'Gor`ko_2013_BDRip_by_Dalemake.ru.en.srt' --lang en
```

`generate --dry-run` is now a **source-language preview** (sampled audio windows -> refined original-language subtitles, burned-in source clips + report). A cold run of the separated commands (Dec 27, real DeepSeek) completed:

- **generate** (~23 min cold: ~10.5 min analysis + ~9 min chunked ASR + classifier/glossary/proofreading): 1366 kept, 161 dropped (125 song, 13 hallucination, 13 SDH, 10 sign); glossary 15,086 B; proofreading 18 chunks, 0 fallbacks, 149 cues corrected (e.g. `Да не поедай никуда.` → `Да не поеду я никуда.`; `Никого этом не знали.` → `Никого там не знали.`); wrote **`Gor`ko_2013_BDRip_by_Dalemake.ru.srt`** (1366 cues).
- **translate** (`Gor...ru.srt --to en`, 2m39s): parsed 1366 cues as-is; source context 17,603 B + brief 9,058 B built purely from the subtitle text; 1366 English cues, 0 missing, 26 long flagged; wrote **`Gor`ko_2013_BDRip_by_Dalemake.ru.en.srt`**. The old 3:50–4:20 section is naturally present (`Tanya, get me some Russian diamond.`, `I thought we were having champagne today.`, `You thought wrong.`, `We gotta drink to the reunion right away!`, `Take off your glasses, I'm telling you.`).
- **mux** (~2 s per step): final **`Gor`ko_2013_BDRip_by_Dalemake.en.mkv`** has video + AC3 + `subrip` `eng` track "SubtitleMe English" (default) + `subrip` `rus` track "SubtitleMe Russian" (selectable, non-default); source untouched (2 streams). The older `.en.{srt,mkv}` from the previous combined pipeline were removed.

Work caches from these historical runs were later cleaned up.

### Confidence-aware refinement fix (Dec 27, cached ASR)

After adding Pipeline A regression tests (`tests/pipeline-a/`), the known 59:10 error was fixed and the toy artifacts refreshed using the cached audio/ASR in `.tmp/toy-new/work/` (no ASR rerun):

- **generate** rebuilt `dialogue.json` from the cached transcript with per-word ASR confidence (`low_asr`): classifier rerun kept **1362** cues / dropped **165** (slight LLM variance vs the earlier 1366/161 run; 5 old cues gone, 1 new). Glossary 16,644 B; proofreading 18 chunks / 0 fallbacks; focused low-confidence review 4 cues / 1 changed: cue **877** `00:59:09,146 --> 00:59:13,066` is now **`Ну, ребята, давай, жги!`** (was `беги`). QA: 830 low-confidence words total, 68 changed by refinement, 762 kept unchanged (first 12 listed; all in `generate --dry-run` report). Output `Gor`ko_2013_BDRip_by_Dalemake.ru.srt` has 1362 cues (118 KB).
- **translate** rebuilt context (15,764 B) + target brief (9,869 B) from the corrected source; 1362 EN cues, 0 missing, 27 long; cue 877 is **`Come on, guys, let's go, light it up!`**; output `Gor`ko_2013_BDRip_by_Dalemake.ru.en.srt`.
- **mux** rerun (`--lang en --default-track --overwrite` from source, then `--lang ru --in-place`): final `Gor`ko_2013_BDRip_by_Dalemake.en.mkv` verified with mpeg4 video, ac3 audio, `subrip eng` “SubtitleMe English” default=1 and `subrip rus` “SubtitleMe Russian” default=0; duration 6043.172 s; source MKV still 2 streams and untouched. Both embedded tracks round-trip the corrected line; the historical LLM-dependent Pipeline A cases were later removed from the audio-core suite (see below).

### Dense-window ASR split + per-turn cues (Dec 27)

The 1:30–2:30 rapid multi-speaker scene was previously one 25s chaotic window chopped into arbitrary 4–5s cues with lost/garbled words and no turn clarity. Changes:

- Dense long windows are re-transcribed as balanced ~8–10 s sub-windows with 1 s overlap; Whisper segments are assigned by midpoint core and stitched without token-level boundary loss. Full toy rerun reused cached first-pass windows: **18 windows split**, **1543 kept / 193 dropped** cues (more cues from segment boundaries), 20 refinement chunks/0 fallbacks, focused review 2 cues/1 changed. Source `.ru.srt` has 1543 cues; around 1:30–2:30 it now has short per-turn cues without labels/dashes (e.g. `Ну, когда мы с Ильиняшей пошли...`, `Ром, ну ты же не гей!`, `Чего ты обижаешься?`, `Ну Ром, это смешно!`, `Да ничё смешного!`, `Мне кажется, это смешная история.`, `Мы с Стэмом танцевали на пенной вечеринке.`, `Рома, кстати, очень круто танцует.`, `Наташа, всё, давай закрыли тему.`, `Про геев мы больше не говорим.`, `Хватит.`).
- `translate --to en` rebuilt context 15,610 B + brief 12,223 B: 1543 EN cues, 0 missing, 15 long; `00:01:54,080 --> 00:01:55,170` → `Rom, come on, you're not gay!`; `00:59:09,146 --> 00:59:13,066` → `Come on, guys, let's go, light it up!`.
- Final `Gor`ko_2013_BDRip_by_Dalemake.en.mkv` remuxed and verified: mpeg4 + ac3, 1543-cue `subrip eng` “SubtitleMe English” default=1 and `subrip rus` “SubtitleMe Russian” default=0 in both extracted tracks; source untouched. Pipeline A audio-core suite now runs `missing-dialogue-0350` and `chaotic-overlap-0130` from cached WAV fixtures through Blood `bin/audio-eval` (parallel, no LLM/Python); LLM-dependent cases were removed from the audio-core suite.

The sections below document the earlier combined-pipeline runs (Dec 26) that established the ASR/refinement/fix findings and are kept as the historical record.

## Earlier combined-pipeline dry run (superseded CLI)

```sh
./subtitleme 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' \
  --from ru --to en --dry-run \
  --work-dir .tmp/toy-real-dry
```

Defaults then: 4 samples × 30 s, native local audio (`whisper.cpp` Vulkan + `sherpa-onnx`), real DeepSeek `deepseek-chat` for context/brief/dialogue classification/translation. Wall time on the first run: ~1m25s (including full-film 16 kHz WAV extraction and VAD-only scanning; ASR/diarization/translation then run only on the four 30 s windows).

## Earlier dry-run outputs (under `.tmp/toy-real-dry/dryrun/en/`, no longer produced)

- `sample-01.mp4` … `sample-04.mp4` — 720p H.264/AAC clips with burned-in English subtitles.
- `report.html` — clips, side-by-side source/target cues, dropped lines, QA flags, generated context and brief.
- `samples.srt`, `final.json`, `context.json`, `brief.json`, `chunks/`.
- `.tmp/toy-real-dry/audio/full.wav` + `dryrun/en/vad.json` (VAD-only scan used to choose dialogue-dense windows).

The source MKV and final-output filenames were not touched.

## Chosen windows

| Sample | Start–end | Character |
|---|---|---|
| 1 | 8:16–8:46 | Jewelry-seller banter: Roma, the narrator, Natasha picking a ring |
| 2 | 35:45–36:15 | Mock fairy-tale skit: Royal Guard, Prince, Princess, Natasha |
| 3 | 54:30–55:00 | Mostly musical/wordless window; only one short dialogue cue ("in the evenings") survived ASR |
| 4 | 1:28:17–1:28:47 | Brother arrives with news about Mom and a kidnapping; talk of a wedding |

Path B sample selection uses VAD speech density; singing is speech-like to VAD, so a musical window can be selected. The report reflects what was actually found.

## Generated context quality

The automatic source-context pass read only the sampled cues (34 in the latest run) and still produced a useful, cautious context:

- premise: former paratroopers/street banter around Sergei selling jewelry, a mock fairy-tale skit, and a brother arriving with news;
- characters identified: Sergei (supporting, male, rough army/prison slang), Narrator (supporting, loud, slangy), Roma, Natasha (major, dry/practical), Princess, Prince, Royal guard, Brother (supporting, rapid/exclamatory), Mother;
- speaker clusters from separate clips (e.g. `SPEAKER_00_s1`, `SPEAKER_01_s2`, `UNKNOWN_s2`) were mapped to characters, with notes that clusters are unreliable in places;
- glossary (8 entries) and translation notes (7 entries) covered name transliteration, formal/informal handling, the fairy-tale register shift, profanity strength, and the brother's rapid overlapping speech.

The target brief (English) locked name renderings, the mock-storybook tone for the skit, Natasha's clipped voice, and instructions not to over-formalize Sergei or intensify profanity.

## Translation samples (real DeepSeek output, latest run)

Pairs from `final.json` / `samples.srt`:

- `, Рома, вот это человечище.` → `Roma, now that's a real man.`
- `Два раза грабили, спину утюгом жгли, а он, сука, живой этот пионер.` → `Robbed twice, had his back burned with an iron, and the bastard's still alive, this pioneer.`
- `Белое дело. Мы с ним вместе всю десантуру от звонка до звонка.` → `Clean business. Him and me did the whole paratroopers stretch from the first bell to the last.`
- `Борзый. Да чего он еще с нами борзеть-то? Давай, Сергеич, выкладывай, что там у тебя?` → `Borzoy. Why's he still acting cocky with us? Come on, Sergeich, show us what you've got.`
- `Какая разница, дочь моя. Все чисто, белую, чек дадут.` → `What's the difference, my daughter. It's clean, they'll give you a receipt.`
- `Ну, тут гравировка, дорогому мужу на юбилей.` → `Well, this one's engraved — for a dear husband's anniversary.`

(The dry-run context now comes from 34 cues after cue merging; the report, `sample-*.mp4` and `final.json` in `.tmp/toy-real-dry/dryrun/en/` were regenerated with the improved cue builder.)

## Observations / issues found

- Whisper large-v3 on Vulkan transcribes Russian accurately and quickly on the 30 s windows.
- Token grouping needed a fix to avoid mid-word splits (`см` / `ешная`); the current builder only splits at real word boundaries, sentence ends, pauses, or hard width limits. A second pass merges lowercase/clause-continuation cues back into the previous cue when width/duration allow (e.g. `Какая разница,` + `дочь моя.`).
- Short fragments can still occur around pauses, e.g. `...will deal with you` / `real quick.` in the fairy-tale skit (the merged line would exceed the width cap).
- Diarization on a real 20 s film clip with several similar male voices merged everyone into one cluster at threshold 0.5 (0.25 split into 2 overlapping clusters). Quality of speaker attribution is best-effort; character context still succeeded from dialogue contents.
- Sample 3 is nearly empty; better preview-window selection could down-rank continuous singing/music windows using audio tags on candidate windows.
- The dry-run context is sample-scoped; the full run builds context from the complete dialogue and may name more characters or refine importance.

## Real DeepSeek smoke checks

- Synthetic 14 s MKV with embedded English subtitles, target Russian (`--to ru`): produced three natural Russian cues (e.g. `Добрый вечер. Нам нужно поговорить о том, что произошло вчера.`) and a verified MKV copy.
- Synthetic dry run target Chinese Simplified (`--to zh-Hans`): produced Chinese cues, burned them in with `Noto Sans CJK SC`, and rendered correctly (22-column CJK wrapping).
- Invalid-key request to `https://api.deepseek.com`: Blood `pkg/http` reached the API and parsed the 401 JSON message, verifying DNS/TLS/error handling.

## Full toy-film run (v2)

Command (reusing cached analysis / ASR windows when present):

```sh
./subtitleme 'golden/Gor`ko_2013_BDRip_by_Dalemake.mkv' --from ru --to en --work-dir .tmp/toy-real-full
```

Outputs in repo root:

- `Gor`ko_2013_BDRip_by_Dalemake.en.srt` — 1365 cues, no empty translations.
- `Gor`ko_2013_BDRip_by_Dalemake.en.mkv` — video + AC3 + `subrip` `eng` track "SubtitleMe English"; verified; source MKV untouched.

### The 3:50–4:20 issue

The first full run fed the entire 100-minute WAV to whisper.cpp once. It took ~10 min and degenerated into a loop ("А, да. Чуть-чуть." repeated hundreds of times) for long stretches, so real dialogue around 3:50–4:20 disappeared. Fixes:

1. **VAD-windowed chunked ASR**: 633 speech regions → 416 non-overlapping windows (≤27 s + small padding), each transcribed and cached separately; timestamps offset while merging. The loop is gone and 3:50–4:20 is restored.
2. **No second VAD filter on chunked tokens**: edge tokens were being dropped (e.g. `Таня` → `аня`), which also caused cross-window cue merges.
3. **Repetition-loop guard** (normalized line ≥4 times within 3 min or ≥8 times overall) and smaller classifier batches with split-on-truncation.
4. **Map-reduce context**: 12k-char sections → concise per-section JSON → global synthesis (fallback: sectioned JSON). The full context (16.3 KB, 25 characters) is synthesized from 6 sections; the target brief is 10.9 KB.

Result around 3:50–4:20 in the final SRT:

```
51  00:03:50,234 --> 00:03:52,234  Tanya, get me a Russian diamond.
52  00:03:52,774 --> 00:03:54,774  I thought we were having champagne today.
53  00:03:55,474 --> 00:03:56,474  You thought wrong.
54  00:03:56,894 --> 00:03:57,894  Exactly!
55  00:03:57,894 --> 00:03:58,884  We have to drink to the occasion right away!
56  00:03:58,914 --> 00:04:00,934  Just a little! Yeah.
57  00:04:01,874 --> 00:04:02,874  Take off your glasses, I'm telling you.
```

Dropped cues on the final run: 162 — 127 song, 18 sign, 13 hallucination, 4 SDH. Top repeated target line: "hello." ×4. A sung phrase can still be glued to adjacent spoken dialogue (e.g. "Natalie, ease my sorrows. Dad, what is this nonsense, tell me?"); that is a known limitation of text-only filtering.

Timings on this machine: cold analysis ~9 min (VAD + diarization + tagging; cached after), chunked ASR ~13 min for 416 windows (~4569 s audio), LLM context/brief/translation + mux ~3 min. Reruns with cached artifacts skip completed windows/chunks. See `docs/development.md` for details and remaining improvements (persistent Whisper context, diarization tuning, VAD recall fallback).
