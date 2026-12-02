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
  bucket scope membership, and the required capability bit.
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
      if entry.scope.allowsBucket bucket && entry.caps.allows op then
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

end Soko.AuthCapability
