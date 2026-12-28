-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/objectfs/paging
-- source-file: paging.odin sha256=7d2624163bbf425fb6f521af546d99f53fcf56524dc542d6d96c509dc2c9ef7b
-- overflow-default: wrap
-- body-sha256: ae950f54a372279310dd8dda6487a8ba113a3f0e31410c1a1da18b81b18eb476
set_option linter.unusedVariables false
namespace Paging

-- paging.odin:6:1
structure Search where
  lo : UInt64
  hi : UInt64
  deriving Repr, DecidableEq, Inhabited

-- paging.odin:11:1
structure Window where
  lo : UInt64
  hi : UInt64
  truncated : Bool
  deriving Repr, DecidableEq, Inhabited

-- paging.odin:17:1
def search_begin (count : UInt64) : Search := Id.run do
  return ({ lo := (0 : UInt64), hi := count } : Search)

-- paging.odin:21:1
-- fault site paging.odin:22:16: Div_Nonzero (u64)
def search_mid (s : Search) : UInt64 := Id.run do
  return (s.lo + ((s.hi - s.lo) / (2 : UInt64)))

-- paging.odin:25:1
def search_step (s : Search) (after_cursor : Bool) : Search := Id.run do
  let mut s := s
  let mut mid : UInt64 := (_root_.Paging.search_mid s)
  if after_cursor then
    s := { s with hi := mid }
  else
    s := { s with lo := (mid + (1 : UInt64)) }
  return s

-- paging.odin:34:1
def window (lo : UInt64) (count : UInt64) (limit : UInt64) : Window := Id.run do
  if (decide (limit = (0 : UInt64))) then
    return ({ lo := (0 : UInt64), hi := (0 : UInt64), truncated := false } : Window)
  if (decide ((count - lo) > limit)) then
    return ({ lo := lo, hi := (lo + limit), truncated := true } : Window)
  return ({ lo := lo, hi := count, truncated := false } : Window)

end Paging
