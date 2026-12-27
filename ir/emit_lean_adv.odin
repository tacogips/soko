package ir

// Lean 4 backend for the advanced fragment: arrays, slices, loops, recursion, borrows, generic instances.
//
// A module that uses nothing beyond the core fragment is extracted by emit_lean.odin (byte-identical to the
// stage 7 goldens). Everything else comes here. Reference semantics: eval.odin. Translation:
//
//   * a fault is an `RavenFault` constructor named like the `Fault_Kind`; every procedure is total and returns
//     `Except RavenFault R`. R is the product `State × Result × (final value of every `^T` / `[]T` parameter
//     that the procedure writes)`, `Unit` when empty. A fault returns `.error`, so no write is ever visible
//     (the atomic rollback of eval.odin holds by construction).
//   * `[N]T` is `Vector T N`, `[]T` is `Array T`. Checked reads, writes and slicing go through the helpers
//     raven_vget / raven_vset / raven_aget / raven_aset / raven_slice, which return `.error .Index_OOB` or
//     `.error .Slice_OOB` exactly where eval.odin faults. A write through a slice or a borrowed place is the
//     functional update of the root variable (lens); a slice handed to a callee that writes through it is
//     spliced back (raven_splice_*) after the call.
//   * a loop is a standalone recursive function `<proc>__loop<k>` over the explicit loop state (every outer
//     local the loop reads, the written ones returned), with the iteration body in `<proc>__loop<k>_body`
//     (it reports `0` normal / continue, `1` break, `2` return). Termination is proved by Lean, never assumed:
//     `spec.bound(K)` counts a fuel `raven_rem` down from K (Bound_Exceeded at 0); a loop with only
//     `spec.decreases` recurses behind the checked guard `m' < m` (`termination_by` the measure), so an
//     unbounded loop needs no bound. Measures are exact integers (`<name>_measure : Except RavenFault Int`).
//   * a recursive procedure `f` is `f__w` (worker, `termination_by` its measure) behind the entry `f`; every
//     call inside the recursive group re-checks Measure_Negative, Measure_Not_Decreasing and, with
//     `spec.bound(D)`, Bound_Exceeded against the nesting depth `raven_d`, as exec_proc does.
//   * spec.invariant is evaluated for its faults; with `check_invariants` a false one is Invariant_Violation.
//     `<loop>_inv` states the invariant as a Prop for proofs.
//   * what is not translated is refused by lean_gate (backend_gate.odin) with a source-located diagnostic.

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"

@(private = "file")
Ctx_Kind :: enum u8 {
    Proc, // `return` returns the result of the procedure
    Body, // inside a loop body helper: `return` / `break` / `continue` become flow codes
    Post, // the post statements of a loop
}

@(private = "file")
LA :: struct {
    m:          ^Module,
    ns:         string,
    check_inv:  bool,
    b:          strings.Builder,
    ind:        int,
    diags:      [dynamic]Diagnostic,
    warns:      [dynamic]Diagnostic,
    tmp:        int,
    used:       map[string]bool,
    taken:      map[string]string,
    lproc:      map[string]string,
    ltype:      map[string]string,
    // current procedure
    p:          ^Proc_Decl,
    lnames:     map[int]string,
    declared:   map[int]bool,
    svar:       string,
    writes:     map[int]bool, // locals written anywhere in the procedure (and the out parameters)
    ctx:        Ctx_Kind,
    loop_no:    int,
    hv_out:     [dynamic]string, // names returned by the helper being emitted (state first)
    pending:    [dynamic]string, // finished helper definitions of the current procedure (inner ones first)
    exact:      bool, // spec expression: integers are exact mathematical Ints
    native:     bool, // invariant: checked arithmetic wraps
    anf:        bool, // every sub-expression is bound to a name in evaluation order
    in_scc:     bool, // the current procedure is in a recursive group
    has_depth:  bool, // ... whose group has spec.bound
}

@(private = "file")
la_diag :: proc(q: ^LA, code: Diag_Code, span: Source_Span, format: string, args: ..any) {
    append(&q.diags, Diagnostic{code, span, fmt.aprintf(format, ..args)})
}

@(private = "file")
w :: proc(q: ^LA, format: string, args: ..any) {
    for _ in 0 ..< q.ind {
        strings.write_string(&q.b, "  ")
    }
    fmt.sbprintf(&q.b, format, ..args)
    strings.write_byte(&q.b, '\n')
}

@(private = "file")
wr :: proc(q: ^LA, text: string) {
    for _ in 0 ..< q.ind {
        strings.write_string(&q.b, "  ")
    }
    strings.write_string(&q.b, text)
    strings.write_byte(&q.b, '\n')
}

@(private = "file")
fresh :: proc(q: ^LA, prefix: string) -> string {
    q.tmp += 1
    return fmt.aprintf("%s%d", prefix, q.tmp)
}

// ---------------------------------------------------------------- types, literals, tuples

@(private = "file")
la_ty :: proc(q: ^LA, t: Type) -> string {
    #partial switch t.kind {
    case .Bool:          return "Bool"
    case .Int:           return kind_type(t.int_kind)
    case .Enum, .Struct: return q.ltype[t.name]
    case .Array:         return fmt.aprintf("(Vector %s %d)", la_ty(q, t.elem^), t.array_len)
    case .Slice:         return fmt.aprintf("(Array %s)", la_ty(q, t.elem^))
    }
    return "Int"
}

@(private = "file")
la_int_lit :: proc(v: i128) -> string {
    if v < 0 {
        return fmt.aprintf("(-%d : Int)", -v)
    }
    return fmt.aprintf("(%d : Int)", v)
}

@(private = "file")
la_typed_lit :: proc(k: Int_Kind, v: i128) -> string {
    return fmt.aprintf("(%d : %s)", v, kind_type(k))
}

@(private = "file")
la_enum_ctor :: proc(q: ^LA, enum_name, member: string) -> string {
    return fmt.aprintf("%s.%s", q.ltype[enum_name], lval(member))
}

@(private = "file")
la_ctor_for_value :: proc(q: ^LA, t: Type, v: i128) -> (string, bool) {
    ed := find_enum(q.m, t.name)
    if ed == nil {
        return "", false
    }
    for mem in ed.members {
        if mem.value == v {
            return la_enum_ctor(q, t.name, mem.name), true
        }
    }
    return "", false
}

// the mathematical value of an operand as an Int
@(private = "file")
la_to_int :: proc(q: ^LA, t: Type, v: string) -> string {
    #partial switch t.kind {
    case .Bool: return fmt.aprintf("(if %s then (1 : Int) else 0)", v)
    case .Int:
        if int_signed(t.int_kind) {
            return fmt.aprintf("%s.toInt", v)
        }
        return fmt.aprintf("(%s.toNat : Int)", v)
    case .Enum:
        return fmt.aprintf("(%s.value %s)", q.ltype[t.name], v)
    }
    return v
}

La_Part_Kind :: enum u8 {
    State,
    Ret,
    Out,
}

La_Part :: struct {
    kind: La_Part_Kind,
    idx:  int, // Out: the parameter
    ty:   string,
}

// The components of the result of a procedure, in order.
@(private = "file")
la_parts :: proc(q: ^LA, p: ^Proc_Decl) -> []La_Part {
    out := make([dynamic]La_Part)
    if p.kind == .State_Update {
        append(&out, La_Part{.State, -1, q.ltype[p.state_type]})
    }
    if p.has_result {
        append(&out, La_Part{.Ret, -1, la_ty(q, p.result)})
    }
    for mode, i in p.param_modes {
        if mode == .Mut_Ptr || mode == .Mut_Slice {
            append(&out, La_Part{.Out, i, la_ty(q, p.locals[i].type)})
        }
    }
    return out[:]
}

@(private = "file")
la_tuple_type :: proc(tys: []string) -> string {
    switch len(tys) {
    case 0: return "Unit"
    case 1: return tys[0]
    }
    return fmt.aprintf("(%s)", strings.join(tys, " × "))
}

la_tuple_term :: proc(items: []string) -> string {
    switch len(items) {
    case 0: return "()"
    case 1: return items[0]
    }
    return fmt.aprintf("(%s)", strings.join(items, ", "))
}

// component j of an n-tuple bound to the name t
@(private = "file")
la_proj :: proc(t: string, j, n: int) -> string {
    if n == 1 {
        return t
    }
    s := t
    for _ in 0 ..< j {
        s = fmt.aprintf("%s.2", s)
    }
    if j < n - 1 {
        s = fmt.aprintf("%s.1", s)
    }
    return s
}

@(private = "file")
la_part_index :: proc(parts: []La_Part, kind: La_Part_Kind, idx: int) -> int {
    for p, i in parts {
        if p.kind == kind && (kind != .Out || p.idx == idx) {
            return i
        }
    }
    return -1
}

// ---------------------------------------------------------------- Ev machinery

@(private = "file")
Ev :: struct {
    c: string, // Lean term, delimited
    f: bool,   // true: `c` is an `Except RavenFault T`
}

@(private = "file")
la_seq :: proc(q: ^LA, parts: []Ev) -> (vars: []string, prefix: string, ok: bool) {
    err: runtime.Allocator_Error
    vars, err = make([]string, len(parts))
    if err != nil {
        return nil, "", false
    }
    sb: strings.Builder
    for p, i in parts {
        if p.f {
            vars[i] = fresh(q, "x")
            fmt.sbprintf(&sb, "let %s ← %s; ", vars[i], p.c)
        } else {
            vars[i] = p.c
        }
    }
    return vars, strings.to_string(sb), true
}

@(private = "file")
la_finish :: proc(prefix: string, r: Ev) -> Ev {
    if prefix == "" {
        return r
    }
    if r.f {
        return {fmt.aprintf("(do %s%s)", prefix, r.c), true}
    }
    return {fmt.aprintf("(do %spure %s)", prefix, r.c), true}
}

// name an expression for a statement; a faulty one is bound with `←`
@(private = "file")
la_bound :: proc(q: ^LA, ev: Ev) -> string {
    if !ev.f {
        return ev.c
    }
    t := fresh(q, "t")
    w(q, "let %s ← %s", t, ev.c)
    return t
}

// always introduces a name
@(private = "file")
la_named :: proc(q: ^LA, ev: Ev) -> string {
    t := fresh(q, "t")
    if ev.f {
        w(q, "let %s ← %s", t, ev.c)
    } else {
        w(q, "let %s := %s", t, ev.c)
    }
    return t
}

@(private = "file")
la_literal_int :: proc(e: ^Expr) -> (i128, bool) {
    if n, ok := e.node.(Int_Lit); ok {
        return n.value, true
    }
    if n, ok := e.node.(Const_Ref); ok {
        return n.value, true
    }
    return 0, false
}

@(private = "file")
la_use :: proc(q: ^LA, name: string) -> string {
    q.used[name] = true
    return name
}

@(private = "file")
la_helper :: proc(q: ^LA, op: string, k: Int_Kind) -> string {
    name := fmt.aprintf("raven_%s_%s", op, int_name(k))
    q.used[name] = true
    switch op {
    case "add", "sub", "mul", "div", "rem", "wrapx":
        q.used[fmt.aprintf("raven_ofint_%s", int_name(k))] = true
    case "shl", "shr":
        q.used[fmt.aprintf("raven_%s_raw_%s", op, int_name(k))] = true
        q.used[fmt.aprintf("raven_ofint_%s", int_name(k))] = true
    case "shl_raw", "shr_raw":
        q.used[fmt.aprintf("raven_ofint_%s", int_name(k))] = true
    }
    return name
}

// ---------------------------------------------------------------- scans

@(private = "file")
La_Scan :: struct {
    q:      ^LA,
    refs:   map[int]bool, // locals mentioned
    decls:  map[int]bool, // locals declared by a Local_Decl
    writes: map[int]bool, // locals written
    state:  bool,         // the state is written
}

