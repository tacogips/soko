package quint_odin

import "core:mem"
import "core:testing"

// A tiny hand-decoded model exercising Driver without generated code.

@(private = "file")
Toy_State :: struct { v: i64, owned: []int } // owned: heap memory the driver must clean up
@(private = "file")
Toy_Expected :: struct { v: i64, tags: []string }
@(private = "file")
Toy_Action :: struct { op: string, n: i64 }

@(private = "file")
toy_decode_action :: proc(row: Record, a: mem.Allocator) -> (r: Toy_Action, err: Decode_Error) {
    r.op = expect_string(require_field(row, "op") or_return) or_return
    r.n = expect_int(require_field(row, "n") or_return, i64) or_return
    return
}

@(private = "file")
toy_decode_expected :: proc(row: Record, a: mem.Allocator) -> (r: Toy_Expected, err: Decode_Error) {
    r.v = expect_int(require_field(row, "v") or_return, i64) or_return
    set := expect_set(require_field(row, "tags") or_return) or_return
    r.tags = alloc_slice(string, len(set), a) or_return
    for e, i in set { r.tags[i] = expect_string(e) or_return }
    return
}

@(private = "file")
toy_init :: proc(s: ^Toy_State, a: Toy_Action) -> bool {
    if a.op != "init" { return false }
    s.v = 0
    s.owned = make([]int, 4)
    return true
}

@(private = "file")
toy_step :: proc(s: ^Toy_State, a: Toy_Action) -> bool {
    switch a.op {
    case "add": s.v += a.n; return a.n >= 0
    case "buggy_add": s.v += a.n + 1; return true
    }
    return false
}

@(private = "file")
toy_compare :: proc(s: ^Toy_State, e: Toy_Expected, diffs: ^[dynamic]Field_Diff) -> bool {
    ok := check_field(diffs, "v", e.v, s.v)
    actual_tags := []string{"x", "y"}
    ok = check_set(diffs, "tags", e.tags, actual_tags) && ok
    return ok
}

@(private = "file")
toy_cleanup :: proc(s: ^Toy_State) { delete(s.owned) }

@(private = "file")
toy_driver :: proc() -> Driver(Toy_State, Toy_Expected, Toy_Action) {
    return {
        name = "toy",
        decode_action = toy_decode_action,
        decode_expected = toy_decode_expected,
        apply_init = toy_init,
        apply_step = toy_step,
        compare = toy_compare,
        action_name = proc(a: Toy_Action) -> string { return a.op },
        cleanup = toy_cleanup,
    }
}

// Runs src through the driver under a tracking allocator, returns the failure.
@(private = "file")
run_toy :: proc(t: ^testing.T, src: string) -> (ok: bool, f: Failure, track: ^mem.Tracking_Allocator) {
    track = new(mem.Tracking_Allocator)
    mem.tracking_allocator_init(track, context.allocator)
    context.allocator = mem.tracking_allocator(track)
    tr: Trace
    err := parse_trace(&tr, transmute([]byte)src, context.allocator)
    testing.expectf(t, err == nil, "trace should parse: %s", error_string(err))
    if err != nil { return false, {}, track }
    ok = replay_trace(toy_driver(), &tr, "inline.json", &f)
    destroy_trace(&tr)
    return
}

@(private = "file")
finish :: proc(t: ^testing.T, f: ^Failure, track: ^mem.Tracking_Allocator) {
    backing := track.backing
    context.allocator = mem.tracking_allocator(track) // failure strings came from this allocator
    destroy_failure(f)
    testing.expectf(t, len(track.allocation_map) == 0, "%d leaked allocations", len(track.allocation_map))
    testing.expectf(t, len(track.bad_free_array) == 0, "%d bad frees", len(track.bad_free_array))
    mem.tracking_allocator_destroy(track)
    free(track, backing)
}

@(test)
test_driver_passes_clean_trace_without_leaks :: proc(t: ^testing.T) {
    ok, f, track := run_toy(t, `{"#meta":{"source":"toy.qnt"},"states":[
      {"#meta":{"index":0},"op":"init","n":0,"v":0,"tags":{"#set":["x","y"]}},
      {"#meta":{"index":1},"op":"add","n":5,"v":5,"tags":{"#set":["y","x"]}}]}`)
    testing.expect(t, ok)
    finish(t, &f, track)
}

