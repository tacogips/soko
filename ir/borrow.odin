package ir

// Stage 13, back half: sound reference disjointness and borrow write-back (advanced fragment).
//
// Every place a call or a scoped borrow may touch is normalised to a `Bpath`: a root (the state or a local, which
// includes pointer / slice parameters) and steps (field, constant index, dynamic index, slice range).
//
// `paths_disjoint(a, b)` is *sound*: it answers true only when the two paths denote disjoint storage on every
// execution that reaches the check, and false whenever disjointness is not proved:
//   1. different roots are disjoint: a state, a local variable and every pointer / slice parameter are separate
//      storage on entry (a caller that creates the entry call is responsible; every call inside the package is checked
//      by this very predicate, so the assumption is an obligation on top-level callers only);
//   2. walking both step lists together: distinct fields are disjoint; distinct constant indices are disjoint; two
//      dynamic indices are disjoint when a dominating `if` fact proves `i != j` or `i < j` (only over locals that are
//      never assigned, so the fact cannot go stale); two slice ranges are disjoint when constant bounds or a syntactic
//      split (`xs[:m]`, `xs[m:]`) prove it; an index and a range are disjoint when the index lies outside the range;
//   3. anything else (equal steps are followed, a prefix overlaps) is NOT proved: the caller must fail closed.
//
// Passes (run by the frontend after lowering, in this order):
//   * check every call: the exclusive borrows (pointer arguments, the borrowed state, slices the callee writes) and
//     every aggregate read from a place must be pairwise disjoint, else E_ALIAS_OVERLAP;
//   * scoped borrows `p := &place`: the place is frozen, `p` is a copy; before the first access of the place that
//     is allowed after the borrow's last use a Borrow_Writeback is inserted; before every return / break / continue
//     that leaves the scope and at the end of the block likewise (last created, first written back). An access of the
//     place while the borrow still has a later use is E_BORROW_CONFLICT. A Fault aborts the whole procedure, which
//     discards every pending write-back (stage 6 atomic rollback).

import "core:fmt"

// ---------------------------------------------------------------- paths

Bp_Kind :: enum u8 {
    Field,
    Index_Const,
    Index_Expr,
    Slice_Range,
}

Bp_Step :: struct {
    kind:    Bp_Kind,
    field:   string,
    k:       i128, // Index_Const
    e:       ^Expr, // Index_Expr
    lo, hi:  ^Expr, // Slice_Range (nil: the default bound)
    arr_len: int, // Slice_Range: length of a fixed array base, -1 for a slice base
}

Bpath :: struct {
    is_state: bool,
    local:    int,
    steps:    [dynamic]Bp_Step,
}

Fact_Kind :: enum u8 {
    Neq, // a != b (symmetric)
    Lt, // a < b
    Le, // a <= b
}

Fact :: struct {
    kind: Fact_Kind,
    a, b: ^Expr,
}

Active_Borrow :: struct {
    local:      int,
    path:       Bpath,
    writes:     bool,
    loop_level: int,
    dead:       bool, // written back early or reported
    span:       Source_Span,
}

Bctx :: struct {
    c:          ^Ctx,
    p:          ^Proc_Decl,
    assigned:   map[int]bool, // locals written after their declaration: facts about them go stale
    alias:      map[int]^Expr, // frozen index temporaries -> the stable expression they were initialised with
    facts:      [dynamic]Fact,
    active:     [dynamic]Active_Borrow,
    conts:      [dynamic][]^Stmt, // statements that follow the current one in every enclosing block
    loops:      [dynamic]^Stmt,
    loop_level: int,
}

@(private = "file")
tmp_path :: proc() -> Bpath {
    p := Bpath{}
    p.steps.allocator = context.temp_allocator
    return p
}

// Follow a frozen index temporary to the expression it was initialised with.
@(private = "file")
resolve :: proc(bc: ^Bctx, e: ^Expr) -> ^Expr {
    x := e
    for {
        r, is_ref := x.node.(Local_Ref)
        if !is_ref {
            return x
        }
        init, found := bc.alias[r.id]
        if !found {
            return x
        }
        x = init
    }
}

// An expression whose value cannot change between two evaluations in the procedure.
@(private = "file")
stable_expr :: proc(bc: ^Bctx, e: ^Expr) -> bool {
    if e == nil {
        return false
    }
    switch n in resolve(bc, e).node {
    case Int_Lit, Bool_Lit, Enum_Lit, Const_Ref:
        return true
    case Local_Ref:
        return !bc.assigned[n.id]
    case Unary:
        return stable_expr(bc, n.operand)
    case Binary:
        return stable_expr(bc, n.left) && stable_expr(bc, n.right)
    case Cast:
        return stable_expr(bc, n.operand)
    case Field_Read:
        return stable_expr(bc, n.base)
    case Builtin_Call:
        for a in n.args {
            if !stable_expr(bc, a) {
                return false
            }
        }
        return true
    case State_Read, Call, Struct_Lit, Index_Read, Slice_Expr, Len_Expr, Array_Lit:
        return false
    }
    return false
}

