# Numbers, byte ranges and dates, proved on the shipped code

Batch 10 of the Soko completion plan. Status: implemented.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `s3.parse_u64_dec`, `s3xml.parse_unsigned`, the character references of `s3xml` | three copies of one overflow guard; the Lean files speak about copies written by hand | A change of the Odin code is noticed only by a few hand vectors. That a number too large is always refused is not proved for `s3` |
| `s3.resolve_range`, `objectfs.range_select` | proved for hand-written models; the exact result of an open range is missing | A wrong last byte asks for or returns the wrong range |
| `s3.parse_content_range` | hand vectors | It decides whether the bytes of an answer belong where they are written |
| `s3.days_from_civil`, `weekday_of`, `year_of_unix`, `sigv4.civil_from_days` | tested against `core:time` or vectors, no proof | A wrong date makes a wrong signature or `Last-Modified` |

No wrong result of the shipped code is known, and none may change.

## Code

Two new pure packages, extracted by Raven's core fragment. Both drafts are accepted by `raven ir check` and `odin check -vet`. Neither allocates, reads a clock or sees a string.

**`odin/decimal`**

```odin
Number :: struct { value: u64, ok: bool }
append_digit :: proc(n, d, base, most: u64) -> Number   // n * base + d if that is at most `most`; base > 0
Phase  :: enum u8 { First, Last, Total, Bad }
Bounds :: struct { phase: Phase, some: bool, first, last, total: u64 }   // zero is the start
bounds_byte :: proc(b: Bounds, c: u8) -> Bounds         // one byte of `first-last/total`
bounds_ok   :: proc(b: Bounds) -> bool                  // the text may end here
Form :: enum u8 { Closed, Open, Suffix }
Span :: struct { first, last: u64, ok: bool }
resolve :: proc(form: Form, first, last, count, size: u64) -> Span
```

**`odin/calendar`**

```odin
Date :: struct { year, month, day: i64 }
is_leap, days_in_month, days_from_date, date_from_days, weekday
// steps of the two conversions: era_of_year, era_of_day, year_start, month_start,
// year_of, month_of, date_in_era, date_in_year
```

(The extracted parameters are written one by one, as in the draft.) The formulas are those of today, cut into small procedures so that each has a short lemma.

**Callers.** Every exported name, signature, calling convention and result stays.

| Procedure | Becomes |
| --- | --- |
| `s3.parse_u64_dec` | its loop and digit test, around `append_digit(v, d, 10, max(u64))` |
| `s3.resolve_range` | `validate_range_spec` first (`Invalid_Input`), then `resolve`; not `ok` is `Invalid_Range`; `length` is `last - first + 1` |
| `s3.parse_content_range` | trims, checks `bytes` and one space as today, then `bounds_byte` for each byte and `bounds_ok` |
| `s3.is_leap`, `days_in_month`, `days_from_civil`, `weekday_of`, `year_of_unix`; `sigv4.civil_from_days` | wrappers around `calendar` |
| `s3xml.parse_unsigned` | its loop, around `append_digit(.., 10, max)`; `Syntax` and `Overflow` are told apart as today |
| `s3xml.decode_reference` | its loop, around `append_digit(.., base, 0x10FFFF)`, value in `u64` |
| `objectfs.range_select` | `resolve(.Closed, ..)` |

`contextless` wrappers set `context = {}` once, outside the loop, as in `status.odin`. Nothing is owned or allocated, and there is no new failure path.

## Theorems

`raven verify` extracts `Decimal.lean` and `Calendar.lean` into `proofs/` beside each package, compares them with the source and checks its own vectors. The proofs beside them are drafted and compile with only the standard axioms.

**`odin/decimal/proofs/Reading.lean`**

