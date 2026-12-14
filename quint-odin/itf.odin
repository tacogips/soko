package quint_odin

// ITF (Informal Trace Format, ADR-015) value model and fail-closed decoder.
//
// Ownership: a Trace owns every string and slice reachable from its values in
// a dynamic arena whose blocks come from the caller-supplied backing
// allocator. destroy_trace releases them all. Values obtained from a Trace
// are borrowed and expire with destroy_trace. A Trace contains a pointer to
// its own arena, so it must not be copied after parse_trace.

import "core:fmt"
import "core:mem"
import "core:os"

// Normalized arbitrary-precision decimal text: "0" or -?[1-9][0-9]*.
Big_Int :: distinct string
List :: distinct []Value
Tuple :: distinct []Value
Set :: distinct []Value
Map_Entry :: struct {
    key:   Value,
    value: Value,
}
Map :: distinct []Map_Entry
Record_Field :: struct {
    name:  string,
    value: Value,
}
Record :: distinct []Record_Field

Value :: union {
    bool,
    string,
    Big_Int,
    List,
    Tuple,
    Set,
    Map,
    Record,
}

Trace :: struct {
    arena:  mem.Dynamic_Arena,
    meta:   Maybe(Record), // "#meta" if present (seed, source, ...)
    vars:   []string,
    states: []Value, // each a Record, without its per-state "#meta"
    state_meta: []Record, // per-state "#meta" (empty when absent)
    loop:   Maybe(int),
}

// ---------------------------------------------------------------------------
// Big_Int
// ---------------------------------------------------------------------------

// Reports whether s is the canonical decimal form accepted for ITF integers.
big_int_valid :: proc(s: string) -> bool {
    if len(s) == 0 { return false }
    i := 0
    if s[0] == '-' { i = 1 }
    if i >= len(s) { return false }
    if s[i] == '0' { return len(s) == 1 } // "0" only; rejects "00", "-0"
    for ; i < len(s); i += 1 {
        if s[i] < '0' || s[i] > '9' { return false }
    }
    return true
}

big_int_make :: proc(s: string) -> (Big_Int, bool) {
    if !big_int_valid(s) { return "", false }
    return Big_Int(s), true
}

// Exact conversion to i128; fails closed if the value does not fit.
big_to_i128 :: proc(b: Big_Int) -> (r: i128, ok: bool) {
    s := string(b)
    if !big_int_valid(s) { return 0, false }
    neg := s[0] == '-'
    if neg { s = s[1:] }
    mag: u128
    for i in 0 ..< len(s) {
        d := u128(s[i] - '0')
        if mag > (max(u128) - d) / 10 { return 0, false }
        mag = mag * 10 + d
    }
    if neg {
        if mag > u128(max(i128)) + 1 { return 0, false }
        return -i128(mag - 1) - 1, true // avoids overflow at i128 min
    }
    if mag > u128(max(i128)) { return 0, false }
    return i128(mag), true
}

// Checked conversion to any fixed-width integer type.
big_to_int :: proc(b: Big_Int, $T: typeid) -> (r: T, ok: bool) {
    wide := big_to_i128(b) or_return
    if wide < i128(min(T)) || wide > i128(max(T)) { return 0, false }
    return T(wide), true
}

to_i8 :: proc(b: Big_Int) -> (i8, bool) { return big_to_int(b, i8) }
to_i16 :: proc(b: Big_Int) -> (i16, bool) { return big_to_int(b, i16) }
to_i32 :: proc(b: Big_Int) -> (i32, bool) { return big_to_int(b, i32) }
to_i64 :: proc(b: Big_Int) -> (i64, bool) { return big_to_int(b, i64) }
to_u8 :: proc(b: Big_Int) -> (u8, bool) { return big_to_int(b, u8) }
to_u16 :: proc(b: Big_Int) -> (u16, bool) { return big_to_int(b, u16) }
to_u32 :: proc(b: Big_Int) -> (u32, bool) { return big_to_int(b, u32) }
to_u64 :: proc(b: Big_Int) -> (u64, bool) { return big_to_int(b, u64) }
to_int :: proc(b: Big_Int) -> (int, bool) { return big_to_int(b, int) }
to_uint :: proc(b: Big_Int) -> (uint, bool) { return big_to_int(b, uint) }

