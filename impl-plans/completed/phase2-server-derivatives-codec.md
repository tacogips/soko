# Phase 2: Derivative Media Codecs, qpdf Hook, and Cross-Bucket Provenance Authorization

**Plan ID**: `phase2-server-derivatives-codec`
**Status**: In Progress
**Design Reference**: `design-docs/specs/architecture.md#layer-breakdown` (Section 6), `design-docs/user-qa/qa-storage-defaults.md` (#2), Step 3 finding `P2-DERIVATIVE-LIST-VISIBILITY`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03
**Depends On**: `phase2-foundation`

---

## Intent and Repository Context

Implement the pure media-generation and security-policy core of the optional non-mutating derivative pipeline in `crates/soko-server/src/derivatives_codec.rs`: image WebP thumbnail generation, isolated `qpdf --linearize` subprocess execution with timeout and graceful absent-binary fallback, target-key construction & recursion-guard checks, publication-time bucket read-audience containment, and unconditional cross-bucket `DerivedSource` (`bucket_id`) provenance authorization for `GET`/`HEAD`/`CopyObject`/`ListObjectsV2`.

### Non-Goals
- Do not modify `config.rs`, `server.rs`, `ops_*.rs`, or `soko-storage` here (worker loop and HTTP wiring live in Wave 4 `phase2-server-wiring`).
- Do not add PDF page-rasterization cover previews (explicitly out of scope for Phase 2).
- Never invoke a shell (`sh -c`) when running `qpdf`.

---

## Target Files and Exact Contracts

### 1. `crates/soko-server/src/derivatives_codec.rs`
- Media classification & limits:
  - `pub const MAX_IMAGE_DIMENSION: u32 = 16_384;` (prevent decompression bomb OOM alongside `max_source_bytes`).
  - `pub enum DerivativeMediaKind { Image, Pdf }`
  - `pub fn detect_media_kind(content_type: &str, key: &str) -> Option<DerivativeMediaKind>`: recognizes `image/jpeg`, `image/png`, `image/webp` (or `.jpg`/`.jpeg`/`.png`/`.webp` when content-type is `application/octet-stream`), and `application/pdf` (or `.pdf` when `application/octet-stream`).
- Target key & recursion guard:
  - `pub fn is_recursive_source(src_bucket: &str, src_key: &str, target_bucket: Option<&str>, prefix: &str, existing_derived: bool) -> bool`: returns `true` if `existing_derived`, OR `target_bucket == Some(src_bucket)`, OR (`target_bucket.is_none()` && `src_key.starts_with(prefix)`).
  - `pub fn derivative_target(src_bucket: &str, src_key: &str, artifact_name: &str, target_bucket: Option<&str>, prefix: &str) -> Option<(String, String)>`:
    - Dedicated bucket: `(dst_bucket, format!("{src_bucket}/{src_key}/{artifact_name}"))`.
    - Same-bucket prefix: `(src_bucket, format!("{prefix}{src_key}/{artifact_name}"))`.
    - Validates resulting key with `soko_s3_core::types::ObjectKey::new`; returns `None` (caller skips with warning) if key exceeds `1024` bytes or is invalid.
- Image WebP thumbnails:
  - `pub struct GeneratedArtifact { pub artifact_name: String, pub content_type: String, pub bytes: Vec<u8> }`
  - `pub fn generate_webp_thumbnails(src_bytes: &[u8], sizes: &[u32], max_source_bytes: u64) -> Result<Vec<GeneratedArtifact>, String>`:
    - Rejects `src_bytes.len() as u64 > max_source_bytes`.
    - Uses `image::ImageReader::new(Cursor::new(src_bytes)).with_guessed_format()` with `Limits` bounding max width/height to `MAX_IMAGE_DIMENSION` and allocation budget.
    - For each size in `sizes`: resizes preserving aspect ratio (`img.thumbnail(size, size)` — never upscales or distorts), encodes to WebP (`ImageFormat::WebP`), emits `GeneratedArtifact { artifact_name: format!("thumb_{size}.webp"), content_type: "image/webp".into(), bytes }`.
- Isolated `qpdf --linearize` hook:
  - `pub enum LinearizeOutcome { Produced(GeneratedArtifact), Unavailable(String), Failed(String) }`
  - `pub fn linearize_pdf(src_bytes: &[u8], qpdf_bin: &Path, timeout: Duration, max_source_bytes: u64) -> LinearizeOutcome`:
    - Checks `src_bytes.len() as u64 <= max_source_bytes`.
    - Creates a private `tempfile::tempdir()` (0700 permissions), writes `input.pdf`, spawns `std::process::Command::new(qpdf_bin).args(["--linearize"]).arg(&input_path).arg(&output_path)` with `stdin(Stdio::null())`, `stdout(Stdio::null())`, `stderr(Stdio::piped())` (zero shell interpolation!).
    - If spawn fails with `ErrorKind::NotFound` -> returns `LinearizeOutcome::Unavailable(...)` (graceful fallback).
    - Polls/waits up to `timeout`; on timeout calls `child.kill()` + `child.wait()` and returns `LinearizeOutcome::Failed("timeout")`.
    - On exit code `0` (or `qpdf` exit code `3`? Treat `0` with non-empty `output.pdf` as success; `3` with non-empty valid output or non-zero failure: treat strict `status.success()` and non-empty `output.pdf` as `Produced`, else `Failed`).
- Publication-time bucket read-audience containment (pure function, zero I/O):
  - `pub fn check_dedicated_bucket_audience_containment(config_public_read: bool, keys: &HashMap<String, KeyEntry>, src_bucket: &str, src_public_read: bool, dst_bucket: &str, dst_public_read: bool) -> bool`:
    - If `dst_bucket == src_bucket`: returns `true`.
    - Effective public read: `src_pub = config_public_read || src_public_read`, `dst_pub = config_public_read || dst_public_read`. If `dst_pub && !src_pub`, returns `false`.
    - For every key in `keys.values()` where `key.caps.can_read`: if `key.scope` allows `dst_bucket` and does NOT allow `src_bucket`, returns `false`.
    - Otherwise returns `true`.
- Unconditional cross-bucket provenance read/copy/list authorization (pure function, shared by `GET`, `HEAD`, `CopyObject`, `sendfile`, AND `ListObjectsV2` per `P2-DERIVATIVE-LIST-VISIBILITY`):
  - `pub fn authorize_cross_bucket_provenance(target_bucket: &str, derived_source: Option<&DerivedSource>, src_bucket_meta: Option<&BucketMeta>, config_public_read: bool, sig_valid: bool, key: Option<&KeyEntry>) -> bool`:
    - If `derived_source` is `None` or `src.src_bucket == target_bucket`: returns `true` (ordinary object or same-bucket derivative).
    - Otherwise (`src.src_bucket != target_bucket`):
      - Requires `src.src_bucket_id != [0u8; 16]`.
      - Requires `src_bucket_meta` is `Some(meta)` AND `meta.bucket_id == src.src_bucket_id`.
      - Requires `authorize_server(config_public_read || meta.public_read, sig_valid, key, &src.src_bucket, S3Op::GetObject) == AuthDecision::Allow`.
      - Fails closed (`false`) on any missing bucket, zero/mismatched `bucket_id`, or denied authorization.

---

## Key Pitfalls and What NOT to Do
- **Never trust `x-amz-meta-*` headers**: Ownership is strictly `ObjectMeta.derived_source`, never user metadata.
- **Decompression bomb protection**: Always configure `image::Limits` before calling `.decode()`.
- **No shell invocation**: Never pass file paths or `qpdf_bin` through `sh -c`; pass `OsStr` args directly to `Command::new(qpdf_bin)`.
- **Stale `bucket_id` after bucket delete+recreate**: `authorize_cross_bucket_provenance` MUST reject when `src_bucket_meta.bucket_id != src.src_bucket_id` OR `src.src_bucket_id == [0u8; 16]`, even if the caller has full admin credentials!
- **Tempdir cleanup**: `tempfile::TempDir` must always be dropped before returning so temp PDFs never leak.

---

## Tests and Verification
- Add `crates/soko-server/tests/derivatives_codec.rs`:
  - Generate synthetic PNG & JPEG images (e.g. 600x300), run `generate_webp_thumbnails(&bytes, &[256, 512], 1_048_576)` -> produces valid WebP images with aspect-ratio-preserving dimensions (`256x128` and `512x256`) and `Content-Type: image/webp`; oversized source exceeds `max_source_bytes` -> error.
  - `linearize_pdf` with nonexistent binary (`/nonexistent/soko-no-qpdf`) -> `LinearizeOutcome::Unavailable` (no panic); with real `qpdf` (resolved via PATH) on a minimal valid PDF -> `LinearizeOutcome::Produced` with `%PDF-` bytes.
  - `is_recursive_source` and `derivative_target`: dedicated bucket vs reserved prefix, recursion guard on `target_bucket`, `prefix`, and `existing_derived = true`, and >1024-byte key returns `None`.
  - `check_dedicated_bucket_audience_containment`: public dst + private src -> `false`; key with `can_read` scoped to `[dst]` only -> `false`; key with `can_read` scoped to `[src, dst]` or `All` -> `true`; non-read key scoped to `[dst]` -> `true`.
  - `authorize_cross_bucket_provenance`: ordinary object -> `true`; same-bucket derivative -> `true`; cross-bucket with missing src bucket / zero `bucket_id` / mismatched recreated `bucket_id` / revoked key scope -> `false`; cross-bucket with matching live `bucket_id` and permitted key or `src_public_read` -> `true`.
- Verification commands (using authorized external build/cache locations outside the repo):
  - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-derivatives-codec CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-derivatives-codec RUSTC_WRAPPER= cargo nextest run -p soko-server --test derivatives_codec` -> all pass.
  - `CARGO_TERM_QUIET=true mise exec -- env CARGO_TARGET_DIR=/tmp/soko-p2-server-derivatives-codec CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-derivatives-codec RUSTC_WRAPPER= cargo clippy -p soko-server --test derivatives_codec --lib -- -D warnings` -> exit 0.

---

## Amendment 2026-12-03 (blocked-wave-scope-or-contract, round 1)
- **Decision (External build/cache contract)**: Run every Cargo command with `CARGO_TARGET_DIR=/tmp/soko-p2-server-derivatives-codec CARGO_BUILD_BUILD_DIR=/tmp/soko-p2-server-derivatives-codec RUSTC_WRAPPER=` after `mise exec -- env` (keeping `CARGO_HOME` at `~/.cargo`, `CARGO_TERM_QUIET=true`, and `artifactRoots: []`) so zero build/cache artifacts are written to `target/` or `.mise/cache/sccache/` and parallel Wave 2 workers never contend on build locks.

---

## Completion Criteria
- [x] WebP thumbnail generation, isolated `qpdf --linearize` hook with graceful fallback, recursion guard, audience containment, and cross-bucket provenance authorization implemented in `derivatives_codec.rs`.
- [x] All `derivatives_codec` tests and clippy pass cleanly.

## Progress Log
### Session: 2026-12-03
- **Status**: Planned (Ready for Wave 2 execution).

### Session: 2026-12-03 (implementation)
- Implemented bounded thumbnail generation, qpdf execution, target and recursion checks, audience containment, and source-instance authorization.
- Scoped nextest passed 6 tests and scoped clippy passed on the moving shared tree; logs are in `tmp/phase2-read-acceleration-20261203-1/phase2-server-derivatives-codec/`.
- Independent review, serial integration verification, and downstream server wiring remain pending.
