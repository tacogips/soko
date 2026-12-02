/-!
Formal specification and proofs for `soko-storage`:
1. Packed segment append transition establishing bounds and pairwise disjointness.
2. Physical offset translation bounds and zero cross-object byte leakage.
3. Reader-pinned immutable overwrite & unpinned reclamation transition model.
4. Compaction read-equivalence.
-/

namespace Soko.StorageEngine

/-- Location of an object's immutable payload inside a packed segment file. -/
structure PackedEntry where
  segmentId : Nat
  offset : Nat
  length : Nat
  deriving Repr, DecidableEq

/-- Translate a logical inclusive byte range `[rFirst, rLast]` into a physical segment range. -/
def translatePackedRange (entry : PackedEntry) (rFirst rLast : Nat) : Nat × Nat :=
  (entry.offset + rFirst, entry.offset + rLast)

/--
If a logical range `[rFirst, rLast]` is valid within `entry.length`, and `entry`
fits within `segmentLen`, then the translated physical range lies strictly inside
both `[entry.offset, entry.offset + entry.length)` and `[0, segmentLen)`.
-/
theorem packed_range_bounds
    {entry : PackedEntry} {segLen rFirst rLast : Nat}
    (hEntry : entry.offset + entry.length ≤ segLen)
    (hRange : rFirst ≤ rLast ∧ rLast < entry.length) :
    let (pFirst, pLast) := translatePackedRange entry rFirst rLast
    entry.offset ≤ pFirst ∧
      pFirst ≤ pLast ∧
      pLast < entry.offset + entry.length ∧
      pLast < segLen := by
  simp only [translatePackedRange]
  omega

/--
If two entries in the same packed segment are disjoint (`e1` ends at or before `e2` begins),
then any valid physical byte read from `e1` is strictly disjoint from any physical byte
read from `e2` (preventing cross-object data leakage).
-/
theorem packed_no_cross_object_leak
    {e1 e2 : PackedEntry} {i1 i2 : Nat}
    (hDisjoint : e1.offset + e1.length ≤ e2.offset)
    (h1 : i1 < e1.length) :
    e1.offset + i1 < e2.offset + i2 := by
  omega

/-- Append-only packed segment state tracking committed length and all placed entries. -/
structure PackedSegment where
  segmentId : Nat
  committedLen : Nat
  entries : List PackedEntry

/-- Invariant: every entry in the segment fits within `committedLen` and has matching `segmentId`. -/
def PackedSegment.WellFormed (s : PackedSegment) : Prop :=
  ∀ e ∈ s.entries, e.segmentId = s.segmentId ∧ e.offset + e.length ≤ s.committedLen

/-- Append a new payload of `payloadLen` bytes at `s.committedLen`. -/
def PackedSegment.append (s : PackedSegment) (payloadLen : Nat) : PackedSegment × PackedEntry :=
  let newEntry : PackedEntry :=
    { segmentId := s.segmentId, offset := s.committedLen, length := payloadLen }
  ({ segmentId := s.segmentId
     committedLen := s.committedLen + payloadLen
     entries := newEntry :: s.entries }, newEntry)

