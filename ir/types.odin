package ir

// raven-ir: source-located, typed verification IR for a strict fragment of Odin.
//
// The IR is produced from real Odin source by `core:odin/parser` (see
// frontend.odin) and consumed by the evaluator (eval.odin), the JSON dump
// (json.odin) and, in later stages, the Quint and Lean extractors.
//
// Semantics in one paragraph (details in eval.odin):
//   * every value is a bool, a fixed-width integer, an enum or a value struct;
//   * integer + - * and unary - are two's complement `.Wrap` by default and
//     fault with `.Overflow` in `.Checked` mode;
//   * / and % fault on a zero divisor and (signed) on MIN / -1;
//   * << and >> fault unless 0 <= shift < width;
//   * a State_Update procedure is the pure transformer
//         (State, args...) -> (State, result?) | Fault
//     and a Fault leaves the caller's state untouched.

import "core:fmt"
import kernel "kernel"
import "core:mem"

Source_Span :: struct {
    file:       string,
    start_line: int,
    start_col:  int,
    end_line:   int,
    end_col:    int,
}

Diag_Code :: enum u8 {
    E_IO,
    E_PARSE,
    E_IMPORT,
    E_FOREIGN,
    E_GLOBAL_VAR,
    E_CONTEXT,
    E_DEFER,
    E_USING,
    E_HEAP_ALLOC,
    E_LOOP,
    E_RECURSION,
    E_PLATFORM_INT,
    E_FLOAT,
    E_STRING,
    E_SLICE,
    E_DYN_ARRAY,
    E_MAP,
    E_ARRAY,
    E_RAW_POINTER,
    E_POINTER_FIELD,
    E_UNION,
    E_ANY,
    E_UNSUPPORTED_TYPE,
    E_MULTI_POINTER,
    E_ADDRESS_OF,
    E_STATE_ALIAS,
    E_STATE_ESCAPE,
    E_STATE_TWICE,
    E_STATE_PARAM_POSITION,
    E_STATE_CALL_POSITION,
    E_SWITCH_NON_EXHAUSTIVE,
    E_SWITCH_DUPLICATE,
    E_NOT_CONST,
    E_UNKNOWN_CALL,
    E_UNKNOWN_IDENT,
    E_UNKNOWN_TYPE,
    E_UNKNOWN_FIELD,
    E_INFERRED_INT,
    E_TYPE_MISMATCH,
    E_CONST_RANGE,
    E_CONST_CYCLE,
    E_ARITY,
    E_MISSING_RETURN,
    E_ENUM_BACKING,
    E_ENUM_ZERO,
    E_ENUM_DUPLICATE,
    E_STRUCT_CYCLE,
    E_DUPLICATE_DECL,
    E_POLYMORPHIC,
    E_PROC_VALUE,
    E_BRANCH,
    E_WHEN,
    E_ATTRIBUTE,
    E_UNSUPPORTED_SYNTAX,
    // additive, advanced fragment (stage 10)
    E_ARRAY_LEN,
    E_SLICE_FIELD,
    E_SLICE_ESCAPE,
    E_BORROW_UNINIT,
    E_ALIAS_OVERLAP,
    E_SPEC_PLACEMENT,
    E_SPEC_INVALID,
    E_LOOP_UNBOUNDED,
    E_LOOP_NO_TERMINATION,
    // additive, advanced fragment (stage 11)
    E_RECURSION_NO_MEASURE,
    E_BRANCH_LABEL,
    E_QUINT_REQUIRES_BOUND, // reserved for the Quint emitter: a dynamic loop / recursive proc without an explicit bound
    E_QUINT_BOUND_TOO_LARGE, // reserved for the Quint emitter
    // additive, advanced fragment (stage 12)
    E_GENERIC_WHERE,
    E_GENERIC_SPEC,
    E_GENERIC_UNINSTANTIATED,
    E_MONO_CYCLE,
    E_MONO_DEPTH,
    E_MONO_COLLISION,
    // additive, advanced fragment (stage 13)
    E_BORROW_CONFLICT,
    E_BORROW_REBIND,
    E_BORROW_ALIAS,
    E_BORROW_ESCAPE,
    E_INTERNAL, // a violated IR invariant found by validate_module
    W_ALWAYS_FAULTS, // warning: a fault site whose literal operand makes it fault every time it is reached
}

