// Transition model of the local object store (odin/objectfs).
//
// State: committed contents per (bucket, key), a read-only flag, private stages (one per writer),
// exported destinations, and the last operation with its inputs and outputs. The model starts
// with op = "init" and records the operation, all of its inputs and all of its outputs in the
// post-state, so replay/ can drive the Odin package from the inputs alone and compare every
// observable after initialization and after each step.
//
// Every transition corresponds to one public call (or an internal step with no observable
// effect), which is what the replay driver executes:
//
//   begin / sync     stage progress, no observable change (begin on a read-only store is the
//                    rejected put: Read_Only)
//   commit           object_put_bytes succeeds: the stage is published by one rename
//   fail_clean       a put fails before publication and its stage is removed (Io)
//   fail_remnant     a put fails and the stage cannot be removed: Cleanup_Failed with the
//                    primary error "io" reported per call; the hidden remnant stays
//   do_read/head/list/delete/export   object_get / object_head / object_list / object_delete /
//                    object_export
//   reopen           close and reopen the store with a new read-only flag; contents and
//                    remnants persist
//
// Both buckets use the same key: identical keys in two buckets are independent ids, and the
// small domain keeps exhaustive TLC exploration tractable (see tests.md for the numbers).
// Auxiliary state is limited to `others` and `prior`, which are functions of the committed map
// and the last id in every reachable state, so they do not multiply the state space.
//
// Bounded exploration does not establish Darwin syscall behaviour; native tests cover that.
//
// Check:  mise exec -- raven-quint check odin/objectfs/model/objectfs.qnt
// Model:  mise exec -- raven-quint verify odin/objectfs/model/objectfs.qnt --backend tlc --invariant safe

module objectfs {
  type Id = { bucket: str, key: str }
  // phase: "copying" | "synced" | "remnant"; bytes: "partial" until the copy completes.
  type Pending = { id: Id, value: str, phase: str, bytes: str }

  pure val BUCKETS = Set("bucket-a", "bucket-b")
  pure val KEYS = Set("k1")
  pure val VALUES = Set("v1", "v2")
  pure val SEEDED = Set("v0", "v1", "v2")
  pure val DESTS = Set("d1", "d2")
  pure val WRITERS = Set(1, 2)
  pure val ALL_IDS = BUCKETS.map(b => KEYS.map(k => { bucket: b, key: k })).flatten()
  pure val NO_ID: Id = { bucket: "", key: "" }

  var committed: Id -> str
  var pending: int -> Pending
  var exports: str -> str // destination -> exported bytes
  var others: Id -> str // committed contents of every id except last_id, before the step
  var prior: Set[str] // committed contents of last_id before the step (empty when absent)
  var read_only: bool
  var op: str
  var last_id: Id
  var in_writer: int
  var in_value: str
  var in_dest: str
  var out_status: str // "none" | "ok" | "notfound" | "readonly" | "io" | "cleanup_failed"
  var out_value: str
  var out_keys: Set[str]

  pure def without_writer(m: int -> Pending, w: int): int -> Pending =
    m.keys().exclude(Set(w)).mapBy(k => m.get(k))

  pure def without_id(m: Id -> str, id: Id): Id -> str =
    m.keys().exclude(Set(id)).mapBy(k => m.get(k))

  pure def prior_of(m: Id -> str, id: Id): Set[str] =
    if (m.keys().contains(id)) Set(m.get(id)) else Set()

  action init = {
    nondet ro = Set(true, false).oneOf()
    nondet present = ALL_IDS.powerset().oneOf()
    all {
      committed' = present.mapBy(id => "v0"),
      pending' = Map(),
      exports' = Map(),
      others' = present.mapBy(id => "v0"),
      prior' = Set(),
      read_only' = ro,
      op' = "init",
      last_id' = NO_ID,
      in_writer' = 0,
      in_value' = "",
      in_dest' = "",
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
      pending' = if (read_only) pending else pending.put(w, { id: id, value: v, phase: "copying", bytes: "partial" }),
      committed' = committed,
      exports' = exports,
      others' = without_id(committed, id),
      prior' = prior_of(committed, id),
      read_only' = read_only,
      op' = "begin",
      last_id' = id,
      in_writer' = w,
      in_value' = v,
      in_dest' = "",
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
      pending' = pending.set(w, pending.get(w).with("phase", "synced").with("bytes", pending.get(w).value)),
      committed' = committed,
      exports' = exports,
      others' = without_id(committed, pending.get(w).id),
      prior' = prior_of(committed, pending.get(w).id),
      read_only' = read_only,
      op' = "sync",
      last_id' = pending.get(w).id,
      in_writer' = w,
      in_value' = pending.get(w).value,
      in_dest' = "",
      out_status' = "ok",
      out_value' = pending.get(w).value,
      out_keys' = Set(),
    }
  }

