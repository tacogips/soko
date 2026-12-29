-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/delivery
-- source-file: delivery.odin sha256=3356bcde2842d09c3d303709d5d9ac5311050a19c9e4aefeacf22f70684234dc
-- overflow-default: wrap
-- body-sha256: 9bb7056cec60bb761cffa0d1bff0796ed8e18abd8035b66dc15dce46d0aca806
set_option linter.unusedVariables false
namespace Delivery

-- delivery.odin:7:1
structure State where
  limit : UInt64
  exact : Bool
  told : Bool
  stopped : Bool
  delivered : UInt64
  deriving Repr, DecidableEq, Inhabited

-- delivery.odin:15:1
def accept (limit : UInt64) (exact : Bool) : State := Id.run do
  return ({ limit := limit, exact := exact, told := false, stopped := false, delivered := (0 : UInt64) } : State)

-- delivery.odin:20:1
def fits (s : State) (bytes : UInt64) : Bool := Id.run do
  return ((!s.stopped) && (decide (bytes ≤ (s.limit - s.delivered))))

-- delivery.odin:25:1
def tell (s : State) : (State × Bool) := Id.run do
  let mut s := s
  if (s.told || s.stopped) then
    return (s, false)
  s := { s with told := true }
  return (s, true)

-- delivery.odin:32:1
def give (s : State) (bytes : UInt64) : (State × Bool) := Id.run do
  let mut s := s
  if ((!s.told) || (!(_root_.Delivery.fits s bytes))) then
    return (s, false)
  s := { s with delivered := (s.delivered + bytes) }
  return (s, true)

-- delivery.odin:38:1
def stop (s : State) : State := Id.run do
  let mut s := s
  s := { s with stopped := true }
  return s

-- delivery.odin:43:1
def whole (s : State) : Bool := Id.run do
  return ((!s.stopped) && ((!s.exact) || (decide (s.delivered = s.limit))))

end Delivery
