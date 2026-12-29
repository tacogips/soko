/-
  Standalone Lean 4 proof for the query-tuple sort of odin/sigv4
  (canonical_query_into sorts encoded (name, value) tuples).

  Statement. For any `le` that is transitive and total, `isort le l` is a
  sorted permutation of `l`: it keeps every tuple with its multiplicity and
  orders them. With a total order that is also antisymmetric (lexicographic
  byte order on encoded names, then values) the sorted permutation is unique,
  so any correct sort, including the bottom-up merge sort in encoding.odin,
  produces the same bytes as this reference.

  Scope. `lexLe` (bytewise, shorter prefix first) and `pairLe` (name, then
  value, as pair_less in encoding.odin) are proved total, transitive and
  antisymmetric, so `sorted_perm_unique` gives one sorted permutation of any
  tuple list. `omitSig` models the omit_signature filter: it keeps exactly the
  tuples whose name is not X-Amz-Signature, no tuple of another name is lost,
  and filtering commutes with sorting (`omitSig_isort`). The Odin merge sort
  itself is not translated; sort_test.odin checks exhaustively on small inputs
  that it returns a sorted permutation, which by uniqueness is `isort`.
  The names of signed headers are sorted by the same procedure. What their order
  means for the signed text is in ../fold/proofs/Block.lean.

  No `sorry`, no `admit`, no new axioms, no imports.
  Check with:  mise exec -- lean odin/sigv4/proofs/Sort.lean
-/
namespace SigV4Sort

variable {α : Type}

def insertBy (le : α → α → Bool) (x : α) : List α → List α
  | [] => [x]
  | y :: ys => if le x y = true then x :: y :: ys else y :: insertBy le x ys

def isort (le : α → α → Bool) : List α → List α
  | [] => []
  | x :: xs => insertBy le x (isort le xs)

theorem insertBy_perm (le : α → α → Bool) (x : α) :
    ∀ l : List α, List.Perm (insertBy le x l) (x :: l)
  | [] => List.Perm.refl _
  | y :: ys => by
    unfold insertBy
    split
    · exact List.Perm.refl _
    · exact (List.Perm.cons y (insertBy_perm le x ys)).trans (List.Perm.swap x y ys)

/-- No tuple is dropped, duplicated or invented. -/
theorem isort_perm (le : α → α → Bool) : ∀ l : List α, List.Perm (isort le l) l
  | [] => List.Perm.refl _
  | x :: xs => by
    unfold isort
    exact (insertBy_perm le x (isort le xs)).trans (List.Perm.cons x (isort_perm le xs))

