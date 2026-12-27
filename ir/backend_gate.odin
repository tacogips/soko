package ir

import "core:mem"
import "core:fmt"

// Fail-closed gate shared by the Quint and Lean emitters (and therefore the vector generators,
// which require a successful extraction).
//
// The advanced fragment (arrays, slices, loops, recursion, borrows) is part of the IR. The Quint
// emitter implements all of it; the Lean emitter only implements the core fragment so far, so for
// Lean everything beyond the core is refused here with a source-located diagnostic instead of being
// dropped or approximated. When a backend learns a construct, it must stop being reported here in the
// same change. What Quint cannot express (a loop or recursion without an explicit finite bound, a
// mutable-slice call inside a short-circuit operand or a loop condition) is refused by quint_gate.
//
// Monomorphized instances are ordinary concrete declarations (scalar and record types only
// reach the emitters), so they are not refused by themselves; only what they contain is.

Gate_State :: struct {
    backend: string,
    proc_name: string,
    diags:   [dynamic]Diagnostic,
    seen:    map[string]bool,
}

// A refused allocation yields one E_INTERNAL diagnostic: a lost rejection reason never reads as a pass.
backend_gate :: proc(m: ^Module, backend: string, allocator := context.allocator) -> []Diagnostic {
    x: Extraction_Gate
    out, temp := extraction_begin(&x, allocator)
    context.allocator, context.temp_allocator = out, temp
    diags := backend_gate_of(m, backend, out)
    return refused_diags[:] if x.refused else diags
}

@(private = "file")
backend_gate_of :: proc(m: ^Module, backend: string, allocator: mem.Allocator) -> []Diagnostic {
    if backend == "Quint" {
        return quint_gate(m, allocator)
    }
    if backend == "Lean" {
        return lean_gate(m, allocator)
    }
    return advanced_constructs(m, backend, allocator)
}

// Does the module use anything beyond the core fragment (arrays, slices, indexing, loops, recursion,
// call statements, borrows)? The Quint emitter then uses fault kinds and list values.
// A refused allocation answers yes.
module_is_advanced :: proc(m: ^Module) -> bool {
    advanced, ok := probe_advanced(m)
    return advanced || !ok
}

// Not ok: the question could not be answered, and a generator must not pick a fragment.
probe_advanced :: proc(m: ^Module) -> (advanced, ok: bool) {
    found := advanced_constructs(m, "probe", context.temp_allocator)
    if len(found) == 1 && found[0].code == .E_INTERNAL {
        return false, false
    }
    return len(found) > 0, true
}

// Every construct beyond the core fragment, as diagnostics.
advanced_constructs :: proc(m: ^Module, backend: string, allocator := context.allocator) -> []Diagnostic {
    x: Extraction_Gate
    out, temp := extraction_begin(&x, allocator)
    context.allocator, context.temp_allocator = out, temp
    g := Gate_State{backend = backend}
    g.seen = make(map[string]bool)
    for &s in m.structs {
        for f in s.fields {
            gate_type(&g, f.type, f.span, "field '%s.%s'", s.name, f.name)
        }
    }
    for &p in m.procs {
        if !p.valid {
            continue
        }
        g.proc_name = p.name
        if p.is_recursive {
            gate_diag(&g, .E_UNSUPPORTED_SYNTAX, p.span, "recursive procedure '%s'", p.name)
        }
        for l in p.locals {
            gate_type(&g, l.type, p.span, "%s '%s' of '%s'", "parameter" if l.is_param else "local", l.name, p.name)
        }
        if p.has_result {
            gate_type(&g, p.result, p.span, "result of '%s'", p.name)
        }
        for mode, i in p.param_modes {
            if mode == .Mut_Ptr || mode == .Mut_Slice || mode == .Shared_Slice {
                gate_diag(&g, .E_UNSUPPORTED_SYNTAX, p.span, "%v parameter '%s' of '%s'", mode, p.locals[i].name, p.name)
            }
        }
        for b in p.borrows {
            gate_diag(&g, .E_UNSUPPORTED_SYNTAX, b.span, "scoped borrow in '%s'", p.name)
        }
        gate_stmts(&g, p.body)
    }
    delete(g.seen)
    return refused_diags[:] if x.refused else g.diags[:]
}

// Field names of a place whose path only selects fields (guaranteed by backend_gate).
place_field_names :: proc(p: Place, allocator := context.allocator) -> []string {
    names, err := make([]string, len(p.path), allocator)
    if err != nil {
        return nil
    }
    for s, i in p.path {
        names[i] = s.field
    }
    return names
}

