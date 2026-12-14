package ir_kernel

// Production semantic kernel of raven-ir.
//
// Every fixed-width arithmetic decision of the reference evaluator (ir/eval.odin),
// the static guard elision of the Lean/Quint emitters (ir/emit_*.odin) and the
// commit / rollback decision of a State_Update call are made by the procedures of
// this file; ir/ imports and calls them. The package has no imports and stays inside
// the fragment raven-ir itself verifies, so `raven-ir extract-lean` turns this very
// file into proofs/self/IrKernelExtracted.lean (see impl-plans/self-kernel.md).
//
// Value domain: a signed kind holds its value as i64, an unsigned kind as u64.
// Operands are assumed to lie in the range of their kind (the IR evaluator keeps
// that invariant); the proofs state this as an explicit hypothesis.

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

Overflow_Mode :: enum u8 {
    Wrap,
    Checked,
}

Fault_Kind :: enum u8 {
    None,
    Div_By_Zero,
    Div_Overflow,
    Shift_Range,
    Overflow,
}

Flow_State :: enum u8 {
    Running,
    Returned,
    Faulted,
}

Signed_Result :: struct {
    value: i64,
    fault: Fault_Kind,
}

Unsigned_Result :: struct {
    value: u64,
    fault: Fault_Kind,
}

// ------------------------------------------------------------ widths and bounds

int_bits :: proc(k: Int_Kind) -> u8 {
    switch k {
    case .I8, .U8:   return 8
    case .I16, .U16: return 16
    case .I32, .U32: return 32
    case .I64, .U64: return 64
    }
    return 0
}

int_signed :: proc(k: Int_Kind) -> bool {
    switch k {
    case .I8, .I16, .I32, .I64: return true
    case .U8, .U16, .U32, .U64: return false
    }
    return false
}

// 2^W - 1, for every kind.
int_mask :: proc(k: Int_Kind) -> u64 {
    switch k {
    case .I8, .U8:   return 255
    case .I16, .U16: return 65535
    case .I32, .U32: return 4294967295
    case .I64, .U64: return 18446744073709551615
    }
    return 0
}

// 2^(W-1), for every kind.
int_sign_bit :: proc(k: Int_Kind) -> u64 {
    switch k {
    case .I8, .U8:   return 128
    case .I16, .U16: return 32768
    case .I32, .U32: return 2147483648
    case .I64, .U64: return 9223372036854775808
    }
    return 0
}

// Smallest value of a signed kind; 0 for unsigned kinds.
int_min_s :: proc(k: Int_Kind) -> i64 {
    switch k {
    case .I8:  return -128
    case .I16: return -32768
    case .I32: return -2147483648
    case .I64: return -9223372036854775807 - 1
    case .U8, .U16, .U32, .U64: return 0
    }
    return 0
}

// Largest value of a signed kind; 0 for unsigned kinds.
int_max_s :: proc(k: Int_Kind) -> i64 {
    switch k {
    case .I8:  return 127
    case .I16: return 32767
    case .I32: return 2147483647
    case .I64: return 9223372036854775807
    case .U8, .U16, .U32, .U64: return 0
    }
    return 0
}

in_range_s :: proc(k: Int_Kind, v: i64) -> bool {
    return int_signed(k) && v >= int_min_s(k) && v <= int_max_s(k)
}

in_range_u :: proc(k: Int_Kind, v: u64) -> bool {
    return !int_signed(k) && v <= int_mask(k)
}

// ------------------------------------------------------------ two's complement wrap

// Reduce modulo 2^W.
wrap_u :: proc(k: Int_Kind, v: u64) -> u64 {
    return v & int_mask(k)
}

// Reduce modulo 2^W into the signed range [-2^(W-1), 2^(W-1)).
wrap_s :: proc(k: Int_Kind, v: i64) -> i64 {
    m := int_mask(k)
    u := u64(v) & m
    if u < int_sign_bit(k) {
        return i64(u)
    }
    return i64(u) - i64(m) - 1
}

// ------------------------------------------------------------ + - *

