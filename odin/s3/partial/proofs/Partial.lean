-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/partial
-- source-file: partial.odin sha256=767e7273fc34083cd5a477b2e08b3246f490fffd41b108a3223891b60a78e98e
-- overflow-default: wrap
-- body-sha256: 5d7c2dfa0fdc73befdf2723154e458cb72d235ea8eb486b63cc39b8bb091ad53
set_option linter.unusedVariables false
namespace Partial

def raven_ofint_u8 (i : Int) : UInt8 := UInt8.ofNat (i % 256).toNat
def raven_ofint_u64 (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat
def raven_shr_raw_u64 (a : UInt64) (n : Int) : UInt64 := raven_ofint_u64 ((a.toNat : Int) / 2 ^ n.toNat)
def raven_shr_u64 (a : UInt64) (n : Int) : Option UInt64 := if 0 ≤ n ∧ n < 64 then some (raven_shr_raw_u64 a n) else none

-- partial.odin:16:1
inductive Leave where
  | Both
  | Data
  | None
  deriving Repr, DecidableEq, Inhabited
def Leave.value : Leave → Int
  | Leave.Both => 0
  | Leave.Data => 1
  | Leave.None => 2

def ENTRY : Int := 32

-- partial.odin:10:1
def entry_offset (index : UInt64) : UInt64 := Id.run do
  return (index * (32 : UInt64))

-- partial.odin:13:1
-- fault site partial.odin:13:56: Shift_In_Range (u64)
def length_byte (n : UInt64) (i : UInt64) : Option UInt8 := do
  let t3 ← (do let x2 ← (do let x1 ← (raven_shr_u64 n (((8 : UInt64) * i).toNat : Int)); pure (x1 &&& (255 : UInt64))); pure (raven_ofint_u8 (x2.toNat : Int)))
  return t3
-- proof obligation: a call of length_byte does not fault
def length_byte_no_fault (n : UInt64) (i : UInt64) : Prop := (Partial.length_byte n i).isSome = true

-- partial.odin:22:1
def leave (published : Bool) (mismatch : Bool) : Leave := Id.run do
  if published then
    return Leave.Data
  if mismatch then
    return Leave.None
  return Leave.Both

end Partial
