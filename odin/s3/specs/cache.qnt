// Calls of get_object_cached for one object and one cache directory, while others replace the
// object, damage the entry or kill the program. The rules of the client are stated here on their
// own and are compared with the shipped client by odin/s3/replay_cache.
module cache {
  // what: "none" | "good" | "bad" (damaged) | "alien" (a whole entry of another name).
  // v: the version that a good entry holds, else 0.
  type Entry = { what: str, v: int }
  // act: "init" | "call" | "answer" | "store" | "replace" | "damage" | "rest". how: its kind, or "".
  type Last = { act: str, how: str }

  var retries: int
  var version: int     // that the server holds
  var disk: Entry
  var before: Entry    // the disk before the last action
  var held: int        // version read from the disk for this call, 0 when none
  var asked: int       // version that the next request names, 0 when none
  var plain: bool      // this call asks again without the condition
  var tries: int       // exchanges since the last begin of a request
  var sends: int       // exchanges of this call
  var named: int       // version that the last answer of this call spoke about, 0 when none
  var ends: str        // how the last answer ended: "" | "new" | "same" | "error"
  var out: int         // version of the bytes that the call returned, 0 when none, -1 for damaged ones
  var err: str
  var hit: bool
  var stored: bool
  var trouble: str
  var left: int        // stages that were left in the directory
  var phase: str       // "idle" | "ask" | "write"
  var last: Last

  pure val MAX_VERSION = 3
  pure val TEMPORARY = Set("busy", "lost")
  // "serve": what a right server says. "weak": the same with a weak ETag. "deaf": the condition is
  // not looked at. "other": a 304 that names the present version although another was asked for.
  // "blank": a right 304 without an ETag. "odd": a 304 that nobody asked for.
  pure val ANSWERS = Set("serve", "weak", "deaf", "other", "blank", "odd", "busy", "lost", "gone", "denied")
  pure val STORES = Set("ok", "sync", "close", "rename", "jammed", "killed_early", "killed_late")
  pure val DAMAGES = Set("flip", "cut", "alien", "remove")

  // ---- the client's rules -------------------------------------------------------

  pure def usable(d: Entry): int = if (d.what == "good") d.v else 0
  pure def lookTrouble(d: Entry): str = if (d.what.in(Set("bad", "alien"))) "Damaged" else ""

  // fresh, same: what the answer was. asks: the version it was asked about. other: the 304 names
  // another one.
  pure def verdict(fresh: bool, same: bool, asks: int, other: bool): str =
    if (fresh) "new"
    else if (not(same) or asks == 0) "fail"
    else if (other) "plain"
    else "stored"

  // ---- the environment ----------------------------------------------------------

  // A right server answers 304 exactly if the named version is the present one.
  pure def isSame(how: str, asks: int, v: int): bool =
    how == "other" or how == "blank" or how == "odd" or (how == "serve" and asks == v)

  def possible(how: str): bool = and {
    how == "other" implies (asked != 0 and asked != version),
    how == "blank" implies (asked != 0 and asked == version),
    how == "odd" implies asked == 0,
    how == "deaf" implies asked != 0,
  }

  pure def errorOf(how: str): str =
    if (TEMPORARY.contains(how)) "Unavailable"
    else if (how == "gone") "Not_Found_Object"
    else if (how == "denied") "Access_Denied"
    else "Not_Modified"

  // ---- actions ------------------------------------------------------------------

  action start(r: int): bool = all {
    retries' = r, version' = 1, disk' = { what: "none", v: 0 }, before' = { what: "none", v: 0 }, held' = 0, asked' = 0, plain' = false,
    tries' = 0, sends' = 0, named' = 0, ends' = "", out' = 0, err' = "", hit' = false, stored' = false,
    trouble' = "", left' = 0, phase' = "idle", last' = { act: "init", how: "" },
  }

  action init = { nondet r = Set(0, 1).oneOf() start(r) }

  // The directory and the server as they are, the result of the last call as it is.
  action keepCall = all {
    retries' = retries, held' = held, asked' = asked, plain' = plain, tries' = tries, sends' = sends,
    named' = named, ends' = ends, out' = out, err' = err, hit' = hit, stored' = stored, trouble' = trouble,
    phase' = phase, before' = disk,
  }

  action replace = all {
    phase != "write", version < MAX_VERSION,
    version' = version + 1, disk' = disk, left' = left, last' = { act: "replace", how: "" }, keepCall,
  }

