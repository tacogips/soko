/-
  Standalone Lean 4 proofs for the pure byte-level algorithms of odin/sigv4
  (encoding.odin: encode_into, decode_into, canonical_path_into).

  Scope. These statements cover the pure definitions below, which mirror the
  Odin procedures byte for byte. Correspondence with the Odin code is checked
  by the vectors and the exhaustive single-byte tests in sigv4_test.odin.
  SHA-256, HMAC, allocation and the date conversion are outside the proofs.
  The header text is proved in ../fold/proofs, on the extracted byte rules.

  Conventions. A byte is a `Nat`; theorems that need it carry an explicit
  `< 256` hypothesis. No `sorry`, no `admit`, no new axioms, no imports.

  Check with:  mise exec -- lean odin/sigv4/proofs/Encoding.lean
-/
namespace SigV4

/-! ## Percent encoding -/

/-- Uppercase hex digit for 0..15 (ASCII `0-9A-F`). -/
def hexUpper (n : Nat) : Nat := if n < 10 then 48 + n else 55 + n

/-- ASCII letters, digits and `-._~`. -/
def unreserved (b : Nat) : Bool :=
  decide ((97 ≤ b ∧ b ≤ 122) ∨ (65 ≤ b ∧ b ≤ 90) ∨ (48 ≤ b ∧ b ≤ 57) ∨
    b = 45 ∨ b = 46 ∨ b = 95 ∨ b = 126)

/-- Bytes copied literally. Slash is literal only when `slash` is set. -/
def literal (slash : Bool) (b : Nat) : Bool :=
  unreserved b || (slash && decide (b = 47))

def encByte (slash : Bool) (b : Nat) : List Nat :=
  if literal slash b = true then [b] else [37, hexUpper (b / 16), hexUpper (b % 16)]

def encode (slash : Bool) : List Nat → List Nat
  | [] => []
  | b :: bs => encByte slash b ++ encode slash bs

/-- Accepts `0-9A-Fa-f`. -/
def hexOk (c : Nat) : Bool :=
  decide ((48 ≤ c ∧ c ≤ 57) ∨ (65 ≤ c ∧ c ≤ 70) ∨ (97 ≤ c ∧ c ≤ 102))

/-- Value of a hex digit (meaningful only when `hexOk c`). -/
def hv (c : Nat) : Nat := if c ≤ 57 then c - 48 else if c ≤ 70 then c - 55 else c - 87

/-- `decode_into` succeeds exactly when this holds: every `%` is followed by
two hex digits. Plus is an ordinary byte. -/
def decodeOk : List Nat → Bool
  | [] => true
  | c :: rest =>
    if c = 37 then
      match rest with
      | h :: l :: r => hexOk h && hexOk l && decodeOk r
      | _ => false
    else decodeOk rest

/-- Output of `decode_into` when it succeeds. -/
def decodeRaw : List Nat → List Nat
  | [] => []
  | c :: rest =>
    if c = 37 then
      match rest with
      | h :: l :: r => (hv h * 16 + hv l) :: decodeRaw r
      | _ => []
    else c :: decodeRaw rest

theorem decodeOk_lit (c : Nat) (rest : List Nat) (h : c ≠ 37) :
    decodeOk (c :: rest) = decodeOk rest := by
  cases rest with
  | nil => simp [decodeOk, h]
  | cons x xs => cases xs <;> simp [decodeOk, h]

theorem decodeOk_esc (h l : Nat) (r : List Nat) :
    decodeOk (37 :: h :: l :: r) = (hexOk h && hexOk l && decodeOk r) := by
  first
    | rfl
    | simp [decodeOk]

theorem decodeRaw_lit (c : Nat) (rest : List Nat) (h : c ≠ 37) :
    decodeRaw (c :: rest) = c :: decodeRaw rest := by
  cases rest with
  | nil => simp [decodeRaw, h]
  | cons x xs => cases xs <;> simp [decodeRaw, h]

theorem decodeRaw_esc (h l : Nat) (r : List Nat) :
    decodeRaw (37 :: h :: l :: r) = (hv h * 16 + hv l) :: decodeRaw r := by
  first
    | rfl
    | simp [decodeRaw]

theorem literal_ne_37 (s : Bool) (b : Nat) (h : literal s b = true) : b ≠ 37 := by
  intro hb
  subst hb
  cases s <;> revert h <;> decide

theorem hexOk_hexUpper (n : Nat) (h : n < 16) : hexOk (hexUpper n) = true := by
  unfold hexOk hexUpper
  apply decide_eq_true
  split <;> omega

theorem hv_hexUpper (n : Nat) (h : n < 16) : hv (hexUpper n) = n := by
  unfold hv hexUpper
  repeat' first | split | omega