@(private = "file")
la_view_root :: proc(e: ^Expr) -> int {
    if e == nil {
        return -1
    }
    #partial switch n in e.node {
    case Local_Ref:   return n.id
    case Field_Read:  return la_view_root(n.base)
    case Index_Read:  return la_view_root(n.base)
    case Slice_Expr:  return la_view_root(n.base)
    }
    return -1
}

@(private = "file")
la_mut_slice_param :: proc(callee: ^Proc_Decl, i: int) -> bool {
    return callee != nil && i < callee.param_count && callee.locals[i].type.kind == .Slice && callee.locals[i].mutates
}

@(private = "file")
la_scan_args :: proc(sc: ^La_Scan, callee_name: string, args: []^Expr) {
    callee := find_proc(sc.q.m, callee_name)
    for a, i in args {
        if la_mut_slice_param(callee, i) {
            if id := la_view_root(a); id >= 0 {
                sc.writes[id] = true
                sc.refs[id] = true
            }
        }
    }
}

@(private = "file")
la_scan_expr_cb :: proc(e: ^Expr, data: rawptr) {
    sc := cast(^La_Scan)data
    #partial switch n in e.node {
    case Local_Ref:
        sc.refs[n.id] = true
    case Call:
        la_scan_args(sc, n.callee, n.args)
    }
}

@(private = "file")
la_scan_place :: proc(sc: ^La_Scan, p: Place) {
    if p.root == .Local {
        sc.refs[p.local] = true
        sc.writes[p.local] = true
    } else {
        sc.state = true
    }
}

@(private = "file")
la_scan_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    sc := cast(^La_Scan)data
    #partial switch n in s.node {
    case Local_Decl:
        sc.decls[n.local] = true
        sc.refs[n.local] = true
    case Assign:
        la_scan_place(sc, n.target)
    case Update_Call:
        sc.state = true
        if n.dest >= 0 {
            sc.refs[n.dest] = true
            sc.writes[n.dest] = true
        }
        la_scan_args(sc, n.callee, n.args)
    case Call_Stmt:
        la_scan_args(sc, n.callee, n.args)
    case Borrow_Call:
        if n.dest >= 0 {
            sc.refs[n.dest] = true
            sc.writes[n.dest] = true
        }
        if n.has_state {
            la_scan_place(sc, n.state)
        }
        callee := find_proc(sc.q.m, n.callee)
        for a, i in n.args {
            if a.is_borrow {
                la_scan_place(sc, a.place)
            } else if la_mut_slice_param(callee, i) {
                if id := la_view_root(a.value); id >= 0 {
                    sc.writes[id] = true
                    sc.refs[id] = true
                }
            }
        }
    case Borrow_Writeback:
        sc.refs[n.local] = true
        la_scan_place(sc, n.target)
    }
}

@(private = "file")
la_scan :: proc(q: ^LA, stmts: []^Stmt, exprs: []^Expr) -> La_Scan {
    sc := La_Scan{q = q}
    walk_stmts(stmts, &sc, la_scan_expr_cb)
    visit_stmts(stmts, &sc, la_scan_stmt_cb)
    for e in exprs {
        walk_expr(e, &sc, la_scan_expr_cb)
    }
    return sc
}

// ---------------------------------------------------------------- expressions

@(private = "file")
la_same_scc :: proc(q: ^LA, callee: ^Proc_Decl) -> bool {
    return q.p.is_recursive && callee.is_recursive && callee.scc_id == q.p.scc_id
}

@(private = "file")
la_aux :: proc(q: ^LA, p: ^Proc_Decl, suffix: string) -> string {
    return fmt.aprintf("%s__%s", q.lproc[p.name], suffix)
}

// The monadic term that calls `callee` with the (already evaluated, pure) argument texts: the state first
// for a state-update callee. Inside a recursive group it is the checked call of the worker.
@(private = "file")
la_call_term :: proc(q: ^LA, callee: ^Proc_Decl, texts: []string) -> string {
    joined := strings.join(texts, " ")
    sp := " " if len(texts) > 0 else ""
    if !la_same_scc(q, callee) {
        return fmt.aprintf("(_root_.%s.%s%s%s)", q.ns, q.lproc[callee.name], sp, joined)
    }
    mv := fresh(q, "x")
    h := "h"
    worker := la_aux(q, callee, "w")
    call := ""
    if callee.rec_bound.kind != .None {
        call = fmt.aprintf("(if raven_d ≥ %d then throw RavenFault.Bound_Exceeded else %s (raven_d + 1)%s%s)",
            callee.rec_bound.limit, worker, sp, joined)
    } else {
        call = fmt.aprintf("(%s%s%s)", worker, sp, joined)
    }
    return fmt.aprintf("(do let %s ← %s%s%s; if %s < 0 then throw RavenFault.Measure_Negative else if %s : %s%s%s < raven_mc then %s else throw RavenFault.Measure_Not_Decreasing)",
        mv, la_aux(q, callee, "measure"), sp, joined, mv, h, la_aux(q, callee, "m"), sp, joined, call)
}

@(private = "file")
la_kid :: proc(q: ^LA, e: ^Expr) -> Ev {
    ev := la_expr(q, e)
    if q.anf {
        t := la_named(q, ev)
        return {t, false}
    }
    return ev
}

// an integer valued operand as an Int term (an exact expression already is one)
@(private = "file")
la_expr_int :: proc(q: ^LA, e: ^Expr) -> Ev {
    ev := la_kid(q, e)
    if q.exact || e.type.kind != .Int {
        return ev
    }
    vars, prefix, seq_ok := la_seq(q, {ev})
    if !seq_ok {
        return {}
    }
    return la_finish(prefix, {la_to_int(q, e.type, vars[0]), false})
}

// leaf results of exact expressions are converted to Int
@(private = "file")
la_xint :: proc(q: ^LA, e: ^Expr, ev: Ev) -> Ev {
    if !q.exact || (e.type.kind != .Int && e.type.kind != .Enum) {
        return ev
    }
    vars, prefix, seq_ok := la_seq(q, {ev})
    if !seq_ok {
        return {}
    }
    return la_finish(prefix, {la_to_int(q, e.type, vars[0]), false})
}

// Evaluate a statement level expression: sub-expressions are bound in order when a call writes through a
// slice argument (its write-back must be visible to the operands after it).
@(private = "file")
la_eval :: proc(q: ^LA, e: ^Expr) -> Ev {
    saved := q.anf
    q.anf = has_mut_call(q.m, e)
    defer q.anf = saved
    return la_expr(q, e)
}

@(private = "file")
la_eval_spec :: proc(q: ^LA, e: ^Expr, exact: bool) -> Ev {
    sx, sn, sa := q.exact, q.native, q.anf
    q.exact, q.native, q.anf = exact, !exact, false
    defer q.exact, q.native, q.anf = sx, sn, sa
    return la_expr(q, e)
}

// the argument text for parameter `i` of `callee` given the argument expression's type
@(private = "file")
la_coerce :: proc(text: string, from, to: Type) -> string {
    if to.kind == .Slice && from.kind == .Array {
        return fmt.aprintf("(%s).toArray", text)
    }
    return text
}

@(private = "file")
la_expr :: proc(q: ^LA, e: ^Expr) -> Ev {
    switch n in e.node {
    case Int_Lit:
        if q.exact && (e.type.kind == .Int || e.type.kind == .Enum) {
            return {la_int_lit(n.value), false}
        }
        if e.type.kind == .Enum {
            if s, ok := la_ctor_for_value(q, e.type, n.value); ok {
                return {s, false}
            }
        }
        if e.type.kind == .Int {
            return {la_typed_lit(e.type.int_kind, n.value), false}
        }
        return {la_int_lit(n.value), false}
    case Bool_Lit:
        return {"true" if n.value else "false", false}
    case Enum_Lit:
        if q.exact {
            return {la_int_lit(n.value), false}
        }
        return {la_enum_ctor(q, n.enum_name, n.member), false}
    case Const_Ref:
        #partial switch e.type.kind {
        case .Bool:
            return {"true" if n.value != 0 else "false", false}
        case .Enum:
            if !q.exact {
                if s, ok := la_ctor_for_value(q, e.type, n.value); ok {
                    return {s, false}
                }
            }
        case .Int:
            if !q.exact {
                return {la_typed_lit(e.type.int_kind, n.value), false}
            }
        }
        return {la_int_lit(n.value), false}
    case Local_Ref:
        return la_xint(q, e, {q.lnames[n.id], false})
    case State_Read:
        return {q.svar, false}
    case Field_Read:
        base := la_kid(q, n.base)
        vars, prefix, seq_ok := la_seq(q, {base})
        if !seq_ok {
            return {}
        }
        return la_xint(q, e, la_finish(prefix, {fmt.aprintf("%s.%s", vars[0], lval(n.field)), false}))
    case Unary:
        return la_unary(q, e, n)
    case Binary:
        return la_binary(q, e, n)
    case Cast:
        x := la_kid(q, n.operand)
        vars, prefix, seq_ok := la_seq(q, {x})
        if !seq_ok {
            return {}
        }
        k := e.type.int_kind
        if q.exact {
            // the operand is an exact Int already; a conversion wraps it into the target type
            return la_finish(prefix, {fmt.aprintf("(%s %s)", la_helper(q, "wrapx", k), vars[0]), false})
        }
        src := n.operand.type
        if src.kind == .Int && src.int_kind == k {
            return la_finish(prefix, {vars[0], false})
        }
        return la_finish(prefix, {fmt.aprintf("(%s %s)", la_helper(q, "ofint", k), la_to_int(q, src, vars[0])), false})
    case Call:
        return la_call_expr(q, e, n)
    case Builtin_Call:
        parts, parts_err := make([]Ev, len(n.args))
        if parts_err != nil {
            return {}
        }
        for a, i in n.args {
            parts[i] = la_kid(q, a)
        }
        vars, prefix, seq_ok := la_seq(q, parts)
        if !seq_ok {
            return {}
        }
        switch n.builtin {
        case .Min:
            q.used["raven_min"] = true
            return la_finish(prefix, {fmt.aprintf("(raven_min %s %s)", vars[0], vars[1]), false})
        case .Max:
            q.used["raven_max"] = true
            return la_finish(prefix, {fmt.aprintf("(raven_max %s %s)", vars[0], vars[1]), false})
        case .Clamp:
            q.used["raven_min"] = true
            q.used["raven_max"] = true
            return la_finish(prefix, {fmt.aprintf("(raven_min (raven_max %s %s) %s)", vars[0], vars[1], vars[2]), false})
        }
    case Struct_Lit:
        // the values are evaluated in source order (eval.odin)
        parts, parts_err := make([]Ev, len(n.fields))
        if parts_err != nil {
            return {}
        }
        for k in 0 ..< len(n.fields) {
            i := n.order[k] if n.order != nil else k
            parts[k] = la_kid(q, n.fields[i].value)
        }
        vars, prefix, seq_ok := la_seq(q, parts)
        if !seq_ok {
            return {}
        }
        by_field, by_field_err := make([]string, len(n.fields))
        if by_field_err != nil {
            return {}
        }
        for k in 0 ..< len(n.fields) {
            i := n.order[k] if n.order != nil else k
            by_field[i] = vars[k]
        }
        sb: strings.Builder
        strings.write_string(&sb, "({ ")
        for fi, i in n.fields {
            if i > 0 {
                strings.write_string(&sb, ", ")
            }
            fmt.sbprintf(&sb, "%s := %s", lval(fi.name), by_field[i])
        }
        fmt.sbprintf(&sb, " }} : %s)", q.ltype[e.type.name])
        return la_finish(prefix, {strings.to_string(sb), false})
    case Array_Lit:
        parts, parts_err := make([]Ev, len(n.elems))
        if parts_err != nil {
            return {}
        }
        for el, i in n.elems {
            parts[i] = la_kid(q, el)
        }
        vars, prefix, seq_ok := la_seq(q, parts)
        if !seq_ok {
            return {}
        }
        return la_finish(prefix, {fmt.aprintf("(#v[%s] : %s)", strings.join(vars, ", "), la_ty(q, e.type)), false})
    case Index_Read:
        base := la_kid(q, n.base)
        idx := la_expr_int(q, n.index)
        vars, prefix, seq_ok := la_seq(q, {base, idx})
        if !seq_ok {
            return {}
        }
        get := la_use(q, "raven_vget" if n.base.type.kind == .Array else "raven_aget")
        return la_xint(q, e, la_finish(prefix, {fmt.aprintf("(%s %s %s)", get, vars[0], vars[1]), true}))
    case Slice_Expr:
        base := la_kid(q, n.base)
        lo, hi: Ev
        parts := make([dynamic]Ev)
        append(&parts, base)
        if n.low != nil {
            lo = la_expr_int(q, n.low)
            append(&parts, lo)
        }
        if n.high != nil {
            hi = la_expr_int(q, n.high)
            append(&parts, hi)
        }
        vars, prefix, seq_ok := la_seq(q, parts[:])
        // a refused append left a bound out
        if !seq_ok || len(vars) != 1 + int(n.low != nil) + int(n.high != nil) {
            return {}
        }
        arr := vars[0]
        if n.base.type.kind == .Array {
            arr = fmt.aprintf("(%s).toArray", vars[0])
        }
        k := 1
        lo_t := "(0 : Int)"
        if n.low != nil {
            lo_t = vars[k]
            k += 1
        }
        hi_t := fmt.aprintf("(%s.size : Int)", vars[0])
        if n.high != nil {
            hi_t = vars[k]
        }
        return la_finish(prefix, {fmt.aprintf("(%s %s %s %s)", la_use(q, "raven_slice"), arr, lo_t, hi_t), true})
    case Len_Expr:
        base := la_kid(q, n.operand)
        vars, prefix, seq_ok := la_seq(q, {base})
        if !seq_ok {
            return {}
        }
        name := fmt.aprintf("raven_len_%s", int_name(e.type.int_kind))
        q.used[name] = true
        return la_xint(q, e, la_finish(prefix, {fmt.aprintf("(%s %s.size)", name, vars[0]), true}))
    }
    return {"(0 : Int)", false}
}

