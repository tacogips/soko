# Audit Plan 1: Lean 4 Formal Specifications & Proof Expansion

**Plan ID**: `audit-plan-1-lean-verification`
**Wave**: 1 (Independent — runs in parallel with `audit-plan-0-deps-foundation`)
**Status**: In Progress
**Design Reference**: `design-docs/specs/architecture.md#formal-verification-strategy-lean-4`, `design-docs/specs/design-storage-engine.md#formal-verification--boundary-obligations`, `design-docs/specs/design-soko-client.md#consistency--formal-verification`
**Created**: 2026-12-03
**Last Updated**: 2026-12-03

---

## Intent and Repository Context

Align and expand the Lean 4 formal specifications under `verification/*.lean` so every critical Phase 1–3 mathematical and state-transition invariant documented in the accepted design specs is machine-checked with `mise exec -- lean -DwarningAsError=true -- <file>`, zero `sorry`, and zero custom `axiom` declarations.

### Non-Goals
- Do **not** touch any Rust source files, Cargo manifests, `Cargo.lock`, `verification/Smoke.lean`, `verification/aeneas/`, or `design-docs/`.
- Do **not** introduce `sorry`, `admit`, `axiom`, or non-standard Lean packages/dependencies (stay pure Lean 4 stdlib/Init as in the existing proofs).

---

## Ownership & Worker Hygiene

- **Exclusive `writePaths`**:
  - `verification/AuthCapability.lean`
  - `verification/ByteRange.lean`
  - `verification/ClientRangePlan.lean`
  - `verification/Conditional.lean`
  - `verification/StorageEngine.lean`
  - `impl-plans/active/audit-plan-1-lean-verification.md`
- **`sharedPaths`**: `[]`
- **`artifactRoots`**: `[]`
- Re-read each `.lean` file before editing; never run concurrent git operations, create worktrees, or create branches; update only this plan's progress log.

---

## Target Files and Exact Contracts

### 1. `verification/AuthCapability.lean`
Imitate existing inductive/structure and `simp`/`cases` proof style in `verification/AuthCapability.lean:14-183`.
- **Align `authorizeServer` with `soko-s3-core` `ListBuckets` semantics**:
  - Update `authorizeServer` so `S3Op.listBuckets` ignores `BucketScope` at request authorization time (requiring `sigValid` and `key.caps.canList == true`) and model `filterListedBuckets (scope : BucketScope) (buckets : List String) : List String` proving every returned bucket satisfies `scope.allowsBucket b = true`.
  - Keep all existing theorems (`forged_signature_denied`, `publicRead_never_allows_nonRead`, `missing_capability_denied`, `readOnly_key_cannot_mutate_or_admin`, `copyObject_denies_unreadable_private_source`, `copyObject_denies_readonly_destination`, `readOnly_sdk_rejects_nonRead`) proving cleanly.
- **Bucket-Instance-Bound Read/Copy Authorization (`DESIGN-001`)**:
  - Model `BucketInstance` (`bucketId : Nat`, `publicRead : Bool`) and `authorizePinnedRead` / `authorizePinnedCopy` requiring `pinnedBucketId = authBucketId ∧ authBucketId ≠ 0` (and treating missing bucket as `publicRead = false`).
  - Prove: replacing a public bucket instance (`idA`, `publicRead = true`) with a distinct private instance (`idB ≠ idA`, `publicRead = false`) denies unauthenticated/unauthorized reads and copies (`stale_instance_read_denied`, `stale_instance_copy_denied`), and an absent bucket never grants public read (`missing_bucket_grants_no_public_read`).