  // Publication: the single atomic rename. Only a synced stage of a writable store commits,
  // and what is published is the stage's completed bytes.
  action commit = {
    nondet w = pending.keys().oneOf()
    all {
      not(read_only),
      pending.get(w).phase == "synced",
      committed' = committed.put(pending.get(w).id, pending.get(w).bytes),
      pending' = without_writer(pending, w),
      exports' = exports,
      others' = without_id(committed, pending.get(w).id),
      prior' = prior_of(committed, pending.get(w).id),
      read_only' = read_only,
      op' = "commit",
      last_id' = pending.get(w).id,
      in_writer' = w,
      in_value' = pending.get(w).value,
      in_dest' = "",
      out_status' = "ok",
      out_value' = pending.get(w).bytes,
      out_keys' = Set(),
    }
  }

  // A precommit failure (copy, sync, close, rename) whose stage is removed: nothing committed
  // changes and the call reports the cause itself.
  action fail_clean = {
    nondet w = pending.keys().oneOf()
    all {
      pending.get(w).phase != "remnant",
      pending' = without_writer(pending, w),
      committed' = committed,
      exports' = exports,
      others' = without_id(committed, pending.get(w).id),
      prior' = prior_of(committed, pending.get(w).id),
      read_only' = read_only,
      op' = "fail_clean",
      last_id' = pending.get(w).id,
      in_writer' = w,
      in_value' = pending.get(w).value,
      in_dest' = "",
      out_status' = "io",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  // A precommit failure whose own stage cannot be removed: the call reports Cleanup_Failed and
  // the primary error ("io") through its own result. The remnant stays hidden and inert.
  action fail_remnant = {
    nondet w = pending.keys().oneOf()
    all {
      pending.get(w).phase != "remnant",
      pending' = pending.set(w, pending.get(w).with("phase", "remnant")),
      committed' = committed,
      exports' = exports,
      others' = without_id(committed, pending.get(w).id),
      prior' = prior_of(committed, pending.get(w).id),
      read_only' = read_only,
      op' = "fail_remnant",
      last_id' = pending.get(w).id,
      in_writer' = w,
      in_value' = pending.get(w).value,
      in_dest' = "",
      out_status' = "cleanup_failed",
      out_value' = "io",
      out_keys' = Set(),
    }
  }

  action do_read = {
    nondet id = ALL_IDS.oneOf()
    all {
      committed' = committed,
      pending' = pending,
      exports' = exports,
      others' = without_id(committed, id),
      prior' = prior_of(committed, id),
      read_only' = read_only,
      op' = "read",
      last_id' = id,
      in_writer' = 0,
      in_value' = "",
      in_dest' = "",
      out_status' = if (committed.keys().contains(id)) "ok" else "notfound",
      out_value' = if (committed.keys().contains(id)) committed.get(id) else "",
      out_keys' = Set(),
    }
  }

  action do_head = {
    nondet id = ALL_IDS.oneOf()
    all {
      committed' = committed,
      pending' = pending,
      exports' = exports,
      others' = without_id(committed, id),
      prior' = prior_of(committed, id),
      read_only' = read_only,
      op' = "head",
      last_id' = id,
      in_writer' = 0,
      in_value' = "",
      in_dest' = "",
      out_status' = if (committed.keys().contains(id)) "ok" else "notfound",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  action do_list = {
    nondet b = BUCKETS.oneOf()
    all {
      committed' = committed,
      pending' = pending,
      exports' = exports,
      others' = committed,
      prior' = Set(),
      read_only' = read_only,
      op' = "list",
      last_id' = { bucket: b, key: "" },
      in_writer' = 0,
      in_value' = "",
      in_dest' = "",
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
      pending' = pending,
      exports' = exports,
      others' = without_id(committed, id),
      prior' = prior_of(committed, id),
      read_only' = read_only,
      op' = "delete",
      last_id' = id,
      in_writer' = 0,
      in_value' = "",
      in_dest' = "",
      out_status' = if (read_only) "readonly" else "ok",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  // Copies the stored bytes to a destination location (replacing an existing one). The store
  // is untouched, so it works on read-only stores as well.
  action do_export = {
    nondet id = ALL_IDS.oneOf()
    nondet d = DESTS.oneOf()
    all {
      committed' = committed,
      pending' = pending,
      exports' = if (committed.keys().contains(id)) exports.put(d, committed.get(id)) else exports,
      others' = without_id(committed, id),
      prior' = prior_of(committed, id),
      read_only' = read_only,
      op' = "export",
      last_id' = id,
      in_writer' = 0,
      in_value' = "",
      in_dest' = d,
      out_status' = if (committed.keys().contains(id)) "ok" else "notfound",
      out_value' = if (committed.keys().contains(id)) committed.get(id) else "",
      out_keys' = Set(),
    }
  }

  // Closes and reopens the store with a (possibly different) read-only flag. Published
  // objects and hidden remnants persist, so read-only traces see populated stores.
  // Only inert remnants may be in flight: an active stage belongs to a call on the old handle.
  action reopen = {
    nondet ro = Set(true, false).oneOf()
    all {
      pending.keys().forall(w => pending.get(w).phase == "remnant"),
      committed' = committed,
      pending' = pending,
      exports' = exports,
      others' = committed,
      prior' = Set(),
      read_only' = ro,
      op' = "reopen",
      last_id' = NO_ID,
      in_writer' = 0,
      in_value' = "",
      in_dest' = "",
      out_status' = "ok",
      out_value' = "",
      out_keys' = Set(),
    }
  }

  action step = any {
    begin,
    sync_stage,
    commit,
    fail_clean,
    fail_remnant,
    do_read,
    do_head,
    do_list,
    do_delete,
    do_export,
    reopen,
  }

  // ---- invariants -------------------------------------------------------------------

  // Committed contents of the last id change only by commit and delete.
  val stable_state = or {
    op == "init",
    op == "commit",
    op == "delete",
    prior == prior_of(committed, last_id),
  }

  // Non-interference: no step changes any id other than the one it names, so identical keys in
  // another bucket and every other key are untouched.
  val others_untouched = without_id(committed, last_id) == others

  // Everything readable or exported was published by a completed stage: "partial" bytes never
  // leak, so reads see whole old or whole new versions.
  val no_partial_reads = and {
    committed.keys().forall(id => SEEDED.contains(committed.get(id))),
    exports.keys().forall(d => SEEDED.contains(exports.get(d))),
  }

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

  // Listing is confined to one bucket, equals the committed keys of that bucket, and never
  // shows a stage or remnant.
  val list_matches = (op == "list") implies
    (out_keys == committed.keys().filter(id => id.bucket == last_id.bucket).map(id => id.key))

  // An export writes exactly the committed bytes of its id to its destination.
  val export_matches = (op == "export") implies and {
    (out_status == "ok") == committed.keys().contains(last_id),
    (out_status == "ok") implies and {
      out_value == committed.get(last_id),
      exports.get(in_dest) == committed.get(last_id),
    },
  }

  // A read-only store never publishes, and rejects puts and deletes.
  val read_only_rejects = and {
    (op == "commit") implies not(read_only),
    ((op == "begin" or op == "delete") and read_only) implies (out_status == "readonly"),
  }

  // Stages always carry a known phase and name an existing id.
  val stages_well_formed = pending.keys().forall(w => and {
    Set("copying", "synced", "remnant").contains(pending.get(w).phase),
    ALL_IDS.contains(pending.get(w).id),
  })

  // Failure reports: removal failure is distinct and carries its own primary error.
  val failures_reported = and {
    (op == "fail_clean") implies (out_status == "io"),
    (op == "fail_remnant") implies and { out_status == "cleanup_failed", out_value == "io" },
  }

  val safe = and {
    stable_state,
    others_untouched,
    no_partial_reads,
    read_matches,
    head_matches,
    delete_matches,
    list_matches,
    export_matches,
    read_only_rejects,
    stages_well_formed,
    failures_reported,
  }
}
