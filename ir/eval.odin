package ir

// Reference semantics of the IR: an executable big-step evaluator.
//
// This file *defines* what the IR means; the Quint and Lean extractors must
// agree with it, and ir_test.odin checks it against the native Odin compiler.
//
//   * Values are bool, integer (as an exact mathematical i128 that is always in
//     range of its type), enum (its numeric value) and struct (field values).
//   * `+ - *`   exact result; Wrap: reduce modulo 2^W into the type's range;
//               Checked: Fault.Overflow unless representable.
//   * unary `-` as `0 - x`, same modes; `~x` is the bitwise complement.
//   * `/ %`     truncating; Fault.Div_By_Zero when the divisor is 0 and (signed)
//               Fault.Div_Overflow for MIN / -1 and MIN % -1.
//   * `<< >>`   Fault.Shift_Range unless 0 <= count < width; `<<` drops the
//               bits shifted out, `>>` is arithmetic for signed types.
//   * `&& ||`   short circuit, so a guarded fault on the right is not reached.
//   * conversion between integer types (and enum -> integer) wraps.
//   * a State_Update procedure is the transformer
//         (State, args...) -> (State, result?) | Fault
//     `call_proc` commits the new state only when no Fault happened.

import "core:mem"

Value :: struct {
    kind:   Type_Kind,
    i:      i128, // Bool (0/1), Int, Enum
    fields: []Value, // Struct, in declaration order
    // Array: the elements it owns. Slice: a *view* sharing the storage of the
    // array (or slice) it was cut from, so a write through it is visible to the
    // owner; clone_value therefore copies arrays but not slices.
    elems:  []Value,
}

Fault_Kind :: enum u8 {
    None,
    Div_By_Zero,
    Div_Overflow,
    Shift_Range,
    Overflow,
    Index_OOB, // index < 0 || index >= len
    Slice_OOB, // lo < 0 || lo > hi || hi > len
    Len_Overflow, // len does not fit the target integer type
    Measure_Negative, // a loop or recursion measure was negative (measures are exact integers)
    Measure_Not_Decreasing, // an iteration or recursive call did not strictly decrease its measure
    Bound_Exceeded, // spec.bound(K) was used up while the loop (or a recursive call) needed more
    Invariant_Violation, // a spec.invariant was false (only with Eval_Options.check_invariants)
}

Fault :: struct {
    kind: Fault_Kind,
    span: Source_Span,
}

// Evaluation switches. The defaults give the plain semantics.
Eval_Options :: struct {
    // Evaluate `spec.invariant` predicates at the start of every loop iteration
    // (after the loop condition, the bound and the measure checks) and fault with
    // Invariant_Violation when one is false. Native Odin does the same with
    // -define:RAVEN_RUNTIME_CHECKS=true.
    check_invariants: bool,
}

// Optional vector sampler limit. Exhaustion discards the input, never a
// semantic result. Normal interpretation and extracted programs have no such limit.
Vector_Budget :: struct {
    steps: int,
    depth: int,
    exhausted: bool,
}

Interp :: struct {
    budget: ^Vector_Budget,
    m:     ^Module,
    alloc: mem.Allocator,
    opts:  Eval_Options,
    // Set while a measure or an invariant is evaluated: + - * and unary - are
    // exact mathematical integer operations (no wrap, no Overflow fault). A
    // measure like `8 - i` must stay meaningful when i has left [0, 8].
    exact: bool,
    // Set while an invariant is evaluated: the predicate runs as the compiled program runs it, in the wrapping
    // arithmetic of the types (a `Checked` operation wraps, the faults are those of Odin: division, index, slice).
    native: bool,
    // An allocation was refused. Like an exhausted budget it unwinds as a fault, and no caller publishes it.
    refused: bool,
    // A slice argument views the caller's storage. When set, every write through a slice is recorded so that a
    // refused call can be undone.
    journal_on: bool,
    journal:    [dynamic]Journal_Entry,
}

Frame :: struct {
    p:       ^Proc_Decl,
    locals:  []Value,
    state:   ^Value,
    measure: i128, // value of p.decreases for the arguments of this activation
    depth:   int, // nested recursive calls inside the SCC so far (0 on entry from outside)
}

// What a slot held before a write through a slice. Values are never released during a call, so the old one is intact.
Journal_Entry :: struct {
    slot: ^Value, // lifetime: caller or evaluator storage that outlives the call
    old:  Value,
}

Flow :: enum u8 {
    Normal,
    Returned,
    Broke, // `break`: leaves the innermost loop
    Continued, // `continue`: goes on with the loop's post statements
}

value_int :: proc(i: i128) -> Value {
    return Value{kind = .Int, i = i}
}

