package ir

// Advanced fragment (stage 10): fixed arrays, slices, checked indexing and
// slicing, `K(len(x))`, nested place updates and annotated loops.
//
// Everything here is only reachable when Options.fragment == .Advanced; the
// core fragment keeps rejecting the same constructs with its old diagnostics.
//
//   * `[N]T` is a value: copying (assignment, argument passing, return) copies
//     every element. `[]T` is a borrowed view, allowed as a parameter or as a
//     transient argument expression (`xs[lo:hi]`), never as a field, element,
//     result or local.
//   * `a[i]`, `a[i] = v`, `a[lo:hi]` are guarded; a violated guard is a Fault
//     (Index_OOB, Slice_OOB).
//   * Writing through a slice parameter updates the caller's elements. Calls
//     that pass a mutable slice together with another view of the same storage
//     are rejected (E_ALIAS_OVERLAP) unless the views are provably disjoint
//     (stage 13, borrow.odin).
//   * `for cond { spec.decreases(m) ... }` and `for i in lo..<hi` are loops with
//     an explicit termination measure (or `spec.bound(K)`); see eval.odin.

import "core:odin/ast"

// ---------------------------------------------------------------- expressions

// Index operand: a fixed-width integer; an untyped constant becomes u32.
lower_index_operand :: proc(c: ^Ctx, e: ^ast.Expr) -> ^Expr {
    if e == nil {
        return invalid_expr(c, Source_Span{})
    }
    v := lower_expr(c, e, Type{})
    if is_invalid(v) {
        return v
    }
    if is_untyped(v) {
        return coerce(c, v, type_int(.U32))
    }
    if v.type.kind != .Int {
        diag(c, .E_TYPE_MISMATCH, v.span, "an index must be a fixed-width integer, found %s", type_string(v.type))
        return invalid_expr(c, v.span)
    }
    return v
}

lower_index :: proc(c: ^Ctx, n: ^ast.Index_Expr, sp: Source_Span) -> ^Expr {
    base := lower_base_expr(c, n.expr)
    if is_invalid(base) {
        return base
    }
    if base.type.kind != .Array && base.type.kind != .Slice {
        diag(c, .E_TYPE_MISMATCH, sp, "%s cannot be indexed", type_string(base.type))
        return invalid_expr(c, sp)
    }
    idx := lower_index_operand(c, n.index)
    if is_invalid(idx) {
        return invalid_expr(c, sp)
    }
    return new_expr(c, sp, base.type.elem^, Index_Read{base, idx, {.Index_Bounds}})
}

// Is `e` a path to existing storage (so that a view of it does not dangle)?
addressable_expr :: proc(c: ^Ctx, e: ^ast.Expr) -> bool {
    x := ast.unparen_expr(e)
    for {
        #partial switch n in x.derived_expr {
        case ^ast.Ident:
            return true
        case ^ast.Selector_Expr:
            x = ast.unparen_expr(n.expr)
        case ^ast.Index_Expr:
            x = ast.unparen_expr(n.expr)
        case ^ast.Deref_Expr:
            x = ast.unparen_expr(n.expr)
        case ^ast.Slice_Expr:
            x = ast.unparen_expr(n.expr)
        case:
            return false
        }
    }
}

lower_slice_expr :: proc(c: ^Ctx, n: ^ast.Slice_Expr, sp: Source_Span) -> ^Expr {
    if n.interval.text != ":" {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported slice operator `%s`", n.interval.text)
        return invalid_expr(c, sp)
    }
    base := lower_expr(c, n.expr, Type{})
    if is_invalid(base) {
        return base
    }
    if base.type.kind != .Array && base.type.kind != .Slice {
        diag(c, .E_TYPE_MISMATCH, sp, "%s cannot be sliced", type_string(base.type))
        return invalid_expr(c, sp)
    }
    if base.type.kind == .Array && !addressable_expr(c, n.expr) {
        diag(c, .E_SLICE_ESCAPE, sp, "a view of a temporary array would outlive its owner; slice a variable or field")
        return invalid_expr(c, sp)
    }
    low, high: ^Expr
    if n.low != nil {
        low = lower_index_operand(c, n.low)
        if is_invalid(low) {
            return invalid_expr(c, sp)
        }
    }
    if n.high != nil {
        high = lower_index_operand(c, n.high)
        if is_invalid(high) {
            return invalid_expr(c, sp)
        }
    }
    return new_expr(c, sp, type_slice(base.type.elem^, c.m.alloc), Slice_Expr{base, low, high, {.Slice_Bounds}})
}

