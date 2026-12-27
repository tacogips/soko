package ir

// Differential vectors for the Quint extraction.
//
// For every procedure of a module this generates inputs (type extrema first,
// then pseudo-random values), runs the reference evaluator (eval.odin, itself
// checked against native Odin in ir_test.odin) and writes each outcome as a
// Quint `run` test over the extracted definitions: either the exact result
// record or `.fault == true`. `quint test` then compares real Quint
// evaluation of the extracted code with the IR semantics.

import "core:fmt"
import "core:mem"
import "core:strings"

@(private = "file")
VECTORS_PER_RUN :: 8

// (shared with vectors_lean.odin) The random state and the sampling policy of one generation. They travel
// together through the recursion, so concurrent generations never see each other's policy.
Vec_Rng :: struct {
    s:          u64,
    // Advanced modules: a third of the random integers are small (0..5), so indices, lengths and ranges of arrays
    // and slices are often valid next to extreme values. Core vectors (byte-identical goldens) never use it.
    small_bias: bool,
    // Advanced modules: the last third of the vectors of a procedure only use the integers 0..2, so valid indices next
    // to zero divisors, equal indices and empty ranges are met together.
    small_only: bool,
}

vec_rng_next :: proc(r: ^Vec_Rng) -> u64 {
    // xorshift64*
    r.s ~= r.s >> 12
    r.s ~= r.s << 25
    r.s ~= r.s >> 27
    return r.s * 0x2545F4914F6CDD1D
}

@(private = "file")
EDGES :: 15

// The type's extrema and small values, without duplicates, in a fixed buffer.
@(private = "file")
edge_pool :: proc(k: Int_Kind) -> (out: [EDGES]i128, n: int) {
    lo, hi := int_min(k), int_max(k)
    cands := [EDGES]i128{lo, lo + 1, -1, 0, 1, 2, 3, hi / 2, hi - 1, hi, 100, 255, 256, 65535, 65536}
    for c in cands {
        if c < lo || c > hi {
            continue
        }
        dup := false
        for o in out[:n] {
            if o == c {
                dup = true
            }
        }
        if !dup {
            out[n] = c
            n += 1
        }
    }
    return
}

// clone_value for the generators: not ok when storage is refused, instead of indexing it.
vec_clone :: proc(v: Value, allocator: mem.Allocator) -> (out: Value, ok: bool) {
    #partial switch v.kind {
    case .Struct:
        fields, err := make([]Value, len(v.fields), allocator)
        if err != nil {
            return {}, false
        }
        for f, i in v.fields {
            fields[i] = vec_clone(f, allocator) or_return
        }
        return Value{kind = .Struct, fields = fields}, true
    case .Array:
        elems, err := make([]Value, len(v.elems), allocator)
        if err != nil {
            return {}, false
        }
        for e, i in v.elems {
            elems[i] = vec_clone(e, allocator) or_return
        }
        return Value{kind = .Array, elems = elems}, true
    }
    return v, true
}

// Not ok: the storage of a struct, array or slice was refused and there is no value.
gen_value :: proc(m: ^Module, t: Type, r: ^Vec_Rng, diag_idx: int, salt: int) -> (v: Value, ok: bool) {
    switch t.kind {
    case .Bool:
        return value_bool((vec_rng_next(r) & 1) == 1), true
    case .Int:
        edges, edge_count := edge_pool(t.int_kind)
        pool := edges[:edge_count]
        if r.small_only {
            small := i128(vec_rng_next(r) % 3)
            if in_range(t.int_kind, small) {
                return value_int(small), true
            }
        }
        if diag_idx < len(pool) * 2 {
            return value_int(pool[(diag_idx + salt) % len(pool)]), true
        }
        if r.small_bias && vec_rng_next(r) % 3 == 0 {
            small := i128(vec_rng_next(r) % 6)
            if in_range(t.int_kind, small) {
                return value_int(small), true
            }
        }
        if vec_rng_next(r) % 5 < 2 {
            return value_int(pool[vec_rng_next(r) % u64(len(pool))]), true
        }
        return value_int(wrap_to(t.int_kind, i128(vec_rng_next(r)) | (i128(vec_rng_next(r)) << 64))), true
    case .Enum:
        ed := find_enum(m, t.name)
        return value_enum(ed.members[(diag_idx + salt + int(vec_rng_next(r) % 3)) % len(ed.members)].value), true
    case .Struct:
        sd := find_struct(m, t.name)
        fields, err := make([]Value, len(sd.fields), context.allocator)
        if err != nil {
            return
        }
        for f, i in sd.fields {
            fields[i] = gen_value(m, f.type, r, diag_idx, salt + i * 7 + 1) or_return
        }
        return Value{kind = .Struct, fields = fields}, true
    case .Array:
        elems, err := make([]Value, t.array_len, context.allocator)
        if err != nil {
            return
        }
        for i in 0 ..< t.array_len {
            elems[i] = gen_value(m, t.elem^, r, diag_idx, salt + i * 3 + 1) or_return
        }
        return Value{kind = .Array, elems = elems}, true
    case .Slice:
        // length 0..6, so empty views and every index / range outcome of a short slice are met
        n := int(vec_rng_next(r) % 7)
        if diag_idx % 5 == 0 {
            n = diag_idx / 5 % 7
        }
        elems, err := make([]Value, n, context.allocator)
        if err != nil {
            return
        }
        for i in 0 ..< n {
            elems[i] = gen_value(m, t.elem^, r, diag_idx, salt + i * 3 + 1) or_return
        }
        return Value{kind = .Slice, elems = elems}, true
    case .Invalid, .Untyped_Int:
    }
    return {}, true
}