value_bool :: proc(b: bool) -> Value {
    return Value{kind = .Bool, i = b ? 1 : 0}
}

value_enum :: proc(i: i128) -> Value {
    return Value{kind = .Enum, i = i}
}

// The constructors below allocate. When a request is refused they release what they already took and
// return the zero Value (kind .Invalid) and ok = false.
value_struct :: proc(fields: []Value, allocator := context.allocator) -> (v: Value, ok: bool) #optional_ok {
    f, err := make([]Value, len(fields), allocator)
    if err != nil {
        return {}, false
    }
    copy(f, fields)
    return Value{kind = .Struct, fields = f}, true
}

values_equal :: proc(a, b: Value) -> bool {
    if a.kind != b.kind || a.i != b.i || len(a.fields) != len(b.fields) || len(a.elems) != len(b.elems) {
        return false
    }
    for f, i in a.fields {
        if !values_equal(f, b.fields[i]) {
            return false
        }
    }
    for e, i in a.elems {
        if !values_equal(e, b.elems[i]) {
            return false
        }
    }
    return true
}

// Release the storage a Value owns. A slice is a view and owns nothing.
@(private = "file")
release_value :: proc(v: Value, allocator: mem.Allocator) {
    #partial switch v.kind {
    case .Struct:
        for f in v.fields {
            release_value(f, allocator)
        }
        delete(v.fields, allocator)
    case .Array:
        for e in v.elems {
            release_value(e, allocator)
        }
        delete(v.elems, allocator)
    }
}

// Value semantics: structs and arrays are copied deeply; a slice stays a view.
clone_value :: proc(v: Value, allocator: mem.Allocator) -> (out: Value, ok: bool) #optional_ok {
    #partial switch v.kind {
    case .Struct:
        fields, err := make([]Value, len(v.fields), allocator)
        if err != nil {
            return {}, false
        }
        out = Value{kind = .Struct, fields = fields}
        for f, i in v.fields {
            fields[i], ok = clone_value(f, allocator)
            if !ok {
                release_value(out, allocator)
                return {}, false
            }
        }
        return out, true
    case .Array:
        elems, err := make([]Value, len(v.elems), allocator)
        if err != nil {
            return {}, false
        }
        out = Value{kind = .Array, elems = elems}
        for e, i in v.elems {
            elems[i], ok = clone_value(e, allocator)
            if !ok {
                release_value(out, allocator)
                return {}, false
            }
        }
        return out, true
    }
    return v, true
}

// A fresh array value holding copies of `elems`.
value_array :: proc(elems: []Value, allocator := context.allocator) -> (v: Value, ok: bool) #optional_ok {
    return clone_value(Value{kind = .Array, elems = elems}, allocator)
}

// A view of `elems` (shares storage, see Value.elems).
value_slice :: proc(elems: []Value) -> Value {
    return Value{kind = .Slice, elems = elems}
}

// Zero value of a type; the zero of an enum is the numeric value 0.
zero_value_of :: proc(m: ^Module, t: Type, allocator := context.allocator) -> (v: Value, ok: bool) #optional_ok {
    #partial switch t.kind {
    case .Struct:
        sd := find_struct(m, t.name)
        fields, err := make([]Value, len(sd.fields), allocator)
        if err != nil {
            return {}, false
        }
        v = Value{kind = .Struct, fields = fields}
        for f, i in sd.fields {
            fields[i], ok = zero_value_of(m, f.type, allocator)
            if !ok {
                release_value(v, allocator)
                return {}, false
            }
        }
        return v, true
    case .Array:
        elems, err := make([]Value, t.array_len, allocator)
        if err != nil {
            return {}, false
        }
        v = Value{kind = .Array, elems = elems}
        for i in 0 ..< t.array_len {
            elems[i], ok = zero_value_of(m, t.elem^, allocator)
            if !ok {
                release_value(v, allocator)
                return {}, false
            }
        }
        return v, true
    case .Bool, .Int, .Enum:
        return Value{kind = t.kind}, true
    }
    return {}, true
}

// ---------------------------------------------------------------- evaluation

@(private = "file")
fault_at :: proc(k: Fault_Kind, span: Source_Span) -> Fault {
    return Fault{k, span}
}

@(private = "file")
refuse :: proc(ev: ^Interp, site: Source_Span) -> Fault {
    ev.refused = true
    return Fault{.Bound_Exceeded, site}
}

@(private = "file")
ev_clone :: proc(ev: ^Interp, v: Value, site: Source_Span) -> (out: Value, f: Fault) {
    cloned, ok := clone_value(v, ev.alloc)
    if !ok {
        return {}, refuse(ev, site)
    }
    return cloned, {}
}

