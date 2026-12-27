package ir

// Stage 13, front half: references and lvalues in the advanced fragment.
//
//   * `p: ^T` parameters (anything but the leading `^Struct` state) are exclusive borrows (Param_Mode.Mut_Ptr). The
//     parameter local holds the pointee: `p^` and `p.f` are ordinary reads and writes of that local.
//   * `#by_ptr x: T` is a read-only parameter (Param_Mode.Shared_Ptr), passed like a value.
//   * a call that hands out a borrow (`f(&s.a, &s.arr[i])`, `table_push(&s.tasks, v)`, `f(p, q)` with pointer
//     locals) becomes a Borrow_Call: the places are resolved when the call starts, the callee runs on copies and
//     its final values are written back when it returns without a Fault.
//   * `p := &place` is a scoped borrow: the place is frozen (its index expressions are evaluated once into temporaries),
//     `p` becomes a local holding a copy and the borrow pass (borrow.odin) inserts Borrow_Writeback statements.
//   * `a^, b^ = b^, a^` (parallel assignment) is lowered through temporaries.
//
// Everything that cannot be modelled soundly is rejected: pointer to pointer, pointer to slice, pointer copies, pointer
// reassignment, returned borrows.

import "core:odin/ast"

has_mut_ptr :: proc(pd: ^Proc_Decl) -> bool {
    for m in pd.param_modes {
        if m == .Mut_Ptr {
            return true
        }
    }
    return false
}

// Does a generic procedure take a pointer parameter (a state or a borrow)?
generic_has_ptr :: proc(e: ^Entry) -> bool {
    for g in e.gparams {
        if g.kind == .Value {
            if _, is_ptr := ast.unparen_expr(g.type_expr).derived_expr.(^ast.Pointer_Type); is_ptr {
                return true
            }
        }
    }
    return false
}

resolve_pointee :: proc(c: ^Ctx, e: ^ast.Expr) -> (Type, bool) {
    x := ast.unparen_expr(e)
    #partial switch n in x.derived_expr {
    case ^ast.Pointer_Type:
        diag_node(c, .E_RAW_POINTER, x, "pointers to pointers are not supported")
        return {}, false
    case ^ast.Multi_Pointer_Type:
        diag_node(c, .E_RAW_POINTER, x, "multi-pointers are not supported")
        return {}, false
    case ^ast.Array_Type:
        if n.len == nil {
            diag_node(c, .E_RAW_POINTER, x, "a pointer to a slice is not supported; pass the slice itself")
            return {}, false
        }
    }
    t, ok := resolve_type(c, e, .Local)
    if !ok {
        return {}, false
    }
    #partial switch t.kind {
    case .Bool, .Int, .Enum, .Struct, .Array:
        return t, true
    }
    diag_node(c, .E_RAW_POINTER, x, "a pointer to %s is not supported", type_string(t))
    return {}, false
}

// The local that `e` names when it is a pointer (a `^T` parameter or a scoped borrow).
ptr_local_ident :: proc(c: ^Ctx, e: ^ast.Expr) -> (id: int, ok: bool) {
    if c.fn == nil || !c.advanced {
        return 0, false
    }
    ident, is_id := ast.unparen_expr(e).derived_expr.(^ast.Ident)
    if !is_id {
        return 0, false
    }
    lid, found := lookup_local(c.fn, intern(c, ident.name))
    if !found || lid == STATE_SLOT || !c.fn.ptrs[lid] {
        return 0, false
    }
    return lid, true
}

// A local whose declaration already failed (its error was reported): uses stay silent.
failed_local_ident :: proc(c: ^Ctx, e: ^ast.Expr) -> bool {
    if c.fn == nil {
        return false
    }
    ident, is_id := ast.unparen_expr(e).derived_expr.(^ast.Ident)
    if !is_id {
        return false
    }
    lid, found := lookup_local(c.fn, intern(c, ident.name))
    return found && lid != STATE_SLOT && c.m.procs[c.fn.pi].locals[lid].type.kind == .Invalid
}

// Expression used as the base of a selector or an index: a pointer local stands for its pointee.
lower_base_expr :: proc(c: ^Ctx, e: ^ast.Expr) -> ^Expr {
    if id, ok := ptr_local_ident(c, e); ok {
        l := c.m.procs[c.fn.pi].locals[id]
        return new_expr(c, node_span(c, e), l.type, Local_Ref{id, l.name})
    }
    return lower_expr(c, e, Type{})
}

