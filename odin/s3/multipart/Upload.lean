/-!
A list-level model of the reader fill of a bounded multipart upload, and the arithmetic that it needs.

The statements about division, the plan, the extents and the W×D ≤ B check are about a second copy of
that arithmetic in this file, not about the shipped code. The shipped code calls `odin/s3/layout` and
`odin/s3/parts`; the theorems about them are `odin/s3/layout/proofs/Cut.lean` and
`odin/s3/parts/proofs/Cover.lean`, on code extracted from the Odin source.

* No `sorry`, no admits, no new axioms, no `native_decide`, no runtime or FFI bindings.
* Definitions are over unbounded `Nat`. The u64 / int / u32 fit obligations are stated as
  separate theorems (`extent_fits_u64`, `slots_fit_u64`, `count_fits_u32`, `size_fits_int`,
  `counts_fit_int`). The threshold probe (`probe_split`, `probe_single_iff`,
  `probe_consumed`) is modeled at list level next to the slot fill.
* Scope: ceiling division and its minimal upper bound; feasibility of D = max P ⌈S/M⌉ and
  N = ⌈S/D⌉ for every 0 < S ≤ M × maxPart and rejection above that bound; extent
  adjacency, exact total, coverage and last/non-final lengths; `W × D ≤ B ↔ D ≤ B / W`;
  and, for the reader, that filling slots of D bytes with a one-byte probe/carry keeps the
  input in order (parts ++ rest = input), never issues more than M parts, never issues an
  empty part and detects excess iff the input exceeds M × D bytes.
* NOT covered: SHA-256, XML, HTTP, scheduling, retries, the OS, allocation. The state
  machine is covered by `upload.qnt` and the replay driver, not by these theorems.

Check with `mise exec -- lean odin/s3/multipart/Upload.lean`.
-/

namespace Upload

/-! ## Ceiling division (`ceil_div`: `q = n / d; if n % d != 0 { q += 1 }`) -/

def ceilDiv (n d : Nat) : Nat := n / d + (if n % d = 0 then 0 else 1)

theorem ceilDiv_of_mod_zero (n d : Nat) (h : n % d = 0) : ceilDiv n d = n / d := by
  simp [ceilDiv, h]

theorem ceilDiv_of_mod_ne (n d : Nat) (h : ¬ n % d = 0) : ceilDiv n d = n / d + 1 := by
  simp [ceilDiv, h]

/-- The Odin code never forms `n + d - 1`; it equals the stated definition. -/
theorem ceilDiv_eq (n d : Nat) (hd : 0 < d) : ceilDiv n d = (n + d - 1) / d := by
  have h := Nat.div_add_mod n d
  have hm := Nat.mod_lt n hd
  by_cases h0 : n % d = 0
  · rw [ceilDiv_of_mod_zero n d h0]
    have e : n + d - 1 = (d - 1) + d * (n / d) := by omega
    have hlt : d - 1 < d := by omega
    rw [e, Nat.add_mul_div_left _ _ hd, Nat.div_eq_of_lt hlt]
    omega
  · rw [ceilDiv_of_mod_ne n d h0]
    have m1 : d * (n / d + 1) = d * (n / d) + d := by rw [Nat.mul_add, Nat.mul_one]
    have e : n + d - 1 = (n % d - 1) + d * (n / d + 1) := by omega
    have hlt : n % d - 1 < d := by omega
    rw [e, Nat.add_mul_div_left _ _ hd, Nat.div_eq_of_lt hlt]
    omega

/-- `n ≤ ⌈n/d⌉ × d`. -/
theorem ceilDiv_ge (n d : Nat) (hd : 0 < d) : n ≤ ceilDiv n d * d := by
  have h := Nat.div_add_mod n d
  have hm := Nat.mod_lt n hd
  have c := Nat.mul_comm d (n / d)
  by_cases h0 : n % d = 0
  · rw [ceilDiv_of_mod_zero n d h0]
    omega
  · rw [ceilDiv_of_mod_ne n d h0, Nat.add_mul, Nat.one_mul]
    omega

