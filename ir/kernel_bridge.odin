package ir

// Bridge between the i128 values of the reference evaluator and the fixed-width
// procedures of ir/kernel. Every arithmetic, bounds, wrapping, guard-elision and
// commit decision of ir/ is made by a kernel procedure (the very source that
// `raven-ir extract-lean` turns into proofs/self/IrKernelExtracted.lean); this file only
// converts between representations.
//
// Kernel kinds, modes and faults are declared in the same order as the ir enums, so a
// conversion is a plain enum cast (kernel_test.odin checks that agreement).

import kernel "kernel"

kernel_kind :: proc(k: Int_Kind) -> kernel.Int_Kind {
    return kernel.Int_Kind(k)
}

kernel_mode :: proc(m: Overflow_Mode) -> kernel.Overflow_Mode {
    return kernel.Overflow_Mode(m)
}

Kernel_Result :: struct {
    value: i128,
    fault: Fault_Kind,
}

@(private = "file")
from_signed :: proc(r: kernel.Signed_Result) -> Kernel_Result {
    return Kernel_Result{value = i128(r.value), fault = Fault_Kind(r.fault)}
}

@(private = "file")
from_unsigned :: proc(r: kernel.Unsigned_Result) -> Kernel_Result {
    return Kernel_Result{value = i128(r.value), fault = Fault_Kind(r.fault)}
}

// + - * of operands that are in range of k.
kernel_arith :: proc(op: Binary_Op, k: Int_Kind, mode: Overflow_Mode, a, b: i128) -> Kernel_Result {
    kk, km := kernel_kind(k), kernel_mode(mode)
    if int_signed(k) {
        x, y := i64(a), i64(b)
        #partial switch op {
        case .Add: return from_signed(kernel.eval_add_s(kk, km, x, y))
        case .Sub: return from_signed(kernel.eval_sub_s(kk, km, x, y))
        case .Mul: return from_signed(kernel.eval_mul_s(kk, km, x, y))
        }
    } else {
        x, y := u64(a), u64(b)
        #partial switch op {
        case .Add: return from_unsigned(kernel.eval_add_u(kk, km, x, y))
        case .Sub: return from_unsigned(kernel.eval_sub_u(kk, km, x, y))
        case .Mul: return from_unsigned(kernel.eval_mul_u(kk, km, x, y))
        }
    }
    return {}
}

// `-a`, defined as `0 - a` in the same mode.
kernel_neg :: proc(k: Int_Kind, mode: Overflow_Mode, a: i128) -> Kernel_Result {
    return kernel_arith(.Sub, k, mode, 0, a)
}

// / and % of operands that are in range of k.
kernel_divrem :: proc(op: Binary_Op, k: Int_Kind, a, b: i128) -> Kernel_Result {
    kk := kernel_kind(k)
    if int_signed(k) {
        if op == .Div {
            return from_signed(kernel.eval_div_s(kk, i64(a), i64(b)))
        }
        return from_signed(kernel.eval_rem_s(kk, i64(a), i64(b)))
    }
    if op == .Div {
        return from_unsigned(kernel.eval_div_u(u64(a), u64(b)))
    }
    return from_unsigned(kernel.eval_rem_u(u64(a), u64(b)))
}

// << and >>; the count may have any integer type, so it is clamped to [-1, 64] first
// (every count outside [0, width) faults, and width <= 64).
kernel_shift :: proc(op: Binary_Op, k: Int_Kind, a, count: i128) -> Kernel_Result {
    kk := kernel_kind(k)
    c := count
    if c > 64 {
        c = 64
    }
    if c < -1 {
        c = -1
    }
    if int_signed(k) {
        if op == .Shl {
            return from_signed(kernel.eval_shl_s(kk, i64(a), i64(c)))
        }
        return from_signed(kernel.eval_shr_s(kk, i64(a), i64(c)))
    }
    if c < 0 {
        return Kernel_Result{fault = .Shift_Range}
    }
    if op == .Shl {
        return from_unsigned(kernel.eval_shl_u(kk, u64(a), u64(c)))
    }
    return from_unsigned(kernel.eval_shr_u(kk, u64(a), u64(c)))
}

// Static elision of the zero / MIN / -1 guard for a literal divisor.
kernel_can_elide_div :: proc(k: Int_Kind, is_lit: bool, lit: i128) -> bool {
    if int_signed(k) {
        return kernel.can_elide_div_guard_s(kernel_kind(k), is_lit, i64(lit))
    }
    return kernel.can_elide_div_guard_u(is_lit, u64(lit))
}

// Static elision of the range guard for a literal shift count.
kernel_can_elide_shift :: proc(k: Int_Kind, is_lit: bool, lit: i128) -> bool {
    c := lit
    if c > 64 {
        c = 64
    }
    if c < -1 {
        c = -1
    }
    if c < 0 {
        return false
    }
    if int_signed(k) {
        return kernel.can_elide_shift_guard_s(kernel_kind(k), is_lit, i64(c))
    }
    return kernel.can_elide_shift_guard_u(kernel_kind(k), is_lit, u64(c))
}

// The handles stand for "the caller's state" (0) and "the working copy" (1).
STATE_COMMITTED :: u64(0)
STATE_WORKING :: u64(1)

// Run `body` on a working copy and report whether its result may replace the caller's
// state: the commit / rollback decision of a State_Update call.
Tx_Decision :: struct {
    commit: bool,
}

tx_decide :: proc(f: Fault_Kind) -> Tx_Decision {
    tx: kernel.Tx_State
    kernel.tx_begin(&tx, STATE_COMMITTED)
    kernel.tx_write(&tx, STATE_WORKING)
    if f == .None {
        kernel.tx_return(&tx)
    } else {
        // The commit decision observes only whether a fault occurred. Advanced
        // faults (e.g. Index_OOB) have no tag in the arithmetic kernel. Use one
        // valid nonzero witness here and return the original fault to the caller.
        kernel.tx_apply_fault(&tx, .Overflow)
    }
    return Tx_Decision{commit = kernel.tx_result_state(tx) == STATE_WORKING}
}
