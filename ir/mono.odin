package ir

// Stage 12: concrete monomorphization of the Odin generic fragment.
//
// Supported: parametric structs `S :: struct($T: typeid, $N: u32) {...}` applied as `S(u32, 4)` and
// polymorphic procedures whose `$` names are bound by explicit compile-time parameters (`$T: typeid`,
// `$N: u32`) or inferred from the argument types (`x: $T`, `^S($T, $N)`, `S($T, $N)`, `[$N]$T`, `[]$T`).
// Every use creates a concrete struct / procedure under a deterministic name `<generic>__<arg>__<arg>`;
// the generic itself is never lowered. Everything else fails closed (where clauses, `$T/Spec`
// specialization, uninstantiated generics, unbounded or cyclic instantiation).

import "core:fmt"
import "core:odin/ast"
import "core:strings"

MAX_MONO_DEPTH :: 16
MAX_MONO_INSTANCES :: 128

Gparam_Kind :: enum u8 {
    Value, // a runtime parameter of a polymorphic procedure
    Type_Param, // `$T: typeid`
    Const_Param, // `$N: u32`
}

Gparam :: struct {
    kind:      Gparam_Kind,
    name:      string,
    ctype:     Type, // Const_Param: its integer type
    type_expr: ^ast.Expr, // Value: the parameter type pattern
    span:      Source_Span,
}

Mono_Arg :: struct {
    is_type: bool,
    type:    Type,
    value:   i128,
    vtype:   Type, // constants: their integer type; `.Untyped_Int` when inferred from an array length
}

Subst_Item :: struct {
    name:  string,
    bound: bool,
    arg:   Mono_Arg,
    at:    Source_Span, // where the binding was inferred
}

Subst :: struct {
    items: [dynamic]Subst_Item,
}

Inst :: struct {
    origin:    ^Entry,
    args:      []Mono_Arg,
    name:      string, // mangled, unique
    display:   string, // `clamp_t(u32)`
    site:      Source_Span,
    depth:     int,
    parent:    ^Inst,
    is_struct: bool,
    failed:    bool,
    entry:     ^Entry, // procedure instances
}

Call_Key :: struct {
    ce:   ^ast.Call_Expr,
    inst: ^Inst, // the same AST node is lowered once per enclosing instance
}

Call_Inst :: struct {
    inst: ^Entry,
    call: ^ast.Call_Expr, // the call without its compile-time arguments
}

subst_find :: proc(s: ^Subst, name: string) -> (item: ^Subst_Item, found: bool) {
    for &it in s.items {
        if it.name == name {
            return &it, true
        }
    }
    return nil, false
}

subst_value_expr :: proc(c: ^Ctx, item: ^Subst_Item, name: string, sp: Source_Span) -> ^Expr {
    if !item.bound {
        diag(c, .E_GENERIC_SPEC, sp, "polymorphic parameter '%s' is not determined", name)
        return invalid_expr(c, sp)
    }
    if item.arg.is_type {
        diag(c, .E_TYPE_MISMATCH, sp, "'%s' is a type parameter (%s), not a value", name, type_string(item.arg.type))
        return invalid_expr(c, sp)
    }
    if item.arg.vtype.kind == .Untyped_Int {
        return make_untyped(c, sp, item.arg.value)
    }
    return new_expr(c, sp, item.arg.vtype, Int_Lit{item.arg.value})
}

// ---------------------------------------------------------------- naming

mangle_type :: proc(t: Type) -> string {
    switch t.kind {
    case .Invalid, .Untyped_Int: return "invalid"
    case .Bool:                  return "bool"
    case .Int:                   return int_name(t.int_kind)
    case .Enum, .Struct:         return t.name
    case .Array:                 return fmt.aprintf("arr%d_%s", t.array_len, mangle_type(t.elem^))
    case .Slice:                 return fmt.aprintf("slice_%s", mangle_type(t.elem^))
    }
    return "invalid"
}

mangle_arg :: proc(a: Mono_Arg) -> string {
    if a.is_type {
        return mangle_type(a.type)
    }
    if a.value < 0 {
        return fmt.aprintf("m%d", -a.value)
    }
    return fmt.aprintf("%d", a.value)
}

arg_string :: proc(a: Mono_Arg) -> string {
    if a.is_type {
        return type_string(a.type)
    }
    return fmt.aprintf("%d", a.value)
}