Diagnostic :: struct {
    code:    Diag_Code,
    span:    Source_Span,
    message: string,
}

Int_Kind :: enum u8 {
    I8,
    I16,
    I32,
    I64,
    U8,
    U16,
    U32,
    U64,
}

// Widths, bounds and wrapping come from the verified production kernel (ir/kernel).
int_bits :: proc(k: Int_Kind) -> int {
    return int(kernel.int_bits(kernel_kind(k)))
}

int_signed :: proc(k: Int_Kind) -> bool {
    return kernel.int_signed(kernel_kind(k))
}

int_min :: proc(k: Int_Kind) -> i128 {
    return i128(kernel.int_min_s(kernel_kind(k)))
}

int_max :: proc(k: Int_Kind) -> i128 {
    if int_signed(k) {
        return i128(kernel.int_max_s(kernel_kind(k)))
    }
    return i128(kernel.int_mask(kernel_kind(k)))
}

int_name :: proc(k: Int_Kind) -> string {
    switch k {
    case .I8:  return "i8"
    case .I16: return "i16"
    case .I32: return "i32"
    case .I64: return "i64"
    case .U8:  return "u8"
    case .U16: return "u16"
    case .U32: return "u32"
    case .U64: return "u64"
    }
    return "?"
}

int_kind_from_name :: proc(name: string) -> (k: Int_Kind, ok: bool) {
    switch name {
    case "i8":  return .I8, true
    case "i16": return .I16, true
    case "i32": return .I32, true
    case "i64": return .I64, true
    case "u8":  return .U8, true
    case "u16": return .U16, true
    case "u32": return .U32, true
    case "u64": return .U64, true
    }
    return .I8, false
}

// Wrap a mathematical integer into the two's complement range of k.
// Only the low 64 bits of v matter (every width divides 64).
wrap_to :: proc(k: Int_Kind, v: i128) -> i128 {
    if int_signed(k) {
        return i128(kernel.wrap_s(kernel_kind(k), i64(v)))
    }
    return i128(kernel.wrap_u(kernel_kind(k), u64(v)))
}

in_range :: proc(k: Int_Kind, v: i128) -> bool {
    return v >= int_min(k) && v <= int_max(k)
}

// Untyped_Int only exists inside the frontend; a finished module never has it.
Type_Kind :: enum u8 {
    Invalid,
    Bool,
    Int,
    Enum,
    Struct,
    Untyped_Int,
    Array, // [N]T value array, 1 <= N <= MAX_STATIC_ARRAY_LEN (advanced fragment)
    Slice, // []T borrowed view; only a parameter or a transient expression (advanced fragment)
}

MAX_STATIC_ARRAY_LEN :: 256

Type :: struct {
    kind:      Type_Kind,
    int_kind:  Int_Kind, // Int
    name:      string,   // Enum, Struct
    elem:      ^Type,    // Array, Slice
    array_len: int,      // Array (> 0)
}

// Not ok, and the Invalid type, when the element cannot be stored.
type_array :: proc(elem: Type, n: int, allocator := context.allocator) -> (t: Type, ok: bool) #optional_ok {
    e, err := new(Type, allocator)
    if err != nil {
        return {}, false
    }
    e^ = elem
    return Type{kind = .Array, elem = e, array_len = n}, true
}

type_slice :: proc(elem: Type, allocator := context.allocator) -> (t: Type, ok: bool) #optional_ok {
    e, err := new(Type, allocator)
    if err != nil {
        return {}, false
    }
    e^ = elem
    return Type{kind = .Slice, elem = e}, true
}

type_bool :: proc() -> Type {
    return Type{kind = .Bool}
}

type_int :: proc(k: Int_Kind) -> Type {
    return Type{kind = .Int, int_kind = k}
}

