package quint_odin

// Strict RFC 8259 parser for ITF traces.
//
// Differences from core:encoding/json, all fail closed:
//   * duplicate object keys are rejected,
//   * numbers must be integers; their text is preserved verbatim (never f64),
//   * trailing data, control characters, bad escapes, lone surrogates and
//     invalid UTF-8 are rejected,
//   * nesting is bounded by MAX_DEPTH.
//
// Every allocation (strings, slices) uses the allocator passed to
// json_parse. Callers pass an arena allocator and free it as a whole, so
// error returns need no partial cleanup.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "core:unicode/utf16"

MAX_DEPTH :: 256

Error_Kind :: enum {
    None,
    Syntax,
    Trailing_Data,
    Duplicate_Key,
    Bad_Escape,
    Bad_Utf8,
    Bad_Number,
    Depth,
    Bad_Sentinel,
    Bad_Big_Int,
    Duplicate_Element,
    Missing_Field,
    Unexpected_Field,
    Type_Mismatch,
    Overflow,
    Bad_Trace,
    Out_Of_Memory,
}

// detail is a static string or a string borrowed from the decoded value /
// input; it never owns memory. offset is a byte offset for parse errors.
Decode_Fault :: struct {
    kind:   Error_Kind,
    detail: string,
    offset: int,
}
// nil means success, so `or_return` works across decoders.
Decode_Error :: Maybe(Decode_Fault)

Json_Null :: struct {}
// Integer literal in canonical JSON text form, e.g. "-12".
Json_Int :: distinct string
Json_Member :: struct {
    key:   string,
    value: Json_Value,
}
Json_Object :: distinct []Json_Member
Json_Array :: distinct []Json_Value
Json_Value :: union {
    Json_Null,
    bool,
    Json_Int,
    string,
    Json_Array,
    Json_Object,
}

@(private = "file")
Parser :: struct {
    data:  []byte,
    pos:   int,
    alloc: mem.Allocator,
}

// Allocator wrapper that records whether any allocation failed. Decoders
// build many slices/strings; instead of threading an error through every
// append, they check the guard once at the end (and at slice creation).
Alloc_Guard :: struct {
    backing: mem.Allocator,
    failed:  bool,
}

@(private = "file")
guard_proc :: proc(
    data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
    old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
    g := cast(^Alloc_Guard)data
    res, err := g.backing.procedure(g.backing.data, mode, size, alignment, old_memory, old_size, loc)
    #partial switch mode {
    case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
        if err != nil { g.failed = true }
    }
    return res, err
}

guard_allocator :: proc(g: ^Alloc_Guard) -> mem.Allocator {
    return mem.Allocator{procedure = guard_proc, data = rawptr(g)}
}

json_parse :: proc(data: []byte, allocator: mem.Allocator) -> (root: Json_Value, err: Decode_Error) {
    guard := Alloc_Guard{backing = allocator}
    p := Parser{data = data, alloc = guard_allocator(&guard)}
    skip_ws(&p)
    root, err = parse_value(&p, 0)
    if guard.failed { return nil, Decode_Fault{.Out_Of_Memory, "allocation failed", p.pos} }
    if err != nil { return nil, err }
    skip_ws(&p)
    if p.pos != len(p.data) {
        return nil, Decode_Fault{.Trailing_Data, "data after top-level value", p.pos}
    }
    return
}

@(private = "file")
fail :: proc(p: ^Parser, kind: Error_Kind, detail: string) -> Decode_Error {
    return Decode_Fault{kind, detail, p.pos}
}

@(private = "file")
skip_ws :: proc(p: ^Parser) {
    for p.pos < len(p.data) {
        switch p.data[p.pos] {
        case ' ', '\t', '\n', '\r': p.pos += 1
        case: return
        }
    }
}

@(private = "file")
parse_value :: proc(p: ^Parser, depth: int) -> (v: Json_Value, err: Decode_Error) {
    if depth > MAX_DEPTH { return nil, fail(p, .Depth, "nesting too deep") }
    if p.pos >= len(p.data) { return nil, fail(p, .Syntax, "unexpected end of input") }
    switch c := p.data[p.pos]; c {
    case '{': return parse_object(p, depth)
    case '[': return parse_array(p, depth)
    case '"':
        s := parse_string(p) or_return
        return s, {}
    case 't': literal(p, "true") or_return; return true, {}
    case 'f': literal(p, "false") or_return; return false, {}
    case 'n': literal(p, "null") or_return; return Json_Null{}, {}
    case '-', '0'..='9': return parse_int(p)
    }
    return nil, fail(p, .Syntax, "unexpected character")
}

@(private = "file")
literal :: proc(p: ^Parser, word: string) -> Decode_Error {
    if p.pos + len(word) > len(p.data) || string(p.data[p.pos:p.pos + len(word)]) != word {
        return fail(p, .Syntax, "invalid literal")
    }
    p.pos += len(word)
    return {}
}

@(private = "file")
parse_int :: proc(p: ^Parser) -> (v: Json_Value, err: Decode_Error) {
    start := p.pos
    if p.data[p.pos] == '-' { p.pos += 1 }
    digits := p.pos
    for p.pos < len(p.data) && p.data[p.pos] >= '0' && p.data[p.pos] <= '9' { p.pos += 1 }
    n := p.pos - digits
    if n == 0 { return nil, fail(p, .Bad_Number, "missing digits") }
    if p.data[digits] == '0' && n > 1 { return nil, fail(p, .Bad_Number, "leading zero") }
    if p.pos < len(p.data) {
        switch p.data[p.pos] {
        case '.', 'e', 'E': return nil, fail(p, .Bad_Number, "non-integer number")
        }
    }
    text := string(p.data[start:p.pos])
    // "-0" is valid JSON but has no canonical ITF integer form.
    if text == "-0" { return nil, fail(p, .Bad_Number, "negative zero") }
    dup, cerr := strings.clone(text, p.alloc)
    if cerr != nil { return nil, fail(p, .Out_Of_Memory, "allocation failed") }
    return Json_Int(dup), {}
}

