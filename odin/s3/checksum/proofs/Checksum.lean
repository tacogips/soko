-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/checksum
-- source-file: checksum.odin sha256=d16c37df7cecd13cf5485cdcc1c1436b0a8d75daff60f4e598311581920f2c66
-- overflow-default: wrap
-- body-sha256: b55f82b6f37f9df59df3c499b5469ddd20a834c0b3db6482229c0727ff3306b8
set_option linter.unusedVariables false
namespace Checksum

def raven_ofint_u8 (i : Int) : UInt8 := UInt8.ofNat (i % 256).toNat
def raven_ofint_u64 (i : Int) : UInt64 := UInt64.ofNat (i % 18446744073709551616).toNat

-- checksum.odin:52:1
inductive Form where
  | Broken
  | Digest
  | Parts
  deriving Repr, DecidableEq, Inhabited
def Form.value : Form → Int
  | Form.Broken => 0
  | Form.Digest => 1
  | Form.Parts => 2

-- checksum.odin:59:1
inductive Kind where
  | None
  | Full
  | Other
  deriving Repr, DecidableEq, Inhabited
def Kind.value : Kind → Int
  | Kind.None => 0
  | Kind.Full => 1
  | Kind.Other => 2

-- checksum.odin:66:1
inductive Said where
  | Nothing
  | Whole
  | Other
  | Unreadable
  deriving Repr, DecidableEq, Inhabited
def Said.value : Said → Int
  | Said.Nothing => 0
  | Said.Whole => 1
  | Said.Other => 2
  | Said.Unreadable => 3

-- checksum.odin:82:1
inductive Verdict where
  | Verified
  | None_Sent
  | Not_Whole
  | Differs
  | Unreadable
  deriving Repr, DecidableEq, Inhabited
def Verdict.value : Verdict → Int
  | Verdict.Verified => 0
  | Verdict.None_Sent => 1
  | Verdict.Not_Whole => 2
  | Verdict.Differs => 3
  | Verdict.Unreadable => 4

-- checksum.odin:16:1
structure Bits where
  ok : Bool
  u_value : UInt8
  deriving Repr, DecidableEq, Inhabited

-- checksum.odin:30:1
structure Three where
  a : UInt8
  b : UInt8
  c : UInt8
  deriving Repr, DecidableEq, Inhabited

-- checksum.odin:35:1
structure Four where
  a : UInt8
  b : UInt8
  c : UInt8
  d : UInt8
  deriving Repr, DecidableEq, Inhabited

-- checksum.odin:7:1
def letter (v : UInt8) : UInt8 := Id.run do
  if (decide (v < (26 : UInt8))) then
    return ((65 : UInt8) + v)
  if (decide (v < (52 : UInt8))) then
    return ((71 : UInt8) + v)
  if (decide (v < (62 : UInt8))) then
    return (v - (4 : UInt8))
  if (decide (v = (62 : UInt8))) then
    return (43 : UInt8)
  return (47 : UInt8)

-- checksum.odin:21:1
def bits (c : UInt8) : Bits := Id.run do
  if ((decide (c ≥ (65 : UInt8))) && (decide (c ≤ (90 : UInt8)))) then
    return ({ ok := true, u_value := (c - (65 : UInt8)) } : Bits)
  if ((decide (c ≥ (97 : UInt8))) && (decide (c ≤ (122 : UInt8)))) then
    return ({ ok := true, u_value := (c - (71 : UInt8)) } : Bits)
  if ((decide (c ≥ (48 : UInt8))) && (decide (c ≤ (57 : UInt8)))) then
    return ({ ok := true, u_value := (c + (4 : UInt8)) } : Bits)
  if (decide (c = (43 : UInt8))) then
    return ({ ok := true, u_value := (62 : UInt8) } : Bits)
  if (decide (c = (47 : UInt8))) then
    return ({ ok := true, u_value := (63 : UInt8) } : Bits)
  return ({ ok := false, u_value := (0 : UInt8) } : Bits)

-- checksum.odin:40:1
-- fault site checksum.odin:42:17: Div_Nonzero (u64)
-- fault site checksum.odin:42:33: Div_Nonzero (u64)
-- fault site checksum.odin:42:33: Div_Nonzero (u64)
-- fault site checksum.odin:42:52: Div_Nonzero (u64)
-- fault site checksum.odin:42:52: Div_Nonzero (u64)
-- fault site checksum.odin:42:69: Div_Nonzero (u64)
def split (t : Three) : Four := Id.run do
  let mut n : UInt64 := ((((raven_ofint_u64 (t.a.toNat : Int)) * (65536 : UInt64)) + ((raven_ofint_u64 (t.b.toNat : Int)) * (256 : UInt64))) + (raven_ofint_u64 (t.c.toNat : Int)))
  return ({ a := (raven_ofint_u8 ((n / (262144 : UInt64)).toNat : Int)), b := (raven_ofint_u8 (((n / (4096 : UInt64)) % (64 : UInt64)).toNat : Int)), c := (raven_ofint_u8 (((n / (64 : UInt64)) % (64 : UInt64)).toNat : Int)), d := (raven_ofint_u8 ((n % (64 : UInt64)).toNat : Int)) } : Four)

-- checksum.odin:46:1
-- fault site checksum.odin:48:18: Div_Nonzero (u64)
-- fault site checksum.odin:48:33: Div_Nonzero (u64)
-- fault site checksum.odin:48:33: Div_Nonzero (u64)
-- fault site checksum.odin:48:52: Div_Nonzero (u64)
def merge (f : Four) : Three := Id.run do
  let mut n : UInt64 := (((((raven_ofint_u64 (f.a.toNat : Int)) * (262144 : UInt64)) + ((raven_ofint_u64 (f.b.toNat : Int)) * (4096 : UInt64))) + ((raven_ofint_u64 (f.c.toNat : Int)) * (64 : UInt64))) + (raven_ofint_u64 (f.d.toNat : Int)))
  return ({ a := (raven_ofint_u8 ((n / (65536 : UInt64)).toNat : Int)), b := (raven_ofint_u8 (((n / (256 : UInt64)) % (256 : UInt64)).toNat : Int)), c := (raven_ofint_u8 ((n % (256 : UInt64)).toNat : Int)) } : Three)

-- checksum.odin:74:1
def hear (values : UInt64) (kinds : UInt64) (form : Form) (kind : Kind) : Said := Id.run do
  if (decide (values = (0 : UInt64))) then
    return Said.Nothing
  if (((decide (values > (1 : UInt64))) || (decide (kinds > (1 : UInt64)))) || (decide (form = Form.Broken))) then
    return Said.Unreadable
  if ((decide (form = Form.Parts)) || (decide (kind = Kind.Other))) then
    return Said.Other
  return Said.Whole

-- checksum.odin:91:1
def judge (said : Said) (same : Bool) : Verdict := Id.run do
  match said with
  | Said.Nothing =>
    return Verdict.None_Sent
  | Said.Other =>
    return Verdict.Not_Whole
  | Said.Unreadable =>
    return Verdict.Unreadable
  | Said.Whole =>
    pure ()
  if same then
    return Verdict.Verified
  return Verdict.Differs

end Checksum
