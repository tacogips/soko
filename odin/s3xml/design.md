# S3 client XML codec

The implemented contract and verification scope are documented in [implementation.md](implementation.md).

## Scope and ownership

The package consumes one complete UTF-8 body and a caller-supplied status (u16), or serializes one typed request. Prioritize ListObjectsV2. Use Odin dev-2026-12 on macOS with core and OS APIs only. No transport, curl, Rust runtime, external entity lookup or runtime proof dependencies.

Sources under `$(raven home)/soko-baseline/crates/` define the division of work.

- `soko-s3-core/src/xml.rs` defines fields, defaults, escaping and wire order. `xml_tree.rs` and `types.rs` define structural limits and XML characters. Port client directions only. Server request parsing and response generation stay outside the package.
- `soko-client/src/client.rs`, `upload.rs` and `cli/common.rs` own query encoding, headers, HEAD error mapping, signing, checksums, retries and upload sequencing. Copy and Delete return raw bytes there. Expose their core result decoders here. UploadPart and Abort have no client XML body to decode.
- `$(raven home)/bukko-storage/src/storage/s3_soko.rs` owns prefix selection, storage key validation and pagination. It requests 1,000 entries, omits an empty request prefix and advances only on truncation with a present next token. Return one page unchanged, including unusual flag/token combinations. Never filter, sort or follow tokens.

Inputs and request fields are borrowed through return. Accept a caller allocator. Keep parser frames, offsets and temporary buffers private and release them on every exit. Commit one owned result with stable backing storage for all strings and slices, including error fields. The caller destroys the result once with the same allocator. Copy retained tokens before destroying a page. No aliases into input or scratch, global state or partial results on failure. Allocation failure must unwind without allocating an error message.

## Reviewed invariants

### Document and resource safety

1. Scan forward with a bounded stack. Each step consumes bytes, finishes or fails. Allow one initial XML 1.0 declaration only as the first event. Require one complete root, balanced exact qualified names and EOF. Outside the root allow XML whitespace, valid comments and processing instructions only after accounting for the optional declaration. Reject DTDs, entity declarations, malformed markup, duplicate attributes and invalid references even in ignored subtrees. Never resolve external data.
2. Count every start and empty element, including extensions. Root depth is one. Check depth ≤ 64 and total nodes ≤ 65,536 before accepting each element. Use a proposed additional 16 MiB cap per input or serialized output, inclusive, and 64 attributes per element including namespace declarations. These are Odin limits beyond Rust. Check lengths against remaining capacity before slicing, growing or multiplying counts by element size. Bound scratch by input length plus node records and active frames. Avoid recursive descent and repeated string concatenation.
3. Validate UTF-8 and XML 1.0 characters in literals, attribute values and decoded references. Permit tab, LF, CR and U+0020–D7FF, E000–FFFD, 10000–10FFFF. Decode the five predefined entities and decimal or hexadecimal references exactly once. Append text and literal CDATA in order without trimming or normalization. Reject unknown entities, surrogate values and numeric overflow.
4. Support bare names and default namespaces. Extend Rust's raw-name matching to bound prefixes. Resolve namespace declarations in scope, match protocol elements by root namespace URI and case-sensitive local name, and restore bindings on close. Reject unbound prefixes, illegal bindings and duplicate expanded attributes. Foreign extensions cannot satisfy required fields. Validate unknown subtrees fully and skip them as units.
5. Select direct children only. Recognized singleton leaves occur at most once and contain no elements. Required means present, with additional nonempty checks where specified. Preserve absent versus present-empty optionals. Containers allow formatting whitespace between children. Reject mixed non-whitespace container text and duplicate singleton containers as structural hardening. Collect repeated records in encounter order. Publish only after validating the entire document, including trailing bytes.

### ListObjectsV2

