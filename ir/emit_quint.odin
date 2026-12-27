package ir

// Quint backend: `ir.Module` -> executable Quint.
//
// Fidelity rules (the reference semantics is eval.odin):
//   * every integer is a Quint `int`; a value is always inside the range of its
//     Odin type. `.Wrap` operations reduce modulo 2^W (wrap_*), `.Checked`
//     operations, / % << >> turn a violated side condition into `fault`.
//   * a Pure procedure becomes   pure def f(args): { ret: R, fault: bool }
//     a State_Update procedure   pure def f(state_in: S, args): { st: S, ret: R, fault: bool }
//     Fields other than `fault` are meaningful only when `fault` is false; a
//     caller commits the new state only when no fault happened.
//   * the body is a chain of immutable "frames" { st, done, fault, ret, l<N>_<name> }.
//     `return` sets done, a fault sets done and fault, every statement after
//     that is skipped; branches rebuild the frame, so the text stays linear.
//   * enums are sum types with constructors <Type>_<Member>; structs are records.
//   * generated text is deterministic and carries the source SHA-256 and a hash
//     of its own body, so check_quint rejects stale and hand-edited files.

import "core:crypto/sha2"
import "core:fmt"
import "core:strings"

Quint_Options :: struct {
    module_name:      string, // Quint module name; defaults to the package name
    source_label:     string, // path recorded in the header
    check_invariants: bool, // advanced fragment: a false spec.invariant faults with Invariant_Violation (as eval.odin does on request)
    cli_bounds:       []Quint_Bound, // recorded in the header; they were applied to the module by apply_quint_bounds
}

// `--quint-bound PROC=K`: an explicit finite bound for the loops (and the recursion) of PROC that have none in
// the source. It is a property of the IR, so the evaluator that produces the expected vectors agrees with it.
Quint_Bound :: struct {
    proc_name: string,
    limit:     u64,
}

// Give every loop of the named procedures that has no bound the bound `limit` (Bound_Exceeded after that many
// iterations), and a recursive procedure without spec.bound the depth `limit`. Returns the first name that is not
// a procedure of the module.
apply_quint_bounds :: proc(m: ^Module, bounds: []Quint_Bound) -> (unknown: string, ok: bool) {
    for b in bounds {
        p := find_proc(m, b.proc_name)
        if p == nil || !p.valid {
            return b.proc_name, false
        }
        if p.is_recursive && p.rec_bound.kind == .None {
            p.rec_bound = Loop_Bound{.Explicit_Bound, b.limit}
        }
        apply_loop_bound :: proc(s: ^Stmt, data: rawptr) {
            lim := (cast(^u64)data)^
            if loop, is_loop := &s.node.(For_Loop_Stmt); is_loop && loop.bound.kind == .None {
                loop.bound = Loop_Bound{.Explicit_Bound, lim}
            }
        }
        limit := b.limit
        visit_stmts(p.body, &limit, apply_loop_bound)
    }
    return "", true
}

// Limits of the bounded Quint encodings (advanced fragment).
MAX_QUINT_LOOP_BOUND :: 1024
MAX_QUINT_REC_DEPTH :: 64

QUINT_FORMAT :: "raven-ir/1 quint"

sha256_hex :: proc(s: string, allocator := context.allocator) -> string {
    sum: [sha2.DIGEST_SIZE_256]byte
    ctx: sha2.Context_256
    sha2.init_256(&ctx)
    sha2.update(&ctx, transmute([]byte)s)
    sha2.final(&ctx, sum[:])
    return hex_string(sum[:], allocator)
}

@(private = "file")
Q :: struct {
    m:        ^Module,
    b:        strings.Builder, // body of the current definition
    indent:   int,
    diags:    [dynamic]Diagnostic,
    tmp:      int,
    // current procedure
    p:        ^Proc_Decl,
    frame:    string,
    may_done: bool, // the incoming frame may already be done
    exits:    bool, // the statement being translated may set done
    pnames:   map[int]string, // parameter local id -> Quint name
    // helper usage
    used_wrap: [Int_Kind]bool,
    used_in:   [Int_Kind]bool,
    used:      map[string]bool,
    used_enum: map[string]bool,
    taken:     map[string]string, // module level identifier -> what it names
    qproc:     map[string]string,
    qconst:    map[string]string,
    qtype:     map[string]string,
    // advanced fragment
    adv:          bool, // the module uses arrays, slices, loops, recursion or borrows: faults carry their kind (str)
    check_inv:    bool,
    exact:        bool, // measures use exact + - *
    native:       bool, // invariants evaluate in wrapping Odin arithmetic
    uses_flow:    bool, // the procedure has a loop: frames carry `flow` (0 normal, 1 loop finished/break, 2 continue)
    frame_params: map[int]bool, // parameters that live in the frame (written through)
    depth:        int, // recursion depth level of the definition being emitted
    in_chain:     bool, // emitting a depth-indexed definition of a recursive procedure
    cur_m:        string, // value holding the measure of the current activation
    loop_no:      int,
    bound_notes:  [dynamic]string,
    noted:        map[string]bool,
}

@(private = "file")
RESERVED :: []string{
    "module", "const", "var", "assume", "type", "val", "def", "pure", "action", "run", "temporal", "nondet", "import",
    "export", "from", "as", "if", "else", "all", "any", "and", "or", "iff", "implies", "match", "true", "false", "int",
    "str", "bool", "Int", "Nat", "Bool", "Set", "List", "Map", "Rec", "Tup", "always", "eventually", "next", "enabled",
    "assert", "not", "size", "length", "get", "set", "put", "keys", "values", "exists", "forall", "filter", "map", "fold",
    "foldl", "foldr", "head", "tail", "append", "concat", "range", "slice", "indices", "select", "replaceAt", "nth",
    "oneOf", "chooseSome", "powerset", "flatten", "union", "intersect", "exclude", "contains", "subseteq", "mapBy",
    "setBy", "setOfMaps", "to", "in", "reps", "then", "with", "fail", "unless", "orKeep", "weakFair", "strongFair",
    "q", "invariant", "observation", "leadsTo", "mustChange", "ite", "unionMatch", "ifElse", "state_in", "ret", "st",
    "done", "fault",
}

// Quint builtin operators that `quint typecheck` refuses to see redefined (QNT101),
// as definitions and as parameters. Each was confirmed against quint
// (impl-plans/fix-quint.md). A procedure or constant with such a name is rejected
// (a silent rename would leave the plain name bound to the builtin); a parameter is
// renamed, nobody calls a parameter by name.
@(private = "file")
BUILTIN_OPS :: []string{
    "eq", "neq", "item", "field", "fieldNames", "tuples", "isFinite", "getOnlyElement", "allLists", "allListsUpTo",
    "setToMap", "iadd", "isub", "iuminus", "imul", "idiv", "imod", "ipow", "ilt", "igt", "ilte", "igte", "assign",
    "expect", "actionAll", "actionAny", "variant", "matchVariant",
}

@(private = "file")
is_builtin_op :: proc(s: string) -> bool {
    for b in BUILTIN_OPS {
        if s == b {
            return true
        }
    }
    return false
}

// Words Quint rejects as a module name (probed with `quint typecheck`), plus the
// contextual keywords of the import syntax.
@(private = "file")
MODULE_KEYWORDS :: []string{
    "module", "const", "var", "assume", "type", "val", "def", "pure", "action", "run", "temporal", "nondet", "import",
    "export", "from", "as", "if", "else", "all", "any", "and", "or", "iff", "implies", "match", "true", "false", "int",
    "str", "bool",
}

// "" when `name` is usable as a Quint module name (and, with `_vectors` appended, as
// the vector module), otherwise the reason.
quint_module_name_problem :: proc(name: string) -> string {
    if name == "" {
        return "the module name is empty"
    }
    for ch, i in transmute([]u8)name {
        letter := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_'
        digit := ch >= '0' && ch <= '9'
        if !(letter || (digit && i > 0)) {
            return fmt.aprintf("the module name '%s' is not a Quint identifier ([A-Za-z_][A-Za-z0-9_]*)", name)
        }
    }
    if name == "_" {
        return "the module name '_' is not a Quint identifier"
    }
    for k in MODULE_KEYWORDS {
        if name == k {
            return fmt.aprintf("the module name '%s' is a Quint keyword; choose another with --module", name)
        }
    }
    return ""
}

// ASCII Odin identifier characters are the only ones copied into Quint.
@(private = "file")
ascii_ident :: proc(s: string) -> bool {
    for ch in transmute([]u8)s {
        if ch >= 0x80 {
            return false
        }
    }
    return true
}

@(private = "file")
HELPERS :: []string{
    "wrap_modulo", "div_trunc", "rem_trunc", "floor_div", "shift_amount", "shl_raw", "shr_raw", "bit_at", "bit_op",
    "bit_combine", "min_int", "max_int",
}

@(private = "file")
is_helper_name :: proc(s: string) -> bool {
    for h in HELPERS {
        if s == h {
            return true
        }
    }
    if strings.has_prefix(s, "wrap_") || strings.has_prefix(s, "in_") || strings.has_prefix(s, "enum_value_") {
        return true
    }
    return false
}

@(private = "file")
is_temp_name :: proc(s: string) -> bool {
    if len(s) < 2 || (s[0] != 't' && s[0] != 'f' && s[0] != 'e') {
        return false
    }
    for ch in transmute([]u8)s[1:] {
        if ch < '0' || ch > '9' {
            return false
        }
    }
    return true
}

@(private = "file")
is_reserved :: proc(s: string) -> bool {
    for r in RESERVED {
        if s == r {
            return true
        }
    }
    return false
}

// Value level identifier: lower-case words stay, collisions get the `u_` prefix.
@(private = "file")
qval :: proc(name: string) -> string {
    if is_reserved(name) || is_helper_name(name) || is_temp_name(name) || name[0] == '_' || name[0] == 'l' && is_local_name(name) {
        return strings.concatenate({"u_", name})
    }
    return name
}

// l<digits>_<rest> is reserved for frame fields.
@(private = "file")
is_local_name :: proc(s: string) -> bool {
    if len(s) < 3 || s[0] != 'l' {
        return false
    }
    i := 1
    for i < len(s) && s[i] >= '0' && s[i] <= '9' {
        i += 1
    }
    return i > 1 && i < len(s) && s[i] == '_'
}

@(private = "file")
qtype_name :: proc(name: string) -> string {
    first := name[0]
    if first < 'A' || first > 'Z' || is_reserved(name) {
        return strings.concatenate({"T_", name})
    }
    return name
}

