#+test
package sigv4

// The header part of a signed request, on every short value and every short list of headers. The
// expected text is written here from the definitions in fold/proofs: `words` and `join` for a value,
// `valuesOf`, `commas` and `line` for a list. fold/proofs/Block.lean says what follows from them.

import "core:strings"
import "core:testing"
import "fold"

@(private = "file")
SYMBOLS :: "\t a,\xc2\xa0"

@(private = "file")
LONGEST :: 6

// collapsed is the rule of fold/proofs/Words.lean: the words of v with one space between them.
@(private = "file")
collapsed :: proc(v: string) -> string {
	return strings.join(ascii_fields(v), " ", context.temp_allocator)
}

// every_value calls check with every text of up to LONGEST symbols that begins with first, and
// returns their number.
@(private = "file")
every_value :: proc(t: ^testing.T, first: int, check: proc(b: ^Buf, v: string) -> bool) -> (texts: int) {
	b: Buf
	buf_init(&b, context.allocator)
	defer buf_destroy(&b)
	symbols := SYMBOLS
	total := 1
	for length in 1 ..= LONGEST {
		for code in 0 ..< total {
			text: [LONGEST]u8
			text[0] = symbols[first]
			rest := code
			for i in 1 ..< length {
				text[i] = symbols[rest % len(SYMBOLS)]
				rest /= len(SYMBOLS)
			}
			v := string(text[:length])
			if !testing.expectf(t, check(&b, v), "%q gives %q", v, buf_string(&b)) { return }
			texts += 1
			free_all(context.temp_allocator)
		}
		total *= len(SYMBOLS)
	}
	return
}

@(private = "file")
collapses_right :: proc(b: ^Buf, v: string) -> bool {
	buf_reset(b)
	put_collapsed(b, v)
	want := collapsed(v)
	if b.err != .None || buf_string(b) != want { return false }
	// A second pass changes nothing.
	buf_reset(b)
	put_collapsed(b, want)
	return b.err == .None && buf_string(b) == want
}

@(test)
test_collapse_every_short_value :: proc(t: ^testing.T) {
	b: Buf
	buf_init(&b, context.allocator)
	defer buf_destroy(&b)
	put_collapsed(&b, "")
	testing.expect_value(t, buf_string(&b), "")
	texts := 1
	for first in 0 ..< len(SYMBOLS) { texts += every_value(t, first, collapses_right) }
	testing.expect_value(t, texts, 55987)
}

@(test)
test_collapse_appends_and_starts_again :: proc(t: ^testing.T) {
	b: Buf
	buf_init(&b, context.allocator)
	defer buf_destroy(&b)
	for v in ([?]string{" a ", "\t", " b\tc ", ""}) {
		buf_put_byte(&b, '|')
		put_collapsed(&b, v)
	}
	testing.expect_value(t, buf_string(&b), "|a||b c|")
}

// A buffer with room for n bytes and no more keeps the first n and the error.
@(test)
test_collapse_keeps_the_allocation_error :: proc(t: ^testing.T) {
	value := "  ab \t c\t\td  "
	want := "ab c d"
	for room in 0 ..= len(want) + 1 {
		limited := Fail_Allocator{backing = context.allocator, remaining = 1}
		b: Buf
		made, e := make([dynamic]byte, 0, room, {procedure = fail_allocator_proc, data = &limited})
		if !testing.expect(t, e == nil) { return }
		b.data = made
		defer buf_destroy(&b)
		limited.remaining = 0
		put_collapsed(&b, value)
		testing.expect_value(t, b.err, Error.None if room >= len(want) else Error.Allocation)
		testing.expect_value(t, buf_string(&b), want[:min(room, len(want))])
		if b.err == .None { continue }
		limited.remaining = 9 // room again: the error stays, and nothing is added after the gap
		put_collapsed(&b, value)
		testing.expect_value(t, b.err, Error.Allocation)
		testing.expect_value(t, buf_string(&b), want[:room])
	}
}

// small is the rule for names, from the two alphabets.
@(private = "file")
small :: proc(c: u8) -> u8 {
	at := strings.index_byte("ABCDEFGHIJKLMNOPQRSTUVWXYZ", c)
	letters := "abcdefghijklmnopqrstuvwxyz"
	return c if at < 0 else letters[at]
}

// Two rules read the case of a name: eq_fold finds the values and strings.to_lower writes the name.
// If they differed for a byte of a token, a signed name would have no value.
@(test)
test_names_have_one_rule_for_case :: proc(t: ^testing.T) {
	for x in 0 ..< 256 {
		for y in 0 ..< 256 {
			a, b := [1]u8{u8(x)}, [1]u8{u8(y)}
			same := small(a[0]) == small(b[0])
			testing.expectf(t, eq_fold(string(a[:]), string(b[:])) == same, "%d and %d", x, y)
		}
		one := [1]u8{u8(x)}
		testing.expect_value(t, fold.lower(one[0]), small(one[0]))
		if !is_token_char(one[0]) { continue }
		lowered := strings.to_lower(string(one[:]), context.temp_allocator)
		testing.expectf(t, len(lowered) == 1 && lowered[0] == small(one[0]), "%d", x)
	}
	testing.expect(t, eq_fold("", "") && !eq_fold("a", "") && !eq_fold("ab", "a") && eq_fold("X-aMz", "x-AmZ") && !eq_fold("ab", "ac"))
}