`ListBucketResult` requires Name, MaxKeys (u32) and IsTruncated (exactly `true` or `false`). Prefix defaults to empty. StartAfter, ContinuationToken and NextContinuationToken are independent optionals. Each Contents requires Key, LastModified, ETag and Size (u64). Preserve timestamp text, ETag quotes and key bytes. Flatten every direct Prefix in every CommonPrefixes in order. Missing collections are empty. Ignore extensions such as Owner and StorageClass. Never allocate from MaxKeys or trust KeyCount.

For unsigned fields accept an optional leading plus followed by one or more ASCII decimal digits as in Rust. Before incorporating digit d at accumulator a with maximum M, require `a <= (M - d) / 10`. Reject whitespace, negatives, trailing junk and overflow.

Apply EncodingType after collecting fields, independent of element order. Absent means XML decoding alone. Only `url` enables a single additional pass over Prefix, StartAfter, both tokens, object keys and common prefixes. Convert raw plus to space and each %HH pair to one byte, then require valid UTF-8. Reject incomplete or invalid escapes. Leave Name and metadata untouched. Tokens are opaque after this wire decoding. Rust's `audit_regressions.rs` explicitly expects token `c%2Fd` to become `c/d` in URL mode. Preserve literal plus, percent, slash, padding and spaces in ordinary mode. Never parse token contents or decode twice.

### Results and requests

Use distinct outcomes for typed success, S3 service error and local codec failure (malformed, wrong shape, overflow, limit or allocation). Dispatch by validated root before committing success. A root Error on any operation, including HTTP 200 Copy and Complete, carries the original status, required Code, Message defaulting to empty, optional Resource and RequestId. Preserve unknown codes. A non-2xx status cannot yield success. Malformed errors remain local failures except for the Rust completion compatibility mapping below.

| Operation | Wire contract |
| --- | --- |
| ListBuckets | ListAllMyBucketsResult requires one Buckets container. Each Bucket requires Name and CreationDate. Empty Buckets is valid. `more` is true when IsTruncated is true or either of ContinuationToken and NextContinuationToken is not empty: the list is then only a part. An IsTruncated other than true or false, or one of the three given twice, is a wrong shape. |
| DeleteObjects | Emit Delete with ordered Object/Key pairs followed by explicit Quiet in lowercase. Decode DeleteResult into Deleted/Key values and separate per-item Error records requiring Key, Code and Message. A nested Error is part of a successful batch response. |
| CopyObject | CopyObjectResult requires LastModified and ETag. Root Error takes precedence even on 200. |
| CreateMultipartUpload | InitiateMultipartUploadResult requires Bucket, Key and UploadId. Preserve the ID verbatim after XML decoding. |
| CompleteMultipartUpload | Emit CompleteMultipartUpload with ordered Part children containing decimal PartNumber (u16) then ETag. CompleteMultipartUploadResult requires nonempty ETag. Location, Bucket and Key each default to empty. Map malformed completion XML, malformed root Error or wrong shape to S3Error with supplied status, code `InvalidResponse`, message `invalid completion XML` and absent optionals. Keep resource failures local. |

Emit compact UTF-8 with no declaration or extra whitespace. Escape ampersand, angle brackets, double quote and apostrophe using their named references and CR as `&#13;`. Reject invalid input characters before publishing bytes. Apply Rust request-reader constraints at the client boundary as explicit hardening over the Rust writers. Require 1–1,000 keys or 1–10,000 parts and nonempty part ETags. Preserve duplicates and order. Upload policy belongs to the caller.

## Acceptance matrix

Use literal Rust fixture inputs and independently specified expected values or bytes in offline Odin tests. Paths below are relative to `soko-s3-core/tests/` unless qualified. Adapt server-only parser tests to a valid client response root. Label additional Odin cases separately.

