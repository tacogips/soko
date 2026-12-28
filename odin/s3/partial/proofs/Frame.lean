import Partial

/-! Theorems about the extracted `odin/s3/partial`, and about the text that is hashed. `eight` and
`frame` are the loop and the call that `odin/s3/partial_id.odin` writes around `length_byte`; a
native test compares the hashed text with vectors. That SHA-256 has no collisions is assumed, not
proved. Reading, writing and locking the files is outside. -/
namespace Partial

theorem length_byte_exact (n i : UInt64) (h : i.toNat < 8) :
    ∃ b, length_byte n i = some b ∧ b.toNat = n.toNat / 2 ^ (8 * i.toNat) % 256 := by
  have h8 : ((8 : UInt64) * i).toNat = 8 * i.toNat := by
    rw [UInt64.toNat_mul]
    have : (8 : UInt64).toNat = 8 := rfl
    rw [this]; exact Nat.mod_eq_of_lt (by omega)
  have hs : raven_shr_u64 n ((((8 : UInt64) * i).toNat : Int)) =
      some (raven_shr_raw_u64 n (((8 : UInt64) * i).toNat : Int)) := by
    unfold raven_shr_u64
    rw [ite_eq_left]; rw [h8]; omega
  refine ⟨_, by simp only [length_byte, hs]; rfl, ?_⟩
  have hn := n.toNat_lt
  have hd : n.toNat / 2 ^ (8 * i.toNat) < 2 ^ 64 := Nat.lt_of_le_of_lt (Nat.div_le_self _ _) hn
  have hr : (raven_shr_raw_u64 n (((8 : UInt64) * i).toNat : Int)).toNat = n.toNat / 2 ^ (8 * i.toNat) := by
    unfold raven_shr_raw_u64 raven_ofint_u64
    rw [h8]
    have e : (n.toNat : Int) / 2 ^ ((8 * i.toNat : Nat) : Int).toNat =
        ((n.toNat / 2 ^ (8 * i.toNat) : Nat) : Int) := by
      rw [Int.toNat_natCast]; push_cast; rfl
    generalize n.toNat / 2 ^ (8 * i.toNat) = q at hd e ⊢
    rw [e, UInt64.toNat_ofNat']
    omega
  have h255 : (255 : UInt64).toNat = 2 ^ 8 - 1 := rfl
  unfold raven_ofint_u8
  rw [UInt8.toNat_ofNat', UInt64.toNat_and, hr, h255, Nat.and_two_pow_sub_one_eq_mod]
  omega

/-- The eight bytes of a number, as the caller writes them. -/
def eight (n : UInt64) : List UInt8 :=
  [0, 1, 2, 3, 4, 5, 6, 7].map fun i => (length_byte n i).getD 0

theorem eight_length (n : UInt64) : (eight n).length = 8 := rfl

/-- No two numbers have the same eight bytes. -/
theorem eight_injective {a b : UInt64} (h : eight a = eight b) : a = b := by
  have key : ∀ i : UInt64, i.toNat < 8 → (length_byte a i).getD 0 = (length_byte b i).getD 0 →
      a.toNat / 2 ^ (8 * i.toNat) % 256 = b.toNat / 2 ^ (8 * i.toNat) % 256 := by
    intro i hi e
    obtain ⟨x, hx, hx'⟩ := length_byte_exact a i hi
    obtain ⟨y, hy, hy'⟩ := length_byte_exact b i hi
    rw [hx, hy] at e
    simp only [Option.getD_some] at e
    rw [← hx', ← hy', e]
  simp only [eight, List.map_cons, List.map_nil, List.cons.injEq, and_true] at h
  obtain ⟨h0, h1, h2, h3, h4, h5, h6, h7⟩ := h
  have k0 := key 0 (by decide) h0
  have k1 := key 1 (by decide) h1
  have k2 := key 2 (by decide) h2
  have k3 := key 3 (by decide) h3
  have k4 := key 4 (by decide) h4
  have k5 := key 5 (by decide) h5
  have k6 := key 6 (by decide) h6
  have k7 := key 7 (by decide) h7
  have ha := a.toNat_lt
  have hb := b.toNat_lt
  apply UInt64.toNat_inj.mp
  simp only [show (0 : UInt64).toNat = 0 from rfl, show (1 : UInt64).toNat = 1 from rfl,
    show (2 : UInt64).toNat = 2 from rfl, show (3 : UInt64).toNat = 3 from rfl,
    show (4 : UInt64).toNat = 4 from rfl, show (5 : UInt64).toNat = 5 from rfl,
    show (6 : UInt64).toNat = 6 from rfl, show (7 : UInt64).toNat = 7 from rfl] at k0 k1 k2 k3 k4 k5 k6 k7
  omega

/-- One field: its length, then its bytes. -/
def frame (d : List UInt8) : List UInt8 := eight (UInt64.ofNat d.length) ++ d

theorem frame_first {a b : List UInt8} {r s : List UInt8} (ha : a.length < 2 ^ 64)
    (hb : b.length < 2 ^ 64) (h : frame a ++ r = frame b ++ s) : a = b ∧ r = s := by
  unfold frame at h
  rw [List.append_assoc, List.append_assoc] at h
  obtain ⟨h1, h2⟩ := List.append_inj h (by rw [eight_length, eight_length])
  have hn := congrArg UInt64.toNat (eight_injective h1)
  rw [UInt64.toNat_ofNat', UInt64.toNat_ofNat', Nat.mod_eq_of_lt ha, Nat.mod_eq_of_lt hb] at hn
  exact List.append_inj h2 hn

/-- Z1: two downloads with the same hashed text agree in every field. No text of one field can
be read as the end of the field before it. -/
theorem identity_injective : ∀ (a b : List (List UInt8)), (∀ d ∈ a, d.length < 2 ^ 64) →
    (∀ d ∈ b, d.length < 2 ^ 64) → a.flatMap frame = b.flatMap frame → a = b
  | [], [], _, _, _ => rfl
  | [], y :: ys, _, _, h => by
    have := congrArg List.length h
    simp [frame, eight_length] at this
    omega
  | x :: xs, [], _, _, h => by
    have := congrArg List.length h
    simp [frame, eight_length] at this
  | x :: xs, y :: ys, ha, hb, h => by
    rw [List.flatMap_cons, List.flatMap_cons] at h
    obtain ⟨h1, h2⟩ := frame_first (ha x List.mem_cons_self) (hb y List.mem_cons_self) h
    rw [h1, identity_injective xs ys (fun d m => ha d (List.mem_cons_of_mem _ m))
      (fun d m => hb d (List.mem_cons_of_mem _ m)) h2]

/-- Z1: the text of an entry fixes the download, the part and its bytes. -/
theorem entry_injective {a b : List UInt8} {i j : UInt64} {c d : List UInt8}
    (hl : a.length = b.length) (h : a ++ (eight i ++ c) = b ++ (eight j ++ d)) :
    a = b ∧ i = j ∧ c = d := by
  obtain ⟨h1, h2⟩ := List.append_inj h hl
  obtain ⟨h3, h4⟩ := List.append_inj h2 (by rw [eight_length, eight_length])
  exact ⟨h1, eight_injective h3, h4⟩

/-- Entries of different parts do not overlap, and none wraps around. -/
theorem entries_apart (i j : UInt64) (hj : j.toNat < 2 ^ 58) (h : i.toNat < j.toNat) :
    (entry_offset i).toNat + 32 ≤ (entry_offset j).toNat ∧ (entry_offset j).toNat + 32 ≤ 2 ^ 63 := by
  have h32 : (32 : UInt64).toNat = 32 := rfl
  have e : ∀ k : UInt64, k.toNat < 2 ^ 58 → (entry_offset k).toNat = k.toNat * 32 := by
    intro k hk
    show (k * 32).toNat = _
    rw [UInt64.toNat_mul, h32]; exact Nat.mod_eq_of_lt (by omega)
  rw [e i (by omega), e j hj]; omega

/-- Z2: the parts stay exactly if nothing was published and they may still be wanted. -/
theorem leave_exact (p m : Bool) :
    (leave p m = Leave.Both ↔ p = false ∧ m = false) ∧
    (leave p m = Leave.Data ↔ p = true) ∧
    (leave p m = Leave.None ↔ p = false ∧ m = true) := by
  cases p <;> cases m <;> simp [leave, Id.run, pure]

end Partial
