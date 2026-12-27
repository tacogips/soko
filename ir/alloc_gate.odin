package ir

// Sticky allocation refusal.
//
// A refused append, map insertion or formatted string only shortens a list or a text, so nothing
// downstream can tell it from a smaller input. Every allocator the loader and the extractors use is
// therefore wrapped in a gate that remembers the first refusal. The flag does not protect a
// dereference: a site that indexes or follows what it allocated still checks the result itself.

@(require) import "base:runtime" // the test seam
import "core:mem"
import "core:strings"

when ODIN_TEST {
    // Allocation failure injection for tests: true refuses a request. Per test thread.
    @(thread_local)
    test_deny_alloc: proc(size: int, loc: runtime.Source_Code_Location) -> bool
}

Alloc_Gate :: struct {
    inner:   mem.Allocator,
    refused: ^bool, // lifetime: owned by whoever owns the gate, and outlives it
}

// The gate must stay where it is for as long as the returned allocator, or anything that stores it, lives.
gate_allocator :: proc(g: ^Alloc_Gate) -> mem.Allocator {
    return {gate_alloc_proc, g}
}

gate_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
    loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
    g := (^Alloc_Gate)(data)
    when ODIN_TEST {
        #partial switch mode {
        case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
            // a gate over a gate asks once
            if test_deny_alloc != nil && g.inner.procedure != gate_alloc_proc && g.inner.procedure != module_alloc_proc && test_deny_alloc(size, loc) {
                g.refused^ = true
                return nil, .Out_Of_Memory
            }
        }
    }
    out, err := g.inner.procedure(g.inner.data, mode, size, alignment, old_memory, old_size, loc)
    if err == .Out_Of_Memory {
        g.refused^ = true
    }
    return out, err
}

// The allocator of a Module's own arena: its data stays the arena, the flag is the module's.
module_alloc_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
    loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
    m := container_of((^mem.Dynamic_Arena)(data), Module, "arena")
    g := Alloc_Gate{{mem.dynamic_arena_allocator_proc, data}, &m.refused}
    return gate_alloc_proc(&g, mode, size, alignment, old_memory, old_size, loc)
}

// The gates of one extraction: results go to the caller's allocator, temporaries to the temporary one.
// Declare it where it stays for the whole call and use it through `extraction_begin`.
Extraction_Gate :: struct {
    out, temp: Alloc_Gate,
    refused:   bool,
}

// The allocators to put into `context` for the extraction.
extraction_begin :: proc(x: ^Extraction_Gate, allocator: mem.Allocator) -> (out, temp: mem.Allocator) {
    x.out = {allocator, &x.refused}
    x.temp = {context.temp_allocator, &x.refused}
    return gate_allocator(&x.out), gate_allocator(&x.temp)
}

// Lowercase hex of `data`, or "" when the storage is refused (core:encoding/hex writes into a refused slice).
hex_string :: proc(data: []byte, allocator := context.allocator) -> string {
    digits := "0123456789abcdef"
    out, err := make([]byte, len(data) * 2, allocator)
    if err != nil {
        return ""
    }
    for b, i in data {
        out[2 * i] = digits[b >> 4]
        out[2 * i + 1] = digits[b & 0xf]
    }
    return string(out)
}

// The builder's text, copied out with `allocator`; not ok when the copy is refused.
publish_text :: proc(text: string, allocator: mem.Allocator) -> (out: string, ok: bool) {
    s, err := strings.clone(text, allocator)
    return s, err == nil
}

// The answer of a diagnostic list that could not be built: never empty, so never a pass.
@(private)
refused_diags := [1]Diagnostic{{code = .E_INTERNAL, message = "allocation refused"}}