@(private = "file")
ev_values :: proc(ev: ^Interp, n: int, site: Source_Span) -> (out: []Value, f: Fault) {
    values, err := make([]Value, n, ev.alloc)
    if err != nil {
        return nil, refuse(ev, site)
    }
    return values, {}
}

// Record `slot` before a write, when the write goes through a slice and the caller's storage may be behind it.
// False when the record cannot be stored: the write must not happen.
@(private = "file")
journal_write :: proc(ev: ^Interp, slot: ^Value, through_slice: bool) -> bool {
    if !ev.journal_on || !through_slice {
        return true
    }
    if _, err := append(&ev.journal, Journal_Entry{slot, slot^}); err != nil {
        ev.refused = true
        return false
    }
    return true
}

@(private = "file")
journal_begin :: proc(ev: ^Interp, args: []Value) {
    for a in args {
        if a.kind == .Slice {
            ev.journal_on = true
            ev.journal.allocator = ev.alloc
            return
        }
    }
}

// Undo, newest first, when the call was refused. Allocates nothing.
@(private = "file")
journal_end :: proc(ev: ^Interp) {
    if ev.refused {
        #reverse for e in ev.journal {
            e.slot^ = e.old
        }
    }
    delete(ev.journal)
}

// u128 product of the magnitudes; both operands are at most 64 bits wide.
@(private = "file")
mul_exact :: proc(a, b: i128) -> (res: i128, huge: bool) {
    ua := u128(a) if a >= 0 else u128(-a)
    ub := u128(b) if b >= 0 else u128(-b)
    p := ua * ub
    if p > u128(1) << 100 {
        return 0, true
    }
    neg := (a < 0) != (b < 0)
    return -i128(p) if neg else i128(p), false
}

// A refused allocation is reported as Bound_Exceeded with no value.
eval_const_expr :: proc(m: ^Module, e: ^Expr, allocator := context.allocator) -> (v: Value, f: Fault) {
    ev := Interp{m = m, alloc = allocator}
    v, f = eval_expr(&ev, nil, e)
    if ev.refused {
        return {}, f
    }
    return
}

// A spec expression (measure or invariant) in exact integer arithmetic.
@(private = "file")
eval_spec :: proc(ev: ^Interp, fr: ^Frame, e: ^Expr) -> (v: Value, f: Fault) {
    saved := ev.exact
    ev.exact = true
    defer ev.exact = saved
    return eval_expr(ev, fr, e)
}

// An invariant in program arithmetic (see Interp.native).
@(private = "file")
eval_invariant :: proc(ev: ^Interp, fr: ^Frame, e: ^Expr) -> (v: Value, f: Fault) {
    saved_exact, saved_native := ev.exact, ev.native
    ev.exact, ev.native = false, true
    defer ev.exact, ev.native = saved_exact, saved_native
    return eval_expr(ev, fr, e)
}

