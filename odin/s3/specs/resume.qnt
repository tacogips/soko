// Several calls of download_file_parallel with `resume`, one after the other, for one destination.
// A call that fails or dies leaves a data file and a table with one entry for each part; the next
// call fetches only the parts whose bytes on the disk agree with their entry. Between the calls
// the object may be replaced, and a power loss may drop what was not synced. Several workers are
// the subject of parallel.qnt, restarts within a call that of restart.qnt.
module resume {
  // Part p of a call that wants the units from `first` holds unit first + p. A unit of version v
  // is the number v * 10 + unit. The name of a call is v * 10 + first: what its entries are bound to.
  type Entry = { name: int, bytes: int }
  // act: "init" | "change" | "call" | "answer" | "die" | "settle" | "lose" | "rest"
  type Last = { act: str, version: int, first: int, digest: str, kind: str, part: int, data: bool }

  var server: int           // version that the server holds
  var data: int -> int      // the data file, by parts; NOTHING if it does not exist
  var table: int -> Entry
  var fresh: Set[int]       // parts written since the last loss
  var phase: str            // "idle" | "running"
  var name: int             // of the running or last call
  var digest: str           // "right" | "wrong": the expected SHA-256 of the caller
  var at: int               // the part that is asked for
  var gets: Set[int]        // parts that this call has asked for
  var kept: Set[int]        // parts that this call took from the disk
  var err: str              // how the last call ended
  var dest: int -> int
  var shown: int            // name of the call that published last
  var calls: int
  var last: Last

  pure val NOTHING = 0 - 1
  pure val OLD = 0 - 2
  pure val TORN = 0 - 3     // neither the old nor the new bytes
  pure val NONE: Entry = { name: NOTHING, bytes: NOTHING }
  pure val JUNK: Entry = { name: TORN, bytes: TORN }
  pure val PARTS = 0.to(2)
  pure val CALLS = 3
  pure val SAY: Last = { act: "", version: 0, first: 0, digest: "", kind: "", part: 0, data: false }

  // Version 2 is shorter than the others.
  pure def units(v: int): int = if (v == 2) 2 else 3
  pure def count(n: int): int = units(n / 10) - n % 10
  pure def image(n: int): int -> int =
    PARTS.mapBy(p => if (n == OLD) OLD else if (p < count(n)) n + p else NOTHING)

  // ---- the client's rules, parameters so that wrong ones can be tried --------------
  type Rules = {
    blind: bool,    // an entry is trusted, the bytes are not read
    nameless: bool, // an entry is not bound to the object and the range
    stuck: bool,    // the parts stay after a wrong digest
    forgets: bool,  // nothing is ever taken from the disk
  }
  pure val RIGHT: Rules = { blind: false, nameless: false, stuck: false, forgets: false }

  pure def good(r: Rules, n: int, d: int, e: Entry): bool = and {
    not(r.forgets),
    e != NONE,
    r.nameless or e.name == n,
    r.blind or (e.bytes == d and d >= 0),
  }
  // The first part from `from` that has to be fetched, or the number of parts.
  pure def seek(r: Rules, n: int, from: int, d: int -> int, t: int -> Entry): int =
    val open = PARTS.filter(p => p >= from and p < count(n) and not(good(r, n, d.get(p), t.get(p))))
    if (open == Set()) count(n) else open.fold(count(n), (a, p) => if (p < a) p else a)

  // ---- actions ----------------------------------------------------------------------
  action init = all {
    server' = 0, data' = PARTS.mapBy(p => NOTHING), table' = PARTS.mapBy(p => NONE), fresh' = Set(),
    phase' = "idle", name' = OLD, digest' = "right", at' = 0, gets' = Set(), kept' = Set(), err' = "",
    dest' = PARTS.mapBy(p => OLD), shown' = OLD, calls' = 0, last' = { ...SAY, act: "init" },
  }

  // The details of a call that has ended are of no use after the next event.
  action forget: bool = {
    val over = phase == "idle"
    all {
      digest' = if (over) "right" else digest, at' = if (over) 0 else at, err' = if (over) "" else err,
      gets' = if (over) Set() else gets, kept' = if (over) Set() else kept,
    }
  }

  action change(v: int): bool = all {
    v != server, last.act != "change",
    server' = v, data' = data, table' = table, fresh' = fresh, phase' = phase, name' = name, forget,
    dest' = dest, shown' = shown,
    calls' = calls, last' = { ...SAY, act: "change", version: v },
  }