types_equal :: proc(a, b: Type) -> bool {
    if a.kind != b.kind {
        return false
    }
    #partial switch a.kind {
    case .Int:            return a.int_kind == b.int_kind
    case .Enum, .Struct:  return a.name == b.name
    case .Array:          return a.array_len == b.array_len && types_equal(a.elem^, b.elem^)
    case .Slice:          return types_equal(a.elem^, b.elem^)
    }
    return true
}

type_string :: proc(t: Type) -> string {
    switch t.kind {
    case .Invalid:      return "<invalid>"
    case .Bool:         return "bool"
    case .Int:          return int_name(t.int_kind)
    case .Enum:         return t.name
    case .Struct:       return t.name
    case .Untyped_Int:  return "untyped integer"
    case .Array:        return fmt.tprintf("[%d]%s", t.array_len, type_string(t.elem^))
    case .Slice:        return fmt.tprintf("[]%s", type_string(t.elem^))
    }
    return "?"
}

Overflow_Mode :: enum u8 {
    Wrap,
    Checked,
}

Guard :: enum u8 {
    Div_By_Zero, // divisor != 0
    Div_Overflow, // !(lhs == MIN && rhs == -1), signed only
    Shift_Range, // 0 <= shift < width
    Index_Bounds, // 0 <= index < len
    Slice_Bounds, // 0 <= lo <= hi <= len
    Len_Range, // len <= max of the target integer type
}

Guards :: bit_set[Guard;u16]

Unary_Op :: enum u8 {
    Neg,
    Not,
    Bit_Not,
}

Binary_Op :: enum u8 {
    Add,
    Sub,
    Mul,
    Div,
    Rem,
    Bit_And,
    Bit_Or,
    Bit_Xor,
    Bit_And_Not,
    Shl,
    Shr,
    Eq,
    Ne,
    Lt,
    Le,
    Gt,
    Ge,
    And,
    Or,
}

Builtin :: enum u8 {
    Min,
    Max,
    Clamp,
}

Expr :: struct {
    span: Source_Span,
    type: Type,
    node: Expr_Node,
}

Expr_Node :: union {
    Int_Lit,
    Bool_Lit,
    Enum_Lit,
    Const_Ref,
    Local_Ref,
    State_Read,
    Field_Read,
    Unary,
    Binary,
    Cast,
    Call,
    Builtin_Call,
    Struct_Lit,
    Index_Read,
    Slice_Expr,
    Len_Expr,
    Array_Lit,
}

Int_Lit :: struct {
    value: i128,
}

Bool_Lit :: struct {
    value: bool,
}

Enum_Lit :: struct {
    enum_name: string,
    member:    string,
    value:     i128,
}

Const_Ref :: struct {
    name:  string,
    value: i128, // already converted to the type of the enclosing Expr
}

Local_Ref :: struct {
    id:   int,
    name: string,
}

// The whole current value of the single mutable state (`s^`, or the base of `s.f`).
State_Read :: struct {}

Field_Read :: struct {
    base:  ^Expr,
    field: string,
}

Unary :: struct {
    op:      Unary_Op,
    operand: ^Expr,
    mode:    Overflow_Mode, // only meaningful for Neg
}

Binary :: struct {
    op:     Binary_Op,
    left:   ^Expr,
    right:  ^Expr,
    mode:   Overflow_Mode, // only meaningful for Add, Sub, Mul
    guards: Guards, // Div/Rem: div guards, Shl/Shr: shift guard
}

// Integer conversion with wrapping semantics; the target type is Expr.type.
Cast :: struct {
    operand: ^Expr,
}

Call :: struct {
    callee: string, // a Pure procedure of this module
    args:   []^Expr,
}

Builtin_Call :: struct {
    builtin: Builtin,
    args:    []^Expr,
}

Field_Init :: struct {
    name:  string,
    value: ^Expr,
}

// Always lists every field of the struct in declaration order.
Struct_Lit :: struct {
    fields: []Field_Init,
    // Field indices in the order Odin evaluates the values (source order); nil when that is the declaration order.
    order:  []int,
}

// Checked read `base[index]` of an array or slice.
Index_Read :: struct {
    base:   ^Expr,
    index:  ^Expr, // fixed-width integer
    guards: Guards, // {.Index_Bounds}
}

