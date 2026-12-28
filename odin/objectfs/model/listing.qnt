// Paged listing of one bucket while other programs change it.
//
// Keys are 1 < 2 < 3; the runner maps them to "a-b", "a/b" and "a0", so byte order differs from
// the order of a directory walk. Key 2 lies in the directory "a", which can lose its permissions.
// A step is one public call or one outside change. An outside change can also hit a page in the
// middle: after the walk collected the names and before the metadata is read (`mid`).
module listing {
  pure val KEYS = Set(1, 2, 3)
  type Change = { what: str, key: int }
  type Page = { err: str, entries: Set[int], omitted: int, truncated: bool, token: int }
  type Last = { act: str, change: Change, from: int, page: Page }

  pure val NO_CHANGE: Change = { what: "none", key: 0 }
  pure val NO_PAGE: Page = { err: "none", entries: Set(), omitted: 0, truncated: false, token: 0 }

  // The world: value 0 is absent. `denied` files exist and cannot be opened.
  type World = { value: int -> int, denied: Set[int], blocked: bool }
  var world: World
  var before: World
  // The caller.
  var strict: bool
  var limit: int
  var phase: str // "idle" | "listing" | "done" | "failed"
  var cursor: int
  var got: Set[int]
  var omitted: int
  var repeated: bool // a key was returned twice, or not after an earlier one
  // Keys that existed at every moment since the listing began.
  var steady: Set[int]
  var last: Last

  pure def present(w: World): Set[int] = KEYS.filter(k => w.value.get(k) != 0)
  pure def unreadable(w: World, k: int): bool = w.denied.contains(k) or (k == 2 and w.blocked)
  pure def top(s: Set[int]): int = s.fold(0, (a, b) => if (a > b) a else b)

  pure def possible(w: World, c: Change): bool = or {
    c == NO_CHANGE,
    c.what == "put" and not(c.key == 2 and w.blocked),
    c.what == "remove" and w.value.get(c.key) != 0 and not(c.key == 2 and w.blocked),
    c.what == "deny" and w.value.get(c.key) != 0 and not(w.denied.contains(c.key)) and not(c.key == 2 and w.blocked),
    c.what == "allow" and w.denied.contains(c.key) and not(c.key == 2 and w.blocked),
    c.what == "block" and not(w.blocked),
    c.what == "unblock" and w.blocked,
  }

  pure def apply(w: World, c: Change): World =
    if (c.what == "put") w.with("value", w.value.set(c.key, 3 - max1(w.value.get(c.key)))).with("denied", w.denied.exclude(Set(c.key)))
    else if (c.what == "remove") w.with("value", w.value.set(c.key, 0)).with("denied", w.denied.exclude(Set(c.key)))
    else if (c.what == "deny") w.with("denied", w.denied.union(Set(c.key)))
    else if (c.what == "allow") w.with("denied", w.denied.exclude(Set(c.key)))
    else if (c.what == "block") w.with("blocked", true)
    else if (c.what == "unblock") w.with("blocked", false)
    else w
  // A put alternates between the contents 1 and 2.
  pure def max1(n: int): int = if (n < 1) 1 else n

  pure val CHANGES: Set[Change] =
    tuples(Set("put", "remove", "deny", "allow"), KEYS).map(((w, k)) => { what: w, key: k })
      .union(Set({ what: "block", key: 0 }, { what: "unblock", key: 0 }))

  // One object_list call that walks `w0` and reads metadata in `w1`.
  // count: whether unreadable entries are counted. skip: whether a blocked directory is
  // passed over. returned_token: whether the token is the last returned key. The right
  // answer is true, false, false; the others are the mistakes below.
  pure def page_of(w0: World, w1: World, c: int, n: int, st: bool, count: bool, skip: bool, returned_token: bool): Page = {
    val names = present(w0).filter(k => k > c and not(skip and w0.blocked and k == 2))
    val chosen = names.filter(k => names.filter(j => j <= k).size() <= n)
    val more = names.size() > n
    val there = chosen.intersect(present(w1))
    val lost = there.filter(k => unreadable(w1, k))
    val ok = there.exclude(lost)
    if (w0.blocked and not(skip)) NO_PAGE.with("err", "denied")
    else if (st and lost.size() > 0) NO_PAGE.with("err", "denied")
    else {
      err: "ok", entries: ok, omitted: if (count) lost.size() else 0, truncated: more,
      token: if (not(more)) 0 else if (returned_token) top(ok) else top(chosen)
    }
  }

  action init = {
    nondet v = KEYS.setOfMaps(Set(0, 1)).oneOf()
    nondet d = KEYS.powerset().oneOf()
    nondet s = Set(false, true).oneOf()
    nondet n = Set(1, 2).oneOf()
    all {
      d.forall(k => v.get(k) != 0),
      d.size() <= 1, // so that most random listings do not fail at once; `deny` adds more
      begin_with({ value: v, denied: d, blocked: false }, s, n),
    }
  }

  action begin_with(w: World, s: bool, n: int): bool = all {
    world' = w, before' = w, strict' = s, limit' = n, phase' = "idle", cursor' = 0, got' = Set(),
    omitted' = 0, repeated' = false, steady' = Set(),
    last' = { act: "init", change: NO_CHANGE, from: 0, page: NO_PAGE },
  }

  action outside_as(c: Change): bool = all {
    // Before the start `init` covers the other worlds; after the end nothing is claimed.
    phase == "listing" or (phase == "idle" and c.what == "block"),
    possible(world, c),
    c != NO_CHANGE,
    world' = apply(world, c),
    before' = world,
    strict' = strict, limit' = limit, phase' = phase, cursor' = cursor, got' = got,
    omitted' = omitted, repeated' = repeated,
    steady' = steady.intersect(present(apply(world, c))),
    last' = { act: "outside", change: c, from: cursor, page: NO_PAGE },
  }
  action outside = { nondet c = CHANGES.oneOf() outside_as(c) }