@(private = "file")
literal :: proc(v: i128) -> string {
    if v < 0 {
        return fmt.aprintf("(-%d)", -v)
    }
    return fmt.aprintf("%d", v)
}

@(private = "file")
is_simple :: proc(s: string) -> bool {
    if s == "" {
        return false
    }
    if s[0] == '(' {
        // (-123)
        if len(s) < 4 || s[1] != '-' || s[len(s) - 1] != ')' {
            return false
        }
        for ch in transmute([]u8)s[2:len(s) - 1] {
            if ch < '0' || ch > '9' {
                return false
            }
        }
        return true
    }
    for ch in transmute([]u8)s {
        ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '.'
        if !ok {
            return false
        }
    }
    return true
}

@(private = "file")
q_diag :: proc(q: ^Q, code: Diag_Code, span: Source_Span, format: string, args: ..any) {
    append(&q.diags, Diagnostic{code, span, fmt.aprintf(format, ..args)})
}

@(private = "file")
w :: proc(q: ^Q, format: string, args: ..any) {
    for _ in 0 ..< q.indent {
        strings.write_string(&q.b, "  ")
    }
    fmt.sbprintf(&q.b, format, ..args)
    strings.write_byte(&q.b, '\n')
}

@(private = "file")
fresh :: proc(q: ^Q, prefix: string) -> string {
    q.tmp += 1
    return fmt.aprintf("%s%d", prefix, q.tmp)
}

@(private = "file")
use :: proc(q: ^Q, name: string) {
    q.used[name] = true
}

@(private = "file")
wrap_fn :: proc(q: ^Q, k: Int_Kind) -> string {
    q.used_wrap[k] = true
    use(q, "wrap_modulo")
    return fmt.aprintf("wrap_%s", int_name(k))
}

@(private = "file")
in_fn :: proc(q: ^Q, k: Int_Kind) -> string {
    q.used_in[k] = true
    return fmt.aprintf("in_%s", int_name(k))
}

@(private = "file")
enum_value_fn :: proc(q: ^Q, enum_name: string) -> string {
    q.used_enum[enum_name] = true
    return fmt.aprintf("enum_value_%s", q.qtype[enum_name])
}

@(private = "file")
qtype_of :: proc(q: ^Q, t: Type) -> string {
    #partial switch t.kind {
    case .Bool:         return "bool"
    case .Int:          return "int"
    case .Enum, .Struct: return q.qtype[t.name]
    case .Array, .Slice: return fmt.aprintf("List[%s]", qtype_of(q, t.elem^))
    }
    return "int"
}

@(private = "file")
ctor_name :: proc(q: ^Q, enum_name, member: string) -> string {
    return fmt.aprintf("%s_%s", q.qtype[enum_name], member)
}

@(private = "file")
enum_ctor_for_value :: proc(q: ^Q, t: Type, v: i128) -> (string, bool) {
    ed := find_enum(q.m, t.name)
    if ed == nil {
        return "", false
    }
    for mem in ed.members {
        if mem.value == v {
            return ctor_name(q, t.name, mem.name), true
        }
    }
    return "", false
}

@(private = "file")
zero_expr :: proc(q: ^Q, t: Type, span: Source_Span) -> string {
    #partial switch t.kind {
    case .Bool:
        return "false"
    case .Int:
        return "0"
    case .Enum:
        s, ok := enum_ctor_for_value(q, t, 0)
        if !ok {
            q_diag(q, .E_ENUM_ZERO, span, "enum %s has no member with value 0", t.name)
            return "0"
        }
        return s
    case .Struct:
        sd := find_struct(q.m, t.name)
        sb: strings.Builder
        strings.write_string(&sb, "{ ")
        for f, i in sd.fields {
            if i > 0 {
                strings.write_string(&sb, ", ")
            }
            fmt.sbprintf(&sb, "%s: %s", qval(f.name), zero_expr(q, f.type, span))
        }
        strings.write_string(&sb, " }")
        return strings.to_string(sb)
    case .Array:
        z := zero_expr(q, t.elem^, span)
        if t.array_len <= 8 {
            parts := make([dynamic]string)
            for _ in 0 ..< t.array_len {
                append(&parts, z)
            }
            return fmt.aprintf("[%s]", strings.join(parts[:], ", "))
        }
        return fmt.aprintf("range(0, %d).foldl([], (z_acc, _) => z_acc.append(%s))", t.array_len, z)
    case .Slice:
        return "[]"
    }
    return "0"
}

// ---------------------------------------------------------------- faults
//
// Core fragment: a fault is a boolean condition ("" cannot fault), `fault: bool` in frames and results.
// Advanced fragment: a fault is a str expression naming the Fault_Kind ("" = none inside Quint, a
// non-empty Odin string only means "can fault"), so the first fault in evaluation order wins exactly as in
// eval.odin. The core text is produced by the very same format strings as before.

@(private = "file")
fseq :: proc(q: ^Q, a, b: string) -> string {
    if !q.adv {
        return orf(a, b)
    }
    if a == "" {
        return b
    }
    if b == "" {
        return a
    }
    aa := bind_fault(q, a)
    return fmt.aprintf("(if (%s != \"\") %s else %s)", aa, aa, b)
}

@(private = "file")
fcond :: proc(q: ^Q, cond: string, kind: Fault_Kind) -> string {
    if !q.adv {
        return cond
    }
    return fmt.aprintf("(if (%s) \"%v\" else \"\")", cond, kind)
}

// `fault_text` is true when f (non-empty) holds a fault.
@(private = "file")
fany :: proc(q: ^Q, f: string) -> string {
    if !q.adv {
        return f
    }
    return fmt.aprintf("%s != \"\"", f)
}

// frame text of a fault with the fault expression f
@(private = "file")
fault_frame_of :: proc(q: ^Q, frame, f: string) -> string {
    if !q.adv {
        return fault_frame(frame)
    }
    return fmt.aprintf("{{ ...%s, done: true, fault: %s }}", frame, f)
}

// `if (<fault>) <fault frame> else <rest>`
@(private = "file")
fault_ite :: proc(q: ^Q, f, frame, rest: string) -> string {
    ff := f
    if q.adv {
        ff = bind_fault(q, f)
    }
    return fmt.aprintf("if (%s) %s else %s", fany(q, ff), fault_frame_of(q, frame, ff), rest)
}

// the frame may be stopped: returned, faulted, or (inside a loop) broken out of / continuing
@(private = "file")
stopped :: proc(q: ^Q, frame: string) -> string {
    if q.uses_flow {
        return fmt.aprintf("(%s.done or %s.flow != 0)", frame, frame)
    }
    return fmt.aprintf("%s.done", frame)
}

// ---------------------------------------------------------------- expressions

@(private = "file")
Ev :: struct {
    v: string, // value expression
    f: string, // fault condition ("" when the expression cannot fault)
}

@(private = "file")
orf :: proc(a, b: string) -> string {
    if a == "" {
        return b
    }
    if b == "" {
        return a
    }
    return fmt.aprintf("%s or %s", a, b)
}

@(private = "file")
bind :: proc(q: ^Q, v: string) -> string {
    t := fresh(q, "t")
    w(q, "val %s = %s", t, v)
    return t
}

@(private = "file")
atom :: proc(q: ^Q, v: string) -> string {
    if is_simple(v) {
        return v
    }
    return bind(q, v)
}

@(private = "file")
bind_fault :: proc(q: ^Q, f: string) -> string {
    if f == "" || is_simple(f) || (strings.has_suffix(f, ".fault") && !strings.contains(f, " ")) {
        return f
    }
    t := fresh(q, "e")
    w(q, "val %s = %s", t, f)
    return t
}

@(private = "file")
literal_int :: proc(e: ^Expr) -> (i128, bool) {
    if n, ok := e.node.(Int_Lit); ok {
        return n.value, true
    }
    if n, ok := e.node.(Const_Ref); ok {
        return n.value, true
    }
    return 0, false
}

@(private = "file")
local_ref :: proc(q: ^Q, id: int) -> string {
    // Parameters copied into the frame may already have been written through
    // a slice or borrow. Reading the original argument loses those updates.
    if name, ok := q.pnames[id]; ok && !(id in q.frame_params) {
        return name
    }
    return fmt.aprintf("%s.l%d_%s", q.frame, id, q.p.locals[id].name)
}

