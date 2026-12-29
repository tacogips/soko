# Signed header text, and one streaming hash

Batch 11 of the Soko completion plan. Status: implemented.

## Problem

| Place | Today | Risk |
| --- | --- | --- |
| `sigv4.put_collapsed`, which writes a header value into the canonical request | one test vector and 400 random heads | A wrong blank gives a wrong signature. No proof |
| `sigv4.eq_fold` and `strings.to_lower`, two rules for the case of a name | agree by reading | If they differ, a signed name gets an empty line, and the signature is refused |
| The header part of the canonical request | two examples, random heads | Not proved: that the order of different names does not count, and that the text fixes what is signed |
| SHA-256 by pieces | `core:crypto/sha2` used directly in `files.odin`, `multipart.odin`, `partial_id.odin` and `resume.odin` of `s3`; `sigv4.sha256` takes whole texts only | Several copies of the same steps |

No wrong result of the shipped code is known, and none may change: same signatures, same resume files, same errors.

## Code

**`odin/sigv4/fold`**, a new pure package for Raven's core fragment. No allocation, no strings.

```odin
lower :: proc(c: u8) -> u8                       // capitals of ASCII only
Blanks :: struct { started, owed: bool }         // zero is the start of a value
Step   :: struct { next: Blanks, space, keep: bool }
blank_byte :: proc(s: Blanks, c: u8) -> Step     // write one space if `space`, then c if `keep`
```

**Callers in `odin/sigv4/sign.odin`.** Names and signatures stay.

- `put_collapsed`: its loop, around `blank_byte`. The writes and the sticky error of `Buf` are as today.
- `eq_fold`: compares `fold.lower` of both bytes.
- `strings.to_lower` in `sign_impl` stays. Names are tokens there, thus ASCII. A test ties it to `fold.lower`.

**`odin/sigv4/hash.odin`**, new and additive.

```odin
Sha256 :: struct { state: sha2.Context_256 }     // no allocation; may be copied
sha256_init   :: proc(h: ^Sha256)
sha256_update :: proc(h: ^Sha256, data: []byte)  // borrows data for the call; empty is allowed
sha256_final  :: proc(h: ^Sha256) -> Digest      // clears h; call sha256_init before using it again
```

- `update` or `final` without `init`, or after `final`, stops the program, as `core:crypto/sha2` does. This is a mistake of the program, not an input error; the comment says so.
- One value belongs to one thread at a time. There is no failure path.
- `sha256` calls these three. The four files of `s3` use them and no longer import `core:crypto/sha2`.
- `objectfs` keeps its own use of the core hash, because it must not depend on the S3 side.

## Theorems

Drafted. They compile with warnings as errors, and Raven's audit finds only the three standard axioms.

**`odin/sigv4/fold/proofs/Words.lean`** imports the extraction `Fold.lean`. `write` is the loop of `put_collapsed` in Lean; `collapse` starts it with zero.

- H1 `collapse_exact`: for every text the result is its words with one space between them. `words` is written on its own: cut at every blank, forget empty pieces.
- H1 `collapse_words`, `collapse_twice`: no word is lost or made, and a second pass changes nothing.
- H1 `collapse_first`, `collapse_last`, `collapse_single`, `collapse_no_tab`: no space at either end, no two side by side, no tab.

**`odin/sigv4/fold/proofs/Block.lean`** speaks about the header lines `name:v1,v2\n`. `Signed names hs` says that the names rise strictly and are exactly the names of the headers in lower case.

- H2 `order_free`, `swap`: if each name has the same collapsed values in the same order, the names and the text are equal. So neighbours with different names may change places.
- H5 `text_fixes`: if the texts are equal, so are the names and, for each name, its values joined by commas. No value can pass for another header. It needs what `validate_headers` ensures: no colon or line feed in a name, no line feed in a value.
- `lower_exact`: the rule, and that a second pass changes nothing.

**What is about shipped code.** `lower` and `blank_byte` are extracted. The loop, the grouping by name, the commas and the sorted names are written in Lean from `canonical_request_into` and `sign_impl`. They are a model, tied to the code by the exhaustive tests below. The headers of the files say so. Two values `a` and `b` of one name and the single value `a,b` give one text; that is the protocol, and H5 does not claim more.

H3 of the plan was done in batch 10. H4 (any split gives the same digest) is tested, not proved: the hash is library code.

There is no new state machine, so no new Quint model. `raven verify` replays `sigv4.qnt`, `upload.qnt` and `resume.qnt` on the changed code.

## Tests with expected values