  action page_as(c: Change, count: bool, skip: bool, returned_token: bool): bool = {
    val w1 = apply(world, c)
    val p = page_of(world, w1, cursor, limit, strict, count, skip, returned_token)
    val held = (if (phase == "idle") present(world) else steady).intersect(present(w1))
    all {
      Set("idle", "listing").contains(phase),
      possible(world, c),
      // The hook between walk and metadata is not reached when the walk itself fails.
      (world.blocked and not(skip)) implies c == NO_CHANGE,
      world' = w1,
      before' = world,
      strict' = strict, limit' = limit,
      phase' = if (p.err != "ok") "failed" else if (p.truncated) "listing" else "done",
      cursor' = if (p.err == "ok" and p.truncated) p.token else cursor,
      got' = got.union(p.entries),
      omitted' = omitted + p.omitted,
      repeated' = or { repeated, p.entries.exists(k => k <= top(got)) },
      steady' = held,
      last' = { act: "page", change: c, from: cursor, page: p },
    }
  }
  action page = { nondet c = CHANGES.union(Set(NO_CHANGE)).oneOf() page_as(c, true, false, false) }

  // object_list_ids: all pages of at most 1000 keys in one call, without a change in between.
  action drain = all {
    phase == "idle",
    world' = world, before' = world, strict' = strict, limit' = limit,
    phase' = if (drained.err != "ok") "failed" else "done",
    cursor' = 0, got' = drained.entries, omitted' = drained.omitted, repeated' = false,
    steady' = present(world),
    last' = { act: "drain", change: NO_CHANGE, from: 0, page: drained },
  }
  val drained = page_of(world, world, 0, 1000, strict, true, false, false)

  action step = any { outside, page, drain }

  // L1: at the end every key that was there all the time was returned, or is covered by an omission.
  val complete = (phase == "done") implies (steady.exclude(got).size() <= omitted)
  val strict_complete = (phase == "done" and strict) implies and { steady.subseteq(got), omitted == 0 }
  // An omission is a real one: without unreadable keys nothing is reported.
  val honest = and {
    last.page.err == "denied" implies or { before.blocked, strict and KEYS.exists(k => world.value.get(k) != 0 and unreadable(world, k)) },
    last.page.omitted <= KEYS.filter(k => world.value.get(k) != 0 and unreadable(world, k)).size(),
  }
  val once = not(repeated)
  // L2
  val forward = and {
    last.page.truncated implies (last.page.token > last.from and cursor == last.page.token),
    last.act == "page" implies last.page.entries.forall(k => k > last.from),
  }
  // L3: only the key named by the change differs, and listing by itself changes nothing.
  val others_untouched = KEYS.forall(k => (world.value.get(k) != before.value.get(k)) implies (k == last.change.key))

  val safe = and { complete, strict_complete, honest, once, forward, others_untouched }

  // ---- named runs ----
  pure def files(a: int, b: int, c: int): int -> int = Map(1 -> a, 2 -> b, 3 -> c)
  pure def open_world(v: int -> int, d: Set[int]): World = { value: v, denied: d, blocked: false }
  pure def change(w: str, k: int): Change = { what: w, key: k }

  // The first page loses its only entry and still moves on.
  run vanished_page_run = begin_with(open_world(files(1, 1, 1), Set()), true, 1)
    .then(page_as(change("remove", 1), true, false, false))
    .expect(and { last.page.entries == Set(), cursor == 1, safe })
    .then(page_as(NO_CHANGE, true, false, false))
    .then(page_as(NO_CHANGE, true, false, false))
    .expect(and { phase == "done", got == Set(2, 3), omitted == 0, safe })

  run omitted_run = begin_with(open_world(files(1, 1, 1), Set(2)), false, 2)
    .then(page_as(NO_CHANGE, true, false, false))
    .expect(and { last.page.entries == Set(1), last.page.omitted == 1, cursor == 2, safe })
    .then(outside_as(change("put", 3)))
    .then(page_as(change("deny", 3), true, false, false))
    .expect(and { phase == "done", got == Set(1), omitted == 2, safe })

  run strict_run = begin_with(open_world(files(1, 1, 0), Set(2)), true, 2)
    .then(page_as(NO_CHANGE, true, false, false))
    .expect(and { phase == "failed", last.page.err == "denied", safe })

  run blocked_run = begin_with(open_world(files(1, 1, 1), Set()), false, 1)
    .then(page_as(NO_CHANGE, true, false, false))
    .then(outside_as(change("block", 0)))
    .then(page_as(NO_CHANGE, true, false, false))
    .expect(and { phase == "failed", got == Set(1), safe })

  run drain_run = begin_with(open_world(files(1, 1, 1), Set(3)), false, 1)
    .then(drain)
    .expect(and { got == Set(1, 2), omitted == 1, safe })

  // ---- mistakes: each breaks the named property ----
  run wrong_uncounted_run = begin_with(open_world(files(1, 1, 0), Set(2)), false, 2)
    .then(page_as(NO_CHANGE, false, false, false)).expect(not(complete))
  run wrong_skipped_directory_run = begin_with({ value: files(1, 1, 1), denied: Set(), blocked: true }, true, 2)
    .then(page_as(NO_CHANGE, true, true, false)).expect(and { not(complete), not(strict_complete) })
  run wrong_token_run = begin_with(open_world(files(1, 1, 1), Set()), false, 1)
    .then(page_as(change("remove", 1), true, false, true)).expect(not(forward))
}
