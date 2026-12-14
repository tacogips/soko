/-
  Standalone Lean 4 proof for the query-tuple sort of odin/sigv4
  (canonical_query_into sorts encoded (name, value) tuples).

  Statement. For any `le` that is transitive and total, `isort le l` is a
  sorted permutation of `l`: it keeps every tuple with its multiplicity and
  orders them. With a total order that is also antisymmetric (lexicographic
  byte order on encoded names, then values) the sorted permutation is unique,
  so any correct sort, including the bottom-up merge sort in encoding.odin,
  produces the same bytes as this reference.

  Scope. The order axioms for byte-lexicographic comparison are taken as
  hypotheses here. The Odin merge sort is not translated; sort_test.odin checks
  exhaustively on small inputs that it returns a sorted permutation.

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

end SigV4Sort
