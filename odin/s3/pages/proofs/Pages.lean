-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/s3/pages
-- source-file: pages.odin sha256=082f623302c5d37729c52012287b66abe5242215494ab59aab33e3093d03d3d8
-- overflow-default: wrap
-- body-sha256: ade3a4d241eec3c2d2d571fe607c6a2587025f5aa41bbb9881fd4926b37b98f7
set_option linter.unusedVariables false
namespace Pages

-- pages.odin:29:1
inductive Verdict where
  | Next
  | Done
  | Budget
  | Missing_Token
  | Cycle
  deriving Repr, DecidableEq, Inhabited
def Verdict.value : Verdict → Int
  | Verdict.Next => 0
  | Verdict.Done => 1
  | Verdict.Budget => 2
  | Verdict.Missing_Token => 3
  | Verdict.Cycle => 4

-- pages.odin:5:1
structure Limits where
  pages : UInt64
  entries : UInt64
  bytes : UInt64
  tokens : UInt64
  response : UInt64
  deriving Repr, DecidableEq, Inhabited

-- pages.odin:13:1
structure Counts where
  pages : UInt64
  entries : UInt64
  bytes : UInt64
  tokens : UInt64
  deriving Repr, DecidableEq, Inhabited

-- pages.odin:21:1
structure Page where
  entries : UInt64
  bytes : UInt64
  truncated : Bool
  token : UInt64
  repeated : Bool
  deriving Repr, DecidableEq, Inhabited

-- pages.odin:38:1
def fits (limit : UInt64) (used : UInt64) (cost : UInt64) : Bool := Id.run do
  return ((decide (used ≤ limit)) && (decide (cost ≤ (limit - used))))

-- pages.odin:42:1
def may_ask (l : Limits) (c : Counts) : Bool := Id.run do
  return (decide (c.pages < l.pages))

-- pages.odin:47:1
def room (l : Limits) (c : Counts) : UInt64 := Id.run do
  if (decide (c.bytes ≥ l.bytes)) then
    return (0 : UInt64)
  let mut left : UInt64 := (l.bytes - c.bytes)
  if (decide (left < l.response)) then
    return left
  return l.response

-- pages.odin:56:1
def accept (c : Counts) (l : Limits) (p : Page) : (Counts × Verdict) := Id.run do
  let mut c := c
  if (!(_root_.Pages.may_ask l c)) then
    return (c, Verdict.Budget)
  if (!(_root_.Pages.fits l.entries c.entries p.entries)) then
    return (c, Verdict.Budget)
  if (!(_root_.Pages.fits l.bytes c.bytes p.bytes)) then
    return (c, Verdict.Budget)
  c := { c with pages := (c.pages + (1 : UInt64)) }
  c := { c with entries := (c.entries + p.entries) }
  c := { c with bytes := (c.bytes + p.bytes) }
  if (!p.truncated) then
    return (c, Verdict.Done)
  if (decide (p.token = (0 : UInt64))) then
    return (c, Verdict.Missing_Token)
  if p.repeated then
    return (c, Verdict.Cycle)
  if (!(_root_.Pages.may_ask l c)) then
    return (c, Verdict.Budget)
  if (!(_root_.Pages.fits l.tokens c.tokens p.token)) then
    return (c, Verdict.Budget)
  c := { c with tokens := (c.tokens + p.token) }
  return (c, Verdict.Next)

end Pages
