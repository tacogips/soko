package quint_odin

// Triple-oracle transition contract: Quint x Lean x Odin.
//
// One contract binds three independent artifacts to the same state schema and
// action type:
//   QUINT  the expected state recorded in a real ITF trace (decode_expected)
//   LEAN   the proven semantics, executed through compiled Lean (lean_init / lean_step)
//   ODIN   the independent Odin implementation (odin_init / odin_step)
// Each trace step decodes the action once, runs it on BOTH implementation
// states, and compares all three oracles pairwise:
//   ODIN != QUINT   compare_expected(odin_state, expected)
//   LEAN != QUINT   compare_expected(lean_state, expected)
//   ODIN != LEAN    compare_impls(odin_state, lean_state)
// Any divergence fails the trace. The failure names exactly the diverging
// pairs, and every per-field difference is tagged with its pair. In a diff for
// "A != B", `expected` is B's value and `actual` is A's value.
//
// Neither implementation ever reads the other's state or the trace's expected
// values, so a divergence in one oracle cannot be masked by another.

import "core:fmt"
import "core:mem"
import "core:os"

Contract :: struct($State, $Expected, $Action: typeid) {
    name:            string,
    decode_action:   proc(row: Record, a: mem.Allocator) -> (Action, Decode_Error),
    decode_expected: proc(row: Record, a: mem.Allocator) -> (Expected, Decode_Error),
    odin_init:       proc(state: ^State, action: Action) -> bool,
    odin_step:       proc(state: ^State, action: Action) -> bool,
    lean_init:       proc(state: ^State, action: Action) -> bool,
    lean_step:       proc(state: ^State, action: Action) -> bool,
    // Compare one implementation's state with the trace's expected state.
    compare_expected: proc(state: ^State, expected: Expected, diffs: ^[dynamic]Field_Diff) -> bool,
    // Compare the two implementations; append diffs with expected = lean, actual = odin.
    compare_impls:   proc(odin, lean: ^State, diffs: ^[dynamic]Field_Diff) -> bool,
    action_name:     proc(action: Action) -> string, // optional
    cleanup:         proc(state: ^State), // optional; called for both states
}

@(private = "file")
tag_diffs :: proc(dst: ^[dynamic]Field_Diff, src: []Field_Diff, pair: string) {
    for d in src {
        append(dst, Field_Diff{fmt.tprintf("%s [%s]", d.field, pair), d.expected, d.actual})
    }
}

@(private = "file")
contract_step :: proc(
    c: Contract($S, $E, $A), odin_state, lean_state: ^S, tr: ^Trace, i: int, f: ^Failure,
) -> bool {
    arena: mem.Dynamic_Arena
    mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
    defer mem.dynamic_arena_destroy(&arena)
    defer free_all(context.temp_allocator)
    a := mem.dynamic_arena_allocator(&arena)
    row, is_row := tr.states[i].(Record)
    if !is_row {
        set_failure(f, .Bad_Trace, i, "-", "", "state is not a record")
        f.source = fmt.aprintf("%s", meta_source(tr, i))
        return false
    }

    action, aerr := c.decode_action(row, a)
    if aerr != nil {
        set_failure(f, .Decode, i, "?", "", fmt.tprintf("action: %s", error_string(aerr)))
        f.source = fmt.aprintf("%s", meta_source(tr, i))
        return false
    }
    name := "?"
    if c.action_name != nil { name = c.action_name(action) }
    text := fmt.tprintf("%v", action)
    expected, eerr := c.decode_expected(row, a)
    if eerr != nil {
        set_failure(f, .Decode, i, name, text, fmt.tprintf("state: %s", error_string(eerr)))
        f.source = fmt.aprintf("%s", meta_source(tr, i))
        return false
    }

    odin_ok := c.odin_init(odin_state, action) if i == 0 else c.odin_step(odin_state, action)
    lean_ok := c.lean_init(lean_state, action) if i == 0 else c.lean_step(lean_state, action)
    if !odin_ok || !lean_ok {
        detail := fmt.tprintf(
            "an implementation rejected an action the model allows: ODIN %s, LEAN %s",
            "accepted" if odin_ok else "REJECTED", "accepted" if lean_ok else "REJECTED",
        )
        set_failure(f, .Action_Rejected, i, name, text, detail)
        f.source = fmt.aprintf("%s", meta_source(tr, i))
        return false
    }

    diffs := make([dynamic]Field_Diff, context.temp_allocator)
    pairs := make([dynamic]string, context.temp_allocator)
    part := make([dynamic]Field_Diff, context.temp_allocator)

    ok := c.compare_expected(odin_state, expected, &part)
    if !ok || len(part) > 0 {
        append(&pairs, "ODIN != QUINT")
        tag_diffs(&diffs, part[:], "ODIN != QUINT")
    }
    clear(&part)
    ok = c.compare_expected(lean_state, expected, &part)
    if !ok || len(part) > 0 {
        append(&pairs, "LEAN != QUINT")
        tag_diffs(&diffs, part[:], "LEAN != QUINT")
    }
    clear(&part)
    ok = c.compare_impls(odin_state, lean_state, &part)
    if !ok || len(part) > 0 {
        append(&pairs, "ODIN != LEAN")
        tag_diffs(&diffs, part[:], "ODIN != LEAN")
    }
    if len(pairs) == 0 { return true }

    joined := ""
    for p, k in pairs { joined = fmt.tprintf("%s%s%s", joined, ", " if k > 0 else "", p) }
    set_failure(f, .Contract_Divergence, i, name, text, fmt.tprintf("oracles diverged: %s", joined), diffs[:])
    f.source = fmt.aprintf("%s", meta_source(tr, i))
    return false
}