// Checked `base[low:high]`, a borrowed view of an array or slice. A nil bound
// is the default (0 and len(base)).
Slice_Expr :: struct {
    base:   ^Expr,
    low:    ^Expr,
    high:   ^Expr,
    guards: Guards, // {.Slice_Bounds}
}

// `K(len(operand))`: the length converted to the fixed-width type Expr.type,
// faulting with Len_Overflow when it does not fit.
Len_Expr :: struct {
    operand: ^Expr,
    guards:  Guards, // {.Len_Range}
}

// Always lists exactly N elements.
Array_Lit :: struct {
    elems: []^Expr,
}

Stmt :: struct {
    span: Source_Span,
    node: Stmt_Node,
}

Stmt_Node :: union {
    Local_Decl,
    Assign,
    If_Stmt,
    Switch_Stmt,
    Return_Stmt,
    Update_Call,
    Block,
    Call_Stmt,
    For_Loop_Stmt,
    Break_Stmt,
    Continue_Stmt,
    Borrow_Call,
    Borrow_Writeback,
}

Local_Decl :: struct {
    local: int,
    init:  ^Expr,
}

Place_Root :: enum u8 {
    Local,
    State,
}

Place_Step_Kind :: enum u8 {
    Field,
    Index,
}

Place_Step :: struct {
    kind:   Place_Step_Kind,
    field:  string, // Field
    index:  ^Expr, // Index: fixed-width integer, evaluated once
    guards: Guards, // Index: {.Index_Bounds}
    span:   Source_Span,
}

Place :: struct {
    root:  Place_Root,
    local: int, // Local root
    path:  []Place_Step, // empty for the whole local / `s^`
    type:  Type,
}

// Is every step a field selection (the only form the core fragment has)?
place_fields_only :: proc(p: Place) -> bool {
    for s in p.path {
        if s.kind != .Field {
            return false
        }
    }
    return true
}

Assign :: struct {
    target: Place,
    value:  ^Expr,
}

If_Stmt :: struct {
    cond:      ^Expr,
    then_body: []^Stmt,
    else_body: []^Stmt, // `else if` is a single nested If_Stmt
}

Switch_Case :: struct {
    span:       Source_Span,
    is_default: bool,
    values:     []i128,
    labels:     []string, // enum member names, parallel to values (empty for integer switches)
    body:       []^Stmt,
}

// Cases never fall through and never overlap; the switch is exhaustive
// (every enum member covered, or a default present). The frontend enforces it.
Switch_Stmt :: struct {
    subject: ^Expr,
    cases:   []Switch_Case,
}

Return_Stmt :: struct {
    value: ^Expr, // nil when the procedure has no result
}

// Call of a State_Update procedure on the current state. `dest` is the local
// receiving the result, or -1.
Update_Call :: struct {
    callee: string,
    args:   []^Expr, // value arguments only; the state is implicit
    dest:   int,
}

Block :: struct {
    body: []^Stmt,
}

// Stage 13. One argument of a Borrow_Call: either a value (`value`) or an exclusive borrow of a place of
// the caller (`is_borrow`, `place`). Mutable pointer parameters are borrows; everything else (shared
// `#by_ptr` parameters and slices included) is a value.
Borrow_Call_Arg :: struct {
    is_borrow: bool,
    value:     ^Expr, // !is_borrow
    place:     Place, // is_borrow: evaluated (index guards included) once, when the call starts
    span:      Source_Span,
}

// Call of a procedure with at least one exclusive borrow, in the Aeneas style: the borrowed places are
// resolved in argument order, the callee runs on copies of their values, and only when it returns without
// a Fault the final values are written back. `args` has one entry per value parameter of the callee. A
// State_Update callee additionally has `has_state`: its state is the borrow `state`. `dest` receives the
// result, or -1.
Borrow_Call :: struct {
    callee:     string,
    args:       []Borrow_Call_Arg,
    has_state:  bool,
    state:      Place,
    state_span: Source_Span,
    dest:       int,
}

// `target = <local>`: the end of a scoped borrow (`p := &place`). Inserted by the borrow pass before every
// exit of the lexical scope and before the first access of the borrowed place that is allowed after the
// borrow's last use. The target only uses frozen index temporaries, so it denotes the place the borrow was
// created for.
Borrow_Writeback :: struct {
    local:  int,
    target: Place,
}