Ptr_Arg_Form :: enum u8 {
    Other,
    State_Ident, // `s`, the state parameter
    Addr_Place, // `&place`
    Ptr_Local, // a pointer parameter or scoped borrow, reborrowed
}

ptr_arg_form :: proc(c: ^Ctx, e: ^ast.Expr) -> Ptr_Arg_Form {
    if is_state_ident(c, e) {
        return .State_Ident
    }
    if !c.advanced {
        return .Other
    }
    if _, ok := ptr_local_ident(c, e); ok {
        return .Ptr_Local
    }
    if u, is_u := ast.unparen_expr(e).derived_expr.(^ast.Unary_Expr); is_u && u.op.kind == .And {
        return .Addr_Place
    }
    return .Other
}

// The place a pointer argument refers to.
ptr_arg_place :: proc(c: ^Ctx, e: ^ast.Expr, form: Ptr_Arg_Form) -> (p: Place, ok: bool) {
    pd := &c.m.procs[c.fn.pi]
    switch form {
    case .Other:
        return {}, false
    case .State_Ident:
        return Place{root = .State, type = Type{kind = .Struct, name = pd.state_type}}, true
    case .Ptr_Local:
        id, _ := ptr_local_ident(c, e)
        return Place{root = .Local, local = id, type = pd.locals[id].type}, true
    case .Addr_Place:
        u := ast.unparen_expr(e).derived_expr.(^ast.Unary_Expr)
        return addr_target_place(c, u.expr)
    }
    return {}, false
}

// `&x` for the operand `x`: a variable, a field, an element, the state, or `p^` of a pointer.
addr_target_place :: proc(c: ^Ctx, operand: ^ast.Expr) -> (p: Place, ok: bool) {
    x := ast.unparen_expr(operand)
    if is_state_ident(c, x) {
        pd := &c.m.procs[c.fn.pi]
        return Place{root = .State, type = Type{kind = .Struct, name = pd.state_type}}, true
    }
    pl, pok := lower_place(c, x)
    if !pok {
        return {}, false
    }
    if pl.type.kind == .Slice {
        diag(c, .E_RAW_POINTER, node_span(c, x), "the address of a slice is not supported")
        return {}, false
    }
    return pl, true
}

// Type of a pointer argument, for the inference of a generic procedure (mono.odin).
ptr_arg_type :: proc(c: ^Ctx, e: ^ast.Expr) -> (t: Type, ok: bool) {
    if c.fn == nil {
        return {}, false
    }
    form := ptr_arg_form(c, e)
    if form == .State_Ident && c.m.procs[c.fn.pi].kind != .State_Update {
        return {}, false
    }
    p, pok := ptr_arg_place(c, e, form)
    if !pok {
        return {}, false
    }
    return p.type, true
}

// Evaluate every index of a place once, now: each non-constant index expression becomes a fresh immutable temporary
// (a local that is never assigned), so that a later write-back denotes the element the borrow was created for.
freeze_place_indexes :: proc(c: ^Ctx, p: ^Place, out: ^[dynamic]^Stmt, sp: Source_Span) {
    for &step in p.path {
        if step.kind != .Index {
            continue
        }
        #partial switch _ in step.index.node {
        case Int_Lit, Const_Ref:
            continue
        }
        freeze_index(c, &step, out, sp)
    }
}

// Evaluate one index into a new temporary. The step is rewritten only when both the temporary and
// its declaration exist; otherwise the module is rejected and the step keeps its expression.
freeze_index :: proc(c: ^Ctx, step: ^Place_Step, out: ^[dynamic]^Stmt, sp: Source_Span) {
    pd := &c.m.procs[c.fn.pi]
    ref := new_expr(c, step.index.span, step.index.type, Local_Ref{len(pd.locals), "_idx"})
    if ref == &c.refused {
        return
    }
    if _, ok := declare_temp(c, out, sp, "_idx", step.index.type, step.index); ok {
        step.index = ref
    }
}

// Add a temporary and its declaration. Neither is left behind when an allocation is refused.
declare_temp :: proc(c: ^Ctx, out: ^[dynamic]^Stmt, sp: Source_Span, name: string, type: Type, init: ^Expr) -> (id: int, ok: bool) {
    pd := &c.m.procs[c.fn.pi]
    id = len(pd.locals)
    if _, err := append(&pd.locals, Local{id, name, type, false, false}); err != nil {
        c.m.rejected = true
        return 0, false
    }
    s, serr := new(Stmt)
    if serr == nil {
        s^ = {sp, Local_Decl{id, init}}
        _, serr = append(out, s)
    }
    if serr != nil {
        pop(&pd.locals)
        c.m.rejected = true
        return 0, false
    }
    return id, true
}