// `len(x)` as the operand of an explicit integer conversion.
len_call_arg :: proc(c: ^Ctx, e: ^ast.Expr) -> (arg: ^ast.Expr, ok: bool) {
    ce, is_call := ast.unparen_expr(e).derived_expr.(^ast.Call_Expr)
    if !is_call || len(ce.args) != 1 || ce.ellipsis.text != "" {
        return nil, false
    }
    id, is_id := ast.unparen_expr(ce.expr).derived_expr.(^ast.Ident)
    if !is_id || id.name != "len" {
        return nil, false
    }
    if _, user := c.by_name[intern(c, id.name)]; user {
        return nil, false
    }
    if c.fn != nil {
        if _, local := lookup_local(c.fn, id.name); local {
            return nil, false
        }
    }
    return ce.args[0], true
}

lower_len :: proc(c: ^Ctx, target: Type, arg: ^ast.Expr, sp: Source_Span) -> ^Expr {
    operand := lower_expr(c, arg, Type{})
    if is_invalid(operand) {
        return operand
    }
    if operand.type.kind != .Array && operand.type.kind != .Slice {
        diag(c, .E_TYPE_MISMATCH, sp, "len needs an array or a slice, found %s", type_string(operand.type))
        return invalid_expr(c, sp)
    }
    return new_expr(c, sp, target, Len_Expr{operand, {.Len_Range}})
}

lower_array_lit :: proc(c: ^Ctx, n: ^ast.Comp_Lit, t: Type, sp: Source_Span) -> ^Expr {
    elems, elems_err := make([]^Expr, t.array_len)
    if elems_err != nil {
        return refused_expr(c, sp)
    }
    ok := true
    if len(n.elems) > t.array_len {
        diag(c, .E_ARITY, sp, "%d values for an array of length %d", len(n.elems), t.array_len)
        return invalid_expr(c, sp)
    }
    for el, i in n.elems {
        if _, designated := el.derived_expr.(^ast.Field_Value); designated {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, el, "indexed and ranged array designators are not supported; list the elements")
            ok = false
            continue
        }
        v := coerce(c, lower_expr(c, el, t.elem^), t.elem^)
        if is_invalid(v) {
            ok = false
        }
        elems[i] = v
    }
    if !ok {
        return invalid_expr(c, sp)
    }
    for i in len(n.elems) ..< t.array_len {
        v := zero_value(c, t.elem^, sp)
        if is_invalid(v) {
            return v
        }
        elems[i] = v
    }
    return new_expr(c, sp, t, Array_Lit{elems})
}

// `a[i] op= v` reads and writes the same element: bind every non-trivial index
// to a temporary so it is evaluated (and guarded) once.
hoist_place_indexes :: proc(c: ^Ctx, p: ^Place, out: ^[dynamic]^Stmt, sp: Source_Span) {
    for &step in p.path {
        if step.kind != .Index {
            continue
        }
        #partial switch _ in step.index.node {
        case Int_Lit, Const_Ref, Local_Ref:
            continue
        }
        freeze_index(c, &step, out, sp)
    }
}

// ---------------------------------------------------------------- statements

// `f(args)` of a pure procedure without a result.
lower_call_stmt :: proc(c: ^Ctx, e: ^ast.Expr, out: ^[dynamic]^Stmt, sp: Source_Span) -> bool {
    ce, is_call := ast.unparen_expr(e).derived_expr.(^ast.Call_Expr)
    if !is_call {
        return false
    }
    id, is_id := ast.unparen_expr(ce.expr).derived_expr.(^ast.Ident)
    if !is_id {
        return false
    }
    entry, found := c.by_name[intern(c, id.name)]
    call := ce
    if found && entry.kind == .Generic_Proc {
        inst, fce := instantiate_call(c, entry, ce, sp)
        if inst == nil {
            return true // reported
        }
        if generic_has_ptr(entry) {
            return false
        }
        entry, call = inst, fce
    }
    if !found || entry.kind != .Proc || entry.failed || entry.proc_index < 0 {
        return false
    }
    pd := &c.m.procs[entry.proc_index]
    if pd.kind != .Pure || pd.has_result {
        return false
    }
    args, ok := lower_args(c, call.args, pd, call)
    if ok {
        record_callee(c, pd.name, sp)
        push_stmt(c, out, sp, Call_Stmt{pd.name, args})
    }
    return true
}