@(private = "file")
expr_equal :: proc(bc: ^Bctx, a_in, b_in: ^Expr) -> bool {
    a, b := resolve(bc, a_in), resolve(bc, b_in)
    if a == b {
        return true
    }
    if !types_equal(a.type, b.type) {
        return false
    }
    switch x in a.node {
    case Int_Lit:
        y, ok := b.node.(Int_Lit)
        return ok && x.value == y.value
    case Bool_Lit:
        y, ok := b.node.(Bool_Lit)
        return ok && x.value == y.value
    case Enum_Lit:
        y, ok := b.node.(Enum_Lit)
        return ok && x.enum_name == y.enum_name && x.value == y.value
    case Const_Ref:
        y, ok := b.node.(Const_Ref)
        return ok && x.value == y.value
    case Local_Ref:
        y, ok := b.node.(Local_Ref)
        return ok && x.id == y.id
    case Unary:
        y, ok := b.node.(Unary)
        return ok && x.op == y.op && x.mode == y.mode && expr_equal(bc, x.operand, y.operand)
    case Binary:
        y, ok := b.node.(Binary)
        return ok && x.op == y.op && x.mode == y.mode && expr_equal(bc, x.left, y.left) && expr_equal(bc, x.right, y.right)
    case Cast:
        y, ok := b.node.(Cast)
        return ok && expr_equal(bc, x.operand, y.operand)
    case Field_Read:
        y, ok := b.node.(Field_Read)
        return ok && x.field == y.field && expr_equal(bc, x.base, y.base)
    case Builtin_Call:
        y, ok := b.node.(Builtin_Call)
        if !ok || x.builtin != y.builtin || len(x.args) != len(y.args) {
            return false
        }
        for arg, i in x.args {
            if !expr_equal(bc, arg, y.args[i]) {
                return false
            }
        }
        return true
    case State_Read, Call, Struct_Lit, Index_Read, Slice_Expr, Len_Expr, Array_Lit:
        return false
    }
    return false
}

@(private = "file")
const_of :: proc(bc: ^Bctx, e: ^Expr) -> (v: i128, ok: bool) {
    if e == nil || !is_const_expr(e) {
        return 0, false
    }
    val, f := eval_const_expr(bc.c.m, e)
    if f.kind != .None {
        return 0, false
    }
    return val.i, true
}

// Normalise a place expression (a chain of field reads, indexings and slicings down to the state or a local).
// `subs` collects the index / bound expressions of the chain.
@(private = "file")
path_of_expr :: proc(bc: ^Bctx, e: ^Expr, out: ^Bpath, subs: ^[dynamic]^Expr) -> bool {
    #partial switch n in e.node {
    case State_Read:
        out.is_state = true
        return true
    case Local_Ref:
        out.local = n.id
        return true
    case Field_Read:
        if !path_of_expr(bc, n.base, out, subs) {
            return false
        }
        append(&out.steps, Bp_Step{kind = .Field, field = n.field})
        return true
    case Index_Read:
        if !path_of_expr(bc, n.base, out, subs) {
            return false
        }
        if subs != nil {
            append(subs, n.index)
        }
        if k, ok := const_of(bc, n.index); ok {
            append(&out.steps, Bp_Step{kind = .Index_Const, k = k})
        } else {
            append(&out.steps, Bp_Step{kind = .Index_Expr, e = n.index})
        }
        return true
    case Slice_Expr:
        if !path_of_expr(bc, n.base, out, subs) {
            return false
        }
        if subs != nil {
            if n.low != nil {
                append(subs, n.low)
            }
            if n.high != nil {
                append(subs, n.high)
            }
        }
        alen := -1
        if n.base.type.kind == .Array {
            alen = n.base.type.array_len
        }
        append(&out.steps, Bp_Step{kind = .Slice_Range, lo = n.low, hi = n.high, arr_len = alen})
        return true
    }
    return false
}

@(private = "file")
path_of_place :: proc(bc: ^Bctx, pl: Place, subs: ^[dynamic]^Expr) -> Bpath {
    out := tmp_path()
    out.is_state = pl.root == .State
    out.local = pl.local if pl.root == .Local else 0
    for step in pl.path {
        switch step.kind {
        case .Field:
            append(&out.steps, Bp_Step{kind = .Field, field = step.field})
        case .Index:
            if subs != nil {
                append(subs, step.index)
            }
            if k, ok := const_of(bc, step.index); ok {
                append(&out.steps, Bp_Step{kind = .Index_Const, k = k})
            } else {
                append(&out.steps, Bp_Step{kind = .Index_Expr, e = step.index})
            }
        }
    }
    return out
}

// ---------------------------------------------------------------- disjointness

@(private = "file")
fact_holds :: proc(bc: ^Bctx, kind: Fact_Kind, a, b: ^Expr) -> bool {
    for f in bc.facts {
        if f.kind != kind {
            continue
        }
        if expr_equal(bc, f.a, a) && expr_equal(bc, f.b, b) {
            return true
        }
        if kind == .Neq && expr_equal(bc, f.a, b) && expr_equal(bc, f.b, a) {
            return true
        }
    }
    return false
}

@(private = "file")
Bound :: struct {
    e:     ^Expr, // symbolic, may be nil
    v:     i128,
    known: bool,
}

@(private = "file")
lo_bound :: proc(bc: ^Bctx, s: Bp_Step) -> Bound {
    if s.lo == nil {
        return Bound{v = 0, known = true}
    }
    if v, ok := const_of(bc, s.lo); ok {
        return Bound{e = s.lo, v = v, known = true}
    }
    return Bound{e = s.lo}
}

@(private = "file")
hi_bound :: proc(bc: ^Bctx, s: Bp_Step) -> Bound {
    if s.hi == nil {
        if s.arr_len >= 0 {
            return Bound{v = i128(s.arr_len), known = true}
        }
        return Bound{}
    }
    if v, ok := const_of(bc, s.hi); ok {
        return Bound{e = s.hi, v = v, known = true}
    }
    return Bound{e = s.hi}
}

// hi <= lo, provably
@(private = "file")
bound_le :: proc(bc: ^Bctx, hi, lo: Bound) -> bool {
    if hi.known && lo.known {
        return hi.v <= lo.v
    }
    if hi.e != nil && lo.e != nil && stable_expr(bc, hi.e) && stable_expr(bc, lo.e) {
        return expr_equal(bc, hi.e, lo.e) || fact_holds(bc, .Lt, hi.e, lo.e) || fact_holds(bc, .Le, hi.e, lo.e)
    }
    return false
}

