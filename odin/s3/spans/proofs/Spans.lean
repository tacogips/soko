-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/spans
-- source-file: spans.odin sha256=e2f963eaea91fe29178905c8e9f224cc49113e56ffd9a8a380abde011cccc53e
-- overflow-default: wrap
-- body-sha256: b55d35558b95360c4b5eb0ffa22ef3a979e26aca3bc3d9ab0e9bc3cd3bd4a365
set_option linter.unusedVariables false
namespace Spans

-- spans.odin:7:1
structure Want where
  offset : UInt64
  length : UInt64
  deriving Repr, DecidableEq, Inhabited

-- spans.odin:13:1
structure Limits where
  gap : UInt64
  span : UInt64
  extra : UInt64
  deriving Repr, DecidableEq, Inhabited

-- spans.odin:20:1
structure Span where
  first : UInt64
  last : UInt64
  extra : UInt64
  deriving Repr, DecidableEq, Inhabited

-- spans.odin:61:1
structure Room where
  limit : UInt64
  used : UInt64
  deriving Repr, DecidableEq, Inhabited

-- spans.odin:27:1
def inside (w : Want) (size : UInt64) : Bool := Id.run do
  return ((decide (w.length ≤ size)) && (decide (w.offset ≤ (size - w.length))))

-- spans.odin:32:1
def single (w : Want) : Span := Id.run do
  return ({ first := w.offset, last := (w.offset + (w.length - (1 : UInt64))), extra := (0 : UInt64) } : Span)

-- spans.odin:39:1
def add (s : Span) (w : Want) (l : Limits) : (Span × Bool) := Id.run do
  let mut s := s
  let mut last : UInt64 := (w.offset + (w.length - (1 : UInt64)))
  if (decide (last ≤ s.last)) then
    return (s, true)
  let mut gap : UInt64 := (0 : UInt64)
  if (decide (w.offset > s.last)) then
    gap := ((w.offset - s.last) - (1 : UInt64))
  if (((decide (gap > l.gap)) || (decide (gap > (l.extra - s.extra)))) || (decide ((last - s.first) ≥ l.span))) then
    return (s, false)
  s := { s with last := last }
  s := { s with extra := (s.extra + gap) }
  return (s, true)

-- spans.odin:51:1
def bytes (s : Span) : UInt64 := Id.run do
  return ((s.last - s.first) + (1 : UInt64))

-- spans.odin:56:1
def place (s : Span) (w : Want) : UInt64 := Id.run do
  return (w.offset - s.first)

-- spans.odin:67:1
def take (r : Room) (s : Span) : (Room × Bool) := Id.run do
  let mut r := r
  let mut n : UInt64 := (_root_.Spans.bytes s)
  if (decide (n > (r.limit - r.used))) then
    return (r, false)
  r := { r with used := (r.used + n) }
  return (r, true)

end Spans