  // Between two calls. "alien" puts the whole entry of another object in the place.
  action damage(how: str): bool = all {
    phase == "idle", disk.what == "good",
    version' = version, left' = left, last' = { act: "damage", how: how },
    disk' = if (how == "remove") { what: "none", v: 0 }
      else { what: if (how == "alien") "alien" else "bad", v: 0 },
    keepCall,
  }

  // reads: what the client takes from the disk.
  action callWith(reads: Entry => int): bool = {
    val got = reads(disk)
    all {
      phase == "idle",
      retries' = retries, version' = version, disk' = disk, before' = disk, left' = left,
      held' = got, asked' = got, plain' = false, tries' = 0, sends' = 0, named' = 0, ends' = "",
      out' = 0, err' = "", hit' = false, stored' = false, trouble' = lookTrouble(disk),
      phase' = "ask", last' = { act: "call", how: "" },
    }
  }

  action answerWith(how: str, rule: (bool, bool, int, bool) => str, stores: str => bool): bool = {
    val same = isSame(how, asked, version)
    val fresh = how.in(Set("serve", "weak", "deaf")) and not(same)
    val again = TEMPORARY.contains(how) and tries < retries
    val then_ = rule(fresh, same, asked, how == "other")
    all {
      phase == "ask", possible(how),
      retries' = retries, version' = version, disk' = disk, before' = disk, left' = left, held' = held, stored' = false,
      trouble' = trouble, sends' = sends + 1,
      tries' = if (then_ == "plain") 0 else tries + 1,
      asked' = if (then_ == "plain") 0 else asked,
      plain' = (plain or then_ == "plain"),
      named' = if (fresh or same) version else 0,
      ends' = if (fresh) "new" else if (same) "same" else "error",
      out' = if (then_ == "new") version else if (then_ == "stored") held else 0,
      hit' = (then_ == "stored"),
      err' = if (then_ == "fail" and not(again)) errorOf(how) else "",
      phase' = if (again or then_ == "plain") "ask"
        else if (then_ == "new" and stores(how)) "write" else "idle",
      last' = { act: "answer", how: how },
    }
  }

  // The new entry is written beside the old one and renamed over it. "jammed": the rename fails and
  // the stage cannot be removed. "killed": the program dies before or after the rename; nobody gets
  // a result.
  action storeWith(how: str, inPlace: bool): bool = {
    val dead = how.in(Set("killed_early", "killed_late"))
    val done = how.in(Set("ok", "killed_late"))
    all {
      phase == "write",
      how.in(Set("jammed", "killed_early")) implies left < 2,
      before' = disk, retries' = retries, version' = version, held' = held, asked' = asked, plain' = plain, tries' = tries,
      sends' = sends, named' = named, ends' = ends, hit' = false, err' = "",
      disk' = if (done) { what: "good", v: named } else if (inPlace) { what: "bad", v: 0 } else disk,
      left' = if (how.in(Set("jammed", "killed_early"))) left + 1 else left,
      out' = if (dead) 0 else out,
      stored' = (how == "ok"),
      trouble' = if (dead) "" else if (how == "ok") trouble
        else if (how == "jammed") "Cleanup_Failed" else "Write_Failed",
      phase' = "idle", last' = { act: "store", how: how },
    }
  }

  action call: bool = callWith(usable)
  pure def isStrong(how: str): bool = how != "weak"

  action answer(how: str): bool = answerWith(how, verdict, isStrong)
  action store(how: str): bool = storeWith(how, false)

  action rest = all {
    phase == "idle", version' = version, disk' = disk, left' = left, last' = { act: "rest", how: "" }, keepCall,
  }

  action step = any {
    call, replace, rest,
    { nondet a = ANSWERS.oneOf() answer(a) },
    { nondet w = STORES.oneOf() store(w) },
    { nondet d = DAMAGES.oneOf() damage(d) },
  }

  // ---- invariants ---------------------------------------------------------------

  // C3: bytes that are given are those that the last answer spoke about, and stored ones are given
  // only after a 304.
  val confirmed = and {
    out != 0 implies out == named,
    hit implies (ends == "same" and out == held),
  }

  // C5: what is not whole is neither given nor asked about.
  val damage_unused = and { out >= 0, held >= 0, asked >= 0, asked != 0 implies asked == held }

  // C4: the cache never makes a call fail.
  val harmless = err != "" implies (ends == "error" or (ends == "same" and asked == 0))