@(private = "file")
la_unary :: proc(q: ^LA, e: ^Expr, n: Unary) -> Ev {
    x := la_kid(q, n.operand)
    vars, prefix, seq_ok := la_seq(q, {x})
    if !seq_ok {
        return {}
    }
    v := vars[0]
    switch n.op {
    case .Not:
        return la_finish(prefix, {fmt.aprintf("(!%s)", v), false})
    case .Bit_Not:
        if q.exact {
            la_diag(q, .E_INTERNAL, e.span, "bitwise complement in a measure reached the Lean emitter")
        }
        return la_finish(prefix, {fmt.aprintf("(~~~%s)", v), false})
    case .Neg:
        k := e.type.int_kind
        if q.exact {
            return la_finish(prefix, {fmt.aprintf("(-%s)", v), false})
        }
        if n.mode == .Checked && !q.native {
            return la_finish(prefix, {fmt.aprintf("(%s %s %s)", la_helper(q, "sub", k), la_typed_lit(k, 0), v), true})
        }
        return la_finish(prefix, {fmt.aprintf("(%s - %s)", la_typed_lit(k, 0), v), false})
    }
    return la_finish(prefix, {v, false})
}

@(private = "file")
la_binary :: proc(q: ^LA, e: ^Expr, n: Binary) -> Ev {
    return la_binary_impl(q, e, n)
}

@(private = "file")
la_binary_impl :: proc(q: ^LA, e: ^Expr, n: Binary) -> Ev {
    k := e.type.int_kind
    // short circuit: the right operand is only evaluated when the left one does not decide
    if n.op == .And || n.op == .Or {
        l := la_kid(q, n.left)
        saved := q.anf
        q.anf = false
        r := la_expr(q, n.right)
        q.anf = saved
        vars, prefix, seq_ok := la_seq(q, {l})
        if !seq_ok {
            return {}
        }
        if !r.f {
            op := "&&" if n.op == .And else "||"
            return la_finish(prefix, {fmt.aprintf("(%s %s %s)", vars[0], op, r.c), false})
        }
        if n.op == .And {
            return la_finish(prefix, {fmt.aprintf("(if %s then %s else pure false)", vars[0], r.c), true})
        }
        return la_finish(prefix, {fmt.aprintf("(if %s then pure true else %s)", vars[0], r.c), true})
    }
    cmp := n.op == .Eq || n.op == .Ne || n.op == .Lt || n.op == .Le || n.op == .Gt || n.op == .Ge
    // operand kind: typed values, except in exact mode (Int) and for comparisons of enums (their value)
    operand :: proc(q: ^LA, x: ^Expr, enum_value: bool) -> Ev {
        if enum_value && x.type.kind == .Enum && !q.exact {
            return la_expr_int(q, x)
        }
        return la_kid(q, x)
    }
    ord := cmp && n.op != .Eq && n.op != .Ne
    l := operand(q, n.left, ord)
    r := operand(q, n.right, ord)
    vars, prefix, seq_ok := la_seq(q, {l, r})
    if !seq_ok {
        return {}
    }
    a, b := vars[0], vars[1]
    switch n.op {
    case .And, .Or:
    case .Eq: return la_finish(prefix, {fmt.aprintf("(decide (%s = %s))", a, b), false})
    case .Ne: return la_finish(prefix, {fmt.aprintf("(decide (%s ≠ %s))", a, b), false})
    case .Lt: return la_finish(prefix, {fmt.aprintf("(decide (%s < %s))", a, b), false})
    case .Le: return la_finish(prefix, {fmt.aprintf("(decide (%s ≤ %s))", a, b), false})
    case .Gt: return la_finish(prefix, {fmt.aprintf("(decide (%s > %s))", a, b), false})
    case .Ge: return la_finish(prefix, {fmt.aprintf("(decide (%s ≥ %s))", a, b), false})
    case .Add, .Sub, .Mul:
        op, name := "+", "add"
        if n.op == .Sub { op, name = "-", "sub" }
        if n.op == .Mul { op, name = "*", "mul" }
        if q.exact {
            if n.op == .Mul {
                return la_finish(prefix, {fmt.aprintf("(%s %s %s)", la_use(q, "raven_xmul"), a, b), true})
            }
            return la_finish(prefix, {fmt.aprintf("(%s %s %s)", a, op, b), false})
        }
        if n.mode == .Checked && !q.native {
            return la_finish(prefix, {fmt.aprintf("(%s %s %s)", la_helper(q, name, k), a, b), true})
        }
        return la_finish(prefix, {fmt.aprintf("(%s %s %s)", a, op, b), false})
    case .Div, .Rem:
        name := "div" if n.op == .Div else "rem"
        if q.exact {
            fn := la_use(q, "raven_xdiv" if n.op == .Div else "raven_xrem")
            return la_finish(prefix, {fmt.aprintf("(%s %v %s %s %s)", fn, int_signed(k), la_int_lit(int_min(k)), a, b), true})
        }
        lit, is_lit := la_literal_int(n.right)
        if is_lit && lit == 0 {
            append(&q.warns, Diagnostic{.W_ALWAYS_FAULTS, e.span, "division by the literal 0 always faults"})
        }
        if !kernel_can_elide_div(k, is_lit, lit) {
            return la_finish(prefix, {fmt.aprintf("(%s %s %s)", la_helper(q, name, k), a, b), true})
        }
        // a literal divisor that is neither 0 nor -1 cannot fault
        if !int_signed(k) {
            return la_finish(prefix, {fmt.aprintf("(%s %s %s)", a, "/" if n.op == .Div else "%", b), false})
        }
        fn := "Int.tdiv" if n.op == .Div else "Int.tmod"
        return la_finish(prefix, {fmt.aprintf("(%s (%s %s %s))", la_helper(q, "ofint", k), fn, la_to_int(q, n.left.type, a), la_int_lit(lit)), false})
    case .Bit_And, .Bit_Or, .Bit_Xor, .Bit_And_Not, .Shl, .Shr:
        if q.exact {
            la_diag(q, .E_INTERNAL, e.span, "a bitwise operation in a measure reached the Lean emitter")
            return {"(0 : Int)", false}
        }
        switch n.op {
        case .Bit_And:     return la_finish(prefix, {fmt.aprintf("(%s &&& %s)", a, b), false})
        case .Bit_Or:      return la_finish(prefix, {fmt.aprintf("(%s ||| %s)", a, b), false})
        case .Bit_Xor:     return la_finish(prefix, {fmt.aprintf("(%s ^^^ %s)", a, b), false})
        case .Bit_And_Not: return la_finish(prefix, {fmt.aprintf("(%s &&& ~~~%s)", a, b), false})
        case .Shl, .Shr:
            name := "shl" if n.op == .Shl else "shr"
            cnt := la_to_int(q, n.right.type, b)
            if c, ok := la_literal_int(n.right); kernel_can_elide_shift(k, ok, c) {
                return la_finish(prefix, {fmt.aprintf("(%s %s %d)", la_helper(q, strings.concatenate({name, "_raw"}), k), a, c), false})
            }
            if c, ok := la_literal_int(n.right); ok {
                append(&q.warns, Diagnostic{.W_ALWAYS_FAULTS, e.span, fmt.aprintf("shift by the literal %d always faults", c)})
            }
            return la_finish(prefix, {fmt.aprintf("(%s %s %s)", la_helper(q, name, k), a, cnt), true})
        case .Add, .Sub, .Mul, .Div, .Rem, .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .And, .Or:
        }
    }
    return {"(0 : Int)", false}
}

// ---------------------------------------------------------------- places

@(private = "file")
La_Step_Kind :: enum u8 {
    Field,
    Index,
    Range,
}

@(private = "file")
La_Step :: struct {
    kind:  La_Step_Kind,
    field: string,
    a, b:  string, // Index: the frozen index; Range: the frozen bounds
    cont:  Type,   // the container (a struct, an array or a slice) the step selects from
}

@(private = "file")
La_Place :: struct {
    root:  string, // the variable holding the root
    steps: [dynamic]La_Step,
    value: string, // read of the place at the moment it was resolved
    type:  Type,
}

@(private = "file")
la_place_root :: proc(q: ^LA, root: Place_Root, local: int) -> La_Place {
    rp: La_Place
    switch root {
    case .State:
        rp.root = q.svar
        rp.type = Type{kind = .Struct, name = q.p.state_type}
    case .Local:
        rp.root = q.lnames[local]
        rp.type = q.p.locals[local].type
    }
    rp.value = rp.root
    return rp
}

@(private = "file")
la_push_field :: proc(q: ^LA, rp: ^La_Place, name: string) {
    append(&rp.steps, La_Step{kind = .Field, field = name, cont = rp.type})
    sd := find_struct(q.m, rp.type.name)
    rp.type = sd.fields[struct_field_index(sd, name)].type
    rp.value = fmt.aprintf("%s.%s", rp.value, lval(name))
}

// the index is evaluated, then the access is checked (Index_OOB) exactly as resolve_place does
@(private = "file")
la_push_index :: proc(q: ^LA, rp: ^La_Place, ie: Ev) {
    ia := la_named(q, ie)
    get := la_use(q, "raven_vget" if rp.type.kind == .Array else "raven_aget")
    t := fresh(q, "t")
    w(q, "let %s ← %s %s %s", t, get, rp.value, ia)
    append(&rp.steps, La_Step{kind = .Index, a = ia, cont = rp.type})
    rp.type = rp.type.elem^
    rp.value = t
}