@(private = "file")
ranges_disjoint :: proc(bc: ^Bctx, a, b: Bp_Step) -> bool {
    return bound_le(bc, hi_bound(bc, a), lo_bound(bc, b)) || bound_le(bc, hi_bound(bc, b), lo_bound(bc, a))
}

// An element index `idx` lies outside the range r.
@(private = "file")
index_outside :: proc(bc: ^Bctx, idx, r: Bp_Step) -> bool {
    lo, hi := lo_bound(bc, r), hi_bound(bc, r)
    if idx.kind == .Index_Const {
        return (lo.known && idx.k < lo.v) || (hi.known && idx.k >= hi.v)
    }
    if !stable_expr(bc, idx.e) {
        return false
    }
    if hi.e != nil && stable_expr(bc, hi.e) && (expr_equal(bc, idx.e, hi.e) || fact_holds(bc, .Le, hi.e, idx.e)) {
        return true
    }
    if lo.e != nil && stable_expr(bc, lo.e) && fact_holds(bc, .Lt, idx.e, lo.e) {
        return true
    }
    return false
}

// Sound: true only when `a` and `b` denote disjoint storage.
paths_disjoint :: proc(bc: ^Bctx, a, b: Bpath) -> bool {
    if a.is_state != b.is_state || (!a.is_state && a.local != b.local) {
        return true // different roots
    }
    n := min(len(a.steps), len(b.steps))
    for k in 0 ..< n {
        x, y := a.steps[k], b.steps[k]
        switch {
        case x.kind == .Field && y.kind == .Field:
            if x.field != y.field {
                return true
            }
        case x.kind == .Index_Const && y.kind == .Index_Const:
            if x.k != y.k {
                return true
            }
        case x.kind == .Index_Expr && y.kind == .Index_Expr:
            if !stable_expr(bc, x.e) || !stable_expr(bc, y.e) {
                return false
            }
            if expr_equal(bc, x.e, y.e) {
                continue // the same element: look inside
            }
            return fact_holds(bc, .Neq, x.e, y.e) || fact_holds(bc, .Lt, x.e, y.e) || fact_holds(bc, .Lt, y.e, x.e)
        case x.kind == .Slice_Range && y.kind == .Slice_Range:
            return ranges_disjoint(bc, x, y) // equal ranges overlap; nothing deeper is claimed
        case x.kind == .Slice_Range && (y.kind == .Index_Const || y.kind == .Index_Expr):
            return index_outside(bc, y, x)
        case y.kind == .Slice_Range && (x.kind == .Index_Const || x.kind == .Index_Expr):
            return index_outside(bc, x, y)
        case:
            return false
        }
    }
    return false // equal prefix: one path contains the other
}

// ---------------------------------------------------------------- facts from conditions

@(private = "file")
add_fact :: proc(bc: ^Bctx, kind: Fact_Kind, a, b: ^Expr) {
    if stable_expr(bc, a) && stable_expr(bc, b) {
        append(&bc.facts, Fact{kind, resolve(bc, a), resolve(bc, b)})
    }
}

// Record what is known when `cond` evaluated to `truth`.
@(private = "file")
add_cond_facts :: proc(bc: ^Bctx, cond: ^Expr, truth: bool) {
    #partial switch n in cond.node {
    case Unary:
        if n.op == .Not {
            add_cond_facts(bc, n.operand, !truth)
        }
    case Binary:
        #partial switch n.op {
        case .And:
            if truth {
                add_cond_facts(bc, n.left, true)
                add_cond_facts(bc, n.right, true)
            }
        case .Or:
            if !truth {
                add_cond_facts(bc, n.left, false)
                add_cond_facts(bc, n.right, false)
            }
        case .Ne:
            if truth {
                add_fact(bc, .Neq, n.left, n.right)
            }
        case .Eq:
            if !truth {
                add_fact(bc, .Neq, n.left, n.right)
            }
        case .Lt:
            if truth {
                add_fact(bc, .Lt, n.left, n.right)
                add_fact(bc, .Le, n.left, n.right)
                add_fact(bc, .Neq, n.left, n.right)
            } else { // !(l < r): r <= l
                add_fact(bc, .Le, n.right, n.left)
            }
        case .Gt:
            if truth {
                add_fact(bc, .Lt, n.right, n.left)
                add_fact(bc, .Le, n.right, n.left)
                add_fact(bc, .Neq, n.left, n.right)
            } else { // !(l > r): l <= r
                add_fact(bc, .Le, n.left, n.right)
            }
        case .Le:
            if truth {
                add_fact(bc, .Le, n.left, n.right)
            } else { // !(l <= r): r < l
                add_fact(bc, .Lt, n.right, n.left)
                add_fact(bc, .Le, n.right, n.left)
                add_fact(bc, .Neq, n.left, n.right)
            }
        case .Ge:
            if truth {
                add_fact(bc, .Le, n.right, n.left)
            } else { // !(l >= r): l < r
                add_fact(bc, .Lt, n.left, n.right)
                add_fact(bc, .Le, n.left, n.right)
                add_fact(bc, .Neq, n.left, n.right)
            }
        }
    }
}

// ---------------------------------------------------------------- accesses

