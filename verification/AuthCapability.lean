/-!
Formal specification and proofs for `soko-s3-core` Sans I/O authentication and
coarse capability authorization (no AWS IAM, no per-file ACLs):
1. Forged/invalid SigV4 signatures are always denied on non-public operations.
2. Missing capability bits are always denied.
3. `public_read` permits ONLY `READ` operations, never `WRITE`, `DELETE`, `LIST`, or `ADMIN`.
4. Read-only keys can never authorize mutating, listing, or admin operations.
5. `soko-client` SDK builder capability guardrails reject disallowed operations before I/O.
-/

namespace Soko.AuthCapability

/-- Coarse capability flags enforced O(1) in RAM on server and as guardrails in SDK. -/
structure Capabilities where
  canRead : Bool := false
  canWrite : Bool := false
  canDelete : Bool := false
  canList : Bool := false
  canAdmin : Bool := false
  deriving Repr, DecidableEq

/-- Supported S3 operation classes in `soko`. -/
inductive S3Op where
  | getObject
  | headObject
  | headBucket
  | putObject
  | copyObject
  | multipartUpload
  | deleteObject
  | listObjects
  | listBuckets
  | createBucket
  | deleteBucket
  deriving Repr, DecidableEq

/-- Check whether `caps` permits operation `op`. -/
def Capabilities.allows (caps : Capabilities) (op : S3Op) : Bool :=
  match op with
  | .getObject | .headObject | .headBucket => caps.canRead
  | .putObject | .copyObject | .multipartUpload => caps.canWrite
  | .deleteObject => caps.canDelete
  | .listObjects | .listBuckets => caps.canList
  | .createBucket | .deleteBucket => caps.canAdmin

/-- Operations allowed under a bucket's `public_read` setting. -/
def isPublicReadOp (op : S3Op) : Bool :=
  match op with
  | .getObject | .headObject | .headBucket => true
  | _ => false

/-- Coarse bucket scope for a static access key (never per-file). -/
inductive BucketScope where
  | all
  | allowList (buckets : List String)
  deriving Repr, DecidableEq

def BucketScope.allowsBucket (scope : BucketScope) (bucket : String) : Bool :=
  match scope with
  | .all => true
  | .allowList bs => bs.contains bucket

/-- Static server-side key entry resident in RAM. -/
structure KeyEntry where
  caps : Capabilities
  scope : BucketScope
  deriving Repr, DecidableEq

/-- Result of Sans I/O server-side SigV4 + capability authorization. -/
inductive AuthDecision where
  | allow
  | deny403
  deriving Repr, DecidableEq

/--
Server-side authorization decision:
- If the bucket has `publicRead = true` and `op` is a read-only op, allow without auth.
- Otherwise, require a valid SigV4 signature (`sigValid = true`), a matching `KeyEntry`,
  the required capability bit, and bucket scope membership except for ListBuckets.
-/
def authorizeServer
    (publicRead : Bool)
    (sigValid : Bool)
    (key : Option KeyEntry)
    (bucket : String)
    (op : S3Op) : AuthDecision :=
  if publicRead && isPublicReadOp op then
    .allow
  else if !sigValid then
    .deny403
  else
    match key with
    | none => .deny403
    | some entry =>
      if (op == .listBuckets || entry.scope.allowsBucket bucket) && entry.caps.allows op then
        .allow
      else
        .deny403

/-- Read-only capability preset (`READ` only). -/
def readOnlyCaps : Capabilities :=
  { canRead := true }

/-- A forged or invalid SigV4 signature is always denied when the bucket is not `publicRead`. -/
theorem forged_signature_denied
    (key : Option KeyEntry) (bucket : String) (op : S3Op) :
    authorizeServer false false key bucket op = .deny403 := by
  simp [authorizeServer]

/-- Even with `publicRead = true`, non-read operations are never allowed without a valid signature. -/
theorem publicRead_never_allows_nonRead
    {op : S3Op} (hNotRead : isPublicReadOp op = false)
    (key : Option KeyEntry) (bucket : String) :
    authorizeServer true false key bucket op = .deny403 := by
  simp [authorizeServer, hNotRead]

/-- A valid signature without the required capability bit is always denied (on non-public buckets). -/
theorem missing_capability_denied
    {entry : KeyEntry} {bucket : String} {op : S3Op}
    (hNoCap : entry.caps.allows op = false) :
    authorizeServer false true (some entry) bucket op = .deny403 := by
  simp [authorizeServer, hNoCap]

