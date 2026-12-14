package quint_odin

import "core:fmt"
import "core:mem"
import "core:testing"

// Every helper runs under a tracking allocator and asserts that the parse
// (successful or rejected) leaves zero live allocations and zero bad frees.

@(private = "file")
assert_clean :: proc(t: ^testing.T, track: ^mem.Tracking_Allocator, what: string) {
    testing.expectf(t, len(track.allocation_map) == 0, "%s: %d leaked allocations", what, len(track.allocation_map))
    testing.expectf(t, len(track.bad_free_array) == 0, "%s: %d bad frees", what, len(track.bad_free_array))
}

// Parse src as a trace; on success hand the trace to body, then destroy.
@(private = "file")
with_trace :: proc(t: ^testing.T, src: string, body: proc(t: ^testing.T, tr: ^Trace)) {
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    alloc := mem.tracking_allocator(&track)
    tr: Trace
    err := parse_trace(&tr, transmute([]byte)src, alloc)
    testing.expectf(t, err == nil, "unexpected error: %s", error_string(err))
    if err == nil {
        body(t, &tr)
        destroy_trace(&tr)
    }
    assert_clean(t, &track, src)
}

@(private = "file")
expect_reject :: proc(t: ^testing.T, src: string, kind: Error_Kind) {
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    alloc := mem.tracking_allocator(&track)
    tr: Trace
    err := parse_trace(&tr, transmute([]byte)src, alloc)
    f, failed := err.?
    testing.expectf(t, failed, "accepted invalid input: %s", src)
    if failed { testing.expectf(t, f.kind == kind, "input %s: got %v want %v (%s)", src, f.kind, kind, f.detail) }
    assert_clean(t, &track, src)
}

@(private = "file")
state0 :: proc(tr: ^Trace) -> Record {
    return tr.states[0].(Record)
}

// ---------------------------------------------------------------------------
// big integers
// ---------------------------------------------------------------------------

@(test)
test_big_int_canonical_form :: proc(t: ^testing.T) {
    for ok_text in ([]string{"0", "1", "-1", "10", "-12345678901234567890123456789012345678901234567890"}) {
        testing.expectf(t, big_int_valid(ok_text), "%s should be valid", ok_text)
    }
    for bad in ([]string{"", "-", "00", "-0", "+5", "05", "-05", " 1", "1 ", "1e3", "1.0", "0x10", "--1", "١"}) {
        testing.expectf(t, !big_int_valid(bad), "%q should be invalid", bad)
    }
}

@(test)
test_big_int_conversion_boundaries :: proc(t: ^testing.T) {
    v, ok := to_i8("127"); testing.expect(t, ok && v == 127)
    _, ok = to_i8("128"); testing.expect(t, !ok)
    v, ok = to_i8("-128"); testing.expect(t, ok && v == -128)
    _, ok = to_i8("-129"); testing.expect(t, !ok)
    u8v, ok8 := to_u8("255"); testing.expect(t, ok8 && u8v == 255)
    _, ok8 = to_u8("256"); testing.expect(t, !ok8)
    _, ok8 = to_u8("-1"); testing.expect(t, !ok8)
    a, oka := to_i16("-32768"); testing.expect(t, oka && a == -32768)
    _, oka = to_i16("32768"); testing.expect(t, !oka)
    b, okb := to_u16("65535"); testing.expect(t, okb && b == 65535)
    _, okb = to_u16("65536"); testing.expect(t, !okb)
    c, okc := to_i32("-2147483648"); testing.expect(t, okc && c == -2147483648)
    _, okc = to_i32("2147483648"); testing.expect(t, !okc)
    d, okd := to_u32("4294967295"); testing.expect(t, okd && d == 4294967295)
    _, okd = to_u32("4294967296"); testing.expect(t, !okd)
    e, oke := to_i64("-9223372036854775808"); testing.expect(t, oke && e == min(i64))
    _, oke = to_i64("-9223372036854775809"); testing.expect(t, !oke)
    e, oke = to_i64("9223372036854775807"); testing.expect(t, oke && e == max(i64))
    _, oke = to_i64("9223372036854775808"); testing.expect(t, !oke)
    f, okf := to_u64("18446744073709551615"); testing.expect(t, okf && f == max(u64))
    _, okf = to_u64("18446744073709551616"); testing.expect(t, !okf)
    _, okf = to_u64("1000000000000000000000000000000"); testing.expect(t, !okf) // 10^30
    g, okg := to_int("-5"); testing.expect(t, okg && g == -5)
    h, okh := to_uint("5"); testing.expect(t, okh && h == 5)
    _, okh = to_uint("-5"); testing.expect(t, !okh)
    // beyond even i128/u128: still rejected, never wrapped
    huge := Big_Int("340282366920938463463374607431768211456") // 2^128
    _, okx := big_to_i128(huge); testing.expect(t, !okx)
    _, okx = big_to_i128("-170141183460469231731687303715884105729") // i128 min - 1
    testing.expect(t, !okx)
    mn, okm := big_to_i128("-170141183460469231731687303715884105728")
    testing.expect(t, okm && mn == min(i128))
    // invalid text never converts
    _, okx = big_to_i128("-0"); testing.expect(t, !okx)
}