// ---------------------------------------------------------------- loops

is_spec_call :: proc(c: ^Ctx, ce: ^ast.Call_Expr) -> bool {
    if c.spec_name == "" {
        return false
    }
    sel, is_sel := ast.unparen_expr(ce.expr).derived_expr.(^ast.Selector_Expr)
    if !is_sel || sel.op.kind != .Period {
        return false
    }
    id, is_id := ast.unparen_expr(sel.expr).derived_expr.(^ast.Ident)
    if !is_id || id.name != c.spec_name {
        return false
    }
    if _, user := c.by_name[intern(c, id.name)]; user {
        return false
    }
    if c.fn != nil {
        if _, local := lookup_local(c.fn, id.name); local {
            return false
        }
    }
    return true
}

Loop_Header :: struct {
    invariants:    [dynamic]^Expr,
    decreases:     ^Expr,
    bound:         Loop_Bound,
    first:         Source_Span, // first annotation (valid when seen)
    seen:          bool,
    measure_span:  Source_Span, // first decreases / bound annotation (valid when has_measure)
    has_measure:   bool,
}

@(private = "file")
spec_call_cb :: proc(e: ^Expr, data: rawptr) {
    if _, is_call := e.node.(Call); is_call {
        (cast(^bool)data)^ = true
    }
}

// A spec expression is a pure, call-free predicate / measure over the variables
// in scope; it is evaluated in exact integer arithmetic.
spec_expr_ok :: proc(c: ^Ctx, e: ^Expr, what: string) -> bool {
    calls := false
    walk_expr(e, &calls, spec_call_cb)
    if calls {
        diag(c, .E_SPEC_INVALID, e.span, "%s may not call procedures (specs are pure expressions over the variables in scope)", what)
        return false
    }
    return true
}

// Consume the leading `spec.*` calls of a loop body (or, with
// allow_invariant == false, of a recursive procedure body).
parse_loop_header :: proc(c: ^Ctx, stmts: []^ast.Stmt, allow_decreases: bool, allow_invariant := true) -> (rest: []^ast.Stmt, h: Loop_Header) {
    i := 0
    for i < len(stmts) {
        es, is_es := stmts[i].derived_stmt.(^ast.Expr_Stmt)
        if !is_es {
            break
        }
        ce, is_call := ast.unparen_expr(es.expr).derived_expr.(^ast.Call_Expr)
        if !is_call || !is_spec_call(c, ce) {
            break
        }
        i += 1
        sp := node_span(c, ce)
        if !h.seen {
            h.seen, h.first = true, sp
        }
        name := ast.unparen_expr(ce.expr).derived_expr.(^ast.Selector_Expr).field.name
        if (name == "decreases" || name == "bound") && !h.has_measure {
            h.has_measure, h.measure_span = true, sp
        }
        if len(ce.args) != 1 {
            diag(c, .E_SPEC_INVALID, sp, "spec.%s takes exactly one argument", name)
            continue
        }
        arg := ce.args[0]
        switch name {
        case "invariant":
            if !allow_invariant {
                diag(c, .E_SPEC_INVALID, sp, "spec.invariant belongs to a loop body, not to a procedure header")
                continue
            }
            e := lower_expr(c, arg, type_bool())
            if is_invalid(e) {
                continue
            }
            if e.type.kind != .Bool {
                diag(c, .E_SPEC_INVALID, e.span, "spec.invariant needs a bool, found %s", type_string(e.type))
                continue
            }
            if spec_expr_ok(c, e, "spec.invariant") {
                if _, err := append(&h.invariants, e); err != nil {
                    c.m.rejected = true
                }
            }
        case "decreases":
            if !allow_decreases || h.decreases != nil {
                diag(c, .E_SPEC_INVALID, sp, allow_decreases ? "duplicate spec.decreases" : "a range loop derives its own measure; spec.decreases is not allowed")
                continue
            }
            e := lower_expr(c, arg, Type{})
            if is_invalid(e) {
                continue
            }
            if e.type.kind != .Int {
                diag(c, .E_SPEC_INVALID, e.span, "spec.decreases needs a fixed-width integer measure, found %s", type_string(e.type))
                continue
            }
            if spec_expr_ok(c, e, "spec.decreases") {
                h.decreases = e
            }
        case "bound":
            if h.bound.kind != .None {
                diag(c, .E_SPEC_INVALID, sp, "duplicate spec.bound")
                continue
            }
            // lowered in the procedure's scope so that a local variable is reported as
            // "not a constant" (E_NOT_CONST), not as an unknown name
            e := lower_expr(c, arg, Type{})
            if is_invalid(e) {
                continue
            }
            v, ok := const_int_value(c, e)
            if !ok {
                continue
            }
            if v <= 0 || v > i128(max(u64)) {
                diag(c, .E_SPEC_INVALID, e.span, "spec.bound needs a constant in 1..%v, found %v", max(u64), v)
                continue
            }
            h.bound = Loop_Bound{.Explicit_Bound, u64(v)}
        case:
            diag(c, .E_SPEC_INVALID, sp, "unknown annotation spec.%s (allowed: invariant, decreases, bound)", name)
        }
    }
    return stmts[i:], h
}

