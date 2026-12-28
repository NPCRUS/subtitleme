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
- **Reference typo cleanup:** obvious reference typos/spacing were fixed without touching meaning
  (`егодня`→`сегодня`, `таке`→`такие`, `взобиралась`→`взобралась`, `Вообщем`→`В общем`,
  `чтоли`→`что ли`, `небыло`→`не было`, `причем`→`при чём`, `прийдут`→`придут`, `Та`→`Там`,
  `Ромен`→`Ромин`, etc.).
- **Fixture:** 1,198 golden dialogue cues / 6,688 words.

## Score

- **Primary score:** `% of golden dialogue words matched at the right time` (within ±2.5 s),
  normalized lowercase / `ё→е` / punctuation stripped. Matching compares the first **4 characters**
  of normalized tokens so Russian inflections (`Здоров`/`Здорово`, `Сергеич`/`Сергеевич`,
  `выжил`/`выжила`) do not count as errors; one-to-one greedy nearest-time matching avoids
  double-counting repeated words. Canonical equivalents are folded before matching: colloquial
  spellings (`че`/`чо` → `что`, `чтоли` → `что ли`, `вообщем` → `в общем`, `небыло` → `не было`,
  `както` → `как то`, `причем` → `при чем`), character/short-name forms (`Рома`/`Ромка`/`Ромик`...
  → `Ром`, `Папа`→`Пап`, `мама` forms, `дядя` forms, `Лёха` forms, `Толя` forms),
  `Алё`/`Алло`, and `Здрасте`/`Здравствуйте`.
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

# score only a time range, optionally shifting clip-relative candidate times to film time
./bin/golden-eval tests/golden/gorko.ru.json clip.srt --from-ms 2292000 --to-ms 2352000 --candidate-offset-ms 2292000
```

Console output contains the score/status, every `MISSING` / `WRONG` / `PARTIAL` golden cue with
expected text, nearby candidate text and missing normalized words, plus the first 40 extra cues.
The report file contains the complete mismatch list and all extra cues.

Baseline after Phase 0 golden cleanup on the existing final SRT: **86.6% RED**
(5,796 / 6,688 golden words). Fresh full `generate` after Phase 1/2 Whisper (VAD fallback + loop
guard, 1,589 cues; `.tmp/golden-full/out.ru.srt`): **87.0% RED** (5,825 / 6,688; MISSING cues
44→22, extra cues 199). GigaAM v4 CTC hybrid is now the default `generate` engine (1,690 cues;
`.tmp/giga-hybrid/out.ru.srt`): **90.4% GREEN** (6,048 / 6,688; PARTIAL 331, WRONG 42, MISSING 19,
extra cues 282). `scripts/golden.sh` is intentionally not part of `blood test` or
`scripts/pipeline-a-tests.sh`.
