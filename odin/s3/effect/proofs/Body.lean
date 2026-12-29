import Effect

/-! Theorems about `judge_body` of the extracted `odin/s3/effect`: requests that a server may
answer with 200 before it has done the work. -/
namespace Effect

/-- Success needs all four: sent, a 2xx, read to its end, and a body that says so. -/
theorem body_accepted_exact (sent : Bool) (status : UInt32) (complete transient : Bool) (said : Said) :
    judge_body sent status complete transient said = Reply.Accepted ↔
      sent = true ∧ 200 ≤ status ∧ status ≤ 299 ∧ complete = true ∧ said = Said.Done := by
  simp only [judge_body, judge, Id.run]
  cases sent <;> cases complete <;> cases transient <;> cases said <;>
    simp [pure] <;> (repeat' split) <;>
    simp_all [UInt32.le_iff_toNat_le, UInt32.lt_iff_toNat_lt] <;> omega

/-- A refusal is a whole answer that is final: a 3xx or 4xx, or an error document in a 2xx. -/
theorem body_refused_exact (sent : Bool) (status : UInt32) (complete transient : Bool) (said : Said) :
    judge_body sent status complete transient said = Reply.Refused ↔
      sent = true ∧ complete = true ∧ transient = false ∧
        ((300 ≤ status ∧ status ≤ 499) ∨ (200 ≤ status ∧ status ≤ 299 ∧ said = Said.Error)) := by
  simp only [judge_body, judge, Id.run]
  cases sent <;> cases complete <;> cases transient <;> cases said <;>
    simp [pure] <;> (repeat' split) <;>
    simp_all [UInt32.le_iff_toNat_le, UInt32.lt_iff_toNat_lt] <;> omega

theorem body_not_sent_exact (sent : Bool) (status : UInt32) (complete transient : Bool) (said : Said) :
    judge_body sent status complete transient said = Reply.Not_Sent ↔ sent = false := by
  simp only [judge_body, judge, Id.run]
  cases sent <;> cases complete <;> cases transient <;> cases said <;>
    simp [pure] <;> (repeat' split) <;> simp_all

end Effect