| Test | Expected |
| --- | --- |
| `fold_test.odin`: `lower` on all 256 bytes; `blank_byte` on the four states with space, tab, `a`, 0xA0 | a table in the test: 26 bytes change; the 16 steps |
| `put_collapsed` on every text of up to 6 bytes of space, tab, `a`, `,`, 0xC2, 0xA0 (55,987 texts) | equal to `ascii_fields` joined by one space |
| the same texts put twice | equal to once |
| `put_collapsed` with room for 0, 1, ... bytes in the allocator | `.Allocation` stays in the buffer, no leak, as before |
| `eq_fold` on all pairs of bytes; `strings.to_lower` on each token byte | true exactly if `fold.lower` agrees; equal to `fold.lower` |
| all lists of up to 4 headers from `A:1`, `a: 2  2`, `b:3`, `B:` (blank only), `a-:4` through `sign_impl` with a trace (781 lists) | names rise strictly and are those of the list plus the three added ones; the text is equal to a writer in the test made from the Lean definitions `valuesOf`, `commas` and `line` |
| the same lists, each pair of neighbours exchanged | same text and signature if the names differ. For equal names, the text changes exactly if the collapsed values differ |
| digests of `""`, `abc`, and 1,000,000 times `a` in pieces of 1, 63, 64, 65 and 4096 bytes | `e3b0c442...7852b855`, `ba7816bf...f20015ad`, `cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0` |
| H4: lengths 0 to 200, every cut in two, and every cut in three up to length 70, with empty pieces | equal to the digest of the whole text |
| a copied `Sha256` goes on alone; `init` after `final` starts again | both digests right |
| `tests/storage`: `objectfs.Digests` and `sigv4.Sha256` on lengths 0 to 260 and 1 MiB + 1, cut differently | equal |
| `download_identity`, two entries and the file name of a resumed download, for fixed input | the literals that `resume_test.odin` had before the change, so that parts left by an older version are still found |
| `stage_sha256` on a file of more than 2 MiB | every block counts, one question to `cancel` for each 1 MiB, `File_Io` for a short file. A mutation control showed that this was missing |
| `sha256_update` or `sha256_final` before `init`, or after `final` | the program stops |

`multipart_test.odin` keeps its own use of the core hash as the independent side. The present tests of `sigv4`, `s3` and the loopback servers, which check signatures in Python, pass unchanged. The exhaustive tests must stay under about 10 s each without optimization; divide them into several `@(test)` procedures so that they run side by side.

## Mutation controls

Once, in a scratch copy, make each mistake and record in `implementation.md` what caught it: extraction out of date, theorem (by name, after renewing the extraction) or test. Copies with different mistakes may be checked at the same time, a few at a time, each with its own output directory and a time limit.

- `blank_byte`: tab not a blank; `owed` kept after a byte; `owed` set at the start (space in front); a space for every blank (double space); the byte dropped after a space.
- `lower`: 90 to 89; 65 to 64; 32 to 31.
- `put_collapsed`: space written after the byte; the state not carried on.
- `canonical_request_into`: values in reverse order; no comma; comma after the last; the value not collapsed.
- `sign_impl`: names not sorted; a repeated name kept.
- hash: `update` skips the last byte of a piece; `final` without the last piece in `multipart.odin`; `hash_field` without the length in front of the data.

A mistake which nothing catches is a missing test or an equal program. Say which, and add the test.

## Tasks and documents

- `test:signing` also runs `odin test odin/sigv4/fold`, `-o:none -vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, output in `.raven`. No new task.
- `verify:packages`: a line for `odin/sigv4/fold` which forbids `odin/s3`, `odin/s3xml`, `odin/objectfs`, `odin/publish` and the HTTP package. It also fails if a file of `odin/s3` that is not a test imports `core:crypto/sha2`. The list of such files is taken first and then tested: `! grep` does not stop a script under `set -e`.
- `raven.json` needs no entry. `raven verify --list` shows extraction, definitions, vectors and two proofs for `odin/sigv4/fold`, 0 unresolved.
- Bring up to date: `ODIN-MIGRATION.md` (one row), `ODIN-PACKAGES.md` (the new package; the command list there also lacks `odin/s3/progress`), `docs/migration/ravenuse-soko.md`, `design.md`, `implementation.md` and `tests.md` of `sigv4` (they give 49 and 50 native tests; count again), and the lines about "no incremental SHA-256" in `implementation.md` of `s3`. The scope notes in `Encoding.lean` and `Sort.lean` name the new proofs.

## Not covered

- Percent encoding and the order of the query stay models with their present tests. So does the merge sort: its result on names is tested, not proved.
- SHA-256 and HMAC are library code.
- Raven's translation, the Odin compiler and Lean are trusted, as everywhere in this project.
