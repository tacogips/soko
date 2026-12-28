-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/retry
-- source-file: retry.odin sha256=d1e6c2c4e54444ec8db0d13cdbe777d94b1e4bea5d38c1d4b1e702c296fd04cf
-- overflow-default: wrap
-- body-sha256: 588abfcb1ae38f33bc87b458d7a451b8497d32f882782399e3e5f4fece81b618
set_option linter.unusedVariables false
namespace Retry

def raven_ofint_u64 (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat
def raven_shl_raw_u64 (a : UInt64) (n : Int) : UInt64 := raven_ofint_u64 ((a.toNat : Int) * 2 ^ n.toNat)
def raven_shl_u64 (a : UInt64) (n : Int) : Option UInt64 := if 0 ≤ n ∧ n < 64 then some (raven_shl_raw_u64 a n) else none

-- retry.odin:7:1
inductive Kind where
  | Transport
  | Status
  | Trust
  | Local
  deriving Repr, DecidableEq, Inhabited
def Kind.value : Kind → Int
  | Kind.Transport => 0
  | Kind.Status => 1
  | Kind.Trust => 2
  | Kind.Local => 3

-- retry.odin:15:1
structure Budget where
  left : UInt64
  used : UInt64
  deriving Repr, DecidableEq, Inhabited

-- retry.odin:20:1
def transient_status (status : UInt32) : Bool := Id.run do
  return (((decide (status = (408 : UInt32))) || (decide (status = (429 : UInt32)))) || ((decide (status ≥ (500 : UInt32))) && (decide (status ≤ (599 : UInt32)))))

-- retry.odin:25:1
def again (kind : Kind) (status : UInt32) (transient_code : Bool) (replayable : Bool) (left : UInt64) : Bool := Id.run do
  if ((!replayable) || (decide (left = (0 : UInt64)))) then
    return false
  match kind with
  | Kind.Transport =>
    return true
  | Kind.Status =>
    if ((decide (status = (412 : UInt32))) || ((decide (status ≥ (300 : UInt32))) && (decide (status ≤ (399 : UInt32))))) then
      return false
    return (transient_code || (_root_.Retry.transient_status status))
  | Kind.Trust | Kind.Local =>
    return false

-- retry.odin:40:1
-- fault site retry.odin:43:9: Shift_In_Range (u64)
def wait_ms (used : UInt64) : Option UInt64 := do
  let mut shift : UInt64 := used
  if (decide (shift > (6 : UInt64))) then
    shift := (6 : UInt64)
  let t1 ← (raven_shl_u64 (50 : UInt64) (shift.toNat : Int))
  return t1
-- proof obligation: a call of wait_ms does not fault
def wait_ms_no_fault (used : UInt64) : Prop := (Retry.wait_ms used).isSome = true

-- retry.odin:47:1
def next (b : Budget) (kind : Kind) (status : UInt32) (transient_code : Bool) (replayable : Bool) : Option (Budget × UInt64) := do
  let mut b := b
  if (!(_root_.Retry.again kind status transient_code replayable b.left)) then
    return (b, (0 : UInt64))
  let mut wait : UInt64 ← (_root_.Retry.wait_ms b.used)
  b := { b with left := (b.left - (1 : UInt64)) }
  b := { b with used := (b.used + (1 : UInt64)) }
  return (b, wait)
-- proof obligation: a call of next does not fault
def next_no_fault (b : Budget) (kind : Kind) (status : UInt32) (transient_code : Bool) (replayable : Bool) : Prop := (Retry.next b kind status transient_code replayable).isSome = true

-- retry.odin:57:1
def restart (b : Budget) (changed : Bool) (clean : Bool) : (Budget × Bool) := Id.run do
  let mut b := b
  if (((!changed) || (!clean)) || (decide (b.left = (0 : UInt64)))) then
    return (b, false)
  b := { b with left := (b.left - (1 : UInt64)) }
  b := { b with used := (b.used + (1 : UInt64)) }
  return (b, true)

end Retry