// Statement call of a pure procedure without a result. It can only have an
// effect through a mutable slice argument.
Call_Stmt :: struct {
    callee: string,
    args:   []^Expr,
}

Loop_Bound_Kind :: enum u8 {
    None,
    Explicit_Bound, // spec.bound(K): K > 0
    Static_Range, // `for i in lo..<hi` with constant lo, hi: limit is the exact trip count (may be 0)
}

Loop_Bound :: struct {
    kind:  Loop_Bound_Kind,
    limit: u64, // Explicit_Bound: > 0; Static_Range: the trip count
}

// Unlabeled `break` / `continue`; the innermost enclosing loop is the target.
// (`break` directly inside a switch is rejected: Odin would leave the switch.)
Break_Stmt :: struct {}
Continue_Stmt :: struct {}

// `for cond { body }` (also a desugared `for i in lo..<hi`). At least one of
// `decreases` (a fixed-width integer measure that must strictly decrease) and
// a bound is required; the frontend enforces it. Semantics: see eval.odin.
For_Loop_Stmt :: struct {
    cond:       ^Expr,
    body:       []^Stmt,
    invariants: []^Expr, // spec.invariant predicates, checked on request (see Eval_Options)
    decreases:  ^Expr, // nil when only a bound is given
    bound:      Loop_Bound,
    // Runs after every iteration that was not left by `break`/`return` (also after
    // `continue`); a range loop's `i += 1` lives here.
    post:          []^Stmt,
    // Explicit functional loop state, computed by analyze_loops (sorted, unique):
    state_locals:  []int, // locals declared outside the loop and assigned in body/post
    mut_borrows:   []int, // slice parameters written through in the loop (directly or by a callee)
    mutates_state: bool, // the `^State` is written (assignment or state-update call)
    has_break:     bool, // a `break` targets this loop
    has_return:    bool, // a `return` occurs in the loop (also in nested loops)
}

Proc_Kind :: enum u8 {
    Pure,
    State_Update,
}

// Stage 13: how a procedure parameter is passed (Proc_Decl.param_modes, parallel to locals[0:param_count]).
Param_Mode :: enum u8 {
    Value, // `x: T`: a copy
    Shared_Ptr, // `#by_ptr x: T`: read-only, behaves as a copy (never overlaps a mutable borrow, see borrow.odin)
    Mut_Ptr, // `p: ^T`: exclusive borrow; the local holds the pointee, its final value is written back
    Shared_Slice, // `xs: []T`, never written
    Mut_Slice, // `xs: []T` written through (directly or by a callee)
}

// A scoped borrow `p := &place` (Proc_Decl.borrows). `local` holds a copy of the pointee and `source` is
// the frozen place it was cut from; the borrow pass inserts the Borrow_Writeback statements.
Borrow_Info :: struct {
    local:  int,
    source: Place,
    span:   Source_Span,
    writes: bool, // the local is assigned, so it is written back
}

Local :: struct {
    id:       int,
    name:     string,
    type:     Type,
    is_param: bool,
    mutates:  bool, // a slice parameter that is written through (directly or by a callee)
}

Call_Site :: struct {
    callee: string,
    span:   Source_Span,
}

Proc_Decl :: struct {
    name:        string,
    span:        Source_Span,
    kind:        Proc_Kind,
    state_type:  string, // State_Update
    state_name:  string,
    mode:        Overflow_Mode,
    param_count: int, // locals[0:param_count] are the value parameters
    locals:      [dynamic]Local,
    has_result:  bool,
    result:      Type,
    body:        []^Stmt,
    callees:     [dynamic]Call_Site,
    valid:       bool, // false when the signature was rejected (body not lowered)
    // Stage 11 (advanced fragment). A procedure is recursive when it lies on a
    // cycle of the call graph (itself included); `scc_id` numbers the strongly
    // connected components in order of their first procedure.
    is_recursive: bool,
    scc_id:       int,
    decreases:    ^Expr, // leading spec.decreases over the value parameters; required when recursive
    rec_bound:    Loop_Bound, // spec.bound(D): at most D nested calls inside the group
    spec_span:    Source_Span, // first leading spec.* call of the procedure body (zero when none)
    // Stage 12: provenance of a monomorphized instance (empty for ordinary procedures)
    mono:         Mono_Info,
    // Stage 13 (advanced fragment)
    param_modes:  [dynamic]Param_Mode, // parallel to locals[0:param_count]
    borrows:      [dynamic]Borrow_Info, // scoped `p := &place` borrows, in order of creation
}

