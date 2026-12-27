package ir

// Structural checks that run after lowering:
//   * check_recursion   rejects (mutual) recursion with the call site as position
//   * validate_module   independently re-checks that the finished IR is
//                       well typed and well formed (no Invalid/Untyped types,
//                       consistent operands, guards present, exhaustive switches)
//   * collect_obligations lists every explicit overflow / partial-operation
//                       obligation the IR carries.
//
// The rejection of unsupported *syntax* (aliasing, effects, loops, ...) happens
// during lowering because it needs the scope information that lowering has;
// every such rejection uses a stable Diag_Code (see types.odin).

import "core:slice"
import "core:mem"
import "core:fmt"

// ---------------------------------------------------------------- recursion

check_recursion :: proc(c: ^Ctx) {
    m := c.m
    state, err := make([]u8, len(m.procs)) // 0 new, 1 on the stack, 2 done
    if err != nil {
        return // the gate has rejected the module
    }
    stack: [dynamic]int
    for i in 0 ..< len(m.procs) {
        if state[i] == 0 {
            recursion_dfs(c, i, state, &stack)
        }
    }
}

proc_index_of :: proc(m: ^Module, name: string) -> int {
    for p, i in m.procs {
        if p.name == name {
            return i
        }
    }
    return -1
}

recursion_dfs :: proc(c: ^Ctx, i: int, state: []u8, stack: ^[dynamic]int) {
    m := c.m
    state[i] = 1
    _, push_err := append(stack, i)
    for site in m.procs[i].callees {
        j := proc_index_of(m, site.callee)
        if j < 0 {
            continue
        }
        if state[j] == 1 {
            path := ""
            started := false
            for k in stack^ {
                if k == j {
                    started = true
                }
                if started {
                    path = fmt.aprintf("%s%s -> ", path, m.procs[k].name)
                }
            }
            path = fmt.aprintf("%s%s", path, m.procs[j].name)
            diag(c, .E_RECURSION, site.span, "recursion is not supported: %s", path)
        } else if state[j] == 0 {
            recursion_dfs(c, j, state, stack)
        }
    }
    if push_err == nil {
        pop(stack)
    }
    state[i] = 2
}

// ---------------------------------------------------------------- walking

Walk_Fn :: #type proc(e: ^Expr, data: rawptr)

walk_expr :: proc(e: ^Expr, data: rawptr, f: Walk_Fn) {
    if e == nil {
        return
    }
    f(e, data)
    switch n in e.node {
    case Int_Lit, Bool_Lit, Enum_Lit, Const_Ref, Local_Ref, State_Read:
    case Field_Read:
        walk_expr(n.base, data, f)
    case Unary:
        walk_expr(n.operand, data, f)
    case Binary:
        walk_expr(n.left, data, f)
        walk_expr(n.right, data, f)
    case Cast:
        walk_expr(n.operand, data, f)
    case Call:
        for a in n.args {
            walk_expr(a, data, f)
        }
    case Builtin_Call:
        for a in n.args {
            walk_expr(a, data, f)
        }
    case Struct_Lit:
        for fi in n.fields {
            walk_expr(fi.value, data, f)
        }
    case Index_Read:
        walk_expr(n.base, data, f)
        walk_expr(n.index, data, f)
    case Slice_Expr:
        walk_expr(n.base, data, f)
        walk_expr(n.low, data, f)
        walk_expr(n.high, data, f)
    case Len_Expr:
        walk_expr(n.operand, data, f)
    case Array_Lit:
        for el in n.elems {
            walk_expr(el, data, f)
        }
    }
}

// Call `f` on every statement, nested ones included.
Stmt_Visit_Fn :: #type proc(s: ^Stmt, data: rawptr)

visit_stmts :: proc(stmts: []^Stmt, data: rawptr, f: Stmt_Visit_Fn) {
    for s in stmts {
        f(s, data)
        switch n in s.node {
        case Local_Decl, Assign, Return_Stmt, Update_Call, Call_Stmt, Break_Stmt, Continue_Stmt, Borrow_Call, Borrow_Writeback:
        case If_Stmt:
            visit_stmts(n.then_body, data, f)
            visit_stmts(n.else_body, data, f)
        case Switch_Stmt:
            for sc in n.cases {
                visit_stmts(sc.body, data, f)
            }
        case Block:
            visit_stmts(n.body, data, f)
        case For_Loop_Stmt:
            visit_stmts(n.body, data, f)
            visit_stmts(n.post, data, f)
        }
    }
}