@(private = "file")
expr :: proc(q: ^Q, e: ^Expr) -> Ev {
    switch n in e.node {
    case Int_Lit:
        if e.type.kind == .Enum {
            if s, ok := enum_ctor_for_value(q, e.type, n.value); ok {
                return {s, ""}
            }
        }
        return {literal(n.value), ""}
    case Bool_Lit:
        return {"true" if n.value else "false", ""}
    case Enum_Lit:
        return {ctor_name(q, n.enum_name, n.member), ""}
    case Const_Ref:
        #partial switch e.type.kind {
        case .Bool:
            return {"true" if n.value != 0 else "false", ""}
        case .Enum:
            if s, ok := enum_ctor_for_value(q, e.type, n.value); ok {
                return {s, ""}
            }
        }
        if cd := find_const(q.m, n.name); cd != nil && cd.value == n.value {
            return {q.qconst[n.name], ""}
        }
        return {literal(n.value), ""}
    case Local_Ref:
        return {local_ref(q, n.id), ""}
    case State_Read:
        return {fmt.aprintf("%s.st", q.frame), ""}
    case Field_Read:
        base := expr(q, n.base)
        return {fmt.aprintf("%s.%s", atom(q, base.v), qval(n.field)), base.f}
    case Unary:
        x := expr(q, n.operand)
        return unary(q, e, n, x)
    case Binary:
        return binary(q, e, n)
    case Cast:
        x := expr(q, n.operand)
        src := n.operand.type
        #partial switch src.kind {
        case .Enum:
            return {fmt.aprintf("%s(%s)", wrap_fn(q, e.type.int_kind), fmt.aprintf("%s(%s)", enum_value_fn(q, src.name), x.v)), x.f}
        case .Bool:
            return {fmt.aprintf("(if (%s) 1 else 0)", x.v), x.f}
        case .Int:
            if !q.exact && int_min(e.type.int_kind) <= int_min(src.int_kind) && int_max(src.int_kind) <= int_max(e.type.int_kind) {
                return x
            }
        }
        return {fmt.aprintf("%s(%s)", wrap_fn(q, e.type.int_kind), x.v), x.f}
    case Call:
        callee := find_proc(q.m, n.callee)
        cargs := make([dynamic]Call_Arg)
        for a in n.args {
            append(&cargs, Call_Arg{value = a})
        }
        co := emit_call(q, callee, cargs[:], "", nil, e.span)
        return {fmt.aprintf("%s.ret", co.call), co.f}
    case Builtin_Call:
        f := ""
        vs: [3]string
        for a, i in n.args {
            r := expr(q, a)
            vs[i] = r.v
            f = fseq(q, f, r.f)
        }
        switch n.builtin {
        case .Min:
            use(q, "min_int")
            return {fmt.aprintf("min_int(%s, %s)", vs[0], vs[1]), f}
        case .Max:
            use(q, "max_int")
            return {fmt.aprintf("max_int(%s, %s)", vs[0], vs[1]), f}
        case .Clamp:
            use(q, "min_int")
            use(q, "max_int")
            return {fmt.aprintf("min_int(max_int(%s, %s), %s)", vs[0], vs[1], vs[2]), f}
        }
    case Struct_Lit:
        sb: strings.Builder
        strings.write_string(&sb, "{ ")
        f := ""
        // Evaluate in source order, but preserve declaration order in the output record.
        values, values_err := make([]string, len(n.fields))
        if values_err != nil {
            return {}
        }
        for k in 0 ..< len(n.fields) {
            i := n.order[k] if n.order != nil else k
            r := expr(q, n.fields[i].value)
            values[i] = r.v
            f = fseq(q, f, r.f)
        }
        for fi, i in n.fields {
            if i > 0 {
                strings.write_string(&sb, ", ")
            }
            fmt.sbprintf(&sb, "%s: %s", qval(fi.name), values[i])
        }
        strings.write_string(&sb, " }")
        return {strings.to_string(sb), f}
    case Index_Read:
        // base, index, then the bounds check (eval.odin); out of range never reaches the list access
        b := expr(q, n.base)
        i := expr(q, n.index)
        ba := atom(q, b.v)
        ia := atom(q, i.v)
        inb := fmt.aprintf("(%s >= 0 and %s < %s.length())", ia, ia, ba)
        f := fseq(q, fseq(q, b.f, i.f), fcond(q, fmt.aprintf("not%s", inb), .Index_OOB))
        return {fmt.aprintf("(if %s %s[%s] else %s)", inb, ba, ia, zero_expr(q, e.type, e.span)), f}
    case Slice_Expr:
        b := expr(q, n.base)
        ba := atom(q, b.v)
        lo := Ev{"0", ""}
        if n.low != nil {
            lo = expr(q, n.low)
        }
        hi := Ev{"", ""}
        if n.high != nil {
            hi = expr(q, n.high)
        } else {
            hi.v = bind(q, fmt.aprintf("%s.length()", ba))
        }
        la := atom(q, lo.v)
        ha := atom(q, hi.v)
        ok := fmt.aprintf("(0 <= %s and %s <= %s and %s <= %s.length())", la, la, ha, ha, ba)
        f := fseq(q, fseq(q, fseq(q, b.f, lo.f), hi.f), fcond(q, fmt.aprintf("not%s", ok), .Slice_OOB))
        return {fmt.aprintf("(if %s %s.slice(%s, %s) else [])", ok, ba, la, ha), f}
    case Len_Expr:
        b := expr(q, n.operand)
        ba := atom(q, b.v)
        len_v := bind(q, fmt.aprintf("%s.length()", ba))
        f := fseq(q, b.f, fcond(q, fmt.aprintf("%s > %s", len_v, literal(int_max(e.type.int_kind))), .Len_Overflow))
        return {len_v, f}
    case Array_Lit:
        parts := make([dynamic]string)
        f := ""
        for el in n.elems {
            r := expr(q, el)
            append(&parts, r.v)
            f = fseq(q, f, r.f)
        }
        return {fmt.aprintf("[%s]", strings.join(parts[:], ", ")), f}
    }
    return {"0", ""}
}

@(private = "file")
unary :: proc(q: ^Q, e: ^Expr, n: Unary, x: Ev) -> Ev {
    switch n.op {
    case .Not:
        return {fmt.aprintf("not(%s)", x.v), x.f}
    case .Bit_Not:
        return {fmt.aprintf("%s(-%s - 1)", wrap_fn(q, e.type.int_kind), atom(q, x.v)), x.f}
    case .Neg:
        k := e.type.int_kind
        raw := bind(q, fmt.aprintf("(0 - %s)", atom(q, x.v)))
        if q.exact {
            return {raw, x.f}
        }
        if !q.native && n.mode == .Checked {
            f := bind_fault(q, fseq(q, x.f, fcond(q, fmt.aprintf("not(%s(%s))", in_fn(q, k), raw), .Overflow)))
            return {raw, f}
        }
        return {fmt.aprintf("%s(%s)", wrap_fn(q, k), raw), x.f}
    }
    return x
}

@(private = "file")
binary :: proc(q: ^Q, e: ^Expr, n: Binary) -> Ev {
    l := expr(q, n.left)
    r := expr(q, n.right)
    k := e.type.int_kind
    f := fseq(q, l.f, r.f)
    // Enum operands compare through their numeric value except for == and !=.
    ov :: proc(q: ^Q, x: ^Expr, v: string) -> string {
        if x.type.kind == .Enum {
            return fmt.aprintf("%s(%s)", enum_value_fn(q, x.type.name), v)
        }
        return v
    }
    switch n.op {
    case .And:
        // the right operand is only evaluated when the left one is true
        rf := ""
        if r.f != "" {
            if q.adv {
                rf = fmt.aprintf("(if (%s) %s else \"\")", l.v, r.f)
            } else {
                rf = fmt.aprintf("(%s and %s)", l.v, r.f)
            }
        }
        return {fmt.aprintf("(%s and %s)", l.v, r.v), bind_fault(q, fseq(q, l.f, rf))}
    case .Or:
        rf := ""
        if r.f != "" {
            if q.adv {
                rf = fmt.aprintf("(if (not(%s)) %s else \"\")", l.v, r.f)
            } else {
                rf = fmt.aprintf("(not(%s) and %s)", l.v, r.f)
            }
        }
        return {fmt.aprintf("(%s or %s)", l.v, r.v), bind_fault(q, fseq(q, l.f, rf))}
    case .Eq: return {fmt.aprintf("(%s == %s)", l.v, r.v), f}
    case .Ne: return {fmt.aprintf("(%s != %s)", l.v, r.v), f}
    case .Lt: return {fmt.aprintf("(%s < %s)", ov(q, n.left, l.v), ov(q, n.right, r.v)), f}
    case .Le: return {fmt.aprintf("(%s <= %s)", ov(q, n.left, l.v), ov(q, n.right, r.v)), f}
    case .Gt: return {fmt.aprintf("(%s > %s)", ov(q, n.left, l.v), ov(q, n.right, r.v)), f}
    case .Ge: return {fmt.aprintf("(%s >= %s)", ov(q, n.left, l.v), ov(q, n.right, r.v)), f}
    case .Add, .Sub, .Mul:
        op := "+"
        if n.op == .Sub { op = "-" }
        if n.op == .Mul { op = "*" }
        raw := bind(q, fmt.aprintf("(%s %s %s)", l.v, op, r.v))
        if q.exact {
            // measures: exact integers; a product beyond 2^100 faults as in eval.odin
            if n.op == .Mul {
                return {raw, bind_fault(q, fseq(q, f, fcond(q, fmt.aprintf("(%s > %d or %s < -%d)", raw, i128(1) << 100, raw, i128(1) << 100), .Overflow)))}
            }
            return {raw, f}
        }
        if !q.native && n.mode == .Checked {
            return {raw, bind_fault(q, fseq(q, f, fcond(q, fmt.aprintf("not(%s(%s))", in_fn(q, k), raw), .Overflow)))}
        }
        return {fmt.aprintf("%s(%s)", wrap_fn(q, k), raw), f}
    case .Div, .Rem:
        a := atom(q, l.v)
        b := atom(q, r.v)
        c, is_lit := literal_int(n.right)
        if !kernel_can_elide_div(k, is_lit, c) {
            if !is_lit || c == 0 {
                f = fseq(q, f, fcond(q, fmt.aprintf("(%s == 0)", b), .Div_By_Zero))
            }
            if int_signed(k) && (!is_lit || c == -1) {
                f = fseq(q, f, fcond(q, fmt.aprintf("(%s == %s and %s == -1)", a, literal(int_min(k)), b), .Div_Overflow))
            }
        }
        if n.op == .Div {
            use(q, "div_trunc")
            return {fmt.aprintf("div_trunc(%s, %s)", a, b), bind_fault(q, f)}
        }
        use(q, "rem_trunc")
        return {fmt.aprintf("rem_trunc(%s, %s)", a, b), bind_fault(q, f)}
    case .Bit_And, .Bit_Or, .Bit_Xor, .Bit_And_Not:
        use(q, "bit_combine")
        use(q, "bit_op")
        use(q, "bit_at")
        code := 0
        #partial switch n.op {
        case .Bit_Or:      code = 1
        case .Bit_Xor:     code = 2
        case .Bit_And_Not: code = 3
        }
        return {fmt.aprintf("%s(bit_combine(%d, %s, %s, %d))", wrap_fn(q, k), code, l.v, r.v, int_bits(k)), f}
    case .Shl, .Shr:
        a := atom(q, l.v)
        b := atom(q, r.v)
        f = bind_fault(q, fseq(q, f, fcond(q, fmt.aprintf("(%s < 0 or %s >= %d)", b, b, int_bits(k)), .Shift_Range)))
        if n.op == .Shl {
            use(q, "shl_raw")
            use(q, "shift_amount")
            return {fmt.aprintf("%s(shl_raw(%s, %s))", wrap_fn(q, k), a, b), f}
        }
        use(q, "shr_raw")
        use(q, "shift_amount")
        use(q, "floor_div")
        return {fmt.aprintf("shr_raw(%s, %s)", a, b), f}
    }
    return {"0", ""}
}

// ---------------------------------------------------------------- statements

@(private = "file")
fault_frame :: proc(frame: string) -> string {
    return fmt.aprintf("{{ ...%s, done: true, fault: true }}", frame)
}

// { ...base, a: { ...base.a, b: v } }
@(private = "file")
update_path :: proc(base: string, path: []string, v: string) -> string {
    if len(path) == 0 {
        return v
    }
    inner := update_path(fmt.aprintf("%s.%s", base, qval(path[0])), path[1:], v)
    return fmt.aprintf("{{ ...%s, %s: %s }}", base, qval(path[0]), inner)
}

// ---- places and views (advanced fragment)
//
// A place is a root (the state, a local or a parameter living in the frame) and steps: field, checked
// index, checked range. Resolving a place evaluates its index expressions once, in order, and collects
// the bounds faults; `value` is the read of the place. Writing a place back is a functional update of
// the root (lens_set), which only runs on the non-faulting branch.