// ---------------------------------------------------------------------------
// Structural equality (Set/Map/Record are order-insensitive)
// ---------------------------------------------------------------------------

value_equal :: proc(a, b: Value) -> bool {
    switch x in a {
    case bool:
        y, ok := b.(bool)
        return ok && x == y
    case string:
        y, ok := b.(string)
        return ok && x == y
    case Big_Int:
        y, ok := b.(Big_Int)
        return ok && x == y
    case List:
        y, ok := b.(List)
        if !ok || len(x) != len(y) { return false }
        for i in 0 ..< len(x) { if !value_equal(x[i], y[i]) { return false } }
        return true
    case Tuple:
        y, ok := b.(Tuple)
        if !ok || len(x) != len(y) { return false }
        for i in 0 ..< len(x) { if !value_equal(x[i], y[i]) { return false } }
        return true
    case Set:
        y, ok := b.(Set)
        if !ok || len(x) != len(y) { return false }
        for e in x { if !contains_value(([]Value)(y), e) { return false } }
        for e in y { if !contains_value(([]Value)(x), e) { return false } }
        return true
    case Map:
        y, ok := b.(Map)
        if !ok || len(x) != len(y) { return false }
        for e in x {
            found := false
            for f in y {
                if value_equal(e.key, f.key) {
                    if !value_equal(e.value, f.value) { return false }
                    found = true
                    break
                }
            }
            if !found { return false }
        }
        return true
    case Record:
        y, ok := b.(Record)
        if !ok || len(x) != len(y) { return false }
        for f in x {
            g, found := record_get(y, f.name)
            if !found || !value_equal(f.value, g) { return false }
        }
        return true
    }
    return b == nil // both nil
}

@(private = "file")
contains_value :: proc(items: []Value, v: Value) -> bool {
    for it in items { if value_equal(it, v) { return true } }
    return false
}

record_get :: proc(r: Record, name: string) -> (Value, bool) {
    for f in r { if f.name == name { return f.value, true } }
    return nil, false
}

// ---------------------------------------------------------------------------
// JSON tree -> ITF value
// ---------------------------------------------------------------------------

@(private = "file")
alloc_n :: proc($T: typeid, n: int, allocator: mem.Allocator) -> ([]T, Decode_Error) {
    s, aerr := make([]T, n, allocator)
    if aerr != nil { return nil, Decode_Fault{.Out_Of_Memory, "allocation failed", 0} }
    return s, nil
}

@(private = "file")
type_err ::proc(detail: string) -> Decode_Error {
    return Decode_Fault{.Type_Mismatch, detail, 0}
}

@(private = "file")
object_get :: proc(o: Json_Object, key: string) -> (Json_Value, bool) {
    for m in o { if m.key == key { return m.value, true } }
    return nil, false
}

itf_from_json :: proc(j: Json_Value, allocator: mem.Allocator) -> (v: Value, err: Decode_Error) {
    switch x in j {
    case Json_Null:
        return nil, Decode_Fault{.Type_Mismatch, "null is not an ITF value", 0}
    case bool:
        return x, {}
    case string:
        return x, {} // already owned by the parse allocator
    case Json_Int:
        b, ok := big_int_make(string(x))
        if !ok { return nil, Decode_Fault{.Bad_Big_Int, string(x), 0} }
        return b, {}
    case Json_Array:
        items := convert_items(x, allocator) or_return
        return List(items), {}
    case Json_Object:
        return convert_object(x, allocator)
    }
    return nil, Decode_Fault{.Syntax, "empty JSON value", 0}
}

@(private = "file")
convert_items :: proc(a: Json_Array, allocator: mem.Allocator) -> (out: []Value, err: Decode_Error) {
    out = alloc_n(Value, len(a), allocator) or_return
    for item, i in a { out[i] = itf_from_json(item, allocator) or_return }
    return
}