@(private = "file")
la_push_range :: proc(q: ^LA, rp: ^La_Place, lo, hi: Ev) {
    la := la_named(q, lo)
    ha := la_named(q, hi)
    arr := rp.value
    if rp.type.kind == .Array {
        arr = fmt.aprintf("(%s).toArray", rp.value)
    }
    t := fresh(q, "t")
    w(q, "let %s ← %s %s %s %s", t, la_use(q, "raven_slice"), arr, la, ha)
    append(&rp.steps, La_Step{kind = .Range, a = la, b = ha, cont = rp.type})
    rp.type = type_slice(rp.type.elem^)
    rp.value = t
}

@(private = "file")
la_resolve_place :: proc(q: ^LA, p: Place) -> La_Place {
    rp := la_place_root(q, p.root, p.local)
    for st in p.path {
        switch st.kind {
        case .Field:
            la_push_field(q, &rp, st.field)
        case .Index:
            la_push_index(q, &rp, la_expr_int(q, st.index))
        }
    }
    return rp
}

// The place an array / slice valued expression denotes (a variable, field, element or sub-slice of one);
// ok is false for a temporary.
@(private = "file")
la_view_of :: proc(q: ^LA, e: ^Expr) -> (rp: La_Place, ok: bool) {
    #partial switch n in e.node {
    case Local_Ref:
        return la_place_root(q, .Local, n.id), true
    case State_Read:
        return la_place_root(q, .State, 0), true
    case Field_Read:
        rp, ok = la_view_of(q, n.base)
        if ok {
            la_push_field(q, &rp, n.field)
        }
        return
    case Index_Read:
        rp, ok = la_view_of(q, n.base)
        if ok {
            la_push_index(q, &rp, la_expr_int(q, n.index))
        }
        return
    case Slice_Expr:
        rp, ok = la_view_of(q, n.base)
        if ok {
            lo := Ev{"(0 : Int)", false}
            if n.low != nil {
                lo = la_expr_int(q, n.low)
            }
            hi := Ev{fmt.aprintf("(%s.size : Int)", rp.value), false}
            if n.high != nil {
                hi = la_expr_int(q, n.high)
            }
            la_push_range(q, &rp, lo, hi)
        }
        return
    }
    return {}, false
}

// New text of `base` after writing v at the end of steps[k:]. Indices are the frozen ones; the containers
// on the way are read again, so a write that happened in between is kept.
@(private = "file")
la_lens :: proc(q: ^LA, base: string, steps: []La_Step, v: string) -> string {
    if len(steps) == 0 {
        return v
    }
    s := steps[0]
    rest := steps[1:]
    switch s.kind {
    case .Field:
        inner := la_lens(q, fmt.aprintf("%s.%s", base, lval(s.field)), rest, v)
        return fmt.aprintf("{{ %s with %s := %s }}", base, lval(s.field), inner)
    case .Index:
        inner := v
        get, set := "raven_vget", "raven_vset"
        if s.cont.kind == .Slice {
            get, set = "raven_aget", "raven_aset"
        }
        q.used[get] = true
        q.used[set] = true
        if len(rest) > 0 {
            inner = la_lens(q, fmt.aprintf("(← %s %s %s)", get, base, s.a), rest, v)
        }
        return fmt.aprintf("(← %s %s %s %s)", set, base, s.a, inner)
    case .Range:
        inner := v
        arr := base
        if s.cont.kind == .Array {
            arr = fmt.aprintf("(%s).toArray", base)
        }
        if len(rest) > 0 {
            inner = la_lens(q, fmt.aprintf("(← %s %s %s %s)", la_use(q, "raven_slice"), arr, s.a, s.b), rest, v)
        }
        if s.cont.kind == .Array {
            return fmt.aprintf("(%s %s %s %s %s)", la_use(q, "raven_splice_v"), base, s.a, s.b, inner)
        }
        return fmt.aprintf("(%s %s %s %s %s)", la_use(q, "raven_splice_a"), base, s.a, s.b, inner)
    }
    return v
}

// root := lens(root, steps, v); `v` has the type of the place, or is an Array for a place of array type
// that a slice parameter wrote back (raven_ofarray).
@(private = "file")
la_write_place :: proc(q: ^LA, rp: La_Place, v: string, v_is_slice: bool) {
    val := v
    if v_is_slice && rp.type.kind == .Array {
        val = fmt.aprintf("(%s %s %s)", la_use(q, "raven_ofarray"), v, rp.value)
    }
    w(q, "%s := %s", rp.root, la_lens(q, rp.root, rp.steps[:], val))
}

// ---------------------------------------------------------------- calls

@(private = "file")
La_Arg :: struct {
    is_borrow: bool,
    value:     ^Expr,
    place:     Place,
}

@(private = "file")
La_Wb :: struct {
    rp:   La_Place,
    part: int,
    slice_out: bool, // the callee's final value is a slice (its parameter type)
}

// `callee(args)`, with `state_place` the borrowed state of a state-update callee (or the current state when
// `implicit_state`). Arguments and borrowed places are resolved in order, the call is bound to a name (returned,
// a tuple of La_Part shape), then the final values of the borrows are written back. Only reached on success,
// so a faulting call leaves every variable alone.
@(private = "file")
la_emit_call :: proc(q: ^LA, callee: ^Proc_Decl, args: []La_Arg, state_place: ^Place, implicit_state: bool) -> string {
    parts := la_parts(q, callee)
    texts := make([dynamic]string)
    wbs := make([dynamic]La_Wb)
    state_part := la_part_index(parts, .State, 0)
    if state_place != nil {
        rp := la_resolve_place(q, state_place^)
        append(&texts, rp.value)
        append(&wbs, La_Wb{rp, state_part, false})
    } else if implicit_state {
        append(&texts, q.svar)
    }
    for a, i in args {
        if a.is_borrow {
            rp := la_resolve_place(q, a.place)
            append(&texts, rp.value)
            append(&wbs, La_Wb{rp, la_part_index(parts, .Out, i), false})
            continue
        }
        if la_mut_slice_param(callee, i) {
            if rp, ok := la_view_of(q, a.value); ok {
                text := rp.value
                if rp.type.kind == .Array {
                    text = fmt.aprintf("(%s).toArray", rp.value)
                }
                append(&texts, text)
                append(&wbs, La_Wb{rp, la_part_index(parts, .Out, i), true})
                continue
            }
        }
        ev := la_expr(q, a.value)
        text := la_named(q, ev) if q.anf else la_bound(q, ev)
        if i < callee.param_count {
            text = la_coerce(text, a.value.type, callee.locals[i].type)
        }
        append(&texts, text)
    }
    call := la_call_term(q, callee, texts[:])
    tmp := fresh(q, "t")
    w(q, "let %s ← %s", tmp, call)
    for wb in wbs {
        val := la_proj(tmp, wb.part, len(parts))
        la_write_place(q, wb.rp, val, wb.slice_out)
    }
    if state_place == nil && implicit_state && state_part >= 0 {
        w(q, "%s := %s", q.svar, la_proj(tmp, state_part, len(parts)))
    }
    return tmp
}

@(private = "file")
la_call_expr :: proc(q: ^LA, e: ^Expr, n: Call) -> Ev {
    callee := find_proc(q.m, n.callee)
    parts := la_parts(q, callee)
    if la_has_out(parts) {
        // a slice argument the callee writes through: the write-back is a statement (la_eval made the
        // enclosing expression evaluate in order)
        args := make([dynamic]La_Arg)
        for a in n.args {
            append(&args, La_Arg{value = a})
        }
        tmp := la_emit_call(q, callee, args[:], nil, callee.kind == .State_Update)
        ri := la_part_index(parts, .Ret, 0)
        return {la_proj(tmp, ri, len(parts)), false}
    }
    texts := make([dynamic]string)
    ev_parts, ev_parts_err := make([]Ev, len(n.args))
    if ev_parts_err != nil {
        return {}
    }
    for a, i in n.args {
        ev_parts[i] = la_kid(q, a)
    }
    vars, prefix, seq_ok := la_seq(q, ev_parts)
    if !seq_ok {
        return {}
    }
    for v, i in vars {
        append(&texts, la_coerce(v, n.args[i].type, callee.locals[i].type))
    }
    return la_finish(prefix, {la_call_term(q, callee, texts[:]), true})
}

@(private = "file")
la_has_out :: proc(parts: []La_Part) -> bool {
    for p in parts {
        if p.kind == .Out {
            return true
        }
    }
    return false
}

// ---------------------------------------------------------------- statements

@(private = "file")
la_list_exits :: proc(body: []^Stmt) -> bool {
    for s in body {
        if la_stmt_exits(s) {
            return true
        }
    }
    return false
}

// Does every path through the statement leave the sequence (return, break or continue)?
@(private = "file")
la_stmt_exits :: proc(s: ^Stmt) -> bool {
    switch n in s.node {
    case Return_Stmt, Break_Stmt, Continue_Stmt:
        return true
    case If_Stmt:
        return la_list_exits(n.then_body) && la_list_exits(n.else_body)
    case Switch_Stmt:
        for sc in n.cases {
            if !la_list_exits(sc.body) {
                return false
            }
        }
        return len(n.cases) > 0
    case Block:
        return la_list_exits(n.body)
    case Local_Decl, Assign, Update_Call, Call_Stmt, For_Loop_Stmt, Borrow_Call, Borrow_Writeback:
    }
    return false
}

@(private = "file")
la_stmts :: proc(q: ^LA, body: []^Stmt) -> int {
    before := strings.builder_len(q.b)
    for s in body {
        la_stmt(q, s)
        if la_stmt_exits(s) {
            break
        }
    }
    return strings.builder_len(q.b) - before
}

@(private = "file")
la_block :: proc(q: ^LA, body: []^Stmt) {
    q.ind += 1
    if la_stmts(q, body) == 0 {
        wr(q, "pure ()")
    }
    q.ind -= 1
}

// the result tuple of the procedure from the current variables
@(private = "file")
la_result :: proc(q: ^LA, ret: string) -> string {
    items := make([dynamic]string)
    for part in la_parts(q, q.p) {
        switch part.kind {
        case .State: append(&items, q.svar)
        case .Ret:   append(&items, ret)
        case .Out:   append(&items, q.lnames[part.idx])
        }
    }
    return la_tuple_term(items[:])
}

// leave the loop body helper with a flow code
@(private = "file")
la_body_exit :: proc(q: ^LA, flow: int, ret: string) {
    items := make([dynamic]string)
    append(&items, fmt.aprintf("%d", flow), ret)
    for name in q.hv_out {
        append(&items, name)
    }
    w(q, "return %s", la_tuple_term(items[:]))
}

@(private = "file")
la_dest :: proc(q: ^LA, dest: int, value: string) {
    if dest < 0 {
        return
    }
    if q.declared[dest] {
        w(q, "%s := %s", q.lnames[dest], value)
    } else {
        q.declared[dest] = true
        w(q, "let mut %s : %s := %s", q.lnames[dest], la_ty(q, q.p.locals[dest].type), value)
    }
}

