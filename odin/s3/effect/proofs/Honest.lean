import Effect

/-! Theorems about the extracted `odin/s3/effect`. `Attempt.applied` is what the server really
did. `Attempt.Fair` states what is assumed about a server; it is not proved. -/
namespace Effect

structure Attempt where
  reply : Reply
  applied : Bool

/-- A request that was not sent or was refused did nothing; an accepted one was done. An
unclear one may or may not have been done. -/
def Attempt.Fair (a : Attempt) : Prop :=
  match a.reply with
  | .Not_Sent | .Refused => a.applied = false
  | .Accepted => a.applied = true
  | .Unclear => True

/-- The effect reported after these attempts. -/
def total (e : Effect) (l : List Attempt) : Effect := l.foldl (fun e a => add e a.reply) e

theorem add_none (e : Effect) (r : Reply) :
    add e r = Effect.None ↔ e = Effect.None ∧ (r = Reply.Not_Sent ∨ r = Reply.Refused) := by
  cases e <;> cases r <;> decide

theorem add_committed (e : Effect) (r : Reply) :
    add e r = Effect.Committed ↔ e = Effect.Committed ∨ r = Reply.Accepted := by
  cases e <;> cases r <;> decide

theorem total_none (e : Effect) (l : List Attempt) :
    total e l = Effect.None ↔
      e = Effect.None ∧ ∀ a ∈ l, a.reply = Reply.Not_Sent ∨ a.reply = Reply.Refused := by
  induction l generalizing e with
  | nil => simp [total]
  | cons a l ih =>
    have h := ih (add e a.reply)
    simp only [total, List.foldl_cons] at h ⊢
    rw [h, add_none]
    simp [and_assoc]

theorem total_committed (e : Effect) (l : List Attempt) :
    total e l = Effect.Committed ↔ e = Effect.Committed ∨ ∃ a ∈ l, a.reply = Reply.Accepted := by
  induction l generalizing e with
  | nil => simp [total]
  | cons a l ih =>
    have h := ih (add e a.reply)
    simp only [total, List.foldl_cons] at h ⊢
    rw [h, add_committed]
    simp [or_assoc]

/-- E1: `None` is reported only if no attempt was applied. -/
theorem none_sound (l : List Attempt) (fair : ∀ a ∈ l, a.Fair)
    (h : total Effect.None l = Effect.None) : ∀ a ∈ l, a.applied = false := by
  intro a ha
  have hf := fair a ha
  rcases ((total_none _ l).mp h).2 a ha with hr | hr <;> simpa [Attempt.Fair, hr] using hf

/-- `Committed` is reported only if an attempt was applied. -/
theorem committed_sound (l : List Attempt) (fair : ∀ a ∈ l, a.Fair)
    (h : total Effect.None l = Effect.Committed) : ∃ a ∈ l, a.applied = true := by
  rcases (total_committed _ l).mp h with h | ⟨a, ha, hr⟩
  · cases h
  · exact ⟨a, ha, by simpa [Attempt.Fair, hr] using fair a ha⟩

/-- `Unknown` is not an excuse: it needs an unclear attempt and no accepted one. -/
theorem unknown_exact (l : List Attempt) :
    total Effect.None l = Effect.Unknown ↔
      (∃ a ∈ l, a.reply = Reply.Unclear) ∧ ∀ a ∈ l, a.reply ≠ Reply.Accepted := by
  have hn := total_none Effect.None l
  have hc := total_committed Effect.None l
  constructor
  · intro h
    rw [h] at hn hc
    have noAccept : ∀ a ∈ l, a.reply ≠ Reply.Accepted := fun a ha hr => by
      have := hc.mpr (Or.inr ⟨a, ha, hr⟩)
      cases this
    refine ⟨?_, noAccept⟩
    apply Classical.byContradiction
    intro hu
    have : Effect.Unknown = Effect.None := hn.mpr ⟨rfl, fun a ha => by
      have h1 := noAccept a ha
      have h2 : a.reply ≠ Reply.Unclear := fun hr => hu ⟨a, ha, hr⟩
      cases hr : a.reply <;> simp_all⟩
    cases this
  · rintro ⟨⟨a, ha, hr⟩, hno⟩
    cases h : total Effect.None l with
    | None =>
      rcases (hn.mp h).2 a ha with h' | h' <;> rw [hr] at h' <;> cases h'
    | Unknown => rfl
    | Committed =>
      rcases hc.mp h with h' | ⟨b, hb, h'⟩
      · cases h'
      · exact absurd h' (hno b hb)

/-- E2 at the level of one answer: only a complete, final 3xx or 4xx answer refuses. -/
theorem refused_exact (sent : Bool) (status : UInt32) (complete transient : Bool) :
    judge sent status complete transient = Reply.Refused ↔
      sent = true ∧ complete = true ∧ transient = false ∧ 300 ≤ status ∧ status ≤ 499 := by
  simp only [judge, Id.run]
  cases sent <;> cases complete <;> cases transient <;>
    simp [pure] <;> (try split) <;> simp_all [UInt32.le_iff_toNat_le] <;> omega

theorem not_sent_exact (sent : Bool) (status : UInt32) (complete transient : Bool) :
    judge sent status complete transient = Reply.Not_Sent ↔ sent = false := by
  simp only [judge, Id.run]
  cases sent <;> simp [pure] <;> repeat' (first | split | simp)

end Effect