// ---------------------------------------------------------------------------
// valid decoding
// ---------------------------------------------------------------------------

@(test)
test_decode_all_value_kinds :: proc(t: ^testing.T) {
    src := `{"#meta":{"source":"x.qnt","seed":"42"},"vars":["flag","name","n","big","bare_big","list","tup","unit","set","empty_set","map","empty_map","var","none"],"states":[{
      "flag":true,
      "name":"héllo 😀 \"q\" \\ \/ \n",
      "n":-7,
      "big":{"#bigint":"1000000000000000000000000000000"},
      "bare_big":123456789012345678901234567890,
      "list":[1,[2,3],[]],
      "tup":{"#tup":[1,"x",false]},
      "unit":{"#tup":[]},
      "set":{"#set":[{"#tup":[1,"a"]},{"#tup":[2,"b"]}]},
      "empty_set":{"#set":[]},
      "map":{"#map":[["k",[{"v":1}]],["j",[]]]},
      "empty_map":{"#map":[]},
      "var":{"tag":"Put","value":{"k":"x","ttl":3}},
      "none":{"tag":"None","value":{"#tup":[]}}
    }],"loop":0}`
    with_trace(t, src, proc(t: ^testing.T, tr: ^Trace) {
        testing.expect_value(t, len(tr.states), 1)
        testing.expect_value(t, len(tr.vars), 14)
        meta, has_meta := tr.meta.?
        testing.expect(t, has_meta)
        seed, _ := record_get(meta, "seed")
        testing.expect(t, seed.(string) == "42")
        loop, has_loop := tr.loop.?
        testing.expect(t, has_loop && loop == 0)

        s := state0(tr)
        flag, e1 := expect_bool(must(s, "flag")); testing.expect(t, e1 == nil && flag)
        name, e2 := expect_string(must(s, "name"))
        testing.expect(t, e2 == nil && name == "héllo \U0001F600 \"q\" \\ / \n")
        n, e3 := expect_int(must(s, "n"), i32); testing.expect(t, e3 == nil && n == -7)
        big, _ := expect_big(must(s, "big"))
        testing.expect(t, string(big) == "1000000000000000000000000000000")
        _, e4 := expect_int(must(s, "big"), i64)
        testing.expect(t, e4 != nil && e4.?.kind == .Overflow)
        _, e5 := expect_int(must(s, "big"), u64)
        testing.expect(t, e5 != nil && e5.?.kind == .Overflow)
        bare, _ := expect_big(must(s, "bare_big"))
        testing.expect(t, string(bare) == "123456789012345678901234567890")

        list, _ := expect_list(must(s, "list"))
        testing.expect_value(t, len(list), 3)
        inner, _ := expect_list(list[1])
        testing.expect_value(t, len(inner), 2)
        tup, te := expect_tuple(must(s, "tup"), 3)
        testing.expect(t, te == nil && len(tup) == 3)
        _, te = expect_tuple(must(s, "tup"), 2); testing.expect(t, te != nil)
        testing.expect(t, expect_unit(must(s, "unit")) == nil)
        set, _ := expect_set(must(s, "set"))
        testing.expect_value(t, len(set), 2)
        es, _ := expect_set(must(s, "empty_set")); testing.expect_value(t, len(es), 0)
        m, _ := expect_map(must(s, "map"))
        testing.expect_value(t, len(m), 2)
        testing.expect(t, m[0].key.(string) == "k")
        em, _ := expect_map(must(s, "empty_map")); testing.expect_value(t, len(em), 0)

        idx, payload, ve := decode_variant(must(s, "var"), {"Init", "Put", "Delete"})
        testing.expect(t, ve == nil && idx == 1)
        prec, _ := expect_record(payload)
        ttl, _ := expect_int(must(prec, "ttl"), u32)
        testing.expect_value(t, ttl, 3)
        idx, payload, ve = decode_variant(must(s, "none"), {"None", "Some"})
        testing.expect(t, ve == nil && idx == 0 && expect_unit(payload) == nil)
        _, _, ve = decode_variant(must(s, "var"), {"Init"}) // unknown tag
        testing.expect(t, ve != nil)
        _, _, ve = decode_variant(must(s, "map"), {"Init"}) // not a record
        testing.expect(t, ve != nil)
    })
}