@(private = "file")
Rstep_Kind :: enum u8 {
    Field,
    Index,
    Range,
}

@(private = "file")
Rstep :: struct {
    kind:  Rstep_Kind,
    field: string,
    a, b:  string, // Index: the frozen index; Range: the frozen bounds
    elem:  Type, // Index: element type
}

@(private = "file")
Rplace :: struct {
    field: string, // the frame field holding the root ("" when the root cannot be written)
    value: string, // read of the place at the moment it was resolved
    steps: [dynamic]Rstep,
    f:     string, // faults of the resolution
    type:  Type,
}

@(private = "file")
place_root :: proc(q: ^Q, root: Place_Root, local: int) -> (rp: Rplace) {
    switch root {
    case .State:
        rp.field = "st"
        rp.value = fmt.aprintf("%s.st", q.frame)
        rp.type = Type{kind = .Struct, name = q.p.state_type}
    case .Local:
        rp.type = q.p.locals[local].type
        if local < q.p.param_count && !(local in q.frame_params) {
            rp.value = q.pnames[local]
        } else {
            rp.field = fmt.aprintf("l%d_%s", local, q.p.locals[local].name)
            rp.value = fmt.aprintf("%s.%s", q.frame, rp.field)
        }
    }
    return
}

// base[idx], or the zero value when idx is out of range (never evaluated on a faulting path)
@(private = "file")
safe_get :: proc(q: ^Q, base, idx: string, elem: Type, span: Source_Span) -> string {
    return bind(q, fmt.aprintf("(if (%s >= 0 and %s < %s.length()) %s[%s] else %s)", idx, idx, base, base, idx, zero_expr(q, elem, span)))
}

@(private = "file")
push_field :: proc(q: ^Q, rp: ^Rplace, name: string) {
    append(&rp.steps, Rstep{kind = .Field, field = name})
    sd := find_struct(q.m, rp.type.name)
    rp.type = sd.fields[struct_field_index(sd, name)].type
    rp.value = fmt.aprintf("%s.%s", rp.value, qval(name))
}

@(private = "file")
push_index :: proc(q: ^Q, rp: ^Rplace, ie: Ev, span: Source_Span) {
    ia := atom(q, ie.v)
    rp.f = fseq(q, rp.f, ie.f)
    rp.f = fseq(q, rp.f, fcond(q, fmt.aprintf("not(%s >= 0 and %s < %s.length())", ia, ia, rp.value), .Index_OOB))
    elem := rp.type.elem^
    append(&rp.steps, Rstep{kind = .Index, a = ia, elem = elem})
    rp.value = safe_get(q, rp.value, ia, elem, span)
    rp.type = elem
}

@(private = "file")
push_range :: proc(q: ^Q, rp: ^Rplace, lo, hi: Ev) {
    la := atom(q, lo.v)
    ha := atom(q, hi.v)
    ok := fmt.aprintf("(0 <= %s and %s <= %s and %s <= %s.length())", la, la, ha, ha, rp.value)
    rp.f = fseq(q, fseq(q, fseq(q, rp.f, lo.f), hi.f), fcond(q, fmt.aprintf("not%s", ok), .Slice_OOB))
    append(&rp.steps, Rstep{kind = .Range, a = la, b = ha})
    rp.value = bind(q, fmt.aprintf("(if %s %s.slice(%s, %s) else [])", ok, rp.value, la, ha))
    rp.type = type_slice(rp.type.elem^)
}

@(private = "file")
resolve_place :: proc(q: ^Q, p: Place) -> Rplace {
    rp := place_root(q, p.root, p.local)
    for st in p.path {
        switch st.kind {
        case .Field:
            push_field(q, &rp, st.field)
        case .Index:
            ie := expr(q, st.index)
            push_index(q, &rp, ie, st.span)
        }
    }
    return rp
}

// The place an array / slice valued expression denotes (a variable, field, element or sub-slice of one),
// evaluating its index and bound expressions in the order expr() would. ok is false for a temporary.
@(private = "file")
view_of :: proc(q: ^Q, e: ^Expr) -> (rp: Rplace, ok: bool) {
    #partial switch n in e.node {
    case Local_Ref:
        return place_root(q, .Local, n.id), true
    case State_Read:
        return place_root(q, .State, 0), true
    case Field_Read:
        rp, ok = view_of(q, n.base)
        if ok {
            push_field(q, &rp, n.field)
        }
        return
    case Index_Read:
        rp, ok = view_of(q, n.base)
        if ok {
            push_index(q, &rp, expr(q, n.index), e.span)
        }
        return
    case Slice_Expr:
        rp, ok = view_of(q, n.base)
        if ok {
            lo := Ev{"0", ""}
            if n.low != nil {
                lo = expr(q, n.low)
            }
            hi := Ev{"", ""}
            if n.high != nil {
                hi = expr(q, n.high)
            } else {
                hi.v = bind(q, fmt.aprintf("%s.length()", rp.value))
            }
            push_range(q, &rp, lo, hi)
        }
        return
    }
    return {}, false
}

// New text of the root `base` after writing v at the end of steps.
@(private = "file")
lens_set :: proc(q: ^Q, base: string, steps: []Rstep, v: string, span: Source_Span) -> string {
    if len(steps) == 0 {
        return v
    }
    s := steps[0]
    rest := steps[1:]
    switch s.kind {
    case .Field:
        inner := lens_set(q, fmt.aprintf("%s.%s", base, qval(s.field)), rest, v, span)
        return fmt.aprintf("{{ ...%s, %s: %s }}", base, qval(s.field), inner)
    case .Index:
        inner := v
        if len(rest) > 0 {
            inner = lens_set(q, safe_get(q, base, s.a, s.elem, span), rest, v, span)
        }
        return fmt.aprintf("%s.replaceAt(%s, %s)", base, s.a, inner)
    case .Range:
        inner := v
        if len(rest) > 0 {
            inner = lens_set(q, bind(q, fmt.aprintf("%s.slice(%s, %s)", base, s.a, s.b)), rest, v, span)
        }
        return fmt.aprintf("%s.slice(0, %s).concat(%s).concat(%s.slice(%s, %s.length()))", base, s.a, inner, base, s.b, base)
    }
    return v
}

// The write only happens when no fault occurred so far (`fault` is the fault expression, an atom): a faulting
// call leaves the frame alone, so no out-of-range splice or replaceAt is ever evaluated.
@(private = "file")
write_place :: proc(q: ^Q, rp: Rplace, v: string, fault: string, span: Source_Span) {
    if rp.field == "" {
        q_diag(q, .E_INTERNAL, span, "write to a read-only parameter reached the Quint emitter")
        return
    }
    upd := lens_set(q, fmt.aprintf("%s.%s", q.frame, rp.field), rp.steps[:], v, span)
    nf := fresh(q, "f")
    if fault == "" {
        w(q, "val %s = {{ ...%s, %s: %s }}", nf, q.frame, rp.field, upd)
    } else {
        w(q, "val %s = if (%s) %s else {{ ...%s, %s: %s }}", nf, fany(q, fault), q.frame, q.frame, rp.field, upd)
    }
    q.frame = nf
}

// ---- calls

@(private = "file")
Call_Arg :: struct {
    is_borrow: bool,
    value:     ^Expr,
    place:     Place,
}

@(private = "file")
Call_Out :: struct {
    call: string, // the bound result of the callee
    f:    string, // faults of the argument evaluation, then of the call
}

@(private = "file")
Wb :: struct {
    rp:  Rplace,
    out: string, // field of the callee's result holding the final value
}

@(private = "file")
chain_name :: proc(q: ^Q, p: ^Proc_Decl, depth: int) -> string {
    return fmt.aprintf("%s__d%d", q.qproc[p.name], depth)
}

@(private = "file")
out_field :: proc(callee: ^Proc_Decl, i: int) -> string {
    return fmt.aprintf("o%d_%s", i, callee.locals[i].name)
}

// Call of `callee`: arguments in order (a borrowed place and a slice written by the callee are resolved
// once, here), the call itself, then - only meaningful when it did not fault - the final values of the
// borrows written back into the caller's places, in argument order. `state_text` is the state passed to a
// state-update callee (or "" with state_place for a borrowed state).
@(private = "file")
emit_call :: proc(q: ^Q, callee: ^Proc_Decl, args: []Call_Arg, state_text: string, state_place: ^Place, span: Source_Span) -> Call_Out {
    f := ""
    texts := make([dynamic]string)
    wbs := make([dynamic]Wb)
    st_text := state_text
    if state_place != nil {
        rp := resolve_place(q, state_place^)
        f = fseq(q, f, rp.f)
        st_text = rp.value
        append(&wbs, Wb{rp, "st"})
    }
    if st_text != "" {
        append(&texts, st_text)
    }
    for a, i in args {
        if a.is_borrow {
            rp := resolve_place(q, a.place)
            f = fseq(q, f, rp.f)
            append(&texts, rp.value)
            append(&wbs, Wb{rp, out_field(callee, i)})
            continue
        }
        if i < callee.param_count && callee.locals[i].type.kind == .Slice && callee.locals[i].mutates {
            if rp, ok := view_of(q, a.value); ok {
                f = fseq(q, f, rp.f)
                append(&texts, rp.value)
                append(&wbs, Wb{rp, out_field(callee, i)})
                continue
            }
        }
        r := expr(q, a.value)
        append(&texts, r.v)
        f = fseq(q, f, r.f)
    }
    name := q.qproc[callee.name]
    if q.in_chain && callee.is_recursive && q.p.is_recursive && callee.scc_id == q.p.scc_id {
        // a call inside the strongly connected component: one level deeper, with the caller's measure
        name = chain_name(q, callee, q.depth + 1)
        append(&texts, q.cur_m)
    }
    text := name
    if len(texts) > 0 {
        text = fmt.aprintf("%s(%s)", name, strings.join(texts[:], ", "))
    }
    call := bind(q, text)
    f = fseq(q, f, fmt.aprintf("%s.fault", call))
    guard := ""
    if len(wbs) > 0 {
        guard = bind_fault(q, f)
    }
    for wb in wbs {
        write_place(q, wb.rp, fmt.aprintf("%s.%s", call, wb.out), guard, span)
    }
    return {call, f}
}

// ---- statements

@(private = "file")
stmts :: proc(q: ^Q, body: []^Stmt, fin: string) -> string {
    cur := fin
    for s in body {
        cur = stmt(q, s, cur)
    }
    return cur
}