/-- Minimality: any `q` with `n ≤ q × d` is at least `⌈n/d⌉`. -/
theorem ceilDiv_min (n d q : Nat) (hd : 0 < d) (h : n ≤ q * d) : ceilDiv n d ≤ q := by
  have h1 := Nat.div_add_mod n d
  have hm := Nat.mod_lt n hd
  have c := Nat.mul_comm d (n / d)
  by_cases h0 : n % d = 0
  · rw [ceilDiv_of_mod_zero n d h0]
    apply Decidable.byContradiction
    intro hc
    have hc' : q + 1 ≤ n / d := by omega
    have h2 := Nat.mul_le_mul_right d hc'
    have e : (q + 1) * d = q * d + d := by rw [Nat.add_mul, Nat.one_mul]
    omega
  · rw [ceilDiv_of_mod_ne n d h0]
    apply Decidable.byContradiction
    intro hc
    have hc' : q ≤ n / d := by omega
    have h2 := Nat.mul_le_mul_right d hc'
    omega

theorem ceilDiv_pos (n d : Nat) (hn : 0 < n) (hd : 0 < d) : 0 < ceilDiv n d := by
  apply Nat.pos_of_ne_zero
  intro hz
  have h := ceilDiv_ge n d hd
  rw [hz, Nat.zero_mul] at h
  omega

/-! ## Plan feasibility (`plan_core`, known size above the threshold)

`D = max P ⌈S/M⌉`, `N = ⌈S/D⌉`, with `M` the part cap and `maxP` the part-size cap. -/

theorem feasible (S M P maxP : Nat) (hM : 0 < M) (hP : 0 < P) (hPm : P ≤ maxP)
    (hS : 0 < S) (hSm : S ≤ M * maxP) :
    P ≤ max P (ceilDiv S M) ∧ max P (ceilDiv S M) ≤ maxP ∧
    1 ≤ ceilDiv S (max P (ceilDiv S M)) ∧ ceilDiv S (max P (ceilDiv S M)) ≤ M := by
  have c0 := Nat.mul_comm M maxP
  have hc : ceilDiv S M ≤ maxP := ceilDiv_min S M maxP hM (by omega)
  have hDpos : 0 < max P (ceilDiv S M) := by omega
  have hD1 : P ≤ max P (ceilDiv S M) := by omega
  have hD2 : max P (ceilDiv S M) ≤ maxP := by omega
  have hg := ceilDiv_ge S M hM
  have hN := ceilDiv_pos S (max P (ceilDiv S M)) hS hDpos
  have h3 := Nat.mul_le_mul_right M (show ceilDiv S M ≤ max P (ceilDiv S M) by omega)
  have c := Nat.mul_comm M (max P (ceilDiv S M))
  have hle : ceilDiv S (max P (ceilDiv S M)) ≤ M :=
    ceilDiv_min S (max P (ceilDiv S M)) M hDpos (by omega)
  exact ⟨hD1, hD2, by omega, hle⟩

/-- Above `M × maxP` bytes the chosen part size exceeds the cap, so the plan is rejected
before Create. -/
theorem reject_above (S M P maxP : Nat) (hM : 0 < M) (h : M * maxP < S) :
    maxP < max P (ceilDiv S M) := by
  apply Decidable.byContradiction
  intro hn
  have hc : ceilDiv S M ≤ maxP := by omega
  have hg := ceilDiv_ge S M hM
  have h3 := Nat.mul_le_mul_right M hc
  have c := Nat.mul_comm M maxP
  omega

/-! ## Extents (`part_extent`)

Parts are 0-based here: part `k` (Odin part number `k + 1`) starts at `k × D` and has
length `min D (S - k × D)`. -/

theorem offset_lt (S D k : Nat) (hD : 0 < D) (hk : k < ceilDiv S D) : k * D < S := by
  apply Decidable.byContradiction
  intro h
  have hs : S ≤ k * D := by omega
  have h2 := ceilDiv_min S D k hD hs
  omega