theorem insertBy_sorted (le : α → α → Bool)
    (htrans : ∀ a b c, le a b = true → le b c = true → le a c = true)
    (htotal : ∀ a b, le a b = true ∨ le b a = true) (x : α) :
    ∀ l : List α, List.Pairwise (fun a b => le a b = true) l →
      List.Pairwise (fun a b => le a b = true) (insertBy le x l)
  | [], _ => by simp [insertBy]
  | y :: ys, h => by
    have hy := List.pairwise_cons.mp h
    unfold insertBy
    split
    · rename_i hxy
      refine List.Pairwise.cons ?_ h
      intro z hz
      rcases List.mem_cons.mp hz with hzy | hz'
      · rw [hzy]; exact hxy
      · exact htrans x y z hxy (hy.1 z hz')
    · rename_i hxy
      have ih := insertBy_sorted le htrans htotal x ys hy.2
      refine List.Pairwise.cons ?_ ih
      intro z hz
      have hz' : z ∈ x :: ys := (insertBy_perm le x ys).mem_iff.mp hz
      rcases List.mem_cons.mp hz' with hzx | hz''
      · rw [hzx]
        rcases htotal x y with h1 | h1
        · exact absurd h1 hxy
        · exact h1
      · exact hy.1 z hz''

/-- The result is ordered by `le`. -/
theorem isort_sorted (le : α → α → Bool)
    (htrans : ∀ a b c, le a b = true → le b c = true → le a c = true)
    (htotal : ∀ a b, le a b = true ∨ le b a = true) :
    ∀ l : List α, List.Pairwise (fun a b => le a b = true) (isort le l)
  | [] => List.Pairwise.nil
  | x :: xs => by
    unfold isort
    exact insertBy_sorted le htrans htotal x _ (isort_sorted le htrans htotal xs)

/-! ### Uniqueness of the sorted permutation -/

/-- With an antisymmetric `le`, two sorted permutations of one list are equal. -/
theorem sorted_perm_unique (le : α → α → Bool)
    (hanti : ∀ a b, le a b = true → le b a = true → a = b) :
    ∀ (l₁ l₂ : List α), List.Pairwise (fun a b => le a b = true) l₁ →
      List.Pairwise (fun a b => le a b = true) l₂ → List.Perm l₁ l₂ → l₁ = l₂
  | [], l₂, _, _, hp => by
    cases l₂ with
    | nil => rfl
    | cons y ys =>
      have hy : y ∈ ([] : List α) := hp.mem_iff.mpr (by simp)
      simp at hy
  | x :: xs, l₂, h₁, h₂, hp => by
    cases l₂ with
    | nil =>
      have hl := hp.length_eq
      simp at hl
    | cons y ys =>
      have p₁ := List.pairwise_cons.mp h₁
      have p₂ := List.pairwise_cons.mp h₂
      have hxmem : x ∈ y :: ys := hp.mem_iff.mp (by simp)
      have hymem : y ∈ x :: xs := hp.symm.mem_iff.mp (by simp)
      have hxy : x = y := by
        rcases List.mem_cons.mp hxmem with h | h
        · exact h
        · rcases List.mem_cons.mp hymem with h' | h'
          · exact h'.symm
          · exact hanti x y (p₁.1 y h') (p₂.1 x h)
      subst hxy
      have hp' : List.Perm xs ys := by
        first
          | exact (List.perm_cons _).mp hp
          | exact hp.cons_inv
          | simpa using hp
      exact congrArg (List.cons _) (sorted_perm_unique le hanti xs ys p₁.2 p₂.2 hp')

/-- Any sorted permutation of `l` is `isort le l`: every correct sorting
algorithm, including the bottom-up merge sort of encoding.odin, returns it. -/
theorem sorted_perm_eq_isort (le : α → α → Bool)
    (htrans : ∀ a b c, le a b = true → le b c = true → le a c = true)
    (htotal : ∀ a b, le a b = true ∨ le b a = true)
    (hanti : ∀ a b, le a b = true → le b a = true → a = b)
    (s l : List α) (hs : List.Pairwise (fun a b => le a b = true) s)
    (hp : List.Perm s l) : s = isort le l :=
  sorted_perm_unique le hanti s (isort le l) hs (isort_sorted le htrans htotal l)
    (hp.trans (isort_perm le l).symm)

/-! ### Byte-lexicographic order on encoded names and values

`lexLe` is the order of Odin string comparison: bytewise, a proper prefix
first. Bytes are modelled as `Nat`; nothing below depends on their range. -/

def lexLe : List Nat → List Nat → Bool
  | [], _ => true
  | _ :: _, [] => false
  | a :: as, b :: bs => if a < b then true else if a = b then lexLe as bs else false

theorem lexLe_total : ∀ (a b : List Nat), lexLe a b = true ∨ lexLe b a = true
  | [], _ => Or.inl (by simp [lexLe])
  | _ :: _, [] => Or.inr (by simp [lexLe])
  | a :: as, b :: bs => by
    by_cases hab : a < b
    · left
      simp [lexLe, hab]
    · by_cases hba : b < a
      · right
        simp [lexLe, hba]
      · have heq : a = b := by omega
        subst heq
        rcases lexLe_total as bs with h | h
        · left
          simp [lexLe, h]
        · right
          simp [lexLe, h]

theorem lexLe_antisymm :
    ∀ (a b : List Nat), lexLe a b = true → lexLe b a = true → a = b
  | [], [], _, _ => rfl
  | [], _ :: _, _, h => by simp [lexLe] at h
  | _ :: _, [], h, _ => by simp [lexLe] at h
  | a :: as, b :: bs, h1, h2 => by
    simp only [lexLe] at h1 h2
    by_cases hab : a < b
    · have hba : ¬ b < a := by omega
      have hne : ¬ b = a := by omega
      simp [hba, hne] at h2
    · by_cases heq : a = b
      · subst heq
        simp at h1 h2
        exact congrArg (List.cons _) (lexLe_antisymm as bs h1 h2)
      · simp [hab, heq] at h1

theorem lexLe_trans :
    ∀ (a b c : List Nat), lexLe a b = true → lexLe b c = true → lexLe a c = true
  | [], _, _, _, _ => by simp [lexLe]
  | _ :: _, [], _, h, _ => by simp [lexLe] at h
  | _ :: _, _ :: _, [], _, h => by simp [lexLe] at h
  | a :: as, b :: bs, c :: cs, h1, h2 => by
    simp only [lexLe] at h1 h2 ⊢
    by_cases hab : a < b
    · by_cases hbc : b < c
      · have hac : a < c := by omega
        simp [hac]
      · by_cases hbc' : b = c
        · subst hbc'
          simp [hab]
        · simp [hbc, hbc'] at h2
    · by_cases hab' : a = b
      · subst hab'
        by_cases hbc : a < c
        · simp [hbc]
        · by_cases hbc' : a = c
          · subst hbc'
            simp at h1 h2 ⊢
            exact lexLe_trans as bs cs h1 h2
          · simp [hbc, hbc'] at h2
      · simp [hab, hab'] at h1

/-! ### The comparator on (name, value) tuples

Odin `pair_less` compares names, and values only when the names are equal. -/

abbrev Tuple := List Nat × List Nat

def pairLe (p q : Tuple) : Bool :=
  if p.1 = q.1 then lexLe p.2 q.2 else lexLe p.1 q.1

theorem pairLe_total (p q : Tuple) : pairLe p q = true ∨ pairLe q p = true := by
  unfold pairLe
  by_cases h : p.1 = q.1
  · have h' : q.1 = p.1 := h.symm
    rw [ite_eq_left h, ite_eq_left h']
    exact lexLe_total _ _
  · have h' : ¬ q.1 = p.1 := fun e => h e.symm
    rw [ite_eq_right h, ite_eq_right h']
    exact lexLe_total _ _

theorem pairLe_antisymm (p q : Tuple)
    (h1 : pairLe p q = true) (h2 : pairLe q p = true) : p = q := by
  unfold pairLe at h1 h2
  by_cases h : p.1 = q.1
  · have h' : q.1 = p.1 := h.symm
    rw [ite_eq_left h] at h1
    rw [ite_eq_left h'] at h2
    exact Prod.ext h (lexLe_antisymm _ _ h1 h2)
  · have h' : ¬ q.1 = p.1 := fun e => h e.symm
    rw [ite_eq_right h] at h1
    rw [ite_eq_right h'] at h2
    exact absurd (lexLe_antisymm _ _ h1 h2) h

theorem pairLe_trans (p q r : Tuple)
    (h1 : pairLe p q = true) (h2 : pairLe q r = true) : pairLe p r = true := by
  unfold pairLe at h1 h2 ⊢
  by_cases hpq : p.1 = q.1
  · by_cases hqr : q.1 = r.1
    · have hpr : p.1 = r.1 := hpq.trans hqr
      rw [ite_eq_left hpq] at h1
      rw [ite_eq_left hqr] at h2
      rw [ite_eq_left hpr]
      exact lexLe_trans _ _ _ h1 h2
    · have hpr : ¬ p.1 = r.1 := fun e => hqr (hpq.symm.trans e)
      rw [ite_eq_left hpq] at h1
      rw [ite_eq_right hqr] at h2
      rw [ite_eq_right hpr]
      rw [hpq]
      exact h2
  · by_cases hqr : q.1 = r.1
    · have hpr : ¬ p.1 = r.1 := fun e => hpq (e.trans hqr.symm)
      rw [ite_eq_right hpq] at h1
      rw [ite_eq_left hqr] at h2
      rw [ite_eq_right hpr]
      rw [← hqr]
      exact h1
    · rw [ite_eq_right hpq] at h1
      rw [ite_eq_right hqr] at h2
      have hpr : ¬ p.1 = r.1 := by
        intro e
        apply hpq
        apply lexLe_antisymm _ _ h1
        rw [e]
        exact h2
      rw [ite_eq_right hpr]
      exact lexLe_trans _ _ _ h1 h2

/-- The query tuples are sorted by `isort pairLe`. -/
theorem tuples_sorted (l : List Tuple) :
    List.Pairwise (fun a b => pairLe a b = true) (isort pairLe l) :=
  isort_sorted pairLe pairLe_trans pairLe_total l

/-- Any correct sort of the tuples returns exactly `isort pairLe l`. -/
theorem tuples_sorted_unique (l s : List Tuple)
    (hs : List.Pairwise (fun a b => pairLe a b = true) s)
    (hp : List.Perm s l) : s = isort pairLe l :=
  sorted_perm_eq_isort pairLe pairLe_trans pairLe_total pairLe_antisymm s l hs hp

/-! ### omit_signature

`canonical_query_into` drops every tuple whose encoded name is exactly
`X-Amz-Signature` (while parsing) and sorts the rest. -/

def sigName : List Nat := "X-Amz-Signature".toList.map Char.toNat

def keepTuple (t : Tuple) : Bool := decide (t.1 ≠ sigName)

def omitSig (l : List Tuple) : List Tuple := l.filter keepTuple

theorem omitSig_mem (l : List Tuple) (t : Tuple) :
    t ∈ omitSig l ↔ t ∈ l ∧ t.1 ≠ sigName := by
  simp [omitSig, keepTuple]

theorem omitSig_sublist (l : List Tuple) : List.Sublist (omitSig l) l := by
  unfold omitSig
  first
    | exact List.filter_sublist _
    | exact List.filter_sublist

/-- Filtering the signature out before or after sorting gives the same list. -/
theorem omitSig_isort (l : List Tuple) :
    omitSig (isort pairLe l) = isort pairLe (omitSig l) := by
  have hsorted : List.Pairwise (fun a b => pairLe a b = true) (omitSig (isort pairLe l)) :=
    List.Pairwise.sublist (omitSig_sublist _) (tuples_sorted l)
  have hperm : List.Perm (omitSig (isort pairLe l)) (omitSig l) :=
    List.Perm.filter keepTuple (isort_perm pairLe l)
  exact tuples_sorted_unique (omitSig l) _ hsorted hperm

/-- The canonical tuple list: optional signature filtering, then sorting. -/
def canonTuples (dropSig : Bool) (l : List Tuple) : List Tuple :=
  isort pairLe (if dropSig then omitSig l else l)

theorem canonTuples_omit (l : List Tuple) :
    canonTuples true l = isort pairLe (omitSig l) := by
  simp [canonTuples]

theorem canonTuples_keep (l : List Tuple) :
    canonTuples false l = isort pairLe l := by
  simp [canonTuples]

/-- With `omit_signature`, no tuple named X-Amz-Signature remains. -/
theorem canonTuples_no_sig (l : List Tuple) :
    ∀ t ∈ canonTuples true l, t.1 ≠ sigName := by
  intro t ht
  rw [canonTuples_omit] at ht
  have hm : t ∈ omitSig l := (isort_perm pairLe (omitSig l)).mem_iff.mp ht
  exact ((omitSig_mem l t).mp hm).2

/-- Every other tuple is kept with its multiplicity. -/
theorem canonTuples_perm (l : List Tuple) :
    List.Perm (canonTuples true l) (omitSig l) := by
  rw [canonTuples_omit]
  exact isort_perm pairLe (omitSig l)

end SigV4Sort
