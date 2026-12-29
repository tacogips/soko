# s3xml implementation

Implements `design.md` for the offline S3 client XML codec (Odin `dev-2026-12`, core library only, no transport).

## Verification

Run `mise run test:s3xml` for the native tests and the controls of the replay,
and `mise exec -- bin/raven verify odin/s3xml` for the 35 Lean theorems, the
Quint model and its replays. The model has 17 right runs and 12 wrong ones,
1,000 sampled histories and a complete TLC search. `replay/` drives
`machine_step` and `parse_document` with 300 generated and 17 checked-in
traces.

The parser keeps ownership of partially built documents until success,
including allocation failures.

## Files

| File | Role |
| --- | --- |
| `types.odin` | Limits, `Failure`, `Outcome`, `S3_Error`, result types, `destroy_*` |
| `machine.odin` | Pure document-phase state machine (modelled in `parser.qnt`) |
| `chars.odin` | UTF-8/XML char validation, `parse_unsigned`, URL decode, escape writer |
| `parser.odin` | Bounded non-recursive scanner → flat node arena (`Document`) |
| `decode.odin` | `parse_list_objects_v2`, `parse_list_buckets`, `parse_delete_objects`, `parse_copy_object`, `parse_create_multipart`, `parse_complete_multipart`, `parse_error` |
| `encode.odin` | `encode_delete_objects_request`, `encode_complete_multipart_request` |
| `codec_test.odin`, `machine_test.odin`, `regress_test.odin`, `itf_replay_test.odin`, `limits_test.odin`, `pagination_test.odin`, `proof_model_test.odin` | Offline tests (no network, no sockets) |
| `proofs/Verified.lean` | Standalone Lean proofs of pure algorithms |
| `parser.qnt` | Quint model of the phase machine |
| `replay/` | Replays traces of the model on the machine and on `parse_document` |


## API summary

Every decoder: `parse_X(status: u16, body: string, allocator := context.allocator) -> (result, Outcome)`.

- `Outcome.kind` is `Success`, `Service_Error` or `Local_Failure`. The
  `Failure` enum carries the local reason: Malformed, Wrong_Shape, Overflow,
  Limit, Invalid_Argument or Allocation.
- Result strings point into one `backing` allocation; record slices are separate
  allocations. Destroy once with `destroy_*(&r, allocator)`. A `Service_Error`
  needs `destroy_outcome(&o, allocator)`.
- Failure returns a zero result. Allocation failure never allocates an error message.
- A root `Error` becomes `Service_Error` for every operation and status,
  including embedded errors on HTTP 200. Missing `Code` is a local failure.
  Non-2xx without an `Error` root is a local `Wrong_Shape`, never success.
- `parse_complete_multipart` applies the Rust compatibility mapping: Malformed,
  Wrong_Shape and Overflow become `Service_Error{status, "InvalidResponse",
  "invalid completion XML"}` with static strings. Limit and Allocation stay local.
- Encoders return an owned `[]u8` (`delete(xml, allocator)`). Output is measured first with
  a counting writer, so each encode allocates exactly once. The output cap is
  16 MiB inclusive.
- `parse_unsigned`, `decimal_u16/u32/u64` and `url_decode_in_place` are exposed for
  boundary testing.

## Design decisions beyond `design.md`

- **Namespaces.** An element matches a protocol name iff its expanded
  namespace URI equals the root's URI and its local name matches exactly.
  Bindings are restored on close. Attribute prefixes must be bound. `xmlns:xml`,
  `xmlns:xmlns` and empty prefixed bindings are rejected. Duplicate attributes
  are rejected both by raw and by expanded name.
- **Extra limit:** at most 128 namespace declarations in scope (`MAX_NS_BINDINGS`),
  so prefix lookup stays bounded. This is another Odin-only limit beside the
  16 MiB and 64-attribute caps.
- **Declaration.** `version="1.0"` is required. `encoding` is accepted only as
  UTF-8 (case-insensitive), and `standalone` as yes/no, in spec order. Any other
  pseudo-attribute is rejected.
