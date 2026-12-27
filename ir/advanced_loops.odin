package ir

// Advanced fragment, stage 11: recursion groups, explicit loop state and the
// list of loops / recursive procedures without an explicit finite bound.
//
// Termination story (reference semantics: eval.odin):
//   * every loop has a measure that must strictly decrease (`spec.decreases`,
//     or the one derived from `for i in lo..<hi`) and/or a finite bound
//     (`spec.bound(K)`, or the exact trip count of a constant range);
//   * every recursive procedure has a measure that must strictly decrease on
//     each call inside its recursive group, and may carry `spec.bound(D)`.
//   Measures are exact integers; a violated check is a Fault, never a silent
//   truncation, and nothing here invents a default bound.

import "core:mem"
import "core:fmt"
import "core:slice"

// ---------------------------------------------------------------- recursion

@(private = "file")
Tarjan :: struct {
    adj:     [][dynamic]int,
    index:   []int,
    low:     []int,
    on:      []bool,
    comp:    []int,
    stack:   [dynamic]int,
    counter: int,
    ncomp:   int,
}

@(private = "file")
tarjan_visit :: proc(t: ^Tarjan, v: int) {
    t.index[v] = t.counter
    t.low[v] = t.counter
    t.counter += 1
    append(&t.stack, v)
    t.on[v] = true
    for w in t.adj[v] {
        if t.index[w] < 0 {
            tarjan_visit(t, w)
            t.low[v] = min(t.low[v], t.low[w])
        } else if t.on[w] {
            t.low[v] = min(t.low[v], t.index[w])
        }
    }
    if t.low[v] == t.index[v] {
        for len(t.stack) > 0 { // a refused push left its vertex out
            w := pop(&t.stack)
            t.on[w] = false
            t.comp[w] = t.ncomp
            if w == v {
                break
            }
        }
        t.ncomp += 1
    }
}

// Strongly connected components of the call graph, then the stage 11 rules:
//   * a recursive procedure (alone or in a mutual group) needs a leading
//     spec.decreases (E_RECURSION_NO_MEASURE)
//   * every procedure of a group carries the same spec.bound, or none
//     (E_SPEC_INVALID): the bound limits the nesting depth of the whole group
//   * spec.decreases / spec.bound on a procedure that is not recursive is
//     E_SPEC_PLACEMENT (it has no meaning there)
// Fills Proc_Decl.is_recursive and scc_id (components numbered in order of their
// first procedure).
check_recursion_advanced :: proc(c: ^Ctx) {
    m := c.m
    n := len(m.procs)
    if n == 0 {
        return
    }
    scratch := context.temp_allocator
    adj, adj_err := make([][dynamic]int, n, scratch)
    index, index_err := make([]int, n, scratch)
    low, low_err := make([]int, n, scratch)
    on, on_err := make([]bool, n, scratch)
    comp, comp_err := make([]int, n, scratch)
    self_call, self_err := make([]bool, n, scratch)
    if adj_err != nil || index_err != nil || low_err != nil || on_err != nil || comp_err != nil || self_err != nil {
        return // the gate has rejected the module
    }
    t := Tarjan{adj = adj, index = index, low = low, on = on, comp = comp}
    t.stack.allocator = scratch
    for i in 0 ..< n {
        t.index[i] = -1
        t.adj[i].allocator = context.temp_allocator
        for site in m.procs[i].callees {
            j := proc_index_of(m, site.callee)
            if j >= 0 {
                append(&t.adj[i], j)
                if j == i {
                    self_call[i] = true
                }
            }
        }
    }
    for i in 0 ..< n {
        if t.index[i] < 0 {
            tarjan_visit(&t, i)
        }
    }
    // renumber: components in order of their first procedure
    renum, renum_err := make([]int, t.ncomp, context.temp_allocator)
    size, size_err := make([]int, t.ncomp, context.temp_allocator)
    if renum_err != nil || size_err != nil {
        return
    }
    for k in 0 ..< t.ncomp {
        renum[k] = -1
    }
    next_id := 0
    for i in 0 ..< n {
        k := t.comp[i]
        if renum[k] < 0 {
            renum[k] = next_id
            next_id += 1
        }
        size[k] += 1
    }
    for i in 0 ..< n {
        p := &m.procs[i]
        k := t.comp[i]
        p.scc_id = renum[k]
        p.is_recursive = size[k] > 1 || self_call[i]
    }

    clean := module_ok(m) // do not pile onto other errors
    first_in_group := make(map[int]int, context.temp_allocator)
    for i in 0 ..< n {
        p := &m.procs[i]
        if !p.valid {
            continue
        }
        if !p.is_recursive {
            if p.spec_span.start_line > 0 {
                diag(c, .E_SPEC_PLACEMENT, p.spec_span,
                    "spec.decreases / spec.bound belong to a recursive procedure; '%s' is not recursive", p.name)
            }
            continue
        }
        if !clean {
            continue
        }
        if p.decreases == nil {
            group := ""
            for j in 0 ..< n {
                if t.comp[j] == t.comp[i] {
                    group = fmt.aprintf("%s%s%s", group, "" if group == "" else ", ", m.procs[j].name)
                }
            }
            diag(c, .E_RECURSION_NO_MEASURE, p.span,
                "recursive procedure '%s' (recursive group: %s) needs `spec.decreases(measure)` as its first statement", p.name, group)
            continue
        }
        if first, seen := first_in_group[p.scc_id]; seen {
            f := &m.procs[first]
            if f.rec_bound.kind != p.rec_bound.kind || f.rec_bound.limit != p.rec_bound.limit {
                diag(c, .E_SPEC_INVALID, p.span,
                    "'%s' and '%s' are mutually recursive and must carry the same spec.bound", f.name, p.name)
            }
        } else {
            first_in_group[p.scc_id] = i
        }
    }
}

