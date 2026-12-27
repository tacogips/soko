package ir

// Expression and statement lowering: typed Odin AST -> IR.
//
// Typing follows Odin: integer literals and untyped integer constants are
// exact (i128) until they meet a typed operand, then they must be
// representable in that type; all other operands must have identical types.
// Any error yields an expression of type Invalid whose uses stay silent, so
// one mistake produces one diagnostic.

import "base:runtime"
import "core:odin/ast"
import "core:odin/tokenizer"

// ---------------------------------------------------------------- helpers

new_expr :: proc(c: ^Ctx, span: Source_Span, type: Type, node: Expr_Node) -> ^Expr {
    e, err := new(Expr)
    if err != nil {
        return refused_expr(c, span)
    }
    e.span = span
    e.type = type
    e.node = node
    return e
}

// An allocation was refused: reject the module and hand out the one Invalid expression that Ctx
// holds, so that nothing more has to be allocated. Uses of an Invalid expression stay silent.
refused_expr :: proc(c: ^Ctx, span: Source_Span) -> ^Expr {
    c.m.rejected = true
    c.refused = Expr{span = span}
    return &c.refused
}

invalid_expr :: proc(c: ^Ctx, span: Source_Span) -> ^Expr {
    return new_expr(c, span, Type{}, nil)
}

is_invalid :: proc(e: ^Expr) -> bool {
    return e.type.kind == .Invalid
}

is_untyped :: proc(e: ^Expr) -> bool {
    return e.type.kind == .Untyped_Int
}

untyped_value :: proc(e: ^Expr) -> i128 {
    #partial switch n in e.node {
    case Int_Lit:    return n.value
    case Const_Ref:  return n.value
    }
    return 0
}

mode_now :: proc(c: ^Ctx) -> Overflow_Mode {
    if c.fn != nil {
        return c.fn.mode
    }
    return .Checked // constant expressions must not wrap silently
}

MAX_UNTYPED :: i128(1) << 100

make_untyped :: proc(c: ^Ctx, span: Source_Span, v: i128) -> ^Expr {
    if v > MAX_UNTYPED || v < -MAX_UNTYPED {
        diag(c, .E_CONST_RANGE, span, "constant expression is too large")
        return invalid_expr(c, span)
    }
    return new_expr(c, span, Type{kind = .Untyped_Int}, Int_Lit{v})
}

parse_int_literal :: proc(text: string) -> (v: i128, ok: bool) {
    s := text
    base := i128(10)
    if len(s) > 2 && s[0] == '0' {
        switch s[1] {
        case 'b': base = 2;  s = s[2:]
        case 'o': base = 8;  s = s[2:]
        case 'x': base = 16; s = s[2:]
        case 'z': base = 12; s = s[2:]
        }
    }
    if len(s) == 0 {
        return 0, false
    }
    for i in 0 ..< len(s) {
        ch := s[i]
        d: i128
        switch {
        case ch == '_':
            continue
        case ch >= '0' && ch <= '9':
            d = i128(ch - '0')
        case ch >= 'a' && ch <= 'f':
            d = i128(ch - 'a') + 10
        case ch >= 'A' && ch <= 'F':
            d = i128(ch - 'A') + 10
        case:
            return 0, false
        }
        if d >= base || v > MAX_UNTYPED {
            return 0, false
        }
        v = v * base + d
    }
    return v, true
}

// Value of a constant IR expression, reporting a diagnostic when it is not one.
is_const_expr :: proc(e: ^Expr) -> bool {
    switch n in e.node {
    case Int_Lit, Bool_Lit, Enum_Lit, Const_Ref:
        return true
    case Unary:
        return is_const_expr(n.operand)
    case Binary:
        return is_const_expr(n.left) && is_const_expr(n.right)
    case Cast:
        return is_const_expr(n.operand)
    case Builtin_Call:
        for a in n.args {
            if !is_const_expr(a) {
                return false
            }
        }
        return true
    case Local_Ref, State_Read, Field_Read, Call, Struct_Lit, Index_Read, Slice_Expr, Len_Expr, Array_Lit:
        return false
    }
    return false
}

const_int_value :: proc(c: ^Ctx, ex: ^Expr) -> (v: i128, ok: bool) {
    if ex.type.kind == .Invalid {
        return 0, false
    }
    if !is_const_expr(ex) {
        diag(c, .E_NOT_CONST, ex.span, "not a constant expression")
        return 0, false
    }
    val, f := eval_const_expr(c.m, ex)
    if f.kind != .None {
        diag(c, .E_CONST_RANGE, ex.span, "constant expression fails: %v", f.kind)
        return 0, false
    }
    return val.i, true
}

lower_expr_const :: proc(c: ^Ctx, e: ^ast.Expr) -> ^Expr {
    saved_fn, saved_const := c.fn, c.const_ctx
    c.fn = nil
    c.const_ctx = true
    defer {
        c.fn = saved_fn
        c.const_ctx = saved_const
    }
    return lower_expr(c, e, Type{})
}

// Convert an untyped constant to `to` (checking representability) or check that
// the types agree.
coerce :: proc(c: ^Ctx, e: ^Expr, to: Type) -> ^Expr {
    if is_invalid(e) || to.kind == .Invalid {
        return e.type.kind == .Invalid ? e : invalid_expr(c, e.span)
    }
    if is_untyped(e) {
        if to.kind != .Int {
            diag(c, .E_TYPE_MISMATCH, e.span, "an integer constant cannot be used as %s", type_string(to))
            return invalid_expr(c, e.span)
        }
        v := untyped_value(e)
        if !in_range(to.int_kind, v) {
            diag(c, .E_CONST_RANGE, e.span, "constant %v overflows %s", v, int_name(to.int_kind))
            return invalid_expr(c, e.span)
        }
        e.type = to
        return e
    }
    if !types_equal(e.type, to) {
        diag(c, .E_TYPE_MISMATCH, e.span, "expected %s, found %s", type_string(to), type_string(e.type))
        return invalid_expr(c, e.span)
    }
    return e
}

zero_value :: proc(c: ^Ctx, t: Type, span: Source_Span) -> ^Expr {
    #partial switch t.kind {
    case .Bool:
        return new_expr(c, span, t, Bool_Lit{false})
    case .Int:
        return new_expr(c, span, t, Int_Lit{0})
    case .Enum:
        ed := find_enum(c.m, t.name)
        if ed != nil {
            for mem in ed.members {
                if mem.value == 0 {
                    return new_expr(c, span, t, Enum_Lit{t.name, mem.name, 0})
                }
            }
        }
        diag(c, .E_ENUM_ZERO, span, "enum '%s' has no member with value 0, so its zero value is not a valid member", t.name)
        return invalid_expr(c, span)
    case .Struct:
        sd := find_struct(c.m, t.name)
        if sd == nil {
            return invalid_expr(c, span)
        }
        fields, ferr := make([]Field_Init, len(sd.fields))
        if ferr != nil {
            return refused_expr(c, span)
        }
        for f, i in sd.fields {
            v := zero_value(c, f.type, span)
            if is_invalid(v) {
                return v
            }
            fields[i] = Field_Init{f.name, v}
        }
        return new_expr(c, span, t, Struct_Lit{fields = fields})
    case .Array:
        elems, eerr := make([]^Expr, t.array_len)
        if eerr != nil {
            return refused_expr(c, span)
        }
        for i in 0 ..< t.array_len {
            v := zero_value(c, t.elem^, span)
            if is_invalid(v) {
                return v
            }
            elems[i] = v
        }
        return new_expr(c, span, t, Array_Lit{elems})
    }
    return invalid_expr(c, span)
}

state_expr :: proc(c: ^Ctx, span: Source_Span) -> ^Expr {
    pd := &c.m.procs[c.fn.pi]
    return new_expr(c, span, Type{kind = .Struct, name = pd.state_type}, State_Read{})
}

lookup_local :: proc(fn: ^Fn, name: string) -> (id: int, found: bool) {
    for i := len(fn.scopes) - 1; i >= 0; i -= 1 {
        if v, ok := fn.scopes[i][name]; ok {
            return v, true
        }
    }
    return 0, false
}

// False: an allocation was refused, the module is rejected and the caller must neither lower into
// the scope nor pop it. Only a successful push is paired with pop_scope.
push_scope :: proc(c: ^Ctx) -> bool {
    if _, err := append(&c.fn.scopes, make(map[string]int)); err != nil {
        c.m.rejected = true
        return false
    }
    return true
}

pop_scope :: proc(c: ^Ctx) {
    pop(&c.fn.scopes)
}

// The same contract as push_scope, for the stack of breakable statements.
push_breakable :: proc(c: ^Ctx, loop: bool) -> bool {
    if _, err := append(&c.fn.breakables, loop); err != nil {
        c.m.rejected = true
        return false
    }
    return true
}

// Lower the body of a loop (loop) or of a switch case in its own scope. False: refused.
lower_breakable :: proc(c: ^Ctx, stmts: []^ast.Stmt, out: ^[dynamic]^Stmt, loop: bool) -> bool {
    if !push_scope(c) {
        return false
    }
    defer pop_scope(c)
    if !push_breakable(c, loop) {
        return false
    }
    defer pop(&c.fn.breakables)
    lower_stmts(c, stmts, out)
    return true
}

