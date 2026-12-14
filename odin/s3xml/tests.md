# s3xml tests

## Verification

Run `mise run test:s3xml`. The coordinator verified 42 native tests and
35 Lean theorems through Raven. Quint sampled 1,000 histories at depth 60.
The gate requires 100 generated ITF traces and replays them through the
Odin phase machine. The run log is `.raven/xml-real-itf.log`.

The ITF reader accepts decimal JSON integers and tagged `#bigint` values
for counters and stack names. The embedded examples use escaped format
braces. Missing generated traces fail the gate. The parser keeps ownership
of partially built documents until success, including allocation failures.

| Item | Change | Test |
| --- | --- | --- |
| Lean uniqueness | `xmlDec_unique`, `esc_decode_unique`; heading says bases 10 and 16 | `lean odin/s3xml/proofs/Verified.lean` |
| Quint replay | embedded hand-derived ITF traces always replayed; real traces from `.raven/s3xml-itf` replayed when present | `itf_replay_embedded_traces`, `itf_replay_quint_traces` |
| `safe` parity | `r.rk >= 0` in the `Open` phase | `machine_matches_reference_model_exhaustively` |
| Bukko fixture | 3/3/1 prefixed and 3/3/2 (8 entries) empty-prefix pages | `bukko_paginated_list_prefix_fixture` |

Round-2 changes, one per review finding:

| Finding | Change | Test |
| --- | --- | --- |
| F1 | `container` rejects non-whitespace text in childless containers | `childless_container_text_rejected` |
| F2 | public `parse_error(status, body, allocator)` | `standalone_error_parsing`, `mixed_content_minimized` |
| F3 | PI target must be followed by whitespace or `?>` | `processing_instruction_grammar` |
| F4 | Lean `ref_guard_dec` / `ref_guard_hex` (omega); machine test checks init and `nodes >= 1` | `machine_matches_reference_model_exhaustively` |
| F5 | 128/129 namespace bindings, exact `MAX_BYTES` encoder output, alloc sweeps for the other decoders, `parse_error` and the multipart encoder, DTD/XML 1.1/declaration rejection in all decoders | `namespace_binding_limit`, `encode_output_cap_inclusive`, `allocation_failure_sweep_other_decoders`, `prologue_rejections_all_decoders` |
| F6 | status text in `design.md`, `implementation.md`, this file | n/a |

Minimized regressions for mixed content, processing instructions and
standalone error parsing live in `regress_test.odin`.

## Existing tests (by kind)

**Rust-fixture tests** (`codec_test.odin`): `list_round_trip_fields`,
`list_url_decoding_audit_fixture`, `list_pagination_pages_pass_through`,
`list_japanese_entities_cdata`, `list_buckets_and_errors`,
`embedded_errors_on_200`, `delete_copy_create_results`,
`complete_multipart_compat`, `encode_delete_bytes`, `encode_complete_bytes`.

**Boundary tests**: `decimal_boundaries`, `list_size_u64_boundaries`,
`depth_limits`, `node_limits`, `attribute_limits`, `byte_limit_inclusive`,
`encode_output_cap`, `machine_limit_boundaries`.

**Structure and rejection**: `structure_rejections` (DTD and entity
declarations, invalid structure), `invalid_bytes_and_characters`,
`ignored_branches_are_validated`, `namespaces_bare_default_prefixed`,
`machine_declaration_and_root_rules`, `list_required_fields_and_numbers`,
`list_encoding_type_order_and_modes`.

**Differential**: `machine_matches_reference_model_exhaustively` compares
`machine.odin` with an independent transcription of `parser.qnt` for every
event sequence up to length 5; `itf_replay_embedded_traces` and
`itf_replay_quint_traces` replay ITF traces. `machine_failure_is_absorbing` is a focused
check on the same machine. `encode_round_trips_through_decoder_text_rules`
checks that encoder output decodes back to the input text.

**Allocation and ownership**: `allocation_failure_sweep_no_leaks_no_partial`
and `encoder_allocation_failure` use a tracking allocator that fails the Nth
allocation. `result_does_not_alias_input` overwrites the input after return.

**Integration**: no sockets and no transport. The fixtures exercise the
decoders and encoders end to end on whole bodies.

## Limitations

- Expected values in the tests were derived by hand. A failing test can mean a
  wrong expectation, not only a wrong implementation. Check each against the
  Rust source (`.raven/soko-baseline/crates`) before changing the code.
- The differential test checks the machine against a hand transcription of
  the Quint model. Embedded ITF traces are hand-derived; a real `quint run`
  trace is replayed only after the generation command has been run.
- The allocation sweep covers allocator failure only, not other resource
  failures.
- The Lean proofs cover `Nat` models of the pure functions, not the Odin
  source. The Quint model covers phases, depth and counts, declaration
  eligibility, absorbing failure and Error-root exclusion. It does not cover
  lexing or memory safety.
- No fuzzing was run. The tests use no random inputs.
