import Machine

/-! Theorems about the extracted `advance` of odin/publish/machine.odin. -/
namespace Publish

/-- The state after the executor reported `rs`, one result per operation. -/
def run (s : State) (rs : List Result) : State := rs.foldl advance s

/-- What was performed, with its result. Nothing is performed after `Stop`. -/
def log (s : State) : List Result → List (Op × Result)
  | [] => []
  | r :: rs => if s.op = Op.Stop then [] else (s.op, r) :: log (advance s r) rs

/-- The only way to a durable replacement: data, close, every ancestor, name, parent. -/
def replaceOrder (n : Nat) : List (Op × Result) :=
  [(Op.Sync_Data, Result.Ok), (Op.Close, Result.Ok)] ++
  List.replicate n (Op.Sync_Ancestor, Result.Ok) ++
  [(Op.Sync_Ancestor, Result.Last), (Op.Rename, Result.Ok), (Op.Sync_Parent, Result.Ok)]

/-! `advance` as a table. Each row is checked against the extracted code by `rfl`. -/
section Table
variable (o : Outcome) (d : Bool)
@[simp] theorem data_ok : advance ⟨Op.Sync_Data, o, d⟩ Result.Ok = ⟨Op.Close, o, d⟩ := rfl
@[simp] theorem data_last : advance ⟨Op.Sync_Data, o, d⟩ Result.Last = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem data_failed : advance ⟨Op.Sync_Data, o, d⟩ Result.Failed = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem close_ok : advance ⟨Op.Close, o, true⟩ Result.Ok = ⟨Op.Sync_Ancestor, o, true⟩ := rfl
@[simp] theorem close_plain : advance ⟨Op.Close, o, false⟩ Result.Ok = ⟨Op.Rename, o, false⟩ := rfl
@[simp] theorem close_last : advance ⟨Op.Close, o, d⟩ Result.Last = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem close_failed : advance ⟨Op.Close, o, d⟩ Result.Failed = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem ancestor_ok : advance ⟨Op.Sync_Ancestor, o, d⟩ Result.Ok = ⟨Op.Sync_Ancestor, o, d⟩ := rfl
@[simp] theorem ancestor_last : advance ⟨Op.Sync_Ancestor, o, d⟩ Result.Last = ⟨Op.Rename, o, d⟩ := rfl
@[simp] theorem ancestor_failed : advance ⟨Op.Sync_Ancestor, o, d⟩ Result.Failed = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem rename_ok : advance ⟨Op.Rename, o, true⟩ Result.Ok = ⟨Op.Sync_Parent, o, true⟩ := rfl
@[simp] theorem rename_plain : advance ⟨Op.Rename, o, false⟩ Result.Ok = ⟨Op.Stop, Outcome.Published, false⟩ := rfl
@[simp] theorem rename_last : advance ⟨Op.Rename, o, d⟩ Result.Last = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem rename_failed : advance ⟨Op.Rename, o, d⟩ Result.Failed = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem unlink_ok : advance ⟨Op.Unlink, o, true⟩ Result.Ok = ⟨Op.Sync_Parent, o, true⟩ := rfl
@[simp] theorem unlink_plain : advance ⟨Op.Unlink, o, false⟩ Result.Ok = ⟨Op.Stop, Outcome.Published, false⟩ := rfl
@[simp] theorem unlink_last : advance ⟨Op.Unlink, o, d⟩ Result.Last = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem unlink_failed : advance ⟨Op.Unlink, o, d⟩ Result.Failed = ⟨Op.Stop, Outcome.Unchanged, d⟩ := rfl
@[simp] theorem parent_ok : advance ⟨Op.Sync_Parent, o, d⟩ Result.Ok = ⟨Op.Stop, Outcome.Durable, d⟩ := rfl
@[simp] theorem parent_last : advance ⟨Op.Sync_Parent, o, d⟩ Result.Last = ⟨Op.Stop, Outcome.Published, d⟩ := rfl
@[simp] theorem parent_failed : advance ⟨Op.Sync_Parent, o, d⟩ Result.Failed = ⟨Op.Stop, Outcome.Published, d⟩ := rfl
@[simp] theorem stop_any (r : Result) : advance ⟨Op.Stop, o, d⟩ r = ⟨Op.Stop, o, d⟩ := rfl
end Table

theorem run_stop (o : Outcome) (d : Bool) (rs : List Result) :
    run ⟨Op.Stop, o, d⟩ rs = ⟨Op.Stop, o, d⟩ := by
  induction rs with
  | nil => rfl
  | cons r rs ih => simpa [run] using ih

theorem log_stop (o : Outcome) (d : Bool) (rs : List Result) :
    log ⟨Op.Stop, o, d⟩ rs = [] := by
  cases rs <;> simp [log]

theorem run_cons (s : State) (r : Result) (rs : List Result) :
    run s (r :: rs) = run (advance s r) rs := rfl

theorem parent_durable (d : Bool) (rs : List Result)
    (h : (run ⟨Op.Sync_Parent, Outcome.Running, d⟩ rs).outcome = Outcome.Durable) :
    log ⟨Op.Sync_Parent, Outcome.Running, d⟩ rs = [(Op.Sync_Parent, Result.Ok)] := by
  cases rs with
  | nil => simp [run] at h
  | cons r rs =>
    rw [run_cons] at h
    cases r <;> simp [log, run_stop, log_stop] at h ⊢