// Not ok: an allocation was refused, the module is rejected and nothing may refer to the local.
declare_local :: proc(c: ^Ctx, at: ^ast.Node, name: string, type: Type) -> (id: int, ok: bool) {
    pd := &c.m.procs[c.fn.pi]
    id = len(pd.locals)
    if _, err := append(&pd.locals, Local{id, name, type, false, false}); err != nil {
        c.m.rejected = true
        return 0, false
    }
    if name != "_" {
        scope := &c.fn.scopes[len(c.fn.scopes) - 1]
        if is_reserved_name(name) {
            diag_node(c, .E_DUPLICATE_DECL, at, "'%s' redeclares a universe name or compiler temporary; the verified fragment does not model shadowing it", name)
        } else if _, dup := scope[name]; dup {
            diag_node(c, .E_DUPLICATE_DECL, at, "'%s' is already declared in this scope", name)
        } else if outer, found := lookup_local(c.fn, name); found && outer == STATE_SLOT {
            diag_node(c, .E_DUPLICATE_DECL, at, "'%s' shadows the state parameter", name)
        }
        scope[name] = id
        if name not_in scope {
            // a lost binding would let a later use resolve to an outer declaration
            c.m.rejected = true
            return 0, false
        }
    }
    return id, true
}

is_state_ident :: proc(c: ^Ctx, e: ^ast.Expr) -> bool {
    if c.fn == nil {
        return false
    }
    id, ok := ast.unparen_expr(e).derived_expr.(^ast.Ident)
    if !ok {
        return false
    }
    slot, found := lookup_local(c.fn, id.name)
    return found && slot == STATE_SLOT
}

is_implicit_dep :: proc(e: ^ast.Expr) -> bool {
    _, ok := ast.unparen_expr(e).derived_expr.(^ast.Implicit_Selector_Expr)
    return ok
}

typed_or :: proc(t: Type, fallback: Type) -> Type {
    #partial switch t.kind {
    case .Bool, .Int, .Enum, .Struct:
        return t
    }
    return fallback
}

// ---------------------------------------------------------------- expressions

lower_expr :: proc(c: ^Ctx, e: ^ast.Expr, hint: Type) -> ^Expr {
    x := ast.unparen_expr(e)
    sp := node_span(c, x)
    if c.m.refused {
        return refused_expr(c, sp)
    }
    switch n in x.derived_expr {
    case ^ast.Ident:
        return lower_ident(c, n, sp)
    case ^ast.Basic_Lit:
        #partial switch n.tok.kind {
        case .Integer:
            v, ok := parse_int_literal(n.tok.text)
            if !ok {
                diag(c, .E_CONST_RANGE, sp, "integer literal '%s' is out of range", n.tok.text)
                return invalid_expr(c, sp)
            }
            return new_expr(c, sp, Type{kind = .Untyped_Int}, Int_Lit{v})
        case .Float, .Imag:
            diag(c, .E_FLOAT, sp, "floating point literals are not supported")
        case .String:
            diag(c, .E_STRING, sp, "string literals are not supported")
        case:
            diag(c, .E_STRING, sp, "rune literals are not supported")
        }
        return invalid_expr(c, sp)
    case ^ast.Unary_Expr:
        return lower_unary(c, n, hint, sp)
    case ^ast.Binary_Expr:
        return lower_binary(c, n, hint, sp)
    case ^ast.Selector_Expr:
        return lower_selector(c, n, sp)
    case ^ast.Deref_Expr:
        if is_state_ident(c, n.expr) {
            return state_expr(c, sp)
        }
        if _, is_ptr := ptr_local_ident(c, n.expr); is_ptr {
            return lower_base_expr(c, n.expr)
        }
        if c.advanced && failed_local_ident(c, n.expr) {
            return invalid_expr(c, sp)
        }
        diag(c, .E_RAW_POINTER, sp, "dereferencing pointers is not supported (only `s^` on the state parameter)")
        return invalid_expr(c, sp)
    case ^ast.Poly_Type:
        // `$N` written where a value is expected (a constant argument of a parametric type)
        if c.subst != nil && n.specialization == nil {
            if id, is_id := ast.unparen_expr(n.type).derived_expr.(^ast.Ident); is_id {
                if item, found := subst_find(c.subst, id.name); found {
                    return subst_value_expr(c, item, id.name, sp)
                }
            }
        }
        diag(c, .E_POLYMORPHIC, sp, "polymorphic parameters are not supported here")
        return invalid_expr(c, sp)
    case ^ast.Implicit_Selector_Expr:
        if hint.kind != .Enum {
            diag(c, .E_TYPE_MISMATCH, sp, "cannot infer the enum type of `.%s`", n.field.name)
            return invalid_expr(c, sp)
        }
        return enum_member(c, hint.name, n.field.name, sp)
    case ^ast.Call_Expr:
        return lower_call(c, n, hint, sp)
    case ^ast.Type_Cast:
        if n.tok.kind != .Cast {
            diag(c, .E_UNSUPPORTED_SYNTAX, sp, "`%s` is not supported", n.tok.text)
            return invalid_expr(c, sp)
        }
        t, ok := resolve_type(c, n.type, .Local)
        if !ok {
            return invalid_expr(c, sp)
        }
        return lower_cast(c, t, n.expr, sp)
    case ^ast.Comp_Lit:
        return lower_comp_lit(c, n, hint, sp)
    case ^ast.Implicit:
        if n.tok.kind == .Context {
            diag(c, .E_CONTEXT, sp, "`context` is an implicit effect and is not supported")
        } else {
            diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported expression")
        }
    case ^ast.Proc_Lit:
        diag(c, .E_PROC_VALUE, sp, "procedure literals are not supported")
    case ^ast.Index_Expr:
        if c.advanced {
            return lower_index(c, n, sp)
        }
        diag(c, .E_ARRAY, sp, "indexing is not supported")
    case ^ast.Matrix_Index_Expr:
        diag(c, .E_ARRAY, sp, "indexing is not supported")
    case ^ast.Slice_Expr:
        if c.advanced {
            return lower_slice_expr(c, n, sp)
        }
        diag(c, .E_SLICE, sp, "slicing is not supported")
    case ^ast.Ternary_If_Expr, ^ast.Ternary_When_Expr:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "ternary expressions are not supported; use if/else")
    case ^ast.Or_Else_Expr, ^ast.Or_Return_Expr, ^ast.Or_Branch_Expr:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "or_else/or_return/or_break are not supported")
    case ^ast.Auto_Cast:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "auto_cast is not supported; use an explicit conversion")
    case ^ast.Type_Assertion:
        diag(c, .E_UNION, sp, "type assertions are not supported")
    case ^ast.Bad_Expr, ^ast.Undef, ^ast.Basic_Directive, ^ast.Ellipsis, ^ast.Tag_Expr, ^ast.Paren_Expr,
         ^ast.Selector_Call_Expr, ^ast.Field_Value, ^ast.Proc_Group, ^ast.Typeid_Type, ^ast.Helper_Type,
         ^ast.Distinct_Type, ^ast.Proc_Type, ^ast.Pointer_Type, ^ast.Multi_Pointer_Type, ^ast.Array_Type,
         ^ast.Dynamic_Array_Type, ^ast.Fixed_Capacity_Dynamic_Array_Type, ^ast.Struct_Type, ^ast.Union_Type, ^ast.Enum_Type,
         ^ast.Bit_Set_Type, ^ast.Map_Type, ^ast.Relative_Type, ^ast.Matrix_Type, ^ast.Bit_Field_Type, ^ast.Asm_Template,
         ^ast.Asm_Register, ^ast.Asm_Label, ^ast.Asm_Memory_Operand, ^ast.Asm_Register_Group:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported expression")
    case:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported expression")
    }
    return invalid_expr(c, sp)
}

lower_ident :: proc(c: ^Ctx, n: ^ast.Ident, sp: Source_Span) -> ^Expr {
    switch n.name {
    case "true":
        return new_expr(c, sp, type_bool(), Bool_Lit{true})
    case "false":
        return new_expr(c, sp, type_bool(), Bool_Lit{false})
    case "nil":
        diag(c, .E_RAW_POINTER, sp, "`nil` is not supported")
        return invalid_expr(c, sp)
    }
    iname := intern(c, n.name)
    if c.fn != nil {
        if id, found := lookup_local(c.fn, iname); found {
            if id == STATE_SLOT {
                diag(c, .E_STATE_ALIAS, sp,
                    "the state pointer '%s' may only appear as `%s.field`, `%s^` or as the state argument of a state-update call", iname, iname, iname)
                return invalid_expr(c, sp)
            }
            if c.fn.ptrs[id] {
                diag(c, .E_BORROW_ALIAS, sp,
                    "'%s' is a pointer: it can only be dereferenced (`%s^`, `%s.field`) or passed to a pointer parameter; copying it would alias the place", iname, iname, iname)
                return invalid_expr(c, sp)
            }
            l := c.m.procs[c.fn.pi].locals[id]
            return new_expr(c, sp, l.type, Local_Ref{id, iname})
        }
    }
    if c.subst != nil {
        if item, found := subst_find(c.subst, iname); found {
            return subst_value_expr(c, item, iname, sp)
        }
    }
    if entry, found := c.by_name[iname]; found {
        if entry.kind == .Unknown {
            classify_unknown(c, entry)
        }
        if entry.kind == .Const {
            if !resolve_entry(c, entry) {
                return invalid_expr(c, sp)
            }
            return new_expr(c, sp, entry.type, Const_Ref{iname, entry.cvalue})
        }
        diag(c, .E_UNKNOWN_IDENT, sp, "'%s' is a type or procedure, not a value", iname)
        return invalid_expr(c, sp)
    }
    diag(c, .E_UNKNOWN_IDENT, sp, "unknown identifier '%s'", iname)
    return invalid_expr(c, sp)
}