@(private = "file")
convert_object :: proc(o: Json_Object, allocator: mem.Allocator) -> (v: Value, err: Decode_Error) {
    sentinel := ""
    for m in o {
        if len(m.key) > 0 && m.key[0] == '#' {
            sentinel = m.key
            break
        }
    }
    if sentinel == "" {
        fields := alloc_n(Record_Field, len(o), allocator) or_return
        for m, i in o {
            fields[i] = Record_Field{m.key, itf_from_json(m.value, allocator) or_return}
        }
        return Record(fields), {}
    }
    if len(o) != 1 {
        return nil, Decode_Fault{.Bad_Sentinel, sentinel, 0} // sibling keys next to a sentinel
    }
    inner := o[0].value
    switch sentinel {
    case "#bigint":
        s, ok := inner.(string)
        if !ok { return nil, Decode_Fault{.Bad_Big_Int, "#bigint payload must be a string", 0} }
        b, valid := big_int_make(s)
        if !valid { return nil, Decode_Fault{.Bad_Big_Int, s, 0} }
        return b, {}
    case "#tup":
        a, ok := inner.(Json_Array)
        if !ok { return nil, Decode_Fault{.Bad_Sentinel, "#tup payload must be an array", 0} }
        items := convert_items(a, allocator) or_return
        return Tuple(items), {}
    case "#set":
        a, ok := inner.(Json_Array)
        if !ok { return nil, Decode_Fault{.Bad_Sentinel, "#set payload must be an array", 0} }
        items := convert_items(a, allocator) or_return
        for i in 1 ..< len(items) {
            if contains_value(items[:i], items[i]) {
                return nil, Decode_Fault{.Duplicate_Element, "duplicate element in #set", 0}
            }
        }
        return Set(items), {}
    case "#map":
        a, ok := inner.(Json_Array)
        if !ok { return nil, Decode_Fault{.Bad_Sentinel, "#map payload must be an array", 0} }
        entries := alloc_n(Map_Entry, len(a), allocator) or_return
        for pair, i in a {
            kv, is_arr := pair.(Json_Array)
            if !is_arr || len(kv) != 2 {
                return nil, Decode_Fault{.Bad_Sentinel, "#map entry must be a [key, value] pair", 0}
            }
            entries[i].key = itf_from_json(kv[0], allocator) or_return
            entries[i].value = itf_from_json(kv[1], allocator) or_return
            for j in 0 ..< i {
                if value_equal(entries[j].key, entries[i].key) {
                    return nil, Decode_Fault{.Duplicate_Key, "duplicate key in #map", 0}
                }
            }
        }
        return Map(entries), {}
    }
    return nil, Decode_Fault{.Bad_Sentinel, sentinel, 0} // includes #unserializable and unknown #keys
}

// ---------------------------------------------------------------------------
// Trace
// ---------------------------------------------------------------------------

@(private = "file", thread_local)
fault_detail_buf: [512]byte

// Parses an ITF trace. On error the trace is fully released and *t is zeroed.
parse_trace :: proc(t: ^Trace, data: []byte, backing: mem.Allocator) -> Decode_Error {
    err := parse_trace_inner(t, data, backing)
    if f, failed := err.?; failed {
        // detail may borrow from the arena that is about to be released; copy it
        // (truncated) into a per-thread buffer that outlives the trace. It stays
        // valid until the next parse_trace failure on the same thread.
        n := copy(fault_detail_buf[:], f.detail)
        f.detail = string(fault_detail_buf[:n])
        destroy_trace(t)
        return f
    }
    return nil
}