/-- A read-only key can never authorize write, delete, list, or admin operations. -/
theorem readOnly_key_cannot_mutate_or_admin
    (publicRead sigValid : Bool) (scope : BucketScope) (bucket : String)
    {op : S3Op}
    (hOp : op = .putObject ∨ op = .copyObject ∨ op = .multipartUpload ∨
           op = .deleteObject ∨ op = .listObjects ∨ op = .listBuckets ∨
           op = .createBucket ∨ op = .deleteBucket) :
    authorizeServer publicRead sigValid (some ⟨readOnlyCaps, scope⟩) bucket op = .deny403 := by
  rcases hOp with rfl | rfl | rfl | rfl | rfl | rfl | rfl | rfl <;>
    cases publicRead <;> cases sigValid <;>
    simp [authorizeServer, isPublicReadOp, Capabilities.allows, readOnlyCaps]

/--
`CopyObject` authorization: requires source `READ` (or `srcPublicRead = true`) on `srcBucket`
AND an authenticated destination `WRITE` on `dstBucket`.
-/
def authorizeCopy
    (srcPublicRead : Bool)
    (sigValid : Bool)
    (key : Option KeyEntry)
    (srcBucket dstBucket : String) : AuthDecision :=
  match authorizeServer srcPublicRead sigValid key srcBucket .getObject,
        authorizeServer false sigValid key dstBucket .putObject with
  | .allow, .allow => .allow
  | _, _ => .deny403

/-- `CopyObject` denies copying from a private source bucket when the key lacks `READ` or source scope. -/
theorem copyObject_denies_unreadable_private_source
    (sigValid : Bool) (entry : KeyEntry) (srcBucket dstBucket : String)
    (hNoRead : entry.scope.allowsBucket srcBucket = false ∨ entry.caps.canRead = false) :
    authorizeCopy false sigValid (some entry) srcBucket dstBucket = .deny403 := by
  unfold authorizeCopy authorizeServer
  cases sigValid with
  | false => simp
  | true =>
    rcases hNoRead with hScope | hCap
    · simp [hScope]
    · simp [Capabilities.allows, hCap]

/-- `CopyObject` denies writing to the destination bucket with a read-only key even if source is public. -/
theorem copyObject_denies_readonly_destination
    (srcPublicRead sigValid : Bool) (scope : BucketScope) (srcBucket dstBucket : String) :
    authorizeCopy srcPublicRead sigValid (some ⟨readOnlyCaps, scope⟩) srcBucket dstBucket = .deny403 := by
  unfold authorizeCopy authorizeServer
  cases srcPublicRead <;> cases sigValid <;>
    simp [isPublicReadOp, Capabilities.allows, readOnlyCaps]

/-- Client-side SDK guardrail check executed in `soko-s3-core` before signing/I/O. -/
def checkClientGuardrail (clientCaps : Capabilities) (op : S3Op) : Bool :=
  clientCaps.allows op

/-- A read-only SDK client rejects all mutating/listing/admin operations locally before I/O. -/
theorem readOnly_sdk_rejects_nonRead
    {op : S3Op}
    (hNotRead : isPublicReadOp op = false) :
    checkClientGuardrail readOnlyCaps op = false := by
  cases op <;> simp [isPublicReadOp] at hNotRead <;>
    simp [checkClientGuardrail, Capabilities.allows, readOnlyCaps]

/-- ListBuckets checks capability at request time and filters the response by scope. -/
def filterListedBuckets (scope : BucketScope) (buckets : List String) : List String :=
  buckets.filter scope.allowsBucket

theorem listed_bucket_in_scope (scope : BucketScope) (buckets : List String) (b : String)
    (h : b ∈ filterListedBuckets scope buckets) : scope.allowsBucket b = true := by
  simpa [filterListedBuckets] using (List.mem_filter.mp h).2

theorem listBuckets_scope_independent (entry : KeyEntry) (bucket : String)
    (h : entry.caps.canList = true) :
    authorizeServer false true (some entry) bucket .listBuckets = .allow := by
  simp [authorizeServer, Capabilities.allows, h]

structure BucketInstance where
  bucketId : Nat
  publicRead : Bool
  deriving Repr, DecidableEq

