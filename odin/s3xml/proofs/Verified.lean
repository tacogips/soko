/-
Standalone Lean 4 proofs for the pure algorithms of odin/s3xml.
No Mathlib, no sorry, no admit, no axioms, no FFI.

Scope (pure functions only):
  1. the unsigned-decimal digit guard `a ≤ (M - d) / 10` (chars.odin parse_unsigned,
     parser.odin decode_reference numeric guard) is exactly `10*a + d ≤ M`;
  2. folding digits with that guard returns exactly the representable decimal value;
  3. single-pass XML reference decoding inverts the encoder's escaping
     (chars.odin put_escaped / parser.odin decode_reference);
  4. successful URL decoding never increases length (chars.odin url_decode_in_place).

These are relational/functional models over `Nat` code units. They do NOT prove the
Odin source itself. For 1 and 2 the shipped step is proved in ../../decimal/proofs/Reading.lean
on the extracted code. For 3 and 4 `proof_model_test.odin` compares `put_escaped` and
`url_decode_in_place` with `escChar` and `UrlDec` on every input of a small set.
-/

namespace S3Xml

/-! ## 1. Digit guard -/

theorem guard_iff (a d M : Nat) (hd : d < 10) (hM : 9 ≤ M) :
    a ≤ (M - d) / 10 ↔ 10 * a + d ≤ M := by
  omega

/-! ## 2. Digit fold -/

/-- Guarded fold used by `parse_unsigned`; `none` means overflow. -/
def foldDigits (M : Nat) : Nat → List Nat → Option Nat
  | a, [] => some a
  | a, d :: ds => if a ≤ (M - d) / 10 then foldDigits M (10 * a + d) ds else none

/-- Unbounded decimal value of the digits appended to accumulator `a`. -/
def value : Nat → List Nat → Nat
  | a, [] => a
  | a, d :: ds => value (10 * a + d) ds

theorem le_value : ∀ (ds : List Nat) (a : Nat), a ≤ value a ds
  | [], a => Nat.le_refl a
  | d :: ds, a => Nat.le_trans (by omega) (le_value ds (10 * a + d))

theorem fold_exact (M : Nat) (hM : 9 ≤ M) :
    ∀ (ds : List Nat) (a : Nat), (∀ d ∈ ds, d < 10) → a ≤ M →
      foldDigits M a ds = if value a ds ≤ M then some (value a ds) else none := by
  intro ds
  induction ds with
  | nil =>
    intro a _ ha
    simp [foldDigits, value, ha]
  | cons d ds ih =>
    intro a hd ha
    have hd' : d < 10 := hd d (by simp)
    have hds : ∀ x ∈ ds, x < 10 := fun x hx => hd x (by simp [hx])
    have hg := guard_iff a d M hd' hM
    have e2 : value a (d :: ds) = value (10 * a + d) ds := rfl
    by_cases h : a ≤ (M - d) / 10
    · have h2 : 10 * a + d ≤ M := hg.mp h
      have e1 : foldDigits M a (d :: ds) = foldDigits M (10 * a + d) ds := by
        simp [foldDigits, h]
      rw [e1, e2]
      exact ih (10 * a + d) hds h2
    · have h2 : ¬ (10 * a + d ≤ M) := fun hh => h (hg.mpr hh)
      have e1 : foldDigits M a (d :: ds) = none := by
        simp [foldDigits, h]
      have hl := le_value ds (10 * a + d)
      have h3 : ¬ (value a (d :: ds) ≤ M) := by
        rw [e2]; omega
      simp only [e1, h3, ↓reduceIte]

/-- Starting from zero, the guarded fold succeeds exactly when the decimal value is
representable, and then returns that value. -/
theorem parse_exact (M : Nat) (hM : 9 ≤ M) (ds : List Nat) (hd : ∀ d ∈ ds, d < 10) :
    foldDigits M 0 ds = if value 0 ds ≤ M then some (value 0 ds) else none :=
  fold_exact M hM ds 0 hd (Nat.zero_le M)