walk_stmts :: proc(stmts: []^Stmt, data: rawptr, f: Walk_Fn) {
    for s in stmts {
        switch n in s.node {
        case Break_Stmt, Continue_Stmt:
        case Local_Decl:
            walk_expr(n.init, data, f)
        case Assign:
            for step in n.target.path {
                if step.kind == .Index {
                    walk_expr(step.index, data, f)
                }
            }
            walk_expr(n.value, data, f)
        case Call_Stmt:
            for a in n.args {
                walk_expr(a, data, f)
            }
        case For_Loop_Stmt:
            walk_expr(n.cond, data, f)
            for inv in n.invariants {
                walk_expr(inv, data, f)
            }
            walk_expr(n.decreases, data, f)
            walk_stmts(n.body, data, f)
            walk_stmts(n.post, data, f)
        case If_Stmt:
            walk_expr(n.cond, data, f)
            walk_stmts(n.then_body, data, f)
            walk_stmts(n.else_body, data, f)
        case Switch_Stmt:
            walk_expr(n.subject, data, f)
            for sc in n.cases {
                walk_stmts(sc.body, data, f)
            }
        case Return_Stmt:
            walk_expr(n.value, data, f)
        case Update_Call:
            for a in n.args {
                walk_expr(a, data, f)
            }
        case Borrow_Call:
            if n.has_state {
                walk_place_indexes(n.state, data, f)
            }
            for a in n.args {
                if a.is_borrow {
                    walk_place_indexes(a.place, data, f)
                } else {
                    walk_expr(a.value, data, f)
                }
            }
        case Borrow_Writeback:
            walk_place_indexes(n.target, data, f)
        case Block:
            walk_stmts(n.body, data, f)
        }
    }
}

walk_place_indexes :: proc(p: Place, data: rawptr, f: Walk_Fn) {
    for step in p.path {
        if step.kind == .Index {
            walk_expr(step.index, data, f)
        }
    }
}

// ---------------------------------------------------------------- obligations

Obligation_Kind :: enum u8 {
    No_Overflow,     // checked + - * or unary -: result must be representable
    Div_Nonzero,     // divisor != 0
    Div_No_Overflow, // !(lhs == MIN && rhs == -1)
    Shift_In_Range,  // 0 <= shift < width
    Index_In_Bounds, // 0 <= index < len (read or write)
    Slice_In_Bounds, // 0 <= lo <= hi <= len
    Len_In_Range,    // len fits the target integer type
}

Obligation :: struct {
    proc_name: string,
    kind:      Obligation_Kind,
    span:      Source_Span,
    type:      Type, // type of the operation
}

@(private = "file")
Collect :: struct {
    name: string,
    out:  ^[dynamic]Obligation,
}

@(private = "file")
collect_cb :: proc(e: ^Expr, data: rawptr) {
    c := cast(^Collect)data
    #partial switch n in e.node {
    case Unary:
        if n.op == .Neg && n.mode == .Checked {
            append(c.out, Obligation{c.name, .No_Overflow, e.span, e.type})
        }
    case Binary:
        switch n.op {
        case .Add, .Sub, .Mul:
            if n.mode == .Checked {
                append(c.out, Obligation{c.name, .No_Overflow, e.span, e.type})
            }
        case .Div, .Rem:
            if .Div_By_Zero in n.guards {
                append(c.out, Obligation{c.name, .Div_Nonzero, e.span, e.type})
            }
            if .Div_Overflow in n.guards {
                append(c.out, Obligation{c.name, .Div_No_Overflow, e.span, e.type})
            }
        case .Shl, .Shr:
            if .Shift_Range in n.guards {
                append(c.out, Obligation{c.name, .Shift_In_Range, e.span, e.type})
            }
        case .Bit_And, .Bit_Or, .Bit_Xor, .Bit_And_Not, .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .And, .Or:
        }
    case Index_Read:
        append(c.out, Obligation{c.name, .Index_In_Bounds, e.span, e.type})
    case Slice_Expr:
        append(c.out, Obligation{c.name, .Slice_In_Bounds, e.span, e.type})
    case Len_Expr:
        append(c.out, Obligation{c.name, .Len_In_Range, e.span, e.type})
    }
}

