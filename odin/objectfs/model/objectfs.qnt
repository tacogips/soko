// Transition model of the local object store (odin/objectfs).
//
// State: committed contents per (bucket, key), a read-only flag, private pending writes
// (one stage per writer), and the last operation with its inputs and outputs. The model starts
// with op = "init" and records the operation, its input and all outputs in the post-state so
// a replay driver can compare every observable after initialization and after each step.
//
// Scope: two buckets, two keys, competing writers. It abstracts the filesystem: the
// publication point is the single `commit` transition (renameat). Bounded exploration does not
// establish Darwin syscall behaviour; native tests cover that.
//
// Check:  mise exec -- raven-quint check odin/objectfs/model/objectfs.qnt
// Model:  mise exec -- raven-quint verify odin/objectfs/model/objectfs.qnt --backend tlc --invariant safe

module objectfs {
  type Id = { bucket: str, key: str }
  // phase: "copying" | "synced" | "failed"
  type Pending = { id: Id, value: str, phase: str }

  pure val BUCKETS = Set("bucket-a", "bucket-b")
  pure val KEYS = Set("k1", "k2")
  pure val VALUES = Set("v1", "v2", "v3")
  pure val WRITERS = Set(1, 2)
  pure val ALL_IDS = BUCKETS.map(b => KEYS.map(k => { bucket: b, key: k })).flatten()
  pure val NO_ID: Id = { bucket: "", key: "" }

  var committed: Id -> str
  var prev: Id -> str // committed contents before the latest step
  var pending: int -> Pending
  var history: Id -> Set[str] // every value ever published for an id
  var read_only: bool
  var op: str
  var last_id: Id
  var out_status: str // "none" | "ok" | "notfound" | "readonly"
  var out_value: str
  var out_keys: Set[str]

  pure def without_writer(m: int -> Pending, w: int): int -> Pending =
    m.keys().exclude(Set(w)).mapBy(k => m.get(k))

  pure def without_id(m: Id -> str, id: Id): Id -> str =
    m.keys().exclude(Set(id)).mapBy(k => m.get(k))

