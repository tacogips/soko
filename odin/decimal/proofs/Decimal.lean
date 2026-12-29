-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/decimal
-- source-file: decimal.odin sha256=da984a37d4e655a28843c13bd3a976ce991b4a93649d6124bf4d922138a48422
-- overflow-default: wrap
-- body-sha256: b2680d91265e635599a6e884273aa5a74cd87acb6c072bb302cb85b2806fe6c4
set_option linter.unusedVariables false
namespace Decimal

def raven_ofint_u64 (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat
def raven_div_u64 (a b : UInt64) : Option UInt64 := if b = 0 then none else some (a / b)

-- decimal.odin:17:1
inductive Phase where
  | First
  | Last
  | Total
  | Bad
  deriving Repr, DecidableEq, Inhabited
def Phase.value : Phase → Int
  | Phase.First => 0
  | Phase.Last => 1
  | Phase.Total => 2
  | Phase.Bad => 3

-- decimal.odin:67:1
inductive Form where
  | Closed
  | Open
  | Suffix
  deriving Repr, DecidableEq, Inhabited
def Form.value : Form → Int
  | Form.Closed => 0
  | Form.Open => 1
  | Form.Suffix => 2

-- decimal.odin:5:1
structure Number where
  u_value : UInt64
  ok : Bool
  deriving Repr, DecidableEq, Inhabited

-- decimal.odin:25:1
structure Bounds where
  phase : Phase
  u_some : Bool
  first : UInt64
  last : UInt64
  total : UInt64
  deriving Repr, DecidableEq, Inhabited

-- decimal.odin:73:1
structure Span where
  first : UInt64
  last : UInt64
  ok : Bool
  deriving Repr, DecidableEq, Inhabited

-- decimal.odin:11:1
-- fault site decimal.odin:13:9: Div_Nonzero (u64)
def append_digit (n : UInt64) (d : UInt64) (base : UInt64) (most : UInt64) : Option Number := do
  if (decide (d > most)) then
    return ({ u_value := (0 : UInt64), ok := false } : Number)
  let t2 ← (do let x1 ← (raven_div_u64 (most - d) base); pure (decide (n > x1)))
  if t2 then
    return ({ u_value := (0 : UInt64), ok := false } : Number)
  return ({ u_value := ((n * base) + d), ok := true } : Number)
-- proof obligation: a call of append_digit does not fault
def append_digit_no_fault (n : UInt64) (d : UInt64) (base : UInt64) (most : UInt64) : Prop := (Decimal.append_digit n d base most).isSome = true

-- decimal.odin:33:1
def bounds_byte (b : Bounds) (c : UInt8) : Option Bounds := do
  let mut n : Bounds := b
  let mut bad : Bounds := ({ phase := Phase.Bad, u_some := false, first := (0 : UInt64), last := (0 : UInt64), total := (0 : UInt64) } : Bounds)
  if (decide (b.phase = Phase.Bad)) then
    return bad
  if ((decide (c ≥ (48 : UInt8))) && (decide (c ≤ (57 : UInt8)))) then
    let mut old : UInt64 := b.total
    if (decide (b.phase = Phase.First)) then
      old := b.first
    if (decide (b.phase = Phase.Last)) then
      old := b.last
    let mut v : Number ← (_root_.Decimal.append_digit old (raven_ofint_u64 ((c - (48 : UInt8)).toNat : Int)) (10 : UInt64) (18446744073709551615 : UInt64))
    if (!v.ok) then
      return bad
    n := { n with u_some := true }
    if (decide (b.phase = Phase.First)) then
      n := { n with first := v.u_value }
    if (decide (b.phase = Phase.Last)) then
      n := { n with last := v.u_value }
    if (decide (b.phase = Phase.Total)) then
      n := { n with total := v.u_value }
    return n
  if (!b.u_some) then
    return bad
  n := { n with u_some := false }
  if ((decide (c = (45 : UInt8))) && (decide (b.phase = Phase.First))) then
    n := { n with phase := Phase.Last }
    return n
  if ((decide (c = (47 : UInt8))) && (decide (b.phase = Phase.Last))) then
    n := { n with phase := Phase.Total }
    return n
  return bad
-- proof obligation: a call of bounds_byte does not fault
def bounds_byte_no_fault (b : Bounds) (c : UInt8) : Prop := (Decimal.bounds_byte b c).isSome = true

-- decimal.odin:63:1
def bounds_ok (b : Bounds) : Bool := Id.run do
  return ((((decide (b.phase = Phase.Total)) && b.u_some) && (decide (b.first ≤ b.last))) && (decide (b.last < b.total)))

-- decimal.odin:80:1
def resolve (form : Form) (first : UInt64) (last : UInt64) (count : UInt64) (size : UInt64) : Span := Id.run do
  let mut u_none : Span := ({ first := (0 : UInt64), last := (0 : UInt64), ok := false } : Span)
  if (decide (size = (0 : UInt64))) then
    return u_none
  if (decide (form = Form.Suffix)) then
    if (decide (count = (0 : UInt64))) then
      return u_none
    if (decide (count < size)) then
      return ({ first := (size - count), last := (size - (1 : UInt64)), ok := true } : Span)
    return ({ first := (0 : UInt64), last := (size - (1 : UInt64)), ok := true } : Span)
  if (decide (first ≥ size)) then
    return u_none
  if (decide (form = Form.Open)) then
    return ({ first := first, last := (size - (1 : UInt64)), ok := true } : Span)
  if (decide (last < first)) then
    return u_none
  if (decide (last < (size - (1 : UInt64)))) then
    return ({ first := first, last := last, ok := true } : Span)
  return ({ first := first, last := (size - (1 : UInt64)), ok := true } : Span)

end Decimal