enum_member :: proc(c: ^Ctx, enum_name, member: string, sp: Source_Span) -> ^Expr {
    ed := find_enum(c.m, enum_name)
    if ed != nil {
        for mem in ed.members {
            if mem.name == member {
                return new_expr(c, sp, Type{kind = .Enum, name = ed.name}, Enum_Lit{ed.name, mem.name, mem.value})
            }
        }
    }
    diag(c, .E_UNKNOWN_FIELD, sp, "enum '%s' has no member '%s'", enum_name, member)
    return invalid_expr(c, sp)
}

lower_selector :: proc(c: ^Ctx, n: ^ast.Selector_Expr, sp: Source_Span) -> ^Expr {
    if n.op.kind != .Period {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported selector `%s`", n.op.text)
        return invalid_expr(c, sp)
    }
    base: ^Expr
    if base_id, is_id := ast.unparen_expr(n.expr).derived_expr.(^ast.Ident); is_id {
        iname := intern(c, base_id.name)
        shadowed := false
        if c.fn != nil {
            _, shadowed = lookup_local(c.fn, iname)
        }
        if entry, found := c.by_name[iname]; found && !shadowed && entry.kind == .Enum {
            if !resolve_entry(c, entry) {
                return invalid_expr(c, sp)
            }
            return enum_member(c, entry.name, n.field.name, sp)
        }
    }
    if is_state_ident(c, n.expr) {
        base = state_expr(c, node_span(c, n.expr))
    } else {
        base = lower_base_expr(c, n.expr)
    }
    if is_invalid(base) {
        return base
    }
    if base.type.kind != .Struct {
        diag(c, .E_TYPE_MISMATCH, sp, "%s has no fields", type_string(base.type))
        return invalid_expr(c, sp)
    }
    sd := find_struct(c.m, base.type.name)
    idx := struct_field_index(sd, n.field.name)
    if idx < 0 {
        diag_node(c, .E_UNKNOWN_FIELD, n.field, "struct '%s' has no field '%s'", sd.name, n.field.name)
        return invalid_expr(c, sp)
    }
    return new_expr(c, sp, sd.fields[idx].type, Field_Read{base, sd.fields[idx].name})
}

lower_unary :: proc(c: ^Ctx, n: ^ast.Unary_Expr, hint: Type, sp: Source_Span) -> ^Expr {
    #partial switch n.op.kind {
    case .And:
        diag(c, .E_ADDRESS_OF, sp, "taking an address (&) is not supported")
        return invalid_expr(c, sp)
    case .Add, .Sub, .Xor, .Not:
    case:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported unary operator `%s`", n.op.text)
        return invalid_expr(c, sp)
    }
    operand := lower_expr(c, n.expr, hint)
    if is_invalid(operand) {
        return operand
    }
    #partial switch n.op.kind {
    case .Add:
        if is_untyped(operand) || operand.type.kind == .Int {
            return operand
        }
    case .Sub:
        if is_untyped(operand) {
            return make_untyped(c, sp, -untyped_value(operand))
        }
        if operand.type.kind == .Int {
            return new_expr(c, sp, operand.type, Unary{.Neg, operand, mode_now(c)})
        }
    case .Xor:
        if is_untyped(operand) {
            return make_untyped(c, sp, ~untyped_value(operand))
        }
        if operand.type.kind == .Int {
            return new_expr(c, sp, operand.type, Unary{.Bit_Not, operand, .Wrap})
        }
    case .Not:
        if operand.type.kind == .Bool {
            return new_expr(c, sp, operand.type, Unary{.Not, operand, .Wrap})
        }
    }
    diag(c, .E_TYPE_MISMATCH, sp, "operator `%s` cannot be applied to %s", n.op.text, type_string(operand.type))
    return invalid_expr(c, sp)
}

binary_op_of :: proc(k: tokenizer.Token_Kind) -> (op: Binary_Op, ok: bool) {
    #partial switch k {
    case .Add, .Add_Eq:         return .Add, true
    case .Sub, .Sub_Eq:         return .Sub, true
    case .Mul, .Mul_Eq:         return .Mul, true
    case .Quo, .Quo_Eq:         return .Div, true
    case .Mod, .Mod_Eq:         return .Rem, true
    case .And, .And_Eq:         return .Bit_And, true
    case .Or, .Or_Eq:           return .Bit_Or, true
    case .Xor, .Xor_Eq:         return .Bit_Xor, true
    case .And_Not, .And_Not_Eq: return .Bit_And_Not, true
    case .Shl, .Shl_Eq:         return .Shl, true
    case .Shr, .Shr_Eq:         return .Shr, true
    case .Cmp_Eq:               return .Eq, true
    case .Not_Eq:               return .Ne, true
    case .Lt:                   return .Lt, true
    case .Lt_Eq:                return .Le, true
    case .Gt:                   return .Gt, true
    case .Gt_Eq:                return .Ge, true
    case .Cmp_And, .Cmp_And_Eq: return .And, true
    case .Cmp_Or, .Cmp_Or_Eq:   return .Or, true
    }
    return .Add, false
}

lower_binary :: proc(c: ^Ctx, n: ^ast.Binary_Expr, hint: Type, sp: Source_Span) -> ^Expr {
    op, ok := binary_op_of(n.op.kind)
    if !ok {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported binary operator `%s`", n.op.text)
        return invalid_expr(c, sp)
    }
    h := hint
    switch op {
    case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
        h = Type{}
    case .And, .Or:
        h = type_bool()
    case .Add, .Sub, .Mul, .Div, .Rem, .Bit_And, .Bit_Or, .Bit_Xor, .Bit_And_Not, .Shl, .Shr:
    }
    l, r: ^Expr
    if op == .Shl || op == .Shr {
        l = lower_expr(c, n.left, h)
        r = lower_expr(c, n.right, Type{})
    } else if is_implicit_dep(n.left) && !is_implicit_dep(n.right) {
        r = lower_expr(c, n.right, h)
        l = lower_expr(c, n.left, typed_or(r.type, h))
    } else {
        l = lower_expr(c, n.left, h)
        r = lower_expr(c, n.right, typed_or(l.type, h))
    }
    return build_binary(c, op, l, r, sp, hint)
}

fold_untyped :: proc(op: Binary_Op, a, b: i128) -> (v: i128, ok: bool) {
    LIM :: i128(1) << 62
    switch op {
    case .Add:
        return a + b, true
    case .Sub:
        return a - b, true
    case .Mul:
        if a > LIM || a < -LIM || b > LIM || b < -LIM {
            return 0, false
        }
        return a * b, true
    case .Div:
        if b == 0 {
            return 0, false
        }
        return a / b, true
    case .Rem:
        if b == 0 {
            return 0, false
        }
        return a % b, true
    case .Bit_And:
        return a & b, true
    case .Bit_Or:
        return a | b, true
    case .Bit_Xor:
        return a ~ b, true
    case .Bit_And_Not:
        return a &~ b, true
    case .Shl:
        if b < 0 || b > 100 {
            return 0, false
        }
        return a << u32(b), true
    case .Shr:
        if b < 0 || b > 126 {
            return 0, false
        }
        return a >> u32(b), true
    case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .And, .Or:
    }
    return 0, false
}

compare_values :: proc(op: Binary_Op, a, b: i128) -> bool {
    #partial switch op {
    case .Eq: return a == b
    case .Ne: return a != b
    case .Lt: return a < b
    case .Le: return a <= b
    case .Gt: return a > b
    case .Ge: return a >= b
    }
    return false
}