@(private = "file")
stmt :: proc(q: ^Q, s: ^Stmt, fin: string) -> string {
    guard := q.may_done
    outer_exits := q.exits
    outer_may := q.may_done
    out := ""
    if guard {
        out = fresh(q, "f")
        w(q, "val %s = if (%s) %s else {{", out, stopped(q, fin), fin)
        q.indent += 1
    }
    q.may_done = false
    q.exits = false
    q.frame = fin
    inner := stmt_body(q, s, fin)
    inner_exits := q.exits
    if guard {
        w(q, "%s", inner)
        q.indent -= 1
        w(q, "}}")
    } else {
        out = inner
    }
    q.may_done = outer_may || inner_exits
    q.exits = outer_exits || inner_exits
    return out
}

// `target = r` on the current frame
@(private = "file")
assign_to :: proc(q: ^Q, target: Place, rp: Rplace, r: Ev, span: Source_Span) -> string {
    if !q.adv {
        out := fresh(q, "f")
        fin := q.frame
        base, root := "", ""
        if target.root == .State {
            base = fmt.aprintf("%s.st", fin)
            root = "st"
        } else {
            root = fmt.aprintf("l%d_%s", target.local, q.p.locals[target.local].name)
            base = fmt.aprintf("%s.%s", fin, root)
        }
        upd := update_path(base, place_field_names(target), r.v)
        if r.f != "" {
            q.exits = true
            w(q, "val %s = %s", out, fault_ite(q, r.f, fin, fmt.aprintf("{{ ...%s, %s: %s }}", fin, root, upd)))
        } else {
            w(q, "val %s = {{ ...%s, %s: %s }}", out, fin, root, upd)
        }
        return out
    }
    f := fseq(q, rp.f, r.f)
    if rp.field == "" {
        q_diag(q, .E_INTERNAL, span, "assignment to a read-only parameter reached the Quint emitter")
        return q.frame
    }
    cur := q.frame
    out := fresh(q, "f")
    upd := lens_set(q, fmt.aprintf("%s.%s", cur, rp.field), rp.steps[:], r.v, span)
    nf := fmt.aprintf("{{ ...%s, %s: %s }}", cur, rp.field, upd)
    if f != "" {
        q.exits = true
        w(q, "val %s = %s", out, fault_ite(q, f, cur, nf))
    } else {
        w(q, "val %s = %s", out, nf)
    }
    return out
}

@(private = "file")
stmt_body :: proc(q: ^Q, s: ^Stmt, fin: string) -> string {
    switch n in s.node {
    case Local_Decl:
        r := expr(q, n.init)
        cur := q.frame
        out := fresh(q, "f")
        field := fmt.aprintf("l%d_%s", n.local, q.p.locals[n.local].name)
        if r.f != "" {
            q.exits = true
            w(q, "val %s = %s", out, fault_ite(q, r.f, cur, fmt.aprintf("{{ ...%s, %s: %s }}", cur, field, r.v)))
        } else {
            w(q, "val %s = {{ ...%s, %s: %s }}", out, cur, field, r.v)
        }
        return out
    case Assign:
        // Evaluate the address before the value, including side effects of index expressions.
        rp: Rplace
        if q.adv {
            rp = resolve_place(q, n.target)
        }
        r := expr(q, n.value)
        return assign_to(q, n.target, rp, r, s.span)
    case Borrow_Writeback:
        rp := resolve_place(q, n.target)
        return assign_to(q, n.target, rp, Ev{local_ref(q, n.local), ""}, s.span)
    case If_Stmt:
        c := expr(q, n.cond)
        cur := q.frame
        out := fresh(q, "f")
        head := ""
        if c.f != "" {
            q.exits = true
            cf := c.f
            if q.adv {
                cf = bind_fault(q, c.f)
            }
            head = fmt.aprintf("if (%s) %s else ", fany(q, cf), fault_frame_of(q, cur, cf))
        }
        w(q, "val %s = %sif (%s) {{", out, head, c.v)
        q.indent += 1
        before := q.exits
        q.exits = false
        q.may_done = false
        t := stmts(q, n.then_body, cur)
        w(q, "%s", t)
        q.indent -= 1
        then_exits := q.exits
        w(q, "}} else {{")
        q.indent += 1
        q.exits = false
        q.may_done = false
        e := stmts(q, n.else_body, cur)
        w(q, "%s", e)
        q.indent -= 1
        w(q, "}}")
        q.exits = before || then_exits || q.exits
        return out
    case Switch_Stmt:
        sub := expr(q, n.subject)
        cur := q.frame
        sv := atom(q, sub.v)
        if n.subject.type.kind == .Enum {
            sv = bind(q, fmt.aprintf("%s(%s)", enum_value_fn(q, n.subject.type.name), sv))
        }
        out := fresh(q, "f")
        head := ""
        if sub.f != "" {
            q.exits = true
            sf := sub.f
            if q.adv {
                sf = bind_fault(q, sub.f)
            }
            head = fmt.aprintf("if (%s) %s else ", fany(q, sf), fault_frame_of(q, cur, sf))
        }
        // cases never overlap; the default case, when present, is the final else
        cond_of :: proc(sc: Switch_Case, sv: string) -> string {
            sb: strings.Builder
            for v, i in sc.values {
                if i > 0 {
                    strings.write_string(&sb, " or ")
                }
                fmt.sbprintf(&sb, "%s == %s", sv, literal(v))
            }
            return strings.to_string(sb)
        }
        any_exits := q.exits
        lead := fmt.aprintf("val %s = %s", out, head)
        first := true
        default_idx := -1
        for sc, i in n.cases {
            if sc.is_default {
                default_idx = i
                continue
            }
            if len(sc.values) == 0 {
                continue
            }
            if first {
                w(q, "%sif (%s) {{", lead, cond_of(sc, sv))
            } else {
                w(q, "}} else if (%s) {{", cond_of(sc, sv))
            }
            first = false
            q.indent += 1
            q.exits = false
            q.may_done = false
            fb := stmts(q, sc.body, cur)
            w(q, "%s", fb)
            any_exits = any_exits || q.exits
            q.indent -= 1
        }
        if first {
            w(q, "%s{{", lead)
        } else {
            w(q, "}} else {{")
        }
        q.indent += 1
        q.exits = false
        q.may_done = false
        fb := cur
        if default_idx >= 0 {
            fb = stmts(q, n.cases[default_idx].body, cur)
        }
        w(q, "%s", fb)
        any_exits = any_exits || q.exits
        q.indent -= 1
        w(q, "}}")
        q.exits = any_exits
        return out
    case Return_Stmt:
        out := fresh(q, "f")
        q.exits = true
        if n.value == nil {
            w(q, "val %s = {{ ...%s, done: true }}", out, q.frame)
            return out
        }
        r := expr(q, n.value)
        cur := q.frame
        if r.f != "" {
            w(q, "val %s = %s", out, fault_ite(q, r.f, cur, fmt.aprintf("{{ ...%s, ret: %s, done: true }}", cur, r.v)))
        } else {
            w(q, "val %s = {{ ...%s, ret: %s, done: true }}", out, cur, r.v)
        }
        return out
    case Update_Call:
        callee := find_proc(q.m, n.callee)
        cargs := make([dynamic]Call_Arg)
        for a in n.args {
            append(&cargs, Call_Arg{value = a})
        }
        co := emit_call(q, callee, cargs[:], fmt.aprintf("%s.st", q.frame), nil, s.span)
        q.exits = true
        cur := q.frame
        out := fresh(q, "f")
        dest := ""
        if n.dest >= 0 && callee.has_result {
            dest = fmt.aprintf(", l%d_%s: %s.ret", n.dest, q.p.locals[n.dest].name, co.call)
        }
        w(q, "val %s = %s", out, fault_ite(q, co.f, cur, fmt.aprintf("{{ ...%s, st: %s.st%s }}", cur, co.call, dest)))
        return out
    case Borrow_Call:
        callee := find_proc(q.m, n.callee)
        cargs := make([dynamic]Call_Arg)
        for a in n.args {
            append(&cargs, Call_Arg{is_borrow = a.is_borrow, value = a.value, place = a.place})
        }
        st_place: ^Place
        st_copy := n.state
        if n.has_state {
            st_place = &st_copy
        }
        co := emit_call(q, callee, cargs[:], "", st_place, s.span)
        q.exits = true
        cur := q.frame
        out := fresh(q, "f")
        rest := cur
        if n.dest >= 0 && callee.has_result {
            rest = fmt.aprintf("{{ ...%s, l%d_%s: %s.ret }}", cur, n.dest, q.p.locals[n.dest].name, co.call)
        }
        w(q, "val %s = %s", out, fault_ite(q, co.f, cur, rest))
        return out
    case Call_Stmt:
        callee := find_proc(q.m, n.callee)
        cargs := make([dynamic]Call_Arg)
        for a in n.args {
            append(&cargs, Call_Arg{value = a})
        }
        co := emit_call(q, callee, cargs[:], "", nil, s.span)
        q.exits = true
        cur := q.frame
        out := fresh(q, "f")
        w(q, "val %s = %s", out, fault_ite(q, co.f, cur, cur))
        return out
    case Break_Stmt:
        q.exits = true
        out := fresh(q, "f")
        w(q, "val %s = {{ ...%s, flow: 1 }}", out, q.frame)
        return out
    case Continue_Stmt:
        q.exits = true
        out := fresh(q, "f")
        w(q, "val %s = {{ ...%s, flow: 2 }}", out, q.frame)
        return out
    case For_Loop_Stmt:
        return emit_loop(q, n, s.span)
    case Block:
        return stmts(q, n.body, q.frame)
    }
    return fin
}