eval_expr :: proc(ev: ^Interp, fr: ^Frame, e: ^Expr) -> (v: Value, f: Fault) {
    switch n in e.node {
    case Int_Lit:
        return Value{kind = .Int, i = n.value}, {}
    case Bool_Lit:
        return value_bool(n.value), {}
    case Enum_Lit:
        return value_enum(n.value), {}
    case Const_Ref:
        k := e.type.kind
        if k == .Untyped_Int {
            k = .Int
        }
        return Value{kind = k, i = n.value}, {}
    case Local_Ref:
        return fr.locals[n.id], {}
    case State_Read:
        return fr.state^, {}
    case Field_Read:
        base: Value
        base, f = eval_expr(ev, fr, n.base)
        if f.kind != .None {
            return {}, f
        }
        sd := find_struct(ev.m, n.base.type.name)
        return base.fields[struct_field_index(sd, n.field)], {}
    case Unary:
        x: Value
        x, f = eval_expr(ev, fr, n.operand)
        if f.kind != .None {
            return {}, f
        }
        switch n.op {
        case .Neg:
            if ev.exact {
                return value_int(-x.i), {}
            }
            r := kernel_neg(e.type.int_kind, (.Wrap if ev.native else n.mode), x.i)
            if r.fault != .None {
                return {}, fault_at(r.fault, e.span)
            }
            return value_int(r.value), {}
        case .Not:
            return value_bool(x.i == 0), {}
        case .Bit_Not:
            return value_int(wrap_to(e.type.int_kind, ~x.i)), {}
        }
    case Binary:
        return eval_binary(ev, fr, e, n)
    case Cast:
        x: Value
        x, f = eval_expr(ev, fr, n.operand)
        if f.kind != .None {
            return {}, f
        }
        return value_int(wrap_to(e.type.int_kind, x.i)), {}
    case Call:
        callee := find_proc(ev.m, n.callee)
        args: []Value
        args, f = ev_values(ev, len(n.args), e.span)
        if f.kind != .None {
            return {}, f
        }
        for a, i in n.args {
            args[i], f = eval_expr(ev, fr, a)
            if f.kind != .None {
                return {}, f
            }
        }
        return exec_proc(ev, callee, nil, args, fr, e.span)
    case Builtin_Call:
        vals: [3]i128
        for a, i in n.args {
            x: Value
            x, f = eval_expr(ev, fr, a)
            if f.kind != .None {
                return {}, f
            }
            vals[i] = x.i
        }
        switch n.builtin {
        case .Min:   return value_int(min(vals[0], vals[1])), {}
        case .Max:   return value_int(max(vals[0], vals[1])), {}
        case .Clamp: return value_int(min(max(vals[0], vals[1]), vals[2])), {}
        }
    case Struct_Lit:
        out := Value{kind = .Struct}
        out.fields, f = ev_values(ev, len(n.fields), e.span)
        if f.kind != .None {
            return {}, f
        }
        for k in 0 ..< len(n.fields) {
            i := n.order[k] if n.order != nil else k
            field: Value
            field, f = eval_expr(ev, fr, n.fields[i].value)
            if f.kind != .None {
                return {}, f
            }
            out.fields[i], f = ev_clone(ev, field, e.span)
            if f.kind != .None {
                return {}, f
            }
        }
        return out, {}
    case Array_Lit:
        out := Value{kind = .Array}
        out.elems, f = ev_values(ev, len(n.elems), e.span)
        if f.kind != .None {
            return {}, f
        }
        for el, i in n.elems {
            elem: Value
            elem, f = eval_expr(ev, fr, el)
            if f.kind != .None {
                return {}, f
            }
            out.elems[i], f = ev_clone(ev, elem, e.span)
            if f.kind != .None {
                return {}, f
            }
        }
        return out, {}
    case Index_Read:
        base, idx: Value
        base, f = eval_expr(ev, fr, n.base)
        if f.kind != .None {
            return {}, f
        }
        idx, f = eval_expr(ev, fr, n.index)
        if f.kind != .None {
            return {}, f
        }
        if idx.i < 0 || idx.i >= i128(len(base.elems)) {
            return {}, fault_at(.Index_OOB, e.span)
        }
        return base.elems[int(idx.i)], {} // aliases the element; whoever stores it clones it
    case Slice_Expr:
        base: Value
        base, f = eval_expr(ev, fr, n.base)
        if f.kind != .None {
            return {}, f
        }
        lo, hi := i128(0), i128(len(base.elems))
        if n.low != nil {
            x: Value
            x, f = eval_expr(ev, fr, n.low)
            if f.kind != .None {
                return {}, f
            }
            lo = x.i
        }
        if n.high != nil {
            x: Value
            x, f = eval_expr(ev, fr, n.high)
            if f.kind != .None {
                return {}, f
            }
            hi = x.i
        }
        if lo < 0 || lo > hi || hi > i128(len(base.elems)) {
            return {}, fault_at(.Slice_OOB, e.span)
        }
        return value_slice(base.elems[int(lo):int(hi)]), {}
    case Len_Expr:
        base: Value
        base, f = eval_expr(ev, fr, n.operand)
        if f.kind != .None {
            return {}, f
        }
        if i128(len(base.elems)) > int_max(e.type.int_kind) {
            return {}, fault_at(.Len_Overflow, e.span)
        }
        return value_int(i128(len(base.elems))), {}
    }
    return {}, {}
}