@(test)
test_driver_reports_state_mismatch_with_field_diff :: proc(t: ^testing.T) {
    ok, f, track := run_toy(t, `{"#meta":{"source":"toy.qnt","seed":"7"},"states":[
      {"op":"init","n":0,"v":0,"tags":{"#set":["x","y"]}},
      {"op":"add","n":1,"v":1,"tags":{"#set":["x","y"]}},
      {"op":"buggy_add","n":2,"v":3,"tags":{"#set":["x","z"]}}]}`)
    testing.expect(t, !ok)
    testing.expect_value(t, f.kind, Failure_Kind.State_Mismatch)
    testing.expect_value(t, f.step, 2)
    testing.expect_value(t, f.action_name, "buggy_add")
    testing.expect_value(t, f.path, "inline.json")
    testing.expect(t, len(f.source) > 0)
    testing.expect_value(t, len(f.diffs), 2)
    if len(f.diffs) == 2 {
        testing.expect_value(t, f.diffs[0].field, "v")
        testing.expect_value(t, f.diffs[0].expected, "3")
        testing.expect_value(t, f.diffs[0].actual, "4")
        testing.expect_value(t, f.diffs[1].field, "tags")
    }
    finish(t, &f, track)
}

@(test)
test_driver_reports_rejected_action :: proc(t: ^testing.T) {
    ok, f, track := run_toy(t, `{"states":[
      {"op":"init","n":0,"v":0,"tags":{"#set":["x","y"]}},
      {"op":"add","n":-1,"v":-1,"tags":{"#set":["x","y"]}}]}`)
    testing.expect(t, !ok)
    testing.expect_value(t, f.kind, Failure_Kind.Action_Rejected)
    testing.expect_value(t, f.step, 1)
    finish(t, &f, track)
}

@(test)
test_driver_reports_decode_errors_for_action_and_state :: proc(t: ^testing.T) {
    ok, f, track := run_toy(t, `{"states":[{"op":"init","v":0,"tags":{"#set":[]}}]}`)
    testing.expect(t, !ok)
    testing.expect_value(t, f.kind, Failure_Kind.Decode)
    testing.expect_value(t, f.step, 0)
    finish(t, &f, track)

    ok, f, track = run_toy(t, `{"states":[{"op":"init","n":0,"v":"zero","tags":{"#set":[]}}]}`)
    testing.expect(t, !ok)
    testing.expect_value(t, f.kind, Failure_Kind.Decode)
    finish(t, &f, track)

    // Decoding error after slice allocation must not leak the step arena.
    ok, f, track = run_toy(t, `{"states":[{"op":"init","n":0,"v":0,"tags":{"#set":["a",1]}}]}`)
    testing.expect(t, !ok)
    testing.expect_value(t, f.kind, Failure_Kind.Decode)
    finish(t, &f, track)
}

@(test)
test_driver_rejects_empty_trace :: proc(t: ^testing.T) {
    ok, f, track := run_toy(t, `{"states":[]}`)
    testing.expect(t, !ok)
    testing.expect_value(t, f.kind, Failure_Kind.Bad_Trace)
    testing.expect_value(t, f.detail, "missing states")
    finish(t, &f, track)
}

@(test)
test_check_helpers_are_order_rules_correct :: proc(t: ^testing.T) {
    diffs := make([dynamic]Field_Diff, context.temp_allocator)
    testing.expect(t, check_set(&diffs, "s", []int{1, 2, 3}, []int{3, 1, 2}))
    testing.expect(t, !check_set(&diffs, "s", []int{1, 2, 3}, []int{1, 2, 2}))
    testing.expect(t, !check_set(&diffs, "s", []int{1, 2}, []int{1, 2, 3}))
    testing.expect(t, check_list(&diffs, "l", []int{1, 2}, []int{1, 2}))
    testing.expect(t, !check_list(&diffs, "l", []int{1, 2}, []int{2, 1}))
    testing.expect(t, check_field(&diffs, "f", "a", "a"))
    testing.expect(t, !check_field(&diffs, "f", 1, 2))
    testing.expect_value(t, len(diffs), 4)
}

@(test)
test_duplicate_expected_set :: proc(t: ^testing.T) {
    diffs: [dynamic]Field_Diff
    defer delete(diffs)
    testing.expect(t, !check_set(&diffs, "tags", []int{1, 1}, []int{1, 2}))
    testing.expect(t, !value_equal(Set{true, true}, Set{true, false}))
}