// A loop is a fold of exactly K = bound steps over the whole frame (the explicit loop state). One step
// follows eval.odin: loop finished / stopped -> unchanged; condition; measure >= 0; invariants; body;
// post; measure decrease. `flow` is 1 once the loop is finished or left by break, 2 after continue.
// After the K steps a still-true condition is Bound_Exceeded.
@(private = "file")
emit_loop :: proc(q: ^Q, n: For_Loop_Stmt, span: Source_Span) -> string {
    fin := q.frame
    idx := q.loop_no
    q.loop_no += 1
    limit := n.bound.limit
    note := fmt.aprintf("%s:loop_%d=%d", q.p.name, idx, limit)
    if !(note in q.noted) {
        q.noted[note] = true
        append(&q.bound_notes, note)
    }
    out := fresh(q, "f")
    acc := fresh(q, "f")
    w(q, "val %s = range(0, %d).foldl(%s, (%s, _) => {{", out, limit, fin, acc)
    q.indent += 1
    saved_exits, saved_may := q.exits, q.may_done

    // condition
    q.frame = acc
    c := expr(q, n.cond)
    a1 := fresh(q, "f")
    branch := fmt.aprintf("if (not(%s)) {{ ...%s, flow: 1 }} else %s", c.v, acc, acc)
    if c.f != "" {
        branch = fault_ite(q, c.f, acc, branch)
    }
    w(q, "val %s = if (%s.done or %s.flow == 1) %s else %s", a1, acc, acc, acc, branch)

    // measure and invariants of the iteration
    q.frame = a1
    m_cur := ""
    a2 := a1
    if n.decreases != nil || len(n.invariants) > 0 {
        chain := a1
        invs := make([dynamic]Ev)
        // Odin evaluates arguments even when the invariant procedure does nothing.
        q.native = true
        for inv in n.invariants {
            append(&invs, expr(q, inv))
        }
        q.native = false
        for k := len(invs) - 1; k >= 0; k -= 1 {
            iv := invs[k]
            fault := iv.f
            if q.check_inv {
                fault = fseq(q, fault, fcond(q, fmt.aprintf("not(%s)", iv.v), .Invariant_Violation))
            }
            if fault != "" {
                chain = fault_ite(q, fault, a1, chain)
            }
        }
        if n.decreases != nil {
            q.exact = true
            mv := expr(q, n.decreases)
            q.exact = false
            m_cur = atom(q, mv.v)
            chain = fault_ite(q, fseq(q, mv.f, fcond(q, fmt.aprintf("%s < 0", m_cur), .Measure_Negative)), a1, chain)
        }
        a2 = fresh(q, "f")
        w(q, "val %s = if (%s) %s else %s", a2, stopped(q, a1), a1, chain)
    }

    // body, then post
    q.exits = false
    q.may_done = true
    b := stmts(q, n.body, a2)
    p0 := fresh(q, "f")
    w(q, "val %s = if (%s.done or %s.flow == 1) %s else {{ ...%s, flow: 0 }}", p0, b, b, b, b)
    q.may_done = true
    p := stmts(q, n.post, p0)
    res := p
    if n.decreases != nil {
        q.frame = p
        q.exact = true
        mn := expr(q, n.decreases)
        q.exact = false
        nm := atom(q, mn.v)
        // A fault here is observable only if the next iteration actually runs.
        not_decreasing := fmt.aprintf("not(%s < %s)", nm, m_cur)
        if mn.f != "" {
            not_decreasing = fmt.aprintf("(not(%s) and %s)", fany(q, mn.f), not_decreasing)
        }
        chk := fault_ite(q, fcond(q, not_decreasing, .Measure_Not_Decreasing), p, p)
        res = fresh(q, "f")
        w(q, "val %s = if (%s.done or %s.flow == 1) %s else %s", res, p, p, p, chk)
    }
    w(q, "%s", res)
    q.indent -= 1
    w(q, "}})")

    // the condition still holds after K iterations: the bound is exceeded
    q.frame = out
    c2 := expr(q, n.cond)
    over := fmt.aprintf("if (%s) {{ ...%s, done: true, fault: \"Bound_Exceeded\" }} else %s", c2.v, out, out)
    if c2.f != "" {
        over = fault_ite(q, c2.f, out, over)
    }
    done := fresh(q, "f")
    w(q, "val %s = if (%s.done) %s else if (%s.flow == 1) {{ ...%s, flow: 0 }} else %s", done, out, out, out, out, over)
    q.exits = true
    q.may_done = saved_may
    _ = saved_exits
    return done
}

// ---------------------------------------------------------------- procedures

@(private = "file")
Scan :: struct {
    q:       ^Q,
    p:       ^Proc_Decl,
    out:     ^map[int]bool,
    has_loop: bool,
}

// the parameter at the root of an array / slice valued expression, or -1
@(private = "file")
root_param :: proc(p: ^Proc_Decl, e: ^Expr) -> int {
    if e == nil {
        return -1
    }
    #partial switch n in e.node {
    case Local_Ref:
        return n.id if n.id < p.param_count else -1
    case Field_Read:
        return root_param(p, n.base)
    case Index_Read:
        return root_param(p, n.base)
    case Slice_Expr:
        return root_param(p, n.base)
    }
    return -1
}

@(private = "file")
mark_place :: proc(sc: ^Scan, pl: Place) {
    if pl.root == .Local && pl.local < sc.p.param_count {
        sc.out[pl.local] = true
    }
}

@(private = "file")
scan_expr_cb :: proc(e: ^Expr, data: rawptr) {
    sc := cast(^Scan)data
    if c, ok := e.node.(Call); ok {
        callee := find_proc(sc.q.m, c.callee)
        for a, i in c.args {
            if callee != nil && i < callee.param_count && callee.locals[i].type.kind == .Slice && callee.locals[i].mutates {
                if id := root_param(sc.p, a); id >= 0 {
                    sc.out[id] = true
                }
            }
        }
    }
}

@(private = "file")
scan_stmt_cb :: proc(s: ^Stmt, data: rawptr) {
    sc := cast(^Scan)data
    #partial switch n in s.node {
    case Assign:
        mark_place(sc, n.target)
    case Borrow_Writeback:
        mark_place(sc, n.target)
    case For_Loop_Stmt:
        sc.has_loop = true
    case Borrow_Call:
        if n.has_state {
            mark_place(sc, n.state)
        }
        callee := find_proc(sc.q.m, n.callee)
        for a, i in n.args {
            if a.is_borrow {
                mark_place(sc, a.place)
            } else if callee != nil && i < callee.param_count && callee.locals[i].type.kind == .Slice && callee.locals[i].mutates {
                if id := root_param(sc.p, a.value); id >= 0 {
                    sc.out[id] = true
                }
            }
        }
    case Call_Stmt:
        callee := find_proc(sc.q.m, n.callee)
        for a, i in n.args {
            if callee != nil && i < callee.param_count && callee.locals[i].type.kind == .Slice && callee.locals[i].mutates {
                if id := root_param(sc.p, a); id >= 0 {
                    sc.out[id] = true
                }
            }
        }
    case Update_Call:
        callee := find_proc(sc.q.m, n.callee)
        for a, i in n.args {
            if callee != nil && i < callee.param_count && callee.locals[i].type.kind == .Slice && callee.locals[i].mutates {
                if id := root_param(sc.p, a); id >= 0 {
                    sc.out[id] = true
                }
            }
        }
    }
}

// Parameters that live in the frame: pointer and mutable slice parameters and every parameter a place of
// the body is rooted at. Also whether the body has a loop (frames then carry `flow`).
@(private = "file")
scan_proc :: proc(q: ^Q, p: ^Proc_Decl) -> (params: map[int]bool, has_loop: bool) {
    params = make(map[int]bool)
    for i in 0 ..< p.param_count {
        if i < len(p.param_modes) && (p.param_modes[i] == .Mut_Ptr || p.param_modes[i] == .Mut_Slice) {
            params[i] = true
        }
        if p.locals[i].mutates {
            params[i] = true
        }
    }
    sc := Scan{q = q, p = p, out = &params}
    walk_stmts(p.body, &sc, scan_expr_cb)
    visit_stmts(p.body, &sc, scan_stmt_cb)
    return params, sc.has_loop
}

