-- raven-ir extract-lean (raven-ir/1 lean)
-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.
-- source: odin/calendar
-- source-file: calendar.odin sha256=86b20082851365be7ff1aab98c60b5b4d0a249423776e1c9a285ec94eaf26bb2
-- overflow-default: wrap
-- body-sha256: 8ee272a57e243c383aa753c40b95d61f5e8ab04158a4ecb1b523e9849c8a93f1
set_option linter.unusedVariables false
namespace Calendar

def raven_ofint_i64 (i : Int) : Int64 := Int64.ofInt i

-- calendar.odin:6:1
structure Date where
  year : Int64
  month : Int64
  day : Int64
  deriving Repr, DecidableEq, Inhabited

-- calendar.odin:12:1
-- fault site calendar.odin:13:10: Div_Nonzero (i64)
-- fault site calendar.odin:13:10: Div_No_Overflow (i64)
-- fault site calendar.odin:13:24: Div_Nonzero (i64)
-- fault site calendar.odin:13:24: Div_No_Overflow (i64)
-- fault site calendar.odin:13:41: Div_Nonzero (i64)
-- fault site calendar.odin:13:41: Div_No_Overflow (i64)
def is_leap (y : Int64) : Bool := Id.run do
  return (((decide ((raven_ofint_i64 (Int.tmod y.toInt 4)) = (0 : Int64))) && (decide ((raven_ofint_i64 (Int.tmod y.toInt 100)) ≠ (0 : Int64)))) || (decide ((raven_ofint_i64 (Int.tmod y.toInt 400)) = (0 : Int64))))

-- calendar.odin:17:1
def days_in_month (y : Int64) (m : Int64) : Int64 := Id.run do
  if (decide (m = (2 : Int64))) then
    if (_root_.Calendar.is_leap y) then
      return (29 : Int64)
    return (28 : Int64)
  if ((((decide (m = (4 : Int64))) || (decide (m = (6 : Int64)))) || (decide (m = (9 : Int64)))) || (decide (m = (11 : Int64)))) then
    return (30 : Int64)
  return (31 : Int64)

-- calendar.odin:27:1
-- fault site calendar.odin:28:20: Div_Nonzero (i64)
-- fault site calendar.odin:28:20: Div_No_Overflow (i64)
-- fault site calendar.odin:29:9: Div_Nonzero (i64)
-- fault site calendar.odin:29:9: Div_No_Overflow (i64)
def era_of_year (y : Int64) : Int64 := Id.run do
  if (decide (y < (0 : Int64))) then
    return (raven_ofint_i64 (Int.tdiv (y - (399 : Int64)).toInt 400))
  return (raven_ofint_i64 (Int.tdiv y.toInt 400))

-- calendar.odin:32:1
-- fault site calendar.odin:33:20: Div_Nonzero (i64)
-- fault site calendar.odin:33:20: Div_No_Overflow (i64)
-- fault site calendar.odin:34:9: Div_Nonzero (i64)
-- fault site calendar.odin:34:9: Div_No_Overflow (i64)
def era_of_day (z : Int64) : Int64 := Id.run do
  if (decide (z < (0 : Int64))) then
    return (raven_ofint_i64 (Int.tdiv (z - (146096 : Int64)).toInt 146097))
  return (raven_ofint_i64 (Int.tdiv z.toInt 146097))

-- calendar.odin:38:1
-- fault site calendar.odin:38:54: Div_Nonzero (i64)
-- fault site calendar.odin:38:54: Div_No_Overflow (i64)
-- fault site calendar.odin:38:62: Div_Nonzero (i64)
-- fault site calendar.odin:38:62: Div_No_Overflow (i64)
def year_start (y : Int64) : Int64 := Id.run do
  return (((y * (365 : Int64)) + (raven_ofint_i64 (Int.tdiv y.toInt 4))) - (raven_ofint_i64 (Int.tdiv y.toInt 100)))