/-- Exact total and last-length bounds: the last part ends exactly at `S`, is nonempty and
at most `D`. -/
theorem last_extent (S D k : Nat) (hD : 0 < D) (hk : k + 1 = ceilDiv S D) :
    k * D + min D (S - k * D) = S ∧ 1 ≤ min D (S - k * D) ∧ min D (S - k * D) ≤ D := by
  have h1 := offset_lt S D k hD (by omega)
  have h2 := ceilDiv_ge S D hD
  rw [← hk] at h2
  have e : (k + 1) * D = k * D + D := by rw [Nat.add_mul, Nat.one_mul]
  refine ⟨by omega, by omega, by omega⟩

/-- Adjacency: a non-final part has length `D` and the next part starts where it ends. -/
theorem nonfinal_extent (S D k : Nat) (hD : 0 < D) (hk : k + 1 < ceilDiv S D) :
    min D (S - k * D) = D ∧ (k + 1) * D = k * D + min D (S - k * D) := by
  have h1 := offset_lt S D (k + 1) hD hk
  have e : (k + 1) * D = k * D + D := by rw [Nat.add_mul, Nat.one_mul]
  refine ⟨by omega, by omega⟩

/-- Coverage: every byte below `S` lies in exactly the extent of part `x / D`
(uniqueness follows from adjacency). -/
theorem cover (S D x : Nat) (hD : 0 < D) (hx : x < S) :
    ∃ k, k < ceilDiv S D ∧ k * D ≤ x ∧ x < k * D + min D (S - k * D) := by
  have h3 := Nat.div_add_mod x D
  have hm := Nat.mod_lt x hD
  have c := Nat.mul_comm D (x / D)
  refine ⟨x / D, ?_, by omega, by omega⟩
  apply Decidable.byContradiction
  intro hn
  have hn' : ceilDiv S D ≤ x / D := by omega
  have h1 := Nat.mul_le_mul_right D hn'
  have h2 := ceilDiv_ge S D hD
  omega

/-! ## Memory budget: `W × D ≤ B ↔ D ≤ B / W` (division before multiplication) -/

theorem budget_iff (W D B : Nat) (hW : 0 < W) : W * D ≤ B ↔ D ≤ B / W := by
  have h2 := Nat.div_add_mod B W
  have hm := Nat.mod_lt B hW
  constructor
  · intro h
    apply Decidable.byContradiction
    intro hn
    have hn' : B / W + 1 ≤ D := by omega
    have h1 := Nat.mul_le_mul_left W hn'
    have e : W * (B / W + 1) = W * (B / W) + W := by rw [Nat.mul_add, Nat.mul_one]
    omega
  · intro h
    have h1 := Nat.mul_le_mul_left W h
    omega

/-! ## Fit obligations (u64, int, u32) -/

/-- Every extent offset of a source below 2^64 fits u64, so the `i - 1 > max / d` guard of
`part_extent` never fires for `i ≤ N`. -/
theorem extent_fits_u64 (S D k : Nat) (hD : 0 < D) (hS : S < 18446744073709551616)
    (hk : k < ceilDiv S D) : k * D < 18446744073709551616 := by
  have := offset_lt S D k hD hk
  omega

/-- With at most 64 workers and parts of at most 5 GiB, `W × D` fits u64. -/
theorem slots_fit_u64 (W D : Nat) (hW : W ≤ 64) (hD : D ≤ 5368709120) :
    W * D < 18446744073709551616 := by
  have h := Nat.mul_le_mul hW hD
  omega

/-- The part count fits u32 (the cap is 10 000). -/
theorem count_fits_u32 (N M : Nat) (h : N ≤ M) (hM : M ≤ 10000) : N < 4294967296 := by
  omega

/-- Part sizes and thresholds are at most 5 GiB, so the platform `int` conversions of
`plan_core` (`p > u64(max(int))` and `d > u64(max(int))`) never reject a size the protocol
allows, even for a signed 64-bit `int` (`2^63 - 1`). -/
theorem size_fits_int (D : Nat) (h : D ≤ 5368709120) : D ≤ 9223372036854775807 := by
  omega