@(private = "file")
collect_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    c := cast(^Collect)data
    if a, ok := s.node.(Assign); ok {
        for step in a.target.path {
            if step.kind == .Index {
                append(c.out, Obligation{c.name, .Index_In_Bounds, step.span, step.index.type})
            }
        }
    }
    // a borrowed place is resolved (and its indices checked) when the call starts
    if bc, ok := s.node.(Borrow_Call); ok {
        if bc.has_state {
            for step in bc.state.path {
                if step.kind == .Index {
                    append(c.out, Obligation{c.name, .Index_In_Bounds, step.span, step.index.type})
                }
            }
        }
        for a in bc.args {
            if a.is_borrow {
                for step in a.place.path {
                    if step.kind == .Index {
                        append(c.out, Obligation{c.name, .Index_In_Bounds, step.span, step.index.type})
                    }
                }
            }
        }
    }
}

@(private = "file")
collect_proc_into :: proc(p: ^Proc_Decl, out: ^[dynamic]Obligation) {
    c := Collect{p.name, out}
    walk_stmts(p.body, &c, collect_cb)
    visit_stmts(p.body, &c, collect_stmt_cb)
}

// A refused allocation yields no list and an error: a shorter list would erase obligations.
collect_obligations :: proc(m: ^Module, allocator := context.allocator) -> (obligations: []Obligation, err: mem.Allocator_Error) #optional_allocator_error {
    refused := false
    gate := Alloc_Gate{allocator, &refused}
    out := make([dynamic]Obligation, gate_allocator(&gate))
    defer delete(out)
    for &p in m.procs {
        collect_proc_into(&p, &out)
    }
    if refused {
        return nil, .Out_Of_Memory
    }
    // An exact copy: the caller's delete then frees the size that was allocated.
    obligations = slice.clone(out[:], gate_allocator(&gate)) or_return
    return
}

collect_proc_obligations :: proc(p: ^Proc_Decl, allocator := context.allocator) -> (obligations: []Obligation, err: mem.Allocator_Error) #optional_allocator_error {
    refused := false
    gate := Alloc_Gate{allocator, &refused}
    out := make([dynamic]Obligation, gate_allocator(&gate))
    defer delete(out)
    collect_proc_into(p, &out)
    if refused {
        return nil, .Out_Of_Memory
    }
    // An exact copy: the caller's delete then frees the size that was allocated.
    obligations = slice.clone(out[:], gate_allocator(&gate)) or_return
    return
}

// ---------------------------------------------------------------- validation

@(private = "file")
Validator :: struct {
    m:    ^Module,
    pd:   ^Proc_Decl,
    errs: [dynamic]string,
    loop_depth: int, // enclosing loops of the statement being validated
}

@(private = "file")
verr :: proc(v: ^Validator, span: Source_Span, format: string, args: ..any) {
    msg := fmt.tprintf(format, ..args)
    append(&v.errs, fmt.aprintf("internal IR error in '%s' at %s:%d:%d: %s", v.pd.name if v.pd != nil else "<module>", span.file, span.start_line, span.start_col, msg))
}

@(private = "file")
final_type :: proc(t: Type) -> bool {
    return t.kind != .Invalid && t.kind != .Untyped_Int
}

@(private = "file")
check_final_type :: proc(v: ^Validator, span: Source_Span, t: Type, what: string) -> bool {
    if !final_type(t) {
        verr(v, span, "%s has type %s", what, type_string(t))
        return false
    }
    switch t.kind {
    case .Enum:
        if find_enum(v.m, t.name) == nil {
            verr(v, span, "%s refers to unknown enum '%s'", what, t.name)
            return false
        }
    case .Struct:
        if find_struct(v.m, t.name) == nil {
            verr(v, span, "%s refers to unknown struct '%s'", what, t.name)
            return false
        }
    case .Array:
        if t.elem == nil || t.array_len < 1 || t.array_len > MAX_STATIC_ARRAY_LEN {
            verr(v, span, "%s has a bad array type", what)
            return false
        }
        if t.elem.kind == .Slice {
            verr(v, span, "%s is an array of slices", what)
            return false
        }
        return check_final_type(v, span, t.elem^, what)
    case .Slice:
        if t.elem == nil || t.elem.kind == .Slice {
            verr(v, span, "%s has a bad slice type", what)
            return false
        }
        return check_final_type(v, span, t.elem^, what)
    case .Invalid, .Untyped_Int, .Bool, .Int:
    }
    return true
}