@(private = "file")
gate_diag :: proc(g: ^Gate_State, code: Diag_Code, span: Source_Span, format: string, args: ..any) {
    what := fmt.aprintf(format, ..args)
    key := fmt.aprintf("%s:%d:%d:%s", span.file, span.start_line, span.start_col, what)
    if key in g.seen {
        return
    }
    g.seen[key] = true
    append(&g.diags, Diagnostic{code, span, fmt.aprintf("%s is not supported by the %s backend yet: %s", what, g.backend, "refused instead of being extracted unfaithfully")})
}

@(private = "file")
gate_type :: proc(g: ^Gate_State, t: Type, span: Source_Span, format: string, args: ..any) {
    // formats only when something is refused, so a clean module allocates nothing here
    #partial switch t.kind {
    case .Array:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, span, "array type in %s", fmt.tprintf(format, ..args))
    case .Slice:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, span, "slice type in %s", fmt.tprintf(format, ..args))
    }
}

@(private = "file")
gate_expr_cb :: proc(e: ^Expr, data: rawptr) {
    g := cast(^Gate_State)data
    #partial switch n in e.node {
    case Index_Read:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, e.span, "indexing in '%s'", g.proc_name)
    case Slice_Expr:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, e.span, "slicing in '%s'", g.proc_name)
    case Len_Expr:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, e.span, "len() in '%s'", g.proc_name)
    case Array_Lit:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, e.span, "array literal in '%s'", g.proc_name)
    }
    gate_type(g, e.type, e.span, "an expression of '%s'", g.proc_name)
}

@(private = "file")
gate_stmts :: proc(g: ^Gate_State, stmts: []^Stmt) {
    walk_stmts(stmts, g, gate_expr_cb)
    visit_stmts(stmts, g, gate_stmt_cb)
}

@(private = "file")
gate_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    g := cast(^Gate_State)data
    switch n in s.node {
    case Local_Decl, Return_Stmt, Update_Call, If_Stmt, Switch_Stmt, Block:
    case Assign:
        if !place_fields_only(n.target) {
            gate_diag(g, .E_UNSUPPORTED_SYNTAX, s.span, "indexed assignment in '%s'", g.proc_name)
        }
    case Call_Stmt:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, s.span, "call statement of '%s' in '%s'", n.callee, g.proc_name)
    case For_Loop_Stmt:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, s.span, "loop in '%s'", g.proc_name)
    case Break_Stmt:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, s.span, "break in '%s'", g.proc_name)
    case Continue_Stmt:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, s.span, "continue in '%s'", g.proc_name)
    case Borrow_Call:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, s.span, "call of '%s' with a mutable borrow in '%s'", n.callee, g.proc_name)
    case Borrow_Writeback:
        gate_diag(g, .E_UNSUPPORTED_SYNTAX, s.span, "borrow write-back in '%s'", g.proc_name)
    }
}

// ---------------------------------------------------------------- Quint

@(private = "file")
gate_err :: proc(g: ^Gate_State, code: Diag_Code, span: Source_Span, format: string, args: ..any) {
    msg := fmt.aprintf(format, ..args)
    key := fmt.aprintf("%s:%d:%d:%s", span.file, span.start_line, span.start_col, msg)
    if key in g.seen {
        return
    }
    g.seen[key] = true
    append(&g.diags, Diagnostic{code, span, msg})
}

@(private = "file")
Mut_Call_Scan :: struct {
    m:     ^Module,
    found: bool,
}

@(private = "file")
mut_call_cb :: proc(e: ^Expr, data: rawptr) {
    sc := cast(^Mut_Call_Scan)data
    if c, ok := e.node.(Call); ok {
        callee := find_proc(sc.m, c.callee)
        if callee != nil {
            for i in 0 ..< callee.param_count {
                if callee.locals[i].type.kind == .Slice && callee.locals[i].mutates {
                    sc.found = true
                }
            }
        }
    }
}

// Does evaluating e call a procedure that writes through a slice argument?
has_mut_call :: proc(m: ^Module, e: ^Expr) -> bool {
    sc := Mut_Call_Scan{m = m}
    walk_expr(e, &sc, mut_call_cb)
    return sc.found
}

@(private = "file")
Quint_Gate :: struct {
    using g: Gate_State,
    m:       ^Module,
}