// ------------------------------------------------------------ lists of headers

@(private = "file")
Pool :: [5]Header{{"A", "1"}, {"a", " 2  2"}, {"b", "3"}, {"B", " \t"}, {"a-", "4"}}

@(private = "file")
MOST :: 4

@(private = "file")
List :: struct {
	at:    [MOST]Header,
	count: int,
}

@(private = "file")
every_list :: proc(t: ^testing.T, check: proc(t: ^testing.T, l: List) -> bool) {
	pool := Pool
	total := 1
	lists := 0
	for count in 0 ..= MOST {
		for code in 0 ..< total {
			l := List{count = count}
			rest := code
			for i in 0 ..< count {
				l.at[i] = pool[rest % len(pool)]
				rest /= len(pool)
			}
			lists += 1
			if !check(t, l) { return }
			free_all(context.temp_allocator)
		}
		total *= len(pool)
	}
	testing.expect_value(t, lists, 781)
}

// signed returns the canonical request and the signature, both in temporary memory.
@(private = "file")
signed :: proc(t: ^testing.T, l: List) -> (text, signature: string, ok: bool) {
	l := l
	req := Request{"PUT", "https://h.example/k", l.at[:l.count]}
	trace: Trace
	head, e := sign_impl(req, test_creds(), "r1", payload_unsigned(), T_2013_05_24, context.temp_allocator, &trace)
	testing.expectf(t, e == .None, "%v: %v", l, e)
	return trace.canonical_request, trace.signature, e == .None && len(head.headers) == l.count + 4
}

@(private = "file")
lower_name :: proc(name: string) -> string {
	out := make([]u8, len(name), context.temp_allocator)
	for i in 0 ..< len(name) { out[i] = small(name[i]) }
	return string(out)
}

@(private = "file")
block_is_right :: proc(t: ^testing.T, l: List) -> bool {
	l := l
	text, _, ok := signed(t, l)
	if !ok { return false }
	all := make([dynamic]Header, context.temp_allocator)
	append(&all, ..l.at[:l.count])
	append(&all, Header{"x-amz-date", "20130524T000000Z"}, Header{"x-amz-content-sha256", "UNSIGNED-PAYLOAD"}, Header{"host", "h.example"})

	// The names in the signed text rise strictly and are exactly those of the headers.
	lines := strings.split(text, "\n", context.temp_allocator)
	names := strings.split(lines[len(lines) - 2], ";", context.temp_allocator)
	for name, i in names {
		if !testing.expectf(t, i == 0 || names[i - 1] < name, "%v: names %v", l, names) { return false }
		found := false
		for h in all { found ||= lower_name(h.name) == name }
		if !testing.expectf(t, found, "%v: %q belongs to no header", l, name) { return false }
	}
	for h in all {
		found := false
		for name in names { found ||= lower_name(h.name) == name }
		if !testing.expectf(t, found, "%v: %q is not signed", l, h.name) { return false }
	}

	want := strings.builder_make(context.temp_allocator)
	strings.write_string(&want, "PUT\n/k\n\n")
	for name in names {
		values := make([dynamic]string, context.temp_allocator)
		for h in all { if lower_name(h.name) == name { append(&values, collapsed(h.value)) } }
		strings.write_string(&want, name)
		strings.write_string(&want, ":")
		strings.write_string(&want, strings.join(values[:], ",", context.temp_allocator))
		strings.write_string(&want, "\n")
	}
	strings.write_string(&want, "\n")
	strings.write_string(&want, strings.join(names, ";", context.temp_allocator))
	strings.write_string(&want, "\nUNSIGNED-PAYLOAD")
	return testing.expectf(t, text == strings.to_string(want), "%v: %q, not %q", l, text, strings.to_string(want))
}

// Theorem `swap`: neighbours with different names may change places. For one name the order counts.
@(private = "file")
exchange_is_right :: proc(t: ^testing.T, l: List) -> bool {
	text, signature, ok := signed(t, l)
	if !ok { return false }
	for i in 1 ..< l.count {
		other := l
		other.at[i - 1], other.at[i] = l.at[i], l.at[i - 1]
		text2, signature2, ok2 := signed(t, other)
		if !ok2 { return false }
		x, y := l.at[i - 1], l.at[i]
		same := lower_name(x.name) != lower_name(y.name) || collapsed(x.value) == collapsed(y.value)
		if !testing.expectf(t, (text == text2) == same && (signature == signature2) == same, "%v: %d and %d exchanged", l, i - 1, i) {
			return false
		}
	}
	return true
}

@(test)
test_header_text_of_every_short_list :: proc(t: ^testing.T) { every_list(t, block_is_right) }

@(test)
test_exchanged_neighbours_of_every_short_list :: proc(t: ^testing.T) { every_list(t, exchange_is_right) }