mangle_name :: proc(base: string, args: []Mono_Arg, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    strings.write_string(&b, base)
    for a in args {
        strings.write_string(&b, "__")
        strings.write_string(&b, mangle_arg(a))
    }
    return strings.to_string(b)
}

display_name :: proc(base: string, args: []Mono_Arg, allocator := context.allocator) -> string {
    b := strings.builder_make(allocator)
    strings.write_string(&b, base)
    strings.write_byte(&b, '(')
    for a, i in args {
        if i > 0 {
            strings.write_string(&b, ", ")
        }
        strings.write_string(&b, arg_string(a))
    }
    strings.write_byte(&b, ')')
    return strings.to_string(b)
}

mono_info_of :: proc(c: ^Ctx, origin: string, sub: ^Subst, args: []Mono_Arg, site: Source_Span) -> Mono_Info {
    params, params_err := make([]string, len(sub.items), c.m.alloc)
    strs, strs_err := make([]string, len(args), c.m.alloc)
    if params_err != nil || strs_err != nil {
        return {}
    }
    for it, i in sub.items {
        params[i] = it.name
    }
    for a, i in args {
        strs[i] = arg_string(a)
    }
    return Mono_Info{origin = origin, params = params, args = strs, site = site}
}

// ---------------------------------------------------------------- validation of generic declarations

is_compile_time_param :: proc(f: ^ast.Field) -> bool {
    if len(f.names) == 0 {
        return false
    }
    _, is_poly := f.names[0].derived_expr.(^ast.Poly_Type)
    return is_poly
}

legal_poly_name :: proc(c: ^Ctx, name: string, at: ^ast.Node) -> bool {
    iname := intern(c, name)
    if is_reserved_name(iname) || iname == "bool" || iname == "true" || iname == "false" || iname == "nil" || iname == "_" {
        diag_node(c, .E_DUPLICATE_DECL, at, "polymorphic parameter '%s' redeclares a universe name", iname)
        return false
    }
    if _, user := c.by_name[iname]; user {
        diag_node(c, .E_DUPLICATE_DECL, at, "polymorphic parameter '%s' shadows a declaration of the package", iname)
        return false
    }
    return true
}

add_unique :: proc(names: ^[dynamic]string, name: string) {
    for n in names {
        if n == name {
            return
        }
    }
    append(names, name)
}

// Does a type expression mention a `$` name anywhere (the parser only sets `Proc_Type.generic` for some forms,
// e.g. not for `^S($T, $N)` alone)?
contains_poly :: proc(e: ^ast.Expr) -> bool {
    if e == nil {
        return false
    }
    #partial switch n in ast.unparen_expr(e).derived_expr {
    case ^ast.Poly_Type:
        return true
    case ^ast.Pointer_Type:
        return contains_poly(n.elem)
    case ^ast.Array_Type:
        return contains_poly(n.len) || contains_poly(n.elem)
    case ^ast.Call_Expr:
        for a in n.args {
            if contains_poly(a) {
                return true
            }
        }
    }
    return false
}

proc_is_generic :: proc(pt: ^ast.Proc_Type) -> bool {
    if pt.generic {
        return true
    }
    for list in ([?]^ast.Field_List{pt.params, pt.results}) {
        if list == nil {
            continue
        }
        for f in list.list {
            if is_compile_time_param(f) || contains_poly(f.type) {
                return true
            }
        }
    }
    return false
}

// Collect the `$` names of a type pattern; reject specializations.
scan_poly :: proc(c: ^Ctx, e: ^ast.Expr, names: ^[dynamic]string) -> bool {
    if e == nil {
        return true
    }
    x := ast.unparen_expr(e)
    ok := true
    #partial switch n in x.derived_expr {
    case ^ast.Poly_Type:
        if n.specialization != nil {
            diag_node(c, .E_GENERIC_SPEC, x, "specialization constraints (`$T/Spec`) are not supported")
            ok = false
        }
        if id, is_id := ast.unparen_expr(n.type).derived_expr.(^ast.Ident); is_id {
            if legal_poly_name(c, id.name, id) {
                add_unique(names, intern(c, id.name))
            } else {
                ok = false
            }
        } else {
            diag_node(c, .E_GENERIC_SPEC, x, "unsupported polymorphic parameter")
            ok = false
        }
    case ^ast.Pointer_Type:
        ok = scan_poly(c, n.elem, names)
    case ^ast.Array_Type:
        a := scan_poly(c, n.len, names)
        b := scan_poly(c, n.elem, names)
        ok = a && b
    case ^ast.Call_Expr:
        for a in n.args {
            if !scan_poly(c, a, names) {
                ok = false
            }
        }
    case ^ast.Typeid_Type:
        if n.specialization != nil {
            diag_node(c, .E_GENERIC_SPEC, x, "`typeid` specialization is not supported")
            ok = false
        }
    }
    return ok
}