/-- The bucket whose policy was authorized must be the pinned, live instance. -/
def authorizePinnedRead (bucketInstance : Option BucketInstance) (pinnedBucketId : Nat)
    (sigValid : Bool) (key : Option KeyEntry) (bucket : String) : AuthDecision :=
  match bucketInstance with
  | none => .deny403
  | some auth =>
    if pinnedBucketId = auth.bucketId ∧ auth.bucketId ≠ 0 then
      authorizeServer auth.publicRead sigValid key bucket .getObject
    else .deny403

def authorizePinnedCopy (bucketInstance : Option BucketInstance) (pinnedBucketId : Nat)
    (sigValid : Bool) (key : Option KeyEntry) (src dst : String) : AuthDecision :=
  match bucketInstance with
  | none => .deny403
  | some auth =>
    if pinnedBucketId = auth.bucketId ∧ auth.bucketId ≠ 0 then
      authorizeCopy auth.publicRead sigValid key src dst
    else .deny403

theorem stale_instance_read_denied (idA idB : Nat) (h : idA ≠ idB)
    (sig : Bool) (key : Option KeyEntry) (bucket : String) :
    authorizePinnedRead (some ⟨idB, false⟩) idA sig key bucket = .deny403 := by
  simp [authorizePinnedRead, h]

theorem stale_instance_copy_denied (idA idB : Nat) (h : idA ≠ idB)
    (sig : Bool) (key : Option KeyEntry) (src dst : String) :
    authorizePinnedCopy (some ⟨idB, false⟩) idA sig key src dst = .deny403 := by
  simp [authorizePinnedCopy, h]

theorem missing_bucket_grants_no_public_read (id : Nat) (sig : Bool)
    (key : Option KeyEntry) (bucket : String) :
    authorizePinnedRead none id sig key bucket = .deny403 := rfl

structure DerivedSource where
  srcBucket : String
  srcBucketId : Nat
  srcKey : String
  srcGeneration : Nat
  deriving Repr, DecidableEq

/-- Outer option is key presence; inner option distinguishes an ordinary object. -/
def canPublishDerivative (d : DerivedSource) (expectedDstBucketId : Nat)
    (liveSrc liveDst : Option Nat) (existing : Option (Option DerivedSource)) : Bool :=
  decide (d.srcBucketId ≠ 0 ∧ expectedDstBucketId ≠ 0 ∧
    liveSrc = some d.srcBucketId ∧ liveDst = some expectedDstBucketId) &&
    (match existing with
    | none => true
    | some none => false
    | some (some prev) => decide (prev.srcBucket = d.srcBucket ∧ prev.srcKey = d.srcKey ∧
        (prev.srcBucketId ≠ d.srcBucketId ∨ prev.srcGeneration ≤ d.srcGeneration)))

theorem stale_src_instance_blocks_vacant_derivative_publish (d : DerivedSource) (dst : Nat)
    (srcLive dstLive : Option Nat) (h : srcLive ≠ some d.srcBucketId) :
    canPublishDerivative d dst srcLive dstLive none = false := by
  simp [canPublishDerivative, h]

theorem stale_dst_instance_blocks_vacant_derivative_publish (d : DerivedSource) (dst : Nat)
    (srcLive dstLive : Option Nat) (h : dstLive ≠ some dst) :
    canPublishDerivative d dst srcLive dstLive none = false := by
  simp [canPublishDerivative, h]

theorem zero_source_blocks_derivative (d : DerivedSource) (dst : Nat)
    (srcLive dstLive : Option Nat) (existing : Option (Option DerivedSource))
    (h : d.srcBucketId = 0) :
    canPublishDerivative d dst srcLive dstLive existing = false := by
  simp [canPublishDerivative, h]

theorem zero_destination_blocks_derivative (d : DerivedSource)
    (srcLive dstLive : Option Nat) (existing : Option (Option DerivedSource)) :
    canPublishDerivative d 0 srcLive dstLive existing = false := by
  simp [canPublishDerivative]

theorem ordinary_object_blocks_derivative (d : DerivedSource) (dst : Nat)
    (srcLive dstLive : Option Nat) :
    canPublishDerivative d dst srcLive dstLive (some none) = false := by
  simp [canPublishDerivative]

def authorizeCrossBucketDerivativeRead (d : DerivedSource) (liveSrc : Option Nat)
    (targetAllowed sourceAllowed : Bool) : Bool :=
  targetAllowed && decide (d.srcBucketId ≠ 0 ∧ liveSrc = some d.srcBucketId) && sourceAllowed