-- calendar.odin:39:1
-- fault site calendar.odin:39:45: Div_Nonzero (i64)
-- fault site calendar.odin:39:45: Div_No_Overflow (i64)
def month_start (m : Int64) : Int64 := Id.run do
  return (raven_ofint_i64 (Int.tdiv (((153 : Int64) * m) + (2 : Int64)).toInt 5))

-- calendar.odin:42:1
-- fault site calendar.odin:42:41: Div_Nonzero (i64)
-- fault site calendar.odin:42:41: Div_No_Overflow (i64)
-- fault site calendar.odin:42:46: Div_Nonzero (i64)
-- fault site calendar.odin:42:46: Div_No_Overflow (i64)
-- fault site calendar.odin:42:57: Div_Nonzero (i64)
-- fault site calendar.odin:42:57: Div_No_Overflow (i64)
-- fault site calendar.odin:42:69: Div_Nonzero (i64)
-- fault site calendar.odin:42:69: Div_No_Overflow (i64)
def year_of (n : Int64) : Int64 := Id.run do
  return (raven_ofint_i64 (Int.tdiv (((n - (raven_ofint_i64 (Int.tdiv n.toInt 1460))) + (raven_ofint_i64 (Int.tdiv n.toInt 36524))) - (raven_ofint_i64 (Int.tdiv n.toInt 146096))).toInt 365))

-- calendar.odin:43:1
-- fault site calendar.odin:43:42: Div_Nonzero (i64)
-- fault site calendar.odin:43:42: Div_No_Overflow (i64)
def month_of (k : Int64) : Int64 := Id.run do
  return (raven_ofint_i64 (Int.tdiv (((5 : Int64) * k) + (2 : Int64)).toInt 153))

-- calendar.odin:46:1
-- fault site calendar.odin:50:52: Div_Nonzero (i64)
-- fault site calendar.odin:50:52: Div_No_Overflow (i64)
def days_from_date (d : Date) : Int64 := Id.run do
  let mut y : Int64 := d.year
  if (decide (d.month ≤ (2 : Int64))) then
    y := (y - (1 : Int64))
  let mut era : Int64 := (_root_.Calendar.era_of_year y)
  let mut in_era : Int64 := (((_root_.Calendar.year_start (y - (era * (400 : Int64)))) + (_root_.Calendar.month_start (raven_ofint_i64 (Int.tmod (d.month + (9 : Int64)).toInt 12)))) + (d.day - (1 : Int64)))
  return (((era * (146097 : Int64)) + in_era) - (719468 : Int64))

-- calendar.odin:65:1
def date_in_year (y : Int64) (k : Int64) : Date := Id.run do
  let mut m : Int64 := (_root_.Calendar.month_of k)
  let mut day : Int64 := ((k - (_root_.Calendar.month_start m)) + (1 : Int64))
  if (decide (m < (10 : Int64))) then
    return ({ year := y, month := (m + (3 : Int64)), day := day } : Date)
  return ({ year := (y + (1 : Int64)), month := (m - (9 : Int64)), day := day } : Date)

-- calendar.odin:60:1
def date_in_era (era : Int64) (n : Int64) : Date := Id.run do
  let mut y : Int64 := (_root_.Calendar.year_of n)
  return (_root_.Calendar.date_in_year ((era * (400 : Int64)) + y) (n - (_root_.Calendar.year_start y)))

-- calendar.odin:54:1
def date_from_days (days : Int64) : Date := Id.run do
  let mut era : Int64 := (_root_.Calendar.era_of_day (days + (719468 : Int64)))
  return (_root_.Calendar.date_in_era era ((days + (719468 : Int64)) - (era * (146097 : Int64))))

-- calendar.odin:73:1
-- fault site calendar.odin:74:7: Div_Nonzero (i64)
-- fault site calendar.odin:74:7: Div_No_Overflow (i64)
def weekday (days : Int64) : Int64 := Id.run do
  let mut w : Int64 := (raven_ofint_i64 (Int.tmod (days + (4 : Int64)).toInt 7))
  if (decide (w < (0 : Int64))) then
    return (w + (7 : Int64))
  return w

end Calendar