@(private = "file")
eval_binary :: proc(ev: ^Interp, fr: ^Frame, e: ^Expr, n: Binary) -> (v: Value, f: Fault) {
    l: Value
    l, f = eval_expr(ev, fr, n.left)
    if f.kind != .None {
        return {}, f
    }
    // short circuit
    if n.op == .And && l.i == 0 {
        return value_bool(false), {}
    }
    if n.op == .Or && l.i != 0 {
        return value_bool(true), {}
    }
    r: Value
    r, f = eval_expr(ev, fr, n.right)
    if f.kind != .None {
        return {}, f
    }
    a, b := l.i, r.i
    k := e.type.int_kind
    switch n.op {
    case .And, .Or:
        return value_bool(b != 0), {}
    case .Eq: return value_bool(a == b), {}
    case .Ne: return value_bool(a != b), {}
    case .Lt: return value_bool(a < b), {}
    case .Le: return value_bool(a <= b), {}
    case .Gt: return value_bool(a > b), {}
    case .Ge: return value_bool(a >= b), {}
    case .Add, .Sub, .Mul:
        if ev.exact {
            if n.op == .Mul {
                res, huge := mul_exact(a, b)
                if huge {
                    return {}, fault_at(.Overflow, e.span)
                }
                return value_int(res), {}
            }
            return value_int(a + b if n.op == .Add else a - b), {}
        }
        r := kernel_arith(n.op, k, (.Wrap if ev.native else n.mode), a, b)
        if r.fault != .None {
            return {}, fault_at(r.fault, e.span)
        }
        return value_int(r.value), {}
    case .Div, .Rem:
        if ev.exact {
            // exact (measure) arithmetic: operands may exceed the 64-bit kernel range, divide as unbounded integers
            if b == 0 {
                return {}, fault_at(.Div_By_Zero, e.span)
            }
            if int_signed(k) && a == int_min(k) && b == -1 {
                return {}, fault_at(.Div_Overflow, e.span)
            }
            return value_int(a / b if n.op == .Div else a % b), {}
        }
        r := kernel_divrem(n.op, k, a, b)
        if r.fault != .None {
            return {}, fault_at(r.fault, e.span)
        }
        return value_int(r.value), {}
    case .Bit_And:     return value_int(wrap_to(k, a & b)), {}
    case .Bit_Or:      return value_int(wrap_to(k, a | b)), {}
    case .Bit_Xor:     return value_int(wrap_to(k, a ~ b)), {}
    case .Bit_And_Not: return value_int(wrap_to(k, a &~ b)), {}
    case .Shl, .Shr:
        r := kernel_shift(n.op, k, a, b)
        if r.fault != .None {
            return {}, fault_at(r.fault, e.span)
        }
        return value_int(r.value), {}
    }
    return {}, {}
}

@(private = "file")
exec_proc :: proc(ev: ^Interp, pd: ^Proc_Decl, state: ^Value, args: []Value, caller: ^Frame, site: Source_Span, outs: ^[]Value = nil) -> (ret: Value, f: Fault) {
    if ev.budget != nil {
        if ev.budget.steps <= 0 || ev.budget.depth >= 128 {
            ev.budget.exhausted = true
            return {}, fault_at(.Bound_Exceeded, site)
        }
        ev.budget.steps -= 1
        ev.budget.depth += 1
    }
    defer if ev.budget != nil { ev.budget.depth -= 1 }
    fr := Frame{p = pd, state = state}
    fr.locals, f = ev_values(ev, len(pd.locals), site)
    if f.kind != .None {
        return
    }
    for i in 0 ..< pd.param_count {
        fr.locals[i], f = ev_clone(ev, args[i], site)
        if f.kind != .None {
            return
        }
    }
    // Well-founded recursion. On every call inside one strongly connected
    // component of the call graph (callee measure m', caller measure m):
    //   m' < 0                      -> Measure_Negative
    //   not m' < m                  -> Measure_Not_Decreasing
    //   nested calls so far == D    -> Bound_Exceeded    (when spec.bound(D))
    // Every activation also checks m >= 0 on entry. Faults are located at the
    // call site (or at the measure for a call from outside the group).
    if pd.decreases != nil {
        same_scc := caller != nil && caller.p.is_recursive && pd.is_recursive && caller.p.scc_id == pd.scc_id
        if same_scc {
            fr.depth = caller.depth + 1
        }
        mv: Value
        mv, f = eval_spec(ev, &fr, pd.decreases)
        if f.kind != .None {
            return
        }
        fr.measure = mv.i
        where_ := pd.decreases.span if caller == nil else site
        if mv.i < 0 {
            return {}, fault_at(.Measure_Negative, where_)
        }
        if same_scc {
            if !(mv.i < caller.measure) {
                return {}, fault_at(.Measure_Not_Decreasing, where_)
            }
            if pd.rec_bound.kind != .None && u64(caller.depth) >= pd.rec_bound.limit {
                return {}, fault_at(.Bound_Exceeded, where_)
            }
        }
    }
    _, ret, f = exec_stmts(ev, &fr, pd.body)
    if outs != nil {
        outs^ = fr.locals[:pd.param_count] // the final values of the pointer parameters (read by the borrowing caller)
    }
    return
}

@(private = "file")
exec_stmts :: proc(ev: ^Interp, fr: ^Frame, stmts: []^Stmt) -> (flow: Flow, ret: Value, f: Fault) {
    for s in stmts {
        flow, ret, f = exec_stmt(ev, fr, s)
        if f.kind != .None || flow != .Normal {
            return
        }
    }
    return .Normal, {}, {}
}