eval_add_s :: proc(k: Int_Kind, mode: Overflow_Mode, a, b: i64) -> Signed_Result {
    if mode == .Checked {
        if b > 0 && a > int_max_s(k) - b {
            return Signed_Result{value = 0, fault = .Overflow}
        }
        if b < 0 && a < int_min_s(k) - b {
            return Signed_Result{value = 0, fault = .Overflow}
        }
        return Signed_Result{value = a + b, fault = .None}
    }
    return Signed_Result{value = wrap_s(k, a + b), fault = .None}
}

eval_sub_s :: proc(k: Int_Kind, mode: Overflow_Mode, a, b: i64) -> Signed_Result {
    if mode == .Checked {
        if b > 0 && a < int_min_s(k) + b {
            return Signed_Result{value = 0, fault = .Overflow}
        }
        if b < 0 && a > int_max_s(k) + b {
            return Signed_Result{value = 0, fault = .Overflow}
        }
        return Signed_Result{value = a - b, fault = .None}
    }
    return Signed_Result{value = wrap_s(k, a - b), fault = .None}
}

// Magnitude of a signed value as an unsigned one (exact, also for the minimum).
magnitude :: proc(a: i64) -> u64 {
    if a < 0 {
        return 0 - u64(a)
    }
    return u64(a)
}

// Does the product of two magnitudes stay at or below `limit`? (no wide arithmetic)
mul_fits :: proc(ua, ub, limit: u64) -> bool {
    return ub == 0 || ua <= limit / ub
}

eval_mul_s :: proc(k: Int_Kind, mode: Overflow_Mode, a, b: i64) -> Signed_Result {
    if mode == .Checked {
        negative := (a < 0 && b >= 0) || (a >= 0 && b < 0)
        limit := u64(int_max_s(k))
        if negative {
            limit = magnitude(int_min_s(k))
        }
        if !mul_fits(magnitude(a), magnitude(b), limit) {
            return Signed_Result{value = 0, fault = .Overflow}
        }
        return Signed_Result{value = a * b, fault = .None}
    }
    return Signed_Result{value = wrap_s(k, a * b), fault = .None}
}

eval_add_u :: proc(k: Int_Kind, mode: Overflow_Mode, a, b: u64) -> Unsigned_Result {
    if mode == .Checked {
        if b > int_mask(k) - a {
            return Unsigned_Result{value = 0, fault = .Overflow}
        }
        return Unsigned_Result{value = a + b, fault = .None}
    }
    return Unsigned_Result{value = wrap_u(k, a + b), fault = .None}
}

eval_sub_u :: proc(k: Int_Kind, mode: Overflow_Mode, a, b: u64) -> Unsigned_Result {
    if mode == .Checked {
        if b > a {
            return Unsigned_Result{value = 0, fault = .Overflow}
        }
        return Unsigned_Result{value = a - b, fault = .None}
    }
    return Unsigned_Result{value = wrap_u(k, a - b), fault = .None}
}

eval_mul_u :: proc(k: Int_Kind, mode: Overflow_Mode, a, b: u64) -> Unsigned_Result {
    if mode == .Checked {
        if !mul_fits(a, b, int_mask(k)) {
            return Unsigned_Result{value = 0, fault = .Overflow}
        }
        return Unsigned_Result{value = a * b, fault = .None}
    }
    return Unsigned_Result{value = wrap_u(k, a * b), fault = .None}
}

// ------------------------------------------------------------ / % << >>

eval_div_s :: proc(k: Int_Kind, a, b: i64) -> Signed_Result {
    if b == 0 {
        return Signed_Result{value = 0, fault = .Div_By_Zero}
    }
    if a == int_min_s(k) && b == -1 {
        return Signed_Result{value = 0, fault = .Div_Overflow}
    }
    return Signed_Result{value = a / b, fault = .None}
}

eval_rem_s :: proc(k: Int_Kind, a, b: i64) -> Signed_Result {
    if b == 0 {
        return Signed_Result{value = 0, fault = .Div_By_Zero}
    }
    if a == int_min_s(k) && b == -1 {
        return Signed_Result{value = 0, fault = .Div_Overflow}
    }
    return Signed_Result{value = a % b, fault = .None}
}

