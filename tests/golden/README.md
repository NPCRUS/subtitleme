# Golden benchmark — final Russian dialogue SRT vs HQCLUB reference

This is a standalone **benchmark**, not a normal `blood test` test. It scores the final
`generate` source-language SRT (all post-processing included: dialogue-only filtering,
source glossary, proofreading, focused repair) against a cleaned human-made reference
for the toy film *Gorko. (2013)*.

- **Reference:** `gorko.ru.json` is derived from `Gorko. (2013) BDRip от HQCLUB.srt`.
- **Dialogue-only cleanup:** song lyrics and on-screen text/signs were removed (60 reference cues:
  «Натали»/«Водочку льём», «Уведи меня в ночь»/«Енисей», «Ты меня на рассвете разбудишь»,
  «В старом парке пахнет хвойной тишиной»/«Натали», «Самый-самый-самый человек дорогой»,
  «Нам-пам-пам-парам»/«Привет с большого бодуна», ZAGS registry document text).
  `Да!\nНа следующее утро!` was trimmed to the spoken `Да!`.
  Shouts and chants (`Горько!`, `Наташа!`, `Боря!`, police commands) remain golden dialogue.
  Reference ends at 1:35:17; post-1:35 credits/blooper dialogue is reported as **extra**, not golden.
- **Fixture:** 1,198 golden dialogue cues / 6,670 words.

## Score

- **Primary score:** `% of golden dialogue words matched at the right time` (within ±2.5 s),
  normalized lowercase / `ё→е` / punctuation stripped. Matching compares the first **4 characters**
  of normalized tokens so Russian inflections (`Здоров`/`Здорово`, `Сергеич`/`Сергеевич`,
  `выжил`/`выжила`) do not count as errors; one-to-one greedy nearest-time matching avoids
  double-counting repeated words.
- **Threshold:** **≥ 90.0% = GREEN (exit 0)**, below = **RED (exit 1)**. `threshold_pm` lives in
  `gorko.ru.json` (`900` = 900‰).
- **Extras:** extra/incorrect candidate words and extra candidate cues (0 matched words) are
  reported separately and do not change the pass percentage.

## Run

```sh
# score the current final SRT (default: Gor`ko_2013_BDRip_by_Dalemake.ru.srt)
scripts/golden.sh

# score a specific final SRT
scripts/golden.sh --srt path/to/final.srt

# run full final generate first (all post-processing, needs .env DeepSeek key) then score
scripts/golden.sh --generate
scripts/golden.sh --generate --work-dir .tmp/toy-new/work --refresh-refine

# save full report elsewhere (default .tmp/golden/report.txt)
scripts/golden.sh --report .tmp/golden/report.txt
```

`bin/golden-eval` is built automatically by the script if missing (also by `scripts/bootstrap.sh`).
The standalone scorer can also be called directly:

```sh
./bin/golden-eval tests/golden/gorko.ru.json 'Gor`ko_2013_BDRip_by_Dalemake.ru.srt' --report .tmp/golden/report.txt
```

Console output contains the score/status, every `MISSING` / `WRONG` / `PARTIAL` golden cue with
expected text, nearby candidate text and missing normalized words, plus the first 40 extra cues.
The report file contains the complete mismatch list and all extra cues.

Current baseline on the existing final SRT: **85.4% RED** (5,701 / 6,670 golden words), before any
extraction improvements. `scripts/golden.sh` is intentionally not part of `blood test` or
`scripts/pipeline-a-tests.sh`.