  // C6: a store leaves the old entry or the new one, whole, whatever happens, and says which.
  val old_or_new = last.act == "store" implies and {
    disk == before or disk == { what: "good", v: named },
    stored implies (disk == { what: "good", v: out } and last.how == "ok"),
  }

  val bounded = and { tries <= retries + 1, sends <= 2 * (retries + 1) }

  val safe = and { confirmed, damage_unused, harmless, old_or_new, bounded }

  // ---- runs ---------------------------------------------------------------------

  run hit_run = start(1).then(call).then(answer("serve")).then(store("ok")).then(call).then(answer("busy")).then(answer("serve"))
    .expect(safe and hit and out == 1 and sends == 2)
  run changed_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("serve")).then(store("ok"))
    .then(call).then(answer("serve")).expect(safe and hit and out == 2)
  run during_run = start(1).then(call).then(answer("serve")).then(store("ok")).then(call).then(answer("lost")).then(replace).then(answer("serve"))
    .then(store("ok")).expect(safe and not(hit) and stored and out == 2 and sends == 2)
  run damaged_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(damage("flip")).then(call).then(answer("serve"))
    .then(store("ok")).expect(safe and stored and trouble == "Damaged" and out == 1)
  run cut_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(damage("cut")).then(call).then(answer("serve")).then(store("rename"))
    .expect(safe and not(stored) and trouble == "Write_Failed" and disk.what == "bad" and out == 1)
  run alien_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(damage("alien")).then(replace).then(call).then(answer("serve"))
    .then(store("ok")).expect(safe and out == 2 and trouble == "Damaged")
  run removed_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(damage("remove")).then(call).then(answer("serve"))
    .then(store("ok")).expect(safe and stored and trouble == "")
  run other_run = start(1).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("busy")).then(answer("other"))
    .then(answer("busy")).then(answer("serve")).then(store("ok"))
    .expect(safe and out == 2 and sends == 4 and tries == 2)
  run other_fails_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("other")).then(answer("gone"))
    .expect(safe and err == "Not_Found_Object" and disk.v == 1)
  run blank_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(call).then(answer("blank")).expect(safe and hit and out == 1)
  run odd_run = start(1).then(call).then(answer("odd")).expect(safe and err == "Not_Modified" and sends == 1)
  run weak_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("weak"))
    .expect(safe and out == 2 and not(stored) and disk.v == 1)
  run deaf_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(call).then(answer("deaf")).then(store("ok")).expect(safe and stored and not(hit))
  run denied_run = start(1).then(call).then(answer("serve")).then(store("ok")).then(call).then(answer("denied"))
    .expect(safe and err == "Access_Denied" and out == 0 and disk.v == 1)
  run spent_run = start(1).then(call).then(answer("serve")).then(store("ok")).then(call).then(answer("busy")).then(answer("lost"))
    .expect(safe and err == "Unavailable" and sends == 2)
  run write_run = start(0).then(call).then(answer("serve")).then(store("sync")).then(call)
    .then(answer("serve")).then(store("close")).expect(safe and out == 1 and disk.what == "none" and left == 0)
  run jammed_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("serve")).then(store("jammed"))
    .expect(safe and out == 2 and disk.v == 1 and left == 1 and trouble == "Cleanup_Failed")
  run killed_early_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("serve")).then(store("killed_early"))
    .then(call).then(answer("serve")).then(store("ok")).expect(safe and out == 2 and stored and left == 1)
  run killed_late_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("serve")).then(store("killed_late"))
    .then(call).then(answer("serve")).expect(safe and hit and out == 2)

  // Wrong rules: the named invariant must fail.
  run wrong_trusts_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call)
    .then(answerWith("other", (f, s, a, o) => if (f) "new" else if (s and a != 0) "stored" else "fail", h => true))
    .expect(not(confirmed))
  run wrong_offline_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call)
    .then(answerWith("gone", (f, s, a, o) => if (f) "new" else if (a != 0) "stored" else "fail", h => true))
    .expect(not(confirmed))
  run wrong_unchecked_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(damage("flip"))
    .then(callWith(d => if (d.what == "bad") -1 else usable(d))).expect(not(damage_unused))
  run wrong_gives_up_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call)
    .then(answerWith("other", (f, s, a, o) => if (f) "new" else "fail", h => true)).expect(not(harmless))
  run wrong_in_place_run = start(0).then(call).then(answer("serve")).then(store("ok")).then(replace).then(call).then(answer("serve"))
    .then(storeWith("killed_early", true)).expect(not(old_or_new))
}