lower_for :: proc(c: ^Ctx, n: ^ast.For_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) {
    // a loop label itself is harmless; only a labeled break/continue is rejected (lower_branch)
    if n.init != nil || n.post != nil {
        diag(c, .E_LOOP, sp, "C-style `for init; cond; post` loops are not supported; write `for cond` with a body block, or `for i in lo..<hi`")
        return
    }
    if n.cond == nil {
        diag(c, .E_LOOP_UNBOUNDED, sp, "an infinite `for` loop without a condition has no termination argument")
        return
    }
    body_block, is_block := n.body.derived_stmt.(^ast.Block_Stmt)
    if !is_block {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "a loop body must be a block")
        return
    }
    cond := lower_expr(c, n.cond, type_bool())
    if !is_invalid(cond) && cond.type.kind != .Bool {
        diag(c, .E_TYPE_MISMATCH, cond.span, "a `for` condition must be bool, found %s", type_string(cond.type))
    }
    if !push_scope(c) {
        return
    }
    defer pop_scope(c)
    errors_before := len(c.m.diags)
    rest, h := parse_loop_header(c, body_block.stmts, true)
    header_failed := len(c.m.diags) > errors_before // already reported; do not pile on
    body: [dynamic]^Stmt
    if !lower_breakable(c, rest, &body, true) {
        return
    }
    if header_failed {
        return
    }
    if h.decreases == nil && h.bound.kind == .None {
        diag(c, .E_LOOP_NO_TERMINATION, sp, "a loop needs `spec.decreases(measure)` or `spec.bound(K)` as its leading statement")
        return
    }
    if !is_invalid(cond) {
        push_stmt(c, out, sp, For_Loop_Stmt{cond = cond, body = body[:], invariants = h.invariants[:], decreases = h.decreases, bound = h.bound})
    }
}

// Unlabeled `break` / `continue`. `break` directly inside a switch case would
// leave the switch in Odin, which the IR does not model: it fails closed.
lower_branch :: proc(c: ^Ctx, n: ^ast.Branch_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) {
    if n.label != nil {
        diag(c, .E_BRANCH_LABEL, sp, "labeled `%s` is not supported; only unlabeled break/continue of the innermost loop", n.tok.text)
        return
    }
    in_loop := false
    for is_loop in c.fn.breakables {
        in_loop ||= is_loop
    }
    switch n.tok.text {
    case "break":
        if len(c.fn.breakables) == 0 {
            diag(c, .E_BRANCH, sp, "`break` outside a loop")
        } else if !c.fn.breakables[len(c.fn.breakables) - 1] {
            diag(c, .E_BRANCH, sp, "`break` inside a switch case leaves the switch, not the loop; restructure the loop exit")
        } else {
            push_stmt(c, out, sp, Break_Stmt{})
        }
    case "continue":
        if !in_loop {
            diag(c, .E_BRANCH, sp, "`continue` outside a loop")
        } else {
            push_stmt(c, out, sp, Continue_Stmt{})
        }
    case:
        diag(c, .E_BRANCH, sp, "`%s` is not supported (switch cases do not fall through)", n.tok.text)
    }
}

@(private = "file")
Index_Write_Scan :: struct {
    local: int,
    found: bool,
}

@(private = "file")
index_write_cb :: proc(s: ^Stmt, data: rawptr) {
    sc := cast(^Index_Write_Scan)data
    if a, ok := s.node.(Assign); ok && a.target.root == .Local && a.target.local == sc.local {
        sc.found = true
    }
}