contract_replay_trace :: proc(c: Contract($S, $E, $A), tr: ^Trace, path: string, f: ^Failure) -> bool {
    f^ = {}
    if len(tr.states) == 0 {
        set_failure(f, .Bad_Trace, 0, "-", "", "missing states")
        f.path = fmt.aprintf("%s", path)
        return false
    }
    odin_state, lean_state: S
    defer if c.cleanup != nil {
        c.cleanup(&odin_state)
        c.cleanup(&lean_state)
    }
    for i in 0 ..< len(tr.states) {
        if !contract_step(c, &odin_state, &lean_state, tr, i, f) {
            f.path = fmt.aprintf("%s", path)
            return false
        }
    }
    return true
}

contract_replay_file :: proc(c: Contract($S, $E, $A), path: string, f: ^Failure) -> bool {
    f^ = {}
    tr: Trace
    derr, oerr := read_trace(&tr, path, context.allocator)
    if oerr != nil {
        set_failure(f, .Read, 0, "-", "", fmt.tprintf("%v", oerr))
        f.path = fmt.aprintf("%s", path)
        return false
    }
    if derr != nil {
        set_failure(f, .Parse, 0, "-", "", error_string(derr))
        f.path = fmt.aprintf("%s", path)
        free_all(context.temp_allocator)
        return false
    }
    defer destroy_trace(&tr)
    return contract_replay_trace(c, &tr, path, f)
}

// Command-line entry point: `runner TRACE...`, same exit codes and failure
// format as run_cli (0 ok, 1 divergence/failure, 2 usage, 3 memory error).
contract_cli :: proc(c: Contract($S, $E, $A)) -> int {
    if len(os.args) < 2 {
        fmt.eprintfln("usage: %s TRACE...", os.args[0])
        return 2
    }
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    context.allocator = mem.tracking_allocator(&track)

    passed := 0
    for path in os.args[1:] {
        f: Failure
        if contract_replay_file(c, path, &f) {
            passed += 1
        } else {
            print_failure(f, os.args[0])
            destroy_failure(&f)
            break
        }
    }
    if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
        fmt.eprintfln("memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
        for _, entry in track.allocation_map { fmt.eprintfln("  leak %d bytes at %v", entry.size, entry.location) }
        return 3
    }
    if passed != len(os.args)-1 { return 1 }
    fmt.printfln("Contract held on %d traces (%s): QUINT == LEAN == ODIN, leaks=0 bad_frees=0", passed, c.name)
    return 0
}