@(private = "file")
exec_stmt :: proc(ev: ^Interp, fr: ^Frame, s: ^Stmt) -> (flow: Flow, ret: Value, f: Fault) {
    switch n in s.node {
    case Local_Decl:
        v: Value
        v, f = eval_expr(ev, fr, n.init)
        if f.kind != .None {
            return
        }
        fr.locals[n.local], f = ev_clone(ev, v, s.span)
        if f.kind != .None {
            return
        }
    case Assign:
        // Odin computes the target address (its index expressions) before the value
        target: ^Value
        through: bool
        target, through, f = resolve_place(ev, fr, n.target)
        if f.kind != .None {
            return
        }
        v: Value
        v, f = eval_expr(ev, fr, n.value)
        if f.kind != .None {
            return
        }
        v, f = ev_clone(ev, v, s.span)
        if f.kind != .None {
            return
        }
        if !journal_write(ev, target, through) {
            f = refuse(ev, s.span)
            return
        }
        target^ = v
    case Call_Stmt:
        callee := find_proc(ev.m, n.callee)
        args: []Value
        args, f = ev_values(ev, len(n.args), s.span)
        if f.kind != .None {
            return
        }
        for a, i in n.args {
            args[i], f = eval_expr(ev, fr, a)
            if f.kind != .None {
                return
            }
        }
        _, f = exec_proc(ev, callee, nil, args, fr, s.span)
        if f.kind != .None {
            return
        }
    case For_Loop_Stmt:
        return exec_loop(ev, fr, s, n)
    case Break_Stmt:
        return .Broke, {}, {}
    case Continue_Stmt:
        return .Continued, {}, {}
    case If_Stmt:
        c: Value
        c, f = eval_expr(ev, fr, n.cond)
        if f.kind != .None {
            return
        }
        if c.i != 0 {
            return exec_stmts(ev, fr, n.then_body)
        }
        return exec_stmts(ev, fr, n.else_body)
    case Switch_Stmt:
        subj: Value
        subj, f = eval_expr(ev, fr, n.subject)
        if f.kind != .None {
            return
        }
        chosen := -1
        for sc, i in n.cases {
            for val in sc.values {
                if val == subj.i {
                    chosen = i
                }
            }
        }
        if chosen < 0 {
            for sc, i in n.cases {
                if sc.is_default {
                    chosen = i
                }
            }
        }
        if chosen >= 0 {
            return exec_stmts(ev, fr, n.cases[chosen].body)
        }
    case Return_Stmt:
        if n.value != nil {
            ret, f = eval_expr(ev, fr, n.value)
            if f.kind != .None {
                return
            }
            ret, f = ev_clone(ev, ret, s.span)
            if f.kind != .None {
                return
            }
        }
        return .Returned, ret, {}
    case Update_Call:
        callee := find_proc(ev.m, n.callee)
        args: []Value
        args, f = ev_values(ev, len(n.args), s.span)
        if f.kind != .None {
            return
        }
        for a, i in n.args {
            args[i], f = eval_expr(ev, fr, a)
            if f.kind != .None {
                return
            }
        }
        r: Value
        r, f = exec_proc(ev, callee, fr.state, args, fr, s.span)
        if f.kind != .None {
            return
        }
        if n.dest >= 0 {
            fr.locals[n.dest] = r
        }
    case Borrow_Call:
        // Aeneas-style call (see Borrow_Call): resolve every borrowed place in argument order (its index guards are
        // checked now), run the callee on copies, write the final values back only when it did not fault.
        callee := find_proc(ev.m, n.callee)
        args: []Value
        args, f = ev_values(ev, len(n.args), s.span)
        if f.kind != .None {
            return
        }
        targets, targets_err := make([]^Value, len(n.args), ev.alloc)
        if targets_err != nil {
            f = refuse(ev, s.span)
            return
        }
        through, through_err := make([]bool, len(n.args), ev.alloc)
        if through_err != nil {
            f = refuse(ev, s.span)
            return
        }
        state_target: ^Value
        state_through: bool
        callee_state: ^Value
        state_work: Value
        if n.has_state {
            state_target, state_through, f = resolve_place(ev, fr, n.state)
            if f.kind != .None {
                return
            }
            state_work, f = ev_clone(ev, state_target^, s.span)
            if f.kind != .None {
                return
            }
            callee_state = &state_work
        }
        for a, i in n.args {
            if a.is_borrow {
                targets[i], through[i], f = resolve_place(ev, fr, a.place)
                if f.kind != .None {
                    return
                }
                args[i], f = ev_clone(ev, targets[i]^, s.span)
                if f.kind != .None {
                    return
                }
            } else {
                args[i], f = eval_expr(ev, fr, a.value)
                if f.kind != .None {
                    return
                }
            }
        }
        outs: []Value
        r: Value
        r, f = exec_proc(ev, callee, callee_state, args, fr, s.span, &outs)
        if f.kind != .None {
            return
        }
        // every copy exists before the first write back
        for a, i in n.args {
            if a.is_borrow {
                args[i], f = ev_clone(ev, outs[i], s.span)
                if f.kind != .None {
                    return
                }
            }
        }
        if n.has_state {
            if !journal_write(ev, state_target, state_through) {
                f = refuse(ev, s.span)
                return
            }
            state_target^ = state_work
        }
        for a, i in n.args {
            if a.is_borrow {
                if !journal_write(ev, targets[i], through[i]) {
                    f = refuse(ev, s.span)
                    return
                }
                targets[i]^ = args[i]
            }
        }
        if n.dest >= 0 {
            fr.locals[n.dest] = r
        }
    case Borrow_Writeback:
        v: Value
        v, f = ev_clone(ev, fr.locals[n.local], s.span)
        if f.kind != .None {
            return
        }
        f = set_place(ev, fr, n.target, v)
        if f.kind != .None {
            return
        }
    case Block:
        return exec_stmts(ev, fr, n.body)
    }
    return .Normal, {}, {}
}