- **Comments and PIs** are accepted anywhere. `--` inside a comment, a PI
  target `xml`, `]]>` in text, `<` in attribute values and every `<!…` other
  than comments and CDATA (DTD, ENTITY, …) are rejected, including inside ignored subtrees.
- **Text storage.** Only text of in-namespace leaf elements is stored. Foreign
  subtrees store nothing. A container's early text is retracted when its first child opens
  and recorded only as a "mixed" flag, which is checked wherever a node is used
  as a container. The result backing is a copy of the stored text, so it is at
  most the input size.
- **Two-pass extraction.** Pass 1 validates the shape and applies
  `EncodingType=url` once, in place, in private scratch. Then the backing and
  the record slices are allocated. Pass 2 fills the records and cannot fail
  except by allocation. All frees happen on every exit path.
- **Numeric failures.** Syntax errors are `Malformed`. Valid digits above the
  maximum are `Overflow`.
- **Encoders** escape `& < > " '` by named reference and CR as `&#13;`. Tab and LF
  are emitted raw, as in Rust. Strings are validated as UTF-8 / XML 1.0 characters before any
  output, and violations are `Invalid_Argument`. Count limits are 1–1000 keys and
  1–10 000 parts, and part ETags must be nonempty.

## Rust fixture coverage

Literal inputs come from `sigv4_and_xml.rs` (shapes round trip, bucket text
with 猫 and controls, Delete and Complete bytes), `audit_regressions.rs`
(URL decoding fixture, SlowDown on 200, node limit), the soko-client and Bukko
pagination cases (empty truncated page, unsorted pages, unusual flag/token
combinations pass through unchanged) and the mock-transport error shapes. Cases
marked `ODIN-EXTRA` in the test file are additional: late EncodingType, double
encoding, namespaces, invalid bytes, limit boundaries, input overwrite after
return, allocation-failure sweep with a tracking allocator (leaks and partial
results), and exhaustive machine conformance.

Not ported (server-only): request parsers and response generators for the
server direction, `parse_head_error`, `encode_error_xml`.

## Verification scope (reported separately)

**Model coverage (Quint + Odin conformance test).**
`machine_matches_reference_model_exhaustively` compares `machine.odin` with an
independent transcription of `parser.qnt` (depth 2, nodes 3) for every event
sequence up to length 5 (about 270 000), checking phase, depth, nodes and verdict
after each step and the `safe` invariant. It covers phases, bounded stack,
counts, declaration eligibility, absorbing failure and Error-root exclusion
from success. It excludes lexical correctness, UTF-8, entities, namespaces,
typed shapes and memory safety. `itf_replay_embedded_traces` replays traces
derived by hand.

`replay/` replays the traces of Quint. Each event is one `machine_step`, and the
text of all events so far goes to `parse_document` with the limits of the model
(`max_depth` 2, `max_nodes` 3). The failure, the verdict and the number of nodes
must be those of the model. The document of a failed trace is mostly cut as
well, so a parser that misses the error can still answer `Malformed`;
`crossed_run` and `limits_test.odin` cover crossed tags for that reason.

`max_depth` and `max_nodes` of `parse_document` are optional and can only lower
the limits. They are clamped because `Parser.stack` has `MAX_DEPTH` places.

**Proof scope (Lean).** `Verified.lean` proves the digit-guard equivalence, exact
representability of the guarded digit fold, inversion of escaping by a
single-pass reference decoder relation, functionality of that relation
(`xmlDec_unique`), prefix-freeness of the six spellings and non-growth of URL decoding. These are models of the pure
functions over `Nat`, with no sorry, admit, axioms or FFI. They do not prove
the Odin source. The digit step itself is proved on the shipped code, in
`odin/decimal/proofs/Reading.lean`. The loops, escaping and URL decoding are
compared with the Lean definitions on every input of a small set in
`proof_model_test.odin`.