// ---------------------------------------------------------------- loop state

@(private = "file")
Loop_Scan :: struct {
    p:             ^Proc_Decl,
    declared:      map[int]bool,
    assigned:      map[int]bool,
    borrows:       map[int]bool,
    mutates_state: bool,
    has_break:     bool,
    has_return:    bool,
}

// A place written by a Borrow_Call or a Borrow_Writeback.
@(private = "file")
note_place_write :: proc(sc: ^Loop_Scan, pl: Place) {
    if pl.root == .State {
        sc.mutates_state = true
    } else if sc.p.locals[pl.local].type.kind == .Slice {
        sc.borrows[pl.local] = true
    } else {
        sc.assigned[pl.local] = true
    }
}

@(private = "file")
scan_loop_stmts :: proc(sc: ^Loop_Scan, stmts: []^Stmt, nested: bool) {
    for s in stmts {
        switch n in s.node {
        case Local_Decl:
            sc.declared[n.local] = true
        case Assign:
            if n.target.root == .State {
                sc.mutates_state = true
            } else if sc.p.locals[n.target.local].type.kind == .Slice {
                sc.borrows[n.target.local] = true
            } else {
                sc.assigned[n.target.local] = true
            }
        case Update_Call:
            sc.mutates_state = true
            if n.dest >= 0 {
                sc.assigned[n.dest] = true
            }
        case Borrow_Call:
            if n.dest >= 0 {
                sc.assigned[n.dest] = true
            }
            if n.has_state {
                note_place_write(sc, n.state)
            }
            for a in n.args {
                if a.is_borrow {
                    note_place_write(sc, a.place)
                }
            }
        case Borrow_Writeback:
            note_place_write(sc, n.target)
        case Call_Stmt, Continue_Stmt:
        case If_Stmt:
            scan_loop_stmts(sc, n.then_body, nested)
            scan_loop_stmts(sc, n.else_body, nested)
        case Switch_Stmt:
            for cs in n.cases {
                scan_loop_stmts(sc, cs.body, nested)
            }
        case Block:
            scan_loop_stmts(sc, n.body, nested)
        case For_Loop_Stmt:
            scan_loop_stmts(sc, n.body, true)
            scan_loop_stmts(sc, n.post, true)
        case Return_Stmt:
            sc.has_return = true
        case Break_Stmt:
            if !nested {
                sc.has_break = true
            }
        }
    }
}

@(private = "file")
sorted_keys :: proc(m: map[int]bool) -> []int {
    out, err := make([]int, len(m))
    if err != nil {
        return nil
    }
    i := 0
    for k in m {
        out[i] = k
        i += 1
    }
    slice.sort(out)
    return out
}

@(private = "file")
View_None :: struct {}
@(private = "file")
View_Local :: struct {
    id: int,
}
@(private = "file")
View_State :: struct {}
@(private = "file")
View_Root :: union {
    View_None,
    View_Local,
    View_State,
}

// The storage a (view of a) place expression is rooted at.
@(private = "file")
view_root :: proc(e: ^Expr) -> View_Root {
    x := e
    for x != nil {
        #partial switch n in x.node {
        case Local_Ref:
            return View_Local{n.id}
        case State_Read:
            return View_State{}
        case Field_Read:
            x = n.base
        case Index_Read:
            x = n.base
        case Slice_Expr:
            x = n.base
        case:
            return View_None{}
        }
    }
    return View_None{}
}

