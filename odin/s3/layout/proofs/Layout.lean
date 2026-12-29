-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/layout
-- source-file: layout.odin sha256=f2d10044d7ebd14561bfe9f4b9a062d60f5609cd4de29eeaf567891bdbd4c785
-- overflow-default: wrap
-- body-sha256: e28a710ab0dbd0139e7023734052bae99b9a86bf109c2c206e8aef1f2cfe090a
set_option linter.unusedVariables false
namespace Layout

def raven_ofint_u64 (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat
def raven_div_u64 (a b : UInt64) : Option UInt64 := if b = 0 then none else some (a / b)
def raven_rem_u64 (a b : UInt64) : Option UInt64 := if b = 0 then none else some (a % b)

-- layout.odin:7:1
structure Layout where
  size : UInt64
  count : UInt64
  ok : Bool
  deriving Repr, DecidableEq, Inhabited

-- layout.odin:14:1
-- fault site layout.odin:15:5: Div_Nonzero (u64)
-- fault site layout.odin:15:33: Div_Nonzero (u64)
-- fault site layout.odin:16:9: Div_Nonzero (u64)
def pieces (length : UInt64) (size : UInt64) : Option UInt64 := do
  let t2 ← (do let x1 ← (raven_rem_u64 length size); pure (decide (x1 = (0 : UInt64))))
  if t2 then
    let t3 ← (raven_div_u64 length size)
    return t3
  let t5 ← (do let x4 ← (raven_div_u64 length size); pure (x4 + (1 : UInt64)))
  return t5
-- proof obligation: a call of pieces does not fault
def pieces_no_fault (length : UInt64) (size : UInt64) : Prop := (Layout.pieces length size).isSome = true

-- layout.odin:21:1
def choose (length : UInt64) (wanted : UInt64) (most : UInt64) (longest : UInt64) : Option Layout := do
  let mut size : UInt64 ← (_root_.Layout.pieces length most)
  if (decide (size < wanted)) then
    size := wanted
  if (decide (size > longest)) then
    return ({ size := (0 : UInt64), count := (0 : UInt64), ok := false } : Layout)
  let t2 ← (do let x1 ← (_root_.Layout.pieces length size); pure ({ size := size, count := x1, ok := true } : Layout))
  return t2
-- proof obligation: a call of choose does not fault
def choose_no_fault (length : UInt64) (wanted : UInt64) (most : UInt64) (longest : UInt64) : Prop := (Layout.choose length wanted most longest).isSome = true

-- layout.odin:29:1
-- fault site layout.odin:30:17: Div_Nonzero (u64)
def fits (size : UInt64) (count : UInt64) (room : UInt64) : Option Bool := do
  let t2 ← (do let x1 ← (raven_div_u64 room count); pure (decide (size ≤ x1)))
  return t2
-- proof obligation: a call of fits does not fault
def fits_no_fault (size : UInt64) (count : UInt64) (room : UInt64) : Prop := (Layout.fits size count room).isSome = true

end Layout