theorem hv_lt (c : Nat) (h : hexOk c = true) : hv c < 16 := by
  unfold hexOk at h
  have h' := of_decide_eq_true h
  unfold hv
  split <;> first | omega | split <;> omega

theorem decodeOk_encByte (s : Bool) (b : Nat) (hb : b < 256) (r : List Nat) :
    decodeOk (encByte s b ++ r) = decodeOk r := by
  unfold encByte
  by_cases hl : literal s b = true
  · simp only [hl, ↓reduceIte]
    show decodeOk (b :: r) = decodeOk r
    exact decodeOk_lit b r (literal_ne_37 s b hl)
  · simp only [hl]
    show decodeOk (37 :: hexUpper (b / 16) :: hexUpper (b % 16) :: r) = decodeOk r
    rw [decodeOk_esc, hexOk_hexUpper (b / 16) (by omega), hexOk_hexUpper (b % 16) (by omega)]
    simp

theorem decodeRaw_encByte (s : Bool) (b : Nat) (hb : b < 256) (r : List Nat) :
    decodeRaw (encByte s b ++ r) = b :: decodeRaw r := by
  unfold encByte
  by_cases hl : literal s b = true
  · simp only [hl, ↓reduceIte]
    show decodeRaw (b :: r) = b :: decodeRaw r
    exact decodeRaw_lit b r (literal_ne_37 s b hl)
  · simp only [hl]
    show decodeRaw (37 :: hexUpper (b / 16) :: hexUpper (b % 16) :: r) = b :: decodeRaw r
    rw [decodeRaw_esc, hv_hexUpper (b / 16) (by omega), hv_hexUpper (b % 16) (by omega)]
    have h : b / 16 * 16 + b % 16 = b := by omega
    rw [h]

/-- Decoding what was encoded returns the input, in both slash modes. -/
theorem roundtrip (s : Bool) : ∀ bs : List Nat, (∀ b ∈ bs, b < 256) →
    decodeOk (encode s bs) = true ∧ decodeRaw (encode s bs) = bs
  | [], _ => by simp [encode, decodeOk, decodeRaw]
  | b :: bs, h => by
    have hb : b < 256 := h b (List.mem_cons.mpr (Or.inl rfl))
    have ih := roundtrip s bs (fun x hx => h x (List.mem_cons.mpr (Or.inr hx)))
    show decodeOk (encByte s b ++ encode s bs) = true ∧
      decodeRaw (encByte s b ++ encode s bs) = b :: bs
    rw [decodeOk_encByte s b hb, decodeRaw_encByte s b hb]
    exact ⟨ih.1, by rw [ih.2]⟩

/-! ## Length bound -/

theorem encByte_length_le (s : Bool) (b : Nat) : (encByte s b).length ≤ 3 := by
  unfold encByte
  split <;> simp

/-- Output length is at most three times the input length (no overflow when
`3 * length` fits, which `encoded_len` checks against `MAX_BUFFER`). -/
theorem encode_length_le (s : Bool) : ∀ bs : List Nat, (encode s bs).length ≤ 3 * bs.length
  | [] => by simp [encode]
  | b :: bs => by
    have h1 := encByte_length_le s b
    have h2 := encode_length_le s bs
    show (encByte s b ++ encode s bs).length ≤ 3 * (b :: bs).length
    rw [List.length_append, List.length_cons]
    omega

/-! ## Decoded bytes stay bytes -/

theorem decodeRaw_lt : ∀ p : List Nat, (∀ b ∈ p, b < 256) → decodeOk p = true →
    ∀ x ∈ decodeRaw p, x < 256
  | [], _, _ => by simp [decodeRaw]
  | c :: rest, hb, hok => by
    by_cases hc : c = 37
    · subst hc
      cases rest with
      | nil => simp [decodeOk] at hok
      | cons h rest1 =>
        cases rest1 with
        | nil => simp [decodeOk] at hok
        | cons l r =>
          rw [decodeOk_esc] at hok
          simp only [Bool.and_eq_true] at hok
          obtain ⟨⟨hh, hl⟩, hr⟩ := hok
          have hb' : ∀ b ∈ r, b < 256 := fun b hm =>
            hb b (List.mem_cons.mpr (Or.inr (List.mem_cons.mpr (Or.inr (List.mem_cons.mpr (Or.inr hm))))))
          have ih := decodeRaw_lt r hb' hr
          intro x hx
          rw [decodeRaw_esc] at hx
          rcases List.mem_cons.mp hx with hx1 | hx2
          · have a := hv_lt h hh
            have b := hv_lt l hl
            omega
          · exact ih x hx2
    · have hb' : ∀ b ∈ rest, b < 256 := fun b hm => hb b (List.mem_cons.mpr (Or.inr hm))
      have ih := decodeRaw_lt rest hb' (by rw [decodeOk_lit c rest hc] at hok; exact hok)
      intro x hx
      rw [decodeRaw_lit c rest hc] at hx
      rcases List.mem_cons.mp hx with hx1 | hx2
      · rw [hx1]; exact hb c (List.mem_cons.mpr (Or.inl rfl))
      · exact ih x hx2