- **Phase 2 Derivative Commit-Time Live-Instance Preconditions & Cross-Bucket Provenance (`DESIGN-001`)**:
  - Model `DerivedSource` (`srcBucket : String`, `srcBucketId : Nat`, `srcKey : String`, `srcGeneration : Nat`).
  - Model `canPublishDerivative` validating BOTH:
    1. Live-instance preconditions unconditionally (including when destination key is vacant `Option.none`): `derived.srcBucketId ≠ 0 ∧ expectedDstBucketId ≠ 0 ∧ liveSrcBucketId = some derived.srcBucketId ∧ liveDstBucketId = some expectedDstBucketId`, AND
    2. Destination collision rule (vacant `none` OR existing worker-owned `some prev` with matching `(srcBucket, srcKey)` and either in-instance `prev.srcGeneration ≤ derived.srcGeneration` or stale `prev.srcBucketId`).
  - Prove: (a) vacant-key publication fails if `liveSrcBucketId ≠ some derived.srcBucketId` or `liveDstBucketId ≠ some expectedDstBucketId` (`stale_src_instance_blocks_vacant_derivative_publish`, `stale_dst_instance_blocks_vacant_derivative_publish`); (b) zero `srcBucketId = 0` or `expectedDstBucketId = 0` is always rejected; (c) ordinary objects (`derived_source = none`) can never be overwritten by derivative publication.
  - Model cross-bucket provenance read check (`authorizeCrossBucketDerivativeRead`): requires target auth, live `srcBucketId = some d.srcBucketId`, `d.srcBucketId ≠ 0`, and source `getObject` auth; prove stale/recreated source bucket or zero `srcBucketId` is always denied.
  - Model `filterListEntries` pre-grouping filtering omitting unauthorized/stale cross-bucket derivatives and dedicated-bucket audience containment (`dedicatedAudienceContained`: every readable key + public flag permitted on `dst` is permitted on `src`) proving no key/anonymous principal can gain read access via `dst` that it lacks on `src`.

### 2. `verification/Conditional.lean`
Imitate `verification/Conditional.lean:12-195`.
- Add `IfRangeHeader` (`etag : ETag` | `httpDate : Nat`), `IfRangeOutcome` (`applyRange` | `fullObject200`), and `evalIfRange (header : IfRangeHeader) (currentEtag : ETag) (lastModified : Nat) (dateIsStrong : Bool) : IfRangeOutcome`.
- Prove:
  - `ifRange_strong_etag_match_applies_range`: strong matching ETag yields `applyRange`.
  - `ifRange_weak_etag_falls_back_200`: any weak ETag in `If-Range` yields `fullObject200`.
  - `ifRange_mismatched_etag_falls_back_200`: mismatched ETag yields `fullObject200`.
  - `ifRange_unproven_date_falls_back_200`: `dateIsStrong = false` always yields `fullObject200` regardless of timestamp equality.
  - `ifRange_strong_date_exact_match_applies_range`: `dateIsStrong = true` yields `applyRange` iff `date = lastModified`.

### 3. `verification/StorageEngine.lean`
Imitate `verification/StorageEngine.lean:12-300`.
- **40-Byte Packed Header Footprint & `liveBytes <= committedLen`**:
  - Define `packedHeaderLen : Nat := 40` and `recordFootprint (payloadLen : Nat) : Nat := packedHeaderLen + payloadLen`.
  - Extend `PackedSegment` with `liveBytes : Nat` (or add `PackedSegmentV2` / update `PackedSegment` keeping existing theorems valid) so `append` advances both `committedLen` and `liveBytes` by `40 + payloadLen`, `offset = oldCommittedLen + 40`, and `WellFormed` includes `liveBytes ≤ committedLen` (preserving `append_preserves_wellFormed_and_disjoint`, `dereference_preserves_liveBytes_le_committed`, and compaction `liveBytes ≤ committedLen` preservation).
- **Full `reserve` Partitioning in `FdBudget`**:
  - Model `ReservePartition { fixedReserve maxWriteMaintenanceFds maxConnections : Nat }` with `fixedReserve = 16` (explicitly noting `1` active `io_uring` ring FD + `1` process-wide one-time retirement FD slot + `≤ 14` core handles) and `fixedReserve + maxWriteMaintenanceFds + maxConnections ≤ reserve`; prove `258 + fdCacheCap + maxConcurrentReads + fixedReserve + maxWriteMaintenanceFds + maxConnections ≤ rlimitNofile` under valid budgets.
- **Phase 3 L1 Tail/Footer Cache Invariants**:
  - Model `TailCacheKey { locId offset len : Nat }`, `tailEligible`, and `TailCacheState` with synchronous `accountedBytes ≤ tailCacheBytes`.
  - Prove: (a) immutable-key soundness: overwriting a logical key allocates a fresh `locId' ≠ locId` so any cached `(locId, offset, len)` remains byte-identical to its physical representation and never serves stale bytes for the overwritten key; (b) `tailEligible` implies `0 < len ≤ effectiveMaxSlice ∧ offset + len ≤ objectSize`; (c) reserve/commit/release transitions preserve `accountedBytes ≤ tailCacheBytes`.