/--
Appending to a well-formed segment preserves `WellFormed` and establishes that
the newly appended entry is strictly disjoint from every previously placed entry.
-/
theorem append_preserves_wellFormed_and_disjoint
    {s : PackedSegment} (hWf : s.WellFormed) (payloadLen : Nat) :
    let (s', newEntry) := s.append payloadLen
    s'.WellFormed ∧
      newEntry.offset + newEntry.length ≤ s'.committedLen ∧
      ∀ old ∈ s.entries, old.offset + old.length ≤ newEntry.offset := by
  simp only [PackedSegment.append]
  refine ⟨?_, by omega, ?_⟩
  · intro e he
    simp only [List.mem_cons] at he
    rcases he with rfl | hOld
    · exact ⟨rfl, by simp only; omega⟩
    · have ⟨hId, hBound⟩ := hWf e hOld
      exact ⟨hId, by simp only; omega⟩
  · intro old hOld
    exact (hWf old hOld).2

/-- Hybrid routing rule: objects strictly smaller than `threshold` (when `threshold > 0`) use packed storage. -/
def usePackedStorage (threshold objectSize : Nat) : Bool :=
  decide (0 < threshold ∧ objectSize < threshold)

theorem disabled_packing_uses_blobs (objectSize : Nat) :
    usePackedStorage 0 objectSize = false := by
  simp [usePackedStorage]

theorem large_object_uses_blobs {threshold objectSize : Nat} (h : threshold ≤ objectSize) :
    usePackedStorage threshold objectSize = false := by
  unfold usePackedStorage
  simp only [decide_eq_false_iff_not]
  omega

/-! ### Immutable Overwrite, Reader Pinning, and Reclamation Transition Model -/

abbrev ByteStore := Nat → UInt8

/-- Physical immutable payload stored at a unique `locId`. -/
structure PhysicalObject where
  size : Nat
  bytes : ByteStore

/-- Committed metadata snapshot published in `redb` and `DashMap`. -/
structure MetaSnapshot where
  generation : Nat
  locId : Nat
  deriving Repr, DecidableEq

/-- Storage state modeling live index, physical payload store, and active reader pins. -/
structure StoreState where
  nextGen : Nat
  nextLoc : Nat
  index : String → Option MetaSnapshot
  payloads : Nat → Option PhysicalObject
  pins : Nat → Nat  -- active `LocationLease` refcount per `locId`

/-- Safety invariant: every live indexed location and every pinned reader location exists in `payloads`. -/
def StoreState.Safe (st : StoreState) : Prop :=
  (∀ loc, st.nextLoc ≤ loc → st.payloads loc = none) ∧
  (∀ k snap, st.index k = some snap → ∃ obj, st.payloads snap.locId = some obj) ∧
  (∀ loc, 0 < st.pins loc → ∃ obj, st.payloads loc = some obj)

/-- Publish an immutable overwrite for key `k` at a fresh `locId = st.nextLoc`. -/
def StoreState.publishOverwrite (st : StoreState) (k : String) (obj : PhysicalObject) : StoreState :=
  let loc := st.nextLoc
  let gen := st.nextGen
  { nextGen := gen + 1
    nextLoc := loc + 1
    index := fun k' => if k' = k then some ⟨gen, loc⟩ else st.index k'
    payloads := fun id => if id = loc then some obj else st.payloads id
    pins := st.pins }

/--
Immutable overwrite isolation: publishing a new version of key `k` preserves `Safe`
AND leaves any previously pinned location's bytes completely unchanged.
-/
theorem publishOverwrite_preserves_safe_and_pinned_reads
    {st : StoreState} (hSafe : st.Safe) (k : String) (newObj : PhysicalObject)
    {pinnedLoc : Nat} (hPinned : 0 < st.pins pinnedLoc) :
    let st' := st.publishOverwrite k newObj
    st'.Safe ∧ st'.payloads pinnedLoc = st.payloads pinnedLoc := by
  rcases hSafe with ⟨hFresh, hIdx, hPins⟩
  have hPinExists : ∃ obj, st.payloads pinnedLoc = some obj := hPins pinnedLoc hPinned
  have hPinNeNew : pinnedLoc ≠ st.nextLoc := by
    intro hEq
    subst hEq
    have hNone := hFresh st.nextLoc (Nat.le_refl _)
    rcases hPinExists with ⟨obj, hSome⟩
    rw [hNone] at hSome
    cases hSome
  refine ⟨⟨?_, ?_, ?_⟩, ?_⟩
  · intro loc hGe
    simp only [StoreState.publishOverwrite] at hGe ⊢
    have hNe : loc ≠ st.nextLoc := by omega
    simp [hNe, hFresh loc (by omega)]
  · intro k' snap hLookup
    simp only [StoreState.publishOverwrite] at hLookup ⊢
    split at hLookup
    · injection hLookup with hSnap
      subst hSnap
      exact ⟨newObj, by simp⟩
    · have ⟨obj, hObj⟩ := hIdx k' snap hLookup
      by_cases hEq : snap.locId = st.nextLoc
      · simp [hEq]
      · exact ⟨obj, by simp [hEq, hObj]⟩
  · intro loc hPos
    simp only [StoreState.publishOverwrite] at hPos ⊢
    have ⟨obj, hObj⟩ := hPins loc hPos
    by_cases hEq : loc = st.nextLoc
    · simp [hEq]
    · exact ⟨obj, by simp [hEq, hObj]⟩
  · simp [StoreState.publishOverwrite, hPinNeNew]

/-- Reclaim a physical location only when unreferenced by `index` and unpinned (`pins loc = 0`). -/
def StoreState.reclaimLocation (st : StoreState) (loc : Nat) : StoreState :=
  { st with payloads := fun id => if id = loc then none else st.payloads id }

/-- Reclaiming an unreferenced, unpinned location preserves `StoreState.Safe`. -/
theorem reclaimLocation_preserves_safe
    {st : StoreState} (hSafe : st.Safe) {loc : Nat}
    (hUnref : ∀ k snap, st.index k = some snap → snap.locId ≠ loc)
    (hUnpinned : st.pins loc = 0) :
    (st.reclaimLocation loc).Safe := by
  rcases hSafe with ⟨hFresh, hIdx, hPins⟩
  refine ⟨?_, ?_, ?_⟩
  · intro id hGe
    simp only [StoreState.reclaimLocation] at hGe ⊢
    split
    · rfl
    · exact hFresh id hGe
  · intro k snap hLookup
    simp only [StoreState.reclaimLocation] at hLookup ⊢
    have hNe : snap.locId ≠ loc := hUnref k snap hLookup
    simp [hNe]
    exact hIdx k snap hLookup
  · intro id hPos
    simp only [StoreState.reclaimLocation] at hPos ⊢
    have hNe : id ≠ loc := by
      intro hEq
      subst hEq
      omega
    simp [hNe]
    exact hPins id hPos

/-! ### Compaction Read-Equivalence -/

def readEntryByte (store : ByteStore) (entry : PackedEntry) (i : Nat) : UInt8 :=
  store (entry.offset + i)

def CompactedCopy (oldStore newStore : ByteStore) (oldEntry newEntry : PackedEntry) : Prop :=
  newEntry.length = oldEntry.length ∧
    ∀ i, i < oldEntry.length → newStore (newEntry.offset + i) = oldStore (oldEntry.offset + i)

theorem compaction_preserves_reads
    {oldStore newStore : ByteStore} {oldEntry newEntry : PackedEntry}
    (hCopy : CompactedCopy oldStore newStore oldEntry newEntry)
    {i : Nat} (hi : i < oldEntry.length) :
    readEntryByte newStore newEntry i = readEntryByte oldStore oldEntry i := by
  unfold readEntryByte
  exact hCopy.2 i hi

theorem compaction_preserves_range_reads
    {oldStore newStore : ByteStore} {oldEntry newEntry : PackedEntry}
    (hCopy : CompactedCopy oldStore newStore oldEntry newEntry)
    {rFirst rLast j : Nat}
    (hRange : rFirst ≤ rLast ∧ rLast < oldEntry.length)
    (hj : rFirst ≤ j ∧ j ≤ rLast) :
    readEntryByte newStore newEntry j = readEntryByte oldStore oldEntry j := by
  apply compaction_preserves_reads hCopy
  omega

/-! ### Bounded FD Budget & Single-Block `Bytes` Fast-Path Dispatch -/

/-- Pinned directory FDs for 1-level 256-shard `objects/` + `tmp/` + `segments/`. -/
def pinnedDirFdCount : Nat := 256 + 2

/-- Configuration for server file-descriptor budgeting against `RLIMIT_NOFILE`. -/
structure FdBudget where
  fdCacheCap : Nat
  maxConcurrentReads : Nat
  reserve : Nat
  rlimitNofile : Nat

def FdBudget.totalNeeded (b : FdBudget) : Nat :=
  pinnedDirFdCount + b.fdCacheCap + b.maxConcurrentReads + b.reserve

def FdBudget.Valid (b : FdBudget) : Prop :=
  b.totalNeeded ≤ b.rlimitNofile

/-- Under a valid `FdBudget`, any live combination of cached FDs and active-reader evicted FDs fits in `rlimitNofile`. -/
theorem fdBudget_within_rlimit
    {b : FdBudget} (hValid : b.Valid)
    {cachedOpen activeEvicted : Nat}
    (hCached : cachedOpen ≤ b.fdCacheCap)
    (hActive : activeEvicted ≤ b.maxConcurrentReads) :
    pinnedDirFdCount + cachedOpen + activeEvicted + b.reserve ≤ b.rlimitNofile := by
  unfold FdBudget.Valid FdBudget.totalNeeded at hValid
  omega

/-- Read dispatch mode for the `pread` / TLS path. -/
inductive ReadDispatch where
  | empty
  | singleBlock (len : Nat)
  | streamed (len : Nat)
  deriving Repr, DecidableEq

/-- Dispatch a resolved slice length to single-block `Bytes` fast path or chunked streaming. -/
def chooseReadDispatch (inlineThreshold sliceLen : Nat) : ReadDispatch :=
  if sliceLen = 0 then
    .empty
  else if sliceLen ≤ inlineThreshold then
    .singleBlock sliceLen
  else
    .streamed sliceLen

/-- Single-block fast path always allocates strictly positive bytes bounded by `inlineThreshold`. -/
theorem singleBlock_dispatch_bounded
    {inlineThreshold sliceLen n : Nat}
    (h : chooseReadDispatch inlineThreshold sliceLen = .singleBlock n) :
    0 < n ∧ n = sliceLen ∧ n ≤ inlineThreshold := by
  unfold chooseReadDispatch at h
  split at h
  · cases h
  · split at h
    · injection h with hn
      subst hn
      omega
    · cases h

end Soko.StorageEngine