@(private = "file")
quint_expr_cb :: proc(e: ^Expr, data: rawptr) {
    qg := cast(^Quint_Gate)data
    if b, ok := e.node.(Binary); ok && (b.op == .And || b.op == .Or) && has_mut_call(qg.m, b.right) {
        gate_err(&qg.g, .E_UNSUPPORTED_SYNTAX, e.span,
            "a call that writes through a slice argument is the right operand of a short-circuit operator in '%s'; the Quint extraction cannot model the conditional write-back, hoist the call into its own statement", qg.proc_name)
    }
}

@(private = "file")
quint_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    qg := cast(^Quint_Gate)data
    if n, ok := s.node.(For_Loop_Stmt); ok {
        switch {
        case n.bound.kind == .None:
            gate_err(&qg.g, .E_QUINT_REQUIRES_BOUND, s.span,
                "loop in '%s' has no explicit finite bound: Quint cannot express an unbounded loop; add spec.bound(K) (K <= %d) or use a static range", qg.proc_name, MAX_QUINT_LOOP_BOUND)
        case n.bound.limit > MAX_QUINT_LOOP_BOUND:
            gate_err(&qg.g, .E_QUINT_BOUND_TOO_LARGE, s.span,
                "loop in '%s' is bounded by %d iterations, more than the Quint limit %d", qg.proc_name, n.bound.limit, MAX_QUINT_LOOP_BOUND)
        }
        if has_mut_call(qg.m, n.cond) {
            gate_err(&qg.g, .E_UNSUPPORTED_SYNTAX, s.span,
                "the condition of a loop in '%s' calls a procedure that writes through a slice argument; the Quint extraction cannot model it", qg.proc_name)
        }
        if has_mut_call(qg.m, n.decreases) {
            gate_err(&qg.g, .E_UNSUPPORTED_SYNTAX, s.span, "a measure in '%s' calls a procedure that writes through a slice argument", qg.proc_name)
        }
        for inv in n.invariants {
            if has_mut_call(qg.m, inv) {
                gate_err(&qg.g, .E_UNSUPPORTED_SYNTAX, inv.span, "an invariant in '%s' calls a procedure that writes through a slice argument", qg.proc_name)
            }
        }
    }
}

// What the Quint emitter cannot express. Everything else of the IR is translated.
// A refused allocation yields one E_INTERNAL diagnostic.
quint_gate :: proc(m: ^Module, allocator := context.allocator) -> []Diagnostic {
    x: Extraction_Gate
    out, temp := extraction_begin(&x, allocator)
    context.allocator, context.temp_allocator = out, temp
    diags := quint_diags(m)
    return refused_diags[:] if x.refused else diags
}

@(private = "file")
quint_diags :: proc(m: ^Module) -> []Diagnostic {
    qg := Quint_Gate{m = m}
    qg.g.backend = "Quint"
    qg.g.seen = make(map[string]bool)
    for &p in m.procs {
        if !p.valid {
            continue
        }
        qg.g.proc_name = p.name
        if p.is_recursive {
            switch {
            case p.rec_bound.kind == .None:
                gate_err(&qg.g, .E_QUINT_REQUIRES_BOUND, p.span,
                    "recursive procedure '%s' has no explicit bound: Quint has no recursion, so it is unrolled to a finite depth; add spec.bound(D) (D <= %d)", p.name, MAX_QUINT_REC_DEPTH)
            case p.rec_bound.limit > MAX_QUINT_REC_DEPTH:
                gate_err(&qg.g, .E_QUINT_BOUND_TOO_LARGE, p.span,
                    "recursive procedure '%s' is bounded by depth %d, more than the Quint limit %d", p.name, p.rec_bound.limit, MAX_QUINT_REC_DEPTH)
            }
            if p.decreases == nil {
                gate_err(&qg.g, .E_RECURSION_NO_MEASURE, p.span, "recursive procedure '%s' has no spec.decreases", p.name)
            }
        }
        walk_stmts(p.body, &qg, quint_expr_cb)
        visit_stmts(p.body, &qg, quint_stmt_cb)
    }
    delete(qg.g.seen)
    return qg.g.diags[:]
}

// ---------------------------------------------------------------- Lean

@(private = "file")
Lean_Gate :: struct {
    using g: Gate_State,
    m:       ^Module,
    p:       ^Proc_Decl,
}

@(private = "file")
Lean_Spec_Scan :: struct {
    lg:    ^Lean_Gate,
    exact: bool, // a measure (exact integers); otherwise an invariant (program arithmetic)
}