@(private = "file")
q_value :: proc(sb: ^strings.Builder, m: ^Module, t: Type, v: Value) {
    switch t.kind {
    case .Bool:
        strings.write_string(sb, "true" if v.i != 0 else "false")
    case .Int:
        strings.write_string(sb, quint_literal(v.i))
    case .Enum:
        ed := find_enum(m, t.name)
        for mem in ed.members {
            if mem.value == v.i {
                fmt.sbprintf(sb, "%s_%s", quint_type_name(t.name), mem.name)
                return
            }
        }
        strings.write_string(sb, "0")
    case .Struct:
        sd := find_struct(m, t.name)
        strings.write_string(sb, "{ ")
        for f, i in sd.fields {
            if i > 0 {
                strings.write_string(sb, ", ")
            }
            fmt.sbprintf(sb, "%s: ", quint_val_name(f.name))
            q_value(sb, m, f.type, v.fields[i])
        }
        strings.write_string(sb, " }")
    case .Array, .Slice:
        strings.write_string(sb, "[")
        for e, i in v.elems {
            if i > 0 {
                strings.write_string(sb, ", ")
            }
            q_value(sb, m, t.elem^, e)
        }
        strings.write_string(sb, "]")
    case .Invalid, .Untyped_Int:
    }
}

// Quint text with `count` vectors per procedure, or ok = false when the module
// does not load cleanly.
quint_vectors :: proc(m: ^Module, module_name: string, seed: u64, count: int, allocator := context.allocator, check_invariants := false, vec_native: ^Vec_Native = nil) -> (text: string, ok: bool) {
    if !module_ok(m) || count < 1 || quint_module_name_problem(module_name) != "" || len(backend_gate(m, "Quint")) > 0 {
        return "", false
    }
    adv, probed := probe_advanced(m)
    if !probed {
        return "", false
    }
    // everything but the result lives in a scratch arena
    scratch: mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch, allocator, allocator)
    defer mem.dynamic_arena_destroy(&scratch)
    // A refused growth of the text under construction would otherwise only shorten it.
    refused := false
    watch := Alloc_Gate{mem.dynamic_arena_allocator(&scratch), &refused}
    temp := Alloc_Gate{context.temp_allocator, &refused}
    context.allocator, context.temp_allocator = gate_allocator(&watch), gate_allocator(&temp)
    if vec_native != nil && vec_native.unusable {
        return "", false
    }
    mark := vec_native_mark(vec_native)
    defer if !ok {
        vec_native_rollback(vec_native, mark)
    }
    sb: strings.Builder
    fmt.sbprintf(&sb, "// raven-ir quint-vectors: expected values computed by the IR reference evaluator\n")
    fmt.sbprintf(&sb, "// seed %d, %d vectors per procedure\n", seed, count)
    fmt.sbprintf(&sb, "module %s_vectors {{\n", module_name)
    fmt.sbprintf(&sb, "  import %s.* from \"./%s\"\n", module_name, module_name)
    faults := 0
    total := 0
    for &p in m.procs {
        r := Vec_Rng{s = seed * 0x9E3779B97F4A7C15 + u64(len(p.name)) * 2654435761 + 1, small_bias = adv}
        for _ in 0 ..< 4 {
            vec_rng_next(&r)
        }
        conds := make([dynamic]string, context.allocator)
        total_count := count + (count / 2 if adv else 0)
        retry_small := false
        for i := 0; i < total_count; {
            r.small_only = retry_small || adv && i >= count
            budget := Vector_Budget{steps = 2048}
            args, aerr := make([]Value, p.param_count, context.allocator)
            if aerr != nil {
                return "", false
            }
            for j in 0 ..< p.param_count {
                arg, made := gen_value(m, p.locals[j].type, &r, i, j)
                if !made {
                    return "", false
                }
                args[j] = arg
            }
            state: Value
            sp: ^Value
            if p.kind == .State_Update {
                made: bool
                state, made = gen_value(m, Type{kind = .Struct, name = p.state_type}, &r, i, 3)
                if !made {
                    return "", false
                }
                sp = &state
            }
            before: Value
            if sp != nil {
                cloned: bool
                before, cloned = vec_clone(state, context.allocator)
                if !cloned {
                    return "", false
                }
            }
            // the call text is formatted before the call: a procedure may write through a slice argument
            call := strings.Builder{}
            parameterless := sp == nil && p.param_count == 0 // defined as a value, called without parentheses
            fmt.sbprintf(&call, "%s%s", quint_val_name(p.name), "" if parameterless else "(")
            n := 0
            if sp != nil {
                q_value(&call, m, Type{kind = .Struct, name = p.state_type}, before)
                n += 1
            }
            for j in 0 ..< p.param_count {
                if n > 0 {
                    strings.write_string(&call, ", ")
                }
                q_value(&call, m, p.locals[j].type, args[j])
                n += 1
            }
            if !parameterless {
                strings.write_string(&call, ")")
            }
            ret: Value
            outs: []Value
            f: Fault
            called: bool
            native_body := vec_native_body(m, &p, sp, args) if vec_native != nil && adv else ""
            if adv {
                ret, outs, f, called = call_proc_borrows(m, p.name, sp, args, Eval_Options{check_invariants = check_invariants}, context.allocator, &budget)
            } else {
                ret, f, called = call_proc(m, p.name, sp, args, context.allocator)
            }
            if budget.exhausted && !r.small_only {
                retry_small = true
                fmt.sbprintf(&sb, "// %s vector %d: resampled with small inputs after evaluator budget\n", p.name, i)
                continue
            }
            if !called {
                return "", false
            }
            if vec_native != nil && adv && !vec_native_commit(vec_native, m, &p, native_body, sp, ret, outs, f) {
                return "", false
            }
            retry_small = false
            i += 1
            total += 1
            if f.kind != .None {
                faults += 1
                if adv {
                    append(&conds, fmt.aprintf("%s.fault == \"%v\"", strings.to_string(call), f.kind, allocator = context.allocator))
                } else {
                    append(&conds, fmt.aprintf("%s.fault == true", strings.to_string(call), allocator = context.allocator))
                }
                continue
            }
            res := strings.Builder{}
            strings.write_string(&res, "{ ")
            if p.kind == .State_Update {
                strings.write_string(&res, "st: ")
                q_value(&res, m, Type{kind = .Struct, name = p.state_type}, state)
                strings.write_string(&res, ", ")
            }
            if p.has_result {
                strings.write_string(&res, "ret: ")
                q_value(&res, m, p.result, ret)
                strings.write_string(&res, ", ")
            }
            if adv {
                for mode, j in p.param_modes {
                    if mode == .Mut_Ptr || mode == .Mut_Slice {
                        fmt.sbprintf(&res, "o%d_%s: ", j, p.locals[j].name)
                        q_value(&res, m, p.locals[j].type, outs[j])
                        strings.write_string(&res, ", ")
                    }
                }
                strings.write_string(&res, "fault: \"\" }")
            } else {
                strings.write_string(&res, "fault: false }")
            }
            append(&conds, fmt.aprintf("%s == %s", strings.to_string(call), strings.to_string(res), allocator = context.allocator))
        }
        // `quint test` pays a start-up cost per run, so vectors are grouped
        for start := 0; start < len(conds); start += VECTORS_PER_RUN {
            stop := min(start + VECTORS_PER_RUN, len(conds))
            fmt.sbprintf(&sb, "  // %s: vectors %d..%d\n", p.name, start, stop - 1)
            fmt.sbprintf(&sb, "  run vec_%s_%d = {{ assert(\n", p.name, start / VECTORS_PER_RUN)
            for c, k in conds[start:stop] {
                fmt.sbprintf(&sb, "    %s%s\n", "" if k == 0 else "and ", c)
            }
            fmt.sbprintf(&sb, "  ) }}\n")
        }
    }
    fmt.sbprintf(&sb, "  // %d vectors, %d expected faults\n}}\n", total, faults)
    if refused {
        return "", false
    }
    out, cerr := strings.clone(strings.to_string(sb), allocator)
    return out, cerr == nil
}