@(private = "file")
la_stmt :: proc(q: ^LA, s: ^Stmt) {
    switch n in s.node {
    case Local_Decl:
        loc := q.p.locals[n.local]
        init := la_eval(q, n.init)
        q.declared[n.local] = true
        if init.f {
            w(q, "let mut %s : %s ← %s", q.lnames[n.local], la_ty(q, loc.type), init.c)
        } else {
            w(q, "let mut %s : %s := %s", q.lnames[n.local], la_ty(q, loc.type), init.c)
        }
    case Assign:
        // eval.odin resolves the target (its indices and their bounds) before it evaluates the value
        rp := la_resolve_place(q, n.target)
        v := la_bound(q, la_eval(q, n.value))
        la_write_place(q, rp, v, false)
    case Borrow_Writeback:
        rp := la_resolve_place(q, n.target)
        la_write_place(q, rp, q.lnames[n.local], false)
    case If_Stmt:
        c := la_bound(q, la_eval(q, n.cond))
        w(q, "if %s then", c)
        la_block(q, n.then_body)
        if len(n.else_body) > 0 {
            w(q, "else")
            la_block(q, n.else_body)
        }
    case Switch_Stmt:
        la_switch(q, n)
    case Return_Stmt:
        ret := ""
        if n.value != nil {
            ret = la_bound(q, la_eval(q, n.value))
        }
        switch q.ctx {
        case .Proc:
            w(q, "return %s", la_result(q, ret))
        case .Body:
            la_body_exit(q, 2, fmt.aprintf("(some %s)", la_result(q, ret)))
        case .Post:
            la_diag(q, .E_INTERNAL, s.span, "return in the post statements of a loop reached the Lean emitter")
        }
    case Break_Stmt:
        if q.ctx == .Body {
            la_body_exit(q, 1, "none")
        } else {
            la_diag(q, .E_INTERNAL, s.span, "break outside a loop body reached the Lean emitter")
        }
    case Continue_Stmt:
        if q.ctx == .Body {
            la_body_exit(q, 0, "none")
        } else {
            la_diag(q, .E_INTERNAL, s.span, "continue outside a loop body reached the Lean emitter")
        }
    case Update_Call:
        callee := find_proc(q.m, n.callee)
        args := make([dynamic]La_Arg)
        for a in n.args {
            append(&args, La_Arg{value = a})
        }
        saved := q.anf
        q.anf = false
        for a in n.args {
            q.anf = q.anf || has_mut_call(q.m, a)
        }
        tmp := la_emit_call(q, callee, args[:], nil, true)
        q.anf = saved
        parts := la_parts(q, callee)
        if callee.has_result {
            la_dest(q, n.dest, la_proj(tmp, la_part_index(parts, .Ret, 0), len(parts)))
        }
    case Borrow_Call:
        callee := find_proc(q.m, n.callee)
        args := make([dynamic]La_Arg)
        saved := q.anf
        q.anf = false
        for a in n.args {
            append(&args, La_Arg{is_borrow = a.is_borrow, value = a.value, place = a.place})
            if !a.is_borrow {
                q.anf = q.anf || has_mut_call(q.m, a.value)
            }
        }
        st := n.state
        tmp: string
        if n.has_state {
            tmp = la_emit_call(q, callee, args[:], &st, false)
        } else {
            tmp = la_emit_call(q, callee, args[:], nil, false)
        }
        q.anf = saved
        parts := la_parts(q, callee)
        if callee.has_result {
            la_dest(q, n.dest, la_proj(tmp, la_part_index(parts, .Ret, 0), len(parts)))
        }
    case Call_Stmt:
        callee := find_proc(q.m, n.callee)
        args := make([dynamic]La_Arg)
        saved := q.anf
        q.anf = false
        for a in n.args {
            append(&args, La_Arg{value = a})
            q.anf = q.anf || has_mut_call(q.m, a)
        }
        _ = la_emit_call(q, callee, args[:], nil, false)
        q.anf = saved
    case Block:
        la_stmts(q, n.body)
    case For_Loop_Stmt:
        la_emit_loop(q, n, s.span)
    }
}

@(private = "file")
la_switch :: proc(q: ^LA, n: Switch_Stmt) {
    subject := la_bound(q, la_eval(q, n.subject))
    if n.subject.type.kind == .Enum {
        ed := find_enum(q.m, n.subject.type.name)
        covered := make(map[i128]bool)
        for sc in n.cases {
            for v in sc.values {
                covered[v] = true
            }
        }
        all_covered := true
        for mem in ed.members {
            if !covered[mem.value] {
                all_covered = false
            }
        }
        wr(q, fmt.aprintf("match %s with", subject))
        for sc in n.cases {
            if sc.is_default {
                continue
            }
            names := make([dynamic]string)
            for v in sc.values {
                if c, ok := la_ctor_for_value(q, n.subject.type, v); ok {
                    append(&names, c)
                }
            }
            if len(names) == 0 {
                continue
            }
            w(q, "| %s =>", strings.join(names[:], " | "))
            la_block(q, sc.body)
        }
        for sc in n.cases {
            if sc.is_default && !all_covered {
                wr(q, "| _ =>")
                la_block(q, sc.body)
            }
        }
        if !all_covered {
            has_default := false
            for sc in n.cases {
                has_default = has_default || sc.is_default
            }
            if !has_default {
                wr(q, "| _ =>")
                q.ind += 1
                wr(q, "pure ()")
                q.ind -= 1
            }
        }
        return
    }
    // integer subject: an if chain; the default case is the final else
    k := n.subject.type.int_kind
    default_idx := -1
    first := true
    for sc, i in n.cases {
        if sc.is_default {
            default_idx = i
            continue
        }
        if len(sc.values) == 0 {
            continue
        }
        conds := make([dynamic]string)
        for v in sc.values {
            append(&conds, fmt.aprintf("decide (%s = %s)", subject, la_typed_lit(k, v)))
        }
        head := "if" if first else "else if"
        w(q, "%s %s then", head, strings.join(conds[:], " || "))
        first = false
        la_block(q, sc.body)
    }
    if default_idx >= 0 {
        if first {
            la_stmts(q, n.cases[default_idx].body)
        } else {
            wr(q, "else")
            la_block(q, n.cases[default_idx].body)
        }
    }
}

// ---------------------------------------------------------------- loops

@(private = "file")
La_Saved :: struct {
    b:        strings.Builder,
    ind:      int,
    ctx:      Ctx_Kind,
    declared: map[int]bool,
    hv_out:   [dynamic]string,
    anf:      bool,
}

@(private = "file")
la_save :: proc(q: ^LA) -> La_Saved {
    return La_Saved{q.b, q.ind, q.ctx, q.declared, q.hv_out, q.anf}
}

@(private = "file")
la_restore :: proc(q: ^LA, s: La_Saved) {
    q.b, q.ind, q.ctx, q.declared, q.hv_out, q.anf = s.b, s.ind, s.ctx, s.declared, s.hv_out, s.anf
}

@(private = "file")
la_sorted :: proc(m: map[int]bool) -> []int {
    out := make([dynamic]int)
    for k, v in m {
        if v {
            append(&out, k)
        }
    }
    slice.sort(out[:])
    return out[:]
}