// A refused allocation yields one fixed error: an invalid module never reads as valid.
validate_module :: proc(m: ^Module) -> []string {
    x: Extraction_Gate
    out, temp := extraction_begin(&x, context.allocator)
    context.allocator, context.temp_allocator = out, temp
    errs := validation_errors(m)
    return refused_errors[:] if x.refused else errs
}

@(private = "file")
refused_errors := [1]string{"internal IR error: allocation refused"}

@(private = "file")
validation_errors :: proc(m: ^Module) -> []string {
    v := Validator{m = m}
    for s in m.structs {
        for f in s.fields {
            if check_final_type(&v, f.span, f.type, fmt.tprintf("field %s.%s", s.name, f.name)) && f.type.kind == .Slice {
                verr(&v, f.span, "field %s.%s is a slice", s.name, f.name)
            }
        }
    }
    for p in m.procs {
        if p.has_result {
            if check_final_type(&v, p.span, p.result, "result") && p.result.kind == .Slice {
                verr(&v, p.span, "procedure '%s' returns a slice", p.name)
            }
        }
    }
    for &p in m.procs {
        v.pd = &p
        validate_proc(&v, &p)
    }
    return v.errs[:]
}

@(private = "file")
validate_proc :: proc(v: ^Validator, p: ^Proc_Decl) {
    if p.kind == .State_Update && find_struct(v.m, p.state_type) == nil {
        verr(v, p.span, "state type '%s' is not a struct", p.state_type)
    }
    for l, i in p.locals {
        if l.id != i {
            verr(v, p.span, "local %d has id %d", i, l.id)
        }
        check_final_type(v, p.span, l.type, fmt.tprintf("local '%s'", l.name))
        if l.type.kind == .Slice && !l.is_param {
            verr(v, p.span, "local '%s' is a slice view", l.name)
        }
    }
    v.loop_depth = 0
    if p.decreases != nil || p.rec_bound.kind != .None || p.is_recursive {
        if v.m.fragment != .Advanced {
            verr(v, p.span, "recursion in the core fragment")
        } else if !p.is_recursive {
            verr(v, p.span, "'%s' carries a recursion measure but is not recursive", p.name)
        } else if p.decreases == nil {
            verr(v, p.span, "recursive procedure '%s' has no measure", p.name)
        } else {
            validate_expr(v, p, p.decreases)
            if p.decreases.type.kind != .Int {
                verr(v, p.span, "recursion measure has type %s", type_string(p.decreases.type))
            }
            if p.rec_bound.kind == .Static_Range || (p.rec_bound.kind == .Explicit_Bound && p.rec_bound.limit == 0) {
                verr(v, p.span, "invalid recursion bound")
            }
        }
    }
    validate_stmts(v, p, p.body)
    if p.has_result && !stmts_always_return(p.body) {
        verr(v, p.span, "a path does not return")
    }
}

@(private = "file")
validate_stmts :: proc(v: ^Validator, p: ^Proc_Decl, stmts: []^Stmt) {
    for s in stmts {
        validate_stmt(v, p, s)
    }
}

@(private = "file")
place_type :: proc(v: ^Validator, p: ^Proc_Decl, pl: Place, span: Source_Span) -> (t: Type, ok: bool) {
    switch pl.root {
    case .Local:
        if pl.local < 0 || pl.local >= len(p.locals) {
            verr(v, span, "place refers to local %d", pl.local)
            return {}, false
        }
        t = p.locals[pl.local].type
    case .State:
        if p.kind != .State_Update {
            verr(v, span, "state place in a pure procedure")
            return {}, false
        }
        t = Type{kind = .Struct, name = p.state_type}
    }
    for step in pl.path {
        switch step.kind {
        case .Field:
            f := step.field
            if t.kind != .Struct {
                verr(v, span, "field '%s' of non-struct %s", f, type_string(t))
                return {}, false
            }
            sd := find_struct(v.m, t.name)
            if sd == nil {
                return {}, false
            }
            idx := struct_field_index(sd, f)
            if idx < 0 {
                verr(v, span, "struct '%s' has no field '%s'", sd.name, f)
                return {}, false
            }
            t = sd.fields[idx].type
        case .Index:
            if t.kind != .Array && t.kind != .Slice {
                verr(v, span, "index of non-array %s", type_string(t))
                return {}, false
            }
            validate_expr(v, p, step.index)
            if step.index.type.kind != .Int || .Index_Bounds not_in step.guards {
                verr(v, span, "bad index step")
            }
            t = t.elem^
        }
    }
    return t, true
}