/-- The slot count (at most 64) and the part count (at most 10 000) fit `int` as well. -/
theorem counts_fit_int (W N : Nat) (hW : W ≤ 64) (hN : N ≤ 10000) :
    W ≤ 9223372036854775807 ∧ N ≤ 9223372036854775807 := by
  omega

/-! ## Reader fill with probe and carry

Model: the input is a list; a slot holds `D` elements; after each full slot one more element
is probed and, if present, carried into the next slot. `chunks D m l` cuts at most `m` parts
and returns the unconsumed rest. The head of `rest` is the probe/carry element. -/

def cat {α : Type} : List (List α) → List α
  | [] => []
  | x :: xs => x ++ cat xs

def chunks {α : Type} (D : Nat) : Nat → List α → List (List α) × List α
  | 0, l => ([], l)
  | _ + 1, [] => ([], [])
  | m + 1, a :: as =>
      ((a :: as).take D :: (chunks D m ((a :: as).drop D)).1,
       (chunks D m ((a :: as).drop D)).2)

theorem cat_cons {α : Type} (x : List α) (xs : List (List α)) : cat (x :: xs) = x ++ cat xs := rfl

theorem chunks_snd_zero {α : Type} (D : Nat) (l : List α) : (chunks D 0 l).2 = l := rfl

theorem chunks_fst_cons {α : Type} (D m : Nat) (a : α) (as : List α) :
    (chunks D (m + 1) (a :: as)).1 =
      (a :: as).take D :: (chunks D m ((a :: as).drop D)).1 := rfl

theorem chunks_snd_cons {α : Type} (D m : Nat) (a : α) (as : List α) :
    (chunks D (m + 1) (a :: as)).2 = (chunks D m ((a :: as).drop D)).2 := rfl

/-- Parts followed by the rest reproduce the input exactly: no byte is lost, duplicated or
reordered, including the probe/carry element. In particular the concatenated parts are a
prefix of the input. -/
theorem chunks_cat {α : Type} (D : Nat) :
    ∀ (m : Nat) (l : List α), cat (chunks D m l).1 ++ (chunks D m l).2 = l
  | 0, l => rfl
  | _ + 1, [] => rfl
  | m + 1, a :: as => by
      rw [chunks_fst_cons, chunks_snd_cons, cat_cons, List.append_assoc,
        chunks_cat D m ((a :: as).drop D), List.take_append_drop]

theorem chunks_prefix {α : Type} (D m : Nat) (l : List α) :
    ∃ t, cat (chunks D m l).1 ++ t = l :=
  ⟨(chunks D m l).2, chunks_cat D m l⟩

/-- At most `m` parts are ever cut: no request numbered `m + 1` exists. -/
theorem chunks_count {α : Type} (D : Nat) :
    ∀ (m : Nat) (l : List α), (chunks D m l).1.length ≤ m
  | 0, l => by simp [chunks]
  | _ + 1, [] => by simp [chunks]
  | m + 1, a :: as => by
      rw [chunks_fst_cons, List.length_cons]
      have h := chunks_count D m ((a :: as).drop D)
      omega

/-- With `D > 0` every part is nonempty (no empty part is sent) and at most `D` long. -/
theorem chunks_parts {α : Type} (D : Nat) (hD : 0 < D) :
    ∀ (m : Nat) (l : List α) (p : List α), p ∈ (chunks D m l).1 →
      0 < p.length ∧ p.length ≤ D
  | 0, l, p, hp => by simp [chunks] at hp
  | _ + 1, [], p, hp => by simp [chunks] at hp
  | m + 1, a :: as, p, hp => by
      rw [chunks_fst_cons] at hp
      rcases List.mem_cons.mp hp with h | h
      · rw [h, List.length_take, List.length_cons]
        constructor <;> omega
      · exact chunks_parts D hD m ((a :: as).drop D) p h

