// One replacement or removal of a file, with a crash that drops what was not
// synced. `advance` in odin/publish/machine.odin chooses `op`; the model
// states the same order on its own and adds the disk.
module publish {
  // links.get(0) is the parent's entry, links.get(1) the entry of the
  // directory above it: "durable", "mine" (made by this call) or "foreign"
  // (made by another writer that has not synced it).
  type Cfg = { durable: bool, kind: str, old: bool, links: int -> str }
  type Last = { act: str, res: str, dataLives: bool, nameLives: bool, linksLive: bool }

  pure val LEVELS = 2

  var cfg: Cfg
  var op: str
  var outcome: str
  var level: int
  var links: int -> str
  var dataDisk: bool      // the new bytes are on the disk
  var name: str           // what a reader sees: "absent" | "old" | "new"
  var nameDisk: str       // the entry on the disk
  var stage: str          // "owned" | "renamed" | "removed" | "remnant" | "none"
  var cleanupFailed: bool
  var after: str          // "" before the crash, then what a reader finds
  var last: Last

  pure def plain(a: str, r: str): Last =
    { act: a, res: r, dataLives: false, nameLives: false, linksLive: false }

  pure def target(c: Cfg): str = if (c.kind == "replace") "new" else "absent"

  action start(c: Cfg): bool = all {
    cfg' = c,
    op' = if (c.kind == "replace") "Sync_Data" else "Unlink",
    outcome' = "Running",
    level' = 0,
    links' = c.links,
    dataDisk' = false,
    name' = if (c.old) "old" else "absent",
    nameDisk' = if (c.old) "old" else "absent",
    stage' = if (c.kind == "replace") "owned" else "none",
    cleanupFailed' = false,
    after' = "",
    last' = plain("init", ""),
  }

  action init = {
    nondet d = Set(true, false).oneOf()
    nondet k = Set("replace", "remove").oneOf()
    nondet o = Set(true, false).oneOf()
    nondet l0 = Set("durable", "mine", "foreign").oneOf()
    nondet l1 = Set("durable", "mine", "foreign").oneOf()
    all {
      // A directory made by this call is empty, and so is everything below one.
      (l1 == "mine") implies (l0 == "mine"),
      (l0 == "mine") implies (not(o) and k == "replace"),
      start({ durable: d, kind: k, old: o, links: Map(0 -> l0, 1 -> l1) }),
    }
  }

  // ---- the order ------------------------------------------------------------

  pure def nextOp(o: str, r: str, d: bool): str =
    if (r == "Failed") "Stop"
    else if (o == "Sync_Data") "Close"
    else if (o == "Close") (if (d) "Sync_Ancestor" else "Rename")
    else if (o == "Sync_Ancestor") (if (r == "Last") "Rename" else "Sync_Ancestor")
    else if (o == "Rename" or o == "Unlink") (if (d) "Sync_Parent" else "Stop")
    else "Stop"

  pure def nextOutcome(o: str, r: str, d: bool): str =
    if (o == "Sync_Parent") (if (r == "Failed") "Published" else "Durable")
    else if (r == "Failed") "Unchanged"
    else if ((o == "Rename" or o == "Unlink") and not(d)) "Published"
    else "Running"

  // ---- the effect of one operation, whatever the order ------------------------

  action effect(o: str, r: str): bool = {
    val ok = r == "Ok"
    all {
      after == "",
      outcome == "Running",
      op' = nextOp(o, r, cfg.durable),
      outcome' = nextOutcome(o, r, cfg.durable),
      level' = if (o == "Sync_Ancestor" and ok) level + 1 else level,
      links' = if (o == "Sync_Ancestor" and ok) links.set(level, "durable") else links,
      // A plain fsync leaves the bytes in the drive's cache: no claim.
      dataDisk' = (dataDisk or (o == "Sync_Data" and ok and cfg.durable)),
      name' = if ((o == "Rename" or o == "Unlink") and ok) target(cfg) else name,
      nameDisk' = if (o == "Sync_Parent" and ok) name else nameDisk,
      stage' = if (o == "Rename" and ok) "renamed" else stage,
      cleanupFailed' = cleanupFailed,
      after' = after,
      cfg' = cfg,
      last' = plain(o, r),
    }
  }

  action perform = {
    nondet r = Set("Ok", "Last", "Failed").oneOf()
    all {
      (r == "Last") implies (op == "Sync_Ancestor" and level == LEVELS),
      (op == "Sync_Ancestor" and level == LEVELS) implies (r == "Last"),
      effect(op, r),
    }
  }

  action cleanup = {
    nondet r = Set("Ok", "Failed").oneOf()
    all {
      after == "",
      outcome == "Unchanged",
      stage == "owned",
      stage' = if (r == "Ok") "removed" else "remnant",
      cleanupFailed' = (r == "Failed"),
      cfg' = cfg, op' = op, outcome' = outcome, level' = level, links' = links,
      dataDisk' = dataDisk, name' = name, nameDisk' = nameDisk, after' = after,
      last' = plain("Cleanup", r),
    }
  }