// `$T: typeid` / `$N: u32` in a struct or procedure parameter list.
parse_compile_time_param :: proc(c: ^Ctx, f: ^ast.Field, out: ^[dynamic]Gparam, names: ^[dynamic]string) -> bool {
    ok := true
    if f.default_value != nil || f.type == nil || f.flags != {} {
        diag_node(c, .E_GENERIC_SPEC, f, "compile-time parameters need a type and cannot have defaults or qualifiers")
        return false
    }
    kind := Gparam_Kind.Type_Param
    ctype := Type{}
    #partial switch tn in ast.unparen_expr(f.type).derived_expr {
    case ^ast.Typeid_Type:
        if tn.specialization != nil {
            diag_node(c, .E_GENERIC_SPEC, f.type, "`typeid` specialization is not supported")
            ok = false
        }
    case ^ast.Ident:
        if k, is_int := int_kind_from_name(tn.name); is_int {
            kind = .Const_Param
            ctype = type_int(k)
        } else {
            diag_node(c, .E_GENERIC_SPEC, f.type, "compile-time constants must have a fixed-width integer type, found '%s'", tn.name)
            ok = false
        }
    case:
        diag_node(c, .E_GENERIC_SPEC, f.type, "unsupported compile-time parameter type")
        ok = false
    }
    for nm in f.names {
        pt, is_poly := nm.derived_expr.(^ast.Poly_Type)
        if !is_poly {
            diag_node(c, .E_GENERIC_SPEC, nm, "mixing `$` and plain names in one declaration is not supported")
            ok = false
            continue
        }
        if pt.specialization != nil {
            diag_node(c, .E_GENERIC_SPEC, nm, "specialization constraints (`$T/Spec`) are not supported")
            ok = false
            continue
        }
        id, is_id := ast.unparen_expr(pt.type).derived_expr.(^ast.Ident)
        if !is_id || !legal_poly_name(c, id.name, nm) {
            ok = false
            continue
        }
        name := intern(c, id.name)
        for g in out {
            if g.name == name && g.kind != .Value {
                diag_node(c, .E_DUPLICATE_DECL, nm, "polymorphic parameter '%s' is declared twice", name)
                ok = false
            }
        }
        add_unique(names, name)
        append(out, Gparam{kind = kind, name = name, ctype = ctype, span = node_span(c, nm)})
    }
    return ok
}

validate_generics :: proc(c: ^Ctx) {
    for e in c.entries {
        #partial switch e.kind {
        case .Generic_Struct: validate_generic_struct(c, e)
        case .Generic_Proc:   validate_generic_proc(c, e)
        }
    }
}

validate_generic_struct :: proc(c: ^Ctx, e: ^Entry) {
    st := ast.unparen_expr(e.vd.values[0]).derived_expr.(^ast.Struct_Type)
    ok := true
    if len(st.where_clauses) > 0 {
        diag_node(c, .E_GENERIC_WHERE, st.where_clauses[0], "`where` clauses on parametric structs are not supported")
        ok = false
    }
    gp: [dynamic]Gparam
    names: [dynamic]string
    for f in st.poly_params.list {
        if !parse_compile_time_param(c, f, &gp, &names) {
            ok = false
        }
    }
    if len(gp) == 0 && ok {
        diag_node(c, .E_GENERIC_SPEC, st, "a parametric struct needs at least one `$` parameter")
        ok = false
    }
    e.gparams = gp[:]
    e.failed = !ok
}

