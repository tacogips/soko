-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/parts
-- source-file: parts.odin sha256=ccceffd254cff486030f0cde7b6228754e904ca6c101cbcc3989fb3e291e9edf
-- overflow-default: wrap
-- body-sha256: 56088255df58a75443f2d728739290e788dbc626d5cd906999a14647a6ba2292
set_option linter.unusedVariables false
namespace Parts

def raven_ofint_u64 (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat
def raven_div_u64 (a b : UInt64) : Option UInt64 := if b = 0 then none else some (a / b)
def raven_rem_u64 (a b : UInt64) : Option UInt64 := if b = 0 then none else some (a % b)

-- parts.odin:46:1
inductive Event where
  | Claim
  | Finish
  | Fail
  | Stop
  deriving Repr, DecidableEq, Inhabited
def Event.value : Event → Int
  | Event.Claim => 0
  | Event.Finish => 1
  | Event.Fail => 2
  | Event.Stop => 3

-- parts.odin:9:1
structure Span where
  first : UInt64
  length : UInt64
  size : UInt64
  deriving Repr, DecidableEq, Inhabited

-- parts.odin:16:1
structure Part where
  first : UInt64
  last : UInt64
  offset : UInt64
  length : UInt64
  deriving Repr, DecidableEq, Inhabited

-- parts.odin:38:1
structure State where
  next : UInt64
  running : UInt64
  finished : UInt64
  received : UInt64
  stopped : Bool
  deriving Repr, DecidableEq, Inhabited

-- parts.odin:23:1
-- fault site parts.odin:24:5: Div_Nonzero (u64)
-- fault site parts.odin:24:37: Div_Nonzero (u64)
-- fault site parts.odin:25:9: Div_Nonzero (u64)
def count (s : Span) : Option UInt64 := do
  let t2 ← (do let x1 ← (raven_rem_u64 s.length s.size); pure (decide (x1 = (0 : UInt64))))
  if t2 then
    let t3 ← (raven_div_u64 s.length s.size)
    return t3
  let t5 ← (do let x4 ← (raven_div_u64 s.length s.size); pure (x4 + (1 : UInt64)))
  return t5
-- proof obligation: a call of count does not fault
def count_no_fault (s : Span) : Prop := (Parts.count s).isSome = true

-- parts.odin:29:1
def part (s : Span) (index : UInt64) : Part := Id.run do
  let mut offset : UInt64 := (index * s.size)
  let mut length : UInt64 := (s.length - offset)
  if (decide (length > s.size)) then
    length := s.size
  let mut first : UInt64 := (s.first + offset)
  return ({ first := first, last := (first + (length - (1 : UInt64))), offset := offset, length := length } : Part)

-- parts.odin:56:1
def advance (s : State) (parts : UInt64) (event : Event) (bytes : UInt64) : (State × Bool) := Id.run do
  let mut s := s
  match event with
  | Event.Claim =>
    if (s.stopped || (decide (s.next ≥ parts))) then
      return (s, false)
    s := { s with next := (s.next + (1 : UInt64)) }
    s := { s with running := (s.running + (1 : UInt64)) }
    return (s, true)
  | Event.Finish =>
    s := { s with running := (s.running - (1 : UInt64)) }
    s := { s with finished := (s.finished + (1 : UInt64)) }
    s := { s with received := (s.received + bytes) }
    return (s, true)
  | Event.Fail =>
    s := { s with running := (s.running - (1 : UInt64)) }
  | Event.Stop =>
    pure ()
  if s.stopped then
    return (s, false)
  s := { s with stopped := true }
  return (s, true)

-- parts.odin:78:1
def complete (s : State) (span : Span) : Option Bool := do
  let t3 ← (do let x2 ← (if ((!s.stopped) && (decide (s.running = (0 : UInt64)))) then (do let x1 ← (_root_.Parts.count span); pure (decide (s.finished = x1))) else pure false); pure (x2 && (decide (s.received = span.length))))
  return t3
-- proof obligation: a call of complete does not fault
def complete_no_fault (s : State) (span : Span) : Prop := (Parts.complete s span).isSome = true

end Parts