@(private = "file")
validate_stmt :: proc(v: ^Validator, p: ^Proc_Decl, s: ^Stmt) {
    switch n in s.node {
    case Local_Decl:
        validate_expr(v, p, n.init)
        if n.local < 0 || n.local >= len(p.locals) {
            verr(v, s.span, "declaration of unknown local %d", n.local)
        } else if !types_equal(p.locals[n.local].type, n.init.type) {
            verr(v, s.span, "local '%s' has type %s but initialiser has %s", p.locals[n.local].name,
                type_string(p.locals[n.local].type), type_string(n.init.type))
        }
    case Assign:
        validate_expr(v, p, n.value)
        if t, ok := place_type(v, p, n.target, s.span); ok {
            if !types_equal(t, n.target.type) || !types_equal(t, n.value.type) {
                verr(v, s.span, "assignment of %s to a place of type %s", type_string(n.value.type), type_string(t))
            }
        }
    case If_Stmt:
        validate_expr(v, p, n.cond)
        if n.cond.type.kind != .Bool {
            verr(v, s.span, "if condition has type %s", type_string(n.cond.type))
        }
        validate_stmts(v, p, n.then_body)
        validate_stmts(v, p, n.else_body)
    case Switch_Stmt:
        validate_expr(v, p, n.subject)
        covered := 0
        has_default := false
        for sc in n.cases {
            if sc.is_default {
                has_default = true
            }
            for val in sc.values {
                covered += 1
                if n.subject.type.kind == .Int && !in_range(n.subject.type.int_kind, val) {
                    verr(v, sc.span, "case value %v is outside %s", val, type_string(n.subject.type))
                }
            }
            validate_stmts(v, p, sc.body)
        }
        switch n.subject.type.kind {
        case .Enum:
            ed := find_enum(v.m, n.subject.type.name)
            if ed != nil && !has_default && covered != len(ed.members) {
                verr(v, s.span, "non-exhaustive enum switch")
            }
        case .Int:
            if !has_default {
                verr(v, s.span, "integer switch without default")
            }
        case .Invalid, .Untyped_Int, .Bool, .Struct, .Array, .Slice:
            verr(v, s.span, "switch subject has type %s", type_string(n.subject.type))
        }
    case Return_Stmt:
        if n.value == nil {
            if p.has_result {
                verr(v, s.span, "return without a value")
            }
        } else {
            validate_expr(v, p, n.value)
            if !p.has_result || !types_equal(p.result, n.value.type) {
                verr(v, s.span, "return of %s", type_string(n.value.type))
            }
        }
    case Borrow_Call:
        validate_borrow_call(v, p, s, n)
    case Borrow_Writeback:
        if n.local < 0 || n.local >= len(p.locals) {
            verr(v, s.span, "write-back of unknown local %d", n.local)
        } else if t, ok := place_type(v, p, n.target, s.span); ok {
            if !types_equal(t, n.target.type) || !types_equal(t, p.locals[n.local].type) {
                verr(v, s.span, "write-back of %s to a place of type %s", type_string(p.locals[n.local].type), type_string(t))
            }
        }
        // a write-back into a slice parameter that is classified read-only would be dropped by the extractors
        if n.target.root == .Local && n.target.local >= 0 && n.target.local < p.param_count && n.target.local < len(p.param_modes) &&
           p.locals[n.target.local].type.kind == .Slice && p.param_modes[n.target.local] == .Shared_Slice {
            verr(v, s.span, "write-back into the read-only slice parameter '%s'", p.locals[n.target.local].name)
        }
    case Update_Call:
        callee := find_proc(v.m, n.callee)
        if callee == nil || callee.kind != .State_Update || p.kind != .State_Update || callee.state_type != p.state_type || has_mut_ptr(callee) {
            verr(v, s.span, "invalid state-update call of '%s'", n.callee)
            return
        }
        validate_args(v, p, s.span, callee, n.args)
        if n.dest != -1 {
            if n.dest < 0 || n.dest >= len(p.locals) || !callee.has_result || !types_equal(p.locals[n.dest].type, callee.result) {
                verr(v, s.span, "bad destination of call to '%s'", n.callee)
            }
        }
    case Block:
        validate_stmts(v, p, n.body)
    case Call_Stmt:
        callee := find_proc(v.m, n.callee)
        if callee == nil || callee.kind != .Pure || callee.has_result || has_mut_ptr(callee) {
            verr(v, s.span, "invalid call statement of '%s'", n.callee)
            return
        }
        validate_args(v, p, s.span, callee, n.args)
    case For_Loop_Stmt:
        if v.m.fragment != .Advanced {
            verr(v, s.span, "loop in the core fragment")
        }
        validate_expr(v, p, n.cond)
        if n.cond.type.kind != .Bool {
            verr(v, s.span, "loop condition has type %s", type_string(n.cond.type))
        }
        for inv in n.invariants {
            validate_expr(v, p, inv)
            if inv.type.kind != .Bool {
                verr(v, inv.span, "loop invariant has type %s", type_string(inv.type))
            }
        }
        if n.decreases == nil && n.bound.kind == .None {
            verr(v, s.span, "loop without a decreases measure or bound")
        }
        if n.decreases != nil {
            validate_expr(v, p, n.decreases)
            if n.decreases.type.kind != .Int {
                verr(v, s.span, "loop measure has type %s", type_string(n.decreases.type))
            }
        }
        if n.bound.kind == .Explicit_Bound && n.bound.limit == 0 {
            verr(v, s.span, "loop bound is zero")
        }
        v.loop_depth += 1
        validate_stmts(v, p, n.body)
        validate_stmts(v, p, n.post)
        v.loop_depth -= 1
        for id in n.state_locals {
            if id < 0 || id >= len(p.locals) || p.locals[id].type.kind == .Slice {
                verr(v, s.span, "bad loop state local %d", id)
            }
        }
        for id in n.mut_borrows {
            if id < 0 || id >= len(p.locals) || p.locals[id].type.kind != .Slice {
                verr(v, s.span, "bad loop borrow %d", id)
            }
        }
    case Break_Stmt, Continue_Stmt:
        if v.m.fragment != .Advanced || v.loop_depth == 0 {
            verr(v, s.span, "break/continue outside a loop")
        }
    }
}