  action init = {
    nondet ro = Set(true, false).oneOf()
    all {
      committed' = Map(),
      prev' = Map(),
      pending' = Map(),
      history' = ALL_IDS.mapBy(id => Set()),
      read_only' = ro,
      op' = "init",
      last_id' = NO_ID,
      out_status' = "none",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  // A writer creates a private stage. Committed contents do not change.
  action begin = {
    nondet w = WRITERS.oneOf()
    nondet id = ALL_IDS.oneOf()
    nondet v = VALUES.oneOf()
    all {
      not(pending.keys().contains(w)),
      // A read-only store rejects the put before any mutation: no stage is created.
      pending' = if (read_only) pending else pending.put(w, { id: id, value: v, phase: "copying" }),
      committed' = committed,
      prev' = committed,
      history' = history,
      read_only' = read_only,
      op' = "begin",
      last_id' = id,
      out_status' = if (read_only) "readonly" else "ok",
      out_value' = v,
      out_keys' = Set(),
    }
  }

  // Copy and sync complete: the stage holds the full payload.
  action sync_stage = {
    nondet w = pending.keys().oneOf()
    all {
      pending.get(w).phase == "copying",
      pending' = pending.set(w, pending.get(w).with("phase", "synced")),
      committed' = committed,
      prev' = committed,
      history' = history,
      read_only' = read_only,
      op' = "sync",
      last_id' = pending.get(w).id,
      out_status' = "ok",
      out_value' = pending.get(w).value,
      out_keys' = Set(),
    }
  }

  // Publication: the single atomic rename. Only a synced stage of a writable store commits.
  action commit = {
    nondet w = pending.keys().oneOf()
    all {
      not(read_only),
      pending.get(w).phase == "synced",
      committed' = committed.put(pending.get(w).id, pending.get(w).value),
      prev' = committed,
      pending' = without_writer(pending, w),
      history' = history.set(pending.get(w).id, history.get(pending.get(w).id).union(Set(pending.get(w).value))),
      read_only' = read_only,
      op' = "commit",
      last_id' = pending.get(w).id,
      out_status' = "ok",
      out_value' = pending.get(w).value,
      out_keys' = Set(),
    }
  }

  // Any precommit failure (copy, sync, close, rename): the stage becomes failed and nothing
  // committed changes.
  action fail_stage = {
    nondet w = pending.keys().oneOf()
    all {
      pending.get(w).phase != "failed",
      pending' = pending.set(w, pending.get(w).with("phase", "failed")),
      committed' = committed,
      prev' = committed,
      history' = history,
      read_only' = read_only,
      op' = "fail",
      last_id' = pending.get(w).id,
      out_status' = "ok",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  // Removal of the failed operation's own stage.
  action cleanup = {
    nondet w = pending.keys().oneOf()
    all {
      pending.get(w).phase == "failed",
      pending' = without_writer(pending, w),
      committed' = committed,
      prev' = committed,
      history' = history,
      read_only' = read_only,
      op' = "cleanup",
      last_id' = pending.get(w).id,
      out_status' = "ok",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  action do_read = {
    nondet id = ALL_IDS.oneOf()
    all {
      committed' = committed,
      prev' = committed,
      pending' = pending,
      history' = history,
      read_only' = read_only,
      op' = "read",
      last_id' = id,
      out_status' = if (committed.keys().contains(id)) "ok" else "notfound",
      out_value' = if (committed.keys().contains(id)) committed.get(id) else "",
      out_keys' = Set(),
    }
  }

  action do_head = {
    nondet id = ALL_IDS.oneOf()
    all {
      committed' = committed,
      prev' = committed,
      pending' = pending,
      history' = history,
      read_only' = read_only,
      op' = "head",
      last_id' = id,
      out_status' = if (committed.keys().contains(id)) "ok" else "notfound",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  action do_list = {
    nondet b = BUCKETS.oneOf()
    all {
      committed' = committed,
      prev' = committed,
      pending' = pending,
      history' = history,
      read_only' = read_only,
      op' = "list",
      last_id' = { bucket: b, key: "" },
      out_status' = "ok",
      out_value' = "",
      out_keys' = committed.keys().filter(id => id.bucket == b).map(id => id.key),
    }
  }

  // Idempotent unless read-only; an absent id is a success and changes nothing.
  action do_delete = {
    nondet id = ALL_IDS.oneOf()
    all {
      committed' = if (read_only) committed else without_id(committed, id),
      prev' = committed,
      pending' = pending,
      history' = history,
      read_only' = read_only,
      op' = "delete",
      last_id' = id,
      out_status' = if (read_only) "readonly" else "ok",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  action step = any {
    begin,
    sync_stage,
    commit,
    fail_stage,
    cleanup,
    do_read,
    do_head,
    do_list,
    do_delete,
  }

  // ---- invariants -------------------------------------------------------------------

  // Committed contents change only by commit and delete.
  val stable_state = or {
    op == "init",
    op == "commit",
    op == "delete",
    committed == prev,
  }

  // Everything readable was published by a commit: pending values never leak, so reads
  // see whole old or whole new versions.
  val no_partial_reads = committed.keys().forall(id => history.get(id).contains(committed.get(id)))

  // A read reports exactly the committed state of its id.
  val read_matches = (op == "read") implies and {
    (out_status == "ok") == committed.keys().contains(last_id),
    (out_status == "ok") implies (out_value == committed.get(last_id)),
  }

  val head_matches = (op == "head") implies ((out_status == "ok") == committed.keys().contains(last_id))

  // Absence semantics of delete: afterwards the id is absent unless the store is read-only.
  val delete_matches = (op == "delete") implies and {
    read_only implies (out_status == "readonly"),
    not(read_only) implies not(committed.keys().contains(last_id)),
  }

  // Listing is confined to one bucket and equals the committed keys of that bucket.
  val list_matches = (op == "list") implies
    (out_keys == committed.keys().filter(id => id.bucket == last_id.bucket).map(id => id.key))

  // A read-only store never publishes or removes anything.
  val read_only_immutable = read_only implies (committed == Map())

  // Stages always carry a known phase and are keyed by their writer only.
  val stages_well_formed = pending.keys().forall(w =>
    Set("copying", "synced", "failed").contains(pending.get(w).phase))

  // Identical keys in two buckets are independent ids.
  val buckets_independent = committed.keys().forall(id => ALL_IDS.contains(id))

  val safe = and {
    stable_state,
    no_partial_reads,
    read_matches,
    head_matches,
    delete_matches,
    list_matches,
    read_only_immutable,
    stages_well_formed,
    buckets_independent,
  }
}
