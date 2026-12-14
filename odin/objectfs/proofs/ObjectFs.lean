/-!
Standalone proofs for the pure algorithms of `odin/objectfs` (see `names.odin`).

* No `sorry`, no admits, no new axioms, no runtime or FFI bindings.
* Definitions are mathematical (unbounded `Nat`); the u64 side conditions are stated as
  explicit hypotheses and proved sufficient (`rangeSelect_fits_u64`).
* Scope: arithmetic of ranges, slash decomposition/reconstruction of keys, and pagination
  progress/losslessness over strictly ascending distinct keys. The OS behaviour, digest
  implementations and allocation are NOT covered here; they are covered by native tests.

Check with `mise exec -- raven-lean prove odin/objectfs/proofs/ObjectFs.lean`
(or `mise run verify:lean odin/objectfs/proofs/ObjectFs.lean`).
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

end ObjectFs
