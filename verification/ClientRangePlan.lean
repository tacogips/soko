/-!
Formal specification and proofs for `soko-client` read orchestration:
1. Parallel range chunking produces an exact, disjoint, contiguous tiling of `[start, stop]`.
2. Validated `206` chunk assembly guarantees every byte written to the staging file
   comes from a single pinned server representation.
3. Coalesced range slicing recovers each original requested byte interval exactly.
-/

namespace Soko.ClientRangePlan

structure Chunk where
  first : Nat
  last : Nat
  deriving Repr, DecidableEq

def Chunk.length (c : Chunk) : Nat :=
  c.last - c.first + 1

def planChunksAux (start stop chunkSize fuel : Nat) : List Chunk :=
  match fuel with
  | 0 => []
  | fuel' + 1 =>
    if start > stop then
      []
    else
      let chunkEnd := min stop (start + chunkSize - 1)
      { first := start, last := chunkEnd } :: planChunksAux (chunkEnd + 1) stop chunkSize fuel'

def planChunks (start stop chunkSize : Nat) : List Chunk :=
  if chunkSize = 0 ∨ start > stop then
    []
  else
    planChunksAux start stop chunkSize (stop - start + 1)

def ExactTiling (start stop chunkSize : Nat) : List Chunk → Prop
  | [] => start > stop
  | [c] =>
    c.first = start ∧
    c.last = stop ∧
    c.first ≤ c.last ∧
    c.length ≤ chunkSize
  | c :: d :: rest =>
    c.first = start ∧
    c.first ≤ c.last ∧
    c.length ≤ chunkSize ∧
    c.last + 1 = d.first ∧
    d.first ≤ stop ∧
    ExactTiling d.first stop chunkSize (d :: rest)