@(private = "file")
validate_borrow_call :: proc(v: ^Validator, p: ^Proc_Decl, s: ^Stmt, n: Borrow_Call) {
    callee := find_proc(v.m, n.callee)
    if callee == nil || v.m.fragment != .Advanced {
        verr(v, s.span, "invalid borrowing call of '%s'", n.callee)
        return
    }
    if (callee.kind == .State_Update) != n.has_state {
        verr(v, s.span, "call of '%s': the borrowed state does not match the callee", n.callee)
        return
    }
    if n.has_state {
        if t, ok := place_type(v, p, n.state, s.span); ok {
            if t.kind != .Struct || t.name != callee.state_type || !types_equal(t, n.state.type) {
                verr(v, s.span, "call of '%s' borrows a %s as its state %s", n.callee, type_string(t), callee.state_type)
            }
        }
    }
    if len(n.args) != callee.param_count || len(callee.param_modes) != callee.param_count {
        verr(v, s.span, "'%s' called with %d arguments, expects %d", callee.name, len(n.args), callee.param_count)
        return
    }
    borrows := 0
    for a, i in n.args {
        is_ptr := callee.param_modes[i] == .Mut_Ptr
        if is_ptr != a.is_borrow {
            verr(v, a.span, "argument %d of '%s' is %s a borrow", i + 1, callee.name, "not" if is_ptr else "unexpectedly")
            continue
        }
        if a.is_borrow {
            borrows += 1
            t, ok := place_type(v, p, a.place, a.span)
            if ok && (!types_equal(t, a.place.type) || !types_equal(t, callee.locals[i].type) || t.kind == .Slice) {
                verr(v, a.span, "argument %d of '%s' borrows %s, expects %s", i + 1, callee.name, type_string(t), type_string(callee.locals[i].type))
            }
        } else {
            validate_expr(v, p, a.value)
            if !types_equal(a.value.type, callee.locals[i].type) {
                verr(v, a.span, "argument %d of '%s' has type %s, expects %s", i + 1, callee.name, type_string(a.value.type), type_string(callee.locals[i].type))
            }
        }
    }
    if borrows == 0 && !n.has_state {
        verr(v, s.span, "borrowing call of '%s' without a borrow", n.callee)
    }
    if n.dest != -1 {
        if n.dest < 0 || n.dest >= len(p.locals) || !callee.has_result || !types_equal(p.locals[n.dest].type, callee.result) {
            verr(v, s.span, "bad destination of call to '%s'", n.callee)
        }
    }
}