theorem u16_bound_ok : 9 ≤ 65535 := by decide
theorem u32_bound_ok : 9 ≤ 4294967295 := by decide
theorem u64_bound_ok : 9 ≤ 18446744073709551615 := by decide

/-! ### Numeric character reference guard (bases 10 and 16)

`parser.odin decode_reference` guards `v > (0x10FFFF - d) / base` for base 10 and 16. -/

theorem ref_guard_dec (a d : Nat) (hd : d < 10) :
    a ≤ (0x10FFFF - d) / 10 ↔ 10 * a + d ≤ 0x10FFFF := by
  omega

theorem ref_guard_hex (a d : Nat) (hd : d < 16) :
    a ≤ (0x10FFFF - d) / 16 ↔ 16 * a + d ≤ 0x10FFFF := by
  omega

/-! ## 3. Entity decoding inverts escaping -/

/-- Spelling of the escape of one scalar: `& < > " '` by named reference, CR as `&#13;`. -/
def escChar : Nat → List Nat
  | 38 => [38, 97, 109, 112, 59]
  | 60 => [38, 108, 116, 59]
  | 62 => [38, 103, 116, 59]
  | 34 => [38, 113, 117, 111, 116, 59]
  | 39 => [38, 97, 112, 111, 115, 59]
  | 13 => [38, 35, 49, 51, 59]
  | c => [c]

def esc : List Nat → List Nat
  | [] => []
  | c :: s => escChar c ++ esc s

/-- Single-pass decoder relation: each reference spelling yields exactly one scalar
and its output is never rescanned (the output list `t` is only extended, never
re-decoded). -/
inductive XmlDec : List Nat → List Nat → Prop
  | nil : XmlDec [] []
  | lit {c : Nat} {r t : List Nat} : c ≠ 38 → XmlDec r t → XmlDec (c :: r) (c :: t)
  | amp {r t : List Nat} : XmlDec r t → XmlDec (38 :: 97 :: 109 :: 112 :: 59 :: r) (38 :: t)
  | lt {r t : List Nat} : XmlDec r t → XmlDec (38 :: 108 :: 116 :: 59 :: r) (60 :: t)
  | gt {r t : List Nat} : XmlDec r t → XmlDec (38 :: 103 :: 116 :: 59 :: r) (62 :: t)
  | quot {r t : List Nat} :
      XmlDec r t → XmlDec (38 :: 113 :: 117 :: 111 :: 116 :: 59 :: r) (34 :: t)
  | apos {r t : List Nat} :
      XmlDec r t → XmlDec (38 :: 97 :: 112 :: 111 :: 115 :: 59 :: r) (39 :: t)
  | cr {r t : List Nat} : XmlDec r t → XmlDec (38 :: 35 :: 49 :: 51 :: 59 :: r) (13 :: t)

theorem escChar_plain (c : Nat) (h1 : c ≠ 38) (h2 : c ≠ 60) (h3 : c ≠ 62) (h4 : c ≠ 34)
    (h5 : c ≠ 39) (h6 : c ≠ 13) : escChar c = [c] := by
  unfold escChar
  split <;> simp_all

theorem esc_roundtrip : ∀ s : List Nat, XmlDec (esc s) s
  | [] => XmlDec.nil
  | c :: s => by
    have ih := esc_roundtrip s
    by_cases h38 : c = 38
    · subst h38
      exact XmlDec.amp ih
    · by_cases h60 : c = 60
      · subst h60
        exact XmlDec.lt ih
      · by_cases h62 : c = 62
        · subst h62
          exact XmlDec.gt ih
        · by_cases h34 : c = 34
          · subst h34
            exact XmlDec.quot ih
          · by_cases h39 : c = 39
            · subst h39
              exact XmlDec.apos ih
            · by_cases h13 : c = 13
              · subst h13
                exact XmlDec.cr ih
              · have e : escChar c = [c] := escChar_plain c h38 h60 h62 h34 h39 h13
                show XmlDec (escChar c ++ esc s) (c :: s)
                rw [e]
                exact XmlDec.lit h38 ih