@(private = "file")
parse_trace_inner :: proc(t: ^Trace, data: []byte, backing: mem.Allocator) -> (err: Decode_Error) {
    t^ = {}
    mem.dynamic_arena_init(&t.arena, backing, backing)
    arena := mem.dynamic_arena_allocator(&t.arena)

    root := json_parse(data, arena) or_return
    obj, is_obj := root.(Json_Object)
    if !is_obj { return Decode_Fault{.Bad_Trace, "trace must be a JSON object", 0} }
    for m in obj {
        switch m.key {
        case "#meta", "vars", "states", "loop":
        case: return Decode_Fault{.Bad_Trace, m.key, 0} // unknown top-level key
        }
    }
    states_j, has_states := object_get(obj, "states")
    if !has_states { return Decode_Fault{.Missing_Field, "states", 0} }
    states_a, is_arr := states_j.(Json_Array)
    if !is_arr { return type_err("states must be an array") }
    t.states = alloc_n(Value, len(states_a), arena) or_return
    t.state_meta = alloc_n(Record, len(states_a), arena) or_return
    for s, i in states_a {
        so, is_obj := s.(Json_Object)
        if !is_obj { return type_err("state must be a record") }
        // Quint tags each state with {"#meta": {"index": n}}; it is not a state variable.
        kept := alloc_n(Json_Member, len(so), arena) or_return
        n := 0
        for m in so {
            if m.key == "#meta" {
                mv := itf_from_json(m.value, arena) or_return
                rec, rok := mv.(Record)
                if !rok { return type_err("state #meta must be an object") }
                t.state_meta[i] = rec
            } else {
                kept[n] = m
                n += 1
            }
        }
        v := itf_from_json(Json_Object(kept[:n]), arena) or_return
        // A sentinel object ({"#set":..}, {"#tup":..}, ...) is not a record.
        if _, is_rec := v.(Record); !is_rec { return type_err("state must be a record") }
        t.states[i] = v
    }
    if vj, ok := object_get(obj, "vars"); ok {
        va, vok := vj.(Json_Array)
        if !vok { return type_err("vars must be an array") }
        t.vars = alloc_n(string, len(va), arena) or_return
        for item, i in va {
            s, sok := item.(string)
            if !sok { return type_err("vars entry must be a string") }
            for prev in t.vars[:i] {
                if prev == s { return Decode_Fault{.Duplicate_Element, s, 0} }
            }
            t.vars[i] = s
        }
        // "vars" is the trace schema: every state has exactly these variables.
        for st in t.states {
            rec := st.(Record)
            for name in t.vars {
                if _, found := record_get(rec, name); !found { return Decode_Fault{.Missing_Field, name, 0} }
            }
            for f in rec {
                known := false
                for name in t.vars { if name == f.name { known = true; break } }
                if !known { return Decode_Fault{.Unexpected_Field, f.name, 0} }
            }
        }
    }
    if mj, ok := object_get(obj, "#meta"); ok {
        mv := itf_from_json(mj, arena) or_return
        rec, rok := mv.(Record)
        if !rok { return type_err("#meta must be an object") }
        t.meta = rec
    }
    if lj, ok := object_get(obj, "loop"); ok {
        li, lok := lj.(Json_Int)
        if !lok { return type_err("loop must be an integer") }
        n, nok := to_int(Big_Int(li))
        if !nok || n < 0 || n >= len(t.states) { return Decode_Fault{.Overflow, "loop out of range", 0} }
        t.loop = n
    }
    return
}

destroy_trace :: proc(t: ^Trace) {
    mem.dynamic_arena_destroy(&t.arena)
    t^ = {}
}

read_trace :: proc(t: ^Trace, path: string, backing: mem.Allocator) -> (err: Decode_Error, os_err: os.Error) {
    data, rerr := os.read_entire_file(path, backing)
    if rerr != nil { return {}, rerr }
    defer delete(data, backing)
    return parse_trace(t, data, backing), nil
}

// ---------------------------------------------------------------------------
// Typed accessors. All fail closed with Type_Mismatch.
// ---------------------------------------------------------------------------

expect_bool :: proc(v: Value) -> (bool, Decode_Error) {
    if b, ok := v.(bool); ok { return b, {} }
    return false, type_err("expected bool")
}

expect_string :: proc(v: Value) -> (string, Decode_Error) {
    if s, ok := v.(string); ok { return s, {} }
    return "", type_err("expected string")
}

expect_big :: proc(v: Value) -> (Big_Int, Decode_Error) {
    if b, ok := v.(Big_Int); ok { return b, {} }
    return "", type_err("expected integer")
}

