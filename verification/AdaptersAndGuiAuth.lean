/-
  Formal specification and machine-checked proofs for Soko's Web GUI routing,
  SQLite session/role authorization, storage adapter (LocalDir / SFTP) path
  containment & read-only enforcement, and credential redaction invariants.
-/

namespace Soko.AdaptersAndGuiAuth

/-! ## 1. GUI Namespace Disjointness (`/_soko` vs Valid S3 Bucket Names) -/

def isLowerAlnum (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('0' ≤ c && c ≤ '9')

def isValidBucketChar (c : Char) : Bool :=
  isLowerAlnum c || c == '-'

/-- Simplified S3 DNS-compatible bucket-name predicate matching `soko-s3-core`. -/
def isValidBucketName (chars : List Char) : Bool :=
  match chars with
  | [] => false
  | first :: _ =>
      chars.length ≥ 3 &&
      chars.length ≤ 63 &&
      isLowerAlnum first &&
      chars.all isValidBucketChar

/-- A path segment belonging to Soko's reserved GUI/API namespace starts with `_`. -/
def isGuiReservedSegment (chars : List Char) : Bool :=
  match chars with
  | '_' :: _ => true
  | _ => false

theorem guiReservedSegment_never_validBucket (seg : List Char)
    (hGui : isGuiReservedSegment seg = true) :
    isValidBucketName seg = false := by
  cases seg with
  | nil => simp [isGuiReservedSegment] at hGui
  | cons c rest =>
      cases hc : c == '_' with
      | false =>
          have : c ≠ '_' := by
            intro hEq
            subst hEq
            simp at hc
          simp [isGuiReservedSegment] at hGui
          split at hGui <;> simp_all
      | true =>
          have hEq : c = '_' := beq_iff_eq.mp hc
          subst hEq
          simp [isValidBucketName, isLowerAlnum]

/-! ## 2. SQLite GUI Session, Setup, and Role Authorization -/

inductive UserRole where
  | admin
  | user
  deriving DecidableEq, Repr

structure SessionState where
  userEnabled : Bool
  role : UserRole
  expiresAt : Nat
  deriving DecidableEq, Repr

inductive GuiEndpoint where
  | authStatus
  | authSetup
  | authLogin
  | authLogout
  | browseBucketsAndObjects
  | manageKeys
  | manageMounts
  | manageUsers
  deriving DecidableEq, Repr

def isAdminEndpoint : GuiEndpoint → Bool
  | .manageKeys => true
  | .manageMounts => true
  | .manageUsers => true
  | _ => false

def isProtectedEndpoint : GuiEndpoint → Bool
  | .authStatus => false
  | .authSetup => false
  | .authLogin => false
  | _ => true

def isSessionValid (sess : Option SessionState) (now : Nat) : Bool :=
  match sess with
  | none => false
  | some s => s.userEnabled && now < s.expiresAt

def authorizeGuiRequest
    (ep : GuiEndpoint)
    (userCount : Nat)
    (sess : Option SessionState)
    (now : Nat) : Bool :=
  match ep with
  | .authStatus => true
  | .authLogin => true
  | .authSetup => userCount == 0
  | .authLogout => isSessionValid sess now
  | .browseBucketsAndObjects => isSessionValid sess now
  | .manageKeys | .manageMounts | .manageUsers =>
      match sess with
      | none => false
      | some s => s.userEnabled && now < s.expiresAt && s.role == .admin

theorem setup_denied_once_initialized (n : Nat) (sess : Option SessionState) (now : Nat)
    (hInit : n > 0) :
    authorizeGuiRequest .authSetup n sess now = false := by
  simp [authorizeGuiRequest]
  omega

theorem protected_endpoint_denies_invalid_session
    (ep : GuiEndpoint) (n : Nat) (sess : Option SessionState) (now : Nat)
    (hProt : isProtectedEndpoint ep = true)
    (hInv : isSessionValid sess now = false) :
    authorizeGuiRequest ep n sess now = false := by
  cases ep <;> simp [isProtectedEndpoint] at hProt
  · simpa [authorizeGuiRequest] using hInv
  · simpa [authorizeGuiRequest] using hInv
  · cases sess with
    | none => simp [authorizeGuiRequest]
    | some s =>
        simp [isSessionValid] at hInv
        simp [authorizeGuiRequest]
        intro hEn hExp
        exact absurd hExp (by have := hInv hEn; omega)
  · cases sess with
    | none => simp [authorizeGuiRequest]
    | some s =>
        simp [isSessionValid] at hInv
        simp [authorizeGuiRequest]
        intro hEn hExp
        exact absurd hExp (by have := hInv hEn; omega)
  · cases sess with
    | none => simp [authorizeGuiRequest]
    | some s =>
        simp [isSessionValid] at hInv
        simp [authorizeGuiRequest]
        intro hEn hExp
        exact absurd hExp (by have := hInv hEn; omega)

theorem admin_endpoint_denies_non_admin
    (ep : GuiEndpoint) (n : Nat) (s : SessionState) (now : Nat)
    (hAdmin : isAdminEndpoint ep = true)
    (hNonAdmin : s.role ≠ .admin) :
    authorizeGuiRequest ep n (some s) now = false := by
  cases ep <;> simp [isAdminEndpoint] at hAdmin
  all_goals
    simp [authorizeGuiRequest]
    intro _ _ hEq
    exact hNonAdmin hEq

/-! ## 3. Adapter Path Containment (`LocalDir` and `SFTP`) -/

inductive PathSegment where
  | normal (name : String)
  | dot
  | dotDot
  | empty
  | hasSlashOrBackslash
  | hasNul
  deriving DecidableEq, Repr

def isSafeSegment : PathSegment → Bool
  | .normal _ => true
  | _ => false

/-- Every segment of a validated adapter key must be `.normal`. -/
def isValidAdapterKey (segs : List PathSegment) : Bool :=
  !segs.isEmpty && segs.all isSafeSegment

/-- Relative depth from adapter root when walking segments (`none` = escaped root). -/
def walkDepth : Nat → List PathSegment → Option Nat
  | d, [] => some d
  | d, .normal _ :: rest => walkDepth (d + 1) rest
  | d, .dot :: rest => walkDepth d rest
  | 0, .dotDot :: _ => none
  | d + 1, .dotDot :: rest => walkDepth d rest
  | _, .empty :: _ => none
  | _, .hasSlashOrBackslash :: _ => none
  | _, .hasNul :: _ => none

theorem walkDepth_safe_stays_strictly_inside
    (segs : List PathSegment) (d : Nat)
    (hAll : ∀ s, s ∈ segs → isSafeSegment s = true) :
    walkDepth d segs = some (d + segs.length) := by
  induction segs generalizing d with
  | nil => simp [walkDepth]
  | cons s rest ih =>
      have hs : isSafeSegment s = true := hAll s (by simp)
      have hrest : ∀ x, x ∈ rest → isSafeSegment x = true := fun x hx => hAll x (by simp [hx])
      cases s with
      | normal name =>
          simp [walkDepth]
          rw [ih (d + 1) hrest]
          congr 1
          omega
      | dot => simp [isSafeSegment] at hs
      | dotDot => simp [isSafeSegment] at hs
      | empty => simp [isSafeSegment] at hs
      | hasSlashOrBackslash => simp [isSafeSegment] at hs
      | hasNul => simp [isSafeSegment] at hs

theorem validAdapterKey_confined_under_root (segs : List PathSegment)
    (hValid : isValidAdapterKey segs = true) :
    ∃ depth, walkDepth 0 segs = some depth ∧ depth ≥ 1 := by
  simp [isValidAdapterKey] at hValid
  obtain ⟨hNe, hAll⟩ := hValid
  refine ⟨segs.length, ?_, ?_⟩
  · have hWalk := walkDepth_safe_stays_strictly_inside segs 0 hAll
    simpa using hWalk
  · cases segs with
    | nil => contradiction
    | cons _ _ => simp

/-! ## 4. Mounted Bucket Dispatch & Read-Only Enforcement -/

inductive BucketOp where
  | headObject
  | getObject
  | listObjectsV2
  | putObject
  | deleteObject
  | createBucket
  | deleteBucket
  deriving DecidableEq, Repr

def isMutationOp : BucketOp → Bool
  | .putObject => true
  | .deleteObject => true
  | _ => false

inductive DispatchTarget where
  | nativeStorage
  | adapter
  | deniedReadOnly
  | deniedMountConflict
  deriving DecidableEq, Repr

def dispatchBucketOp (isMounted : Bool) (readOnly : Bool) (op : BucketOp) : DispatchTarget :=
  if isMounted then
    match op with
    | .createBucket | .deleteBucket => .deniedMountConflict
    | .putObject | .deleteObject =>
        if readOnly then .deniedReadOnly else .adapter
    | .headObject | .getObject | .listObjectsV2 => .adapter
  else
    .nativeStorage

theorem readOnly_mount_denies_all_mutations (op : BucketOp)
    (hMut : isMutationOp op = true) :
    dispatchBucketOp true true op = .deniedReadOnly := by
  cases op <;> simp [isMutationOp] at hMut
  all_goals simp [dispatchBucketOp]

theorem mounted_bucket_never_dispatches_native (readOnly : Bool) (op : BucketOp) :
    dispatchBucketOp true readOnly op ≠ .nativeStorage := by
  cases op <;> cases readOnly <;> simp [dispatchBucketOp]

theorem mounted_bucket_protected_from_create_delete (readOnly : Bool) :
    dispatchBucketOp true readOnly .createBucket = .deniedMountConflict ∧
    dispatchBucketOp true readOnly .deleteBucket = .deniedMountConflict := by
  simp [dispatchBucketOp]

/-! ## 5. SFTP Auth Redaction (Env-Var Indirection Preserved, Inline Secrets Stripped) -/

inductive SftpAuthModel where
  | passwordEnv (envVar : String)
  | passwordInline (secret : String)
  | privateKeyPath (path : String) (passphraseEnv : Option String) (passphraseInline : Option String)
  | privateKeyEnv (envVar : String) (passphraseEnv : Option String)
  deriving DecidableEq, Repr

def containsInlineSecret : SftpAuthModel → Bool
  | .passwordEnv _ => false
  | .passwordInline _ => true
  | .privateKeyPath _ _ (some _) => true
  | .privateKeyPath _ _ none => false
  | .privateKeyEnv _ _ => false

def redactSftpAuth : SftpAuthModel → SftpAuthModel
  | .passwordEnv v => .passwordEnv v
  | .passwordInline _ => .passwordEnv "<redacted>"
  | .privateKeyPath p env _ => .privateKeyPath p env none
  | .privateKeyEnv v env => .privateKeyEnv v env

theorem redactSftpAuth_has_no_inline_secret (auth : SftpAuthModel) :
    containsInlineSecret (redactSftpAuth auth) = false := by
  cases auth with
  | passwordEnv _ => rfl
  | passwordInline _ => rfl
  | privateKeyPath _ _ p => cases p <;> rfl
  | privateKeyEnv _ _ => rfl

theorem redactSftpAuth_preserves_env_auth (v : String) :
    redactSftpAuth (.passwordEnv v) = .passwordEnv v := rfl

/-! ## 6. Separate Public S3 Listener vs Opt-In Admin/Console Listener Isolation -/

inductive ListenerKind where
  | publicS3
  | adminApi
  deriving DecidableEq, Repr

def servesAdminEndpoint (listener : ListenerKind) (adminEnabled : Bool) : Bool :=
  match listener with
  | .publicS3 => false
  | .adminApi => adminEnabled

theorem publicS3Listener_never_serves_admin_api (adminEnabled : Bool) :
    servesAdminEndpoint .publicS3 adminEnabled = false := rfl

theorem disabledAdminListener_exposes_no_admin_surface (listener : ListenerKind) :
    servesAdminEndpoint listener false = false := by
  cases listener <;> rfl

/-! ## 7. Admin Lockout Prevention, Mount Disjointness, and Object Preview Sandboxing -/

/-- Guarded admin-user deletion: denies self-delete and denies deleting the last enabled admin. -/
def allowDeleteUser (isSelf : Bool) (targetIsEnabledAdmin : Bool) (enabledAdmins : Nat) : Bool :=
  !isSelf && (!targetIsEnabledAdmin || enabledAdmins > 1)

def remainingEnabledAdmins
    (isSelf : Bool) (targetIsEnabledAdmin : Bool) (enabledAdmins : Nat) : Nat :=
  if allowDeleteUser isSelf targetIsEnabledAdmin enabledAdmins && targetIsEnabledAdmin then
    enabledAdmins - 1
  else
    enabledAdmins

theorem deleteUser_preserves_at_least_one_admin
    (isSelf : Bool) (targetIsEnabledAdmin : Bool) (enabledAdmins : Nat)
    (hInit : enabledAdmins ≥ 1) :
    remainingEnabledAdmins isSelf targetIsEnabledAdmin enabledAdmins ≥ 1 := by
  cases isSelf <;> cases targetIsEnabledAdmin <;> simp [remainingEnabledAdmins, allowDeleteUser]
  · exact hInit
  · split <;> omega
  · exact hInit
  · exact hInit

/-- Rejects mounting a bucket name if a native bucket with the same name already exists. -/
def allowMountBucket (nativeExists : Bool) : Bool := !nativeExists

theorem mountBucket_never_shadows_native (nativeExists : Bool)
    (hAllow : allowMountBucket nativeExists = true) :
    nativeExists = false := by
  cases nativeExists <;> simp [allowMountBucket] at hAllow ⊢

structure ObjectDownloadHeaders where
  sandboxedCsp : Bool
  nosniff : Bool
  deriving DecidableEq, Repr

def buildObjectDownloadHeaders : ObjectDownloadHeaders :=
  { sandboxedCsp := true, nosniff := true }

theorem objectDownload_always_sandboxed :
    buildObjectDownloadHeaders.sandboxedCsp = true ∧
    buildObjectDownloadHeaders.nosniff = true := by
  simp [buildObjectDownloadHeaders]

end Soko.AdaptersAndGuiAuth
