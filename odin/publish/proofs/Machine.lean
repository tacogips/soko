-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/publish
-- source-file: machine.odin sha256=c379fc915140d5edd29fb3438fb11b683899fc0e475e1b8691351ceaa948ddcd
-- overflow-default: wrap
-- body-sha256: 964cef984e2c0843aa729ef4bb432da4798ffbd549c2a65ad3e04d045a13258e
set_option linter.unusedVariables false
namespace Publish

-- machine.odin:6:1
inductive Op where
  | Sync_Data
  | Close
  | Sync_Ancestor
  | Rename
  | Unlink
  | Sync_Parent
  | Stop
  deriving Repr, DecidableEq, Inhabited
def Op.value : Op → Int
  | Op.Sync_Data => 0
  | Op.Close => 1
  | Op.Sync_Ancestor => 2
  | Op.Rename => 3
  | Op.Unlink => 4
  | Op.Sync_Parent => 5
  | Op.Stop => 6

-- machine.odin:16:1
inductive Result where
  | Ok
  | Last
  | Failed
  deriving Repr, DecidableEq, Inhabited
def Result.value : Result → Int
  | Result.Ok => 0
  | Result.Last => 1
  | Result.Failed => 2

-- machine.odin:22:1
inductive Outcome where
  | Unchanged
  | Running
  | Published
  | Durable
  deriving Repr, DecidableEq, Inhabited
def Outcome.value : Outcome → Int
  | Outcome.Unchanged => 0
  | Outcome.Running => 1
  | Outcome.Published => 2
  | Outcome.Durable => 3

-- machine.odin:29:1
structure State where
  op : Op
  outcome : Outcome
  durable : Bool
  deriving Repr, DecidableEq, Inhabited

-- machine.odin:35:1
def begin_replace (durable : Bool) : State := Id.run do
  return ({ op := Op.Sync_Data, outcome := Outcome.Running, durable := durable } : State)

-- machine.odin:39:1
def begin_remove (durable : Bool) : State := Id.run do
  return ({ op := Op.Unlink, outcome := Outcome.Running, durable := durable } : State)

-- machine.odin:43:1
def stop (s : State) (outcome : Outcome) : State := Id.run do
  let mut s := s
  s := { s with op := Op.Stop }
  s := { s with outcome := outcome }
  return s

-- machine.odin:48:1
def advance (s : State) (r : Result) : State := Id.run do
  let mut s := s
  match s.op with
  | Op.Sync_Data =>
    if (decide (r = Result.Ok)) then
      s := { s with op := Op.Close }
    else
      let t1 := (_root_.Publish.stop s Outcome.Unchanged)
      s := t1
  | Op.Close =>
    if (decide (r ≠ Result.Ok)) then
      let t2 := (_root_.Publish.stop s Outcome.Unchanged)
      s := t2
    else
      if s.durable then
        s := { s with op := Op.Sync_Ancestor }
      else
        s := { s with op := Op.Rename }
  | Op.Sync_Ancestor =>
    if (decide (r = Result.Failed)) then
      let t3 := (_root_.Publish.stop s Outcome.Unchanged)
      s := t3
    else
      if (decide (r = Result.Last)) then
        s := { s with op := Op.Rename }
  | Op.Rename | Op.Unlink =>
    if (decide (r ≠ Result.Ok)) then
      let t4 := (_root_.Publish.stop s Outcome.Unchanged)
      s := t4
    else
      if s.durable then
        s := { s with op := Op.Sync_Parent }
      else
        let t5 := (_root_.Publish.stop s Outcome.Published)
        s := t5
  | Op.Sync_Parent =>
    if (decide (r = Result.Ok)) then
      let t6 := (_root_.Publish.stop s Outcome.Durable)
      s := t6
    else
      let t7 := (_root_.Publish.stop s Outcome.Published)
      s := t7
  | Op.Stop =>
    pure ()
  return s

end Publish