// Room for one more element, so that the append that follows cannot fail.
ensure_room :: proc(list: ^[dynamic]$T, loc := #caller_location) -> bool {
    if len(list) < cap(list) {
        return true
    }
    return reserve(list, max(8, 2 * cap(list)), loc) == nil
}

// `name := &place` and `name: ^T = &place`.
lower_borrow_decl :: proc(c: ^Ctx, n: ^ast.Value_Decl, out: ^[dynamic]^Stmt, sp: Source_Span) -> bool {
    if !c.advanced || len(n.values) != 1 || len(n.names) != 1 {
        return false
    }
    u, is_u := ast.unparen_expr(n.values[0]).derived_expr.(^ast.Unary_Expr)
    if !is_u || u.op.kind != .And {
        return false
    }
    if !n.is_mutable || n.is_using {
        return false
    }
    id, is_id := n.names[0].derived_expr.(^ast.Ident)
    if !is_id || id.name == "_" {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "a borrow needs a named local")
        return true
    }
    name := intern(c, id.name)
    declared := Type{}
    has_type := false
    if n.type != nil {
        ptype, is_ptr := ast.unparen_expr(n.type).derived_expr.(^ast.Pointer_Type)
        if !is_ptr {
            diag_node(c, .E_TYPE_MISMATCH, n.type, "`&place` is a pointer, not a value of this type")
            declare_local(c, n.names[0], name, Type{})
            return true
        }
        t, ok := resolve_pointee(c, ptype.elem)
        if !ok {
            declare_local(c, n.names[0], name, Type{})
            return true
        }
        declared, has_type = t, true
    }
    place, ok := addr_target_place(c, u.expr)
    if !ok {
        declare_local(c, n.names[0], name, Type{})
        return true
    }
    if has_type && !types_equal(declared, place.type) {
        diag(c, .E_TYPE_MISMATCH, sp, "expected ^%s, found ^%s", type_string(declared), type_string(place.type))
        declare_local(c, n.names[0], name, Type{})
        return true
    }
    freeze_place_indexes(c, &place, out, sp)
    pd := &c.m.procs[c.fn.pi]
    // everything that can be refused comes before the local is declared and referred to
    s, serr := new(Stmt)
    if serr != nil || !ensure_room(&pd.locals) || !ensure_room(&pd.borrows) || !ensure_room(out) {
        c.m.rejected = true
        return true
    }
    local, declared_local := declare_local(c, n.names[0], name, place.type)
    if !declared_local {
        return true
    }
    c.fn.ptrs[local] = true
    if local not_in c.fn.ptrs {
        c.m.rejected = true
    }
    append(&pd.borrows, Borrow_Info{local = local, source = place, span = sp})
    // the read is the creation of the borrow: it checks the indices
    s^ = {sp, Local_Decl{local, place_read(c, place, sp)}}
    append(out, s)
    return true
}

// ---------------------------------------------------------------- calls with borrows

Call_Prep :: struct {
    use_borrow: bool, // emit a Borrow_Call (else an Update_Call)
    args:       []^Expr, // Update_Call
    bargs:      []Borrow_Call_Arg, // Borrow_Call
    has_state:  bool,
    state:      Place,
    state_span: Source_Span,
}