eval_div_u :: proc(a, b: u64) -> Unsigned_Result {
    if b == 0 {
        return Unsigned_Result{value = 0, fault = .Div_By_Zero}
    }
    return Unsigned_Result{value = a / b, fault = .None}
}

eval_rem_u :: proc(a, b: u64) -> Unsigned_Result {
    if b == 0 {
        return Unsigned_Result{value = 0, fault = .Div_By_Zero}
    }
    return Unsigned_Result{value = a % b, fault = .None}
}

eval_shl_s :: proc(k: Int_Kind, a, count: i64) -> Signed_Result {
    if count < 0 || count >= i64(int_bits(k)) {
        return Signed_Result{value = 0, fault = .Shift_Range}
    }
    return Signed_Result{value = wrap_s(k, a << u64(count)), fault = .None}
}

eval_shr_s :: proc(k: Int_Kind, a, count: i64) -> Signed_Result {
    if count < 0 || count >= i64(int_bits(k)) {
        return Signed_Result{value = 0, fault = .Shift_Range}
    }
    return Signed_Result{value = a >> u64(count), fault = .None}
}

eval_shl_u :: proc(k: Int_Kind, a, count: u64) -> Unsigned_Result {
    if count >= u64(int_bits(k)) {
        return Unsigned_Result{value = 0, fault = .Shift_Range}
    }
    return Unsigned_Result{value = wrap_u(k, a << count), fault = .None}
}

eval_shr_u :: proc(k: Int_Kind, a, count: u64) -> Unsigned_Result {
    if count >= u64(int_bits(k)) {
        return Unsigned_Result{value = 0, fault = .Shift_Range}
    }
    return Unsigned_Result{value = a >> count, fault = .None}
}

// ------------------------------------------------------------ static guard elision

// A literal divisor that is neither 0 nor (signed) -1 cannot fault.
can_elide_div_guard_s :: proc(k: Int_Kind, rhs_is_lit: bool, rhs_lit: i64) -> bool {
    return rhs_is_lit && rhs_lit != 0 && (!int_signed(k) || rhs_lit != -1)
}

can_elide_div_guard_u :: proc(rhs_is_lit: bool, rhs_lit: u64) -> bool {
    return rhs_is_lit && rhs_lit != 0
}

// A literal shift count inside [0, W) cannot fault.
can_elide_shift_guard_s :: proc(k: Int_Kind, rhs_is_lit: bool, rhs_lit: i64) -> bool {
    return rhs_is_lit && rhs_lit >= 0 && rhs_lit < i64(int_bits(k))
}

can_elide_shift_guard_u :: proc(k: Int_Kind, rhs_is_lit: bool, rhs_lit: u64) -> bool {
    return rhs_is_lit && rhs_lit < u64(int_bits(k))
}

// ------------------------------------------------------------ atomic commit / rollback

// A State_Update call works on a copy. `committed` and `working` are opaque handles
// of the caller's state before and after the body; the call's visible result is
// `working` only when no fault was latched.
Tx_State :: struct {
    committed: u64,
    working:   u64,
    flow:      Flow_State,
    fault:     Fault_Kind,
}

tx_begin :: proc(tx: ^Tx_State, initial: u64) {
    tx^ = Tx_State{committed = initial, working = initial, flow = .Running, fault = .None}
}

tx_write :: proc(tx: ^Tx_State, next_state: u64) {
    if tx.flow == .Running {
        tx.working = next_state
    }
}

// Latch the first fault; a Returned or already Faulted body is not affected.
tx_apply_fault :: proc(tx: ^Tx_State, fk: Fault_Kind) {
    if tx.flow == .Running && fk != .None {
        tx.flow = .Faulted
        tx.fault = fk
    }
}

tx_return :: proc(tx: ^Tx_State) {
    if tx.flow == .Running {
        tx.flow = .Returned
    }
}

tx_should_commit :: proc(tx: Tx_State) -> bool {
    return tx.flow != .Faulted && tx.fault == .None
}

tx_result_state :: proc(tx: Tx_State) -> u64 {
    if tx_should_commit(tx) {
        return tx.working
    }
    return tx.committed
}