validate_generic_proc :: proc(c: ^Ctx, e: ^Entry) {
    pl := ast.unparen_expr(e.vd.values[0]).derived_expr.(^ast.Proc_Lit)
    pt := pl.type
    ok := true
    if len(pl.where_clauses) > 0 {
        diag_node(c, .E_GENERIC_WHERE, pl.where_clauses[0], "`where` clauses on polymorphic procedures are not supported")
        ok = false
    }
    gp: [dynamic]Gparam
    names: [dynamic]string
    values: [dynamic]string
    if pt.params != nil {
        for f in pt.params.list {
            if is_compile_time_param(f) {
                if !parse_compile_time_param(c, f, &gp, &names) {
                    ok = false
                }
                continue
            }
            if f.type == nil {
                diag_node(c, .E_UNSUPPORTED_SYNTAX, f, "parameter qualifiers, defaults and inferred types are not supported")
                ok = false
                continue
            }
            if !scan_poly(c, f.type, &names) {
                ok = false
            }
            for nm in f.names {
                if id, is_id := nm.derived_expr.(^ast.Ident); is_id {
                    append(&values, id.name)
                    append(&gp, Gparam{kind = .Value, name = intern(c, id.name), type_expr = f.type, span = node_span(c, nm)})
                } else {
                    diag_node(c, .E_UNSUPPORTED_SYNTAX, nm, "unsupported parameter name")
                    ok = false
                }
            }
        }
    }
    if pt.results != nil {
        for f in pt.results.list {
            if !scan_poly(c, f.type, &names) {
                ok = false
            }
        }
    }
    for n in names {
        for v in values {
            if n == v {
                diag_node(c, .E_DUPLICATE_DECL, e.vd, "polymorphic parameter '%s' has the same name as a value parameter", n)
                ok = false
            }
        }
    }
    e.gparams = gp[:]
    e.poly_names = names[:]
    e.failed = !ok
}

generic_is_state_update :: proc(e: ^Entry) -> bool {
    for g in e.gparams {
        if g.kind == .Value {
            _, is_ptr := ast.unparen_expr(g.type_expr).derived_expr.(^ast.Pointer_Type)
            return is_ptr
        }
    }
    return false
}

// ---------------------------------------------------------------- substitution and unification

bind_item :: proc(c: ^Ctx, sub: ^Subst, name: string, arg: Mono_Arg, at: Source_Span) -> bool {
    it, found := subst_find(sub, name)
    if !found {
        diag(c, .E_GENERIC_SPEC, at, "unknown polymorphic parameter '%s'", name)
        return false
    }
    if !it.bound {
        it.bound = true
        it.arg = arg
        it.at = at
        return true
    }
    same := it.arg.is_type == arg.is_type
    if same {
        same = types_equal(it.arg.type, arg.type) if arg.is_type else it.arg.value == arg.value
    }
    if !same {
        diag(c, .E_TYPE_MISMATCH, at,
            "conflicting inference for '%s': %s here, but %s from %s:%d:%d", name, arg_string(arg), arg_string(it.arg),
            it.at.file, it.at.start_line, it.at.start_col)
        return false
    }
    return true
}

unify :: proc(c: ^Ctx, sub: ^Subst, pat: ^ast.Expr, actual: Type, at: ^ast.Node) -> bool {
    x := ast.unparen_expr(pat)
    #partial switch n in x.derived_expr {
    case ^ast.Poly_Type:
        if id, is_id := ast.unparen_expr(n.type).derived_expr.(^ast.Ident); is_id {
            return bind_item(c, sub, intern(c, id.name), Mono_Arg{is_type = true, type = actual}, node_span(c, at))
        }
    case ^ast.Array_Type:
        if n.len == nil {
            if actual.kind == .Slice {
                return unify(c, sub, n.elem, actual.elem^, at)
            }
            return true
        }
        if actual.kind != .Array {
            return true // the argument is checked against the instantiated parameter type afterwards
        }
        ok := true
        if pl, is_pl := ast.unparen_expr(n.len).derived_expr.(^ast.Poly_Type); is_pl {
            if id, is_id := ast.unparen_expr(pl.type).derived_expr.(^ast.Ident); is_id {
                ok = bind_item(c, sub, intern(c, id.name),
                    Mono_Arg{value = i128(actual.array_len), vtype = Type{kind = .Untyped_Int}}, node_span(c, at))
            }
        }
        return unify(c, sub, n.elem, actual.elem^, at) && ok
    case ^ast.Call_Expr:
        gid, is_id := ast.unparen_expr(n.expr).derived_expr.(^ast.Ident)
        if !is_id || actual.kind != .Struct {
            return true
        }
        ge, found := c.by_name[intern(c, gid.name)]
        if !found || ge.kind != .Generic_Struct {
            return true
        }
        inst, has := c.struct_insts[actual.name]
        if !has || inst.origin != ge || len(n.args) != len(inst.args) {
            return true
        }
        ok := true
        for a, i in n.args {
            arg := inst.args[i]
            if arg.is_type {
                if !unify(c, sub, a, arg.type, at) {
                    ok = false
                }
            } else if pl, is_pl := ast.unparen_expr(a).derived_expr.(^ast.Poly_Type); is_pl {
                if id, is_id2 := ast.unparen_expr(pl.type).derived_expr.(^ast.Ident); is_id2 {
                    if !bind_item(c, sub, intern(c, id.name), arg, node_span(c, at)) {
                        ok = false
                    }
                }
            }
        }
        return ok
    }
    return true
}