/-! ## Segments and canonical paths

`splitSlash p` returns the first segment and the remaining segments of `p`
split on every literal slash (byte 47), keeping empty segments. The result is
never empty by construction. `canonSeg` decodes one segment once and encodes it
with slash escaped; `canonPath` rejoins every segment with a slash. (Odin first
replaces an empty path by "/"; that step is outside this model.) -/

def splitSlash : List Nat → List Nat × List (List Nat)
  | [] => ([], [])
  | c :: rest =>
    if c = 47 then ([], (splitSlash rest).1 :: (splitSlash rest).2)
    else (c :: (splitSlash rest).1, (splitSlash rest).2)

def joinSlash : List Nat → List (List Nat) → List Nat
  | hd, [] => hd
  | hd, s :: ss => hd ++ 47 :: joinSlash s ss

def canonSeg (seg : List Nat) : List Nat := encode false (decodeRaw seg)

def canonOf (sp : List Nat × List (List Nat)) : List Nat :=
  joinSlash (canonSeg sp.1) (sp.2.map canonSeg)

def canonPath (p : List Nat) : List Nat := canonOf (splitSlash p)

theorem joinSlash_cons (c : Nat) (hd : List Nat) (tl : List (List Nat)) :
    joinSlash (c :: hd) tl = c :: joinSlash hd tl := by
  cases tl <;> simp [joinSlash]

/-- Splitting then joining reproduces the path exactly. -/
theorem join_split : ∀ p : List Nat, joinSlash (splitSlash p).1 (splitSlash p).2 = p
  | [] => by simp [splitSlash, joinSlash]
  | c :: rest => by
    have ih := join_split rest
    by_cases hc : c = 47
    · subst hc
      simp [splitSlash, joinSlash, ih]
    · simp [splitSlash, hc, joinSlash_cons, ih]

theorem splitSlash_noslash : ∀ s : List Nat, 47 ∉ s → splitSlash s = (s, [])
  | [], _ => by simp [splitSlash]
  | c :: s, h => by
    have hc : c ≠ 47 := fun e => h (by simp [e])
    have hs : 47 ∉ s := fun m => h (List.mem_cons.mpr (Or.inr m))
    have ih := splitSlash_noslash s hs
    simp [splitSlash, hc, ih]

theorem splitSlash_append : ∀ s : List Nat, 47 ∉ s → ∀ r : List Nat,
    splitSlash (s ++ 47 :: r) = (s, (splitSlash r).1 :: (splitSlash r).2)
  | [], _, r => by simp [splitSlash]
  | c :: s, h, r => by
    have hc : c ≠ 47 := fun e => h (by simp [e])
    have hs : 47 ∉ s := fun m => h (List.mem_cons.mpr (Or.inr m))
    have ih := splitSlash_append s hs r
    simp [splitSlash, hc, ih]

theorem split_join : ∀ (tl : List (List Nat)) (hd : List Nat), 47 ∉ hd →
    (∀ s ∈ tl, 47 ∉ s) → splitSlash (joinSlash hd tl) = (hd, tl)
  | [], hd, h1, _ => by simp [joinSlash, splitSlash_noslash hd h1]
  | s :: ss, hd, h1, h2 => by
    have h2s : 47 ∉ s := h2 s (List.mem_cons.mpr (Or.inl rfl))
    have h2ss : ∀ x ∈ ss, 47 ∉ x := fun x hx => h2 x (List.mem_cons.mpr (Or.inr hx))
    have ih := split_join ss s h2s h2ss
    have ha := splitSlash_append hd h1 (joinSlash s ss)
    simp only [joinSlash]
    rw [ha, ih]
    try rfl

/-! ### Canonical segments contain no slash -/

theorem unreserved_ne_47 (b : Nat) (h : unreserved b = true) : b ≠ 47 := by
  unfold unreserved at h
  have h' := of_decide_eq_true h
  omega

theorem hexUpper_ne_47 (n : Nat) : hexUpper n ≠ 47 := by
  unfold hexUpper
  split <;> first | omega | split <;> omega