@(private = "file")
collect_expr_paths :: proc(bc: ^Bctx, e: ^Expr, out: ^[dynamic]Bpath) {
    if e == nil {
        return
    }
    path := tmp_path()
    subs := make([dynamic]^Expr, context.temp_allocator)
    if path_of_expr(bc, e, &path, &subs) {
        append(out, path)
        for s in subs {
            collect_expr_paths(bc, s, out)
        }
        return
    }
    switch n in e.node {
    case Int_Lit, Bool_Lit, Enum_Lit, Const_Ref, Local_Ref, State_Read:
    case Field_Read:
        collect_expr_paths(bc, n.base, out)
    case Unary:
        collect_expr_paths(bc, n.operand, out)
    case Binary:
        collect_expr_paths(bc, n.left, out)
        collect_expr_paths(bc, n.right, out)
    case Cast:
        collect_expr_paths(bc, n.operand, out)
    case Call:
        for a in n.args {
            collect_expr_paths(bc, a, out)
        }
    case Builtin_Call:
        for a in n.args {
            collect_expr_paths(bc, a, out)
        }
    case Struct_Lit:
        for f in n.fields {
            collect_expr_paths(bc, f.value, out)
        }
    case Index_Read:
        collect_expr_paths(bc, n.base, out)
        collect_expr_paths(bc, n.index, out)
    case Slice_Expr:
        collect_expr_paths(bc, n.base, out)
        collect_expr_paths(bc, n.low, out)
        collect_expr_paths(bc, n.high, out)
    case Len_Expr:
        collect_expr_paths(bc, n.operand, out)
    case Array_Lit:
        for el in n.elems {
            collect_expr_paths(bc, el, out)
        }
    }
}

@(private = "file")
collect_place_paths :: proc(bc: ^Bctx, pl: Place, out: ^[dynamic]Bpath) {
    subs := make([dynamic]^Expr, context.temp_allocator)
    append(out, path_of_place(bc, pl, &subs))
    for s in subs {
        collect_expr_paths(bc, s, out)
    }
}

@(private = "file")
collect_stmts_paths :: proc(bc: ^Bctx, stmts: []^Stmt, out: ^[dynamic]Bpath) {
    for s in stmts {
        collect_stmt_paths(bc, s, out)
    }
}

// `x = call(..)` writes the local `x`: it is an access like an assignment.
@(private = "file")
collect_dest_path :: proc(bc: ^Bctx, dest: int, out: ^[dynamic]Bpath) {
    if dest >= 0 {
        p := tmp_path()
        p.local = dest
        append(out, p)
    }
}

// Every place a statement (nested statements included) reads or writes.
@(private = "file")
collect_stmt_paths :: proc(bc: ^Bctx, s: ^Stmt, out: ^[dynamic]Bpath) {
    switch n in s.node {
    case Local_Decl:
        collect_expr_paths(bc, n.init, out)
    case Assign:
        collect_place_paths(bc, n.target, out)
        collect_expr_paths(bc, n.value, out)
    case If_Stmt:
        collect_expr_paths(bc, n.cond, out)
        collect_stmts_paths(bc, n.then_body, out)
        collect_stmts_paths(bc, n.else_body, out)
    case Switch_Stmt:
        collect_expr_paths(bc, n.subject, out)
        for sc in n.cases {
            collect_stmts_paths(bc, sc.body, out)
        }
    case Return_Stmt:
        collect_expr_paths(bc, n.value, out)
    case Update_Call:
        st := tmp_path()
        st.is_state = true
        append(out, st) // the whole state is read and replaced
        for a in n.args {
            collect_expr_paths(bc, a, out)
        }
        collect_dest_path(bc, n.dest, out)
    case Call_Stmt:
        for a in n.args {
            collect_expr_paths(bc, a, out)
        }
    case Block:
        collect_stmts_paths(bc, n.body, out)
    case For_Loop_Stmt:
        collect_expr_paths(bc, n.cond, out)
        for inv in n.invariants {
            collect_expr_paths(bc, inv, out)
        }
        collect_expr_paths(bc, n.decreases, out)
        collect_stmts_paths(bc, n.body, out)
        collect_stmts_paths(bc, n.post, out)
    case Borrow_Call:
        if n.has_state {
            collect_place_paths(bc, n.state, out)
        }
        for a in n.args {
            if a.is_borrow {
                collect_place_paths(bc, a.place, out)
            } else {
                collect_expr_paths(bc, a.value, out)
            }
        }
        collect_dest_path(bc, n.dest, out)
    case Borrow_Writeback:
        collect_place_paths(bc, n.target, out)
    case Break_Stmt, Continue_Stmt:
    }
}

// ---------------------------------------------------------------- uses of a local

@(private = "file")
Use_Scan :: struct {
    local: int,
    found: bool,
}

@(private = "file")
use_expr_cb :: proc(e: ^Expr, data: rawptr) {
    us := cast(^Use_Scan)data
    if r, ok := e.node.(Local_Ref); ok && r.id == us.local {
        us.found = true
    }
}

@(private = "file")
place_root_is :: proc(p: Place, local: int) -> bool {
    return p.root == .Local && p.local == local
}

@(private = "file")
use_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    us := cast(^Use_Scan)data
    switch n in s.node {
    case Assign:
        if place_root_is(n.target, us.local) {
            us.found = true
        }
    case Update_Call:
        if n.dest == us.local {
            us.found = true
        }
    case Borrow_Call:
        if n.dest == us.local || (n.has_state && place_root_is(n.state, us.local)) {
            us.found = true
        }
        for a in n.args {
            if a.is_borrow && place_root_is(a.place, us.local) {
                us.found = true
            }
        }
    case Borrow_Writeback:
        if n.local == us.local || place_root_is(n.target, us.local) {
            us.found = true
        }
    case Local_Decl, If_Stmt, Switch_Stmt, Return_Stmt, Call_Stmt, Block, For_Loop_Stmt, Break_Stmt, Continue_Stmt:
    }
}

@(private = "file")
stmts_use_local :: proc(stmts: []^Stmt, local: int) -> bool {
    us := Use_Scan{local = local}
    walk_stmts(stmts, &us, use_expr_cb)
    visit_stmts(stmts, &us, use_stmt_cb)
    return us.found
}

// ---------------------------------------------------------------- call-site disjointness

@(private = "file")
Call_Item :: struct {
    path: Bpath,
    mut:  bool,
    what: string,
}