peek_type :: proc(c: ^Ctx, e: ^ast.Expr) -> Type {
    // Duplicate diagnostics from lowering the argument again later are merged by finish_diags.
    x := lower_expr(c, e, Type{})
    return x.type
}

// ---------------------------------------------------------------- instantiation

instantiate_call :: proc(c: ^Ctx, ge: ^Entry, ce: ^ast.Call_Expr, sp: Source_Span) -> (^Entry, ^ast.Call_Expr) {
    key := Call_Key{ce, c.cur_inst}
    if hit, cached := c.call_cache[key]; cached {
        if hit.inst == nil {
            c.suppressed += 1
        }
        return hit.inst, hit.call
    }
    inst, fce := instantiate_call_uncached(c, ge, ce, sp)
    c.call_cache[key] = Call_Inst{inst, fce}
    if inst == nil {
        // reported at the declaration or the call; the enclosing body is missing a statement on purpose
        c.suppressed += 1
    }
    return inst, fce
}

instantiate_call_uncached :: proc(c: ^Ctx, ge: ^Entry, ce: ^ast.Call_Expr, sp: Source_Span) -> (^Entry, ^ast.Call_Expr) {
    ge.inst_count += 1
    if ge.failed {
        return nil, nil
    }
    if ce.ellipsis.text != "" {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "spreading arguments is not supported")
        return nil, nil
    }
    gp := ge.gparams
    if len(ce.args) != len(gp) {
        diag(c, .E_ARITY, sp, "'%s' takes %d argument(s), found %d", ge.name, len(gp), len(ce.args))
        return nil, nil
    }
    ok := true
    for a in ce.args {
        if _, named := a.derived_expr.(^ast.Field_Value); named {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, a, "named arguments are not supported")
            ok = false
        }
    }
    if !ok {
        return nil, nil
    }
    sub, sub_err := new(Subst, c.m.alloc)
    if sub_err != nil {
        return nil, nil
    }
    for name in ge.poly_names {
        append(&sub.items, Subst_Item{name = name})
    }
    // explicit compile-time arguments first
    for g, i in gp {
        a := ce.args[i]
        switch g.kind {
        case .Type_Param:
            t, tok := resolve_type(c, a, .Elem)
            if !tok || !bind_item(c, sub, g.name, Mono_Arg{is_type = true, type = t}, node_span(c, a)) {
                ok = false
            }
        case .Const_Param:
            v, vok := const_argument(c, a, g.ctype)
            if !vok || !bind_item(c, sub, g.name, Mono_Arg{value = v, vtype = g.ctype}, node_span(c, a)) {
                ok = false
            }
        case .Value:
        }
    }
    // then everything the value arguments determine
    untyped := false
    for g, i in gp {
        if g.kind != .Value {
            continue
        }
        a := ce.args[i]
        if ptr, is_ptr := ast.unparen_expr(g.type_expr).derived_expr.(^ast.Pointer_Type); is_ptr {
            // a pointer parameter: the state of the caller, `&place`, or a pointer of the caller (stage 13)
            form := Ptr_Arg_Form.Other
            if c.fn != nil {
                form = ptr_arg_form(c, a)
            }
            if c.fn == nil || ((form == .Other || form == .State_Ident) && c.m.procs[c.fn.pi].kind != .State_Update) {
                diag(c, .E_STATE_CALL_POSITION, sp,
                    "'%s' updates state and can only be called from a state-update procedure", ge.name)
                ok = false
                continue
            }
            cur := &c.m.procs[c.fn.pi]
            if form == .Other {
                diag_node(c, .E_STATE_ALIAS, a, "the first argument of '%s' must be the state parameter '%s'", ge.name, cur.state_name)
                ok = false
                continue
            }
            pt, pok := ptr_arg_type(c, a)
            if !pok || !unify(c, sub, ptr.elem, pt, a) {
                ok = false
            }
            continue
        }
        t := peek_type(c, a)
        if t.kind == .Invalid {
            ok = false // reported by the lowering above
            continue
        }
        if t.kind == .Untyped_Int {
            untyped = true
            continue
        }
        if !unify(c, sub, g.type_expr, t, a) {
            ok = false
        }
    }
    if !ok {
        return nil, nil
    }
    for it in sub.items {
        if !it.bound {
            hint := ""
            if untyped {
                hint = " (untyped constants do not determine a type; pass a typed value such as u32(1))"
            }
            diag(c, .E_GENERIC_SPEC, sp, "cannot infer polymorphic parameter '%s' of '%s'%s", it.name, ge.name, hint)
            ok = false
        }
    }
    if !ok {
        return nil, nil
    }
    inst := create_proc_instance(c, ge, sub, sp)
    if inst == nil {
        return nil, nil
    }
    // the call without its compile-time arguments: what the ordinary call lowering expects
    fce, fce_err := new_clone(ce^, c.m.alloc)
    if fce_err != nil {
        return nil, nil
    }
    args: [dynamic]^ast.Expr
    args.allocator = c.m.alloc
    for g, i in gp {
        if g.kind == .Value {
            append(&args, ce.args[i])
        }
    }
    fce.args = args[:]
    return inst, fce
}