private theorem planChunksAux_exactTiling
    (fuel start stop chunkSize : Nat)
    (hChunk : 0 < chunkSize)
    (hRange : start ≤ stop)
    (hFuel : stop - start + 1 ≤ fuel) :
    ExactTiling start stop chunkSize (planChunksAux start stop chunkSize fuel) := by
  induction fuel generalizing start with
  | zero => omega
  | succ fuel' ih =>
    unfold planChunksAux
    have hNotGt : ¬(start > stop) := by omega
    simp only [hNotGt, ↓reduceIte]
    let chunkEnd := min stop (start + chunkSize - 1)
    by_cases hDone : chunkEnd = stop
    · have hNext : planChunksAux (chunkEnd + 1) stop chunkSize fuel' = [] := by
        cases fuel' with
        | zero => rfl
        | succ f =>
          unfold planChunksAux
          have hGt : chunkEnd + 1 > stop := by omega
          simp [hGt]
      change ExactTiling start stop chunkSize ({ first := start, last := chunkEnd } :: planChunksAux (chunkEnd + 1) stop chunkSize fuel')
      rw [hNext]
      simp only [ExactTiling, Chunk.length]
      refine ⟨trivial, hDone, by omega, by omega⟩
    · have hNextRange : chunkEnd + 1 ≤ stop := by omega
      have hNextFuel : stop - (chunkEnd + 1) + 1 ≤ fuel' := by omega
      have hSub := ih (chunkEnd + 1) hNextRange hNextFuel
      change ExactTiling start stop chunkSize ({ first := start, last := chunkEnd } :: planChunksAux (chunkEnd + 1) stop chunkSize fuel')
      cases hList : planChunksAux (chunkEnd + 1) stop chunkSize fuel' with
      | nil =>
        rw [hList] at hSub
        simp only [ExactTiling] at hSub
        omega
      | cons d rest =>
        rw [hList] at hSub
        have hdFirst : d.first = chunkEnd + 1 := by
          cases rest with
          | nil => exact hSub.1
          | cons _ _ => exact hSub.1
        simp only [ExactTiling, Chunk.length]
        refine ⟨trivial, by omega, by omega, by omega, by omega, ?_⟩
        simpa [hdFirst] using hSub

theorem planChunks_exactTiling
    {start stop chunkSize : Nat}
    (hChunk : 0 < chunkSize)
    (hRange : start ≤ stop) :
    ExactTiling start stop chunkSize (planChunks start stop chunkSize) := by
  unfold planChunks
  have hCond : ¬(chunkSize = 0 ∨ start > stop) := by omega
  simp only [hCond, ↓reduceIte]
  exact planChunksAux_exactTiling (stop - start + 1) start stop chunkSize hChunk hRange (Nat.le_refl _)

def totalBytes : List Chunk → Nat
  | [] => 0
  | c :: rest => c.length + totalBytes rest

theorem exactTiling_totalBytes
    {start stop chunkSize : Nat} {cs : List Chunk}
    (hRange : start ≤ stop)
    (hTile : ExactTiling start stop chunkSize cs) :
    totalBytes cs = stop - start + 1 := by
  induction cs generalizing start with
  | nil =>
    simp only [ExactTiling] at hTile
    omega
  | cons c rest ih =>
    cases rest with
    | nil =>
      simp only [ExactTiling] at hTile
      simp only [totalBytes, Chunk.length]
      omega
    | cons d rest' =>
      simp only [ExactTiling] at hTile
      rcases hTile with ⟨hFirst, hLe, _, hAdj, hNextLe, hRest⟩
      have hSub := ih hNextLe hRest
      simp only [totalBytes, Chunk.length] at *
      omega

theorem planChunks_totalBytes
    {start stop chunkSize : Nat}
    (hChunk : 0 < chunkSize)
    (hRange : start ≤ stop) :
    totalBytes (planChunks start stop chunkSize) = stop - start + 1 :=
  exactTiling_totalBytes hRange (planChunks_exactTiling hChunk hRange)

/-! ### Validated Chunk Assembly & Single-Representation Integrity -/

/-- A server representation pinned by strong `etag`, total `size`, and byte contents. -/
structure Representation where
  etag : String
  size : Nat
  bytes : Nat → UInt8

/-- A received HTTP range response validated by `soko-client` before writing to staging. -/
structure ChunkResponse where
  status : Nat
  respFirst : Nat
  respLast : Nat
  respTotal : Nat
  respETag : String
  payload : Nat → UInt8
  payloadLen : Nat

/-- Strict client validation predicate required before accepting any chunk into staging. -/
def ValidatedChunk (rep : Representation) (expected : Chunk) (res : ChunkResponse) : Prop :=
  res.status = 206 ∧
  res.respFirst = expected.first ∧
  res.respLast = expected.last ∧
  res.respTotal = rep.size ∧
  res.respETag = rep.etag ∧
  res.payloadLen = expected.length ∧
  ∀ j, j < expected.length → res.payload j = rep.bytes (expected.first + j)

/-- Every byte index `i` in `[start, stop]` is covered by some chunk in an `ExactTiling`. -/
theorem exactTiling_covers_index
    {start stop chunkSize i : Nat} {cs : List Chunk}
    (hTile : ExactTiling start stop chunkSize cs)
    (hi : start ≤ i ∧ i ≤ stop) :
    ∃ c ∈ cs, c.first ≤ i ∧ i ≤ c.last := by
  induction cs generalizing start with
  | nil =>
    simp only [ExactTiling] at hTile
    omega
  | cons c rest ih =>
    cases rest with
    | nil =>
      simp only [ExactTiling] at hTile
      exact ⟨c, by simp, by omega, by omega⟩
    | cons d rest' =>
      simp only [ExactTiling] at hTile
      rcases hTile with ⟨hFirst, hLe, _, hAdj, hNextLe, hRest⟩
      by_cases hInC : i ≤ c.last
      · exact ⟨c, by simp, by omega, hInC⟩
      · have ⟨c', hMem, hGe, hLe'⟩ := ih hRest ⟨by omega, hi.2⟩
        exact ⟨c', List.mem_cons_of_mem c hMem, hGe, hLe'⟩

/--
If every chunk in `planChunks start stop chunkSize` receives a `ValidatedChunk` response
for `rep`, then for every byte index `i ∈ [start, stop]`, the unique covering chunk writes
the exact byte `rep.bytes i` to the staging file.
-/
theorem assembled_bytes_from_single_representation
    {rep : Representation} {start stop chunkSize i : Nat}
    (hChunk : 0 < chunkSize)
    (hRange : start ≤ stop)
    (hi : start ≤ i ∧ i ≤ stop)
    (responses : Chunk → ChunkResponse)
    (hValid : ∀ c ∈ planChunks start stop chunkSize, ValidatedChunk rep c (responses c)) :
    ∃ c ∈ planChunks start stop chunkSize,
      c.first ≤ i ∧ i ≤ c.last ∧
      (responses c).payload (i - c.first) = rep.bytes i := by
  have hTile := planChunks_exactTiling hChunk hRange
  have ⟨c, hMem, hGe, hLe⟩ := exactTiling_covers_index hTile hi
  have hVal := hValid c hMem
  have hLen : i - c.first < c.length := by
    unfold Chunk.length
    omega
  have hByte := hVal.2.2.2.2.2.2 (i - c.first) hLen
  have hIdx : c.first + (i - c.first) = i := by omega
  rw [hIdx] at hByte
  exact ⟨c, hMem, hGe, hLe, hByte⟩

/-! ### Coalesced Range Slicing Correctness -/

/--
If a requested sub-range `req` is contained within a validated merged range `merged`,
slicing `mergedRes.payload` at offset `(req.first - merged.first) + j` recovers
the exact byte `rep.bytes (req.first + j)` for every `j < req.length`.
-/
theorem coalesced_slice_preserves_request
    {rep : Representation} {merged req : Chunk} {mergedRes : ChunkResponse}
    (hValid : ValidatedChunk rep merged mergedRes)
    (hMergedWf : merged.first ≤ merged.last)
    (hReqWf : req.first ≤ req.last)
    (hContains : merged.first ≤ req.first ∧ req.last ≤ merged.last)
    {j : Nat} (hj : j < req.length) :
    mergedRes.payload ((req.first - merged.first) + j) = rep.bytes (req.first + j) := by
  have hInMerged : (req.first - merged.first) + j < merged.length := by
    unfold Chunk.length at *
    omega
  have hByte := hValid.2.2.2.2.2.2 ((req.first - merged.first) + j) hInMerged
  have hIdx : merged.first + ((req.first - merged.first) + j) = req.first + j := by omega
  rw [hIdx] at hByte
  exact hByte

/-- A contained request leaves the merged span unchanged and yields its exact bytes. -/
theorem contained_interval_preserves_exact_slice
    {rep : Representation} {span req : Chunk} {response : ChunkResponse}
    (hValid : ValidatedChunk rep span response)
    (hSpan : span.first ≤ span.last)
    (hReq : req.first ≤ req.last)
    (hContains : span.first ≤ req.first ∧ req.last ≤ span.last) :
    min span.first req.first = span.first ∧
    max span.last req.last = span.last ∧
    ∀ j, j < req.length →
      response.payload ((req.first - span.first) + j) = rep.bytes (req.first + j) := by
  refine ⟨Nat.min_eq_left hContains.1, Nat.max_eq_left hContains.2, ?_⟩
  intro j hj
  exact coalesced_slice_preserves_request hValid hSpan hReq hContains hj

end Soko.ClientRangePlan