@(private = "file")
hex4 :: proc(p: ^Parser) -> (r: u16, ok: bool) {
    if p.pos + 4 > len(p.data) { return 0, false }
    for i in 0 ..< 4 {
        c := p.data[p.pos + i]
        d: u16
        switch c {
        case '0'..='9': d = u16(c - '0')
        case 'a'..='f': d = u16(c - 'a') + 10
        case 'A'..='F': d = u16(c - 'A') + 10
        case: return 0, false
        }
        r = r << 4 | d
    }
    p.pos += 4
    return r, true
}

@(private = "file")
parse_string :: proc(p: ^Parser) -> (s: string, err: Decode_Error) {
    p.pos += 1 // opening quote
    b: strings.Builder
    strings.builder_init(&b, p.alloc)
    for {
        if p.pos >= len(p.data) { return "", fail(p, .Syntax, "unterminated string") }
        c := p.data[p.pos]
        switch {
        case c == '"':
            p.pos += 1
            return strings.to_string(b), {}
        case c < 0x20:
            return "", fail(p, .Syntax, "control character in string")
        case c == '\\':
            p.pos += 1
            if p.pos >= len(p.data) { return "", fail(p, .Bad_Escape, "truncated escape") }
            e := p.data[p.pos]
            p.pos += 1
            switch e {
            case '"': strings.write_byte(&b, '"')
            case '\\': strings.write_byte(&b, '\\')
            case '/': strings.write_byte(&b, '/')
            case 'b': strings.write_byte(&b, '\b')
            case 'f': strings.write_byte(&b, '\f')
            case 'n': strings.write_byte(&b, '\n')
            case 'r': strings.write_byte(&b, '\r')
            case 't': strings.write_byte(&b, '\t')
            case 'u':
                hi, ok := hex4(p)
                if !ok { return "", fail(p, .Bad_Escape, "bad \\u escape") }
                r := rune(hi)
                if utf16.is_surrogate(r) {
                    if hi >= 0xDC00 { return "", fail(p, .Bad_Escape, "lone low surrogate") }
                    if p.pos + 2 > len(p.data) || p.data[p.pos] != '\\' || p.data[p.pos + 1] != 'u' {
                        return "", fail(p, .Bad_Escape, "lone high surrogate")
                    }
                    p.pos += 2
                    lo, ok2 := hex4(p)
                    if !ok2 || lo < 0xDC00 || lo > 0xDFFF {
                        return "", fail(p, .Bad_Escape, "bad surrogate pair")
                    }
                    r = utf16.decode_surrogate_pair(rune(hi), rune(lo))
                }
                strings.write_rune(&b, r)
            case:
                return "", fail(p, .Bad_Escape, "unknown escape")
            }
        case c < 0x80:
            strings.write_byte(&b, c)
            p.pos += 1
        case:
            r, size := utf8.decode_rune(p.data[p.pos:])
            if r == utf8.RUNE_ERROR && size <= 1 { return "", fail(p, .Bad_Utf8, "invalid UTF-8") }
            strings.write_string(&b, string(p.data[p.pos:p.pos + size]))
            p.pos += size
        }
    }
}

@(private = "file")
parse_array :: proc(p: ^Parser, depth: int) -> (v: Json_Value, err: Decode_Error) {
    p.pos += 1
    items := make([dynamic]Json_Value, p.alloc)
    skip_ws(p)
    if p.pos < len(p.data) && p.data[p.pos] == ']' {
        p.pos += 1
        return Json_Array(items[:]), {}
    }
    for {
        skip_ws(p)
        item := parse_value(p, depth + 1) or_return
        append(&items, item)
        skip_ws(p)
        if p.pos >= len(p.data) { return nil, fail(p, .Syntax, "unterminated array") }
        switch p.data[p.pos] {
        case ',': p.pos += 1
        case ']':
            p.pos += 1
            return Json_Array(items[:]), {}
        case: return nil, fail(p, .Syntax, "expected , or ] in array")
        }
    }
}

@(private = "file")
parse_object :: proc(p: ^Parser, depth: int) -> (v: Json_Value, err: Decode_Error) {
    p.pos += 1
    members := make([dynamic]Json_Member, p.alloc)
    skip_ws(p)
    if p.pos < len(p.data) && p.data[p.pos] == '}' {
        p.pos += 1
        return Json_Object(members[:]), {}
    }
    for {
        skip_ws(p)
        if p.pos >= len(p.data) || p.data[p.pos] != '"' {
            return nil, fail(p, .Syntax, "expected object key")
        }
        key_pos := p.pos
        key := parse_string(p) or_return
        for m in members {
            if m.key == key {
                return nil, Decode_Fault{.Duplicate_Key, key, key_pos}
            }
        }
        skip_ws(p)
        if p.pos >= len(p.data) || p.data[p.pos] != ':' { return nil, fail(p, .Syntax, "expected :") }
        p.pos += 1
        skip_ws(p)
        value := parse_value(p, depth + 1) or_return
        append(&members, Json_Member{key, value})
        skip_ws(p)
        if p.pos >= len(p.data) { return nil, fail(p, .Syntax, "unterminated object") }
        switch p.data[p.pos] {
        case ',': p.pos += 1
        case '}':
            p.pos += 1
            return Json_Object(members[:]), {}
        case: return nil, fail(p, .Syntax, "expected , or } in object")
        }
    }
}
