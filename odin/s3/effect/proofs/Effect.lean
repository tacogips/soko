-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/effect
-- source-file: effect.odin sha256=ef31f1abda89d123fac2610c8fb920ada5524b7367c4a5234f077b893ede0c24
-- overflow-default: wrap
-- body-sha256: dcaa18e4b309d2645c8fa36929a0bdb985418810d2ba62a3daaf2c9fe77b7dff
set_option linter.unusedVariables false
namespace Effect

-- effect.odin:6:1
inductive Effect where
  | None
  | Unknown
  | Committed
  deriving Repr, DecidableEq, Inhabited
def Effect.value : Effect → Int
  | Effect.None => 0
  | Effect.Unknown => 1
  | Effect.Committed => 2

-- effect.odin:12:1
inductive Reply where
  | Not_Sent
  | Refused
  | Accepted
  | Unclear
  deriving Repr, DecidableEq, Inhabited
def Reply.value : Reply → Int
  | Reply.Not_Sent => 0
  | Reply.Refused => 1
  | Reply.Accepted => 2
  | Reply.Unclear => 3

-- effect.odin:36:1
inductive Said where
  | Nothing
  | Done
  | Error
  deriving Repr, DecidableEq, Inhabited
def Said.value : Said → Int
  | Said.Nothing => 0
  | Said.Done => 1
  | Said.Error => 2

-- effect.odin:21:1
def judge (sent : Bool) (status : UInt32) (complete : Bool) (transient : Bool) : Reply := Id.run do
  if (!sent) then
    return Reply.Not_Sent
  if ((decide (status ≥ (200 : UInt32))) && (decide (status ≤ (299 : UInt32)))) then
    return Reply.Accepted
  if (((complete && (!transient)) && (decide (status ≥ (300 : UInt32)))) && (decide (status ≤ (499 : UInt32)))) then
    return Reply.Refused
  return Reply.Unclear

-- effect.odin:28:1
def add (e : Effect) (r : Reply) : Effect := Id.run do
  if ((decide (e = Effect.Committed)) || (decide (r = Reply.Accepted))) then
    return Effect.Committed
  if (decide (r = Reply.Unclear)) then
    return Effect.Unknown
  return e

-- effect.odin:43:1
def judge_body (sent : Bool) (status : UInt32) (complete : Bool) (transient : Bool) (said : Said) : Reply := Id.run do
  if (((!sent) || (decide (status < (200 : UInt32)))) || (decide (status > (299 : UInt32)))) then
    return (_root_.Effect.judge sent status complete transient)
  if (!complete) then
    return Reply.Unclear
  match said with
  | Said.Done =>
    return Reply.Accepted
  | Said.Error =>
    if transient then
      return Reply.Unclear
    return Reply.Refused
  | Said.Nothing =>
    return Reply.Unclear

end Effect
