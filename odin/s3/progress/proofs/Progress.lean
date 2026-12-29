-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/progress
-- source-file: progress.odin sha256=8b211ac7d109d64af0b9db00f43f6cdd6273786f80b090203a79cc4655f9e1b7
-- overflow-default: wrap
-- body-sha256: 31226d933775e173e91bd624675b9762961ff1bf89e5318116159f920696f3f8
set_option linter.unusedVariables false
namespace Progress

-- progress.odin:6:1
structure State where
  reported : UInt64
  deriving Repr, DecidableEq, Inhabited

-- progress.odin:12:1
def offer (s : State) (done : UInt64) (total : UInt64) : (State × Bool) := Id.run do
  let mut s := s
  if ((decide (done ≤ s.reported)) || (decide (done > total))) then
    return (s, false)
  s := { s with reported := done }
  return (s, true)

end Progress