// What a loop body can change: locals (assigned, call destinations, slices passed to a call, scoped borrows opened in
// the body) and the state. Conservative: a slice argument counts as written whether or not the callee writes it
// (the mutation classification only exists after every body is lowered).
@(private = "file")
Body_Writes :: struct {
    pd:            ^Proc_Decl,
    locals:        map[int]bool,
    state:         bool,
    declared:      map[int]bool,
}

@(private = "file")
bw_mark_place :: proc(bw: ^Body_Writes, p: Place) {
    if p.root == .State {
        bw.state = true
    } else {
        bw.locals[p.local] = true
    }
}

@(private = "file")
bw_mark_slice_args :: proc(bw: ^Body_Writes, args: []^Expr) {
    for a in args {
        if a == nil || a.type.kind != .Slice {
            continue
        }
        x := a
        loop: for x != nil {
            #partial switch n in x.node {
            case Local_Ref:
                bw.locals[n.id] = true
                break loop
            case State_Read:
                bw.state = true
                break loop
            case Field_Read:
                x = n.base
            case Index_Read:
                x = n.base
            case Slice_Expr:
                x = n.base
            case:
                break loop
            }
        }
    }
}

@(private = "file")
bw_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    bw := cast(^Body_Writes)data
    switch n in s.node {
    case Assign:
        bw_mark_place(bw, n.target)
    case Update_Call:
        bw.state = true
        if n.dest >= 0 {
            bw.locals[n.dest] = true
        }
        bw_mark_slice_args(bw, n.args)
    case Borrow_Call:
        if n.dest >= 0 {
            bw.locals[n.dest] = true
        }
        if n.has_state {
            bw_mark_place(bw, n.state)
        }
        for a in n.args {
            if a.is_borrow {
                bw_mark_place(bw, a.place)
            } else {
                bw_mark_slice_args(bw, {a.value})
            }
        }
    case Borrow_Writeback:
        bw_mark_place(bw, n.target)
    case Call_Stmt:
        bw_mark_slice_args(bw, n.args)
    case Local_Decl:
        bw.declared[n.local] = true
    case If_Stmt, Switch_Stmt, Return_Stmt, Block, For_Loop_Stmt, Break_Stmt, Continue_Stmt:
    }
}

@(private = "file")
bw_expr_cb :: proc(e: ^Expr, data: rawptr) {
    bw := cast(^Body_Writes)data
    if call, ok := e.node.(Call); ok {
        bw_mark_slice_args(bw, call.args)
    }
}

// Does the value of `e` stay the same while `body` runs?  Odin re-evaluates the upper bound of `for i in lo ..< hi`
// before every iteration, the IR evaluates it once: the two agree only when the body cannot change the bound.
@(private = "file")
range_bound_stable :: proc(pd: ^Proc_Decl, e: ^Expr, bw: ^Body_Writes) -> bool {
    if e == nil {
        return true
    }
    switch n in e.node {
    case Int_Lit, Bool_Lit, Enum_Lit, Const_Ref:
        return true
    case Local_Ref:
        return !bw.locals[n.id]
    case State_Read:
        return !bw.state
    case Field_Read:
        return range_bound_stable(pd, n.base, bw)
    case Unary:
        return range_bound_stable(pd, n.operand, bw)
    case Cast:
        return range_bound_stable(pd, n.operand, bw)
    case Binary:
        return range_bound_stable(pd, n.left, bw) && range_bound_stable(pd, n.right, bw)
    case Builtin_Call:
        for a in n.args {
            if !range_bound_stable(pd, a, bw) {
                return false
            }
        }
        return true
    case Len_Expr:
        // a length never changes; the operand is only read for its length (a path to storage, no index inside)
        x := n.operand
        for x != nil {
            #partial switch m in x.node {
            case Local_Ref, State_Read:
                return true
            case Field_Read:
                x = m.base
            case:
                return false
            }
        }
        return false
    case Index_Read:
        return range_bound_stable(pd, n.base, bw) && range_bound_stable(pd, n.index, bw)
    case Call:
        for a in n.args {
            // Odin re-evaluates the bound before every iteration: a call that may write through a slice would run
            // once per iteration natively but once in the IR. Slice mutation is not classified yet during lowering,
            // so every slice argument counts.
            if a.type.kind == .Slice || !range_bound_stable(pd, a, bw) {
                return false
            }
        }
        return true
    case Struct_Lit:
        for fi in n.fields {
            if !range_bound_stable(pd, fi.value, bw) {
                return false
            }
        }
        return true
    case Array_Lit:
        for el in n.elems {
            if !range_bound_stable(pd, el, bw) {
                return false
            }
        }
        return true
    case Slice_Expr:
        return range_bound_stable(pd, n.base, bw) && range_bound_stable(pd, n.low, bw) && range_bound_stable(pd, n.high, bw)
    }
    return false
}