/-- The decoding relation is functional: a given spelling has exactly one decoded text,
so the parser's deterministic single pass is the only possible reading. -/
theorem xmlDec_unique {x t₁ t₂ : List Nat} (h₁ : XmlDec x t₁) (h₂ : XmlDec x t₂) :
    t₁ = t₂ := by
  induction h₁ generalizing t₂ with
  | nil => cases h₂; rfl
  | lit hc _ ih =>
    cases h₂ with
    | lit _ h => rw [ih h]
    | amp _ => exact absurd rfl hc
    | lt _ => exact absurd rfl hc
    | gt _ => exact absurd rfl hc
    | quot _ => exact absurd rfl hc
    | apos _ => exact absurd rfl hc
    | cr _ => exact absurd rfl hc
  | amp _ ih =>
    cases h₂ with
    | lit hc _ => exact absurd rfl hc
    | amp h => rw [ih h]
  | lt _ ih =>
    cases h₂ with
    | lit hc _ => exact absurd rfl hc
    | lt h => rw [ih h]
  | gt _ ih =>
    cases h₂ with
    | lit hc _ => exact absurd rfl hc
    | gt h => rw [ih h]
  | quot _ ih =>
    cases h₂ with
    | lit hc _ => exact absurd rfl hc
    | quot h => rw [ih h]
  | apos _ ih =>
    cases h₂ with
    | lit hc _ => exact absurd rfl hc
    | apos h => rw [ih h]
  | cr _ ih =>
    cases h₂ with
    | lit hc _ => exact absurd rfl hc
    | cr h => rw [ih h]

/-- Escaping then decoding yields only the original text. -/
theorem esc_decode_unique {s t : List Nat} (h : XmlDec (esc s) t) : t = s :=
  xmlDec_unique h (esc_roundtrip s)

/-- The six reference spellings are pairwise prefix-free, so the decoder's choice at
`&` is unique. -/
def refs : List (List Nat) :=
  [ [38, 97, 109, 112, 59], [38, 108, 116, 59], [38, 103, 116, 59],
    [38, 113, 117, 111, 116, 59], [38, 97, 112, 111, 115, 59], [38, 35, 49, 51, 59] ]

theorem refs_prefix_free :
    ∀ a ∈ refs, ∀ b ∈ refs, a ≠ b → a.isPrefixOf b = false := by
  decide

/-! ## 4. URL decoding never grows the text -/

def hexVal (c : Nat) : Option Nat :=
  if 48 ≤ c ∧ c ≤ 57 then some (c - 48)
  else if 97 ≤ c ∧ c ≤ 102 then some (c - 97 + 10)
  else if 65 ≤ c ∧ c ≤ 70 then some (c - 65 + 10)
  else none

/-- `+` → space, `%HH` → one byte, anything else unchanged; incomplete or invalid
escapes have no derivation (rejection). -/
inductive UrlDec : List Nat → List Nat → Prop
  | nil : UrlDec [] []
  | plus {r t : List Nat} : UrlDec r t → UrlDec (43 :: r) (32 :: t)
  | pct {h l a b : Nat} {r t : List Nat} :
      hexVal h = some a → hexVal l = some b → UrlDec r t →
      UrlDec (37 :: h :: l :: r) ((a * 16 + b) :: t)
  | lit {c : Nat} {r t : List Nat} : c ≠ 43 → c ≠ 37 → UrlDec r t → UrlDec (c :: r) (c :: t)

theorem urlDec_length_le {s t : List Nat} (h : UrlDec s t) : t.length ≤ s.length := by
  induction h with
  | nil => exact Nat.le_refl _
  | plus _ ih => simp only [List.length_cons]; omega
  | pct _ _ _ ih => simp only [List.length_cons]; omega
  | lit _ _ _ ih => simp only [List.length_cons]; omega

end S3Xml