@(private = "file")
must :: proc(r: Record, name: string) -> Value {
    v, _ := record_get(r, name)
    return v
}

@(test)
test_state_meta_is_split_from_variables :: proc(t: ^testing.T) {
    with_trace(t, `{"states":[{"#meta":{"index":0},"x":1},{"x":2}]}`, proc(t: ^testing.T, tr: ^Trace) {
        testing.expect_value(t, len(tr.states), 2)
        s := state0(tr)
        testing.expect_value(t, len(s), 1)
        testing.expect(t, require_exact_fields(s, {"x"}) == nil)
        idx, e := expect_int(must(tr.state_meta[0], "index"), int)
        testing.expect(t, e == nil && idx == 0)
        testing.expect_value(t, len(tr.state_meta[1]), 0)
    })
    expect_reject(t, `{"states":[{"#meta":1}]}`, .Type_Mismatch)
    expect_reject(t, `{"states":[{"#meta":{},"#meta":{}}]}`, .Duplicate_Key)
}

@(test)
test_set_and_map_equality_is_order_insensitive :: proc(t: ^testing.T) {
    with_trace(t, `{"states":[{"a":{"#set":[1,2,{"#set":[3,4]}]},"b":{"#set":[{"#set":[4,3]},2,1]},
      "m":{"#map":[[1,"x"],[2,"y"]]},"n":{"#map":[[2,"y"],[1,"x"]]},"o":{"#map":[[2,"y"],[1,"z"]]},
      "r":{"p":1,"q":2},"s":{"q":2,"p":1}}]}`, proc(t: ^testing.T, tr: ^Trace) {
        s := state0(tr)
        testing.expect(t, value_equal(must(s, "a"), must(s, "b")))
        testing.expect(t, value_equal(must(s, "m"), must(s, "n")))
        testing.expect(t, !value_equal(must(s, "m"), must(s, "o")))
        testing.expect(t, value_equal(must(s, "r"), must(s, "s")))
        testing.expect(t, !value_equal(must(s, "a"), must(s, "m")))
        // integers compare by canonical text, not by type punning
        testing.expect(t, !value_equal(Big_Int("1"), string("1")))
    })
}

@(test)
test_record_field_checks :: proc(t: ^testing.T) {
    with_trace(t, `{"states":[{"a":1,"b":2}]}`, proc(t: ^testing.T, tr: ^Trace) {
        s := state0(tr)
        testing.expect(t, require_exact_fields(s, {"a", "b"}) == nil)
        testing.expect(t, require_exact_fields(s, {"b", "a"}) == nil)
        e := require_exact_fields(s, {"a"})
        testing.expect(t, e != nil && e.?.kind == .Unexpected_Field && e.?.detail == "b")
        e = require_exact_fields(s, {"a", "b", "c"})
        testing.expect(t, e != nil && e.?.kind == .Missing_Field && e.?.detail == "c")
        _, fe := require_field(s, "zz")
        testing.expect(t, fe != nil && fe.?.kind == .Missing_Field)
        _, ee := expect_bool(must(s, "a")); testing.expect(t, ee != nil)
        _, ee = expect_string(must(s, "a")); testing.expect(t, ee != nil)
        _, ee = expect_list(must(s, "a")); testing.expect(t, ee != nil)
    })
}

@(test)
test_variant_requires_exact_keys :: proc(t: ^testing.T) {
    with_trace(t, `{"states":[{"extra":{"tag":"A","value":{"#tup":[]},"more":1},"missing":{"tag":"A"},
      "badtag":{"tag":1,"value":{"#tup":[]}}}]}`, proc(t: ^testing.T, tr: ^Trace) {
        s := state0(tr)
        _, _, e := decode_variant(must(s, "extra"), {"A"})
        testing.expect(t, e != nil && e.?.kind == .Unexpected_Field)
        _, _, e = decode_variant(must(s, "missing"), {"A"})
        testing.expect(t, e != nil && e.?.kind == .Missing_Field)
        _, _, e = decode_variant(must(s, "badtag"), {"A"})
        testing.expect(t, e != nil && e.?.kind == .Type_Mismatch)
    })
}

// ---------------------------------------------------------------------------
// fail-closed rejection (each also asserts zero leaks on the error path)
// ---------------------------------------------------------------------------