@(private = "file")
analyze_loop :: proc(m: ^Module, p: ^Proc_Decl, lp: ^For_Loop_Stmt) {
    sc := Loop_Scan{p = p}
    sc.declared.allocator = context.temp_allocator
    sc.assigned.allocator = context.temp_allocator
    sc.borrows.allocator = context.temp_allocator
    scan_loop_stmts(&sc, lp.body, false)
    scan_loop_stmts(&sc, lp.post, false)
    // storage handed as a slice view to a callee that writes through its parameter: a slice parameter (or a part of
    // one), a local array, or the state (`bump(s.arr[:])`). The loop condition is evaluated every iteration too.
    cond_stmt := Stmt{span = lp.cond.span if lp.cond != nil else Source_Span{}, node = Return_Stmt{value = lp.cond}}
    cond_part := [1]^Stmt{&cond_stmt}
    parts := [3][]^Stmt{lp.body, lp.post, cond_part[:]}
    for stmts in parts {
        for ci in collect_calls_in(stmts, context.temp_allocator) {
            callee := find_proc(m, ci.callee)
            if callee == nil {
                continue
            }
            for a, i in ci.args {
                if a == nil || a.type.kind != .Slice || i >= callee.param_count || !callee.locals[i].mutates {
                    continue
                }
                switch root in view_root(a) {
                case View_Local:
                    if p.locals[root.id].type.kind == .Slice {
                        sc.borrows[root.id] = true
                    } else {
                        sc.assigned[root.id] = true
                    }
                case View_State:
                    sc.mutates_state = true
                case View_None:
                }
            }
        }
    }
    for k in sc.declared {
        delete_key(&sc.assigned, k)
    }
    lp.state_locals = sorted_keys(sc.assigned)
    lp.mut_borrows = sorted_keys(sc.borrows)
    lp.mutates_state = sc.mutates_state
    lp.has_break = sc.has_break
    lp.has_return = sc.has_return
}

@(private = "file")
analyze_loops_in :: proc(m: ^Module, p: ^Proc_Decl, stmts: []^Stmt) {
    for s in stmts {
        if lp, ok := &s.node.(For_Loop_Stmt); ok {
            analyze_loop(m, p, lp)
            analyze_loops_in(m, p, lp.body)
            analyze_loops_in(m, p, lp.post)
            continue
        }
        #partial switch n in s.node {
        case If_Stmt:
            analyze_loops_in(m, p, n.then_body)
            analyze_loops_in(m, p, n.else_body)
        case Switch_Stmt:
            for cs in n.cases {
                analyze_loops_in(m, p, cs.body)
            }
        case Block:
            analyze_loops_in(m, p, n.body)
        }
    }
}

// Compute the explicit functional state of every loop (For_Loop_Stmt.state_locals
// and friends). Needs classify_slice_mutation to have run.
analyze_loops :: proc(c: ^Ctx) {
    for &p in c.m.procs {
        if p.valid {
            analyze_loops_in(c.m, &p, p.body)
        }
    }
}

// ---------------------------------------------------------------- explicit bounds

Bound_Gap :: struct {
    proc_name: string,
    span:      Source_Span,
    is_loop:   bool, // else a recursive procedure
}

// Every dynamic loop and every recursive procedure that carries no explicit
// finite bound (no spec.bound and, for a loop, no constant range). Lean
// extraction proves these terminating through their measure; an extractor that
// cannot (Quint 0.35 has neither recursion nor unbounded folds) must reject
// them with E_QUINT_REQUIRES_BOUND instead of inventing a bound.
find_bound_gaps :: proc(m: ^Module, allocator := context.allocator) -> (gaps: []Bound_Gap, err: mem.Allocator_Error) #optional_allocator_error {
    refused := false
    gate := Alloc_Gate{allocator, &refused}
    out := make([dynamic]Bound_Gap, gate_allocator(&gate))
    defer delete(out)
    for &p in m.procs {
        if !p.valid {
            continue
        }
        if p.is_recursive && p.rec_bound.kind == .None {
            append(&out, Bound_Gap{p.name, p.span, false})
        }
        gaps_in(&out, p.name, p.body)
    }
    if refused {
        return nil, .Out_Of_Memory
    }
    // An exact copy: the caller's delete then frees the size that was allocated.
    gaps = slice.clone(out[:], gate_allocator(&gate)) or_return
    return
}

@(private = "file")
gaps_in :: proc(out: ^[dynamic]Bound_Gap, name: string, stmts: []^Stmt) {
    for s in stmts {
        #partial switch n in s.node {
        case For_Loop_Stmt:
            if n.bound.kind == .None {
                append(out, Bound_Gap{name, s.span, true})
            }
            gaps_in(out, name, n.body)
        case If_Stmt:
            gaps_in(out, name, n.then_body)
            gaps_in(out, name, n.else_body)
        case Switch_Stmt:
            for cs in n.cases {
                gaps_in(out, name, cs.body)
            }
        case Block:
            gaps_in(out, name, n.body)
        }
    }
}