// Validate and lower the arguments of a call that updates the state or hands out borrows. Must run before the
// destination local is declared: the arguments are evaluated in the scope that existed before the declaration
// (`x := call(s, x)` reads the old x).
lower_update_args :: proc(c: ^Ctx, ce: ^ast.Call_Expr, entry: ^Entry) -> (prep: Call_Prep, ok: bool) {
    sp := node_span(c, ce)
    pd := &c.m.procs[entry.proc_index]
    cur := &c.m.procs[c.fn.pi]
    arg_base := 0
    state_form := Ptr_Arg_Form.State_Ident
    if pd.kind == .State_Update {
        if cur.kind != .State_Update && (len(ce.args) == 0 || ptr_arg_form(c, ce.args[0]) == .Other || ptr_arg_form(c, ce.args[0]) == .State_Ident) {
            diag(c, .E_STATE_CALL_POSITION, sp, "'%s' updates state and can only be called from a state-update procedure", pd.name)
            return {}, false
        }
        if len(ce.args) == 0 {
            diag(c, .E_STATE_ALIAS, sp, "the first argument of '%s' must be the state parameter '%s'", pd.name, cur.state_name)
            return {}, false
        }
        state_form = ptr_arg_form(c, ce.args[0])
        if (state_form == .Other || state_form == .State_Ident) && pd.state_type != cur.state_type {
            diag(c, .E_TYPE_MISMATCH, sp, "'%s' updates %s but the current state is %s", pd.name, pd.state_type, cur.state_type)
            return {}, false
        }
        if state_form == .Other {
            diag(c, .E_STATE_ALIAS, sp, "the first argument of '%s' must be the state parameter '%s'", pd.name, cur.state_name)
            return {}, false
        }
        arg_base = 1
    }
    twice := false
    if pd.kind == .State_Update && state_form == .State_Ident {
        for a in ce.args[1:] {
            if is_state_ident(c, a) {
                diag_node(c, .E_STATE_TWICE, a, "the state pointer is passed more than once")
                twice = true
            }
        }
    }
    if twice {
        return {}, false
    }
    needs_borrow := has_mut_ptr(pd) || state_form != .State_Ident
    if !needs_borrow {
        args: []^Expr
        args, ok = lower_args(c, ce.args[1:], pd, ce)
        if !ok {
            return {}, false
        }
        for a, i in args {
            if (a.type.kind == .Struct || a.type.kind == .Array || a.type.kind == .Slice) && rooted_at_state(c, ce.args[1 + i]) {
                diag_node(c, .E_STATE_ALIAS, ce.args[1 + i],
                    "a struct read from the state cannot be passed to a state-update call (native Odin may pass it by reference); copy it into a local first")
                return {}, false
            }
        }
        return Call_Prep{args = args}, true
    }

    prep.use_borrow = true
    if pd.kind == .State_Update {
        place, pok := ptr_arg_place(c, ce.args[0], state_form)
        if !pok {
            return {}, false
        }
        if !types_equal(place.type, Type{kind = .Struct, name = pd.state_type}) {
            diag_node(c, .E_TYPE_MISMATCH, ce.args[0], "'%s' updates %s but the argument is a %s", pd.name, pd.state_type, type_string(place.type))
            return {}, false
        }
        prep.has_state = true
        prep.state = place
        prep.state_span = node_span(c, ce.args[0])
    }
    rest := ce.args[arg_base:]
    if len(rest) != pd.param_count {
        diag_node(c, .E_ARITY, ce, "'%s' takes %d value argument(s), found %d", pd.name, pd.param_count, len(rest))
        return {}, false
    }
    bargs, bargs_err := make([]Borrow_Call_Arg, len(rest))
    if bargs_err != nil {
        c.m.rejected = true
        return {}, false
    }
    prep.bargs = bargs
    ok = true
    for a, i in rest {
        if _, named := a.derived_expr.(^ast.Field_Value); named {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, a, "named arguments are not supported")
            ok = false
            continue
        }
        pt := pd.locals[i].type
        asp := node_span(c, a)
        if i < len(pd.param_modes) && pd.param_modes[i] == .Mut_Ptr {
            form := ptr_arg_form(c, a)
            if form == .Other {
                diag(c, .E_TYPE_MISMATCH, asp, "argument %d of '%s' is a pointer parameter: pass `&place`, the state or a pointer of the caller", i + 1, pd.name)
                ok = false
                continue
            }
            if form == .State_Ident && cur.kind != .State_Update {
                diag(c, .E_STATE_CALL_POSITION, asp, "the state pointer exists only in a state-update procedure")
                ok = false
                continue
            }
            place, pok := ptr_arg_place(c, a, form)
            if !pok {
                ok = false
                continue
            }
            if !types_equal(place.type, pt) {
                diag(c, .E_TYPE_MISMATCH, asp, "argument %d of '%s' expects ^%s, found ^%s", i + 1, pd.name, type_string(pt), type_string(place.type))
                ok = false
                continue
            }
            prep.bargs[i] = Borrow_Call_Arg{is_borrow = true, place = place, span = asp}
            continue
        }
        v := coerce(c, lower_expr(c, a, pt), pt)
        if is_invalid(v) {
            ok = false
            continue
        }
        prep.bargs[i] = Borrow_Call_Arg{value = v, span = asp}
    }
    if !ok {
        return {}, false
    }
    return prep, true
}

emit_update_call :: proc(c: ^Ctx, ce: ^ast.Call_Expr, entry: ^Entry, prep: Call_Prep, dest: int, out: ^[dynamic]^Stmt) -> bool {
    sp := node_span(c, ce)
    pd := &c.m.procs[entry.proc_index]
    record_callee(c, pd.name, sp)
    if prep.use_borrow {
        return push_stmt(c, out, sp, Borrow_Call{pd.name, prep.bargs, prep.has_state, prep.state, prep.state_span, dest})
    }
    return push_stmt(c, out, sp, Update_Call{pd.name, prep.args, dest})
}