theorem encByte_no_slash (b : Nat) : 47 ∉ encByte false b := by
  unfold encByte
  by_cases hl : literal false b = true
  · simp only [hl, ↓reduceIte]
    have hu : unreserved b = true := by simpa [literal] using hl
    have hne := unreserved_ne_47 b hu
    intro hm
    simp at hm
    omega
  · simp only [hl]
    intro hm
    have h1 := hexUpper_ne_47 (b / 16)
    have h2 := hexUpper_ne_47 (b % 16)
    simp at hm
    omega

theorem encode_no_slash : ∀ bs : List Nat, 47 ∉ encode false bs
  | [] => by simp [encode]
  | b :: bs => by
    show 47 ∉ encByte false b ++ encode false bs
    intro hm
    rcases List.mem_append.mp hm with h | h
    · exact encByte_no_slash b h
    · exact encode_no_slash bs h

theorem canonSeg_no_slash (seg : List Nat) : 47 ∉ canonSeg seg :=
  encode_no_slash _

theorem canonSeg_nil : canonSeg [] = [] := by
  simp [canonSeg, decodeRaw, encode]

/-- Slash boundaries are preserved: re-splitting the canonical path yields
exactly the canonicalized segments, so the segment count and every empty
segment (repeated and terminal slashes) are unchanged and dot segments are
never resolved. -/
theorem split_canon (p : List Nat) :
    splitSlash (canonPath p) = (canonSeg (splitSlash p).1, (splitSlash p).2.map canonSeg) := by
  have h2 : ∀ s ∈ (splitSlash p).2.map canonSeg, 47 ∉ s := by
    intro s hs
    obtain ⟨t, _, rfl⟩ := List.mem_map.mp hs
    exact canonSeg_no_slash t
  show splitSlash (joinSlash (canonSeg (splitSlash p).1) ((splitSlash p).2.map canonSeg)) = _
  exact split_join _ _ (canonSeg_no_slash _) h2

theorem canonPath_segment_count (p : List Nat) :
    (splitSlash (canonPath p)).2.length = (splitSlash p).2.length := by
  rw [split_canon]
  simp

/-! ### Idempotence on valid paths -/

/-- A segment is valid when it holds bytes and every `%` has two hex digits. -/
def ValidSeg (seg : List Nat) : Prop := (∀ b ∈ seg, b < 256) ∧ decodeOk seg = true

theorem canonSeg_idem (seg : List Nat) (hv : ValidSeg seg) :
    canonSeg (canonSeg seg) = canonSeg seg := by
  unfold canonSeg
  rw [(roundtrip false (decodeRaw seg) (decodeRaw_lt seg hv.1 hv.2)).2]

theorem map_idem_on (f : List Nat → List Nat) :
    ∀ l : List (List Nat), (∀ s ∈ l, f (f s) = f s) → (l.map f).map f = l.map f
  | [], _ => rfl
  | s :: ss, h => by
    simp only [List.map_cons]
    rw [h s (List.mem_cons.mpr (Or.inl rfl)),
      map_idem_on f ss (fun x hx => h x (List.mem_cons.mpr (Or.inr hx)))]

/-- Canonicalizing twice equals canonicalizing once when every segment of the
path is valid (Odin rejects other paths with `Invalid_Escape`). -/
theorem canonPath_idem (p : List Nat)
    (hv : ∀ seg ∈ (splitSlash p).1 :: (splitSlash p).2, ValidSeg seg) :
    canonPath (canonPath p) = canonPath p := by
  have hs := split_canon p
  have h1 : canonSeg (canonSeg (splitSlash p).1) = canonSeg (splitSlash p).1 :=
    canonSeg_idem _ (hv _ (List.mem_cons.mpr (Or.inl rfl)))
  have h2 : ((splitSlash p).2.map canonSeg).map canonSeg = (splitSlash p).2.map canonSeg :=
    map_idem_on canonSeg _ (fun s hm =>
      canonSeg_idem s (hv s (List.mem_cons.mpr (Or.inr hm))))
  have e1 : canonPath (canonPath p) = canonOf (splitSlash (canonPath p)) := rfl
  rw [e1, hs]
  show joinSlash (canonSeg (canonSeg (splitSlash p).1))
      (((splitSlash p).2.map canonSeg).map canonSeg) = canonPath p
  rw [h1, h2]
  try rfl

-- canonical_path_into supplies the root only when the input path is empty.
def requestPath (p : List Nat) : List Nat :=
  canonPath (if p.isEmpty then [47] else p)

theorem requestPath_root : requestPath [] = [47] := by decide
theorem requestPath_cons (b : Nat) (bs : List Nat) :
    requestPath (b :: bs) = canonPath (b :: bs) := by rfl

theorem dot_preserved : canonSeg [46] = [46] := by decide
theorem parent_preserved : canonSeg [46, 46] = [46, 46] := by decide

end SigV4
