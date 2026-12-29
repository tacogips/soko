/-!
Standalone proofs for the pure algorithms of `odin/objectfs` (see `names.odin`).

* No `sorry`, no admits, no new axioms, no runtime or FFI bindings.
* Definitions are mathematical (unbounded `Nat`); the u64 side conditions are stated as
  explicit hypotheses and proved sufficient (`rangeSelect_fits_u64`).
* Scope: arithmetic of ranges, slash decomposition and (both directions of) reconstruction of
  keys, the acceptance predicate of `split_slash`, `effective_limit` / `pick_cursor`, and
  pagination progress/losslessness over strictly ascending distinct keys, including the
  feed-back of the emitted continuation token (`token_feed`). These definitions are a model:
  no theorem here is about extracted Odin code. The arithmetic of `range_select` is proved in
  `../../decimal/proofs/Reading.lean` (`resolve_closed`) on the shipped code. The binary search inside `page_bounds` is
  proved in `../paging/proofs/Page.lean` on code extracted from the shipped package. The OS
  behaviour, digest implementations and allocation are NOT proved; native and differential
  tests cover them.

Check with `mise exec -- raven-lean prove odin/objectfs/proofs/ObjectFs.lean`
(or `mise exec -- raven verify odin/objectfs/proofs/ObjectFs.lean`).
-/

namespace ObjectFs

/-! ## Ranges

`range_select(size, {start, end})` in `names.odin`: accept exactly `start ≤ end ∧ start < size`
and return offset `start` with length `min(end, size - 1) - start + 1`. -/

def rangeSelect (size start stop : Nat) : Option (Nat × Nat) :=
  if start ≤ stop ∧ start < size then
    some (start, (if stop < size - 1 then stop else size - 1) - start + 1)
  else
    none

/-- Rejection is exactly the complement of the acceptance condition. -/
theorem rangeSelect_none {size a b : Nat} (h : ¬ (a ≤ b ∧ a < size)) :
    rangeSelect size a b = none := by
  unfold rangeSelect
  split <;> simp_all

/-- Acceptance always yields a result. -/
theorem rangeSelect_some {size a b : Nat} (h : a ≤ b ∧ a < size) :
    ∃ l, rangeSelect size a b = some (a, l) := by
  refine ⟨(if b < size - 1 then b else size - 1) - a + 1, ?_⟩
  unfold rangeSelect
  split <;> simp_all

/-- Exact bounded length: the selected window lies inside the object and inside the request,
and it ends at the request end or at the object end. -/
theorem rangeSelect_spec {size a b o l : Nat} (h : rangeSelect size a b = some (o, l)) :
    o = a ∧ a ≤ b ∧ a < size ∧ 1 ≤ l ∧ a + l ≤ size ∧ a + l ≤ b + 1 ∧
      (a + l = size ∨ a + l = b + 1) := by
  unfold rangeSelect at h
  split at h
  · split at h <;> cases h <;> omega
  · cases h

/-- No u64 overflow: when the size fits in u64, so do the length and the end offset. The
Odin code computes `size - 1` (only after `start < size`), `last - start` (with
`start ≤ last`) and `+ 1`, each bounded by `size`; it never computes `end + 1`. -/
theorem rangeSelect_fits_u64 {size a b o l : Nat} (hs : size ≤ 18446744073709551615)
    (h : rangeSelect size a b = some (o, l)) :
    l ≤ 18446744073709551615 ∧ o + l ≤ 18446744073709551615 := by
  have := rangeSelect_spec h
  omega

/-! ## Keys: decomposition and reconstruction

Bytes are modelled as `Nat`; the separator is `47` (`/`). `splitSlash` is the splitting
done by `split_slash`; `join1 s rest` reconstructs `s / rest₀ / rest₁ ...`. -/

abbrev NoSlash (s : List Nat) : Prop := ∀ x ∈ s, x ≠ 47

def splitAux : List Nat → List Nat → List (List Nat)
  | [], acc => [acc.reverse]
  | b :: bs, acc => if b = 47 then acc.reverse :: splitAux bs [] else splitAux bs (b :: acc)

def splitSlash (bs : List Nat) : List (List Nat) := splitAux bs []

def join1 (s : List Nat) : List (List Nat) → List Nat
  | [] => s
  | t :: ts => s ++ 47 :: join1 t ts

theorem splitAux_noSlash (seg acc : List Nat) (h : NoSlash seg) :
    splitAux seg acc = [acc.reverse ++ seg] := by
  induction seg generalizing acc with
  | nil => simp [splitAux]
  | cons b bs ih =>
    have hb : b ≠ 47 := h b (by simp)
    have hbs : NoSlash bs := fun x hx => h x (by simp [hx])
    simp [splitAux, hb, ih (b :: acc) hbs]