// Emit one definition of procedure p. depth < 0: an ordinary procedure; depth >= 0: the definition of a
// recursive procedure at that call depth inside its strongly connected component (see emit_rec_unit);
// wrapper: the entry `p(args)` of a recursive procedure, `p__d0(args)`.
@(private = "file")
emit_proc :: proc(q: ^Q, p: ^Proc_Decl, depth: int, wrapper := false) {
    q.p = p
    q.tmp = 0
    q.pnames = make(map[int]string)
    q.may_done = false
    q.exits = false
    q.in_chain = depth >= 0 && !wrapper
    q.depth = depth
    q.loop_no = 0
    q.cur_m = ""
    q.exact = false
    has_loop := false
    q.frame_params, has_loop = scan_proc(q, p)
    q.uses_flow = q.adv && has_loop
    b: strings.Builder
    old := q.b
    q.b = b
    q.indent = 2

    params := make([dynamic]string)
    taken := make(map[string]bool)
    if p.kind == .State_Update {
        append(&params, fmt.aprintf("state_in: %s", q.qtype[p.state_type]))
    }
    for i in 0 ..< p.param_count {
        loc := p.locals[i]
        name := qval(loc.name)
        if name in q.taken || name in taken || name == "state_in" || is_builtin_op(name) {
            // a fresh name: neither a module level identifier nor another parameter
            name = strings.concatenate({"p_", loc.name})
            for (name in q.taken) || (name in taken) || name == "state_in" || is_reserved(name) || is_builtin_op(name) {
                name = strings.concatenate({"p_", name})
            }
        }
        taken[name] = true
        q.pnames[i] = name
        append(&params, fmt.aprintf("%s: %s", name, qtype_of(q, loc.type)))
    }
    m_caller := ""
    if depth >= 1 && !wrapper {
        m_caller = "m_caller"
        for (m_caller in q.taken) || (m_caller in taken) || m_caller == "state_in" {
            m_caller = strings.concatenate({"p_", m_caller})
        }
        append(&params, fmt.aprintf("%s: int", m_caller))
    }

    fault_zero := "\"\"" if q.adv else "false"
    last := ""
    if wrapper {
        names := make([dynamic]string)
        if p.kind == .State_Update {
            append(&names, "state_in")
        }
        for i in 0 ..< p.param_count {
            append(&names, q.pnames[i])
        }
        target := chain_name(q, p, 0)
        if len(names) > 0 {
            target = fmt.aprintf("%s(%s)", target, strings.join(names[:], ", "))
        }
        w(q, "%s", target)
    } else {
        // frame
        fields := make([dynamic]string)
        if p.kind == .State_Update {
            append(&fields, "st: state_in")
        }
        append(&fields, "done: false", fmt.aprintf("fault: %s", fault_zero))
        if p.has_result {
            append(&fields, fmt.aprintf("ret: %s", zero_expr(q, p.result, p.span)))
        }
        if q.uses_flow {
            append(&fields, "flow: 0")
        }
        for i in 0 ..< p.param_count {
            if i in q.frame_params {
                append(&fields, fmt.aprintf("l%d_%s: %s", i, p.locals[i].name, q.pnames[i]))
            }
        }
        for loc in p.locals[p.param_count:] {
            append(&fields, fmt.aprintf("l%d_%s: %s", loc.id, loc.name, zero_expr(q, loc.type, p.span)))
        }
        w(q, "val f0 = {{ %s }}", strings.join(fields[:], ", "))
        start := "f0"
        run_body := true
        if p.decreases != nil {
            // entry checks of a procedure with a measure (eval.odin exec_proc), in exact integers:
            //   measure < 0 -> Measure_Negative; inside the component not smaller than the caller's ->
            //   Measure_Not_Decreasing; deeper than spec.bound(D) -> Bound_Exceeded
            q.frame = "f0"
            q.exact = true
            mv := expr(q, p.decreases)
            q.exact = false
            m := atom(q, mv.v)
            q.cur_m = m
            chain := "f0"
            if depth >= 1 {
                if p.rec_bound.kind != .None && u64(depth - 1) >= p.rec_bound.limit {
                    chain = fault_frame_of(q, "f0", "\"Bound_Exceeded\"")
                    run_body = false
                }
                chain = fault_ite(q, fcond(q, fmt.aprintf("not(%s < %s)", m, m_caller), .Measure_Not_Decreasing), "f0", chain)
            }
            chain = fault_ite(q, fseq(q, mv.f, fcond(q, fmt.aprintf("%s < 0", m), .Measure_Negative)), "f0", chain)
            w(q, "val f1 = %s", chain)
            start = "f1"
            q.may_done = true
        }
        last = start
        if run_body {
            last = stmts(q, p.body, start)
        }
        res := make([dynamic]string)
        if p.kind == .State_Update {
            // a faulted update commits nothing (ir/eval.odin call_proc): roll back to the input state
            append(&res, fmt.aprintf("st: if (%s) state_in else %s.st", fany(q, fmt.aprintf("%s.fault", last)), last))
        }
        if p.has_result {
            append(&res, fmt.aprintf("ret: %s.ret", last))
        }
        for i in 0 ..< len(p.param_modes) {
            if p.param_modes[i] == .Mut_Ptr || p.param_modes[i] == .Mut_Slice {
                append(&res, fmt.aprintf("o%d_%s: %s.l%d_%s", i, p.locals[i].name, last, i, p.locals[i].name))
            }
        }
        append(&res, fmt.aprintf("fault: %s.fault", last))
        w(q, "{{ %s }}", strings.join(res[:], ", "))
    }
    body := strings.to_string(q.b)
    q.b = old
    q.indent = 1

    rtype := make([dynamic]string)
    if p.kind == .State_Update {
        append(&rtype, fmt.aprintf("st: %s", q.qtype[p.state_type]))
    }
    if p.has_result {
        append(&rtype, fmt.aprintf("ret: %s", qtype_of(q, p.result)))
    }
    for i in 0 ..< len(p.param_modes) {
        if p.param_modes[i] == .Mut_Ptr || p.param_modes[i] == .Mut_Slice {
            append(&rtype, fmt.aprintf("o%d_%s: %s", i, p.locals[i].name, qtype_of(q, p.locals[i].type)))
        }
    }
    append(&rtype, fmt.aprintf("fault: %s", "str" if q.adv else "bool"))
    name := q.qproc[p.name]
    if depth >= 0 && !wrapper {
        name = chain_name(q, p, depth)
    }
    if depth >= 0 && !wrapper {
        w(q, "// %s at call depth %d of its component", p.name, depth)
    } else {
        w(q, "// %s:%d:%d", p.span.file, p.span.start_line, p.span.start_col)
    }
    if p.mode == .Checked {
        w(q, "// overflow mode: checked (arithmetic that leaves the type range sets fault)")
    }
    if len(params) == 0 {
        // Quint reads `def f(): T` as a value, so a parameterless procedure is one
        w(q, "pure val %s: {{ %s }} = {{", name, strings.join(rtype[:], ", "))
    } else {
        w(q, "pure def %s(%s): {{ %s }} = {{", name, strings.join(params[:], ", "), strings.join(rtype[:], ", "))
    }
    strings.write_string(&q.b, body)
    w(q, "}}")
    w(q, "")
}

// A strongly connected component of recursive procedures: depth-indexed definitions p__d0 .. p__dD (D+1 =
// the deepest level, which only checks the measure and then reports Bound_Exceeded), each calling the next
// level, so no definition is recursive (Quint has no recursion). p__dk is entered by a call from level k-1
// with the caller's measure. Levels are emitted deepest first because a definition must precede its use.
@(private = "file")
emit_rec_unit :: proc(q: ^Q, members: []^Proc_Decl) {
    dmax := u64(0)
    for p in members {
        dmax = max(dmax, p.rec_bound.limit)
        note := fmt.aprintf("%s:rec=%d", p.name, p.rec_bound.limit)
        append(&q.bound_notes, note)
    }
    top := int(dmax) + 1
    for k := top; k >= 0; k -= 1 {
        for p in members {
            emit_proc(q, p, k)
        }
    }
    for p in members {
        emit_proc(q, p, 0, true)
    }
}

@(private = "file")
unit_key :: proc(p: ^Proc_Decl) -> string {
    if p.is_recursive {
        return fmt.tprintf("scc:%d", p.scc_id)
    }
    return p.name
}

// Units of procedures callee-first: a recursive component is one unit (the call graph between units is
// acyclic).
@(private = "file")
order_units :: proc(m: ^Module) -> [][]^Proc_Decl {
    units := make(map[string][dynamic]^Proc_Decl)
    for &p in m.procs {
        if !p.valid {
            continue
        }
        k := unit_key(&p)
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
                if c := find_proc(m, cs.callee); c != nil && unit_key(c) != key {
                    visit(m, unit_key(c), units, seen, out)
                }
            }
        }
        append(out, members[:])
    }
    for &p in m.procs {
        if !p.valid {
            continue
        }
        visit(m, unit_key(&p), &units, &seen, &out)
    }
    return out[:]
}

@(private = "file")
claim :: proc(q: ^Q, name, what: string, span: Source_Span) {
    if prev, dup := q.taken[name]; dup {
        q_diag(q, .E_DUPLICATE_DECL, span, "the Quint name %s is produced by both %s and %s", name, prev, what)
        return
    }
    q.taken[name] = what
}

// ---------------------------------------------------------------- module

quint_header_prefix :: "// raven-ir extract-quint"

// Extract the module as Quint. On failure the diagnostics say why and the text is empty.
// A refused allocation publishes nothing.
extract_quint :: proc(m: ^Module, opts: Quint_Options, allocator := context.allocator) -> (text: string, diags: []Diagnostic, ok: bool) {
    x: Extraction_Gate
    out, temp := extraction_begin(&x, allocator)
    context.allocator, context.temp_allocator = out, temp
    text, diags, ok = quint_extraction(m, opts)
    if x.refused {
        delete(text, allocator)
        return "", refused_diags[:], false
    }
    return
}

