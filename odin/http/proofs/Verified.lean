/-
Standalone proofs for the pure arithmetic in `numeric.odin`. No runtime linkage,
no `sorry`, no added axioms. `M` stands for the u64 maximum (2^64 - 1); the
theorems hold for any bound, so they hold for that instance.

Scope: arithmetic only. These do not cover TLS, OS timing, file behaviour or
the byte-level state machine.
-/

namespace Http

/-- Odin `checked_step`: accept iff `acc <= (M - d) / b`. -/
def step (M b a d : Nat) : Option Nat :=
  if a ≤ (M - d) / b then some (a * b + d) else none

/-- The overflow test is exactly "the next value fits". -/
theorem fits_iff (M a b d : Nat) (hb : 0 < b) (hd : d ≤ M) :
    a ≤ (M - d) / b ↔ a * b + d ≤ M := by
  rw [Nat.le_div_iff_mul_le hb]
  generalize a * b = m
  omega

theorem step_some (M a b d v : Nat) (hb : 0 < b) (hd : d ≤ M)
    (h : step M b a d = some v) : v = a * b + d ∧ v ≤ M := by
  unfold step at h
  split at h
  · rename_i hle
    have h1 := (fits_iff M a b d hb hd).mp hle
    have h2 : a * b + d = v := Option.some.inj h
    exact ⟨h2.symm, by omega⟩
  · exact absurd h (by simp)

theorem step_none (M a b d : Nat) (hb : 0 < b) (hd : d ≤ M)
    (h : step M b a d = none) : M < a * b + d := by
  unfold step at h
  split at h
  · exact absurd h (by simp)
  · rename_i hn
    have : ¬ a * b + d ≤ M := fun hle => hn ((fits_iff M a b d hb hd).mpr hle)
    omega

/-- Digit loop of `parse_u64` over already-validated digit values. -/
def parseAux (M b : Nat) : Nat → List Nat → Option Nat
  | a, [] => some a
  | a, d :: ds =>
    match step M b a d with
    | some a' => parseAux M b a' ds
    | none => none

/-- Exact (unbounded) value of the digit string. -/
def exact (b : Nat) : Nat → List Nat → Nat
  | a, [] => a
  | a, d :: ds => exact b (a * b + d) ds

theorem le_mul_pos (a b : Nat) (hb : 0 < b) : a ≤ a * b := by
  cases b with
  | zero => exact absurd hb (by decide)
  | succ c => rw [Nat.mul_succ]; omega

theorem exact_ge (b : Nat) (hb : 0 < b) (ds : List Nat) :
    ∀ a, a ≤ exact b a ds := by
  induction ds with
  | nil => intro a; exact Nat.le_refl a
  | cons d ds ih =>
    intro a
    have h1 := ih (a * b + d)
    have h2 := le_mul_pos a b hb
    simp only [exact]
    omega

/-- Accepted result is exactly the mathematical value and fits. -/
theorem parse_some (M b : Nat) (hb : 0 < b) (ds : List Nat) (hds : ∀ d ∈ ds, d ≤ M) :
    ∀ a v, a ≤ M → parseAux M b a ds = some v → v = exact b a ds ∧ v ≤ M := by
  induction ds with
  | nil =>
    intro a v ha h
    simp only [parseAux] at h
    have : a = v := Option.some.inj h
    subst this
    exact ⟨rfl, ha⟩
  | cons d ds ih =>
    intro a v ha h
    simp only [parseAux] at h
    have hd : d ≤ M := hds d (List.mem_cons_self ..)
    have hds' : ∀ x ∈ ds, x ≤ M := fun x hx => hds x (List.mem_cons_of_mem _ hx)
    cases hs : step M b a d with
    | none => rw [hs] at h; exact absurd h (by simp)
    | some a' =>
      rw [hs] at h
      have ⟨e, hle⟩ := step_some M a b d a' hb hd hs
      have := ih hds' a' v hle h
      simp only [exact]
      rw [← e]
      exact this

/-- Rejection means the exact value exceeds the bound (no silent wrap). -/
theorem parse_none (M b : Nat) (hb : 0 < b) (ds : List Nat) (hds : ∀ d ∈ ds, d ≤ M) :
    ∀ a, a ≤ M → parseAux M b a ds = none → M < exact b a ds := by
  induction ds with
  | nil =>
    intro a ha h
    simp only [parseAux] at h
    exact absurd h (by simp)
  | cons d ds ih =>
    intro a ha h
    simp only [parseAux] at h
    have hd : d ≤ M := hds d (List.mem_cons_self ..)
    have hds' : ∀ x ∈ ds, x ≤ M := fun x hx => hds x (List.mem_cons_of_mem _ hx)
    cases hs : step M b a d with
    | none =>
      have h1 := step_none M a b d hb hd hs
      have h2 := exact_ge b hb ds (a * b + d)
      simp only [exact]
      omega
    | some a' =>
      rw [hs] at h
      have ⟨e, hle⟩ := step_some M a b d a' hb hd hs
      have := ih hds' a' hle h
      simp only [exact]
      rw [← e]
      exact this

/-- Odin `parse_u64`: nonempty digits only (an empty string is rejected). -/
def parseU64 (M b : Nat) (ds : List Nat) : Option Nat :=
  match ds with
  | [] => none
  | _ :: _ => parseAux M b 0 ds

theorem parseU64_nil (M b : Nat) : parseU64 M b [] = none := rfl