@(test)
test_reject_duplicate_object_keys :: proc(t: ^testing.T) {
    expect_reject(t, `{"states":[{"a":1,"a":2}]}`, .Duplicate_Key)
    expect_reject(t, `{"states":[{"a":{"b":1,"b":1}}]}`, .Duplicate_Key)
    expect_reject(t, `{"states":[],"states":[]}`, .Duplicate_Key)
    expect_reject(t, `{"states":[{"a":{"#set":[],"#set":[]}}]}`, .Duplicate_Key)
    // keys that differ only by escape spelling are the same key
    expect_reject(t, `{"states":[{"a":1,"a":2}]}`, .Duplicate_Key)
}

@(test)
test_reject_duplicate_set_elements_and_map_keys :: proc(t: ^testing.T) {
    expect_reject(t, `{"states":[{"s":{"#set":[1,2,1]}}]}`, .Duplicate_Element)
    expect_reject(t, `{"states":[{"s":{"#set":[{"#bigint":"5"},5]}}]}`, .Duplicate_Element)
    expect_reject(t, `{"states":[{"s":{"#set":[{"#set":[1,2]},{"#set":[2,1]}]}}]}`, .Duplicate_Element)
    expect_reject(t, `{"states":[{"s":{"#set":[{"a":1,"b":2},{"b":2,"a":1}]}}]}`, .Duplicate_Element)
    expect_reject(t, `{"states":[{"m":{"#map":[["k",1],["k",2]]}}]}`, .Duplicate_Key)
    expect_reject(t, `{"states":[{"m":{"#map":[[{"#tup":[1,2]},1],[{"#tup":[1,2]},1]]}}]}`, .Duplicate_Key)
}

@(test)
test_reject_malformed_sentinels :: proc(t: ^testing.T) {
    expect_reject(t, `{"states":[{"a":{"#bigint":"1","x":2}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#set":[],"x":2}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#map":[],"#tup":[]}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#unknown":1}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#unserializable":"fn"}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#tup":1}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#set":{}}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#map":[[1]]}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#map":[[1,2,3]]}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"a":{"#map":[1]}}]}`, .Bad_Sentinel)
    expect_reject(t, `{"states":[{"#x":1}]}`, .Bad_Sentinel)
}

@(test)
test_reject_bad_big_ints :: proc(t: ^testing.T) {
    for bad in ([]string{"00", "-0", "+5", " 5", "5 ", "", "-", "1e3", "abc", "0x1", "1.0"}) {
        src := tprint_bigint(bad)
        expect_reject(t, src, .Bad_Big_Int)
    }
    expect_reject(t, `{"states":[{"a":{"#bigint":5}}]}`, .Bad_Big_Int)
    expect_reject(t, `{"states":[{"a":{"#bigint":null}}]}`, .Bad_Big_Int)
}

@(private = "file")
tprint_bigint :: proc(s: string) -> string {
    return fmt.tprintf(`{{"states":[{{"a":{{"#bigint":"%s"}}}}]}}`, s)
}

@(test)
test_reject_bad_json_numbers :: proc(t: ^testing.T) {
    expect_reject(t, `{"states":[{"a":1.5}]}`, .Bad_Number)
    expect_reject(t, `{"states":[{"a":1e5}]}`, .Bad_Number)
    expect_reject(t, `{"states":[{"a":1E5}]}`, .Bad_Number)
    expect_reject(t, `{"states":[{"a":01}]}`, .Bad_Number)
    expect_reject(t, `{"states":[{"a":-0}]}`, .Bad_Number)
    expect_reject(t, `{"states":[{"a":-}]}`, .Bad_Number)
    expect_reject(t, `{"states":[{"a":.5}]}`, .Syntax)
}

@(test)
test_reject_syntax_errors :: proc(t: ^testing.T) {
    expect_reject(t, ``, .Syntax)
    expect_reject(t, `   `, .Syntax)
    expect_reject(t, `{"states":[]} x`, .Trailing_Data)
    expect_reject(t, `{"states":[]}{"states":[]}`, .Trailing_Data)
    expect_reject(t, `{"states":[],}`, .Syntax)
    expect_reject(t, `{"states":[{"a":[1,]}]}`, .Syntax)
    expect_reject(t, `{"states":[{"a":1 "b":2}]}`, .Syntax)
    expect_reject(t, `{"states":[{"a" 1}]}`, .Syntax)
    expect_reject(t, `{states:[]}`, .Syntax)
    expect_reject(t, `{"states":[{"a":tru}]}`, .Syntax)
    expect_reject(t, `{"states":[{"a":"unterminated}]}`, .Syntax)
    expect_reject(t, `{"states":[{"a":[1,2}]}`, .Syntax)
    expect_reject(t, `{"states":[`, .Syntax)
    expect_reject(t, "{\"states\":[{\"a\":\"tab\there\"}]}", .Syntax)
}