// The loop semantics (the extractors must agree with it):
//   iter := 0
//   loop:
//     cond false                      -> done
//     bound set and iter == bound     -> Fault.Bound_Exceeded
//     m_cur := decreases              (exact integer; m_cur < 0 -> Fault.Measure_Negative)
//     every invariant is evaluated    (program arithmetic: its faults always count; with check_invariants a false
//                                      invariant -> Fault.Invariant_Violation)
//     run the body
//       `return` leaves the loop and the procedure; `break` leaves the loop (no post, no measure check);
//       `continue` goes on with the post statements
//     run post
//     m_next := decreases             (not m_next < m_cur -> Fault.Measure_Not_Decreasing; a fault of the measure in
//                                      the state after the last iteration is ignored, the next iteration reports it)
//     iter += 1
// A static range loop carries bound = its exact trip count, so it never faults on the bound.
@(private = "file")
exec_loop :: proc(ev: ^Interp, fr: ^Frame, s: ^Stmt, n: For_Loop_Stmt) -> (flow: Flow, ret: Value, f: Fault) {
    iter := u64(0)
    for {
        c: Value
        c, f = eval_expr(ev, fr, n.cond)
        if f.kind != .None {
            return
        }
        if c.i == 0 {
            return .Normal, {}, {}
        }
        if ev.budget != nil {
            if ev.budget.steps <= 0 {
                ev.budget.exhausted = true
                return .Normal, {}, fault_at(.Bound_Exceeded, s.span)
            }
            ev.budget.steps -= 1
        }
        if n.bound.kind != .None && iter >= n.bound.limit {
            return .Normal, {}, fault_at(.Bound_Exceeded, s.span)
        }
        m_cur: i128
        if n.decreases != nil {
            mv: Value
            mv, f = eval_spec(ev, fr, n.decreases)
            if f.kind != .None {
                return
            }
            m_cur = mv.i
            if m_cur < 0 {
                return .Normal, {}, fault_at(.Measure_Negative, s.span)
            }
        }
        // `spec.invariant(e)` is a call: the compiled program evaluates `e` every iteration, so its faults (division,
        // index) always count; only the truth check is optional
        for inv in n.invariants {
            iv: Value
            iv, f = eval_invariant(ev, fr, inv)
            if f.kind != .None {
                return
            }
            if ev.opts.check_invariants && iv.i == 0 {
                return .Normal, {}, fault_at(.Invariant_Violation, inv.span)
            }
        }
        flow, ret, f = exec_stmts(ev, fr, n.body)
        if f.kind != .None || flow == .Returned {
            return
        }
        if flow == .Broke {
            return .Normal, {}, {}
        }
        _, _, f = exec_stmts(ev, fr, n.post)
        if f.kind != .None {
            return
        }
        if n.decreases != nil {
            // The measure of the state after the iteration. After the last iteration this state is one the loop
            // condition excludes: the compiled program never evaluates the measure there, so a fault of the
            // measure is not reported here (the next iteration evaluates it again, in a state it belongs to).
            mv: Value
            mf: Fault
            mv, mf = eval_spec(ev, fr, n.decreases)
            if ev.refused {
                return .Normal, {}, mf
            }
            if mf.kind == .None && !(mv.i < m_cur) {
                return .Normal, {}, fault_at(.Measure_Not_Decreasing, s.span)
            }
        }
        iter += 1
    }
}

@(private = "file")
set_place :: proc(ev: ^Interp, fr: ^Frame, p: Place, v: Value) -> (f: Fault) {
    target: ^Value
    through: bool
    target, through, f = resolve_place(ev, fr, p)
    if f.kind != .None {
        return f
    }
    if !journal_write(ev, target, through) {
        return refuse(ev, {})
    }
    target^ = v
    return {}
}