- **Phase 2 Darwin Header-First `sendfile` Framing State Machine**:
  - Model `SendfileState { headerRemaining fileRemaining : Nat; fatalClosed : Bool }` and step transitions (`writeHeaderStep`, `sendfileStep` requiring `headerRemaining = 0` and `requested > 0` / 0-byte bypass, `sent ≤ requested`, premature EOF `status = 0 ∧ sent < requested` sets `fatalClosed = true`).
  - Prove: (a) `sendfileStep` never executes while `headerRemaining > 0` or `requested = 0`; (b) `fileRemaining` strictly decreases on positive progress and never underflows; (c) keep-alive eligibility (`!fatalClosed ∧ headerRemaining = 0 ∧ fileRemaining = 0`) is unreachable after premature EOF or partial header/body error.

### 4. `verification/ByteRange.lean` & `verification/ClientRangePlan.lean`
- `verification/ByteRange.lean`: add `resolveRange_closed_clamps_last` proving `first < size → size ≤ last → resolveRange (.closed first last) size = some ⟨first, size - 1⟩` (mirroring `resolveRange_suffix_clamps` and the RFC 9110 §14.1.2 overflow clamping contract).
- `verification/ClientRangePlan.lean`: add `contained_interval_preserves_exact_slice` proving that when `[reqFirst, reqLast]` is fully contained within an existing merged span `[spanFirst, spanLast]` (`spanFirst ≤ reqFirst ∧ reqLast ≤ spanLast`), slicing the validated merged span recovers the exact bytes of `[reqFirst, reqLast]` with zero span growth.

---

## Key Pitfalls & Constraints

- **Zero Warnings as Errors**: Lean 4 flags unused variables, deprecated tactics, and unreachable cases under `-DwarningAsError=true`. Run `mise exec -- lean -DwarningAsError=true -- <file>` on EVERY file in `verification/*.lean`.
- **Zero `sorry` or Custom Axioms**: Verify with `rg -n '^\s*axiom\b|\bsorry\b|\badmit\b' verification/*.lean` (must exit `1`, zero matches).
- **Preserve Existing Theorem Names**: Keep all existing theorem names intact (or strengthened compatibly) so downstream references and docs remain valid.

---

## Verification Commands

```bash
for proof in verification/*.lean; do
  mise exec -- lean -DwarningAsError=true -- "$proof" || exit $?
done
! rg -n '^\s*axiom\b|\bsorry\b|\badmit\b' verification/*.lean
```
Expected evidence: all 6 files (`AuthCapability.lean`, `ByteRange.lean`, `ClientRangePlan.lean`, `Conditional.lean`, `Smoke.lean`, `StorageEngine.lean`) exit `0` with zero warnings, and the `sorry`/`axiom`/`admit` scan finds zero matches.

---

## Completion Criteria

- [x] `verification/AuthCapability.lean` models and proves `ListBuckets` alignment, bucket-instance-bound read/copy auth, missing-bucket zero-grant, commit-time live-instance derivative publication (including vacant keys), cross-bucket provenance, pre-grouping LIST filtering, and dedicated-bucket audience containment
- [x] `verification/Conditional.lean` models and proves `evalIfRange` (strong ETag, weak ETag, mismatched ETag, unproven date fallback, strong date match)
- [x] `verification/StorageEngine.lean` models and proves 40-byte packed footprint + `liveBytes <= committedLen`, full `reserve` FD partitioning, Phase 3 L1 tail cache immutable-key + eligibility + synchronous budget preservation, and Phase 2 Darwin header-first `sendfile` framing invariants
- [x] `verification/ByteRange.lean` proves `resolveRange_closed_clamps_last`
- [x] `verification/ClientRangePlan.lean` proves `contained_interval_preserves_exact_slice`
- [x] Every `verification/*.lean` file passes `mise exec -- lean -DwarningAsError=true -- <file>` with `0` errors, `0` warnings, `0` `sorry`, and `0` custom axioms

## Progress Log

### Session: 2026-12-03
- **Status**: Planned (ready for Wave 1 execution).

### Session: 2026-12-03 (implementation)
- Implemented the assigned authorization, conditional, storage, byte-range, and client-range models and proofs.
- All `verification/*.lean` files passed warning-as-error Lean verification; the forbidden proof-token scan passed. Logs are under `tmp/full-spec-impl-lean-audit-20261203-1/audit-plan-1-lean-verification/`.
- Formal review and workflow finalization remain pending.