@(private = "file")
add_value_item :: proc(bc: ^Bctx, items: ^[dynamic]Call_Item, callee: ^Proc_Decl, i: int, a: ^Expr) {
    if a == nil {
        return
    }
    #partial switch a.type.kind {
    case .Slice, .Struct, .Array:
        path := tmp_path()
        if !path_of_expr(bc, a, &path, nil) {
            return // a temporary: it overlaps nothing
        }
        mut := a.type.kind == .Slice && i < callee.param_count && callee.locals[i].mutates
        what := fmt.tprintf("argument %d%s", i + 1, " (a mutable slice)" if mut else "")
        append(items, Call_Item{path, mut, what})
    }
}

@(private = "file")
check_items :: proc(bc: ^Bctx, span: Source_Span, callee: string, items: []Call_Item) {
    for a in 0 ..< len(items) {
        for b in a + 1 ..< len(items) {
            x, y := items[a], items[b]
            if !x.mut && !y.mut {
                continue
            }
            if !paths_disjoint(bc, x.path, y.path) {
                diag(bc.c, .E_ALIAS_OVERLAP, span,
                    "%s and %s of '%s' may overlap and one of them is written: the borrows are not provably disjoint", x.what, y.what, callee)
            }
        }
    }
}

@(private = "file")
Write_Call_Scan :: struct {
    m:     ^Module,
    found: bool,
}

@(private = "file")
write_call_cb :: proc(e: ^Expr, data: rawptr) {
    sc := cast(^Write_Call_Scan)data
    if call, ok := e.node.(Call); ok {
        if callee := find_proc(sc.m, call.callee); callee != nil {
            for i in 0 ..< callee.param_count {
                if callee.locals[i].type.kind == .Slice && callee.locals[i].mutates {
                    sc.found = true
                }
            }
        }
    }
}

// An aggregate (struct, array) read from storage and a later operand that may write storage: whether the aggregate
// is copied before or after that operand ran depends on the ABI of the target (small ones are loaded when the operand
// is evaluated, large ones are passed by reference), so the program is rejected rather than given one meaning.
@(private = "file")
check_aggregate_order :: proc(bc: ^Bctx, span: Source_Span, what: string, operands: []^Expr) {
    for a, i in operands {
        if a == nil || (a.type.kind != .Struct && a.type.kind != .Array) {
            continue
        }
        #partial switch _ in a.node {
        case Call, Struct_Lit, Array_Lit:
            continue // a fresh temporary, nothing to alias
        }
        for b in operands[i + 1:] {
            sc := Write_Call_Scan{m = bc.c.m}
            walk_expr(b, &sc, write_call_cb)
            if sc.found {
                diag(bc.c, .E_ALIAS_OVERLAP, span,
                    "%s: operand %d is an aggregate read from storage and a later operand calls a procedure that writes through a slice; the copy would be taken before or after the write depending on the ABI. Copy the aggregate to a local first", what, i + 1)
                return
            }
        }
    }
}

@(private = "file")
check_call_site :: proc(bc: ^Bctx, span: Source_Span, callee_name: string, args: []^Expr, state_whole: bool) {
    callee := find_proc(bc.c.m, callee_name)
    if callee == nil {
        return
    }
    check_aggregate_order(bc, span, callee_name, args)
    items := make([dynamic]Call_Item, context.temp_allocator)
    if state_whole {
        st := tmp_path()
        st.is_state = true
        append(&items, Call_Item{st, true, "the state"})
    }
    for a, i in args {
        add_value_item(bc, &items, callee, i, a)
    }
    check_items(bc, span, callee_name, items[:])
}

@(private = "file")
check_borrow_call :: proc(bc: ^Bctx, span: Source_Span, n: Borrow_Call) {
    callee := find_proc(bc.c.m, n.callee)
    if callee == nil {
        return
    }
    vals, vals_err := make([]^Expr, len(n.args), context.temp_allocator)
    if vals_err != nil {
        return
    }
    for a, i in n.args {
        if !a.is_borrow {
            vals[i] = a.value
        }
    }
    check_aggregate_order(bc, span, n.callee, vals)
    items := make([dynamic]Call_Item, context.temp_allocator)
    if n.has_state {
        append(&items, Call_Item{path_of_place(bc, n.state, nil), true, "the state argument"})
    }
    for a, i in n.args {
        if a.is_borrow {
            append(&items, Call_Item{path_of_place(bc, a.place, nil), true, fmt.tprintf("argument %d (a pointer)", i + 1)})
        } else {
            add_value_item(bc, &items, callee, i, a.value)
        }
    }
    check_items(bc, span, n.callee, items[:])
}

@(private = "file")
Call_Nodes :: struct {
    out: ^[dynamic]^Expr,
}

@(private = "file")
call_node_cb :: proc(e: ^Expr, data: rawptr) {
    cn := cast(^Call_Nodes)data
    #partial switch _ in e.node {
    case Call, Struct_Lit, Array_Lit:
        append(cn.out, e)
    }
}

@(private = "file")
check_expr_calls :: proc(bc: ^Bctx, e: ^Expr) {
    if e == nil {
        return
    }
    calls := make([dynamic]^Expr, context.temp_allocator)
    cn := Call_Nodes{&calls}
    walk_expr(e, &cn, call_node_cb)
    for ce in calls {
        #partial switch n in ce.node {
        case Call:
            check_call_site(bc, ce.span, n.callee, n.args, false)
        case Struct_Lit:
            // operands in evaluation order
            vals, err := make([]^Expr, len(n.fields), context.temp_allocator)
            if err != nil {
                return
            }
            for k in 0 ..< len(n.fields) {
                i := n.order[k] if n.order != nil else k
                vals[k] = n.fields[i].value
            }
            check_aggregate_order(bc, ce.span, "struct literal", vals)
        case Array_Lit:
            check_aggregate_order(bc, ce.span, "array literal", n.elems)
        }
    }
}

