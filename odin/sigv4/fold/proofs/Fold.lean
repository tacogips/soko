-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/sigv4/fold
-- source-file: fold.odin sha256=ace2ff2b69ca63a530ad7f873162e334a339a439bc324884ab5940f83bc99c68
-- overflow-default: wrap
-- body-sha256: 324669e1f6291e88a1733588a3e7f3210432d80ee30d94f6b90b9d2d1d94cf3a
set_option linter.unusedVariables false
namespace Fold

-- fold.odin:12:1
structure Blanks where
  started : Bool
  owed : Bool
  deriving Repr, DecidableEq, Inhabited

-- fold.odin:17:1
structure Step where
  next : Blanks
  space : Bool
  keep : Bool
  deriving Repr, DecidableEq, Inhabited

-- fold.odin:6:1
def lower (c : UInt8) : UInt8 := Id.run do
  if ((decide (c ≥ (65 : UInt8))) && (decide (c ≤ (90 : UInt8)))) then
    return (c + (32 : UInt8))
  return c

-- fold.odin:25:1
def blank_byte (s : Blanks) (c : UInt8) : Step := Id.run do
  if ((decide (c = (32 : UInt8))) || (decide (c = (9 : UInt8)))) then
    return ({ next := ({ started := s.started, owed := s.started } : Blanks), space := false, keep := false } : Step)
  return ({ next := ({ started := true, owed := false } : Blanks), space := s.owed, keep := true } : Step)

end Fold