  // The HEAD was answered and the files are open. The data file gets the length of the span.
  action callWith(first: int, want: str, r: Rules): bool = {
    val n = server * 10 + first
    val file = PARTS.mapBy(p => if (p >= count(n)) NOTHING else if (data.get(p) == NOTHING) TORN else data.get(p))
    val upto = seek(r, n, 0, file, table)
    all {
      phase == "idle", calls < CALLS,
      server' = server, data' = file, table' = table, fresh' = fresh, phase' = "running", name' = n,
      digest' = want, at' = upto, gets' = if (upto < count(n)) Set(upto) else Set(),
      kept' = PARTS.filter(p => p < upto), err' = "", dest' = dest, shown' = shown, calls' = calls + 1,
      last' = { ...SAY, act: "call", first: first, digest: want },
    }
  }
  action call(first: int, want: str): bool = callWith(first, want, RIGHT)

  // An answer to the GET for part `at`. A failed call leaves its files.
  action answerWith(kind: str, r: Rules): bool = {
    val ok = kind == "ok"
    val file = if (ok) data.set(at, name + at) else if (kind == "cut") data.set(at, TORN) else data
    val list = if (ok) table.set(at, { name: name, bytes: name + at }) else table
    val upto = if (ok) seek(r, name, at + 1, file, list) else at
    all {
      phase == "running", at < count(name),
      if (kind == "changed") server != name / 10 else server == name / 10,
      server' = server, data' = file, table' = list,
      fresh' = if (kind == "changed") fresh else fresh.union(Set(at)),
      phase' = if (ok) "running" else "idle", name' = name, digest' = digest, at' = upto,
      gets' = if (ok and upto < count(name)) gets.union(Set(upto)) else gets,
      kept' = if (ok) kept.union(PARTS.filter(p => p > at and p < upto)) else kept,
      err' = if (ok) "" else if (kind == "changed") "Precondition_Failed" else "Unavailable",
      dest' = dest, shown' = shown, calls' = calls, last' = { ...SAY, act: "answer", kind: kind, part: at },
    }
  }
  action answer(kind: str): bool = answerWith(kind, RIGHT)

  // The process ends while a GET is open.
  action die: bool = all {
    phase == "running", at < count(name),
    server' = server, data' = data, table' = table, fresh' = fresh, phase' = "idle", name' = name,
    digest' = digest, at' = at, gets' = gets, kept' = kept, err' = "dead", dest' = dest, shown' = shown,
    calls' = calls, last' = { ...SAY, act: "die" },
  }

  // Every part is there: compare the digest and rename. kind "left": the table could not be removed;
  // "fault": the rename failed, and the files stay.
  action settleWith(kind: str, r: Rules): bool = {
    val wrong = digest == "wrong"
    val fault = kind == "fault"
    val stays = fault or (wrong and r.stuck)
    all {
      phase == "running", at == count(name), wrong implies kind == "",
      server' = server, fresh' = if (fault) fresh else Set(), phase' = "idle", name' = name, digest' = digest, at' = at,
      data' = if (stays) data else PARTS.mapBy(p => NOTHING),
      table' = if (kind == "left" or stays) table else PARTS.mapBy(p => NONE),
      gets' = gets, kept' = kept, err' = if (wrong) "Invalid_Response" else if (fault) "File_Io" else "",
      dest' = if (wrong or fault) dest else data, shown' = if (wrong or fault) shown else name,
      calls' = calls, last' = { ...SAY, act: "settle", kind: kind },
    }
  }
  action settle(kind: str): bool = settleWith(kind, RIGHT)

  // A power loss after a call that did not publish: the bytes or the entry of a part written
  // since the last loss are damaged.
  action lose(p: int, bytes: bool): bool = all {
    phase == "idle", fresh.contains(p), data.get(p) != NOTHING,
    data' = if (bytes) data.set(p, TORN) else data,
    table' = if (bytes) table else table.set(p, JUNK),
    server' = server, fresh' = fresh.exclude(Set(p)), phase' = phase, name' = name, forget,
    dest' = dest, shown' = shown, calls' = calls,
    last' = { ...SAY, act: "lose", part: p, data: bytes },
  }

  action rest: bool = all {
    phase == "idle", calls == CALLS,
    server' = server, data' = data, table' = table, fresh' = fresh, phase' = phase, name' = name,
    digest' = digest, at' = at, gets' = gets, kept' = kept, err' = err, dest' = dest, shown' = shown,
    calls' = calls, last' = { ...SAY, act: "rest" },
  }

  action changes = {
    nondet v = Set(0, 1, 2).oneOf()
    change(v)
  }
  action starts = {
    nondet first = Set(0, 1).oneOf()
    nondet want = Set("right", "wrong").oneOf()
    call(first, want)
  }
  action again = call(if (name == OLD) 0 else name % 10, "right")
  action answers = {
    nondet kind = Set("ok", "cut", "changed").oneOf()
    answer(kind)
  }
  action settles = {
    nondet kind = Set("", "left", "fault").oneOf()
    settle(kind)
  }
  action loses = {
    nondet p = PARTS.oneOf()
    nondet bytes = Set(true, false).oneOf()
    lose(p, bytes)
  }
  // Good answers and calls for the same range are listed twice, so that random traces resume more often.
  action step = any { changes, starts, again, answers, answer("ok"), die, settles, loses, rest }