const_argument :: proc(c: ^Ctx, a: ^ast.Expr, ctype: Type) -> (v: i128, ok: bool) {
    e := coerce(c, lower_expr_const(c, a), ctype)
    if is_invalid(e) {
        return 0, false
    }
    return const_int_value(c, e)
}

collect_args :: proc(c: ^Ctx, sub: ^Subst) -> []Mono_Arg {
    out, err := make([]Mono_Arg, len(sub.items), c.m.alloc)
    if err != nil {
        return nil
    }
    for it, i in sub.items {
        out[i] = it.arg
    }
    return out
}

create_proc_instance :: proc(c: ^Ctx, ge: ^Entry, sub: ^Subst, sp: Source_Span) -> ^Entry {
    args := collect_args(c, sub)
    if c.m.refused {
        return nil
    }
    name := mangle_name(ge.name, args, c.m.alloc)
    name = intern(c, name)
    display := display_name(ge.name, args, c.m.alloc)
    if existing, found := c.insts[name]; found {
        if existing.display != display || existing.origin != ge {
            diag(c, .E_MONO_COLLISION, sp, "'%s' and '%s' both mangle to '%s'", display, existing.display, name)
            return nil
        }
        return existing.entry if !existing.failed else nil
    }
    if _, user := c.by_name[name]; user {
        diag(c, .E_MONO_COLLISION, sp, "the instance '%s' of '%s' collides with a declaration named '%s'", display, ge.name, name)
        return nil
    }
    depth := 1
    if c.cur_inst != nil {
        depth = c.cur_inst.depth + 1
    }
    if depth > MAX_MONO_DEPTH {
        repeats := false
        for p := c.cur_inst; p != nil; p = p.parent {
            if p.origin == ge {
                repeats = true
            }
        }
        if repeats {
            diag(c, .E_MONO_CYCLE, sp, "'%s' keeps instantiating itself with new arguments (nesting deeper than %d)", ge.name, MAX_MONO_DEPTH)
        } else {
            diag(c, .E_MONO_DEPTH, sp, "instantiation of '%s' nests deeper than %d", display, MAX_MONO_DEPTH)
        }
        return nil
    }
    if len(c.m.procs) >= cap(c.m.procs) {
        diag(c, .E_MONO_DEPTH, sp, "more than %d procedure instances", MAX_MONO_INSTANCES)
        return nil
    }
    inst, inst_err := new(Inst, c.m.alloc)
    ie, ie_err := new(Entry, c.m.alloc)
    if inst_err != nil || ie_err != nil || c.m.refused {
        return nil
    }
    inst.origin = ge
    inst.args = args
    inst.name = name
    inst.display = display
    inst.site = sp
    inst.depth = depth
    inst.parent = c.cur_inst
    ie.name = name
    ie.kind = .Proc
    ie.vd = ge.vd
    ie.state = .Done
    ie.checked = ge.checked
    ie.proc_index = -1
    ie.subst = sub
    ie.inst = inst
    inst.entry = ie
    c.insts[name] = inst
    // an instance that is not remembered would be created again, without end
    if name not_in c.insts {
        c.m.rejected = true
        return nil
    }

    saved_sub, saved_inst := c.subst, c.cur_inst
    c.subst, c.cur_inst = sub, inst
    resolve_signature(c, ie)
    c.subst, c.cur_inst = saved_sub, saved_inst
    if ie.failed {
        inst.failed = true
        return nil
    }
    c.m.procs[ie.proc_index].mono = mono_info_of(c, ge.name, sub, args, sp)
    append(&c.pending, ie)
    return ie
}