@(private = "file")
check_place_calls :: proc(bc: ^Bctx, p: Place) {
    for step in p.path {
        if step.kind == .Index {
            check_expr_calls(bc, step.index)
        }
    }
}

// The calls of one statement (its own expressions; nested statements are visited by the walk).
@(private = "file")
check_stmt_calls :: proc(bc: ^Bctx, s: ^Stmt) {
    switch n in s.node {
    case Local_Decl:
        check_expr_calls(bc, n.init)
    case Assign:
        check_place_calls(bc, n.target)
        check_expr_calls(bc, n.value)
    case If_Stmt:
        check_expr_calls(bc, n.cond)
    case Switch_Stmt:
        check_expr_calls(bc, n.subject)
    case Return_Stmt:
        check_expr_calls(bc, n.value)
    case Update_Call:
        for a in n.args {
            check_expr_calls(bc, a)
        }
        check_call_site(bc, s.span, n.callee, n.args, true)
    case Call_Stmt:
        for a in n.args {
            check_expr_calls(bc, a)
        }
        check_call_site(bc, s.span, n.callee, n.args, false)
    case For_Loop_Stmt:
        check_expr_calls(bc, n.cond)
    case Borrow_Call:
        for a in n.args {
            if a.is_borrow {
                check_place_calls(bc, a.place)
            } else {
                check_expr_calls(bc, a.value)
            }
        }
        check_borrow_call(bc, s.span, n)
    case Block, Borrow_Writeback, Break_Stmt, Continue_Stmt:
    }
}

// ---------------------------------------------------------------- the pass

@(private = "file")
ends_in_exit :: proc(stmts: []^Stmt) -> bool {
    if len(stmts) == 0 {
        return false
    }
    #partial switch _ in stmts[len(stmts) - 1].node {
    case Break_Stmt, Continue_Stmt:
        return true
    }
    return stmts_always_return(stmts)
}

@(private = "file")
emit_writeback :: proc(bc: ^Bctx, ab: Active_Borrow, sp: Source_Span, out: ^[dynamic]^Stmt) {
    if !ab.writes {
        return
    }
    for info in bc.p.borrows {
        if info.local == ab.local {
            push_stmt(bc.c, out, sp, Borrow_Writeback{ab.local, info.source})
            return
        }
    }
}

@(private = "file")
borrow_name :: proc(bc: ^Bctx, local: int) -> string {
    return bc.p.locals[local].name
}

@(private = "file")
used_later :: proc(bc: ^Bctx, ab: Active_Borrow) -> bool {
    for frame in bc.conts {
        if stmts_use_local(frame, ab.local) {
            return true
        }
    }
    for k in ab.loop_level ..< len(bc.loops) {
        one := [1]^Stmt{bc.loops[k]}
        if stmts_use_local(one[:], ab.local) {
            return true
        }
    }
    return false
}

// An access of a borrowed place: end the borrow early when it is dead, else fail.
@(private = "file")
settle_accesses :: proc(bc: ^Bctx, s: ^Stmt, out: ^[dynamic]^Stmt) {
    if len(bc.active) == 0 {
        return
    }
    paths := make([dynamic]Bpath, context.temp_allocator)
    collect_stmt_paths(bc, s, &paths)
    for k := len(bc.active) - 1; k >= 0; k -= 1 {
        ab := &bc.active[k]
        if ab.dead {
            continue
        }
        touched := false
        for pth in paths {
            if !paths_disjoint(bc, pth, ab.path) {
                touched = true
                break
            }
        }
        if !touched {
            continue
        }
        one := [1]^Stmt{s}
        // a borrow of a part of this borrow (`slot := &t.slots[i]`) keeps this borrow in use while it is live
        family := make(map[int]bool, context.temp_allocator)
        family[ab.local] = true
        for k2 in k + 1 ..< len(bc.active) {
            d := bc.active[k2]
            if !d.dead && !d.path.is_state && family[d.path.local] {
                family[d.local] = true
            }
        }
        needed := false
        for k2 in k ..< len(bc.active) {
            d := bc.active[k2]
            if !d.dead && family[d.local] && (stmts_use_local(one[:], d.local) || used_later(bc, d)) {
                needed = true
            }
        }
        if needed {
            diag(bc.c, .E_BORROW_CONFLICT, s.span,
                "the place borrowed by '%s' (%s:%d:%d) is accessed while '%s' is still used afterwards: use '%s' or the place, not both",
                borrow_name(bc, ab.local), ab.span.file, ab.span.start_line, ab.span.start_col, borrow_name(bc, ab.local), borrow_name(bc, ab.local))
        } else {
            // end the dependent borrows first (last created, first written back)
            for k2 := len(bc.active) - 1; k2 > k; k2 -= 1 {
                if !bc.active[k2].dead && family[bc.active[k2].local] {
                    emit_writeback(bc, bc.active[k2], s.span, out)
                    bc.active[k2].dead = true
                }
            }
            emit_writeback(bc, ab^, s.span, out)
        }
        for k2 in k + 1 ..< len(bc.active) {
            if family[bc.active[k2].local] {
                bc.active[k2].dead = true
            }
        }
        ab.dead = true
    }
}

// Does evaluating `e` call a procedure that writes through one of its slice parameters (the only effect an
// expression has)?
@(private = "file")
has_slice_writing_call :: proc(m: ^Module, e: ^Expr) -> bool {
    found := false
    scan :: proc(x: ^Expr, data: rawptr) {
        st := cast(^struct{m: ^Module, found: ^bool})data
        if call, ok := x.node.(Call); ok {
            if callee := find_proc(st.m, call.callee); callee != nil {
                for a, i in call.args {
                    if a.type.kind == .Slice && i < callee.param_count && callee.locals[i].mutates {
                        st.found^ = true
                    }
                }
            }
        }
    }
    st := struct{m: ^Module, found: ^bool}{m, &found}
    walk_expr(e, &st, scan)
    return found
}