/-- The rest is empty exactly when the input fits in `m` parts of `D`. -/
theorem chunks_rest_nil {α : Type} (D : Nat) :
    ∀ (m : Nat) (l : List α), (chunks D m l).2 = [] ↔ l.length ≤ m * D
  | 0, l => by
      rw [chunks_snd_zero, Nat.zero_mul]
      constructor
      · intro h
        subst h
        exact Nat.le_refl 0
      · intro h
        cases l with
        | nil => rfl
        | cons a as =>
          exfalso
          rw [List.length_cons] at h
          omega
  | m + 1, [] => ⟨fun _ => Nat.zero_le _, fun _ => rfl⟩
  | m + 1, a :: as => by
      rw [chunks_snd_cons, chunks_rest_nil D m ((a :: as).drop D), List.length_drop,
        List.length_cons, Nat.add_mul, Nat.one_mul]
      constructor <;> intro h <;> omega

/-- Excess input is detected (rest nonempty) after `m` parts, with no part `m + 1`. -/
theorem overflow_detected {α : Type} (D m : Nat) (l : List α) (h : m * D < l.length) :
    (chunks D m l).2 ≠ [] := by
  intro hn
  have := (chunks_rest_nil D m l).mp hn
  omega

/-! ## Threshold probe (`flow_probe`)

The driver first fills `T` bytes and then probes one more. `l.take T` is the first fill and
`l.drop T` what remains: the probe decides between Single (nothing remains) and Create
(a probe byte exists, carried into the first slot or the next one). -/

/-- The first fill and the remainder reproduce the input: the probe byte is not lost. -/
theorem probe_split {α : Type} (T : Nat) (l : List α) : l.take T ++ l.drop T = l :=
  List.take_append_drop T l

/-- Single is selected exactly when nothing remains after `T` bytes (EOF with no extra byte,
including the empty input at `T = 0`). -/
theorem probe_single_iff {α : Type} (T : Nat) (l : List α) :
    l.drop T = [] ↔ l.length ≤ T := by
  constructor
  · intro h
    have h2 := congrArg List.length h
    simp only [List.length_drop, List.length_nil] at h2
    omega
  · intro h
    apply List.eq_nil_of_length_eq_zero
    rw [List.length_drop]
    omega

/-- When Create is issued, exactly `T + 1` bytes were consumed. -/
theorem probe_consumed {α : Type} (T : Nat) (l : List α) (h : T < l.length) :
    (l.take (T + 1)).length = T + 1 := by
  rw [List.length_take]
  omega

/-! ## Boundary vectors (kernel-evaluated, no `native_decide`)

P = 5 MiB = 5242880, maxPart = 5 GiB = 5368709120, M = 10000. -/

-- 10 000 × P succeeds with D = P and N = 10 000.
example : ceilDiv (10000 * 5242880) 10000 = 5242880 := by decide
example : ceilDiv (10000 * 5242880) 5242880 = 10000 := by decide
-- 10 000 × P + 1 grows D to P + 1 and still needs only 10 000 parts.
example : max 5242880 (ceilDiv (10000 * 5242880 + 1) 10000) = 5242881 := by decide
example : ceilDiv (10000 * 5242880 + 1) 5242881 = 10000 := by decide
-- 10 000 × 5 GiB succeeds, +1 is rejected (D exceeds 5 GiB).
example : max 5242880 (ceilDiv (10000 * 5368709120) 10000) = 5368709120 := by decide
example : ceilDiv (10000 * 5368709120) 5368709120 = 10000 := by decide
example : 5368709120 < max 5242880 (ceilDiv (10000 * 5368709120 + 1) 10000) := by decide
-- The largest u64 is rejected without forming any sum.
example : 5368709120 < max 5242880 (ceilDiv 18446744073709551615 10000) := by decide
-- P + 1 bytes need exactly two parts of P and 1.
example : ceilDiv 5242881 5242880 = 2 := by decide
example : min 5242880 (5242881 - 1 * 5242880) = 1 := by decide
-- W × D budget ±1: 8 slots of P fit in 8 × P bytes but not in one byte less.
example : 8 * 5242880 ≤ 41943040 := by decide
example : 41943039 / 8 < 5242880 := by decide

end Upload