// Lower the bodies of the instances created while lowering ordinary procedures (and, transitively, each other).
drain_instances :: proc(c: ^Ctx) {
    for i := 0; i < len(c.pending); i += 1 {
        ie := c.pending[i]
        if ie.failed {
            continue
        }
        saved_sub, saved_inst := c.subst, c.cur_inst
        c.subst, c.cur_inst = ie.subst, ie.inst
        lower_proc_body(c, ie)
        c.subst, c.cur_inst = saved_sub, saved_inst
    }
}

check_uninstantiated :: proc(c: ^Ctx) {
    for e in c.entries {
        if (e.kind == .Generic_Struct || e.kind == .Generic_Proc) && !e.failed && e.inst_count == 0 {
            diag_node(c, .E_GENERIC_UNINSTANTIATED, e.vd,
                "generic '%s' is never instantiated; an unused generic would hide unverified code", e.name)
        }
    }
}

resolve_poly_type :: proc(c: ^Ctx, n: ^ast.Poly_Type, x: ^ast.Expr) -> (t: Type, ok: bool) {
    if n.specialization != nil {
        diag_node(c, .E_GENERIC_SPEC, x, "specialization constraints (`$T/Spec`) are not supported")
        return {}, false
    }
    if id, is_id := ast.unparen_expr(n.type).derived_expr.(^ast.Ident); is_id {
        if item, found := subst_find(c.subst, id.name); found && item.bound && item.arg.is_type {
            return item.arg.type, true
        }
        diag_node(c, .E_GENERIC_SPEC, x, "'%s' is not bound to a type here", id.name)
        return {}, false
    }
    diag_node(c, .E_POLYMORPHIC, x, "polymorphic types are not supported")
    return {}, false
}

// `S(args)` in a type position.
resolve_generic_application :: proc(c: ^Ctx, n: ^ast.Call_Expr, x: ^ast.Expr) -> (t: Type, ok: bool) {
    id, is_id := ast.unparen_expr(n.expr).derived_expr.(^ast.Ident)
    if !is_id {
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "this is not a supported type")
        return {}, false
    }
    ge, found := c.by_name[intern(c, id.name)]
    if !found {
        diag_node(c, .E_UNKNOWN_TYPE, x, "unknown type '%s'", id.name)
        return {}, false
    }
    if ge.kind != .Generic_Struct {
        diag_node(c, .E_UNSUPPORTED_TYPE, x, "'%s' is not a parametric struct", id.name)
        return {}, false
    }
    ge.inst_count += 1
    if ge.failed {
        return {}, false
    }
    if n.ellipsis.text != "" || len(n.args) != len(ge.gparams) {
        diag_node(c, .E_ARITY, x, "'%s' takes %d parameter(s), found %d", ge.name, len(ge.gparams), len(n.args))
        return {}, false
    }
    args, args_err := make([]Mono_Arg, len(n.args), c.m.alloc)
    if args_err != nil {
        return {}, false
    }
    all_ok := true
    for g, i in ge.gparams {
        a := n.args[i]
        if _, named := a.derived_expr.(^ast.Field_Value); named {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, a, "named arguments are not supported")
            all_ok = false
            continue
        }
        if g.kind == .Type_Param {
            at, aok := resolve_type(c, a, .Elem)
            if !aok {
                all_ok = false
                continue
            }
            args[i] = Mono_Arg{is_type = true, type = at}
        } else {
            v, vok := const_argument(c, a, g.ctype)
            if !vok {
                all_ok = false
                continue
            }
            args[i] = Mono_Arg{value = v, vtype = g.ctype}
        }
    }
    if !all_ok {
        return {}, false
    }
    return create_struct_instance(c, ge, args, node_span(c, x))
}