build_binary :: proc(c: ^Ctx, op: Binary_Op, l_in, r_in: ^Expr, sp: Source_Span, hint: Type) -> ^Expr {
    l, r := l_in, r_in
    if is_invalid(l) || is_invalid(r) {
        return invalid_expr(c, sp)
    }
    if op == .Shl || op == .Shr {
        return build_shift(c, op, l, r, sp, hint)
    }
    if is_untyped(l) && is_untyped(r) {
        a, b := untyped_value(l), untyped_value(r)
        #partial switch op {
        case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
            return new_expr(c, sp, type_bool(), Bool_Lit{compare_values(op, a, b)})
        case .And, .Or:
            diag(c, .E_TYPE_MISMATCH, sp, "logical operators need bool operands")
            return invalid_expr(c, sp)
        }
        v, ok := fold_untyped(op, a, b)
        if !ok {
            diag(c, .E_CONST_RANGE, sp, "constant expression cannot be evaluated (division by zero or too large)")
            return invalid_expr(c, sp)
        }
        return make_untyped(c, sp, v)
    }
    if is_untyped(l) {
        l = coerce(c, l, r.type)
    } else if is_untyped(r) {
        r = coerce(c, r, l.type)
    }
    if is_invalid(l) || is_invalid(r) {
        return invalid_expr(c, sp)
    }
    if !types_equal(l.type, r.type) {
        diag(c, .E_TYPE_MISMATCH, sp, "mismatched operand types %s and %s", type_string(l.type), type_string(r.type))
        return invalid_expr(c, sp)
    }
    t := l.type
    switch op {
    case .Add, .Sub, .Mul, .Div, .Rem, .Bit_And, .Bit_Or, .Bit_Xor, .Bit_And_Not:
        if t.kind != .Int {
            diag(c, .E_TYPE_MISMATCH, sp, "arithmetic needs integer operands, found %s", type_string(t))
            return invalid_expr(c, sp)
        }
        b := Binary{op = op, left = l, right = r}
        if op == .Add || op == .Sub || op == .Mul {
            b.mode = mode_now(c)
        }
        if op == .Div || op == .Rem {
            b.guards = {.Div_By_Zero}
            if int_signed(t.int_kind) {
                b.guards += {.Div_Overflow}
            }
        }
        return new_expr(c, sp, t, b)
    case .Lt, .Le, .Gt, .Ge:
        if t.kind != .Int {
            diag(c, .E_TYPE_MISMATCH, sp, "ordering needs integer operands, found %s", type_string(t))
            return invalid_expr(c, sp)
        }
        return new_expr(c, sp, type_bool(), Binary{op = op, left = l, right = r})
    case .Eq, .Ne:
        if t.kind == .Array || t.kind == .Slice {
            diag(c, .E_TYPE_MISMATCH, sp, "array and slice comparison is not supported; compare elements")
            return invalid_expr(c, sp)
        }
        if t.kind == .Struct {
            diag(c, .E_TYPE_MISMATCH, sp, "struct comparison is not supported; compare fields")
            return invalid_expr(c, sp)
        }
        return new_expr(c, sp, type_bool(), Binary{op = op, left = l, right = r})
    case .And, .Or:
        if t.kind != .Bool {
            diag(c, .E_TYPE_MISMATCH, sp, "logical operators need bool operands, found %s", type_string(t))
            return invalid_expr(c, sp)
        }
        return new_expr(c, sp, type_bool(), Binary{op = op, left = l, right = r})
    case .Shl, .Shr:
    }
    return invalid_expr(c, sp)
}

build_shift :: proc(c: ^Ctx, op: Binary_Op, l_in, r_in: ^Expr, sp: Source_Span, hint: Type) -> ^Expr {
    l, r := l_in, r_in
    if is_untyped(l) && is_untyped(r) {
        v, ok := fold_untyped(op, untyped_value(l), untyped_value(r))
        if !ok {
            diag(c, .E_CONST_RANGE, sp, "constant shift is out of range")
            return invalid_expr(c, sp)
        }
        return make_untyped(c, sp, v)
    }
    if is_untyped(l) {
        if hint.kind != .Int {
            diag(c, .E_INFERRED_INT, l.span, "the shifted constant needs a fixed-width type from its context")
            return invalid_expr(c, sp)
        }
        l = coerce(c, l, hint)
    }
    if is_untyped(r) {
        r = coerce(c, r, l.type)
    }
    if is_invalid(l) || is_invalid(r) {
        return invalid_expr(c, sp)
    }
    if l.type.kind != .Int || r.type.kind != .Int {
        diag(c, .E_TYPE_MISMATCH, sp, "shifts need integer operands")
        return invalid_expr(c, sp)
    }
    return new_expr(c, sp, l.type, Binary{op = op, left = l, right = r, guards = {.Shift_Range}})
}

lower_cast :: proc(c: ^Ctx, target: Type, operand: ^ast.Expr, sp: Source_Span) -> ^Expr {
    if target.kind != .Int {
        diag(c, .E_TYPE_MISMATCH, sp, "only conversions to fixed-width integer types are supported")
        return invalid_expr(c, sp)
    }
    if c.advanced {
        if arg, is_len := len_call_arg(c, operand); is_len {
            return lower_len(c, target, arg, sp)
        }
    }
    v := lower_expr(c, operand, Type{})
    if is_invalid(v) {
        return v
    }
    if is_untyped(v) {
        return coerce(c, v, target)
    }
    if v.type.kind == .Int || v.type.kind == .Enum {
        return new_expr(c, sp, target, Cast{v})
    }
    diag(c, .E_TYPE_MISMATCH, sp, "cannot convert %s to %s", type_string(v.type), type_string(target))
    return invalid_expr(c, sp)
}

HEAP_NAMES :: []string{
    "new", "make", "delete", "free", "append", "inject_at", "assign_at", "resize", "reserve", "clear", "pop",
    "ordered_remove", "unordered_remove", "make_slice", "make_dynamic_array", "make_map", "new_clone", "alloc",
    "append_elem", "append_elems", "append_string", "shrink", "clear_dynamic_array", "delete_slice", "delete_map",
    "delete_string", "delete_dynamic_array", "make_aligned", "map_insert", "non_zero_append",
}

lower_call :: proc(c: ^Ctx, ce: ^ast.Call_Expr, hint: Type, sp: Source_Span) -> ^Expr {
    callee := ast.unparen_expr(ce.expr)
    id, is_id := callee.derived_expr.(^ast.Ident)
    if !is_id {
        if c.advanced && is_spec_call(c, ce) {
            diag(c, .E_SPEC_PLACEMENT, sp,
                "spec annotations are only allowed as the leading statements of a `for` loop body or a procedure body")
            return invalid_expr(c, sp)
        }
        diag(c, .E_UNKNOWN_CALL, sp, "only direct calls of procedures in this package are supported")
        return invalid_expr(c, sp)
    }
    if ce.ellipsis.text != "" {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "spreading arguments is not supported")
        return invalid_expr(c, sp)
    }
    name := intern(c, id.name)
    if c.subst != nil {
        // `T(x)` where T is bound to an integer type
        if item, found := subst_find(c.subst, name); found && item.bound && item.arg.is_type {
            if item.arg.type.kind != .Int || len(ce.args) != 1 {
                diag(c, .E_TYPE_MISMATCH, sp, "'%s' (%s) is not a conversion to a fixed-width integer", name, type_string(item.arg.type))
                return invalid_expr(c, sp)
            }
            return lower_cast(c, item.arg.type, ce.args[0], sp)
        }
    }
    if entry, found := c.by_name[name]; found && entry.kind == .Generic_Proc {
        inst, fce := instantiate_call(c, entry, ce, sp)
        if inst == nil {
            return invalid_expr(c, sp)
        }
        return lower_pure_call(c, fce, inst, sp)
    }
    if entry, found := c.by_name[name]; found && entry.kind == .Proc {
        return lower_pure_call(c, ce, entry, sp)
    }
    if k, is_int := int_kind_from_name(id.name); is_int {
        if len(ce.args) != 1 {
            diag(c, .E_ARITY, sp, "a conversion takes exactly one argument")
            return invalid_expr(c, sp)
        }
        return lower_cast(c, type_int(k), ce.args[0], sp)
    }
    if c.advanced && id.name == "len" {
        diag(c, .E_PLATFORM_INT, sp,
            "`len` returns the platform-dependent `int`; write an explicit conversion such as u32(len(xs))")
        return invalid_expr(c, sp)
    }
    if c.advanced && (id.name == "min" || id.name == "max") && len(ce.args) == 1 {
        // `max(u32)` / `min(i16)`: the extreme value of a fixed-width integer type
        if tid, is_type_id := ast.unparen_expr(ce.args[0]).derived_expr.(^ast.Ident); is_type_id {
            if _, shadowed := c.by_name[intern(c, tid.name)]; !shadowed {
                if k, is_int := int_kind_from_name(tid.name); is_int {
                    v := int_max(k) if id.name == "max" else int_min(k)
                    return new_expr(c, sp, type_int(k), Int_Lit{v})
                }
            }
        }
    }
    switch id.name {
    case "min":
        return lower_builtin(c, ce, .Min, 2, hint, sp)
    case "max":
        return lower_builtin(c, ce, .Max, 2, hint, sp)
    case "clamp":
        return lower_builtin(c, ce, .Clamp, 3, hint, sp)
    }
    for h in HEAP_NAMES {
        if h == id.name {
            diag(c, .E_HEAP_ALLOC, sp, "heap allocation and container mutation (`%s`) are not supported", id.name)
            return invalid_expr(c, sp)
        }
    }
    diag(c, .E_UNKNOWN_CALL, sp, "call of '%s' is not supported: it is neither a procedure of this package nor min/max/clamp nor an integer conversion", id.name)
    return invalid_expr(c, sp)
}

lower_args :: proc(c: ^Ctx, args: []^ast.Expr, pd: ^Proc_Decl, call: ^ast.Node) -> (out: []^Expr, ok: bool) {
    if len(args) != pd.param_count {
        diag_node(c, .E_ARITY, call, "'%s' takes %d value argument(s), found %d", pd.name, pd.param_count, len(args))
        return nil, false
    }
    err: runtime.Allocator_Error
    out, err = make([]^Expr, len(args))
    if err != nil {
        c.m.rejected = true
        return nil, false
    }
    ok = true
    for a, i in args {
        if _, named := a.derived_expr.(^ast.Field_Value); named {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, a, "named arguments are not supported")
            ok = false
            continue
        }
        pt := pd.locals[i].type
        v := coerce(c, lower_expr(c, a, pt), pt)
        if is_invalid(v) {
            ok = false
        }
        out[i] = v
    }
    return out, ok
}