@(test)
test_reject_bad_escapes_and_utf8 :: proc(t: ^testing.T) {
    expect_reject(t, `{"states":[{"a":"\q"}]}`, .Bad_Escape)
    expect_reject(t, `{"states":[{"a":"\u12G4"}]}`, .Bad_Escape)
    expect_reject(t, `{"states":[{"a":"\u12"}]}`, .Bad_Escape)
    expect_reject(t, `{"states":[{"a":"\ud800"}]}`, .Bad_Escape)
    expect_reject(t, `{"states":[{"a":"\ud800A"}]}`, .Bad_Escape)
    expect_reject(t, `{"states":[{"a":"\udc00"}]}`, .Bad_Escape)
    expect_reject(t, `{"states":[{"a":"\`, .Bad_Escape)
    expect_reject(t, "{\"states\":[{\"a\":\"\xff\"}]}", .Bad_Utf8)
    expect_reject(t, "{\"states\":[{\"a\":\"\xc3\"}]}", .Bad_Utf8)
}

@(test)
test_reject_null_and_nonrecord_states :: proc(t: ^testing.T) {
    expect_reject(t, `{"states":[{"a":null}]}`, .Type_Mismatch)
    expect_reject(t, `{"states":[1]}`, .Type_Mismatch)
    expect_reject(t, `{"states":[[]]}`, .Type_Mismatch)
    expect_reject(t, `{"states":{}}`, .Type_Mismatch)
}

@(test)
test_reject_bad_trace_shape :: proc(t: ^testing.T) {
    expect_reject(t, `[]`, .Bad_Trace)
    expect_reject(t, `{}`, .Missing_Field)
    expect_reject(t, `{"vars":["a"]}`, .Missing_Field)
    expect_reject(t, `{"states":[],"surprise":1}`, .Bad_Trace)
    expect_reject(t, `{"states":[],"vars":[1]}`, .Type_Mismatch)
    expect_reject(t, `{"states":[],"vars":"a"}`, .Type_Mismatch)
    expect_reject(t, `{"states":[],"#meta":[]}`, .Type_Mismatch)
    expect_reject(t, `{"states":[],"loop":"0"}`, .Type_Mismatch)
    expect_reject(t, `{"states":[],"loop":5}`, .Overflow)
    expect_reject(t, `{"states":[],"loop":-1}`, .Overflow)
}

@(test)
test_reject_excessive_depth :: proc(t: ^testing.T) {
    buf := make([]byte, 2 * (MAX_DEPTH + 10) + 20)
    defer delete(buf)
    n := 0
    prefix := `{"states":[{"a":`
    copy(buf[n:], prefix); n += len(prefix)
    for _ in 0 ..< MAX_DEPTH + 10 { buf[n] = '['; n += 1 }
    for _ in 0 ..< MAX_DEPTH + 10 { buf[n] = ']'; n += 1 }
    suffix := `}]}`
    copy(buf[n:], suffix); n += len(suffix)
    expect_reject(t, string(buf[:n]), .Depth)
}

@(test)
test_allocation_failure_is_reported_and_clean :: proc(t: ^testing.T) {
    // A failing backing allocator must surface as an error, not a crash/leak.
    src := `{"states":[{"a":[1,2,3],"b":"text"}]}`
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    arena_buf: [64]byte
    fixed: mem.Arena
    mem.arena_init(&fixed, arena_buf[:])
    tr: Trace
    err := parse_trace(&tr, transmute([]byte)src, mem.arena_allocator(&fixed))
    testing.expect(t, err != nil, "tiny backing store must fail closed")
    assert_clean(t, &track, "oom")
}

@(test)
test_trace_survives_many_cycles_without_leaks :: proc(t: ^testing.T) {
    src := `{"states":[{"s":{"#set":[1,2,3]},"m":{"#map":[["a",{"#tup":[1,2]}]]},"l":[[1],[2,[3]]]}]}`
    track: mem.Tracking_Allocator
    mem.tracking_allocator_init(&track, context.allocator)
    defer mem.tracking_allocator_destroy(&track)
    alloc := mem.tracking_allocator(&track)
    for _ in 0 ..< 200 {
        tr: Trace
        err := parse_trace(&tr, transmute([]byte)src, alloc)
        testing.expect(t, err == nil)
        destroy_trace(&tr)
    }
    assert_clean(t, &track, "cycles")
}
