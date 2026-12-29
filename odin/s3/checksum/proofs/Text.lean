import Checksum

/-! Theorems about the rules of `odin/s3/checksum`. `text` and `read` are the loops of
`odin/s3/stated_sha256.odin`, written a second time: a model, compared by native tests. That two
different texts can have the same SHA-256 is not excluded here, only assumed not to happen. -/
namespace Checksum

private theorem to8 (n : Nat) (h : n < 256) : (raven_ofint_u8 (n : Int)).toNat = n := by
  unfold raven_ofint_u8
  rw [UInt8.toNat_ofNat']
  omega

private theorem of8 (b : UInt8) : (raven_ofint_u64 (b.toNat : Int)).toNat = b.toNat := by
  have := b.toNat_lt
  unfold raven_ofint_u64
  rw [UInt64.toNat_ofNat']
  omega

/-- Reading a letter gives the six bits that were written. -/
theorem bits_letter (v : UInt8) (h : v.toNat < 64) : bits (letter v) = ⟨true, v⟩ := by
  have key : ∀ n : Fin 64, bits (letter (UInt8.ofNat n.val)) = ⟨true, UInt8.ofNat n.val⟩ := by decide
  have hv := key ⟨v.toNat, h⟩
  simpa using hv

/-- Only the letters that are written can be read. -/
theorem letter_bits (c : UInt8) (h : (bits c).ok = true) :
    letter (bits c).u_value = c ∧ (bits c).u_value.toNat < 64 := by
  have key : ∀ n : Fin 256, (bits (UInt8.ofNat n.val)).ok = true →
      letter (bits (UInt8.ofNat n.val)).u_value = UInt8.ofNat n.val ∧
        (bits (UInt8.ofNat n.val)).u_value.toNat < 64 := by
    set_option maxRecDepth 4000 in decide
  have hc := key ⟨c.toNat, c.toNat_lt⟩
  simp only [UInt8.ofNat_toNat] at hc
  exact hc h

private theorem split_nat (t : Three) :
    let n := t.a.toNat * 65536 + t.b.toNat * 256 + t.c.toNat
    (split t).a.toNat = n / 262144 ∧ (split t).b.toNat = n / 4096 % 64 ∧
      (split t).c.toNat = n / 64 % 64 ∧ (split t).d.toNat = n % 64 := by
  have ha := t.a.toNat_lt
  have hb := t.b.toNat_lt
  have hc := t.c.toNat_lt
  have hn : (raven_ofint_u64 (t.a.toNat : Int) * 65536 + raven_ofint_u64 (t.b.toNat : Int) * 256
      + raven_ofint_u64 (t.c.toNat : Int)).toNat = t.a.toNat * 65536 + t.b.toNat * 256 + t.c.toNat := by
    simp only [UInt64.toNat_add, UInt64.toNat_mul, of8, UInt64.reduceToNat]
    omega
  simp only [split, Id.run, pure, UInt64.toNat_div, UInt64.toNat_mod, hn, UInt64.reduceToNat]
  refine ⟨to8 _ ?_, to8 _ ?_, to8 _ ?_, to8 _ ?_⟩ <;> omega

private theorem merge_nat (f : Four) (ha : f.a.toNat < 64) (hb : f.b.toNat < 64) (hc : f.c.toNat < 64)
    (hd : f.d.toNat < 64) :
    let n := f.a.toNat * 262144 + f.b.toNat * 4096 + f.c.toNat * 64 + f.d.toNat
    (merge f).a.toNat = n / 65536 ∧ (merge f).b.toNat = n / 256 % 256 ∧ (merge f).c.toNat = n % 256 := by
  have hn : (raven_ofint_u64 (f.a.toNat : Int) * 262144 + raven_ofint_u64 (f.b.toNat : Int) * 4096
      + raven_ofint_u64 (f.c.toNat : Int) * 64 + raven_ofint_u64 (f.d.toNat : Int)).toNat
      = f.a.toNat * 262144 + f.b.toNat * 4096 + f.c.toNat * 64 + f.d.toNat := by
    simp only [UInt64.toNat_add, UInt64.toNat_mul, of8, UInt64.reduceToNat]
    omega
  simp only [merge, Id.run, pure, UInt64.toNat_div, UInt64.toNat_mod, hn, UInt64.reduceToNat]
  refine ⟨to8 _ ?_, to8 _ ?_, to8 _ ?_⟩ <;> omega

theorem split_small (t : Three) : (split t).a.toNat < 64 ∧ (split t).b.toNat < 64 ∧
    (split t).c.toNat < 64 ∧ (split t).d.toNat < 64 := by
  have ha := t.a.toNat_lt
  have hb := t.b.toNat_lt
  have hc := t.c.toNat_lt
  obtain ⟨h1, h2, h3, h4⟩ := split_nat t
  omega

theorem merge_split (t : Three) : merge (split t) = t := by
  have ha := t.a.toNat_lt
  have hb := t.b.toNat_lt
  have hc := t.c.toNat_lt
  obtain ⟨s1, s2, s3, s4⟩ := split_small t
  obtain ⟨h1, h2, h3, h4⟩ := split_nat t
  obtain ⟨m1, m2, m3⟩ := merge_nat (split t) s1 s2 s3 s4
  have e1 : (merge (split t)).a = t.a := UInt8.toNat_inj.mp (by omega)
  have e2 : (merge (split t)).b = t.b := UInt8.toNat_inj.mp (by omega)
  have e3 : (merge (split t)).c = t.c := UInt8.toNat_inj.mp (by omega)
  cases h : merge (split t)
  simp_all

theorem split_merge (f : Four) (ha : f.a.toNat < 64) (hb : f.b.toNat < 64) (hc : f.c.toNat < 64)
    (hd : f.d.toNat < 64) : split (merge f) = f := by
  obtain ⟨m1, m2, m3⟩ := merge_nat f ha hb hc hd
  obtain ⟨h1, h2, h3, h4⟩ := split_nat (merge f)
  have e1 : (split (merge f)).a = f.a := UInt8.toNat_inj.mp (by omega)
  have e2 : (split (merge f)).b = f.b := UInt8.toNat_inj.mp (by omega)
  have e3 : (split (merge f)).c = f.c := UInt8.toNat_inj.mp (by omega)
  have e4 : (split (merge f)).d = f.d := UInt8.toNat_inj.mp (by omega)
  cases h : split (merge f)
  simp_all

/-- The last two bytes leave the last letter empty, so `=` can stand for it. -/
theorem split_two (a b : UInt8) : (split ⟨a, b, 0⟩).d = 0 := by
  obtain ⟨_, _, _, h⟩ := split_nat ⟨a, b, 0⟩
  apply UInt8.toNat_inj.mp
  have : (0 : UInt8).toNat = 0 := rfl
  simp only [this] at h ⊢
  omega

-- ---------------------------------------------------------------- the loops, as a model

/-- The loop that writes: three bytes make four letters, and the last two make three and `=`. -/
def text : List UInt8 → List UInt8
  | a :: b :: c :: rest =>
    let f := split ⟨a, b, c⟩
    letter f.a :: letter f.b :: letter f.c :: letter f.d :: text rest
  | [a, b] =>
    let f := split ⟨a, b, 0⟩
    [letter f.a, letter f.b, letter f.c, 61]
  | _ => []

/-- The loop that reads. Only the last group ends with `=`, and its unused bits must be zero. -/
def read : List UInt8 → Option (List UInt8)
  | [a, b, c, d] =>
    let t := merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, 0⟩
    if (bits a).ok ∧ (bits b).ok ∧ (bits c).ok ∧ d = 61 ∧ t.c = 0 then some [t.a, t.b] else none
  | a :: b :: c :: d :: rest =>
    if (bits a).ok ∧ (bits b).ok ∧ (bits c).ok ∧ (bits d).ok then
      let t := merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, (bits d).u_value⟩
      (read rest).map (fun more => t.a :: t.b :: t.c :: more)
    else none
  | _ => none

/-- A digest has 32 bytes, so its text has 44 letters. -/
theorem text_length : ∀ (n : Nat) (bs : List UInt8), bs.length = 3 * n + 2 → (text bs).length = 4 * n + 4
  | 0, [_, _], _ => rfl
  | n + 1, a :: b :: c :: rest, h => by
    have hr := text_length n rest (by simp only [List.length_cons] at h; omega)
    simp only [text, List.length_cons, hr]
    omega

/-- What is written is read again. -/
theorem read_text : ∀ (n : Nat) (bs : List UInt8), bs.length = 3 * n + 2 → read (text bs) = some bs
  | 0, [a, b], _ => by
    obtain ⟨s1, s2, s3, _⟩ := split_small ⟨a, b, 0⟩
    have hm := merge_split ⟨a, b, 0⟩
    have hf : (⟨(split ⟨a, b, 0⟩).a, (split ⟨a, b, 0⟩).b, (split ⟨a, b, 0⟩).c, 0⟩ : Four) = split ⟨a, b, 0⟩ := by
      have hd := split_two a b
      cases h : split ⟨a, b, 0⟩
      simp_all
    simp only [text, read, bits_letter _ s1, bits_letter _ s2, bits_letter _ s3, hf, hm]
    simp
  | n + 1, a :: b :: c :: rest, h => by
    have hl : rest.length = 3 * n + 2 := by simp only [List.length_cons] at h; omega
    have hr := read_text n rest hl
    have hn := text_length n rest hl
    obtain ⟨s1, s2, s3, s4⟩ := split_small ⟨a, b, c⟩
    have hm := merge_split ⟨a, b, c⟩
    match ht : text rest, hn with
    | x :: more, _ =>
      rw [ht] at hr
      simp only [text, ht, read, bits_letter _ s1, bits_letter _ s2, bits_letter _ s3, bits_letter _ s4, hm, hr]
      simp

/-- Nothing else is read: every text that is accepted is the one text of its bytes. -/
theorem read_only : ∀ (t bs : List UInt8), read t = some bs → text bs = t ∧ bs.length % 3 = 2
  | [], _, h => by simp [read] at h
  | [_], _, h => by simp [read] at h
  | [_, _], _, h => by simp [read] at h
  | [_, _, _], _, h => by simp [read] at h
  | [a, b, c, d], bs, h => by
    simp only [read] at h
    split at h
    · rename_i hc
      obtain ⟨h1, h2, h3, h4, h5⟩ := hc
      obtain ⟨l1, b1⟩ := letter_bits a h1
      obtain ⟨l2, b2⟩ := letter_bits b h2
      obtain ⟨l3, b3⟩ := letter_bits c h3
      have hs := split_merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, 0⟩ b1 b2 b3
        (show (0 : UInt8).toNat < 64 by decide)
      have hb := (Option.some.inj h).symm
      subst hb
      refine ⟨?_, rfl⟩
      have ht : (⟨(merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, 0⟩).a,
          (merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, 0⟩).b, 0⟩ : Three) =
          merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, 0⟩ := by
        cases h : merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, 0⟩
        simp_all
      simp only [text, ht, hs, l1, l2, l3, h4]
    · simp at h
  | a :: b :: c :: d :: x :: rest, bs, h => by
    simp only [read] at h
    split at h
    · rename_i hc
      obtain ⟨h1, h2, h3, h4⟩ := hc
      obtain ⟨more, hm, hb⟩ := Option.map_eq_some_iff.mp h
      obtain ⟨ht, hl⟩ := read_only (x :: rest) more hm
      obtain ⟨l1, b1⟩ := letter_bits a h1
      obtain ⟨l2, b2⟩ := letter_bits b h2
      obtain ⟨l3, b3⟩ := letter_bits c h3
      obtain ⟨l4, b4⟩ := letter_bits d h4
      have hs := split_merge ⟨(bits a).u_value, (bits b).u_value, (bits c).u_value, (bits d).u_value⟩ b1 b2 b3 b4
      subst hb
      refine ⟨?_, by simp only [List.length_cons]; omega⟩
      simp only [text, hs, l1, l2, l3, l4, ht]
    · simp at h

/-- Two digests with the same text are the same digest. -/
theorem text_injective (x y : List UInt8) (hx : x.length = 32) (hy : y.length = 32) (h : text x = text y) :
    x = y := by
  have a := read_text 10 x hx
  have b := read_text 10 y hy
  rw [h, b] at a
  exact (Option.some.inj a).symm

-- ---------------------------------------------------------------- the rules

/-- A value counts for the object only if it is the only one, is readable and is not of the parts. -/
theorem hear_whole (values kinds : UInt64) (form : Form) (kind : Kind) :
    hear values kinds form kind = .Whole ↔
      values = 1 ∧ kinds ≤ 1 ∧ form = .Digest ∧ kind ≠ .Other := by
  cases form <;> cases kind <;> simp [hear, Id.run, pure] <;> (repeat' split) <;>
    simp_all [UInt64.lt_iff_toNat_lt, UInt64.le_iff_toNat_le, ← UInt64.toNat_inj] <;> omega

/-- Silence is only silence: a value that cannot be used is never taken for a missing one. -/
theorem hear_nothing (values kinds : UInt64) (form : Form) (kind : Kind) :
    hear values kinds form kind = .Nothing ↔ values = 0 := by
  cases form <;> cases kind <;> simp [hear, Id.run, pure] <;> (repeat' split) <;> simp_all

/-- X1: "verified" needs one readable value for the whole object, and equal hashes. -/
theorem verified_iff (values kinds : UInt64) (form : Form) (kind : Kind) (same : Bool) :
    judge (hear values kinds form kind) same = .Verified ↔
      values = 1 ∧ kinds ≤ 1 ∧ form = .Digest ∧ kind ≠ .Other ∧ same = true := by
  have hw := hear_whole values kinds form kind
  cases h : hear values kinds form kind <;> cases same <;> simp_all [judge, Id.run, pure]

/-- X2: with such a value, other bytes are always a difference. -/
theorem differs_iff (said : Said) (same : Bool) : judge said same = .Differs ↔ said = .Whole ∧ same = false := by
  cases said <;> cases same <;> simp [judge, Id.run, pure]

/-- X3: each of the other answers has its own reason, so an unreadable value is not told as a missing one. -/
theorem told_why (said : Said) (same : Bool) :
    (judge said same = .None_Sent ↔ said = .Nothing) ∧ (judge said same = .Not_Whole ↔ said = .Other) ∧
      (judge said same = .Unreadable ↔ said = .Unreadable) := by
  cases said <;> cases same <;> simp [judge, Id.run, pure]

end Checksum