record_callee :: proc(c: ^Ctx, name: string, sp: Source_Span) {
    if c.fn != nil {
        append(&c.m.procs[c.fn.pi].callees, Call_Site{name, sp})
    }
}

lower_pure_call :: proc(c: ^Ctx, ce: ^ast.Call_Expr, entry: ^Entry, sp: Source_Span) -> ^Expr {
    if entry.failed || entry.proc_index < 0 {
        return invalid_expr(c, sp)
    }
    pd := &c.m.procs[entry.proc_index]
    if pd.kind == .State_Update {
        diag(c, .E_STATE_CALL_POSITION, sp,
            "state-update procedure '%s' may only be called as a statement, `x := call(s, ...)`, `x = call(s, ...)` or `return call(s, ...)`", pd.name)
        return invalid_expr(c, sp)
    }
    if has_mut_ptr(pd) {
        diag(c, .E_STATE_CALL_POSITION, sp,
            "'%s' takes a pointer parameter and may only be called as a statement, `x := call(..)`, `x = call(..)`, `_ = call(..)`, `return call(..)` or as an `if` condition", pd.name)
        return invalid_expr(c, sp)
    }
    args, ok := lower_args(c, ce.args, pd, ce)
    if !ok {
        return invalid_expr(c, sp)
    }
    if !pd.has_result {
        diag(c, .E_TYPE_MISMATCH, sp, "'%s' has no result", pd.name)
        return invalid_expr(c, sp)
    }
    record_callee(c, pd.name, sp)
    return new_expr(c, sp, pd.result, Call{pd.name, args})
}

lower_builtin :: proc(c: ^Ctx, ce: ^ast.Call_Expr, which: Builtin, arity: int, hint: Type, sp: Source_Span) -> ^Expr {
    if len(ce.args) != arity {
        diag(c, .E_ARITY, sp, "this builtin takes exactly %d arguments", arity)
        return invalid_expr(c, sp)
    }
    vals, vals_err := make([]^Expr, arity)
    if vals_err != nil {
        return refused_expr(c, sp)
    }
    t := Type{}
    for a, i in ce.args {
        vals[i] = lower_expr(c, a, hint)
        if is_invalid(vals[i]) {
            return invalid_expr(c, sp)
        }
        if !is_untyped(vals[i]) && t.kind == .Invalid {
            t = vals[i].type
        }
    }
    if t.kind == .Invalid {
        // all constant: fold
        a, b := untyped_value(vals[0]), untyped_value(vals[1])
        switch which {
        case .Min:   return make_untyped(c, sp, min(a, b))
        case .Max:   return make_untyped(c, sp, max(a, b))
        case .Clamp:
            // Odin folds a constant clamp as `x < lo ? lo : x > hi ? hi : x`
            // (differs from min(max(x, lo), hi) when lo > hi)
            hi := untyped_value(vals[2])
            r := a
            if a < b {
                r = b
            } else if a > hi {
                r = hi
            }
            return make_untyped(c, sp, r)
        }
    }
    if t.kind != .Int {
        diag(c, .E_TYPE_MISMATCH, sp, "min/max/clamp need integer arguments")
        return invalid_expr(c, sp)
    }
    for i in 0 ..< arity {
        vals[i] = coerce(c, vals[i], t)
        if is_invalid(vals[i]) {
            return invalid_expr(c, sp)
        }
    }
    if which == .Clamp && is_const_expr(vals[0]) && is_const_expr(vals[1]) && is_const_expr(vals[2]) {
        // Odin folds an all-constant clamp as `x < lo ? lo : x > hi ? hi : x`,
        // the evaluator computes min(max(x, lo), hi): they differ when lo > hi.
        lo, lf := eval_const_expr(c.m, vals[1])
        hi, hf := eval_const_expr(c.m, vals[2])
        if lf.kind == .None && hf.kind == .None && lo.i > hi.i {
            diag(c, .E_CONST_RANGE, sp, "constant clamp with lo > hi is not supported (Odin folds it differently from the runtime clamp)")
            return invalid_expr(c, sp)
        }
    }
    return new_expr(c, sp, t, Builtin_Call{which, vals})
}

lower_comp_lit :: proc(c: ^Ctx, n: ^ast.Comp_Lit, hint: Type, sp: Source_Span) -> ^Expr {
    t := hint
    if n.type != nil {
        rt, ok := resolve_type(c, n.type, .Local)
        if !ok {
            return invalid_expr(c, sp)
        }
        t = rt
    }
    if t.kind == .Array && c.advanced {
        return lower_array_lit(c, n, t, sp)
    }
    if t.kind != .Struct {
        diag(c, .E_TYPE_MISMATCH, sp, "a composite literal needs a struct type")
        return invalid_expr(c, sp)
    }
    sd := find_struct(c.m, t.name)
    vals, vals_err := make([]^Expr, len(sd.fields))
    src_order, order_err := make([dynamic]int, 0, len(sd.fields))
    if vals_err != nil || order_err != nil {
        return refused_expr(c, sp)
    }
    ok := true
    for el, i in n.elems {
        idx := i
        value_node := el
        if fv, named := el.derived_expr.(^ast.Field_Value); named {
            fid, is_id := fv.field.derived_expr.(^ast.Ident)
            if !is_id {
                diag_node(c, .E_UNSUPPORTED_SYNTAX, el, "unsupported field designator")
                ok = false
                continue
            }
            idx = struct_field_index(sd, fid.name)
            if idx < 0 {
                diag_node(c, .E_UNKNOWN_FIELD, fv.field, "struct '%s' has no field '%s'", sd.name, fid.name)
                ok = false
                continue
            }
            value_node = fv.value
        } else if i >= len(sd.fields) {
            diag_node(c, .E_ARITY, el, "too many values for struct '%s'", sd.name)
            ok = false
            continue
        }
        if vals[idx] != nil {
            diag_node(c, .E_DUPLICATE_DECL, el, "field '%s' is initialised twice", sd.fields[idx].name)
            ok = false
            continue
        }
        ft := sd.fields[idx].type
        v := coerce(c, lower_expr(c, value_node, ft), ft)
        if is_invalid(v) {
            ok = false
        }
        vals[idx] = v
        append(&src_order, idx)
    }
    if !ok {
        return invalid_expr(c, sp)
    }
    // Odin evaluates the values in source order; the IR keeps declaration order plus the evaluation order when it differs
    order: []int
    in_decl_order := true
    for k in 1 ..< len(src_order) {
        in_decl_order &&= src_order[k - 1] < src_order[k]
    }
    if !in_decl_order {
        ord := make([dynamic]int, 0, len(sd.fields))
        append(&ord, ..src_order[:])
        for i in 0 ..< len(sd.fields) {
            if vals[i] == nil {
                append(&ord, i)
            }
        }
        order = ord[:]
    }
    fields, fields_err := make([]Field_Init, len(sd.fields))
    if fields_err != nil {
        return refused_expr(c, sp)
    }
    for f, i in sd.fields {
        v := vals[i]
        if v == nil {
            v = zero_value(c, f.type, sp)
            if is_invalid(v) {
                return v
            }
        }
        fields[i] = Field_Init{f.name, v}
    }
    return new_expr(c, sp, t, Struct_Lit{fields, order})
}

// ---------------------------------------------------------------- statements

lower_proc_body :: proc(c: ^Ctx, e: ^Entry) {
    pl := ast.unparen_expr(e.vd.values[0]).derived_expr.(^ast.Proc_Lit)
    pd := &c.m.procs[e.proc_index]
    fn, ferr := new(Fn)
    if ferr != nil {
        c.m.rejected = true
        return
    }
    fn.pi = e.proc_index
    fn.mode = pd.mode
    fn.state_name = pd.state_name
    if _, err := append(&fn.scopes, make(map[string]int)); err != nil {
        c.m.rejected = true
        return
    }
    fn.ptrs = make(map[int]bool)
    // A lost name or pointer mark would change how the body resolves: check each insertion.
    for i in 0 ..< pd.param_count {
        l := pd.locals[i]
        if l.name != "_" {
            fn.scopes[0][l.name] = l.id
            if l.name not_in fn.scopes[0] {
                c.m.rejected = true
                return
            }
        }
        if i < len(pd.param_modes) && pd.param_modes[i] == .Mut_Ptr {
            fn.ptrs[i] = true
            if i not_in fn.ptrs {
                c.m.rejected = true
                return
            }
        }
    }
    if pd.kind == .State_Update {
        fn.scopes[0][pd.state_name] = STATE_SLOT
        if pd.state_name not_in fn.scopes[0] {
            c.m.rejected = true
            return
        }
    }
    c.fn = fn
    defer c.fn = nil

    body_block, is_block := pl.body.derived_stmt.(^ast.Block_Stmt)
    if !is_block {
        diag_node(c, .E_UNSUPPORTED_SYNTAX, pl.body, "unsupported procedure body")
        return
    }
    out: [dynamic]^Stmt
    errors_before := len(c.m.diags)
    suppressed_before := c.suppressed
    stmts := body_block.stmts
    if c.advanced {
        // leading `spec.decreases(m)` / `spec.bound(D)`: the measure of a recursive procedure
        rest, h := parse_loop_header(c, stmts, true, false)
        pd.decreases = h.decreases
        pd.rec_bound = h.bound
        pd.spec_span = h.measure_span
        stmts = rest
    }
    lower_stmts(c, stmts, &out)
    pd.body = out[:]
    // after another error in the body a statement may be missing; do not pile on
    if pd.has_result && len(c.m.diags) == errors_before && c.suppressed == suppressed_before && !stmts_always_return(pd.body) {
        diag_node(c, .E_MISSING_RETURN, e.vd.names[0], "procedure '%s' does not return a value on every path", pd.name)
    }
}

