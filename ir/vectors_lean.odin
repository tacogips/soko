package ir

// Differential vectors for the Lean extraction.
//
// Same inputs as the Quint vectors (type extrema first, then pseudo-random values).
// The expected outcome of every call comes from the IR reference evaluator
// (eval.odin, itself checked against native Odin in ir_test.odin). Each one is
// written as a Lean `#guard` over the extracted definitions: the extracted code is
// evaluated by real Lean and must produce exactly the evaluator's result, or
// `none` where the evaluator raises a Fault. A procedure that Lean cannot fault
// but the evaluator does is written as a guard that always fails.

import "core:fmt"
import "core:mem"
import "core:strings"

lean_val_name :: proc(name: string) -> string {
    return lval(name)
}

lean_type_name :: proc(name: string) -> string {
    return ltype_name(name)
}

@(private = "file")
lean_value :: proc(sb: ^strings.Builder, ns: string, m: ^Module, t: Type, v: Value) {
    switch t.kind {
    case .Bool:
        strings.write_string(sb, "true" if v.i != 0 else "false")
    case .Int:
        fmt.sbprintf(sb, "(%d : %s)", v.i, kind_type(t.int_kind))
    case .Enum:
        ed := find_enum(m, t.name)
        for mem in ed.members {
            if mem.value == v.i {
                fmt.sbprintf(sb, "%s.%s.%s", ns, ltype_name(t.name), lval(mem.name))
                return
            }
        }
        strings.write_string(sb, "(sorry : Nat)")
    case .Struct:
        sd := find_struct(m, t.name)
        strings.write_string(sb, "({ ")
        for f, i in sd.fields {
            if i > 0 {
                strings.write_string(sb, ", ")
            }
            fmt.sbprintf(sb, "%s := ", lval(f.name))
            lean_value(sb, ns, m, f.type, v.fields[i])
        }
        fmt.sbprintf(sb, " }} : %s.%s)", ns, ltype_name(t.name))
    case .Invalid, .Untyped_Int, .Array, .Slice:
        // arrays and slices are refused by backend_gate before any vector is generated
    }
}

// The advanced fragment: every procedure returns `Except RavenFault R`, R being the tuple State × Result × the final
// value of every `^T` / `[]T` parameter that is written (see emit_lean_adv.odin). The expected outcome comes from the
// reference evaluator, fault kinds by name, so a fault of another kind fails the guard.
@(private = "file")
lean_vectors_adv :: proc(m: ^Module, namespace, import_name: string, seed: u64, count: int, check_invariants: bool, vec_native: ^Vec_Native) -> (text: string, ok: bool) {
    sb: strings.Builder
    fmt.sbprintf(&sb, "-- raven-ir lean-vectors: expected values computed by the IR reference evaluator\n")
    fmt.sbprintf(&sb, "-- seed %d, %d vectors per procedure (and %d with small integers only)\n", seed, count, count / 2)
    fmt.sbprintf(&sb, "import %s\n\n", import_name)
    total := 0
    faults := 0
    kinds := make(map[Fault_Kind]bool)
    type_names := make(map[string]string)
    for t in m.enums { type_names[t.name] = ltype_name(t.name) }
    for t in m.structs { type_names[t.name] = ltype_name(t.name) }
    for &p in m.procs {
        r := Vec_Rng{s = seed * 0x9E3779B97F4A7C15 + u64(len(p.name)) * 2654435761 + 1, small_bias = true}
        for _ in 0 ..< 4 {
            vec_rng_next(&r)
        }
        fmt.sbprintf(&sb, "-- %s\n", p.name)
        retry_small := false
        for i := 0; i < count + count / 2; {
            r.small_only = retry_small || i >= count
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
            // the call text first: the evaluator writes through slice arguments
            call := strings.Builder{}
            fmt.sbprintf(&call, "(%s.%s", namespace, decl_name(type_names, p.name))
            if sp != nil {
                strings.write_string(&call, " ")
                lean_value_adv(&call, namespace, m, Type{kind = .Struct, name = p.state_type}, state)
            }
            for j in 0 ..< p.param_count {
                strings.write_string(&call, " ")
                lean_value_adv(&call, namespace, m, p.locals[j].type, args[j])
            }
            strings.write_string(&call, ")")
            native_body := vec_native_body(m, &p, sp, args) if vec_native != nil else ""
            ret, outs, f, called := call_proc_borrows(m, p.name, sp, args, Eval_Options{check_invariants = check_invariants}, context.allocator, &budget)
            if budget.exhausted && !r.small_only {
                retry_small = true
                fmt.sbprintf(&sb, "-- %s vector %d: resampled with small inputs after evaluator budget\n", p.name, i)
                continue
            }
            if !called {
                return "", false
            }
            if vec_native != nil && !vec_native_commit(vec_native, m, &p, native_body, sp, ret, outs, f) {
                return "", false
            }
            retry_small = false
            i += 1
            total += 1
            if f.kind != .None {
                faults += 1
                kinds[f.kind] = true
                fmt.sbprintf(&sb, "#guard (match %s with | .error e => decide (e = %s.RavenFault.%v) | .ok _ => false)\n", strings.to_string(call), namespace, f.kind)
                continue
            }
            items := make([dynamic]string)
            if p.kind == .State_Update {
                b := strings.Builder{}
                lean_value_adv(&b, namespace, m, Type{kind = .Struct, name = p.state_type}, state)
                append(&items, strings.to_string(b))
            }
            if p.has_result {
                b := strings.Builder{}
                lean_value_adv(&b, namespace, m, p.result, ret)
                append(&items, strings.to_string(b))
            }
            for mode, j in p.param_modes {
                if mode == .Mut_Ptr || mode == .Mut_Slice {
                    b := strings.Builder{}
                    lean_value_adv(&b, namespace, m, p.locals[j].type, outs[j])
                    append(&items, strings.to_string(b))
                }
            }
            expect := la_tuple_term(items[:])
            fmt.sbprintf(&sb, "#guard (match %s with | .ok r => decide (r = %s) | .error _ => false)\n", strings.to_string(call), expect)
        }
    }
    fmt.sbprintf(&sb, "-- %d vectors, %d expected faults\n", total, faults)
    return strings.to_string(sb), true
}