// The rebuilt statement lists must not silently lose a statement.
@(private = "file")
keep_stmt :: proc(bc: ^Bctx, out: ^[dynamic]^Stmt, s: ^Stmt) {
    if _, err := append(out, s); err != nil {
        bc.c.m.rejected = true
    }
}

@(private = "file")
process_stmt :: proc(bc: ^Bctx, s: ^Stmt, out: ^[dynamic]^Stmt) {
    settle_accesses(bc, s, out)
    check_stmt_calls(bc, s)
    switch &n in s.node {
    case Local_Decl:
        keep_stmt(bc, out, s)
        for info in bc.p.borrows {
            if info.local == n.local {
                ab := Active_Borrow{local = n.local, path = path_of_place(bc, info.source, nil), writes = info.writes,
                                    loop_level = bc.loop_level, span = info.span}
                append(&bc.active, ab)
            }
        }
    case Assign, Update_Call, Call_Stmt, Borrow_Call, Borrow_Writeback:
        keep_stmt(bc, out, s)
    case If_Stmt:
        facts_mark := len(bc.facts)
        add_cond_facts(bc, n.cond, true)
        then_out := process_block(bc, n.then_body)
        resize(&bc.facts, facts_mark)
        add_cond_facts(bc, n.cond, false)
        else_out := process_block(bc, n.else_body)
        resize(&bc.facts, facts_mark)
        n.then_body, n.else_body = then_out, else_out
        keep_stmt(bc, out, s)
        // `if c { return }` : the rest of the block runs under `!c`
        if len(n.else_body) == 0 && ends_in_exit(n.then_body) {
            add_cond_facts(bc, n.cond, false)
        } else if len(n.else_body) > 0 && ends_in_exit(n.else_body) && !ends_in_exit(n.then_body) {
            add_cond_facts(bc, n.cond, true)
        }
    case Switch_Stmt:
        for &sc in n.cases {
            sc.body = process_block(bc, sc.body)
        }
        keep_stmt(bc, out, s)
    case Block:
        n.body = process_block(bc, n.body)
        keep_stmt(bc, out, s)
    case For_Loop_Stmt:
        facts_mark := len(bc.facts)
        add_cond_facts(bc, n.cond, true)
        _, loop_err := append(&bc.loops, s)
        bc.loop_level += 1
        n.body = process_block(bc, n.body)
        n.post = process_block(bc, n.post)
        bc.loop_level -= 1
        if loop_err == nil {
            pop(&bc.loops)
        }
        resize(&bc.facts, facts_mark)
        keep_stmt(bc, out, s)
    case Return_Stmt:
        // The result is evaluated before the borrows end: `return f(p.arr[:])` may write through `p`, and that write
        // must reach the borrowed place. Hoist the value into a temporary ahead of the write-backs.
        pending := false
        for ab in bc.active {
            if !ab.dead && ab.writes {
                pending = true
            }
        }
        if pending && n.value != nil && has_slice_writing_call(bc.c.m, n.value) {
            tmp := len(bc.p.locals)
            if _, err := append(&bc.p.locals, Local{tmp, "_ret", n.value.type, false, false}); err != nil {
                bc.c.m.rejected = true
            } else if push_stmt(bc.c, out, s.span, Local_Decl{tmp, n.value}) {
                n.value = new_expr(bc.c, n.value.span, n.value.type, Local_Ref{tmp, "_ret"})
            }
        }
        for k := len(bc.active) - 1; k >= 0; k -= 1 {
            if !bc.active[k].dead {
                emit_writeback(bc, bc.active[k], s.span, out)
            }
        }
        keep_stmt(bc, out, s)
    case Break_Stmt, Continue_Stmt:
        for k := len(bc.active) - 1; k >= 0; k -= 1 {
            if !bc.active[k].dead && bc.active[k].loop_level >= bc.loop_level {
                emit_writeback(bc, bc.active[k], s.span, out)
            }
        }
        keep_stmt(bc, out, s)
    }
}

@(private = "file")
process_block :: proc(bc: ^Bctx, stmts: []^Stmt) -> []^Stmt {
    out := make([dynamic]^Stmt)
    active_mark := len(bc.active)
    facts_mark := len(bc.facts)
    for s, i in stmts {
        _, cont_err := append(&bc.conts, stmts[i + 1:])
        process_stmt(bc, s, &out)
        if cont_err == nil {
            pop(&bc.conts)
        }
    }
    if !ends_in_exit(out[:]) {
        sp := stmts[len(stmts) - 1].span if len(stmts) > 0 else Source_Span{}
        for k := len(bc.active) - 1; k >= active_mark; k -= 1 {
            if !bc.active[k].dead {
                emit_writeback(bc, bc.active[k], sp, &out)
            }
        }
    }
    resize(&bc.active, active_mark)
    resize(&bc.facts, facts_mark)
    return out[:]
}

// ---------------------------------------------------------------- driver

@(private = "file")
Write_Scan :: struct {
    bc: ^Bctx,
}