// One loop: a measure, an invariant statement, the iteration body and the recursive loop function, all
// standalone definitions over the explicit loop state; then the call at this point of the procedure.
@(private = "file")
la_emit_loop :: proc(q: ^LA, n: For_Loop_Stmt, span: Source_Span) {
    idx := q.loop_no
    q.loop_no += 1
    base := fmt.aprintf("%s__loop%d", q.lproc[q.p.name], idx)
    for suffix in ([]string{"", "_measure", "_m", "_inv", "_body"}) {
        la_claim(q, fmt.aprintf("%s%s", base, suffix), fmt.aprintf("a loop of %s", q.p.name), span)
    }
    specs := make([dynamic]^Expr)
    append(&specs, n.cond)
    if n.decreases != nil {
        append(&specs, n.decreases)
    }
    for inv in n.invariants {
        append(&specs, inv)
    }
    sc_all := la_scan(q, n.body, specs[:])
    sc_post := la_scan(q, n.post, nil)
    for k, v in sc_post.refs { sc_all.refs[k] = v }
    for k, v in sc_post.decls { sc_all.decls[k] = v }
    for k, v in sc_post.writes { sc_all.writes[k] = v }
    sc_all.state = sc_all.state || sc_post.state

    // captured: the locals of the enclosing scope the loop mentions (and, to build the result of a `return`
    // inside the loop, every out parameter)
    cap := make(map[int]bool)
    for id in sc_all.refs {
        if q.declared[id] && !sc_all.decls[id] {
            cap[id] = true
        }
    }
    if n.has_return {
        for mode, i in q.p.param_modes {
            if mode == .Mut_Ptr || mode == .Mut_Slice {
                cap[i] = true
            }
        }
    }
    captured := la_sorted(cap)
    has_state := q.p.kind == .State_Update
    outs := make([dynamic]int)
    for id in captured {
        if sc_all.writes[id] {
            append(&outs, id)
        }
    }
    state_out := has_state && (n.mutates_state || sc_all.state)

    params := make([dynamic]string)
    names := make([dynamic]string)
    if has_state {
        append(&params, fmt.aprintf("(%s : %s)", q.svar, q.ltype[q.p.state_type]))
        append(&names, q.svar)
    }
    for id in captured {
        append(&params, fmt.aprintf("(%s : %s)", q.lnames[id], la_ty(q, q.p.locals[id].type)))
        append(&names, q.lnames[id])
    }
    param_text := strings.join(params[:], " ")
    args_text := strings.join(names[:], " ")
    sp := " " if len(params) > 0 else ""

    out_names := make([dynamic]string)
    out_tys := make([dynamic]string)
    if state_out {
        append(&out_names, q.svar)
        append(&out_tys, q.ltype[q.p.state_type])
    }
    for id in outs {
        append(&out_names, q.lnames[id])
        append(&out_tys, la_ty(q, q.p.locals[id].type))
    }
    r_parts := la_parts(q, q.p)
    r_tys := make([dynamic]string)
    for p in r_parts {
        append(&r_tys, p.ty)
    }
    r_ty := la_tuple_type(r_tys[:])
    opt_r := fmt.aprintf("(Option %s)", r_ty)
    loop_tys := make([dynamic]string)
    append(&loop_tys, opt_r)
    for t in out_tys {
        append(&loop_tys, t)
    }
    body_tys := make([dynamic]string)
    append(&body_tys, "Nat", opt_r)
    for t in out_tys {
        append(&body_tys, t)
    }
    loop_ret := la_tuple_type(loop_tys[:])
    body_ret := la_tuple_type(body_tys[:])
    has_measure := n.decreases != nil
    has_bound := n.bound.kind != .None
    fault_t := "RavenFault"

    saved := la_save(q)
    // ---- measure, its total form and the invariant statement
    if has_measure {
        q.b = strings.Builder{}
        q.ind = 0
        ev := la_eval_spec(q, n.decreases, true)
        body := ev.c if ev.f else fmt.aprintf("pure %s", ev.c)
        w(q, "def %s_measure%s%s : Except %s Int := %s", base, sp, param_text, fault_t, body)
        w(q, "def %s_m%s%s : Nat := match %s_measure%s%s with | .ok v => v.toNat | .error _ => 0", base, sp, param_text, base, sp, args_text)
        append(&q.pending, strings.clone(strings.to_string(q.b)))
    }
    if len(n.invariants) > 0 {
        q.b = strings.Builder{}
        q.ind = 0
        conds := make([dynamic]string)
        for inv in n.invariants {
            ev := la_eval_spec(q, inv, false)
            c := ev.c if ev.f else fmt.aprintf("(pure %s : Except %s Bool)", ev.c, fault_t)
            append(&conds, fmt.aprintf("%s = Except.ok true", c))
        }
        w(q, "def %s_inv%s%s : Prop := %s", base, sp, param_text, strings.join(conds[:], " ∧ "))
        append(&q.pending, strings.clone(strings.to_string(q.b)))
    }

    // ---- the iteration body
    q.b = strings.Builder{}
    q.ind = 1
    q.ctx = .Body
    q.anf = false
    q.hv_out = out_names
    q.declared = make(map[int]bool)
    for id in captured {
        q.declared[id] = true
    }
    for name in out_names {
        w(q, "let mut %s := %s", name, name)
    }
    la_stmts(q, n.body)
    if !la_list_exits(n.body) {
        la_body_exit(q, 0, "none")
    }
    body_text := strings.clone(strings.to_string(q.b))
    q.b = strings.Builder{}
    q.ind = 0
    w(q, "def %s_body%s%s : Except %s %s := do", base, sp, param_text, fault_t, body_ret)
    strings.write_string(&q.b, body_text)
    append(&q.pending, strings.clone(strings.to_string(q.b)))

    // ---- the loop function
    q.b = strings.Builder{}
    q.ind = 0
    q.ctx = .Post
    rem_param := "(raven_rem : Nat)" if has_bound else ""
    rem_sp := " " if has_bound else ""
    head_params := fmt.aprintf("%s%s%s", rem_param, rem_sp if len(params) > 0 else "", param_text)
    if has_bound {
        w(q, "def %s %s : Except %s %s := do", base, head_params, fault_t, loop_ret)
        q.ind = 1
    } else if has_measure {
        w(q, "def %s %s : Except %s %s :=", base, head_params, fault_t, loop_ret)
        q.ind = 1
        w(q, "let raven_mc : Nat := %s_m%s%s", base, sp, args_text)
        wr(q, "do")
        q.ind = 2
    } else {
        la_diag(q, .E_INTERNAL, span, "a loop without a measure or a bound reached the Lean emitter")
    }
    for name in out_names {
        w(q, "let mut %s := %s", name, name)
    }
    q.hv_out = out_names
    exit_none := proc(q: ^LA, out_names: []string) -> string {
        items := make([dynamic]string)
        append(&items, "none")
        for name in out_names {
            append(&items, name)
        }
        return la_tuple_term(items[:])
    }
    // the condition
    c := la_bound(q, la_eval(q, n.cond))
    w(q, "if !%s then", c)
    w(q, "  return %s", exit_none(q, out_names[:]))
    base_ind := q.ind
    if has_bound {
        wr(q, "if h0 : raven_rem = 0 then")
        wr(q, "  throw RavenFault.Bound_Exceeded")
        wr(q, "else")
        q.ind += 1
    }
    if has_measure {
        w(q, "let raven_mcur ← %s_measure%s%s", base, sp, args_text)
        wr(q, "if raven_mcur < 0 then")
        wr(q, "  throw RavenFault.Measure_Negative")
    }
    for inv in n.invariants {
        ev := la_eval_spec(q, inv, false)
        if q.check_inv {
            t := la_bound(q, ev)
            w(q, "if !%s then", t)
            wr(q, "  throw RavenFault.Invariant_Violation")
        } else if ev.f {
            w(q, "let _ ← %s", ev.c)
        }
    }
    w(q, "let raven_tb ← %s_body%s%s", base, sp, args_text)
    nb := 2 + len(out_names)
    for name, j in out_names {
        w(q, "%s := %s", name, la_proj("raven_tb", 2 + j, nb))
    }
    if n.has_return {
        wr(q, "if raven_tb.1 == 2 then")
        items := make([dynamic]string)
        append(&items, "raven_tb.2.1")
        for name in out_names {
            append(&items, name)
        }
        w(q, "  return %s", la_tuple_term(items[:]))
    }
    if n.has_break {
        wr(q, "if raven_tb.1 == 1 then")
        w(q, "  return %s", exit_none(q, out_names[:]))
    }
    la_stmts(q, n.post)
    if has_measure {
        w(q, "let raven_mr := %s_measure%s%s", base, sp, args_text)
        wr(q, "let raven_okdec := match raven_mr with | .ok mn => decide (mn < raven_mcur) | .error _ => true")
        wr(q, "if !raven_okdec then")
        wr(q, "  throw RavenFault.Measure_Not_Decreasing")
    }
    rec_args := args_text
    if has_bound {
        w(q, "%s (raven_rem - 1)%s%s", base, sp, rec_args)
    } else {
        // only the measure guards the recursion. When it did not decrease below the entry value (the next
        // iteration would end the loop, or report the measure fault) that iteration is evaluated here instead.
        w(q, "if h : %s_m%s%s < raven_mc then", base, sp, args_text)
        w(q, "  %s%s%s", base, sp, rec_args)
        wr(q, "else")
        q.ind += 1
        c2 := la_bound(q, la_eval(q, n.cond))
        w(q, "if %s then", c2)
        wr(q, "  match raven_mr with")
        wr(q, "  | .error e => throw e")
        wr(q, "  | .ok _ => throw RavenFault.Measure_Negative")
        wr(q, "else")
        w(q, "  return %s", exit_none(q, out_names[:]))
        q.ind -= 1
    }
    q.ind = base_ind
    loop_text := strings.clone(strings.to_string(q.b))
    q.b = strings.Builder{}
    q.ind = 0
    strings.write_string(&q.b, loop_text)
    if has_bound {
        wr(q, fmt.aprintf("termination_by raven_rem"))
    } else {
        w(q, "termination_by %s_m%s%s", base, sp, args_text)
        wr(q, "decreasing_by all_goals exact h")
    }
    append(&q.pending, strings.clone(strings.to_string(q.b)))
    la_restore(q, saved)

    // ---- the call
    t := fresh(q, "t")
    call_args := args_text
    lead := ""
    if has_bound {
        lead = fmt.aprintf(" %d", n.bound.limit)
    }
    w(q, "let %s ← %s%s%s%s", t, base, lead, sp, call_args)
    nl := 1 + len(out_names)
    for name, j in out_names {
        w(q, "%s := %s", name, la_proj(t, 1 + j, nl))
    }
    if n.has_return {
        w(q, "if let some raven_r := %s then", la_proj(t, 0, nl))
        switch q.ctx {
        case .Proc:
            w(q, "  return raven_r")
        case .Body:
            // the enclosing loop body leaves too, with the result of the procedure
            items := make([dynamic]string)
            append(&items, "2", "(some raven_r)")
            for name in q.hv_out {
                append(&items, name)
            }
            w(q, "  return %s", la_tuple_term(items[:]))
        case .Post:
            la_diag(q, .E_INTERNAL, span, "a loop in the post statements reached the Lean emitter")
        }
    }
}

// ---------------------------------------------------------------- procedures

@(private = "file")
la_claim :: proc(q: ^LA, name, what: string, span: Source_Span) {
    if prev, dup := q.taken[name]; dup {
        la_diag(q, .E_DUPLICATE_DECL, span, "the Lean name %s is produced by both %s and %s", name, prev, what)
        return
    }
    q.taken[name] = what
}

@(private = "file")
la_prepare_proc :: proc(q: ^LA, p: ^Proc_Decl) -> (params: []string, names: []string) {
    q.p = p
    q.tmp = 0
    q.loop_no = 0
    q.lnames = make(map[int]string)
    q.declared = make(map[int]bool)
    q.pending = make([dynamic]string)
    q.exact, q.native, q.anf = false, false, false
    q.in_scc = p.is_recursive
    q.has_depth = p.is_recursive && p.rec_bound.kind != .None
    for i in 0 ..< p.param_count {
        q.declared[i] = true
    }
    used_names := lean_reserved_locals(q.ltype, q.ns)
    used_names["RavenFault"] = true
    q.svar = ""
    ps := make([dynamic]string)
    ns := make([dynamic]string)
    if p.kind == .State_Update {
        q.svar = lean_state_name(&used_names, p.state_name)
        append(&ps, fmt.aprintf("(%s : %s)", q.svar, q.ltype[p.state_type]))
        append(&ns, q.svar)
    }
    for loc, i in p.locals {
        name := lean_local_name(&used_names, loc.name, loc.id)
        q.lnames[i] = name
        if i < p.param_count {
            append(&ps, fmt.aprintf("(%s : %s)", name, la_ty(q, loc.type)))
            append(&ns, name)
        }
    }
    sc := la_scan(q, p.body, nil)
    q.writes = sc.writes
    for mode, i in p.param_modes {
        if mode == .Mut_Ptr || mode == .Mut_Slice {
            q.writes[i] = true
        }
    }
    return ps[:], ns[:]
}

// `let mut x := x` for every parameter the body writes
@(private = "file")
la_shadows :: proc(q: ^LA) {
    p := q.p
    if p.kind == .State_Update {
        w(q, "let mut %s := %s", q.svar, q.svar)
    }
    for i in 0 ..< p.param_count {
        if q.writes[i] {
            w(q, "let mut %s := %s", q.lnames[i], q.lnames[i])
        }
    }
}

@(private = "file")
la_body :: proc(q: ^LA, p: ^Proc_Decl) {
    q.ctx = .Proc
    la_shadows(q)
    la_stmts(q, p.body)
    if !la_list_exits(p.body) {
        if p.has_result {
            la_diag(q, .E_MISSING_RETURN, p.span, "procedure %s has a path without a result", p.name)
        }
        w(q, "return %s", la_result(q, ""))
    }
}

@(private = "file")
la_result_ty :: proc(q: ^LA, p: ^Proc_Decl) -> string {
    tys := make([dynamic]string)
    for part in la_parts(q, p) {
        append(&tys, part.ty)
    }
    return fmt.aprintf("Except RavenFault %s", la_tuple_type(tys[:]))
}

@(private = "file")
la_emit_header :: proc(q: ^LA, p: ^Proc_Decl) {
    w(q, "-- %s:%d:%d", p.span.file, p.span.start_line, p.span.start_col)
    if p.mode == .Checked {
        w(q, "-- overflow mode: checked (arithmetic that leaves the type range faults with Overflow)")
    }
    for ob in collect_proc_obligations(p) {
        w(q, "-- fault site %s:%d:%d: %v (%s)", ob.span.file, ob.span.start_line, ob.span.start_col, ob.kind, type_string(ob.type))
    }
}

@(private = "file")
la_emit_no_fault :: proc(q: ^LA, p: ^Proc_Decl, params, names: []string) {
    lname := q.lproc[p.name]
    call := fmt.aprintf("_root_.%s.%s", q.ns, lname)
    if len(names) > 0 {
        call = fmt.aprintf("%s %s", call, strings.join(names, " "))
    }
    decl := fmt.aprintf("def %s_no_fault", lname)
    if len(params) > 0 {
        decl = fmt.aprintf("%s %s", decl, strings.join(params, " "))
    }
    w(q, "-- proof obligation: a call of %s does not fault", p.name)
    w(q, "%s : Prop := (%s).toBool = true", decl, call)
    w(q, "")
}

@(private = "file")
la_flush_pending :: proc(q: ^LA, out: ^strings.Builder) {
    for t in q.pending {
        strings.write_string(out, t)
        strings.write_string(out, "\n")
    }
    clear(&q.pending)
}

// A procedure outside every recursive group.
@(private = "file")
la_emit_plain :: proc(q: ^LA, p: ^Proc_Decl, out: ^strings.Builder) {
    params, names := la_prepare_proc(q, p)
    q.b = strings.Builder{}
    q.ind = 1
    la_body(q, p)
    body := strings.to_string(q.b)
    helpers := strings.Builder{}
    la_flush_pending(q, &helpers)
    strings.write_string(out, strings.to_string(helpers))
    q.b = strings.Builder{}
    q.ind = 0
    la_emit_header(q, p)
    head := fmt.aprintf("def %s", q.lproc[p.name])
    if len(params) > 0 {
        head = fmt.aprintf("%s %s", head, strings.join(params, " "))
    }
    w(q, "%s : %s := do", head, la_result_ty(q, p))
    strings.write_string(&q.b, body)
    la_emit_no_fault(q, p, params, names)
    strings.write_string(out, strings.to_string(q.b))
}

