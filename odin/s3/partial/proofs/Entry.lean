import Frame

/-! Theorems about the rules that a cache entry adds to `odin/s3/partial`. `number` and `take` are
the loop and the slicing of `odin/s3/cache_entry.odin`, written a second time: a model, compared by
native tests. That SHA-256 has no collisions is assumed, not proved. -/
namespace Partial

/-- The loop over the eight bytes before a field, from the last to the first. -/
def number (bs : List UInt8) : UInt64 := bs.foldr (fun b n => number_add n b) 0

theorem number_add_exact (n : UInt64) (b : UInt8) (h : n.toNat < 2 ^ 56) :
    (number_add n b).toNat = n.toNat * 256 + b.toNat := by
  have hb := b.toNat_lt
  have h256 : (256 : UInt64).toNat = 256 := rfl
  have hc : (raven_ofint_u64 (b.toNat : Int)).toNat = b.toNat := by
    unfold raven_ofint_u64
    rw [UInt64.toNat_ofNat']
    omega
  show (n * 256 + raven_ofint_u64 (b.toNat : Int)).toNat = _
  rw [UInt64.toNat_add, UInt64.toNat_mul, hc, h256]
  omega

/-- The value of bytes, low byte first, over the natural numbers. -/
def value : List UInt8 → Nat
  | [] => 0
  | b :: bs => b.toNat + 256 * value bs

theorem value_lt : ∀ bs : List UInt8, value bs < 256 ^ bs.length
  | [] => by simp [value]
  | b :: bs => by
    have hb := b.toNat_lt
    have hr := value_lt bs
    rw [value, List.length_cons, Nat.pow_succ]
    omega

theorem number_exact : ∀ bs : List UInt8, bs.length ≤ 8 → (number bs).toNat = value bs
  | [], _ => rfl
  | b :: bs, h => by
    have hl : bs.length ≤ 7 := by simpa using h
    have hr := number_exact bs (by omega)
    have hv : value bs < 2 ^ 56 := Nat.lt_of_lt_of_le (value_lt bs)
      (Nat.le_trans (Nat.pow_le_pow_right (by decide) hl) (by decide))
    show (number_add (number bs) b).toNat = _
    rw [number_add_exact _ b (by omega), hr, value]
    omega

theorem value_digit : ∀ (bs : List UInt8) (i : Nat) (h : i < bs.length),
    value bs / 2 ^ (8 * i) % 256 = (bs[i]).toNat
  | b :: bs, 0, _ => by
    have hb := b.toNat_lt
    simp only [value, Nat.mul_zero, Nat.pow_zero, Nat.div_one, List.getElem_cons_zero]
    omega
  | b :: bs, i + 1, h => by
    have hb := b.toNat_lt
    have hd : (b.toNat + 256 * value bs) / 256 = value bs := by omega
    have hp : 2 ^ (8 * (i + 1)) = 256 * 2 ^ (8 * i) := by
      rw [Nat.mul_add, Nat.pow_add, Nat.mul_comm]
    rw [value, hp, ← Nat.div_div_eq_div_mul, hd, List.getElem_cons_succ]
    exact value_digit bs i (by simpa using h)

/-- Eight bytes that are read and written again are the same bytes. -/
theorem eight_number (bs : List UInt8) (hl : bs.length = 8) : eight (number bs) = bs := by
  have key : ∀ (i : UInt64) (h : i.toNat < bs.length),
      (length_byte (number bs) i).getD 0 = bs[i.toNat] := by
    intro i h
    obtain ⟨y, hy, hy'⟩ := length_byte_exact (number bs) i (by omega)
    rw [hy, Option.getD_some]
    apply UInt8.toNat_inj.mp
    rw [hy', number_exact bs (by omega), value_digit bs i.toNat h]
  have at_most : ∀ n : Nat, n < 8 → n < 8 := fun _ h => h
  match bs, hl, key with
  | [a, b, c, d, e, f, g, h], _, key =>
    simp only [eight, List.map_cons, List.map_nil]
    rw [key 0 (at_most _ (by decide)), key 1 (at_most _ (by decide)), key 2 (at_most _ (by decide)), key 3 (at_most _ (by decide)),
      key 4 (at_most _ (by decide)), key 5 (at_most _ (by decide)), key 6 (at_most _ (by decide)), key 7 (at_most _ (by decide))]
    rfl

/-- A number that is written and read again is the same number. -/
theorem number_eight (n : UInt64) : number (eight n) = n :=
  eight_injective (eight_number _ (eight_length n))

/-- When a field fits, and what is left. Nothing wraps. -/
theorem field_left_exact (size n : UInt64) :
    ((field_left size n).ok = true ↔ 8 + n.toNat ≤ size.toNat) ∧
    ((field_left size n).ok = true → (field_left size n).size.toNat = size.toNat - 8 - n.toNat) := by
  have h8 : (8 : UInt64).toNat = 8 := rfl
  unfold field_left
  simp only [Id.run, pure]
  by_cases h : size < 8
  · have := UInt64.lt_iff_toNat_lt.mp h
    simp [h]; omega
  · have h' : ¬ size.toNat < 8 := fun k => h (UInt64.lt_iff_toNat_lt.mpr (by omega))
    have hs : (size - 8).toNat = size.toNat - 8 := by
      rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega)), h8]
    by_cases k : n > size - 8
    · have := UInt64.lt_iff_toNat_lt.mp k
      simp [h, k]; omega
    · have k' : ¬ (size - 8).toNat < n.toNat := fun j => k (UInt64.lt_iff_toNat_lt.mpr j)
      have hr : (size - 8 - n).toNat = size.toNat - 8 - n.toNat := by
        rw [UInt64.toNat_sub_of_le _ _ (UInt64.le_iff_toNat_le.mpr (by omega)), hs]
      simp [h, k, hr]; omega

