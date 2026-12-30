# s3xml tests

## Verification

Run `mise run test:s3xml` for the native tests and the controls of the replay,
and `mise exec -- bin/raven verify odin/s3xml` for the 35 Lean theorems, the
Quint model and its replays. The model has 17 right runs and 12 wrong ones,
1,000 sampled histories and a complete TLC search. `replay/` drives
`machine_step` and `parse_document` with 300 generated and 17 checked-in
traces.

The parser keeps ownership of partially built documents until success,
including allocation failures.

| Item | Change | Test |
| --- | --- | --- |
| Lean uniqueness | `xmlDec_unique`, `esc_decode_unique`; heading says bases 10 and 16 | `lean odin/s3xml/proofs/Verified.lean` |
| Quint replay | embedded traces derived by hand; traces of Quint in `replay/` | `itf_replay_embedded_traces`, `checked_in_traces_and_prefixes_agree`, `traces_cover_the_model` |
| Controls of the replay | 9 cases with 8 wrong executors, 10 changed values, 12 damaged traces and 5 texts that are no trace | `wrong_executors_are_caught`, `changed_expectations_are_caught`, `damaged_traces_are_refused` |
| Limits of `parse_document` | met, exceeded, clamped, default; crossed tags | `limits_test.odin` |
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
`list_buckets_in_pages` (not from Rust: each sign of an incomplete list),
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
event sequence up to length 5; `itf_replay_embedded_traces` and the runner in
`replay/` replay ITF traces. `machine_failure_is_absorbing` is a focused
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
  Rust source (`$(raven home)/soko-baseline/crates`) before changing the code.
- The differential test checks the machine against a hand transcription of
  the Quint model. The embedded ITF traces are derived by hand; the runner replays
  the traces of Quint.
- The allocation sweep covers allocator failure only, not other resource
  failures.
- The Lean proofs in this package cover `Nat` models of the pure functions, not
  the Odin source. The digit step is proved on the shipped code in `odin/decimal`,
  and `proof_model_test.odin` compares the rest with the models on small sets. The Quint model covers phases, depth and counts, declaration
  eligibility, absorbing failure and Error-root exclusion. It does not cover
  lexing or memory safety.
- No fuzzing was run. The tests use no random inputs.