// the measure of a recursive procedure and its total form (both over the parameters of the procedure)
@(private = "file")
la_emit_measure :: proc(q: ^LA, p: ^Proc_Decl, out: ^strings.Builder) {
    params, names := la_prepare_proc(q, p)
    q.b = strings.Builder{}
    q.ind = 0
    ev := la_eval_spec(q, p.decreases, true)
    body := ev.c if ev.f else fmt.aprintf("pure %s", ev.c)
    ps := " " if len(params) > 0 else ""
    w(q, "def %s%s%s : Except RavenFault Int := %s", la_aux(q, p, "measure"), ps, strings.join(params, " "), body)
    w(q, "def %s%s%s : Nat := match %s%s%s with | .ok v => v.toNat | .error _ => 0",
        la_aux(q, p, "m"), ps, strings.join(params, " "), la_aux(q, p, "measure"), ps, strings.join(names, " "))
    strings.write_string(out, strings.to_string(q.b))
}

@(private = "file")
la_emit_worker :: proc(q: ^LA, p: ^Proc_Decl, out: ^strings.Builder) {
    params, names := la_prepare_proc(q, p)
    q.b = strings.Builder{}
    q.ind = 2
    la_body(q, p)
    body := strings.to_string(q.b)
    helpers := strings.Builder{}
    la_flush_pending(q, &helpers)
    strings.write_string(out, strings.to_string(helpers))
    q.b = strings.Builder{}
    q.ind = 0
    w(q, "-- %s at a call inside its recursive group", p.name)
    ps := " " if len(params) > 0 else ""
    depth := "(raven_d : Nat)" if q.has_depth else ""
    dsp := " " if q.has_depth && len(params) > 0 else ""
    w(q, "def %s %s%s%s : %s :=", la_aux(q, p, "w"), depth, dsp, strings.join(params, " "), la_result_ty(q, p))
    w(q, "  let raven_mc : Nat := %s%s%s", la_aux(q, p, "m"), ps, strings.join(names, " "))
    wr(q, "  do")
    strings.write_string(&q.b, body)
    w(q, "termination_by %s%s%s", la_aux(q, p, "m"), ps, strings.join(names, " "))
    wr(q, "decreasing_by all_goals exact h")
    strings.write_string(out, strings.to_string(q.b))
}

@(private = "file")
la_emit_entry :: proc(q: ^LA, p: ^Proc_Decl, out: ^strings.Builder) {
    params, names := la_prepare_proc(q, p)
    q.b = strings.Builder{}
    q.ind = 0
    la_emit_header(q, p)
    head := fmt.aprintf("def %s", q.lproc[p.name])
    if len(params) > 0 {
        head = fmt.aprintf("%s %s", head, strings.join(params, " "))
    }
    w(q, "%s : %s := do", head, la_result_ty(q, p))
    ps := " " if len(names) > 0 else ""
    w(q, "  let raven_mv ← %s%s%s", la_aux(q, p, "measure"), ps, strings.join(names, " "))
    wr(q, "  if raven_mv < 0 then")
    wr(q, "    throw RavenFault.Measure_Negative")
    zero := " 0" if q.has_depth else ""
    w(q, "  %s%s%s%s", la_aux(q, p, "w"), zero, ps, strings.join(names, " "))
    la_emit_no_fault(q, p, params, names)
    strings.write_string(out, strings.to_string(q.b))
}

@(private = "file")
la_unit_key :: proc(p: ^Proc_Decl) -> string {
    if p.is_recursive {
        return fmt.aprintf("scc:%d", p.scc_id)
    }
    return p.name
}

// Units of procedures callee-first: a recursive component is one unit.
@(private = "file")
la_order_units :: proc(m: ^Module) -> [][]^Proc_Decl {
    units := make(map[string][dynamic]^Proc_Decl)
    for &p in m.procs {
        if !p.valid {
            continue
        }
        k := la_unit_key(&p)
        arr := units[k]
        append(&arr, &p)
        units[k] = arr
    }
    out := make([dynamic][]^Proc_Decl)
    seen := make(map[string]bool)
    visit :: proc(m: ^Module, key: string, units: ^map[string][dynamic]^Proc_Decl, seen: ^map[string]bool, out: ^[dynamic][]^Proc_Decl) {
        if key in seen^ {
            return
        }
        seen^[key] = true
        if key not_in seen^ {
            return
        }
        members := units^[key]
        for p in members {
            for cs in p.callees {
                if c := find_proc(m, cs.callee); c != nil && la_unit_key(c) != key {
                    visit(m, la_unit_key(c), units, seen, out)
                }
            }
        }
        append(out, members[:])
    }
    for &p in m.procs {
        if !p.valid {
            continue
        }
        visit(m, la_unit_key(&p), &units, &seen, &out)
    }
    return out[:]
}

// ---------------------------------------------------------------- module

// A refused allocation publishes nothing.
extract_lean_advanced :: proc(m: ^Module, opts: Lean_Options, allocator := context.allocator) -> (text: string, diags: []Diagnostic, ok: bool) {
    x: Extraction_Gate
    out, temp := extraction_begin(&x, allocator)
    context.allocator, context.temp_allocator = out, temp
    text, diags, ok = lean_advanced_extraction(m, opts)
    if x.refused {
        delete(text, allocator) // empty, or the exact concatenation
        return "", refused_diags[:], false
    }
    return
}

// The caller has put its gates into the context.
@(private)
lean_advanced_extraction :: proc(m: ^Module, opts: Lean_Options) -> (text: string, diags: []Diagnostic, ok: bool) {
    q, q_err := new(LA)
    if q_err != nil {
        return "", refused_diags[:], false
    }
    q.m = m
    q.check_inv = opts.check_invariants
    q.ns = opts.module_name if opts.module_name != "" else lean_module_name(m.package_name)
    q.used = make(map[string]bool)
    q.taken = make(map[string]string)
    q.lproc = make(map[string]string)
    q.ltype = make(map[string]string)
    if !plain_ident(q.ns) || lean_reserved(q.ns) || lean_core_namespace(q.ns) {
        la_diag(q, .E_UNSUPPORTED_SYNTAX, Source_Span{}, "%s is not a usable Lean namespace", q.ns)
        return "", q.diags[:], false
    }
    la_claim(q, "RavenFault", "the fault type", Source_Span{})

    for &e in m.enums {
        n := ltype_name(e.name)
        q.ltype[e.name] = n
        la_claim(q, n, fmt.aprintf("type %s", e.name), e.span)
    }
    for &s in m.structs {
        n := ltype_name(s.name)
        q.ltype[s.name] = n
        la_claim(q, n, fmt.aprintf("type %s", s.name), s.span)
        fseen := make(map[string]bool)
        for f in s.fields {
            lf := lval(f.name)
            if lf in fseen {
                la_diag(q, .E_DUPLICATE_DECL, f.span, "field %s of %s collides with another field after renaming", f.name, s.name)
            }
            fseen[lf] = true
        }
    }
    for &e in m.enums {
        mseen := make(map[string]bool)
        for mem in e.members {
            lm := lval(mem.name)
            if lm in mseen {
                la_diag(q, .E_DUPLICATE_DECL, mem.span, "enum member %s.%s collides with another member after renaming", e.name, mem.name)
            }
            mseen[lm] = true
        }
    }
    for &c in m.consts {
        la_claim(q, decl_name(q.ltype, c.name), fmt.aprintf("constant %s", c.name), c.span)
    }
    for &p in m.procs {
        n := decl_name(q.ltype, p.name)
        q.lproc[p.name] = n
        la_claim(q, n, fmt.aprintf("procedure %s", p.name), p.span)
        la_claim(q, fmt.aprintf("%s_no_fault", n), fmt.aprintf("the obligation of %s", p.name), p.span)
        if p.is_recursive {
            for suffix in ([]string{"measure", "m", "w"}) {
                la_claim(q, fmt.aprintf("%s__%s", n, suffix), fmt.aprintf("the recursion of %s", p.name), p.span)
            }
        }
    }
    if len(q.diags) > 0 {
        return "", q.diags[:], false
    }

    // ---- types
    q.b = strings.Builder{}
    q.ind = 0
    for &e in m.enums {
        w(q, "-- %s:%d:%d", e.span.file, e.span.start_line, e.span.start_col)
        w(q, "inductive %s where", q.ltype[e.name])
        for mem in e.members {
            w(q, "  | %s", lval(mem.name))
        }
        w(q, "  deriving Repr, DecidableEq, Inhabited")
        w(q, "def %s.value : %s → Int", q.ltype[e.name], q.ltype[e.name])
        for mem in e.members {
            w(q, "  | %s => %d", la_enum_ctor(q, e.name, mem.name), mem.value)
        }
        w(q, "")
    }
    for &s in m.structs {
        w(q, "-- %s:%d:%d", s.span.file, s.span.start_line, s.span.start_col)
        if s.mono.origin != "" {
            w(q, "-- instance of the generic %s (%s)", s.mono.origin, strings.join(s.mono.args, ", "))
        }
        w(q, "structure %s where", q.ltype[s.name])
        for f in s.fields {
            w(q, "  %s : %s", lval(f.name), la_ty(q, f.type))
        }
        w(q, "  deriving Repr, DecidableEq, Inhabited")
        w(q, "")
    }
    for &c in m.consts {
        name := decl_name(q.ltype, c.name)
        #partial switch c.type.kind {
        case .Bool:
            w(q, "def %s : Bool := %s", name, "true" if c.value != 0 else "false")
        case .Enum:
            ctor, _ := la_ctor_for_value(q, c.type, c.value)
            w(q, "def %s : %s := %s", name, q.ltype[c.type.name], ctor)
        case .Int:
            w(q, "def %s : %s := %s", name, kind_type(c.type.int_kind), la_typed_lit(c.type.int_kind, c.value))
        case:
            w(q, "def %s : Int := %s", name, la_int_lit(c.value))
        }
    }
    if len(m.consts) > 0 {
        w(q, "")
    }
    type_text := strings.to_string(q.b)

    // ---- procedures
    procs: strings.Builder
    for unit in la_order_units(m) {
        if len(unit) == 0 {
            continue
        }
        if !unit[0].is_recursive {
            la_emit_plain(q, unit[0], &procs)
            continue
        }
        for p in unit {
            la_emit_measure(q, p, &procs)
        }
        strings.write_string(&procs, "\n")
        if len(unit) > 1 {
            strings.write_string(&procs, "mutual\n")
        }
        for p in unit {
            la_emit_worker(q, p, &procs)
        }
        if len(unit) > 1 {
            strings.write_string(&procs, "end\n")
        }
        strings.write_string(&procs, "\n")
        for p in unit {
            la_emit_entry(q, p, &procs)
        }
    }
    proc_text := strings.to_string(procs)
    if len(q.diags) > 0 {
        return "", q.diags[:], false
    }

    q.b = strings.Builder{}
    q.ind = 0
    la_emit_helpers(q)
    helper_text := strings.to_string(q.b)

    body: strings.Builder
    fmt.sbprintf(&body, "set_option linter.unusedVariables false\nnamespace %s\n\n", q.ns)
    strings.write_string(&body, helper_text)
    strings.write_string(&body, type_text)
    strings.write_string(&body, proc_text)
    fmt.sbprintf(&body, "end %s\n", q.ns)
    body_text := strings.to_string(body)

    hdr: strings.Builder
    fmt.sbprintf(&hdr, "%s (%s)\n", lean_header_prefix, LEAN_FORMAT)
    strings.write_string(&hdr, "-- GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-lean`.\n")
    fmt.sbprintf(&hdr, "-- source: %s\n", opts.source_label)
    for f in m.files {
        fmt.sbprintf(&hdr, "-- source-file: %s sha256=%s\n", f.name, f.sha256)
    }
    fmt.sbprintf(&hdr, "-- overflow-default: %s\n", "checked" if m.default_mode == .Checked else "wrap")
    fmt.sbprintf(&hdr, "-- fragment: advanced\n")
    fmt.sbprintf(&hdr, "-- check-invariants: %v\n", opts.check_invariants)
    fmt.sbprintf(&hdr, "-- body-sha256: %s\n", sha256_hex(body_text))
    return strings.concatenate({strings.to_string(hdr), body_text}), q.warns[:] if len(q.warns) > 0 else nil, true
}

