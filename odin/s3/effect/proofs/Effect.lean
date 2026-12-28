-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/effect
-- source-file: effect.odin sha256=8f4ca3d4555e3df8c0b12db9b1715ff558355c690a5e6e5ea801e52975aafe54
-- overflow-default: wrap
-- body-sha256: 0c7ad4ebb7e4c15315cc63b0eb303310087ff248f2a195ec93ab4b59d98b3bf4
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

end Effect