theorem splitAux_append_slash (seg rest acc : List Nat) (h : NoSlash seg) :
    splitAux (seg ++ 47 :: rest) acc = (acc.reverse ++ seg) :: splitAux rest [] := by
  induction seg generalizing acc with
  | nil => simp [splitAux]
  | cons b bs ih =>
    have hb : b ≠ 47 := h b (by simp)
    have hbs : NoSlash bs := fun x hx => h x (by simp [hx])
    simp [splitAux, hb, ih (b :: acc) hbs]

theorem splitAux_join1 (rest : List (List Nat)) :
    ∀ (s acc : List Nat), NoSlash s → (∀ t ∈ rest, NoSlash t) →
      splitAux (join1 s rest) acc = (acc.reverse ++ s) :: rest := by
  induction rest with
  | nil =>
    intro s acc hs _
    simp [join1, splitAux_noSlash s acc hs]
  | cons t ts ih =>
    intro s acc hs hr
    have ht : NoSlash t := hr t (by simp)
    have hts : ∀ u ∈ ts, NoSlash u := fun u hu => hr u (by simp [hu])
    simp [join1, splitAux_append_slash s (join1 t ts) acc hs, ih t [] ht hts]

/-- Splitting a key built from slash-free components returns exactly those components. -/
theorem split_join (s : List Nat) (rest : List (List Nat)) (hs : NoSlash s)
    (hr : ∀ t ∈ rest, NoSlash t) : splitSlash (join1 s rest) = s :: rest := by
  have := splitAux_join1 rest s [] hs hr
  simpa [splitSlash] using this

/-- Different component lists never reconstruct to the same key: the decomposition is lossless. -/
theorem join_injective (s s' : List Nat) (r r' : List (List Nat))
    (hs : NoSlash s) (hs' : NoSlash s') (hr : ∀ t ∈ r, NoSlash t) (hr' : ∀ t ∈ r', NoSlash t)
    (h : join1 s r = join1 s' r') : s = s' ∧ r = r' := by
  have e := congrArg splitSlash h
  rw [split_join s r hs hr, split_join s' r' hs' hr'] at e
  simpa using e

/-! ## Pagination

Keys are modelled as `Nat` under `<`; the unsigned byte order of the Odin code is a strict
total order on distinct keys, which is all these arguments use. -/

/-- Keys strictly after a cursor. -/
def after (c : Nat) (l : List Nat) : List Nat := l.filter (fun k => decide (c < k))

theorem filter_nil_of_all (p : Nat → Bool) :
    ∀ (l : List Nat), (∀ x ∈ l, p x = false) → l.filter p = []
  | [], _ => rfl
  | x :: xs, h => by
    have hx : p x = false := h x (by simp)
    have hxs : xs.filter p = [] :=
      filter_nil_of_all p xs (fun y hy => h y (by simp [hy]))
    simp [hx, hxs]

theorem filter_self_of_all (p : Nat → Bool) :
    ∀ (l : List Nat), (∀ x ∈ l, p x = true) → l.filter p = l
  | [], _ => rfl
  | x :: xs, h => by
    have hx : p x = true := h x (by simp)
    have hxs : xs.filter p = xs :=
      filter_self_of_all p xs (fun y hy => h y (by simp [hy]))
    simp [hx, hxs]

/-- Strict progress and no duplication: if a page of strictly ascending keys ends with token
`m`, the keys strictly after `m` are exactly the remainder `r`. -/
theorem page_continues (q r : List Nat) (m : Nat) (h : (q ++ m :: r).Pairwise (· < ·)) :
    after m (q ++ m :: r) = r := by
  rw [List.pairwise_append] at h
  obtain ⟨_, hmr, hqr⟩ := h
  rw [List.pairwise_cons] at hmr
  obtain ⟨hm, _⟩ := hmr
  unfold after
  rw [List.filter_append]
  have h1 : q.filter (fun k => decide (m < k)) = [] := by
    apply filter_nil_of_all
    intro x hx
    have hxm : x < m := hqr x hx m (by simp)
    exact decide_eq_false (by omega)
  have hr : r.filter (fun k => decide (m < k)) = r :=
    filter_self_of_all _ r (fun x hx => decide_eq_true (hm x hx))
  have h2 : (m :: r).filter (fun k => decide (m < k)) = r := by
    simp [hr]
  simp [h1, h2]

/-- A positive limit on a nonempty list yields a nonempty page. -/
theorem page_progress (limit : Nat) (l : List Nat) (hl : 0 < limit) (hne : l ≠ []) :
    l.take limit ≠ [] := by
  cases limit with
  | zero => exact absurd hl (Nat.lt_irrefl 0)
  | succ n =>
    cases l with
    | nil => exact absurd rfl hne
    | cons x xs => simp