// `for i in lo..<hi` becomes
//     i := lo; hi' := hi
//     for i < hi' { body; i += 1 }   with measure hi' - i
// Both bounds must have the same fixed-width type (an untyped pair would make
// `i` the platform `int`).
lower_range :: proc(c: ^Ctx, n: ^ast.Range_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) {
    if n.init != nil || n.reverse {
        diag(c, .E_LOOP, sp, "reversed and initialised range loops are not supported")
        return
    }
    if len(n.vals) != 1 {
        diag(c, .E_LOOP, sp, "a range loop must bind exactly one index variable")
        return
    }
    vid, vok := n.vals[0].derived_expr.(^ast.Ident)
    if !vok || vid.name == "_" {
        diag(c, .E_LOOP, sp, "a range loop must bind a named index variable")
        return
    }
    rng, is_range := ast.unparen_expr(n.expr).derived_expr.(^ast.Binary_Expr)
    if !is_range || (rng.op.kind != .Range_Half && rng.op.kind != .Range_Full) {
        diag(c, .E_LOOP, sp, "only `for i in lo..<hi` integer ranges are supported")
        return
    }
    if rng.op.kind == .Range_Full {
        diag(c, .E_LOOP, sp, "inclusive ranges (`..=`) are not supported; use `lo..<hi`")
        return
    }
    body_block, is_block := n.body.derived_stmt.(^ast.Block_Stmt)
    if !is_block {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "a loop body must be a block")
        return
    }
    lo := lower_expr(c, rng.left, Type{})
    hi := lower_expr(c, rng.right, typed_or(lo.type, Type{}))
    if is_invalid(lo) || is_invalid(hi) {
        return
    }
    if is_untyped(lo) && is_untyped(hi) {
        diag(c, .E_PLATFORM_INT, sp, "a range of two untyped constants makes the index the platform `int`; give one bound a fixed-width type")
        return
    }
    if is_untyped(lo) {
        lo = coerce(c, lo, hi.type)
    } else if is_untyped(hi) {
        hi = coerce(c, hi, lo.type)
    }
    if is_invalid(lo) || is_invalid(hi) {
        return
    }
    if lo.type.kind != .Int || !types_equal(lo.type, hi.type) {
        diag(c, .E_TYPE_MISMATCH, sp, "range bounds must have the same fixed-width integer type, found %s and %s",
            type_string(lo.type), type_string(hi.type))
        return
    }
    kt := lo.type
    pd := &c.m.procs[c.fn.pi]
    if !push_scope(c) {
        return
    }
    defer pop_scope(c)
    iname := intern(c, vid.name)
    idx, declared := declare_local(c, n.vals[0], iname, kt)
    if !declared {
        return
    }
    hi_tmp := len(pd.locals)
    if _, err := append(&pd.locals, Local{hi_tmp, "_hi", kt, false, false}); err != nil {
        c.m.rejected = true
        return
    }
    if !push_stmt(c, out, sp, Local_Decl{idx, lo}) || !push_stmt(c, out, sp, Local_Decl{hi_tmp, hi}) {
        return
    }
    i_ref := new_expr(c, sp, kt, Local_Ref{idx, iname})
    hi_ref := new_expr(c, sp, kt, Local_Ref{hi_tmp, "_hi"})
    cond := new_expr(c, sp, type_bool(), Binary{op = .Lt, left = i_ref, right = hi_ref})
    measure := new_expr(c, sp, kt, Binary{op = .Sub, left = hi_ref, right = i_ref, mode = .Wrap})

    rest, h := parse_loop_header(c, body_block.stmts, false)
    body: [dynamic]^Stmt
    if !lower_breakable(c, rest, &body, true) {
        return
    }
    // the index is immutable in Odin (the real compiler rejects a write); the trip
    // count of a static range relies on it
    scan := Index_Write_Scan{local = idx}
    visit_stmts(body[:], &scan, index_write_cb)
    if scan.found {
        diag(c, .E_LOOP, sp, "the index '%s' of a range loop cannot be assigned", vid.name)
        return
    }
    // Odin re-reads the upper bound before every iteration; the IR evaluates it once. Anything but a bound the body
    // cannot change is rejected (the derived measure `hi - i` would not be the real one either).
    if !is_const_expr(hi) {
        bw := Body_Writes{pd = pd}
        bw.locals.allocator = context.temp_allocator
        bw.declared.allocator = context.temp_allocator
        visit_stmts(body[:], &bw, bw_stmt_cb)
        walk_stmts(body[:], &bw, bw_expr_cb)
        for info in pd.borrows {
            if bw.declared[info.local] {
                bw_mark_place(&bw, info.source)
            }
        }
        if !range_bound_stable(pd, hi, &bw) {
            diag(c, .E_LOOP, hi.span, "the upper bound of a range loop is re-evaluated by Odin before every iteration, but this one reads something the loop body can change or calls a procedure with a slice argument (which may write through it); bind it to a local that the body does not assign")
            return
        }
    }
    one := new_expr(c, sp, kt, Int_Lit{1})
    step := new_expr(c, sp, kt, Binary{op = .Add, left = i_ref, right = one, mode = .Wrap})
    post: [dynamic]^Stmt
    if !push_stmt(c, &post, sp, Assign{Place{root = .Local, local = idx, type = kt}, step}) {
        return
    }

    // constant bounds: the trip count is exact and needs no spec.bound
    bound := h.bound
    if bound.kind == .None && is_const_expr(lo) && is_const_expr(hi) {
        lv, lf := eval_const_expr(c.m, lo)
        hv, hf := eval_const_expr(c.m, hi)
        if lf.kind == .None && hf.kind == .None {
            trips := hv.i - lv.i
            bound = Loop_Bound{.Static_Range, u64(max(trips, 0))}
        }
    }
    push_stmt(c, out, sp, For_Loop_Stmt{cond = cond, body = body[:], invariants = h.invariants[:], decreases = measure, bound = bound, post = post[:]})
}