  // ---- invariants -------------------------------------------------------------------

  // Z1, Z3: the destination is the whole span of one version, or the old file.
  val exact = dest == image(shown)

  // Z1: a part comes from the disk only if the disk holds the bytes that the server would send.
  val sound = phase == "running" implies kept.forall(p => data.get(p) == name + p)

  // Z2: a part that is whole on the disk, with its entry, is not asked for again.
  val thrifty = (phase == "running" and at < count(name)) implies
    not(data.get(at) == name + at and table.get(at) == { name: name, bytes: name + at })

  // Z2: after a wrong digest the next call begins with nothing.
  val clean = err == "Invalid_Response" implies
    (last.act == "settle" implies PARTS.forall(p => data.get(p) == NOTHING and table.get(p) == NONE))

  // Every part of a call is fetched or taken from the disk, never both.
  val counted = phase == "running" implies and {
    gets.intersect(kept) == Set(),
    gets.union(kept) == PARTS.filter(p => p < count(name) and p <= at),
  }

  val safe = and { exact, sound, thrifty, clean, counted }

  // ---- runs -------------------------------------------------------------------------
  run again_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(answer("cut"))
    .then(call(0, "right")).expect(kept == Set(0, 1)).then(answer("ok")).then(settle(""))
    .expect(safe and dest == image(0) and gets == Set(2))
  run dead_run = init.then(call(0, "right")).then(answer("ok")).then(die)
    .then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(settle("")).expect(safe and kept == Set(0))
  run lost_bytes_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(die).then(lose(0, true))
    .then(call(0, "right")).then(answer("ok")).expect(kept == Set(1)).then(answer("ok")).then(settle(""))
    .expect(safe and gets == Set(0, 2))
  run lost_entry_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(die).then(lose(1, false))
    .then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(settle("")).expect(safe and kept == Set(0))
  run changed_run = init.then(call(0, "right")).then(answer("ok")).then(change(1)).then(answer("changed"))
    .then(call(0, "right")).expect(kept == Set()).then(answer("ok")).then(answer("ok")).then(answer("ok"))
    .then(settle("")).expect(safe and dest == image(10))
  run shorter_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(die).then(change(2))
    .then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(settle("")).expect(safe and dest == image(20))
  run back_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(die).then(change(1))
    .then(call(0, "right")).then(answer("ok")).then(die).then(change(0))
    .then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(settle("")).expect(safe and kept == Set(1))
  run range_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(die)
    .then(call(1, "right")).then(answer("ok")).then(answer("cut")).then(call(1, "right")).then(answer("ok"))
    .then(settle("")).expect(safe and dest == image(1) and kept == Set(0))
  run digest_run = init.then(call(0, "wrong")).then(answer("ok")).then(answer("ok")).then(answer("ok"))
    .then(settle("")).expect(safe and err == "Invalid_Response").then(call(0, "right"))
    .then(answer("ok")).then(answer("ok")).then(answer("ok")).then(settle("")).expect(safe and gets == PARTS)
  run left_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(answer("ok"))
    .then(settle("left")).expect(table.get(0) != NONE).then(call(0, "right")).expect(kept == Set())
    .then(answer("ok")).then(answer("ok")).then(answer("ok")).then(settle("")).expect(safe)

  run fault_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(answer("ok"))
    .then(settle("fault")).then(call(0, "right")).expect(kept == PARTS and gets == Set()).then(settle("fault"))
    .expect(safe and dest == image(OLD)).then(lose(1, true)).then(call(0, "right")).then(answer("ok"))
    .expect(kept == Set(0, 2)).then(settle("")).expect(safe and dest == image(0))

  // Wrong rules: the named invariant must fail.
  run wrong_blind_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(die).then(lose(0, true))
    .then(callWith(0, "right", { ...RIGHT, blind: true })).expect(not(sound)).then(answer("ok"))
    .then(settle("")).expect(not(exact))
  run wrong_nameless_run = init.then(call(0, "right")).then(answer("ok")).then(answer("ok")).then(die).then(change(1))
    .then(callWith(0, "right", { ...RIGHT, nameless: true })).expect(not(sound)).then(answer("ok"))
    .then(settle("")).expect(not(exact))
  run wrong_stuck_run = init.then(call(0, "wrong")).then(answer("ok")).then(answer("ok")).then(answer("ok"))
    .then(settleWith("", { ...RIGHT, stuck: true })).expect(not(clean))
  run wrong_forgets_run = init.then(call(0, "right")).then(answer("ok")).then(die)
    .then(callWith(0, "right", { ...RIGHT, forgets: true })).expect(not(thrifty))
}
