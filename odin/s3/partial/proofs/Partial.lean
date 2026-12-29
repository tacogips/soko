-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/partial
-- source-file: partial.odin sha256=0cac924c2513c74997526657fa400738d09aa93fa84fd0945b093ddc72aad712
-- overflow-default: wrap
-- body-sha256: 060a61078555adb120c343099c88bbb139decfd3e0020ff066aa89cbfcba9b8a
set_option linter.unusedVariables false
namespace Partial

def raven_ofint_u8 (i : Int) : UInt8 := UInt8.ofNat (i % 256).toNat
def raven_ofint_u64 (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat
def raven_shr_raw_u64 (a : UInt64) (n : Int) : UInt64 := raven_ofint_u64 ((a.toNat : Int) / 2 ^ n.toNat)
def raven_shr_u64 (a : UInt64) (n : Int) : Option UInt64 := if 0 ≤ n ∧ n < 64 then some (raven_shr_raw_u64 a n) else none

-- partial.odin:17:1
inductive Leave where
  | Both
  | Data
  | None
  deriving Repr, DecidableEq, Inhabited
def Leave.value : Leave → Int
  | Leave.Both => 0
  | Leave.Data => 1
  | Leave.None => 2

-- partial.odin:46:1
inductive Next where
  | Give_New
  | Give_Stored
  | Ask_Plain
  | Fail
  deriving Repr, DecidableEq, Inhabited
def Next.value : Next → Int
  | Next.Give_New => 0
  | Next.Give_Stored => 1
  | Next.Ask_Plain => 2
  | Next.Fail => 3

-- partial.odin:33:1
structure Left where
  ok : Bool
  size : UInt64
  deriving Repr, DecidableEq, Inhabited

def ENTRY : Int := 32

-- partial.odin:11:1
def entry_offset (index : UInt64) : UInt64 := Id.run do
  return (index * (32 : UInt64))

-- partial.odin:14:1
-- fault site partial.odin:14:56: Shift_In_Range (u64)
def length_byte (n : UInt64) (i : UInt64) : Option UInt8 := do
  let t3 ← (do let x2 ← (do let x1 ← (raven_shr_u64 n (((8 : UInt64) * i).toNat : Int)); pure (x1 &&& (255 : UInt64))); pure (raven_ofint_u8 (x2.toNat : Int)))
  return t3
-- proof obligation: a call of length_byte does not fault
def length_byte_no_fault (n : UInt64) (i : UInt64) : Prop := (Partial.length_byte n i).isSome = true

-- partial.odin:23:1
def leave (published : Bool) (mismatch : Bool) : Leave := Id.run do
  if published then
    return Leave.Data
  if mismatch then
    return Leave.None
  return Leave.Both

-- partial.odin:30:1
def number_add (n : UInt64) (b : UInt8) : UInt64 := Id.run do
  return ((n * (256 : UInt64)) + (raven_ofint_u64 (b.toNat : Int)))

-- partial.odin:39:1
def field_left (size : UInt64) (n : UInt64) : Left := Id.run do
  if (decide (size < (8 : UInt64))) then
    return ({ ok := false, size := (0 : UInt64) } : Left)
  if (decide (n > (size - (8 : UInt64)))) then
    return ({ ok := false, size := (0 : UInt64) } : Left)
  return ({ ok := true, size := ((size - (8 : UInt64)) - n) } : Left)

-- partial.odin:55:1
def after_get (fresh : Bool) (same : Bool) (asked : Bool) (other : Bool) : Next := Id.run do
  if fresh then
    return Next.Give_New
  if (!same) then
    return Next.Fail
  if (!asked) then
    return Next.Fail
  if other then
    return Next.Ask_Plain
  return Next.Give_Stored

end Partial