@(private = "file")
quint_extraction :: proc(m: ^Module, opts: Quint_Options) -> (text: string, diags: []Diagnostic, ok: bool) {
    if !module_ok(m) {
        return "", m.diags[:], false
    }
    if gate := backend_gate(m, "Quint"); len(gate) > 0 {
        return "", gate, false
    }
    q, q_err := new(Q)
    if q_err != nil {
        return "", refused_diags[:], false
    }
    q.m = m
    q.adv = module_is_advanced(m)
    q.check_inv = opts.check_invariants
    q.noted = make(map[string]bool)
    q.used = make(map[string]bool)
    q.used_enum = make(map[string]bool)
    q.taken = make(map[string]string)
    q.qproc = make(map[string]string)
    q.qconst = make(map[string]string)
    q.qtype = make(map[string]string)

    module_name := opts.module_name if opts.module_name != "" else m.package_name
    if problem := quint_module_name_problem(module_name); problem != "" {
        q_diag(q, .E_UNSUPPORTED_SYNTAX, Source_Span{}, "%s", problem)
    }
    // Only ASCII identifiers are copied into Quint (its grammar has no Unicode letters).
    check_ascii :: proc(q: ^Q, name: string, span: Source_Span, what: string) {
        if !ascii_ident(name) {
            q_diag(q, .E_UNSUPPORTED_SYNTAX, span, "%s '%s' contains non-ASCII characters; Quint identifiers are ASCII only, rename it", what, name)
        }
    }
    for &e in m.enums {
        check_ascii(q, e.name, e.span, "enum")
        for mem in e.members {
            check_ascii(q, mem.name, mem.span, "enum member")
        }
    }
    for &s in m.structs {
        check_ascii(q, s.name, s.span, "struct")
        for f in s.fields {
            check_ascii(q, f.name, f.span, "field")
        }
    }
    for &c in m.consts {
        check_ascii(q, c.name, c.span, "constant")
    }
    for &p in m.procs {
        check_ascii(q, p.name, p.span, "procedure")
        for loc in p.locals {
            check_ascii(q, loc.name, p.span, "parameter or local variable")
        }
    }
    for h in HELPERS {
        q.taken[h] = "a Raven helper"
    }
    types_seen := make(map[string]string)
    for &e in m.enums {
        n := qtype_name(e.name)
        q.qtype[e.name] = n
        if prev, dup := types_seen[n]; dup {
            q_diag(q, .E_DUPLICATE_DECL, e.span, "Quint type %s is produced by both %s and %s", n, prev, e.name)
        } else {
            claim(q, n, fmt.aprintf("type %s", e.name), e.span)
        }
        types_seen[n] = e.name
    }
    for &s in m.structs {
        n := qtype_name(s.name)
        q.qtype[s.name] = n
        if prev, dup := types_seen[n]; dup {
            q_diag(q, .E_DUPLICATE_DECL, s.span, "Quint type %s is produced by both %s and %s", n, prev, s.name)
        } else {
            claim(q, n, fmt.aprintf("type %s", s.name), s.span)
        }
        types_seen[n] = s.name
        if len(s.fields) == 0 {
            q_diag(q, .E_UNSUPPORTED_TYPE, s.span, "struct %s has no fields; Quint has no empty record type", s.name)
        }
        fseen := make(map[string]bool)
        for f in s.fields {
            qf := qval(f.name)
            if qf in fseen {
                q_diag(q, .E_DUPLICATE_DECL, f.span, "field %s of %s collides with another field after renaming", f.name, s.name)
            }
            fseen[qf] = true
        }
    }
    for &e in m.enums {
        for mem in e.members {
            claim(q, ctor_name(q, e.name, mem.name), fmt.aprintf("enum member %s.%s", e.name, mem.name), mem.span)
        }
        claim(q, fmt.aprintf("enum_value_%s", q.qtype[e.name]), fmt.aprintf("the value function of %s", e.name), e.span)
    }
    for &c in m.consts {
        n := qval(c.name)
        if is_builtin_op(n) {
            q_diag(q, .E_UNSUPPORTED_SYNTAX, c.span, "constant '%s' is a Quint builtin operator and cannot be redefined (QNT101); rename it in Odin", c.name)
        }
        q.qconst[c.name] = n
        claim(q, n, fmt.aprintf("constant %s", c.name), c.span)
    }
    for &p in m.procs {
        n := qval(p.name)
        if is_builtin_op(n) {
            q_diag(q, .E_UNSUPPORTED_SYNTAX, p.span, "procedure '%s' is a Quint builtin operator and cannot be redefined (QNT101); rename it in Odin", p.name)
        }
        q.qproc[p.name] = n
        claim(q, n, fmt.aprintf("procedure %s", p.name), p.span)
    }
    // depth-indexed definitions of recursive components
    scc_depth := make(map[int]u64)
    for &p in m.procs {
        if p.is_recursive {
            scc_depth[p.scc_id] = max(scc_depth[p.scc_id], p.rec_bound.limit)
        }
    }
    for &p in m.procs {
        if p.is_recursive {
            for k in 0 ..= int(scc_depth[p.scc_id]) + 1 {
                claim(q, chain_name(q, &p, k), fmt.aprintf("depth %d of procedure %s", k, p.name), p.span)
            }
        }
    }
    if len(q.diags) > 0 {
        return "", q.diags[:], false
    }

    // ---- body (types, constants, procedures) then the helpers it needs
    types: strings.Builder
    q.b = types
    q.indent = 1
    for &e in m.enums {
        ctors := make([dynamic]string)
        for mem in e.members {
            append(&ctors, ctor_name(q, e.name, mem.name))
        }
        w(q, "// %s:%d:%d", e.span.file, e.span.start_line, e.span.start_col)
        // one member without a leading bar is read as a type alias (QNT404)
        bar := "| " if len(ctors) == 1 else ""
        w(q, "type %s = %s%s", q.qtype[e.name], bar, strings.join(ctors[:], " | "))
    }
    for &s in m.structs {
        fields := make([dynamic]string)
        for f in s.fields {
            append(&fields, fmt.aprintf("%s: %s", qval(f.name), qtype_of(q, f.type)))
        }
        w(q, "// %s:%d:%d", s.span.file, s.span.start_line, s.span.start_col)
        w(q, "type %s = {{ %s }}", q.qtype[s.name], strings.join(fields[:], ", "))
    }
    for &c in m.consts {
        #partial switch c.type.kind {
        case .Bool:
            w(q, "pure val %s = %s", q.qconst[c.name], "true" if c.value != 0 else "false")
        case .Enum:
        case:
            w(q, "pure val %s = %s", q.qconst[c.name], literal(c.value))
        }
    }
    w(q, "")
    type_text := strings.to_string(q.b)

    procs: strings.Builder
    q.b = procs
    for unit in order_units(m) {
        if len(unit) == 0 {
            continue
        }
        if unit[0].is_recursive {
            emit_rec_unit(q, unit)
        } else {
            emit_proc(q, unit[0], -1)
        }
    }
    proc_text := strings.to_string(q.b)
    if len(q.diags) > 0 {
        return "", q.diags[:], false
    }

    helpers: strings.Builder
    q.b = helpers
    q.indent = 1
    emit_helpers(q)
    helper_text := strings.to_string(q.b)

    body: strings.Builder
    fmt.sbprintf(&body, "module %s {{\n", module_name)
    strings.write_string(&body, helper_text)
    strings.write_string(&body, type_text)
    strings.write_string(&body, proc_text)
    strings.write_string(&body, "}\n")
    body_text := strings.to_string(body)

    hdr: strings.Builder
    fmt.sbprintf(&hdr, "%s (%s)\n", quint_header_prefix, QUINT_FORMAT)
    strings.write_string(&hdr, "// GENERATED from Odin source. Do not edit; regenerate with `raven-ir extract-quint`.\n")
    fmt.sbprintf(&hdr, "// source: %s\n", opts.source_label)
    for f in m.files {
        fmt.sbprintf(&hdr, "// source-file: %s sha256=%s\n", f.name, f.sha256)
    }
    fmt.sbprintf(&hdr, "// overflow-default: %s\n", "checked" if m.default_mode == .Checked else "wrap")
    if len(opts.cli_bounds) > 0 {
        parts := make([dynamic]string)
        for b in opts.cli_bounds {
            append(&parts, fmt.aprintf("%s=%d", b.proc_name, b.limit))
        }
        fmt.sbprintf(&hdr, "// cli-bounds: %s\n", strings.join(parts[:], " "))
    }
    if len(q.bound_notes) > 0 {
        fmt.sbprintf(&hdr, "// explicit-bounds: %s\n", strings.join(q.bound_notes[:], " "))
    }
    if q.adv {
        fmt.sbprintf(&hdr, "// faults: str (Fault_Kind name, \"\" = none); invariants: %s\n", "checked" if q.check_inv else "not checked")
    }
    fmt.sbprintf(&hdr, "// body-sha256: %s\n", sha256_hex(body_text))
    return strings.concatenate({strings.to_string(hdr), body_text}), nil, true
}

@(private = "file")
emit_helpers :: proc(q: ^Q) {
    any_used := false
    for k in Int_Kind {
        if q.used_wrap[k] || q.used_in[k] {
            any_used = true
        }
    }
    w(q, "// ---- fixed-width integer primitives (Quint `int` is unbounded) ----")
    if q.used["wrap_modulo"] {
        w(q, "pure def wrap_modulo(x: int, modulus: int): int = if (x %% modulus < 0) x %% modulus + modulus else x %% modulus")
    }
    for k in Int_Kind {
        name := int_name(k)
        modulus := i128(1) << u32(int_bits(k))
        if q.used_in[k] {
            w(q, "pure def in_%s(x: int): bool = x >= %s and x <= %s", name, literal(int_min(k)), literal(int_max(k)))
        }
        if q.used_wrap[k] {
            if int_signed(k) {
                half := modulus / 2
                w(q, "pure def wrap_%s(x: int): int = if (wrap_modulo(x, %d) >= %d) wrap_modulo(x, %d) - %d else wrap_modulo(x, %d)",
                    name, modulus, half, modulus, modulus, modulus)
            } else {
                w(q, "pure def wrap_%s(x: int): int = wrap_modulo(x, %d)", name, modulus)
            }
        }
    }
    _ = any_used
    if q.used["div_trunc"] {
        w(q, "pure def div_trunc(a: int, b: int): int = if (b == 0) 0 else a / b")
    }
    if q.used["rem_trunc"] {
        w(q, "pure def rem_trunc(a: int, b: int): int = if (b == 0) 0 else a %% b")
    }
    if q.used["floor_div"] {
        w(q, "pure def floor_div(a: int, b: int): int = if (a >= 0) a / b else -((-a + b - 1) / b)")
    }
    if q.used["shift_amount"] {
        w(q, "pure def shift_amount(n: int): int = if (n < 0 or n > 127) 0 else n")
    }
    if q.used["shl_raw"] {
        w(q, "pure def shl_raw(a: int, n: int): int = a * 2^shift_amount(n)")
    }
    if q.used["shr_raw"] {
        w(q, "pure def shr_raw(a: int, n: int): int = floor_div(a, 2^shift_amount(n))")
    }
    if q.used["bit_combine"] {
        w(q, "pure def bit_at(v: int, i: int): int = (v / 2^i) %% 2")
        w(q, "pure def bit_op(op: int, x: int, y: int): int = if (op == 0) x * y else if (op == 1) x + y - x * y else if (op == 2) (x + y) %% 2 else x * (1 - y)")
        w(q, "pure def bit_combine(op: int, a: int, b: int, bits: int): int = {{")
        w(q, "  val ua = wrap_modulo(a, 2^bits)")
        w(q, "  val ub = wrap_modulo(b, 2^bits)")
        w(q, "  0.to(bits - 1).fold(0, (acc, i) => acc + bit_op(op, bit_at(ua, i), bit_at(ub, i)) * 2^i)")
        w(q, "}}")
    }
    if q.used["min_int"] {
        w(q, "pure def min_int(a: int, b: int): int = if (a < b) a else b")
    }
    if q.used["max_int"] {
        w(q, "pure def max_int(a: int, b: int): int = if (a > b) a else b")
    }
    for &e in q.m.enums {
        if q.used_enum[e.name] {
            sb: strings.Builder
            for mem in e.members {
                fmt.sbprintf(&sb, " | %s => %s", ctor_name(q, e.name, mem.name), literal(mem.value))
            }
            w(q, "pure def enum_value_%s(x: %s): int = match x {{%s }}", q.qtype[e.name], q.qtype[e.name], strings.to_string(sb))
        }
    }
    w(q, "")
}

// ---------------------------------------------------------------- staleness check

Quint_Check :: enum u8 {
    Ok,
    Malformed, // not a raven-ir extraction at all
    Edited,    // the body no longer matches its recorded hash
    Stale,     // the body is intact but the source (or the extractor) changed
}

// Compare an existing extraction with a fresh one.
check_quint_text :: proc(existing, fresh_text: string) -> Quint_Check {
    return check_extraction_text(existing, fresh_text, quint_header_prefix, "//")
}

// Shared by the Quint and Lean backends: the header is the run of leading comment
// lines (`comment` is their marker), the body is the rest and must hash to the
// recorded `body-sha256`.
check_extraction_text :: proc(existing, fresh_text, header_prefix, comment: string) -> Quint_Check {
    if !strings.has_prefix(existing, header_prefix) {
        return .Malformed
    }
    // header = leading comment lines; body = the rest
    rest := existing
    body_hash := ""
    hash_key := strings.concatenate({comment, " body-sha256: "}, context.temp_allocator)
    for len(rest) > 0 && strings.has_prefix(rest, comment) {
        nl := strings.index_byte(rest, '\n')
        if nl < 0 {
            return .Malformed
        }
        line := rest[:nl]
        if strings.has_prefix(line, hash_key) {
            body_hash = line[len(hash_key):]
        }
        rest = rest[nl + 1:]
    }
    if body_hash == "" {
        return .Malformed
    }
    if sha256_hex(rest, context.temp_allocator) != body_hash {
        return .Edited
    }
    if existing != fresh_text {
        return .Stale
    }
    return .Ok
}

// Names as they appear in the extraction (shared with the vector generator).
quint_val_name :: proc(name: string) -> string {
    return qval(name)
}

quint_type_name :: proc(name: string) -> string {
    return qtype_name(name)
}

quint_literal :: proc(v: i128) -> string {
    return literal(v)
}