| Source | Cases and required observations |
| --- | --- |
| `sigv4_and_xml.rs` / s3_xml_shapes_round_trip | Assert all list fields including `x<y`, quoted hash, size 5, `dir/` and token `x&y`. Check bucket text containing 猫, controls and punctuation. Assert full Copy and Create records. |
| `audit_regressions.rs` / xml_limits_strict_leaf_and_url_decoding | Missing prefix becomes empty, start and key become `a b/c`, tokens become `c/d` and `a/b`, prefixes become `a/`, `b/` even with false truncation. Reject nested leaves and invalid attributes. |
| `soko-client/tests/audit_client_regressions.rs` and Bukko paginated_list_prefix | Decode empty truncated then final pages independently. Simulate 3/3/1 entries under `documents/h/` and eight total with empty prefix. Assert page order, token presence and no codec-side filtering. |
| Additional list cases | Round-trip field expectations for `資料/猫 & 犬.png`, numeric references, split CDATA and URL-encoded UTF-8. Test late EncodingType, literal `+/%2F==`, encoded `%2B%252F`, absent vs empty token. Reject unknown mode, %, %GG and %FF in URL mode. |
| Additional structure and numbers | Bare, default and prefixed S3 roots agree. Test shadowed prefixes, foreign lookalikes, unbound names, mismatched closes, duplicate fields, missing metadata, invalid boolean, multiple roots and trailing junk. Test zero, maximum and maximum plus one for u32/u64 and part conversion to u16. |
| `sigv4_and_xml.rs` and `soko-client/tests/sdk_mock_transport.rs` | Compare exact Delete bytes for `a&b`, `two` with both Quiet values and Complete bytes for part 1 with quoted abc. Check mixed deleted and Denied results, quiet empty result, CR escaping, forbidden characters, empty ETag and count boundaries. |
| `sigv4_and_xml.rs`, `audit_regressions.rs`, `soko-client/tests/sdk_mock_transport.rs`, `audit_client_regressions.rs`, `put_get_with_meta.rs` | Check 403 error fields, code-only 400, 200 SlowDown and InternalError, full and ETag-only completion. Also inject 200 Error for Copy, missing Code, duplicate ETag and empty completion ETag. Verify outcome tags and exact status. |
| `xml_parser_invariants.rs` and `sigv4_and_xml.rs` | Mutate every response control with DTD, misplaced or repeated declaration, XML 1.1, invalid bytes and forbidden literal or referenced characters. Exercise depth 64/65 including empty elements, 10,000 nested tags and 65,536/65,537 nodes. |
| Additional resources and lifetime | At and one over byte and attribute limits, test ignored branches and escape expansion. Overwrite input after return, retain an owned token across page destruction and inject allocation failures. Check no leaks or partial success. |

## Verification plan

- Standalone Lean in `odin/s3xml/proofs/Verified.lean`. Prove the digit guard equivalent to `10*a+d ≤ M` for natural numbers with d < 10 and M ≥ 9, then prove the fold returns exactly the representable decimal value. Prove single-pass entity decoding inverts escaping for XML-valid scalar lists and successful URL decoding never increases byte length. No sorry, admits, new axioms or FFI. Check Odin against the same boundary vectors. These theorems cover pure functions only. The digit step that `parse_unsigned` and the character references call is proved on the shipped code in `odin/decimal/proofs/Reading.lean`; `proof_model_test.odin` compares escaping and URL decoding with the Lean definitions.
- Quint in `odin/s3xml/parser.qnt`. Model initial, open, root-closed, accepted and failed phases with bounded name stack, counts, declaration eligibility and root kind. Exercise declaration, whitespace, start, empty, text, close, invalid event and EOF. Record op and inputs from init onward. Check `safe` for bounded counts, matching closes, one complete root before acceptance, absorbing failure and exclusion of Error from success. Use small bounds to reach both sides of limits. Compare independent Odin observables after init and each step, retaining seed and minimized failing trace in the directory that `raven home` prints. Model coverage excludes lexical correctness and memory safety.
- Foreground commands from the repository root, using installed tools offline. Keep binaries, traces and complete logs in the directory that `raven home` prints. Record each exit status alongside its log path after termination. The coordinator owns full-suite execution and task integration.

```sh
mise exec -- bin/raven verify odin/s3xml
mise run test:s3xml
```