// Where a concrete declaration came from: the generic it instantiates, the polymorphic parameter names in
// declaration order, the concrete arguments (types as type_string writes them, constants as decimal) and the
// first instantiation site.
Mono_Info :: struct {
    origin: string,
    params: []string,
    args:   []string,
    site:   Source_Span,
}

Field_Decl :: struct {
    name: string,
    type: Type,
    span: Source_Span,
}

Struct_Decl :: struct {
    name:   string,
    span:   Source_Span,
    fields: []Field_Decl,
    mono:   Mono_Info, // stage 12: set for instances of a parametric struct
}

Enum_Member :: struct {
    name:  string,
    value: i128,
    span:  Source_Span,
}

Enum_Decl :: struct {
    name:    string,
    span:    Source_Span,
    backing: Int_Kind,
    members: []Enum_Member,
}

// A named constant. `type.kind == .Untyped_Int` for untyped integer constants.
Const_Decl :: struct {
    name:  string,
    span:  Source_Span,
    type:  Type,
    value: i128,
}

File_Info :: struct {
    name:   string,
    sha256: string,
}

Fragment :: enum u8 {
    Core, // the stage 6-9 fragment: no arrays, slices or loops
    Advanced, // stage 10+: arrays, slices, annotated loops
}

Module :: struct {
    fragment:     Fragment,
    package_name: string,
    files:        [dynamic]File_Info,
    structs:      [dynamic]Struct_Decl, // dependency order
    enums:        [dynamic]Enum_Decl,
    consts:       [dynamic]Const_Decl,
    procs:        [dynamic]Proc_Decl, // source order
    diags:        [dynamic]Diagnostic,
    rejected:     bool, // set by every diagnostic and refused allocation, whether or not one was stored
    default_mode: Overflow_Mode,
    refused:      bool, // an allocation was refused: stronger than rejected, lowering stops
    arena:        mem.Dynamic_Arena,
    scratch:      mem.Dynamic_Arena, // temporaries of the load
    scratch_gate: Alloc_Gate,
    backing:      mem.Allocator,
    alloc:        mem.Allocator,
}

module_ok :: proc(m: ^Module) -> bool {
    return !m.rejected && !m.refused && len(m.diags) == 0
}

destroy_module :: proc(m: ^Module) {
    if m == nil || m == &rejected_module {
        return
    }
    backing := m.backing
    mem.dynamic_arena_destroy(&m.arena)
    mem.dynamic_arena_destroy(&m.scratch)
    free(m, backing)
}

find_struct :: proc(m: ^Module, name: string) -> ^Struct_Decl {
    for &s in m.structs {
        if s.name == name {
            return &s
        }
    }
    return nil
}

find_enum :: proc(m: ^Module, name: string) -> ^Enum_Decl {
    for &e in m.enums {
        if e.name == name {
            return &e
        }
    }
    return nil
}

find_proc :: proc(m: ^Module, name: string) -> ^Proc_Decl {
    for &p in m.procs {
        if p.name == name {
            return &p
        }
    }
    return nil
}

find_const :: proc(m: ^Module, name: string) -> ^Const_Decl {
    for &c in m.consts {
        if c.name == name {
            return &c
        }
    }
    return nil
}

struct_field_index :: proc(s: ^Struct_Decl, name: string) -> int {
    for f, i in s.fields {
        if f.name == name {
            return i
        }
    }
    return -1
}

// Number of integer widths and enum members etc. are not needed elsewhere;
// span formatting lives here so every consumer prints positions identically.
span_string :: proc(s: Source_Span, allocator := context.temp_allocator) -> string {
    return fmt_span(s, allocator)
}