// Checked integer decode into any fixed-width type, e.g. expect_int(v, u32).
expect_int :: proc(v: Value, $T: typeid) -> (r: T, err: Decode_Error) {
    b := expect_big(v) or_return
    n, ok := big_to_int(b, T)
    if !ok { return 0, Decode_Fault{.Overflow, string(b), 0} }
    return n, {}
}

expect_list :: proc(v: Value) -> (List, Decode_Error) {
    if l, ok := v.(List); ok { return l, {} }
    return nil, type_err("expected list")
}

expect_tuple :: proc(v: Value, arity: int) -> (Tuple, Decode_Error) {
    t, ok := v.(Tuple)
    if !ok { return nil, type_err("expected tuple") }
    if len(t) != arity { return nil, type_err("tuple arity mismatch") }
    return t, {}
}

expect_set :: proc(v: Value) -> (Set, Decode_Error) {
    if s, ok := v.(Set); ok { return s, {} }
    return nil, type_err("expected set")
}

expect_map :: proc(v: Value) -> (Map, Decode_Error) {
    if m, ok := v.(Map); ok { return m, {} }
    return nil, type_err("expected map")
}

expect_record :: proc(v: Value) -> (Record, Decode_Error) {
    if r, ok := v.(Record); ok { return r, {} }
    return nil, type_err("expected record")
}

require_field :: proc(r: Record, name: string) -> (Value, Decode_Error) {
    if v, ok := record_get(r, name); ok { return v, {} }
    return nil, Decode_Fault{.Missing_Field, name, 0}
}

// Fails unless the record has exactly the listed fields.
require_exact_fields :: proc(r: Record, names: []string) -> Decode_Error {
    for n in names {
        if _, ok := record_get(r, n); !ok { return Decode_Fault{.Missing_Field, n, 0} }
    }
    for f in r {
        known := false
        for n in names { if n == f.name { known = true; break } }
        if !known { return Decode_Fault{.Unexpected_Field, f.name, 0} }
    }
    return {}
}

// Decodes a Quint sum-type value {"tag": T, "value": payload}. The record must
// have exactly the keys tag and value, and T must be one of tags.
decode_variant :: proc(v: Value, tags: []string) -> (index: int, payload: Value, err: Decode_Error) {
    rec := expect_record(v) or_return
    require_exact_fields(rec, {"tag", "value"}) or_return
    tag_v, _ := record_get(rec, "tag")
    tag := expect_string(tag_v) or_return
    for t, i in tags {
        if t == tag {
            payload, _ = record_get(rec, "value")
            return i, payload, {}
        }
    }
    return -1, nil, Decode_Fault{.Type_Mismatch, tag, 0}
}

// Unit variants carry the empty tuple {"#tup": []}.
expect_unit :: proc(v: Value) -> Decode_Error {
    _, err := expect_tuple(v, 0)
    return err
}

// Key/value pair used by generated decoders for Quint maps.
Entry :: struct($K, $V: typeid) {
    key:   K,
    value: V,
}

// Allocates a slice from a decoder allocator, failing closed.
alloc_slice :: proc($T: typeid, n: int, allocator: mem.Allocator) -> ([]T, Decode_Error) {
    return alloc_n(T, n, allocator)
}

// Field lookup for records already validated with require_exact_fields.
field_value :: proc(r: Record, name: string) -> Value {
    v, _ := record_get(r, name)
    return v
}

// Prefixes the error detail with the field or index it occurred in (temp-allocated).
in_field :: proc(e: Decode_Error, name: string) -> Decode_Error {
    f, failed := e.?
    if !failed { return nil }
    f.detail = fmt.tprintf("%s/%s", name, f.detail)
    return f
}

in_index :: proc(e: Decode_Error, i: int) -> Decode_Error {
    f, failed := e.?
    if !failed { return nil }
    f.detail = fmt.tprintf("[%d]/%s", i, f.detail)
    return f
}

error_string :: proc(e: Decode_Error) -> string {
    f, failed := e.?
    if !failed { return "ok" }
    return fmt.tprintf("%v: %s (offset %d)", f.kind, f.detail, f.offset)
}