- N1 `append_digit_exact`: for every base above 0 and every maximum, `ok` holds exactly if `n * base + d <= most` over the natural numbers, the value is then that sum, and nothing wraps.
- N2 `number_exact` (T1): the loop over digits returns the value of the text if that is at most the maximum, and refuses it otherwise.
- N3 `resolve_open`, `resolve_closed`, `resolve_suffix` (T2): for every input either the exact first and last byte, or a refusal, and when.
- N4 `content_range_exact` (T3): a text is accepted with the numbers x, y, z **if and only if** it is digits, `-`, digits, `/`, digits, with these values, and x <= y < z.

`number` and `run` are the callers' loops written in Lean around the extracted step. That the Odin loops do the same is shown by the exhaustive tests below, not proved. The empty text, the digit test, the word `bytes` and the outer blanks are tested only.

**`odin/calendar/proofs/Dates.lean`**

- D1 `next_number`, `next_real`, `epoch` (no Odin code): with the calendar rule written down on its own (`next`: the next day, month or year, by month length and leap rule), the day number grows by one each day, and 1970-01-01 is 0. This fixes the meaning of a day number without using the formula.
- D2 `days_exact`, `is_leap_exact`, `days_in_month_exact`, `weekday_exact`: the extracted code computes these numbers without a wrap.
- D3 `date_of_days` (T4): a date that exists, in the years -2^38 to 2^38, comes back from its day number.
- D4 `days_of_date` (T4): every day from -2^46 to 2^46 has a date that exists, with this day number.

The weekday follows from the day number: `(days + 4) mod 7`, and day 0 was a Thursday. H3 of batch 11 is D3 and D4.

**Cost.** Raven's audit replays each theorem twice, but most of its time goes into looking up the axioms of every constant that every declaration uses, and it audits imported project files again. Each call of `omega` makes a declaration of its own, with 60 to 90 such uses. So the proof is one file, bounds are proved together, and the twelve months are a table that the kernel computes. The first draft, in two files, had 30,535 uses with the repeated file; this one has 7,453. Its kernel time is 34 % of the time of the two files, and 24 % if the repeated file is counted as often as the audit checked it. No theorem of this section is weakened for that.

There is no state machine and no Quint model in this batch. The present models are replayed on the changed code by `raven verify`.

## Tests with expected values

`odin/decimal/decimal_test.odin`, `odin/calendar/calendar_test.odin` (new), and additions to the callers' tests:

| Test | Expected |
| --- | --- |
| `append_digit`: (1844674407370955161, 5, 10, max) ; the same with 6; (0, 7, 10, 5); (0x10FFF, 15, 16, 0x10FFFF); (0x11000, 0, 16, 0x10FFFF) | max(u64); refused; refused; 0x10FFFF; refused |
| `parse_u64_dec` and `s3xml.decimal_u16` on every text of up to 4 bytes of `0 1 9 + - /` and a blank | equal to an independent reader in the test, which counts with `u128`; `s3xml` also takes one leading `+` |
| `parse_content_range` on `bytes ` and every text of up to 7 bytes of `0 1 2 - / x` | equal to an independent splitter in the test, written as today's code is |
| `bytes 0-18446744073709551614/18446744073709551615`; the same with last and total larger by one | accepted; refused |
| `resolve`: open 9 of 10; open 10 of 10; closed 2 to 50 of 10; suffix 400 of 10; anything of 0 | 9 to 9; refused; 2 to 9; 0 to 9; refused |
| `resolve_range` and `range_select`, all bounds and sizes 0 to 6, and max(u64) with its two neighbours | equal to a scan or a closed form; the error is `Invalid_Input` before `Invalid_Range` |
| `&#x10FFFF;`, `&#x110000;`, `&#1114111;`, `&#1114112;`, `&#99999999999999999999;`, `&#;`, `&#xg;` | the character; malformed; the character; malformed; malformed; malformed; malformed |
| day numbers and weekdays: 0000-01-01, 0001-01-01, 1600-02-29, 1900-03-01, 1969-12-31, 1970-01-01, 1994-11-06, 2000-02-29, 2100-03-01, 9999-12-31 | -719528, -719162 (Mon), -135081 (Tue), -25508 (Thu), -1 (Wed), 0 (Thu), 9075 (Sun), 11016 (Tue), 47541 (Mon), 2932896 (Fri) |
| every day of the years -401 to 401 and 1599 to 2401, counted by a loop which knows only month lengths | both conversions and the weekday agree on each day |
| `year_of_unix`, `days_from_civil`, `civil_from_days` against a copy of today's formulas in the test, 10,000 seeded values, also negative and large | equal |