// ---------------------------------------------------------------- parallel assignment

// `a, b = x, y`: the targets' indices are frozen, then every right-hand side is evaluated, then the targets are assigned
// from left to right.
lower_tuple_assign :: proc(c: ^Ctx, n: ^ast.Assign_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) {
    if n.op.kind != .Eq || len(n.lhs) != len(n.rhs) {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "only `a, b = x, y` with as many values as targets is supported")
        return
    }
    places, perr := make([]Place, len(n.lhs))
    if perr != nil {
        c.m.rejected = true
        return
    }
    ok := true
    for l, i in n.lhs {
        if id, is_id := l.derived_expr.(^ast.Ident); is_id && id.name == "_" {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, l, "discarding a value with `_` in a parallel assignment is not supported")
            ok = false
            continue
        }
        if _, is_ptr := ptr_local_ident(c, l); is_ptr {
            diag_node(c, .E_BORROW_REBIND, l, "a pointer cannot be reassigned; assign through it (`p^ = ...`)")
            ok = false
            continue
        }
        p, pok := lower_place(c, l)
        if !pok {
            ok = false
            continue
        }
        if p.type.kind == .Slice {
            diag_node(c, .E_SLICE, l, "a slice variable cannot be reassigned; write through its elements")
            ok = false
            continue
        }
        places[i] = p
    }
    if !ok {
        return
    }
    for &p in places {
        freeze_place_indexes(c, &p, out, sp)
    }
    tmps, terr := make([]int, len(n.rhs))
    if terr != nil {
        c.m.rejected = true
        return
    }
    for r, i in n.rhs {
        if _, _, isup := update_call_of(c, r); isup {
            diag_node(c, .E_STATE_CALL_POSITION, r, "a state-update call cannot be part of a parallel assignment")
            ok = false
            continue
        }
        v := coerce(c, lower_expr(c, r, places[i].type), places[i].type)
        if is_invalid(v) {
            ok = false
            continue
        }
        tmp, declared := declare_temp(c, out, sp, "_par", v.type, v)
        if !declared {
            ok = false
            continue
        }
        tmps[i] = tmp
    }
    if !ok {
        return
    }
    for p, i in places {
        ref := new_expr(c, sp, p.type, Local_Ref{tmps[i], "_par"})
        if !push_stmt(c, out, sp, Assign{p, ref}) {
            break
        }
    }
}

// `if call(&place, ...) {` / `if !call(s, ...) {`: a call that updates state or borrows can only be a statement, so the
// condition is the result of a Borrow_Call / Update_Call emitted just before the `if`. Only a call that is the whole
// condition (under `!`) qualifies: hoisting it out of a larger expression would change the evaluation order.
lower_if_stateful_cond :: proc(c: ^Ctx, n: ^ast.If_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) -> bool {
    x := ast.unparen_expr(n.cond)
    nots := 0
    for {
        u, is_u := x.derived_expr.(^ast.Unary_Expr)
        if !is_u || u.op.kind != .Not {
            break
        }
        nots += 1
        x = ast.unparen_expr(u.expr)
    }
    ce, entry, isup := update_call_of(c, x)
    if !isup {
        return false
    }
    cpd := &c.m.procs[entry.proc_index]
    if !cpd.has_result || cpd.result.kind != .Bool {
        diag(c, .E_TYPE_MISMATCH, node_span(c, n.cond), "an `if` condition must be bool; '%s' does not return a bool", cpd.name)
        return true
    }
    prep, ok := lower_update_args(c, ce, entry)
    pd := &c.m.procs[c.fn.pi]
    tmp := len(pd.locals)
    if _, err := append(&pd.locals, Local{tmp, "_call", type_bool(), false, false}); err != nil {
        c.m.rejected = true
        return true
    }
    if ok && !emit_update_call(c, ce, entry, prep, tmp, out) {
        return true
    }
    cond := new_expr(c, node_span(c, n.cond), type_bool(), Local_Ref{tmp, "_call"})
    for _ in 0 ..< nots {
        cond = new_expr(c, cond.span, type_bool(), Unary{.Not, cond, .Wrap})
    }
    then_body := lower_scoped(c, n.body)
    else_body: []^Stmt
    if n.else_stmt != nil {
        else_body = lower_scoped(c, n.else_stmt)
    }
    if ok {
        push_stmt(c, out, sp, If_Stmt{cond, then_body, else_body})
    }
    return true
}