/-- A page and the remainder reassemble the list. -/
theorem page_lossless (limit : Nat) (l : List Nat) : l.take limit ++ l.drop limit = l :=
  List.take_append_drop limit l

/-- Draining by pages of `limit` keys (bounded by `fuel` iterations). -/
def drain (limit : Nat) : Nat → List Nat → List Nat
  | 0, _ => []
  | fuel + 1, l => if l = [] then [] else l.take limit ++ drain limit fuel (l.drop limit)

/-- With a positive limit the concatenation of all pages is the original list, provided the
fuel covers the length (each page consumes at least one key, so `length` iterations suffice). -/
theorem drain_eq (limit : Nat) (hl : 0 < limit) :
    ∀ (fuel : Nat) (l : List Nat), l.length ≤ fuel → drain limit fuel l = l := by
  intro fuel
  induction fuel with
  | zero =>
    intro l h
    cases l with
    | nil => simp [drain]
    | cons x xs => simp at h
  | succ n ih =>
    intro l h
    by_cases hnil : l = []
    · subst hnil
      simp [drain]
    · have hpos : 0 < l.length := by
        cases l with
        | nil => exact absurd rfl hnil
        | cons x xs => simp
      have hlen : (l.drop limit).length ≤ n := by
        rw [List.length_drop]
        omega
      simp [drain, hnil, ih _ hlen]

/-! ## Keys, round two: the right inverse and the validity predicate

`joinAll` reconstructs a key from its components (`join1` on a nonempty list). Together with
`split_join` this makes decomposition and reconstruction mutually inverse: every byte string
splits, and re-joining the pieces returns the original bytes, so no information is lost by
`split_slash`. `ValidSplit` is the exact acceptance condition of `split_slash` in `names.odin`:
a nonempty input, no empty component (`i == start` is rejected) and at most `MAX_SEGMENTS`
components. -/

def joinAll : List (List Nat) → List Nat
  | [] => []
  | s :: rest => join1 s rest

theorem joinAll_cons_cons (s t : List Nat) (ts : List (List Nat)) :
    joinAll (s :: t :: ts) = s ++ 47 :: joinAll (t :: ts) := by
  simp [joinAll, join1]

theorem splitAux_ne_nil : ∀ (bs acc : List Nat), splitAux bs acc ≠ []
  | [], acc => by simp [splitAux]
  | b :: bs, acc => by
    by_cases hb : b = 47
    · simp [splitAux, hb]
    · simpa [splitAux, hb] using splitAux_ne_nil bs (b :: acc)

theorem joinAll_splitAux : ∀ (bs acc : List Nat), joinAll (splitAux bs acc) = acc.reverse ++ bs
  | [], acc => by simp [splitAux, joinAll, join1]
  | b :: bs, acc => by
    by_cases hb : b = 47
    · have e : splitAux (b :: bs) acc = acc.reverse :: splitAux bs [] := by
        simp [splitAux, hb]
      have ih := joinAll_splitAux bs []
      rw [e]
      cases hs : splitAux bs [] with
      | nil => exact absurd hs (splitAux_ne_nil bs [])
      | cons t ts =>
        rw [hs] at ih
        rw [joinAll_cons_cons, ih]
        simp [hb]
    · have e : splitAux (b :: bs) acc = splitAux bs (b :: acc) := by
        simp [splitAux, hb]
      rw [e]
      simp [joinAll_splitAux bs (b :: acc)]

/-- Right inverse: re-joining the components of any byte string returns the string. -/
theorem joinAll_splitSlash (bs : List Nat) : joinAll (splitSlash bs) = bs := by
  have := joinAll_splitAux bs []
  simpa [splitSlash] using this

/-- `split_slash` accepts exactly: a nonempty input, no empty component, at most `m` components
(`m = MAX_SEGMENTS = 512` in the Odin code). -/
abbrev ValidSplit (m : Nat) (bs : List Nat) (segs : List (List Nat)) : Prop :=
  segs = splitSlash bs ∧ bs ≠ [] ∧ (∀ s ∈ segs, s ≠ []) ∧ segs.length ≤ m

/-- An accepted key is reconstructed exactly from its components. -/
theorem validSplit_join {m : Nat} {bs : List Nat} {segs : List (List Nat)}
    (h : ValidSplit m bs segs) : joinAll segs = bs := by
  obtain ⟨hs, _, _, _⟩ := h
  rw [hs]
  exact joinAll_splitSlash bs