@(private = "file")
validate_args :: proc(v: ^Validator, p: ^Proc_Decl, span: Source_Span, callee: ^Proc_Decl, args: []^Expr) {
    if len(args) != callee.param_count {
        verr(v, span, "'%s' called with %d arguments, expects %d", callee.name, len(args), callee.param_count)
        return
    }
    for a, i in args {
        validate_expr(v, p, a)
        if !types_equal(a.type, callee.locals[i].type) {
            verr(v, a.span, "argument %d of '%s' has type %s, expects %s", i, callee.name, type_string(a.type), type_string(callee.locals[i].type))
        }
    }
}

@(private = "file")
validate_expr :: proc(v: ^Validator, p: ^Proc_Decl, e: ^Expr) {
    if e == nil {
        verr(v, Source_Span{}, "missing expression")
        return
    }
    if !check_final_type(v, e.span, e.type, "expression") {
        return
    }
    switch n in e.node {
    case Int_Lit:
        if e.type.kind != .Int || !in_range(e.type.int_kind, n.value) {
            verr(v, e.span, "integer literal %v does not fit %s", n.value, type_string(e.type))
        }
    case Bool_Lit:
        if e.type.kind != .Bool {
            verr(v, e.span, "bool literal typed %s", type_string(e.type))
        }
    case Enum_Lit:
        ed := find_enum(v.m, n.enum_name)
        ok := false
        if ed != nil {
            for mem in ed.members {
                if mem.name == n.member && mem.value == n.value {
                    ok = true
                }
            }
        }
        if !ok || e.type.kind != .Enum || e.type.name != n.enum_name {
            verr(v, e.span, "bad enum literal %s.%s", n.enum_name, n.member)
        }
    case Const_Ref:
        cd := find_const(v.m, n.name)
        if cd == nil {
            verr(v, e.span, "unknown constant '%s'", n.name)
        } else if e.type.kind == .Int && !in_range(e.type.int_kind, n.value) {
            verr(v, e.span, "constant '%s' does not fit %s", n.name, type_string(e.type))
        }
    case Local_Ref:
        if n.id < 0 || n.id >= len(p.locals) {
            verr(v, e.span, "reference to unknown local %d", n.id)
        } else if !types_equal(p.locals[n.id].type, e.type) {
            verr(v, e.span, "local '%s' referenced as %s", p.locals[n.id].name, type_string(e.type))
        }
    case State_Read:
        if p.kind != .State_Update || e.type.kind != .Struct || e.type.name != p.state_type {
            verr(v, e.span, "state read outside a state-update procedure")
        }
    case Field_Read:
        validate_expr(v, p, n.base)
        if n.base.type.kind == .Struct {
            sd := find_struct(v.m, n.base.type.name)
            idx := -1
            if sd != nil {
                idx = struct_field_index(sd, n.field)
            }
            if idx < 0 || !types_equal(sd.fields[idx].type, e.type) {
                verr(v, e.span, "bad field read '%s'", n.field)
            }
        } else {
            verr(v, e.span, "field read of non-struct")
        }
    case Unary:
        validate_expr(v, p, n.operand)
        switch n.op {
        case .Neg, .Bit_Not:
            if e.type.kind != .Int || !types_equal(e.type, n.operand.type) {
                verr(v, e.span, "bad unary operand type")
            }
        case .Not:
            if e.type.kind != .Bool || n.operand.type.kind != .Bool {
                verr(v, e.span, "bad `!` operand type")
            }
        }
    case Binary:
        validate_expr(v, p, n.left)
        validate_expr(v, p, n.right)
        validate_binary(v, e, n)
    case Cast:
        validate_expr(v, p, n.operand)
        if e.type.kind != .Int || (n.operand.type.kind != .Int && n.operand.type.kind != .Enum) {
            verr(v, e.span, "bad conversion %s -> %s", type_string(n.operand.type), type_string(e.type))
        }
    case Call:
        callee := find_proc(v.m, n.callee)
        if callee == nil || callee.kind != .Pure || !callee.has_result || !types_equal(callee.result, e.type) || has_mut_ptr(callee) {
            verr(v, e.span, "invalid call of '%s'", n.callee)
            return
        }
        validate_args(v, p, e.span, callee, n.args)
    case Builtin_Call:
        want := n.builtin == .Clamp ? 3 : 2
        if len(n.args) != want || e.type.kind != .Int {
            verr(v, e.span, "bad builtin call")
            return
        }
        for a in n.args {
            validate_expr(v, p, a)
            if !types_equal(a.type, e.type) {
                verr(v, a.span, "builtin argument has type %s", type_string(a.type))
            }
        }
    case Struct_Lit:
        sd := find_struct(v.m, e.type.name)
        if e.type.kind != .Struct || sd == nil || len(sd.fields) != len(n.fields) {
            verr(v, e.span, "bad struct literal")
            return
        }
        for f, i in n.fields {
            validate_expr(v, p, f.value)
            if f.name != sd.fields[i].name || !types_equal(f.value.type, sd.fields[i].type) {
                verr(v, f.value.span, "bad initialiser of field '%s'", sd.fields[i].name)
            }
        }
    case Index_Read:
        validate_expr(v, p, n.base)
        validate_expr(v, p, n.index)
        if (n.base.type.kind != .Array && n.base.type.kind != .Slice) || n.index.type.kind != .Int ||
           !types_equal(n.base.type.elem^, e.type) || .Index_Bounds not_in n.guards {
            verr(v, e.span, "bad index read")
        }
    case Slice_Expr:
        validate_expr(v, p, n.base)
        if n.low != nil {
            validate_expr(v, p, n.low)
        }
        if n.high != nil {
            validate_expr(v, p, n.high)
        }
        if (n.base.type.kind != .Array && n.base.type.kind != .Slice) || e.type.kind != .Slice ||
           !types_equal(n.base.type.elem^, e.type.elem^) || .Slice_Bounds not_in n.guards ||
           (n.low != nil && n.low.type.kind != .Int) || (n.high != nil && n.high.type.kind != .Int) {
            verr(v, e.span, "bad slice expression")
        }
    case Len_Expr:
        validate_expr(v, p, n.operand)
        if (n.operand.type.kind != .Array && n.operand.type.kind != .Slice) || e.type.kind != .Int || .Len_Range not_in n.guards {
            verr(v, e.span, "bad len expression")
        }
    case Array_Lit:
        if e.type.kind != .Array || len(n.elems) != e.type.array_len {
            verr(v, e.span, "bad array literal")
            return
        }
        for el in n.elems {
            validate_expr(v, p, el)
            if !types_equal(el.type, e.type.elem^) {
                verr(v, el.span, "array element has type %s, expected %s", type_string(el.type), type_string(e.type.elem^))
            }
        }
    }
}

