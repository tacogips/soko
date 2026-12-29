import Batch

/-! Theorems about the extracted `odin/s3/batch`. `verdict` and `report` are the two loops of
`odin/s3/delete_objects.odin` written in Lean; they are compared with that code by a test over
every short answer, not proved equal to it. -/
namespace Batch

variable {K : Type} [DecidableEq K]

/-- What the client hears about `k` when it walks through the whole answer. -/
def verdict (k : K) (doc : List (K × Entry)) : Verdict :=
  doc.foldl (fun v e => if e.1 = k then hear v e.2 else v) Verdict.Unanswered

/-- One line for each requested key, in the order of the request. -/
def report (keys : List K) (doc : List (K × Entry)) : List (K × Verdict) :=
  keys.map (fun k => (k, verdict k doc))

def whole (vs : List Verdict) : Whole := vs.foldl join Whole.Done

/-- The verdict as a function of the two facts that count. -/
def of (deleted failed : Bool) : Verdict :=
  match deleted, failed with
  | false, false => .Unanswered
  | true, false => .Deleted
  | false, true => .Failed
  | true, true => .Contradiction

theorem hear_deleted (d f : Bool) : hear (of d f) .Deleted = of true f := by
  cases d <;> cases f <;> decide

theorem hear_error (d f : Bool) : hear (of d f) .Error = of d true := by
  cases d <;> cases f <;> decide

theorem verdict_from (k : K) (doc : List (K × Entry)) (d f : Bool) :
    doc.foldl (fun v e => if e.1 = k then hear v e.2 else v) (of d f) =
      of (d || decide ((k, Entry.Deleted) ∈ doc)) (f || decide ((k, Entry.Error) ∈ doc)) := by
  induction doc generalizing d f with
  | nil => simp
  | cons e l ih =>
    obtain ⟨n, s⟩ := e
    by_cases h : n = k
    · subst h
      cases s
      · simp [hear_deleted, ih]
      · simp [hear_error, ih]
    · have h' : ¬ k = n := fun x => h x.symm
      simp [h, h', ih]

/-- Only two facts count: is the key named as deleted, and is it named with an error. -/
theorem verdict_exact (k : K) (doc : List (K × Entry)) :
    verdict k doc = of (decide ((k, Entry.Deleted) ∈ doc)) (decide ((k, Entry.Error) ∈ doc)) := by
  have h := verdict_from k doc false false
  simpa [verdict, of] using h

/-- D2 for one key: `Deleted` needs an entry that says so and none that says otherwise. -/
theorem deleted_exact (k : K) (doc : List (K × Entry)) :
    verdict k doc = .Deleted ↔ (k, Entry.Deleted) ∈ doc ∧ (k, Entry.Error) ∉ doc := by
  rw [verdict_exact]
  by_cases h : (k, Entry.Deleted) ∈ doc <;> by_cases g : (k, Entry.Error) ∈ doc <;> simp [h, g, of]

theorem failed_exact (k : K) (doc : List (K × Entry)) :
    verdict k doc = .Failed ↔ (k, Entry.Error) ∈ doc ∧ (k, Entry.Deleted) ∉ doc := by
  rw [verdict_exact]
  by_cases h : (k, Entry.Deleted) ∈ doc <;> by_cases g : (k, Entry.Error) ∈ doc <;> simp [h, g, of]

theorem unanswered_exact (k : K) (doc : List (K × Entry)) :
    verdict k doc = .Unanswered ↔ ∀ s, (k, s) ∉ doc := by
  rw [verdict_exact]
  constructor
  · intro h s
    by_cases a : (k, Entry.Deleted) ∈ doc <;> by_cases b : (k, Entry.Error) ∈ doc <;>
      simp [a, b, of] at h
    cases s <;> assumption
  · intro h
    simp [h, of]

/-- The order of the entries and their number do not count. -/
theorem same_entries (k : K) (a b : List (K × Entry)) (h : ∀ e, e ∈ a ↔ e ∈ b) :
    verdict k a = verdict k b := by
  simp [verdict_exact, h]

/-- An entry about another key changes nothing. -/
theorem stranger (k n : K) (s : Entry) (doc : List (K × Entry)) (h : n ≠ k) :
    verdict k ((n, s) :: doc) = verdict k doc := by
  have h' : ¬ k = n := fun x => h x.symm
  simp [verdict_exact, h']

/-- D1: the report has exactly the requested keys, in their order, each as often as asked. -/
theorem report_keys (keys : List K) (doc : List (K × Entry)) :
    (report keys doc).map Prod.fst = keys := by
  simp [report, Function.comp_def]

theorem whole_from (vs : List Verdict) (w : Whole) :
    (vs.foldl join w = .Done ↔ w = .Done ∧ ∀ v ∈ vs, v = .Deleted) ∧
    (vs.foldl join w = .Failed ↔ w = .Failed ∨ .Failed ∈ vs) := by
  induction vs generalizing w with
  | nil => simp
  | cons v l ih =>
    obtain ⟨h1, h2⟩ := ih (join w v)
    simp only [List.foldl_cons, h1, h2, List.mem_cons]
    cases w <;> cases v <;> simp [join, Id.run, pure]

/-- D2: the request succeeds exactly when every key was named as deleted and none with an error. -/
theorem done_exact (keys : List K) (doc : List (K × Entry)) :
    whole ((report keys doc).map Prod.snd) = .Done ↔
      ∀ k ∈ keys, (k, Entry.Deleted) ∈ doc ∧ (k, Entry.Error) ∉ doc := by
  simp [whole, whole_from, report, deleted_exact]

/-- A failed key is never hidden behind one that is only unclear. -/
theorem whole_failed (keys : List K) (doc : List (K × Entry)) :
    whole ((report keys doc).map Prod.snd) = .Failed ↔
      ∃ k ∈ keys, (k, Entry.Error) ∈ doc ∧ (k, Entry.Deleted) ∉ doc := by
  simp [whole, whole_from, report, failed_exact]

end Batch