// Lean text with `count` vectors per procedure, or ok = false when the module does not
// load cleanly or cannot be extracted. `import_name` is the Lean module of the extraction.
lean_vectors :: proc(m: ^Module, namespace, import_name: string, seed: u64, count: int, allocator := context.allocator, check_invariants := false, vec_native: ^Vec_Native = nil) -> (text: string, ok: bool) {
    if !module_ok(m) || count < 1 || len(backend_gate(m, "Lean")) > 0 {
        return "", false
    }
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
    faulty := make(map[string]bool)
    _, _, extracted := extract_lean(m, Lean_Options{module_name = namespace, check_invariants = check_invariants}, context.allocator, &faulty)
    if !extracted {
        return "", false
    }
    advanced, probed := probe_advanced(m)
    if !probed {
        return "", false
    }
    if advanced {
        t, vok := lean_vectors_adv(m, namespace, import_name, seed, count, check_invariants, vec_native)
        if !vok || refused {
            return "", false
        }
        out, cerr := strings.clone(t, allocator)
        return out, cerr == nil
    }
    sb: strings.Builder
    fmt.sbprintf(&sb, "-- raven-ir lean-vectors: expected values computed by the IR reference evaluator\n")
    fmt.sbprintf(&sb, "-- seed %d, %d vectors per procedure\n", seed, count)
    fmt.sbprintf(&sb, "import %s\n\n", import_name)
    total := 0
    faults := 0
    type_names := make(map[string]string)
    for t in m.enums { type_names[t.name] = ltype_name(t.name) }
    for t in m.structs { type_names[t.name] = ltype_name(t.name) }
    for &p in m.procs {
        r := Vec_Rng{s = seed * 0x9E3779B97F4A7C15 + u64(len(p.name)) * 2654435761 + 1}
        for _ in 0 ..< 4 {
            vec_rng_next(&r)
        }
        fmt.sbprintf(&sb, "-- %s\n", p.name)
        for i in 0 ..< count {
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
            ret, f, called := call_proc(m, p.name, sp, args, context.allocator)
            if !called {
                return "", false
            }
            call := strings.Builder{}
            fmt.sbprintf(&call, "(%s.%s", namespace, decl_name(type_names, p.name))
            if sp != nil {
                strings.write_string(&call, " ")
                lean_value(&call, namespace, m, Type{kind = .Struct, name = p.state_type}, before)
            }
            for j in 0 ..< p.param_count {
                strings.write_string(&call, " ")
                lean_value(&call, namespace, m, p.locals[j].type, args[j])
            }
            strings.write_string(&call, ")")
            total += 1
            is_option := faulty[p.name]
            if f.kind != .None {
                faults += 1
                if is_option {
                    fmt.sbprintf(&sb, "#guard %s.isNone\n", strings.to_string(call))
                } else {
                    fmt.sbprintf(&sb, "#guard false -- the evaluator faults (%v) but the extraction of %s cannot: %s\n",
                        f.kind, p.name, strings.to_string(call))
                }
                continue
            }
            res := strings.Builder{}
            if p.kind == .State_Update {
                if p.has_result {
                    strings.write_string(&res, "(")
                    lean_value(&res, namespace, m, Type{kind = .Struct, name = p.state_type}, state)
                    strings.write_string(&res, ", ")
                    lean_value(&res, namespace, m, p.result, ret)
                    strings.write_string(&res, ")")
                } else {
                    lean_value(&res, namespace, m, Type{kind = .Struct, name = p.state_type}, state)
                }
            } else if p.has_result {
                lean_value(&res, namespace, m, p.result, ret)
            } else {
                strings.write_string(&res, "()")
            }
            expect := strings.to_string(res)
            if is_option {
                expect = fmt.aprintf("some %s", expect)
            }
            fmt.sbprintf(&sb, "#guard decide (%s = %s)\n", strings.to_string(call), expect)
        }
    }
    fmt.sbprintf(&sb, "-- %d vectors, %d expected faults\n", total, faults)
    if refused {
        return "", false
    }
    out, cerr := strings.clone(strings.to_string(sb), allocator)
    return out, cerr == nil
}