theorem parseU64_some (M b : Nat) (hb : 0 < b) (ds : List Nat) (hds : ∀ d ∈ ds, d ≤ M) (v : Nat)
    (h : parseU64 M b ds = some v) : ds ≠ [] ∧ v = exact b 0 ds ∧ v ≤ M := by
  cases ds with
  | nil => simp [parseU64] at h
  | cons d ds' =>
    have h' : parseAux M b 0 (d :: ds') = some v := h
    have := parse_some M b hb (d :: ds') hds 0 v (Nat.zero_le _) h'
    exact ⟨by simp, this⟩

theorem parseU64_none (M b : Nat) (hb : 0 < b) (ds : List Nat) (hds : ∀ d ∈ ds, d ≤ M)
    (h : parseU64 M b ds = none) : ds = [] ∨ M < exact b 0 ds := by
  cases ds with
  | nil => exact Or.inl rfl
  | cons d ds' =>
    have h' : parseAux M b 0 (d :: ds') = none := h
    exact Or.inr (parse_none M b hb (d :: ds') hds 0 (Nat.zero_le _) h')

/-- The u64 maximum used by `numeric.odin`. -/
def U64_MAX : Nat := 2 ^ 64 - 1

theorem u64_max_val : U64_MAX = 18446744073709551615 := rfl

theorem small_digit_le (d b : Nat) (h : d < b) (hb : b ≤ U64_MAX) : d ≤ U64_MAX :=
  Nat.le_trans (Nat.le_of_lt h) hb

/-- `parse_u64(s, 10)`: nonempty, exact value or overflow rejection at 2^64 - 1. -/
theorem parse_dec_u64 (ds : List Nat) (hds : ∀ d ∈ ds, d < 10) (v : Nat)
    (h : parseU64 U64_MAX 10 ds = some v) : ds ≠ [] ∧ v = exact 10 0 ds ∧ v ≤ U64_MAX :=
  parseU64_some U64_MAX 10 (by decide) ds (fun d hd => small_digit_le d 10 (hds d hd) (by decide)) v h

/-- `parse_u64(s, 16)`. -/
theorem parse_hex_u64 (ds : List Nat) (hds : ∀ d ∈ ds, d < 16) (v : Nat)
    (h : parseU64 U64_MAX 16 ds = some v) : ds ≠ [] ∧ v = exact 16 0 ds ∧ v ≤ U64_MAX :=
  parseU64_some U64_MAX 16 (by decide) ds (fun d hd => small_digit_le d 16 (hds d hd) (by decide)) v h

/-- Odin `consume`: `committed + n <= limit`, tested as `n <= limit - committed`
with the explicit `committed <= limit` guard that `numeric.odin` has, so natural
subtraction cannot hide an already exceeded cap. -/
def consume (limit committed n : Nat) : Option Nat :=
  if committed ≤ limit ∧ n ≤ limit - committed then some (committed + n) else none

/-- Unconditional: an accepted consumption never exceeds the cap, even when the
starting `committed` was already past it (then nothing is accepted). -/
theorem consume_some_total (limit c n r : Nat)
    (h : consume limit c n = some r) : r = c + n ∧ r ≤ limit := by
  unfold consume at h
  split at h
  · rename_i hle
    have : c + n = r := Option.some.inj h
    exact ⟨this.symm, by omega⟩
  · exact absurd h (by simp)

theorem consume_over_cap_rejected (limit c n : Nat) (hc : limit < c) :
    consume limit c n = none := by
  unfold consume
  split
  · rename_i h
    exfalso
    omega
  · rfl

theorem consume_some (limit c n r : Nat) (hc : c ≤ limit)
    (h : consume limit c n = some r) : r = c + n ∧ r ≤ limit := by
  unfold consume at h
  split at h
  · rename_i hle
    have : c + n = r := Option.some.inj h
    exact ⟨this.symm, by omega⟩
  · exact absurd h (by simp)

/-- Consuming a sequence of partition sizes. -/
def consumeAll (limit : Nat) : Nat → List Nat → Option Nat
  | c, [] => some c
  | c, n :: ns =>
    match consume limit c n with
    | some c' => consumeAll limit c' ns
    | none => none

/-- Any partition of an accepted length yields the same total, within the cap. -/
theorem consumeAll_some (limit : Nat) (ns : List Nat) :
    ∀ c t, c ≤ limit → consumeAll limit c ns = some t → t = c + ns.sum ∧ t ≤ limit := by
  induction ns with
  | nil =>
    intro c t hc h
    simp only [consumeAll] at h
    have : c = t := Option.some.inj h
    subst this
    simp
    exact hc
  | cons n ns ih =>
    intro c t hc h
    simp only [consumeAll] at h
    cases hs : consume limit c n with
    | none => rw [hs] at h; exact absurd h (by simp)
    | some c' =>
      rw [hs] at h
      have ⟨e, hle⟩ := consume_some limit c n c' hc hs
      have ⟨e2, hle2⟩ := ih c' t hle h
      refine ⟨?_, hle2⟩
      rw [e2, e, List.sum_cons]
      omega

/-- Two partitions of the same total give the same remainder `declared - committed`. -/
theorem partition_same_total (limit : Nat) (xs ys : List Nat) (tx ty : Nat)
    (hsum : xs.sum = ys.sum)
    (hx : consumeAll limit 0 xs = some tx) (hy : consumeAll limit 0 ys = some ty) :
    tx = ty := by
  have h1 := consumeAll_some limit xs 0 tx (Nat.zero_le _) hx
  have h2 := consumeAll_some limit ys 0 ty (Nat.zero_le _) hy
  omega

/-- Rejected consumption never advances past the cap. -/
theorem consume_none (limit c n : Nat) (hc : c ≤ limit)
    (h : consume limit c n = none) : limit < c + n := by
  unfold consume at h
  split at h
  · exact absurd h (by simp)
  · rename_i hn
    omega

end Http