@(private = "file")
write_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    ws := cast(^Write_Scan)data
    bc := ws.bc
    mark :: proc(bc: ^Bctx, id: int) {
        bc.assigned[id] = true
    }
    switch n in s.node {
    case Assign:
        if n.target.root == .Local {
            mark(bc, n.target.local)
        }
    case Update_Call:
        if n.dest >= 0 {
            mark(bc, n.dest)
        }
    case Borrow_Call:
        if n.dest >= 0 {
            mark(bc, n.dest)
        }
        if n.has_state && n.state.root == .Local {
            mark(bc, n.state.local)
        }
        for a in n.args {
            if a.is_borrow && a.place.root == .Local {
                mark(bc, a.place.local)
            }
        }
    case Borrow_Writeback:
        if n.target.root == .Local {
            mark(bc, n.target.local)
        }
    case Call_Stmt:
        mark_slice_writes(bc, n.callee, n.args)
    case Local_Decl, If_Stmt, Switch_Stmt, Return_Stmt, Block, For_Loop_Stmt, Break_Stmt, Continue_Stmt:
    }
    // a call that passes a mutable slice of a local writes that local
    #partial switch n in s.node {
    case Update_Call:
        mark_slice_writes(bc, n.callee, n.args)
    case Borrow_Call:
        vals, err := make([]^Expr, len(n.args), context.temp_allocator)
        if err != nil {
            return
        }
        for a, i in n.args {
            if !a.is_borrow {
                vals[i] = a.value
            }
        }
        mark_slice_writes(bc, n.callee, vals)
    }
}

// The local a (slice of a) place expression is rooted at, or -1.
@(private = "file")
expr_root_local :: proc(e: ^Expr) -> int {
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

// A slice argument the callee writes through is a write of the local it views.
@(private = "file")
mark_slice_writes :: proc(bc: ^Bctx, callee_name: string, args: []^Expr) {
    callee := find_proc(bc.c.m, callee_name)
    if callee == nil {
        return
    }
    for a, i in args {
        if a == nil || a.type.kind != .Slice || i >= callee.param_count || !callee.locals[i].mutates {
            continue
        }
        if root := expr_root_local(a); root >= 0 {
            bc.assigned[root] = true
        }
    }
}

@(private = "file")
call_write_cb :: proc(e: ^Expr, data: rawptr) {
    ws := cast(^Write_Scan)data
    if call, ok := e.node.(Call); ok {
        mark_slice_writes(ws.bc, call.callee, call.args)
    }
}

@(private = "file")
alias_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    ws := cast(^Write_Scan)data
    if d, ok := s.node.(Local_Decl); ok && ws.bc.p.locals[d.local].name == "_idx" {
        ws.bc.alias[d.local] = d.init
    }
}

// Slice parameters written through a pointer argument (`f(&xs[i])`) count as mutated.
@(private = "file")
mark_slice_borrows :: proc(p: ^Proc_Decl) {
    mark_place :: proc(p: ^Proc_Decl, pl: Place) {
        if pl.root == .Local && len(pl.path) > 0 && pl.path[0].kind == .Index && p.locals[pl.local].type.kind == .Slice {
            p.locals[pl.local].mutates = true
        }
    }
    scan :: proc(p: ^Proc_Decl, stmts: []^Stmt) {
        for s in stmts {
            switch n in s.node {
            case Borrow_Call:
                for a in n.args {
                    if a.is_borrow {
                        mark_place(p, a.place)
                    }
                }
            case If_Stmt:
                scan(p, n.then_body)
                scan(p, n.else_body)
            case Switch_Stmt:
                for sc in n.cases {
                    scan(p, sc.body)
                }
            case Block:
                scan(p, n.body)
            case For_Loop_Stmt:
                scan(p, n.body)
                scan(p, n.post)
            case Local_Decl, Assign, Return_Stmt, Update_Call, Call_Stmt, Break_Stmt, Continue_Stmt, Borrow_Writeback:
            }
        }
    }
    scan(p, p.body)
}

// Run the call-site disjointness checks and the scoped-borrow write-back insertion on every procedure.
// Needs classify_slice_mutation to have run (it knows which slice parameters are written).
check_borrows :: proc(c: ^Ctx) {
    for &p in c.m.procs {
        if !p.valid {
            continue
        }
        bc := Bctx{c = c, p = &p}
        bc.assigned.allocator = context.temp_allocator
        bc.alias.allocator = context.temp_allocator
        bc.facts.allocator = context.temp_allocator
        bc.active.allocator = context.temp_allocator
        bc.conts.allocator = context.temp_allocator
        bc.loops.allocator = context.temp_allocator
        ws := Write_Scan{&bc}
        visit_stmts(p.body, &ws, write_stmt_cb)
        walk_stmts(p.body, &ws, call_write_cb)
        visit_stmts(p.body, &ws, alias_stmt_cb)
        for &info in p.borrows {
            info.writes = bc.assigned[info.local]
        }
        // a borrow of (a part of) another borrow's local writes that local when it is written back itself
        for {
            changed := false
            for outer in p.borrows {
                if !outer.writes || outer.source.root != .Local {
                    continue
                }
                for &inner in p.borrows {
                    if inner.local == outer.source.local && !inner.writes {
                        inner.writes = true
                        changed = true
                    }
                }
            }
            if !changed {
                break
            }
        }
        // a local that changes through a writing borrow is assigned (at the write-back): facts about it go stale
        for info in p.borrows {
            if info.writes && info.source.root == .Local {
                bc.assigned[info.source.local] = true
            }
        }
        p.body = process_block(&bc, p.body)
    }
}

// Param_Mode of the slice parameters (known once the written slices are classified).
finalize_param_modes :: proc(c: ^Ctx) {
    for &p in c.m.procs {
        if !p.valid {
            continue
        }
        for i in 0 ..< p.param_count {
            if i >= len(p.param_modes) {
                break
            }
            if p.locals[i].type.kind == .Slice {
                p.param_modes[i] = .Mut_Slice if p.locals[i].mutates else .Shared_Slice
            }
        }
    }
}

// Borrow-related slice parameter writes through pointer arguments, then the modes.
classify_borrow_slices :: proc(c: ^Ctx) {
    for &p in c.m.procs {
        if p.valid {
            mark_slice_borrows(&p)
        }
    }
}