create_struct_instance :: proc(c: ^Ctx, ge: ^Entry, args: []Mono_Arg, sp: Source_Span) -> (t: Type, ok: bool) {
    name := intern(c, mangle_name(ge.name, args, c.m.alloc))
    display := display_name(ge.name, args, c.m.alloc)
    if existing, found := c.insts[name]; found {
        if existing.display != display || existing.origin != ge {
            diag(c, .E_MONO_COLLISION, sp, "'%s' and '%s' both mangle to '%s'", display, existing.display, name)
            return {}, false
        }
        if existing.failed {
            return {}, false
        }
        if !existing.is_struct || c.struct_insts[name] == nil {
            // still being lowered: the struct contains itself by value
            diag(c, .E_MONO_CYCLE, sp, "'%s' contains itself by value", display)
            return {}, false
        }
        return Type{kind = .Struct, name = name}, true
    }
    if _, user := c.by_name[name]; user {
        diag(c, .E_MONO_COLLISION, sp, "the instance '%s' of '%s' collides with a declaration named '%s'", display, ge.name, name)
        return {}, false
    }
    for ic in c.struct_chain {
        if ic.origin == ge {
            diag(c, .E_MONO_CYCLE, sp,
                "'%s' needs '%s' while '%s' is being instantiated: the instantiation never terminates", ge.name, display, ic.display)
            return {}, false
        }
    }
    if len(c.struct_chain) + 1 > MAX_MONO_DEPTH {
        diag(c, .E_MONO_DEPTH, sp, "instantiation of '%s' nests deeper than %d", display, MAX_MONO_DEPTH)
        return {}, false
    }
    if len(c.m.structs) >= cap(c.m.structs) {
        diag(c, .E_MONO_DEPTH, sp, "more than %d struct instances", MAX_MONO_INSTANCES)
        return {}, false
    }
    if c.m.refused {
        return {}, false
    }
    sub, sub_err := new(Subst, c.m.alloc)
    if sub_err != nil {
        return {}, false
    }
    for g, i in ge.gparams {
        append(&sub.items, Subst_Item{name = g.name, bound = true, arg = args[i], at = sp})
    }
    inst, inst_err := new(Inst, c.m.alloc)
    ie, ie_err := new(Entry, c.m.alloc)
    if inst_err != nil || ie_err != nil {
        return {}, false
    }
    inst.origin = ge
    inst.args = args
    inst.name = name
    inst.display = display
    inst.site = sp
    inst.is_struct = true
    inst.depth = len(c.struct_chain) + 1
    inst.parent = c.cur_inst
    ie.name = name
    ie.kind = .Struct
    ie.vd = ge.vd
    ie.state = .Resolving
    ie.proc_index = -1
    ie.subst = sub
    ie.inst = inst
    c.insts[name] = inst
    // the chain and the table are what end a self-containing instantiation
    if _, err := append(&c.struct_chain, inst); err != nil || name not_in c.insts {
        c.m.rejected = true
        return {}, false
    }
    saved_sub, saved_inst := c.subst, c.cur_inst
    c.subst, c.cur_inst = sub, inst
    lowered := lower_struct(c, ie)
    c.subst, c.cur_inst = saved_sub, saved_inst
    pop(&c.struct_chain)
    ie.state = .Done
    if !lowered {
        inst.failed = true
        return {}, false
    }
    c.struct_insts[name] = inst
    last := &c.m.structs[len(c.m.structs) - 1]
    last.mono = mono_info_of(c, ge.name, sub, args, sp)
    return Type{kind = .Struct, name = name}, true
}