// ---------------------------------------------------------------- slice analysis

Call_Info :: struct {
    callee: string,
    args:   []^Expr,
    span:   Source_Span,
}

@(private = "file")
Call_Collect :: struct {
    out: ^[dynamic]Call_Info,
}

@(private = "file")
collect_call_expr :: proc(e: ^Expr, data: rawptr) {
    cc := cast(^Call_Collect)data
    if call, ok := e.node.(Call); ok {
        append(cc.out, Call_Info{call.callee, call.args, e.span})
    }
}

@(private = "file")
collect_call_stmt :: proc(s: ^Stmt, data: rawptr) {
    cc := cast(^Call_Collect)data
    #partial switch n in s.node {
    case Call_Stmt:
        append(cc.out, Call_Info{n.callee, n.args, s.span})
    case Update_Call:
        append(cc.out, Call_Info{n.callee, n.args, s.span})
    case Borrow_Call:
        // value arguments by parameter position; a borrowed position is nil
        args, err := make([]^Expr, len(n.args), context.temp_allocator)
        if err != nil {
            return // the gate has rejected the module
        }
        for a, i in n.args {
            if !a.is_borrow {
                args[i] = a.value
            }
        }
        append(cc.out, Call_Info{n.callee, args, s.span})
    }
}

collect_calls :: proc(p: ^Proc_Decl, allocator := context.allocator) -> []Call_Info {
    return collect_calls_in(p.body, allocator)
}

collect_calls_in :: proc(stmts: []^Stmt, allocator := context.allocator) -> []Call_Info {
    out := make([dynamic]Call_Info, allocator)
    cc := Call_Collect{&out}
    walk_stmts(stmts, &cc, collect_call_expr)
    visit_stmts(stmts, &cc, collect_call_stmt)
    return out[:]
}

// The slice parameter `e` is (a view of), or -1.
slice_param_root :: proc(p: ^Proc_Decl, e: ^Expr) -> int {
    if e == nil {
        return -1 // a borrowed argument position of a Borrow_Call
    }
    x := e
    for {
        #partial switch n in x.node {
        case Slice_Expr:
            x = n.base
        case Field_Read:
            x = n.base // `hs[0].arr[:]` views storage inside an element of `hs`
        case Index_Read:
            x = n.base
        case Local_Ref:
            l := p.locals[n.id]
            if l.type.kind == .Slice && l.is_param {
                return n.id
            }
            return -1
        case:
            return -1
        }
    }
}