  // Everything that was not synced may survive or not.
  action crashWith(dataLives: bool, nameLives: bool, linksLive: bool): bool = all {
    after == "",
    after' =
      if (links.keys().exists(i => links.get(i) != "durable") and not(linksLive)) "absent"
      else {
        val entry = if (nameLives) name else nameDisk
        if (entry == "new" and not(dataDisk) and not(dataLives)) "torn" else entry
      },
    cfg' = cfg, op' = op, outcome' = outcome, level' = level, links' = links,
    dataDisk' = dataDisk, name' = name, nameDisk' = nameDisk, stage' = stage,
    cleanupFailed' = cleanupFailed,
    last' = { act: "Crash", res: "", dataLives: dataLives, nameLives: nameLives, linksLive: linksLive },
  }

  action crash = {
    nondet a = Set(true, false).oneOf()
    nondet b = Set(true, false).oneOf()
    nondet c = Set(true, false).oneOf()
    crashWith(a, b, c)
  }

  // Quint wants an enabled step in every state.
  action rest = all {
    after != "",
    cfg' = cfg, op' = op, outcome' = outcome, level' = level, links' = links,
    dataDisk' = dataDisk, name' = name, nameDisk' = nameDisk, stage' = stage,
    cleanupFailed' = cleanupFailed, after' = after, last' = plain("Rest", ""),
  }

  // The next operation succeeds. Listed often so that simulation and the
  // replayed traces reach the later operations; it adds no behaviour.
  action proceed = effect(op, if (op == "Sync_Ancestor" and level == LEVELS) "Last" else "Ok")

  action step = any { proceed, proceed, proceed, proceed, proceed, proceed, perform, cleanup, crash, rest }

  // ---- invariants -------------------------------------------------------------

  // I1: a reported durable success survives every crash.
  val durable_survives = (outcome == "Durable") implies and {
    cfg.durable,
    (after != "") implies (after == target(cfg)),
  }

  // I2: with the setting on a crash never leaves torn bytes, and an old file
  // whose directories were on the disk is replaced or kept, never lost.
  val whole = (cfg.durable and after != "") implies and {
    after != "torn",
    (cfg.old and cfg.links.keys().forall(i => cfg.links.get(i) == "durable"))
      implies (after == "old" or after == target(cfg)),
  }

  // I3: an ended call owns no stage, or says that it could not remove it.
  val no_lost_stage = and {
    (outcome == "Published" or outcome == "Durable") implies (stage == "renamed" or stage == "none"),
    (stage == "remnant") == cleanupFailed,
    cleanupFailed implies (outcome == "Unchanged"),
  }

  // I4: what is reported about the name is what a reader sees.
  val honest = and {
    (outcome == "Unchanged") implies (name == if (cfg.old) "old" else "absent"),
    (outcome == "Published" or outcome == "Durable") implies (name == target(cfg)),
  }

  val safe = and { durable_survives, whole, no_lost_stage, honest }

  // ---- runs: the right order, and what each missing step costs -------------------

  pure val ON: Cfg = { durable: true, kind: "replace", old: true, links: Map(0 -> "durable", 1 -> "durable") }
  pure val FOREIGN: Cfg = { durable: true, kind: "replace", old: false, links: Map(0 -> "foreign", 1 -> "durable") }

  action reach(o: str, r: str): bool = all { op == o, effect(o, r) }

  run durable_run = start(FOREIGN)
    .then(reach("Sync_Data", "Ok")).then(reach("Close", "Ok"))
    .then(reach("Sync_Ancestor", "Ok")).then(reach("Sync_Ancestor", "Ok")).then(reach("Sync_Ancestor", "Last"))
    .then(reach("Rename", "Ok")).then(reach("Sync_Parent", "Ok"))
    .then(crashWith(false, false, false))
    .expect(safe and after == "new")

  run parent_sync_failed_run = start(ON)
    .then(reach("Sync_Data", "Ok")).then(reach("Close", "Ok"))
    .then(reach("Sync_Ancestor", "Ok")).then(reach("Sync_Ancestor", "Ok")).then(reach("Sync_Ancestor", "Last"))
    .then(reach("Rename", "Ok")).then(reach("Sync_Parent", "Failed"))
    .expect(safe and outcome == "Published" and name == "new")

  run remove_run = start({ durable: true, kind: "remove", old: true, links: Map(0 -> "durable", 1 -> "durable") })
    .then(reach("Unlink", "Ok")).then(reach("Sync_Parent", "Ok"))
    .then(crashWith(false, false, false))
    .expect(safe and after == "absent")

  run plain_may_tear_run = start(ON.with("durable", false))
    .then(reach("Sync_Data", "Ok")).then(reach("Close", "Ok")).then(reach("Rename", "Ok"))
    .then(crashWith(false, true, false))
    .expect(safe and after == "torn")

  // Wrong orders: `safe` must fail. These show that it can.
  run no_data_sync_run = start(ON)
    .then(effect("Rename", "Ok")).then(crashWith(false, true, false))
    .expect(not(whole))

  run no_ancestor_sync_run = start(FOREIGN)
    .then(effect("Sync_Data", "Ok")).then(effect("Rename", "Ok")).then(effect("Sync_Parent", "Ok"))
    .then(crashWith(false, false, false))
    .expect(not(durable_survives))

  run early_success_run = start(ON)
    .then(effect("Sync_Data", "Ok")).then(effect("Sync_Parent", "Ok"))
    .expect(not(honest) and not(no_lost_stage))

  run hidden_failure_run = start(ON)
    .then(effect("Rename", "Ok")).then(effect("Close", "Failed"))
    .expect(not(honest))
}