@(private = "file")
validate_binary :: proc(v: ^Validator, e: ^Expr, n: Binary) {
    l, r := n.left.type, n.right.type
    switch n.op {
    case .Add, .Sub, .Mul, .Bit_And, .Bit_Or, .Bit_Xor, .Bit_And_Not:
        if e.type.kind != .Int || !types_equal(l, r) || !types_equal(l, e.type) {
            verr(v, e.span, "bad operand types for %v", n.op)
        }
    case .Div, .Rem:
        if e.type.kind != .Int || !types_equal(l, r) || !types_equal(l, e.type) {
            verr(v, e.span, "bad operand types for %v", n.op)
        } else {
            if .Div_By_Zero not_in n.guards || (int_signed(e.type.int_kind) && .Div_Overflow not_in n.guards) {
                verr(v, e.span, "missing division guard")
            }
        }
    case .Shl, .Shr:
        if e.type.kind != .Int || !types_equal(l, e.type) || r.kind != .Int || .Shift_Range not_in n.guards {
            verr(v, e.span, "bad shift")
        }
    case .Eq, .Ne:
        if e.type.kind != .Bool || !types_equal(l, r) || l.kind == .Struct || l.kind == .Array || l.kind == .Slice {
            verr(v, e.span, "bad equality operands")
        }
    case .Lt, .Le, .Gt, .Ge:
        if e.type.kind != .Bool || l.kind != .Int || !types_equal(l, r) {
            verr(v, e.span, "bad ordering operands")
        }
    case .And, .Or:
        if e.type.kind != .Bool || l.kind != .Bool || r.kind != .Bool {
            verr(v, e.span, "bad logical operands")
        }
    }
}