/-- The empty string is rejected. -/
theorem validSplit_rejects_empty (m : Nat) (segs : List (List Nat)) : ¬ ValidSplit m [] segs := by
  intro h
  obtain ⟨_, hne, _, _⟩ := h
  exact hne rfl

/-- Any empty component (leading, trailing or doubled slash) is rejected. -/
theorem validSplit_rejects_empty_component {m : Nat} {bs : List Nat} {segs : List (List Nat)}
    (hempty : [] ∈ segs) : ¬ ValidSplit m bs segs := by
  intro h
  obtain ⟨_, _, hne, _⟩ := h
  exact hne [] hempty rfl

/-- A leading slash always produces an empty first component, hence is rejected. -/
theorem validSplit_rejects_leading_slash (m : Nat) (rest : List Nat) (segs : List (List Nat)) :
    ¬ ValidSplit m (47 :: rest) segs := by
  intro h
  obtain ⟨hs, _, hne, _⟩ := h
  have e : splitSlash (47 :: rest) = [] :: splitAux rest [] := by
    simp [splitSlash, splitAux]
  rw [e] at hs
  exact hne [] (by rw [hs]; simp) rfl

/-- The decomposition of a key is unique: two accepted decompositions of one string agree. -/
theorem validSplit_unique {m : Nat} {bs : List Nat} {a b : List (List Nat)}
    (ha : ValidSplit m bs a) (hb : ValidSplit m bs b) : a = b := by
  obtain ⟨ha1, _, _, _⟩ := ha
  obtain ⟨hb1, _, _, _⟩ := hb
  exact ha1.trans hb1.symm

/-! ## Listing limit and cursor selection

`effective_limit` and `pick_cursor` in `names.odin`. -/

def effLimit : Option Nat → Nat
  | none => 1000
  | some n => if n < 1000 then n else 1000

theorem effLimit_le (v : Option Nat) : effLimit v ≤ 1000 := by
  cases v with
  | none => simp [effLimit]
  | some n =>
    by_cases hn : n < 1000
    · simp [effLimit, hn] <;> omega
    · simp [effLimit, hn] <;> omega

theorem effLimit_exact (n : Nat) (h : n ≤ 1000) : effLimit (some n) = n := by
  by_cases hn : n < 1000
  · simp [effLimit, hn]
  · simp [effLimit, hn] <;> omega

theorem effLimit_zero : effLimit (some 0) = 0 := effLimit_exact 0 (by omega)

theorem effLimit_default : effLimit none = 1000 := by
  simp [effLimit]

/-- A request above the cap is served with exactly the cap. -/
theorem effLimit_capped (n : Nat) (h : 1000 ≤ n) : effLimit (some n) = 1000 := by
  have hn : ¬ n < 1000 := by omega
  simp [effLimit, hn]

/-- The cursor is the continuation token when it is nonempty, otherwise `start_after`. -/
def pickCursor (token startAfter : List Nat) : List Nat :=
  if token = [] then startAfter else token

theorem pickCursor_token (token startAfter : List Nat) (h : token ≠ []) :
    pickCursor token startAfter = token := by
  simp [pickCursor, h]

theorem pickCursor_empty (startAfter : List Nat) : pickCursor [] startAfter = startAfter := by
  simp [pickCursor]

/-! ## Feeding the emitted token back

`page_continues` states what follows a page when the cursor is the page's last key *within the
filtered list*. The listing actually returns the last key as `next_token` and the next call
filters the *whole* list by that token. `after_after` and `token_feed` prove the two views
agree, so draining by tokens loses and repeats nothing. -/

theorem after_after (c m : Nat) (l : List Nat) (h : c ≤ m) : after m (after c l) = after m l := by
  unfold after
  induction l with
  | nil => simp
  | cons x xs ih =>
    by_cases hm : m < x
    · have hc : c < x := by omega
      simp [hm, hc, ih]
    · by_cases hc : c < x <;> simp [hm, hc, ih]

/-- If the keys after cursor `c` are `q ++ m :: r` (a page ending at token `m`, remainder `r`),
then using `m` as the next cursor over the full list yields exactly the remainder `r`. -/
theorem token_feed (c m : Nat) (q r l : List Nat) (hs : l.Pairwise (· < ·))
    (hrest : after c l = q ++ m :: r) : after m l = r := by
  have hsorted : (after c l).Pairwise (· < ·) := by
    unfold after
    exact List.Pairwise.filter _ hs
  have hmem : m ∈ after c l := by
    rw [hrest]
    simp
  have hc : c < m := by
    unfold after at hmem
    have h2 := (List.mem_filter.mp hmem).2
    simpa using h2
  rw [← after_after c m l (Nat.le_of_lt hc), hrest]
  rw [hrest] at hsorted
  exact page_continues q r m hsorted

end ObjectFs