The tests of `s3`, `s3xml`, `sigv4` and `objectfs` pass unchanged.

## Mutation controls

Once, in a scratch copy, make each mistake and record in `implementation.md` which check caught it: extraction out of date, theorem (by name) or test. For the theorem, renew the extraction first.

- `append_digit`: `>=` for `>`; the test of `d > most` left out; `base` for `10` in one caller.
- `bounds_byte`: a missing number accepted; `/` accepted in `First`; the refusal of an overflow left out. `bounds_ok`: `<` for `<=`; `last <= total`.
- `resolve`: `size` for `size - 1`; `>` for `>=`; suffix without the clamp.
- calendar: 1460 to 1461, 36524 to 36525, 146096 to 146097 in `year_of`; the correction for negative numbers left out in each era; the rule of 100 or of 400 left out; `month <= 2` to `< 2`; weekday off by one.
- callers: two arguments of `resolve` exchanged; the empty text accepted; the loop ends one byte early.

Two mistakes in `decode_reference` change nothing: a maximum of 0x110000, and no test for empty digits. `is_xml_char` refuses both values after the loop.

A mistake which nothing catches is a missing test or an equal program. Say which, and add the test.

## Older proofs

`odin/s3/proofs/Verified.lean` (sections 1 to 3), `odin/s3xml/proofs/Verified.lean` (sections 1 and 2) and `rangeSelect` in `odin/objectfs/proofs/ObjectFs.lean` are models of code which is now extracted. They stay, and their headers say that they are models and where the proof on the shipped code is.

Escaping and URL decoding in `s3xml` remain models. New in `odin/s3xml/proof_model_test.odin`: `put_escaped` for each scalar from 0 to 255 that XML allows, and `url_decode_in_place` for every text of up to 4 bytes of `% + 2 F f g a`, are compared with procedures written from the Lean definitions `escChar` and `UrlDec`. The header of the Lean file names this test.

**Departure from the plan.** It wanted vector files generated from Lean. Extraction makes them needless for the new theorems: the theorem is about the translated source, and Raven checks that the translation is current and agrees with its evaluator.

## Tasks and documents

- New task `test:numbers`, in the dependencies of `test`: `odin test` of `odin/decimal` and `odin/calendar`, `-o:none -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, with outputs in `.raven`.
- `verify:packages` and `ODIN-PACKAGES.md`: a line each for `odin/decimal` and `odin/calendar`, which forbid `odin/s3`, `odin/s3xml`, `odin/sigv4`, `odin/objectfs`, `odin/publish` and the HTTP package. Both are shared leaves, like `odin/publish`.
- `raven.json` needs no entry. Check with `raven verify --list`: extraction, definitions, vectors and proof for both packages, 0 unresolved.
- Bring up to date: `ODIN-MIGRATION.md` (one row under each table), `ODIN-PACKAGES.md`, `docs/migration/ravenuse-soko.md`, and the lines about Lean, dates and "Still open" in `design.md`, `implementation.md` and `tests.md` of `s3`, `s3xml`, `sigv4` and `objectfs`. `README.md` has nothing about these parts.

## Not covered

- The text of HTTP dates, the clock time in them and the two-digit year rule: tests only.
- `core:time` is used in tests, never in the packages.
- Part plans of multipart uploads (`multipart/Upload.lean`), percent encoding and sorting in `sigv4` stay models with their present tests.
- Raven's translation, the Odin compiler and Lean are trusted, as everywhere in this project.