// The local a (view of a) place expression is rooted at, or -1.
@(private = "file")
view_root_local :: proc(e: ^Expr) -> int {
    x := e
    for x != nil {
        #partial switch n in x.node {
        case Local_Ref:
            return n.id
        case Field_Read:
            x = n.base
        case Index_Read:
            x = n.base
        case Slice_Expr:
            x = n.base
        case:
            return -1
        }
    }
    return -1
}

// The locals of one procedure whose storage is (conservatively) written, for the slice classification.
@(private = "file")
Mut_Scan :: struct {
    p:       ^Proc_Decl,
    w:       map[int]bool,
    refused: bool, // the write set could not grow: the analysis must stop, not repeat
}

// Add `local` to the write set; true only when it is new. A refused insertion is not progress.
@(private = "file")
mark_written :: proc(sc: ^Mut_Scan, local: int) -> bool {
    if sc.refused || sc.w[local] {
        return false
    }
    sc.w[local] = true
    if !sc.w[local] {
        sc.refused = true
        return false
    }
    return true
}

// A write to `pl`: a slice local only changes through an index step, any other local changes as a whole.
@(private = "file")
note_written :: proc(sc: ^Mut_Scan, pl: Place) -> bool {
    if pl.root != .Local {
        return false
    }
    if sc.p.locals[pl.local].type.kind == .Slice && !(len(pl.path) > 0 && pl.path[0].kind == .Index) {
        return false
    }
    return mark_written(sc, pl.local)
}

@(private = "file")
mark_mutates :: proc(p: ^Proc_Decl, id: int) -> bool {
    if p.locals[id].mutates {
        return false
    }
    p.locals[id].mutates = true
    return true
}

@(private = "file")
direct_write_cb :: proc(s: ^Stmt, data: rawptr) {
    sc := cast(^Mut_Scan)data
    #partial switch n in s.node {
    case Assign:
        note_written(sc, n.target)
    case Borrow_Call:
        // the state and every borrowed place are written back
        if n.has_state {
            note_written(sc, n.state)
        }
        for a in n.args {
            if a.is_borrow {
                note_written(sc, a.place)
            }
        }
    case Borrow_Writeback:
        note_written(sc, n.target)
    }
}

// Mark every slice parameter that is written through: directly, by a scoped borrow or a borrowed argument of a
// place inside it (`p := &xs[0]; p^ = 1`, `f(&xs[0])`), by a view of a field or element of it (`bump(hs[0].arr[:])`),
// or by passing it on to a callee that writes through its own parameter. Joint fixed point over all procedures.
classify_slice_mutation :: proc(c: ^Ctx) {
    m := c.m
    for {
        changed := false
        for &p in m.procs {
            if !p.valid {
                continue
            }
            sc := Mut_Scan{p = &p}
            sc.w.allocator = context.temp_allocator
            visit_stmts(p.body, &sc, direct_write_cb)
            for ci in collect_calls(&p, context.temp_allocator) {
                callee := find_proc(m, ci.callee)
                if callee == nil {
                    continue
                }
                for a, i in ci.args {
                    if a == nil || a.type.kind != .Slice || i >= callee.param_count || !callee.locals[i].mutates {
                        continue
                    }
                    if root := view_root_local(a); root >= 0 {
                        mark_written(&sc, root)
                    }
                }
            }
            // a written scoped borrow is written back into its source: that source is written as well
            for {
                grew := false
                for info in p.borrows {
                    if sc.w[info.local] && info.source.root == .Local && note_written(&sc, info.source) {
                        grew = true
                    }
                }
                if !grew || sc.refused {
                    break
                }
            }
            if sc.refused || m.refused {
                m.refused, m.rejected = true, true
                return
            }
            for i in 0 ..< p.param_count {
                if p.locals[i].type.kind == .Slice && sc.w[i] && mark_mutates(&p, i) {
                    changed = true
                }
            }
        }
        if !changed {
            break
        }
    }
}

// (Stage 10 rejected every call that passed a mutable slice together with another slice. Stage 13 replaces that blanket
// rule by the sound disjointness check of borrow.odin: such a call is accepted exactly when the views are provably
// disjoint, e.g. `xs[:mid]` and `xs[mid:]`.)