theorem stale_cross_bucket_source_denied (d : DerivedSource) (live : Option Nat)
    (target source : Bool) (h : live ≠ some d.srcBucketId) :
    authorizeCrossBucketDerivativeRead d live target source = false := by
  simp [authorizeCrossBucketDerivativeRead, h]

theorem zero_cross_bucket_source_denied (d : DerivedSource) (live : Option Nat)
    (target source : Bool) (h : d.srcBucketId = 0) :
    authorizeCrossBucketDerivativeRead d live target source = false := by
  simp [authorizeCrossBucketDerivativeRead, h]

/-- Filtering happens before any delimiter grouping, so groups cannot reveal denied keys. -/
def filterListEntries (allowed : α → Bool) (entries : List α) : List α :=
  entries.filter allowed

theorem listed_entry_authorized (allowed : α → Bool) (entries : List α) (entry : α)
    (h : entry ∈ filterListEntries allowed entries) : allowed entry = true := by
  simpa [filterListEntries] using (List.mem_filter.mp h).2

/-- LIST is already authorized for the target; only cross-bucket provenance needs
    an additional source check. Ordinary and same-bucket entries remain visible. -/
structure ListedEntry where
  source : Option DerivedSource
  deriving Repr, DecidableEq

def listEntryAllowed (targetBucket : String) (liveSrc : String → Option Nat)
    (sourceAllowed : String → Bool) (entry : ListedEntry) : Bool :=
  match entry.source with
  | none => true
  | some d => if d.srcBucket = targetBucket then true else
      authorizeCrossBucketDerivativeRead d (liveSrc d.srcBucket) true (sourceAllowed d.srcBucket)

def filterAuthorizedListEntries (targetBucket : String) (liveSrc : String → Option Nat)
    (sourceAllowed : String → Bool) (entries : List ListedEntry) : List ListedEntry :=
  filterListEntries (listEntryAllowed targetBucket liveSrc sourceAllowed) entries

theorem stale_cross_bucket_not_listed (targetBucket : String) (liveSrc : String → Option Nat)
    (sourceAllowed : String → Bool) (entries : List ListedEntry) (d : DerivedSource)
    (cross : d.srcBucket ≠ targetBucket) (stale : liveSrc d.srcBucket ≠ some d.srcBucketId) :
    (⟨some d⟩ : ListedEntry) ∉ filterAuthorizedListEntries targetBucket liveSrc sourceAllowed entries := by
  intro member
  have allowed : listEntryAllowed targetBucket liveSrc sourceAllowed ⟨some d⟩ = true :=
    listed_entry_authorized _ _ _ member
  simp [listEntryAllowed, cross, authorizeCrossBucketDerivativeRead, stale] at allowed

theorem unauthorized_cross_bucket_not_listed (targetBucket : String) (liveSrc : String → Option Nat)
    (sourceAllowed : String → Bool) (entries : List ListedEntry) (d : DerivedSource)
    (cross : d.srcBucket ≠ targetBucket) (denied : sourceAllowed d.srcBucket = false) :
    (⟨some d⟩ : ListedEntry) ∉ filterAuthorizedListEntries targetBucket liveSrc sourceAllowed entries := by
  intro member
  have allowed : listEntryAllowed targetBucket liveSrc sourceAllowed ⟨some d⟩ = true :=
    listed_entry_authorized _ _ _ member
  simp [listEntryAllowed, cross, authorizeCrossBucketDerivativeRead, denied] at allowed

/-- Audience includes anonymous access and all keys permitted on the destination. -/
def dedicatedAudienceContained (srcPublic dstPublic : Bool)
    (srcKeys dstKeys : String → Bool) : Prop :=
  (dstPublic = true → srcPublic = true) ∧
  ∀ key, dstKeys key = true → srcKeys key = true

theorem dedicated_bucket_no_key_gain (srcPublic dstPublic : Bool)
    (srcKeys dstKeys : String → Bool)
    (h : dedicatedAudienceContained srcPublic dstPublic srcKeys dstKeys)
    (key : String) (allowed : dstKeys key = true) : srcKeys key = true := h.2 key allowed

theorem dedicated_bucket_no_anonymous_gain (srcPublic dstPublic : Bool)
    (srcKeys dstKeys : String → Bool)
    (h : dedicatedAudienceContained srcPublic dstPublic srcKeys dstKeys)
    (allowed : dstPublic = true) : srcPublic = true := h.1 allowed

end Soko.AuthCapability