/-- The reader of one field: the field and the text behind it. -/
def take (t : List UInt8) : Option (List UInt8 × List UInt8) :=
  let n := number (t.take 8)
  if (field_left (UInt64.ofNat t.length) n).ok then
    some ((t.drop 8).take n.toNat, (t.drop 8).drop n.toNat)
  else none

/-- C2: the reader finds exactly what the writer framed. -/
theorem take_frame (a r : List UInt8) (h : (frame a ++ r).length < 2 ^ 64) :
    take (frame a ++ r) = some (a, r) := by
  have hl : (frame a ++ r).length = 8 + a.length + r.length := by
    simp [frame, eight_length]; omega
  have e : frame a ++ r = eight (UInt64.ofNat a.length) ++ (a ++ r) := by simp [frame]
  have hn : (UInt64.ofNat a.length).toNat = a.length := by
    rw [UInt64.toNat_ofNat']; exact Nat.mod_eq_of_lt (by omega)
  have hs : (UInt64.ofNat (frame a ++ r).length).toNat = (frame a ++ r).length := by
    rw [UInt64.toNat_ofNat']; exact Nat.mod_eq_of_lt h
  have h8 : (frame a ++ r).take 8 = eight (UInt64.ofNat a.length) := by
    rw [e]; exact List.take_left' (eight_length _)
  have d8 : (frame a ++ r).drop 8 = a ++ r := by
    rw [e]; exact List.drop_left' (eight_length _)
  have ok := (field_left_exact (UInt64.ofNat (frame a ++ r).length) (UInt64.ofNat a.length)).1.mpr
    (by rw [hs, hn, hl]; omega)
  unfold take
  simp only [h8, d8, number_eight, ok, ite_true, hn, List.take_left', List.drop_left']

/-- C2: a text that is read as a field and a rest is that field, framed, and that rest. So no two
different texts are read alike, and a text that was cut inside a field is refused. -/
theorem take_only (t a r : List UInt8) (h : t.length < 2 ^ 64) (ht : take t = some (a, r)) :
    t = frame a ++ r := by
  unfold take at ht
  simp only at ht
  split at ht
  case isFalse => cases ht
  case isTrue ok =>
    have hs : (UInt64.ofNat t.length).toNat = t.length := by
      rw [UInt64.toNat_ofNat']; exact Nat.mod_eq_of_lt h
    have hb := (field_left_exact _ _).1.mp ok
    rw [hs] at hb
    simp only [Option.some.injEq, Prod.mk.injEq] at ht
    obtain ⟨ha, hr⟩ := ht
    have hl : a.length = (number (t.take 8)).toNat := by
      rw [← ha, List.length_take, List.length_drop]; omega
    have hn : UInt64.ofNat a.length = number (t.take 8) := by
      rw [hl]; exact UInt64.ofNat_toNat
    unfold frame
    rw [hn, eight_number _ (by rw [List.length_take]; omega), ← ha, ← hr, List.append_assoc,
      List.take_append_drop, List.take_append_drop]

/-- What the name of an entry is made of, field by field. -/
structure Name where
  (magic endpoint style auth access tokenKind token scope bucket key form : List UInt8)
  (first last count : UInt64)

def Name.fields (n : Name) : List (List UInt8) :=
  [n.magic, n.endpoint, n.style, n.auth, n.access, n.tokenKind, n.token, n.scope, n.bucket, n.key,
    n.form, eight n.first, eight n.last, eight n.count]

/-- C1: entries with the same hashed name agree in every field. -/
theorem name_injective (a b : Name) (ha : ∀ d ∈ a.fields, d.length < 2 ^ 64)
    (hb : ∀ d ∈ b.fields, d.length < 2 ^ 64) (h : a.fields.flatMap frame = b.fields.flatMap frame) :
    a = b := by
  have e := identity_injective _ _ ha hb h
  cases a; cases b
  simp only [Name.fields, List.cons.injEq, and_true] at e
  obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩ := e
  simp only [Name.mk.injEq]
  exact ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, eight_injective h12, eight_injective h13,
    eight_injective h14⟩

/-- C3: stored bytes are given exactly after a 304 to a request that named them, unless the answer
names another version. -/
theorem stored_exact (fresh same asked other : Bool) :
    after_get fresh same asked other = Next.Give_Stored ↔
      fresh = false ∧ same = true ∧ asked = true ∧ other = false := by
  cases fresh <;> cases same <;> cases asked <;> cases other <;> decide

/-- C4: a request without the condition is never followed by another one, and a GET that brought a
body is never turned into an error or into stored bytes. -/
theorem plain_is_last (fresh same other : Bool) :
    after_get fresh same false other = (if fresh then Next.Give_New else Next.Fail) ∧
    after_get true same true other = Next.Give_New := by
  cases fresh <;> cases same <;> cases other <;> decide

end Partial