// The storage a place denotes (indices evaluated once, bounds checked). Arrays own their elements and a slice local
// is a view, so the pointer reaches the caller's storage through a slice parameter too.
@(private = "file")
// `through_slice`: the path indexed a slice, so the slot may belong to the caller.
resolve_place :: proc(ev: ^Interp, fr: ^Frame, p: Place) -> (target: ^Value, through_slice: bool, f: Fault) {
    t: Type
    switch p.root {
    case .Local:
        target = &fr.locals[p.local]
        t = fr.p.locals[p.local].type
    case .State:
        target = fr.state
        t = Type{kind = .Struct, name = fr.p.state_type}
    }
    for step in p.path {
        switch step.kind {
        case .Field:
            sd := find_struct(ev.m, t.name)
            idx := struct_field_index(sd, step.field)
            target = &target.fields[idx]
            t = sd.fields[idx].type
        case .Index:
            iv: Value
            iv, f = eval_expr(ev, fr, step.index)
            if f.kind != .None {
                return nil, false, f
            }
            if iv.i < 0 || iv.i >= i128(len(target.elems)) {
                return nil, false, fault_at(.Index_OOB, step.span)
            }
            through_slice ||= t.kind == .Slice
            target = &target.elems[int(iv.i)]
            t = t.elem^
        }
    }
    return target, through_slice, {}
}

// Run procedure `name`. For a State_Update procedure `state` is read and, only
// when the call does not fault, replaced by the new state. Results and the new
// state are allocated from `allocator`.
call_proc :: proc(m: ^Module, name: string, state: ^Value, args: []Value, allocator := context.allocator) -> (ret: Value, f: Fault, ok: bool) {
    return call_proc_with(m, name, state, args, {}, allocator)
}

// Run a procedure that may have pointer parameters (stage 13). `args` holds the current value of every value
// parameter, a pointer parameter included (the pointee); `outs[i]` is the final value of pointer parameter i (the
// value written back to the caller's place) and is only meaningful when the call did not fault. A faulting call has
// no effect: `state` is untouched.
call_proc_borrows :: proc(m: ^Module, name: string, state: ^Value, args: []Value, opts: Eval_Options, allocator := context.allocator, budget: ^Vector_Budget = nil) -> (ret: Value, outs: []Value, f: Fault, ok: bool) {
    if !module_ok(m) {
        return {}, nil, {}, false
    }
    pd := find_proc(m, name)
    if pd == nil || len(args) != pd.param_count || (pd.kind == .State_Update) != (state != nil) {
        return {}, nil, {}, false
    }
    ev := Interp{m = m, alloc = allocator, opts = opts}
    ev.budget = budget
    work: Value
    work_ptr: ^Value
    if pd.kind == .State_Update {
        cloned: bool
        work, cloned = clone_value(state^, allocator)
        if !cloned {
            return {}, nil, {}, false
        }
        work_ptr = &work
    }
    journal_begin(&ev, args)
    ret, f = exec_proc(&ev, pd, work_ptr, args, nil, {}, &outs)
    journal_end(&ev)
    if ev.refused || budget != nil && budget.exhausted {
        return {}, nil, {}, false
    }
    if tx_decide(f.kind).commit && pd.kind == .State_Update {
        state^ = work
    }
    return ret, outs, f, true
}

// call_proc with evaluation switches (see Eval_Options).
call_proc_with :: proc(m: ^Module, name: string, state: ^Value, args: []Value, opts: Eval_Options, allocator := context.allocator) -> (ret: Value, f: Fault, ok: bool) {
    if !module_ok(m) {
        return {}, {}, false
    }
    pd := find_proc(m, name)
    if pd == nil || len(args) != pd.param_count || (pd.kind == .State_Update) != (state != nil) {
        return {}, {}, false
    }
    ev := Interp{m = m, alloc = allocator, opts = opts}
    if pd.kind == .State_Update {
        work, cloned := clone_value(state^, allocator)
        if !cloned {
            return {}, {}, false
        }
        journal_begin(&ev, args)
        ret, f = exec_proc(&ev, pd, &work, args, nil, {})
        journal_end(&ev)
        if ev.refused {
            return {}, {}, false
        }
        if tx_decide(f.kind).commit {
            state^ = work
        }
        return ret, f, true
    }
    journal_begin(&ev, args)
    ret, f = exec_proc(&ev, pd, nil, args, nil, {})
    journal_end(&ev)
    if ev.refused {
        return {}, {}, false
    }
    return ret, f, true
}