lower_stmts :: proc(c: ^Ctx, stmts: []^ast.Stmt, out: ^[dynamic]^Stmt) {
    for s in stmts {
        lower_stmt(c, s, out)
    }
}

lower_scoped :: proc(c: ^Ctx, s: ^ast.Stmt) -> []^Stmt {
    out: [dynamic]^Stmt
    if !push_scope(c) {
        return nil
    }
    defer pop_scope(c)
    if blk, ok := s.derived_stmt.(^ast.Block_Stmt); ok {
        lower_stmts(c, blk.stmts, &out)
    } else {
        lower_stmt(c, s, &out)
    }
    return out[:]
}

// False: the statement could not be built. The module is rejected, and nothing that depends on the
// statement may be emitted.
push_stmt :: proc(c: ^Ctx, out: ^[dynamic]^Stmt, span: Source_Span, node: Stmt_Node) -> bool {
    s, err := new(Stmt)
    if err == nil {
        s^ = {span, node}
        _, err = append(out, s)
    }
    if err != nil {
        c.m.rejected = true
        return false
    }
    return true
}

// Resolve `call(s, ...)` where call is a valid State_Update procedure.
update_call_of :: proc(c: ^Ctx, e: ^ast.Expr) -> (ce: ^ast.Call_Expr, entry: ^Entry, ok: bool) {
    x := ast.unparen_expr(e)
    call, is_call := x.derived_expr.(^ast.Call_Expr)
    if !is_call {
        return nil, nil, false
    }
    id, is_id := ast.unparen_expr(call.expr).derived_expr.(^ast.Ident)
    if !is_id {
        return nil, nil, false
    }
    ent, found := c.by_name[intern(c, id.name)]
    if found && ent.kind == .Generic_Proc {
        // a generic state-update procedure: instantiate, then continue as for an ordinary one
        if ent.failed || !generic_has_ptr(ent) {
            return nil, nil, false
        }
        inst, fce := instantiate_call(c, ent, call, node_span(c, call))
        if inst == nil {
            return nil, nil, false
        }
        return fce, inst, true
    }
    if !found || ent.kind != .Proc || ent.failed || ent.proc_index < 0 {
        return nil, nil, false
    }
    if cpd := &c.m.procs[ent.proc_index]; cpd.kind != .State_Update && !(c.advanced && has_mut_ptr(cpd)) {
        return nil, nil, false
    }
    return call, ent, true
}

// Is `e` an addressable path rooted at the state pointer (`s^`, `s.f`, `s.f.g`)?
// Odin may pass such a struct by reference, so the callee would see its own
// writes to the state through the parameter; the IR passes a copy.
rooted_at_state :: proc(c: ^Ctx, e: ^ast.Expr) -> bool {
    x := ast.unparen_expr(e)
    for {
        #partial switch n in x.derived_expr {
        case ^ast.Deref_Expr:
            x = ast.unparen_expr(n.expr)
        case ^ast.Selector_Expr:
            x = ast.unparen_expr(n.expr)
        case ^ast.Index_Expr:
            x = ast.unparen_expr(n.expr)
        case ^ast.Slice_Expr:
            x = ast.unparen_expr(n.expr)
        case ^ast.Ident:
            return is_state_ident(c, n)
        case:
            return false
        }
    }
}

// (lower_update_args and emit_update_call: borrow_lower.odin)

lower_update_call :: proc(c: ^Ctx, ce: ^ast.Call_Expr, entry: ^Entry, dest: int, out: ^[dynamic]^Stmt) {
    args, ok := lower_update_args(c, ce, entry)
    if ok {
        emit_update_call(c, ce, entry, args, dest, out)
    }
}

lower_stmt :: proc(c: ^Ctx, s: ^ast.Stmt, out: ^[dynamic]^Stmt) {
    if c.m.refused {
        return
    }
    sp := node_span(c, s)
    switch n in s.derived_stmt {
    case ^ast.Empty_Stmt:
    case ^ast.Value_Decl:
        lower_local_decl(c, n, out, sp)
    case ^ast.Assign_Stmt:
        lower_assign(c, n, out, sp)
    case ^ast.If_Stmt:
        if n.init != nil || n.label != nil {
            diag(c, .E_UNSUPPORTED_SYNTAX, sp, "if with an init statement or label is not supported")
            return
        }
        if c.advanced && lower_if_stateful_cond(c, n, out, sp) {
            return
        }
        cond := lower_expr(c, n.cond, type_bool())
        if !is_invalid(cond) && cond.type.kind != .Bool {
            diag(c, .E_TYPE_MISMATCH, cond.span, "an `if` condition must be bool, found %s", type_string(cond.type))
        }
        then_body := lower_scoped(c, n.body)
        else_body: []^Stmt
        if n.else_stmt != nil {
            else_body = lower_scoped(c, n.else_stmt)
        }
        if !is_invalid(cond) {
            push_stmt(c, out, sp, If_Stmt{cond, then_body, else_body})
        }
    case ^ast.Switch_Stmt:
        lower_switch(c, n, out, sp)
    case ^ast.Return_Stmt:
        lower_return(c, n, out, sp)
    case ^ast.Expr_Stmt:
        if ce, entry, isup := update_call_of(c, n.expr); isup {
            lower_update_call(c, ce, entry, -1, out)
            return
        }
        if c.advanced && lower_call_stmt(c, n.expr, out, sp) {
            return
        }
        before := len(c.m.diags)
        _ = lower_expr(c, n.expr, Type{})
        if len(c.m.diags) == before {
            diag(c, .E_UNSUPPORTED_SYNTAX, sp, "this expression statement has no effect in the verified fragment")
        }
    case ^ast.Block_Stmt:
        body := lower_scoped(c, s)
        push_stmt(c, out, sp, Block{body})
    case ^ast.For_Stmt:
        if c.advanced {
            lower_for(c, n, out, sp)
            return
        }
        diag(c, .E_LOOP, sp, "loops are not supported (no unbounded iteration in the verified fragment)")
    case ^ast.Range_Stmt:
        if c.advanced {
            lower_range(c, n, out, sp)
            return
        }
        diag(c, .E_LOOP, sp, "loops are not supported (no unbounded iteration in the verified fragment)")
    case ^ast.Unroll_Range_Stmt:
        diag(c, .E_LOOP, sp, "loops are not supported (no unbounded iteration in the verified fragment)")
    case ^ast.Defer_Stmt:
        diag(c, .E_DEFER, sp, "`defer` is not supported")
    case ^ast.Using_Stmt:
        diag(c, .E_USING, sp, "`using` is not supported")
    case ^ast.When_Stmt:
        diag(c, .E_WHEN, sp, "`when` is not supported")
    case ^ast.Branch_Stmt:
        if c.advanced {
            lower_branch(c, n, out, sp)
            return
        }
        diag(c, .E_BRANCH, sp, "`%s` is not supported (switch cases do not fall through; loops have no break/continue)", n.tok.text)
    case ^ast.Type_Switch_Stmt:
        diag(c, .E_UNION, sp, "type switches (unions) are not supported")
    case ^ast.Import_Decl:
        diag(c, .E_IMPORT, sp, "imports are not supported")
    case ^ast.Foreign_Import_Decl, ^ast.Foreign_Block_Decl:
        diag(c, .E_FOREIGN, sp, "foreign declarations are not supported")
    case ^ast.Bad_Stmt, ^ast.Tag_Stmt, ^ast.Case_Clause, ^ast.Bad_Decl, ^ast.Package_Decl, ^ast.Asm_Spec, ^ast.Asm_Clobber,
         ^ast.Asm_Instruction, ^ast.Asm_Label_Decl, ^ast.Asm_Directive:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported statement")
    case:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported statement")
    }
}