// What a spec expression may contain. eval.odin runs a measure in exact integer arithmetic and an invariant in
// wrapping arithmetic, and a procedure called from either inherits that mode; the extraction does not model
// the inheritance, so calls are refused. The exact bit operations have no Int counterpart here.
@(private = "file")
lean_spec_cb :: proc(e: ^Expr, data: rawptr) {
    sc := cast(^Lean_Spec_Scan)data
    lg := sc.lg
    #partial switch n in e.node {
    case Call:
        gate_err(&lg.g, .E_UNSUPPORTED_SYNTAX, e.span,
            "a call of '%s' inside a spec expression of '%s' is not supported by the Lean backend (the callee would run in the exact / wrapping arithmetic of the spec)", n.callee, lg.g.proc_name)
    case Binary:
        if sc.exact {
            #partial switch n.op {
            case .Bit_And, .Bit_Or, .Bit_Xor, .Bit_And_Not, .Shl, .Shr:
                gate_err(&lg.g, .E_UNSUPPORTED_SYNTAX, e.span, "a bitwise operation inside a measure of '%s' is not supported by the Lean backend", lg.g.proc_name)
            }
        }
    case Unary:
        if sc.exact && n.op == .Bit_Not {
            gate_err(&lg.g, .E_UNSUPPORTED_SYNTAX, e.span, "a bitwise operation inside a measure of '%s' is not supported by the Lean backend", lg.g.proc_name)
        }
    }
}

@(private = "file")
lean_expr_cb :: proc(e: ^Expr, data: rawptr) {
    lg := cast(^Lean_Gate)data
    if b, ok := e.node.(Binary); ok && (b.op == .And || b.op == .Or) && has_mut_call(lg.m, b.right) {
        gate_err(&lg.g, .E_UNSUPPORTED_SYNTAX, e.span,
            "a call that writes through a slice argument is the right operand of a short-circuit operator in '%s'; the Lean extraction cannot model the conditional write-back, hoist the call into its own statement", lg.g.proc_name)
    }
}

@(private = "file")
lean_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    lg := cast(^Lean_Gate)data
    n, ok := s.node.(For_Loop_Stmt)
    if !ok {
        return
    }
    if lg.p.is_recursive {
        gate_err(&lg.g, .E_UNSUPPORTED_SYNTAX, s.span,
            "loop in '%s', which is in a recursive group: the Lean extraction does not support loops inside recursive procedures yet", lg.g.proc_name)
    }
    if has_mut_call(lg.m, n.cond) {
        gate_err(&lg.g, .E_UNSUPPORTED_SYNTAX, s.span, "the condition of a loop in '%s' calls a procedure that writes through a slice argument; the Lean extraction cannot model it", lg.g.proc_name)
    }
    if n.decreases != nil {
        sc := Lean_Spec_Scan{lg, true}
        walk_expr(n.decreases, &sc, lean_spec_cb)
        if has_mut_call(lg.m, n.decreases) {
            gate_err(&lg.g, .E_UNSUPPORTED_SYNTAX, s.span, "a measure in '%s' calls a procedure that writes through a slice argument", lg.g.proc_name)
        }
    }
    for inv in n.invariants {
        sc := Lean_Spec_Scan{lg, false}
        walk_expr(inv, &sc, lean_spec_cb)
    }
}

// What the Lean emitter (emit_lean_adv.odin) does not translate. Everything else of the IR is translated;
// termination is proved by Lean from the measures, so no bound is required.
// A refused allocation yields one E_INTERNAL diagnostic.
lean_gate :: proc(m: ^Module, allocator := context.allocator) -> []Diagnostic {
    x: Extraction_Gate
    out, temp := extraction_begin(&x, allocator)
    context.allocator, context.temp_allocator = out, temp
    diags := lean_diags(m)
    return refused_diags[:] if x.refused else diags
}

@(private = "file")
lean_diags :: proc(m: ^Module) -> []Diagnostic {
    lg := Lean_Gate{m = m}
    lg.g.backend = "Lean"
    lg.g.seen = make(map[string]bool)
    for &p in m.procs {
        if !p.valid {
            continue
        }
        lg.p = &p
        lg.g.proc_name = p.name
        if p.is_recursive {
            if p.decreases == nil {
                gate_err(&lg.g, .E_RECURSION_NO_MEASURE, p.span, "recursive procedure '%s' has no spec.decreases", p.name)
            } else {
                sc := Lean_Spec_Scan{&lg, true}
                walk_expr(p.decreases, &sc, lean_spec_cb)
            }
        }
        walk_stmts(p.body, &lg, lean_expr_cb)
        visit_stmts(p.body, &lg, lean_stmt_cb)
    }
    delete(lg.g.seen)
    return lg.g.diags[:]
}
