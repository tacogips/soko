-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/batch
-- source-file: batch.odin sha256=b2a54158c802784133a1f2477b251d117e61495200fe697078e9073da7aee484
-- overflow-default: wrap
-- body-sha256: a123715571b8050dd780218ecd326c1ca4b3d11a9cf979d2435b43d8157fd2e4
set_option linter.unusedVariables false
namespace Batch

-- batch.odin:7:1
inductive Entry where
  | Deleted
  | Error
  deriving Repr, DecidableEq, Inhabited
def Entry.value : Entry → Int
  | Entry.Deleted => 0
  | Entry.Error => 1

-- batch.odin:13:1
inductive Verdict where
  | Unanswered
  | Deleted
  | Failed
  | Contradiction
  deriving Repr, DecidableEq, Inhabited
def Verdict.value : Verdict → Int
  | Verdict.Unanswered => 0
  | Verdict.Deleted => 1
  | Verdict.Failed => 2
  | Verdict.Contradiction => 3

-- batch.odin:21:1
inductive Whole where
  | Done
  | Unclear
  | Failed
  deriving Repr, DecidableEq, Inhabited
def Whole.value : Whole → Int
  | Whole.Done => 0
  | Whole.Unclear => 1
  | Whole.Failed => 2

-- batch.odin:27:1
def hear (v : Verdict) (e : Entry) : Verdict := Id.run do
  match v with
  | Verdict.Unanswered =>
    if (decide (e = Entry.Deleted)) then
      return Verdict.Deleted
    return Verdict.Failed
  | Verdict.Deleted =>
    if (decide (e = Entry.Deleted)) then
      return Verdict.Deleted
  | Verdict.Failed =>
    if (decide (e = Entry.Error)) then
      return Verdict.Failed
  | Verdict.Contradiction =>
    pure ()
  return Verdict.Contradiction

-- batch.odin:41:1
def join (w : Whole) (v : Verdict) : Whole := Id.run do
  if ((decide (w = Whole.Failed)) || (decide (v = Verdict.Failed))) then
    return Whole.Failed
  if (decide (v ≠ Verdict.Deleted)) then
    return Whole.Unclear
  return w

end Batch