// ---------------------------------------------------------------- prelude

@(private = "file")
la_emit_helpers :: proc(q: ^LA) {
    w(q, "inductive RavenFault where")
    for k in Fault_Kind {
        if k != .None {
            w(q, "  | %v", k)
        }
    }
    w(q, "  deriving Repr, DecidableEq, Inhabited")
    w(q, "")
    for k in Int_Kind {
        name := int_name(k)
        t := kind_type(k)
        bits := int_bits(k)
        modulus := i128(1) << u32(bits)
        lo, hi := int_min(k), int_max(k)
        signed := int_signed(k)
        toint := "a.toInt" if signed else "(a.toNat : Int)"
        ofint := fmt.aprintf("raven_ofint_%s", name)
        if q.used[ofint] {
            if signed {
                w(q, "def %s (i : Int) : %s := %s.ofInt i", ofint, t, t)
            } else {
                w(q, "def %s (i : Int) : %s := %s.ofNat (i %% %d).toNat", ofint, t, t, modulus)
            }
        }
        if q.used[fmt.aprintf("raven_wrapx_%s", name)] {
            if signed {
                w(q, "def raven_wrapx_%s (i : Int) : Int := (i + %d) %% %d - %d", name, modulus / 2, modulus, modulus / 2)
            } else {
                w(q, "def raven_wrapx_%s (i : Int) : Int := i %% %d", name, modulus)
            }
        }
        if q.used[fmt.aprintf("raven_add_%s", name)] {
            if signed {
                w(q, "def raven_add_%s (a b : %s) : Except RavenFault %s := if %s ≤ a.toInt + b.toInt ∧ a.toInt + b.toInt ≤ %d then .ok (a + b) else .error .Overflow", name, t, t, la_int_lit(lo), hi)
            } else {
                w(q, "def raven_add_%s (a b : %s) : Except RavenFault %s := if a.toNat + b.toNat < %d then .ok (a + b) else .error .Overflow", name, t, t, modulus)
            }
        }
        if q.used[fmt.aprintf("raven_sub_%s", name)] {
            if signed {
                w(q, "def raven_sub_%s (a b : %s) : Except RavenFault %s := if %s ≤ a.toInt - b.toInt ∧ a.toInt - b.toInt ≤ %d then .ok (a - b) else .error .Overflow", name, t, t, la_int_lit(lo), hi)
            } else {
                w(q, "def raven_sub_%s (a b : %s) : Except RavenFault %s := if b.toNat ≤ a.toNat then .ok (a - b) else .error .Overflow", name, t, t)
            }
        }
        if q.used[fmt.aprintf("raven_mul_%s", name)] {
            if signed {
                w(q, "def raven_mul_%s (a b : %s) : Except RavenFault %s := if %s ≤ a.toInt * b.toInt ∧ a.toInt * b.toInt ≤ %d then .ok (a * b) else .error .Overflow", name, t, t, la_int_lit(lo), hi)
            } else {
                w(q, "def raven_mul_%s (a b : %s) : Except RavenFault %s := if a.toNat * b.toNat < %d then .ok (a * b) else .error .Overflow", name, t, t, modulus)
            }
        }
        if q.used[fmt.aprintf("raven_div_%s", name)] {
            if signed {
                w(q, "def raven_div_%s (a b : %s) : Except RavenFault %s := if b = 0 then .error .Div_By_Zero else if a.toInt = %s ∧ b.toInt = -1 then .error .Div_Overflow else .ok (raven_ofint_%s (Int.tdiv a.toInt b.toInt))", name, t, t, la_int_lit(lo), name)
            } else {
                w(q, "def raven_div_%s (a b : %s) : Except RavenFault %s := if b = 0 then .error .Div_By_Zero else .ok (a / b)", name, t, t)
            }
        }
        if q.used[fmt.aprintf("raven_rem_%s", name)] {
            if signed {
                w(q, "def raven_rem_%s (a b : %s) : Except RavenFault %s := if b = 0 then .error .Div_By_Zero else if a.toInt = %s ∧ b.toInt = -1 then .error .Div_Overflow else .ok (raven_ofint_%s (Int.tmod a.toInt b.toInt))", name, t, t, la_int_lit(lo), name)
            } else {
                w(q, "def raven_rem_%s (a b : %s) : Except RavenFault %s := if b = 0 then .error .Div_By_Zero else .ok (a %% b)", name, t, t)
            }
        }
        if q.used[fmt.aprintf("raven_shl_raw_%s", name)] {
            w(q, "def raven_shl_raw_%s (a : %s) (n : Int) : %s := raven_ofint_%s (%s * 2 ^ n.toNat)", name, t, t, name, toint)
        }
        if q.used[fmt.aprintf("raven_shr_raw_%s", name)] {
            w(q, "def raven_shr_raw_%s (a : %s) (n : Int) : %s := raven_ofint_%s (%s / 2 ^ n.toNat)", name, t, t, name, toint)
        }
        if q.used[fmt.aprintf("raven_shl_%s", name)] {
            w(q, "def raven_shl_%s (a : %s) (n : Int) : Except RavenFault %s := if 0 ≤ n ∧ n < %d then .ok (raven_shl_raw_%s a n) else .error .Shift_Range", name, t, t, bits, name)
        }
        if q.used[fmt.aprintf("raven_shr_%s", name)] {
            w(q, "def raven_shr_%s (a : %s) (n : Int) : Except RavenFault %s := if 0 ≤ n ∧ n < %d then .ok (raven_shr_raw_%s a n) else .error .Shift_Range", name, t, t, bits, name)
        }
        if q.used[fmt.aprintf("raven_len_%s", name)] {
            if signed {
                w(q, "def raven_len_%s (n : Nat) : Except RavenFault %s := if n ≤ %d then .ok (%s.ofInt (n : Int)) else .error .Len_Overflow", name, t, hi, t)
            } else {
                w(q, "def raven_len_%s (n : Nat) : Except RavenFault %s := if n ≤ %d then .ok (%s.ofNat n) else .error .Len_Overflow", name, t, hi, t)
            }
        }
    }
    if q.used["raven_xmul"] {
        wr(q, "def raven_xmul (a b : Int) : Except RavenFault Int := if (a * b).natAbs > 2 ^ 100 then .error .Overflow else .ok (a * b)")
    }
    if q.used["raven_xdiv"] {
        wr(q, "def raven_xdiv (sgn : Bool) (mn a b : Int) : Except RavenFault Int := if b = 0 then .error .Div_By_Zero else if sgn = true ∧ a = mn ∧ b = -1 then .error .Div_Overflow else .ok (Int.tdiv a b)")
    }
    if q.used["raven_xrem"] {
        wr(q, "def raven_xrem (sgn : Bool) (mn a b : Int) : Except RavenFault Int := if b = 0 then .error .Div_By_Zero else if sgn = true ∧ a = mn ∧ b = -1 then .error .Div_Overflow else .ok (Int.tmod a b)")
    }
    if q.used["raven_min"] {
        wr(q, "def raven_min {α : Type} [LE α] [DecidableRel (α := α) (· ≤ ·)] (a b : α) : α := if a ≤ b then a else b")
    }
    if q.used["raven_max"] {
        wr(q, "def raven_max {α : Type} [LE α] [DecidableRel (α := α) (· ≤ ·)] (a b : α) : α := if a ≤ b then b else a")
    }
    if q.used["raven_vget"] {
        wr(q, "def raven_vget {α : Type} {n : Nat} (v : Vector α n) (i : Int) : Except RavenFault α :=")
        wr(q, "  if h : 0 ≤ i ∧ i < (n : Int) then .ok (v[i.toNat]'(by omega)) else .error .Index_OOB")
    }
    if q.used["raven_vset"] {
        wr(q, "def raven_vset {α : Type} {n : Nat} (v : Vector α n) (i : Int) (x : α) : Except RavenFault (Vector α n) :=")
        wr(q, "  if h : 0 ≤ i ∧ i < (n : Int) then .ok (v.set i.toNat x (by omega)) else .error .Index_OOB")
    }
    if q.used["raven_aget"] {
        wr(q, "def raven_aget {α : Type} (v : Array α) (i : Int) : Except RavenFault α :=")
        wr(q, "  if h : 0 ≤ i ∧ i < (v.size : Int) then .ok (v[i.toNat]'(by omega)) else .error .Index_OOB")
    }
    if q.used["raven_aset"] {
        wr(q, "def raven_aset {α : Type} (v : Array α) (i : Int) (x : α) : Except RavenFault (Array α) :=")
        wr(q, "  if h : 0 ≤ i ∧ i < (v.size : Int) then .ok (v.set i.toNat x (by omega)) else .error .Index_OOB")
    }
    if q.used["raven_slice"] {
        wr(q, "def raven_slice {α : Type} (v : Array α) (lo hi : Int) : Except RavenFault (Array α) :=")
        wr(q, "  if 0 ≤ lo ∧ lo ≤ hi ∧ hi ≤ (v.size : Int) then .ok (v.extract lo.toNat hi.toNat) else .error .Slice_OOB")
    }
    if q.used["raven_splice_a"] {
        wr(q, "def raven_splice_a {α : Type} (v : Array α) (lo hi : Int) (sub : Array α) : Array α :=")
        wr(q, "  v.extract 0 lo.toNat ++ sub ++ v.extract hi.toNat v.size")
    }
    if q.used["raven_splice_v"] {
        wr(q, "def raven_splice_v {α : Type} {n : Nat} [Inhabited α] (v : Vector α n) (lo hi : Int) (sub : Array α) : Vector α n :=")
        wr(q, "  Vector.ofFn fun (j : Fin n) => if lo ≤ (j.val : Int) ∧ (j.val : Int) < hi then sub.getD (j.val - lo.toNat) v[j] else v[j]")
    }
    if q.used["raven_ofarray"] {
        wr(q, "def raven_ofarray {α : Type} {n : Nat} (a : Array α) (d : Vector α n) : Vector α n :=")
        wr(q, "  Vector.ofFn fun (j : Fin n) => a.getD j.val d[j]")
    }
    w(q, "")
}

// ---------------------------------------------------------------- values for vectors

// Lean text of a value of type t (shared with vectors_lean.odin)
lean_value_adv :: proc(sb: ^strings.Builder, ns: string, m: ^Module, t: Type, v: Value) {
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
            lean_value_adv(sb, ns, m, f.type, v.fields[i])
        }
        fmt.sbprintf(sb, " }} : %s.%s)", ns, ltype_name(t.name))
    case .Array, .Slice:
        if t.kind == .Array {
            strings.write_string(sb, "(#v[")
        } else {
            strings.write_string(sb, "(#[")
        }
        for e, i in v.elems {
            if i > 0 {
                strings.write_string(sb, ", ")
            }
            lean_value_adv(sb, ns, m, t.elem^, e)
        }
        strings.write_string(sb, "]")
        strings.write_string(sb, " : ")
        lean_type_adv(sb, ns, t)
        strings.write_string(sb, ")")
    case .Invalid, .Untyped_Int:
    }
}

lean_type_adv :: proc(sb: ^strings.Builder, ns: string, t: Type) {
    #partial switch t.kind {
    case .Bool: strings.write_string(sb, "Bool")
    case .Int:  strings.write_string(sb, kind_type(t.int_kind))
    case .Enum, .Struct: fmt.sbprintf(sb, "%s.%s", ns, ltype_name(t.name))
    case .Array:
        fmt.sbprintf(sb, "(Vector ")
        lean_type_adv(sb, ns, t.elem^)
        fmt.sbprintf(sb, " %d)", t.array_len)
    case .Slice:
        strings.write_string(sb, "(Array ")
        lean_type_adv(sb, ns, t.elem^)
        strings.write_string(sb, ")")
    }
}