theorem name_durable (o : Op) (ho : o = Op.Rename ∨ o = Op.Unlink) (d : Bool) (rs : List Result)
    (h : (run ⟨o, Outcome.Running, d⟩ rs).outcome = Outcome.Durable) :
    d = true ∧ log ⟨o, Outcome.Running, d⟩ rs = [(o, Result.Ok), (Op.Sync_Parent, Result.Ok)] := by
  cases rs with
  | nil => simp [run] at h
  | cons r rs =>
    rw [run_cons] at h
    rcases ho with rfl | rfl <;> cases r <;> cases d <;>
      simp [run_stop] at h <;>
      simpa [log] using parent_durable true rs h

theorem ancestor_durable (d : Bool) (rs : List Result)
    (h : (run ⟨Op.Sync_Ancestor, Outcome.Running, d⟩ rs).outcome = Outcome.Durable) :
    d = true ∧ ∃ n, log ⟨Op.Sync_Ancestor, Outcome.Running, d⟩ rs =
      List.replicate n (Op.Sync_Ancestor, Result.Ok) ++
      [(Op.Sync_Ancestor, Result.Last), (Op.Rename, Result.Ok), (Op.Sync_Parent, Result.Ok)] := by
  induction rs with
  | nil => simp [run] at h
  | cons r rs ih =>
    rw [run_cons] at h
    cases r with
    | Ok =>
      obtain ⟨hd, n, hn⟩ := ih (by simpa using h)
      refine ⟨hd, n + 1, ?_⟩
      simp [log, hn, List.replicate_succ]
    | Last =>
      obtain ⟨hd, hn⟩ := name_durable Op.Rename (Or.inl rfl) d rs (by simpa using h)
      refine ⟨hd, 0, ?_⟩
      simp [log, hn]
    | Failed => simp [run_stop] at h

/-- I1: success with the setting on means that everything was synced, in this order. -/
theorem durable_replace (d : Bool) (rs : List Result)
    (h : (run (begin_replace d) rs).outcome = Outcome.Durable) :
    d = true ∧ ∃ n, log (begin_replace d) rs = replaceOrder n := by
  change (run ⟨Op.Sync_Data, Outcome.Running, d⟩ rs).outcome = _ at h
  change d = true ∧ ∃ n, log ⟨Op.Sync_Data, Outcome.Running, d⟩ rs = _
  match rs with
  | [] => simp [run] at h
  | [r] => cases r <;> cases d <;> simp [run] at h
  | r :: q :: rs =>
    rw [run_cons, run_cons] at h
    cases r <;> cases q <;> cases d <;> simp [run_stop] at h
    · have hn := name_durable Op.Rename (Or.inl rfl) false rs h
      simp at hn
    · obtain ⟨_, n, hn⟩ := ancestor_durable true rs h
      exact ⟨rfl, n, by simp [log, hn, replaceOrder]⟩

theorem durable_remove (d : Bool) (rs : List Result)
    (h : (run (begin_remove d) rs).outcome = Outcome.Durable) :
    d = true ∧ log (begin_remove d) rs = [(Op.Unlink, Result.Ok), (Op.Sync_Parent, Result.Ok)] :=
  name_durable Op.Unlink (Or.inr rfl) d rs h

/-- Whether the log holds a successful change of the name. -/
def Named (l : List (Op × Result)) : Prop :=
  (Op.Rename, Result.Ok) ∈ l ∨ (Op.Unlink, Result.Ok) ∈ l

/-- What a state that may occur says about the name. -/
def Early (o : Op) : Prop :=
  o = Op.Sync_Data ∨ o = Op.Close ∨ o = Op.Sync_Ancestor ∨ o = Op.Rename ∨ o = Op.Unlink

theorem early_named (o : Op) (ho : Early o) (d : Bool) (rs : List Result) :
    ((run ⟨o, Outcome.Running, d⟩ rs).outcome = Outcome.Unchanged →
      ¬ Named (log ⟨o, Outcome.Running, d⟩ rs)) ∧
    ((run ⟨o, Outcome.Running, d⟩ rs).outcome = Outcome.Published →
      Named (log ⟨o, Outcome.Running, d⟩ rs)) := by
  induction rs generalizing o with
  | nil => simp [run]
  | cons r rs ih =>
    rw [run_cons]
    have parent : ∀ rs, (run ⟨Op.Sync_Parent, Outcome.Running, d⟩ rs).outcome ≠ Outcome.Unchanged := by
      intro rs
      cases rs with
      | nil => simp [run]
      | cons r rs => rw [run_cons]; cases r <;> simp [run_stop]
    rcases ho with rfl | rfl | rfl | rfl | rfl <;> cases r <;> cases d <;>
      simp [log, run_stop, log_stop, Named, parent]
    all_goals first
      | simpa [Named] using ih Op.Close (by simp [Early])
      | simpa [Named] using ih Op.Sync_Ancestor (by simp [Early])
      | simpa [Named] using ih Op.Rename (by simp [Early])

/-- I4: `Unchanged` is reported only if the name was not changed, and every other end of the
call only if it was. -/
theorem honest (d : Bool) (rs : List Result) (s : State)
    (hs : s = begin_replace d ∨ s = begin_remove d) :
    ((run s rs).outcome = Outcome.Unchanged → ¬ Named (log s rs)) ∧
    ((run s rs).outcome = Outcome.Published → Named (log s rs)) := by
  rcases hs with rfl | rfl
  · exact early_named Op.Sync_Data (by simp [Early]) d rs
  · exact early_named Op.Unlink (by simp [Early]) d rs

/-- With the setting off the order is the old one and no directory is synced. -/
theorem plain_replace :
    log (begin_replace false) [Result.Ok, Result.Ok, Result.Ok] =
      [(Op.Sync_Data, Result.Ok), (Op.Close, Result.Ok), (Op.Rename, Result.Ok)] ∧
    (run (begin_replace false) [Result.Ok, Result.Ok, Result.Ok]).outcome = Outcome.Published := by
  decide

end Publish