lower_local_decl :: proc(c: ^Ctx, n: ^ast.Value_Decl, out: ^[dynamic]^Stmt, sp: Source_Span) {
    if !n.is_mutable {
        if len(n.values) == 1 {
            if _, is_proc := n.values[0].derived_expr.(^ast.Proc_Lit); is_proc {
                diag(c, .E_PROC_VALUE, sp, "nested procedures are not supported")
                return
            }
        }
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "local constants and type declarations are not supported; declare them at package level")
        return
    }
    if n.is_using {
        diag(c, .E_USING, sp, "`using` is not supported")
        return
    }
    if len(n.attributes) > 0 {
        // `@(static)` is hidden state that survives the call; the IR holds an ordinary local
        diag(c, .E_ATTRIBUTE, sp, "attributes on local declarations are not supported (`@(static)` is state that outlives the call)")
        return
    }
    if len(n.names) != 1 || len(n.values) > 1 {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "declare one local per statement")
        return
    }
    if lower_borrow_decl(c, n, out, sp) {
        return
    }
    id, is_id := n.names[0].derived_expr.(^ast.Ident)
    if !is_id || id.name == "_" {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported local name")
        return
    }
    name := intern(c, id.name)
    decl_t := Type{}
    has_type := n.type != nil
    if has_type {
        t, ok := resolve_type(c, n.type, .Decl if c.advanced else .Local)
        if !ok {
            declare_local(c, n.names[0], name, Type{})
            return
        }
        decl_t = t
        if t.kind == .Slice {
            if len(n.values) == 0 {
                diag(c, .E_BORROW_UNINIT, sp, "a slice local must be initialised; slice locals are not supported yet")
            } else {
                diag(c, .E_SLICE, sp, "slice locals (views) are not supported: pass the slice to a procedure or copy the array")
            }
            declare_local(c, n.names[0], name, Type{})
            return
        }
    }
    if len(n.values) == 0 {
        init := zero_value(c, decl_t, sp)
        if is_invalid(init) {
            declare_local(c, n.names[0], name, Type{})
            return
        }
        if local, ok := declare_local(c, n.names[0], name, decl_t); ok {
            push_stmt(c, out, sp, Local_Decl{local, init})
        }
        return
    }
    if ce, entry, isup := update_call_of(c, n.values[0]); isup {
        pd := &c.m.procs[entry.proc_index]
        t := decl_t
        if !pd.has_result {
            diag(c, .E_TYPE_MISMATCH, sp, "'%s' has no result", pd.name)
            declare_local(c, n.names[0], name, Type{})
            return
        }
        if !has_type {
            t = pd.result
        } else if !types_equal(t, pd.result) {
            diag(c, .E_TYPE_MISMATCH, sp, "expected %s, found %s", type_string(t), type_string(pd.result))
            declare_local(c, n.names[0], name, Type{})
            return
        }
        // arguments first: they must not see the local being declared
        args, args_ok := lower_update_args(c, ce, entry)
        local, declared := declare_local(c, n.names[0], name, t)
        if args_ok && declared {
            emit_update_call(c, ce, entry, args, local, out)
        }
        return
    }
    init := lower_expr(c, n.values[0], decl_t)
    if has_type {
        init = coerce(c, init, decl_t)
    } else if is_untyped(init) {
        diag(c, .E_INFERRED_INT, init.span,
            "`%s := <constant>` infers the platform-dependent type `int`; write `%s: <fixed-width type> = ...`", name, name)
        init = invalid_expr(c, init.span)
    }
    if is_invalid(init) {
        declare_local(c, n.names[0], name, Type{})
        return
    }
    if init.type.kind == .Slice {
        diag(c, .E_SLICE, sp, "slice locals (views) are not supported: pass the slice to a procedure or copy the array")
        declare_local(c, n.names[0], name, Type{})
        return
    }
    if local, ok := declare_local(c, n.names[0], name, init.type); ok {
        push_stmt(c, out, sp, Local_Decl{local, init})
    }
}

place_read :: proc(c: ^Ctx, p: Place, sp: Source_Span) -> ^Expr {
    base: ^Expr
    t: Type
    switch p.root {
    case .Local:
        l := c.m.procs[c.fn.pi].locals[p.local]
        base = new_expr(c, sp, l.type, Local_Ref{p.local, l.name})
        t = l.type
    case .State:
        base = state_expr(c, sp)
        t = base.type
    }
    // A refused expression has no type to step into: hand it on unchanged.
    if is_invalid(base) {
        return base
    }
    for step in p.path {
        switch step.kind {
        case .Field:
            sd := find_struct(c.m, t.name)
            idx := struct_field_index(sd, step.field)
            t = sd.fields[idx].type
            base = new_expr(c, sp, t, Field_Read{base, step.field})
        case .Index:
            t = t.elem^
            base = new_expr(c, sp, t, Index_Read{base, step.index, step.guards})
        }
        if is_invalid(base) {
            return base
        }
    }
    return base
}

lower_place :: proc(c: ^Ctx, e: ^ast.Expr, allow_ptr := false) -> (p: Place, ok: bool) {
    x := ast.unparen_expr(e)
    sp := node_span(c, x)
    #partial switch n in x.derived_expr {
    case ^ast.Ident:
        iname := intern(c, n.name)
        id, found := lookup_local(c.fn, iname)
        if !found {
            diag(c, .E_UNKNOWN_IDENT, sp, "unknown assignment target '%s'", iname)
            return {}, false
        }
        if id == STATE_SLOT {
            diag(c, .E_STATE_ALIAS, sp, "the state pointer itself cannot be assigned; assign `%s^` or its fields", iname)
            return {}, false
        }
        l := c.m.procs[c.fn.pi].locals[id]
        if l.type.kind == .Invalid {
            return {}, false
        }
        if c.fn.ptrs[id] && !allow_ptr {
            diag(c, .E_RAW_POINTER, sp, "the address of a pointer ('%s') is not supported (no pointers to pointers)", iname)
            return {}, false
        }
        return Place{root = .Local, local = id, type = l.type}, true
    case ^ast.Deref_Expr:
        if is_state_ident(c, n.expr) {
            return Place{root = .State, type = Type{kind = .Struct, name = c.m.procs[c.fn.pi].state_type}}, true
        }
        if pid, is_ptr := ptr_local_ident(c, n.expr); is_ptr {
            return Place{root = .Local, local = pid, type = c.m.procs[c.fn.pi].locals[pid].type}, true
        }
        if c.advanced && failed_local_ident(c, n.expr) {
            return {}, false
        }
        diag(c, .E_RAW_POINTER, sp, "only `s^` of the state parameter or `p^` of a pointer can be dereferenced")
        return {}, false
    case ^ast.Selector_Expr:
        if n.op.kind != .Period {
            diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported selector")
            return {}, false
        }
        base: Place
        if is_state_ident(c, n.expr) {
            base = Place{root = .State, type = Type{kind = .Struct, name = c.m.procs[c.fn.pi].state_type}}
        } else {
            b, bok := lower_place(c, n.expr, true)
            if !bok {
                return {}, false
            }
            base = b
        }
        if base.type.kind != .Struct {
            diag(c, .E_TYPE_MISMATCH, sp, "%s has no fields", type_string(base.type))
            return {}, false
        }
        sd := find_struct(c.m, base.type.name)
        idx := struct_field_index(sd, n.field.name)
        if idx < 0 {
            diag_node(c, .E_UNKNOWN_FIELD, n.field, "struct '%s' has no field '%s'", sd.name, n.field.name)
            return {}, false
        }
        path, perr := make([]Place_Step, len(base.path) + 1)
        if perr != nil {
            c.m.rejected = true
            return {}, false
        }
        copy(path, base.path)
        path[len(base.path)] = Place_Step{kind = .Field, field = sd.fields[idx].name, span = sp}
        return Place{root = base.root, local = base.local, path = path, type = sd.fields[idx].type}, true
    case ^ast.Index_Expr:
        if !c.advanced {
            diag(c, .E_ARRAY, sp, "indexed assignment is not supported")
            return {}, false
        }
        base, bok := lower_place(c, n.expr, true)
        if !bok {
            return {}, false
        }
        if base.type.kind != .Array && base.type.kind != .Slice {
            diag(c, .E_TYPE_MISMATCH, sp, "%s cannot be indexed", type_string(base.type))
            return {}, false
        }
        if base.type.kind == .Slice {
            // Only a slice parameter can be written through: a local view would alias another place.
            if base.root != .Local || len(base.path) != 0 || !c.m.procs[c.fn.pi].locals[base.local].is_param {
                diag(c, .E_SLICE, sp, "writes through a slice are only supported on a slice parameter")
                return {}, false
            }
        }
        index := lower_index_operand(c, n.index)
        if is_invalid(index) {
            return {}, false
        }
        path, perr := make([]Place_Step, len(base.path) + 1)
        if perr != nil {
            c.m.rejected = true
            return {}, false
        }
        copy(path, base.path)
        path[len(base.path)] = Place_Step{kind = .Index, index = index, guards = {.Index_Bounds}, span = sp}
        return Place{root = base.root, local = base.local, path = path, type = base.type.elem^}, true
    case:
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported assignment target")
    }
    return {}, false
}

lower_assign :: proc(c: ^Ctx, n: ^ast.Assign_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) {
    if len(n.lhs) != 1 || len(n.rhs) != 1 {
        if c.advanced && len(n.lhs) > 1 && len(n.rhs) > 1 {
            lower_tuple_assign(c, n, out, sp)
            return
        }
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "tuple assignment is not supported")
        return
    }
    if _, is_ptr := ptr_local_ident(c, n.lhs[0]); is_ptr {
        diag(c, .E_BORROW_REBIND, sp, "a pointer cannot be reassigned or advanced; assign through it (`p^ = ...`)")
        return
    }
    if id, is_id := n.lhs[0].derived_expr.(^ast.Ident); is_id && id.name == "_" {
        if ce, entry, isup := update_call_of(c, n.rhs[0]); c.advanced && isup && n.op.kind == .Eq {
            if !c.m.procs[entry.proc_index].has_result {
                diag(c, .E_TYPE_MISMATCH, sp, "'%s' has no result to discard", c.m.procs[entry.proc_index].name)
                return
            }
            lower_update_call(c, ce, entry, -1, out) // `_ = f(...)`: the result is discarded, the effect stays
            return
        }
        before := len(c.m.diags)
        _ = lower_expr(c, n.rhs[0], Type{})
        if len(c.m.diags) == before {
            diag(c, .E_UNSUPPORTED_SYNTAX, sp, "discarding a value with `_ =` is not supported")
        }
        return
    }
    place, ok := lower_place(c, n.lhs[0])
    if !ok {
        return
    }
    if place.type.kind == .Slice {
        diag(c, .E_SLICE, sp, "a slice variable cannot be reassigned; write through its elements")
        return
    }
    if n.op.kind == .Eq {
        if ce, entry, isup := update_call_of(c, n.rhs[0]); isup {
            pd := &c.m.procs[entry.proc_index]
            if place.root != .Local || len(place.path) != 0 {
                diag(c, .E_STATE_CALL_POSITION, sp, "the result of a state-update call can only be assigned to a plain local")
                return
            }
            if !pd.has_result || !types_equal(place.type, pd.result) {
                diag(c, .E_TYPE_MISMATCH, sp, "expected %s from '%s'", type_string(place.type), pd.name)
                return
            }
            lower_update_call(c, ce, entry, place.local, out)
            return
        }
        v := coerce(c, lower_expr(c, n.rhs[0], place.type), place.type)
        if !is_invalid(v) {
            push_stmt(c, out, sp, Assign{place, v})
        }
        return
    }
    op, op_ok := binary_op_of(n.op.kind)
    if !op_ok {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported assignment operator `%s`", n.op.text)
        return
    }
    // `a[f(x)] op= v` must evaluate the index (and its bounds guard) once.
    hoist_place_indexes(c, &place, out, sp)
    cur := place_read(c, place, node_span(c, n.lhs[0]))
    if is_invalid(cur) {
        return
    }
    rhs_hint := place.type
    if op == .Shl || op == .Shr {
        rhs_hint = Type{}
    }
    r := lower_expr(c, n.rhs[0], rhs_hint)
    // Odin evaluates the operand first and loads the element afterwards: a call in it may write the element (through
    // a slice), so the operand is bound before the element is read
    if !is_invalid(r) && !place_fields_only(place) {
        has_call := false
        walk_expr(r, &has_call, proc(e: ^Expr, data: rawptr) {
            if _, is_call := e.node.(Call); is_call {
                (cast(^bool)data)^ = true
            }
        })
        if has_call {
            pd := &c.m.procs[c.fn.pi]
            tmp := len(pd.locals)
            if _, err := append(&pd.locals, Local{tmp, "_rhs", r.type, false, false}); err != nil {
                c.m.rejected = true
                return
            }
            if !push_stmt(c, out, sp, Local_Decl{tmp, r}) {
                return
            }
            r = new_expr(c, r.span, r.type, Local_Ref{tmp, "_rhs"})
        }
    }
    v := build_binary(c, op, cur, r, sp, place.type)
    if is_invalid(v) {
        return
    }
    if !types_equal(v.type, place.type) {
        diag(c, .E_TYPE_MISMATCH, sp, "expected %s, found %s", type_string(place.type), type_string(v.type))
        return
    }
    push_stmt(c, out, sp, Assign{place, v})
}

lower_return :: proc(c: ^Ctx, n: ^ast.Return_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) {
    pd := &c.m.procs[c.fn.pi]
    if len(n.results) > 1 {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "multiple return values are not supported")
        return
    }
    if !pd.has_result {
        if len(n.results) != 0 {
            diag(c, .E_ARITY, sp, "'%s' has no result", pd.name)
            return
        }
        push_stmt(c, out, sp, Return_Stmt{nil})
        return
    }
    if len(n.results) == 0 {
        diag(c, .E_ARITY, sp, "'%s' must return a %s", pd.name, type_string(pd.result))
        return
    }
    if c.advanced {
        if u, is_u := ast.unparen_expr(n.results[0]).derived_expr.(^ast.Unary_Expr); is_u && u.op.kind == .And {
            diag(c, .E_BORROW_ESCAPE, sp, "a borrow cannot be returned: it would outlive the call")
            return
        }
    }
    if ce, entry, isup := update_call_of(c, n.results[0]); isup {
        cpd := &c.m.procs[entry.proc_index]
        if !cpd.has_result || !types_equal(cpd.result, pd.result) {
            diag(c, .E_TYPE_MISMATCH, sp, "expected %s from '%s'", type_string(pd.result), cpd.name)
            return
        }
        args, args_ok := lower_update_args(c, ce, entry)
        if !args_ok {
            return
        }
        c.fn.tmp_count += 1
        // The temporary has no scope entry: no identifier can resolve to it
        // (`_ret` is also a reserved user name, see is_reserved_name).
        tmp := len(pd.locals)
        if _, err := append(&pd.locals, Local{tmp, "_ret", pd.result, false, false}); err != nil {
            c.m.rejected = true
            return
        }
        if !emit_update_call(c, ce, entry, args, tmp, out) {
            return
        }
        ref := new_expr(c, sp, pd.result, Local_Ref{tmp, "_ret"})
        push_stmt(c, out, sp, Return_Stmt{ref})
        return
    }
    v := coerce(c, lower_expr(c, n.results[0], pd.result), pd.result)
    if !is_invalid(v) {
        push_stmt(c, out, sp, Return_Stmt{v})
    }
}

lower_switch :: proc(c: ^Ctx, n: ^ast.Switch_Stmt, out: ^[dynamic]^Stmt, sp: Source_Span) {
    if n.init != nil || n.label != nil || n.cond == nil {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "switch needs a subject and cannot have an init statement or label")
        return
    }
    subj := lower_expr(c, n.cond, Type{})
    if is_invalid(subj) {
        return
    }
    if subj.type.kind != .Enum && subj.type.kind != .Int {
        diag(c, .E_TYPE_MISMATCH, subj.span, "switch subject must be an enum or fixed-width integer, found %s", type_string(subj.type))
        return
    }
    body, is_block := n.body.derived_stmt.(^ast.Block_Stmt)
    if !is_block {
        diag(c, .E_UNSUPPORTED_SYNTAX, sp, "unsupported switch body")
        return
    }
    cases: [dynamic]Switch_Case
    seen := make(map[i128]bool)
    has_default := false
    ok := true
    for st in body.stmts {
        cc, is_cc := st.derived_stmt.(^ast.Case_Clause)
        if !is_cc {
            diag_node(c, .E_UNSUPPORTED_SYNTAX, st, "unexpected statement in switch body")
            ok = false
            continue
        }
        sc := Switch_Case{span = node_span(c, cc)}
        values: [dynamic]i128
        labels: [dynamic]string
        if len(cc.list) == 0 {
            if has_default {
                diag_node(c, .E_SWITCH_DUPLICATE, cc, "duplicate default case")
                ok = false
            }
            has_default = true
            sc.is_default = true
        }
        for lab in cc.list {
            le := coerce(c, lower_expr(c, lab, subj.type), subj.type)
            if is_invalid(le) {
                ok = false
                continue
            }
            v, vok := const_int_value(c, le)
            if !vok {
                ok = false
                continue
            }
            if seen[v] {
                diag(c, .E_SWITCH_DUPLICATE, le.span, "duplicate case value %v", v)
                ok = false
                continue
            }
            seen[v] = true
            if v not_in seen { // a lost mark would accept a duplicate case
                c.m.rejected = true
                return
            }
            if _, err := append(&values, v); err != nil {
                c.m.rejected = true
                return
            }
            if el, is_enum := le.node.(Enum_Lit); is_enum {
                if _, err := append(&labels, el.member); err != nil {
                    c.m.rejected = true
                    return
                }
            }
        }
        body_out: [dynamic]^Stmt
        if !lower_breakable(c, cc.body, &body_out, false) {
            return
        }
        sc.values = values[:]
        sc.labels = labels[:]
        sc.body = body_out[:]
        if _, err := append(&cases, sc); err != nil {
            c.m.rejected = true
            return
        }
    }
    if !has_default {
        exhaustive := false
        if subj.type.kind == .Enum {
            ed := find_enum(c.m, subj.type.name)
            exhaustive = true
            for mem in ed.members {
                if !seen[mem.value] {
                    exhaustive = false
                    break
                }
            }
        }
        if !exhaustive {
            diag(c, .E_SWITCH_NON_EXHAUSTIVE, sp,
                "switch is not exhaustive: cover every enum member or add a `case:` default (partial switches are rejected)")
            ok = false
        }
    }
    if ok {
        push_stmt(c, out, sp, Switch_Stmt{subj, cases[:]})
    }
}

stmts_always_return :: proc(stmts: []^Stmt) -> bool {
    for s in stmts {
        if stmt_always_returns(s) {
            return true
        }
    }
    return false
}

stmt_always_returns :: proc(s: ^Stmt) -> bool {
    switch n in s.node {
    case Return_Stmt:
        return true
    case If_Stmt:
        return len(n.else_body) > 0 && stmts_always_return(n.then_body) && stmts_always_return(n.else_body)
    case Switch_Stmt:
        if len(n.cases) == 0 {
            return false
        }
        for sc in n.cases {
            if !stmts_always_return(sc.body) {
                return false
            }
        }
        return true
    case Block:
        return stmts_always_return(n.body)
    case Local_Decl, Assign, Update_Call, Call_Stmt, For_Loop_Stmt, Break_Stmt, Continue_Stmt, Borrow_Call, Borrow_Writeback:
        return false
    }
    return false
}
