#+test
#+build darwin
package s3

import "core:crypto/sha2"
import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"

// ---------------------------------------------------------------- the text

@(test)
test_checksum_text_vectors :: proc(t: ^testing.T) {
	// From Python's hashlib and base64.
	empty, abc := sigv4.sha256(nil), sigv4.sha256(transmute([]u8)string("abc"))
	zero, ones, count: sigv4.Digest
	for i in 0 ..< 32 { ones[i], count[i] = 255, u8(i) }
	cases := [?]struct {
		digest: sigv4.Digest,
		text:   string,
	} {
		{empty, "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="},
		{abc, "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="},
		{zero, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="},
		{ones, "//////////////////////////////////////////8="},
		{count, "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="},
	}
	for item in cases {
		text := sha256_text(item.digest)
		testing.expect_value(t, string(text[:]), item.text)
		got, ok := sha256_read(item.text)
		testing.expect(t, ok && got == item.digest, item.text)
	}
}

@(test)
test_checksum_text_every_byte :: proc(t: ^testing.T) {
	base := sigv4.sha256(transmute([]u8)string("base"))
	for place in 0 ..< 32 {
		for v in 0 ..< 256 {
			digest := base
			digest[place] = u8(v)
			text := sha256_text(digest)
			want, _ := base64.encode(digest[:], allocator = context.temp_allocator)
			got, ok := sha256_read(string(text[:]))
			testing.expectf(t, string(text[:]) == want && ok && got == digest, "byte %d at %d: %s", v, place, string(text[:]))
		}
	}
}

// value_of is the test's own table of the letters; -1 is none.
@(private = "file")
value_of :: proc(b: u8) -> int {
	return strings.index_byte("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/", b)
}

@(test)
test_checksum_text_strict :: proc(t: ^testing.T) {
	base := sha256_text(sigv4.sha256(transmute([]u8)string("base")))
	for place in 0 ..< SHA256_TEXT {
		for v in 0 ..< 256 {
			text := base
			text[place] = u8(v)
			want := value_of(u8(v)) >= 0
			if place == 42 { want &= value_of(u8(v)) % 4 == 0 }
			if place == 43 { want = v == '=' }
			digest, ok := sha256_read(string(text[:]))
			testing.expectf(t, ok == want, "byte %d at %d: %v", v, place, ok)
			if ok {
				again := sha256_text(digest)
				testing.expectf(t, again == text, "byte %d at %d is not the text of its digest", v, place)
			} else {
				testing.expect(t, digest == {})
			}
		}
	}
	long: [51]u8
	for &b in long { b = 'A' }
	for n in 0 ..= 50 {
		for filled in ([2]bool{true, false}) { // with `=` at the end, and without
			text := long
			if filled && n > 0 { text[n - 1] = '=' }
			_, ok := sha256_read(string(text[:n]))
			testing.expectf(t, ok == (n == SHA256_TEXT && filled), "%d letters", n)
		}
	}
}

// ---------------------------------------------------------------- the headers

@(private = "file")
ABC :: "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0="
@(private = "file")
NOT_ABC :: "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
@(private = "file")
BROKEN :: "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0!"

@(test)
test_checksum_headers :: proc(t: ^testing.T) {
	V :: CHECKSUM_HEADER
	T :: CHECKSUM_TYPE_HEADER
	cases := [?]struct {
		name:   string,
		fields: []Header_Pair,
		said:   string,
	} {
		{"nothing", {}, "Nothing"},
		{"other headers", {{"x-amz-checksum-crc32", "AAAAAA=="}, {"etag", ABC}, {"x-amz-checksum-sha2567", ABC}}, "Nothing"},
		{"a type without a value", {{T, "FULL_OBJECT"}}, "Nothing"},
		{"two types without a value", {{T, "FULL_OBJECT"}, {T, "COMPOSITE"}}, "Nothing"},
		{"a value", {{V, ABC}}, "Whole"},
		{"a value and its type", {{T, "FULL_OBJECT"}, {V, ABC}}, "Whole"},
		{"any case", {{"X-Amz-Checksum-SHA256", ABC}, {"X-AMZ-CHECKSUM-TYPE", "Full_Object"}}, "Whole"},
		{"blanks", {{V, " \t" + ABC + "\t "}, {T, " FULL_OBJECT "}}, "Whole"},
		{"one part", {{V, ABC + "-1"}}, "Other"},
		{"many parts", {{V, ABC + "-10000"}, {T, "COMPOSITE"}}, "Other"},
		{"many parts and the wrong type", {{V, ABC + "-10000"}, {T, "FULL_OBJECT"}}, "Other"},
		{"no number", {{V, ABC + "-"}}, "Unreadable"},
		{"letters for the number", {{V, ABC + "-x"}}, "Unreadable"},
		{"a sign", {{V, ABC + "-+1"}}, "Unreadable"},
		{"a long number", {{V, ABC + "-123456"}}, "Unreadable"},
		{"no hyphen", {{V, ABC + "12"}}, "Unreadable"},
		{"broken digest of parts", {{V, BROKEN + "-2"}}, "Unreadable"},
		{"composite", {{V, ABC}, {T, "COMPOSITE"}}, "Other"},
		{"an unknown type", {{V, ABC}, {T, "FULL"}}, "Other"},
		{"an empty type", {{V, ABC}, {T, ""}}, "Other"},
		{"an empty value", {{V, ""}}, "Unreadable"},
		{"a broken value", {{V, BROKEN}}, "Unreadable"},
		{"a blank inside", {{V, "ungWv48Bz+pBQUDeXa4iI7 DYaOWF3qctBD/YfIAFa0="}}, "Unreadable"},
		{"hex", {{V, EMPTY_SHA256_HEX}}, "Unreadable"},
		{"a broken value of parts", {{V, BROKEN}, {T, "COMPOSITE"}}, "Unreadable"},
		{"two equal values", {{V, ABC}, {V, ABC}}, "Unreadable"},
		{"two values", {{V, ABC}, {"X-AMZ-CHECKSUM-SHA256", NOT_ABC}}, "Unreadable"},
		{"two types", {{V, ABC}, {T, "FULL_OBJECT"}, {T, "FULL_OBJECT"}}, "Unreadable"},
	}
	abc := sigv4.sha256(transmute([]u8)string("abc"))
	for item in cases {
		got := stated_sha256(item.fields)
		testing.expectf(t, fmt.tprint(got.said) == item.said, "%s: %v", item.name, got.said)
		testing.expectf(t, got.digest == (abc if item.said == "Whole" else {}), "%s: digest", item.name)
	}
}

// ---------------------------------------------------------------- PUT

@(private = "file")
Put_Call :: enum { Bytes, File }

@(private = "file")
put_abc :: proc(c: ^Client, call: Put_Call, path: string, fail: ^Failure, on := true) -> (Put_Result, Error) {
	if call == .File { return put_object_file(c, "example-bucket", "book", path, checksum = on, fail = fail) }
	return put_object_bytes(c, "example-bucket", "book", transmute([]u8)string("abc"), checksum = on, fail = fail)
}

@(private = "file")
abc_file :: proc(t: ^testing.T, name: string) -> (dir, path: string) {
	dir = fresh_dir(name)
	path = strings.concatenate({dir, "/abc"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, "abc") == nil)
	return
}

// signed_names is the list of signed headers of a request.
@(private = "file")
signed_names :: proc(r: Captured) -> string {
	text := field_of(r.fields, "authorization")
	from := strings.index(text, "SignedHeaders=")
	if from < 0 { return "" }
	text = text[from + len("SignedHeaders="):]
	return text[:max(strings.index_byte(text, ','), 0)]
}

@(private = "file")
is_signed :: proc(r: Captured, name: string) -> bool {
	for part in strings.split(signed_names(r), ";", context.temp_allocator) { if part == name { return true } }
	return false
}

@(private = "file")
names_checksum :: proc(r: Captured) -> bool {
	for f in r.fields { if strings.contains(strings.to_lower(f.name, context.temp_allocator), "checksum") { return true } }
	return false
}

@(test)
test_checksum_put_header :: proc(t: ^testing.T) {
	dir, path := abc_file(t, "checksum-put")
	defer os.remove_all(dir)
	for call in Put_Call {
		for on in ([2]bool{true, false}) {
			// The first attempt fails, so every attempt is seen to carry the header.
			etag := []http.Field{{"ETag", "\"v1\""}, {CHECKSUM_HEADER, ABC}}
			s := Script{steps = []Step{ok_step(503), ok_step(200, etag)}}
			c := new_client(t, &s, test_config())
			defer client_destroy(&c)
			p, e := put_abc(&c, call, path, nil, on)
			defer put_result_destroy(&p, c.allocator)
			testing.expectf(t, e == .None && p.etag == "v1" && p.size == 3 && p.checksum_confirmed == on, "%v: %v %v", call, e, p)
			testing.expect_value(t, len(s.captured), 2)
			for r in s.captured {
				testing.expect_value(t, string(r.body), "abc")
				testing.expect_value(t, field_of(r.fields, CHECKSUM_HEADER), ABC if on else "")
				testing.expect(t, is_signed(r, CHECKSUM_HEADER) == on && names_checksum(r) == on, signed_names(r))
			}
		}
	}
	// All other headers of a PUT go with it.
	s := Script{steps = []Step{ok_step(200)}}
	c := new_client(t, &s, test_config())
	defer client_destroy(&c)
	cond := Put_Conditions{if_match = "\"a\"", if_none_match = "\"b\""}
	p, e := put_object_bytes(&c, "example-bucket", "book", transmute([]u8)string("abc"), "text/plain", nil, cond, true)
	testing.expect(t, e == .None && !p.checksum_confirmed && !p.has_etag)
	r := s.captured[0].fields
	testing.expect(t, field_of(r, "content-type") == "text/plain" && field_of(r, "if-match") == "\"a\"" && field_of(r, "if-none-match") == "\"b\"" && field_of(r, CHECKSUM_HEADER) == ABC)
}

@(test)
test_checksum_put_answers :: proc(t: ^testing.T) {
	dir, path := abc_file(t, "checksum-answers")
	defer os.remove_all(dir)
	cases := [?]struct {
		name:      string,
		value:     []http.Field,
		confirmed: bool,
		differs:   bool,
	} {
		{"same", {{CHECKSUM_HEADER, ABC}}, true, false},
		{"none", {}, false, false},
		{"broken", {{CHECKSUM_HEADER, BROKEN}}, false, false},
		{"twice", {{CHECKSUM_HEADER, ABC}, {CHECKSUM_HEADER, ABC}}, false, false},
		{"parts", {{CHECKSUM_HEADER, NOT_ABC + "-2"}}, false, false},
		{"composite", {{CHECKSUM_HEADER, NOT_ABC}, {CHECKSUM_TYPE_HEADER, "COMPOSITE"}}, false, false},
		{"another", {{CHECKSUM_HEADER, NOT_ABC}, {CHECKSUM_TYPE_HEADER, "FULL_OBJECT"}}, false, true},
	}
	for item in cases {
		for call in Put_Call {
			for on in ([2]bool{true, false}) {
				for details in ([2]bool{true, false}) {
					fields := make([dynamic]http.Field, context.temp_allocator)
					append(&fields, http.Field{"ETag", "\"v1\""})
					append(&fields, ..item.value)
					s := Script{steps = []Step{ok_step(200, fields[:])}}
					c := new_client(t, &s, test_config())
					defer client_destroy(&c)
					f := Failure{digest_mismatch = !item.differs}
					defer failure_destroy(&f)
					p, e := put_abc(&c, call, path, &f if details else nil, on)
					defer put_result_destroy(&p, c.allocator)
					testing.expect_value(t, len(s.captured), 1)
					if on && item.differs {
						testing.expectf(t, e == .Invalid_Response && p == {}, "%s: %v %v", item.name, e, p)
						if details {
							testing.expectf(t, f.err == e && f.operation == .Put_Object && f.status == 200 && f.attempts == 1 && f.digest_mismatch && f.effect == .Committed, "%s: %v", item.name, f)
						}
					} else {
						testing.expectf(t, e == .None && p.etag == "v1" && p.checksum_confirmed == (on && item.confirmed), "%s: %v %v", item.name, e, p)
					}
				}
			}
		}
	}
}

@(test)
test_checksum_put_refused :: proc(t: ^testing.T) {
	dir, path := abc_file(t, "checksum-refused")
	defer os.remove_all(dir)
	for call in Put_Call {
		s := Script{steps = []Step{ok_step(400, nil, "<Error><Code>BadDigest</Code></Error>")}}
		c := new_client(t, &s, test_config())
		defer client_destroy(&c)
		f: Failure
		defer failure_destroy(&f)
		_, e := put_abc(&c, call, path, &f)
		testing.expectf(t, e == .Http_Error && f.code == "BadDigest" && f.attempts == 1 && f.effect == .None && !f.digest_mismatch, "%v: %v", call, f)
		testing.expect_value(t, len(s.captured), 1)
	}
}

// ---------------------------------------------------------------- reads

@(private = "file")
Read_Call :: enum { Bytes, File, Parts }

// Vault holds one object in up to two versions. The client has one worker, and the calling thread
// waits for it, so thread creation and join order every access.
@(private = "file")
Vault :: struct {
	size:     int,
	stated:   [2][]http.Field, // the checksum headers of each version
	version:  int,
	move_at:  int, // before this GET, counted from one, the second version comes
	damage:   int, // the byte of the object that arrives changed; -1: none
	cut:      int, // this GET, counted from one, breaks off
	heads, gets: int,
	asked:    int, // requests with the mode header
	wrong:    bool, // a request that carries or lacks what it should not
	ask_on:   Maybe(http.Method), // the only method that may ask
	length:   [16]u8,
}

@(private = "file")
VAULT_MAX :: 20
@(private = "file")
VAULT_TAGS := [2]string{"\"v1\"", "\"v2\""}

@(private = "file")
vault_byte :: proc(version, i: int) -> u8 { return u8(i * 19 + 3 + version * 101) }

@(private = "file")
vault_bytes :: proc(version, size: int) -> []u8 {
	out := make([]u8, size, context.temp_allocator)
	for &b, i in out { b = vault_byte(version, i) }
	return out
}

// The hash of the test does not come from the client.
@(private = "file")
hash_text :: proc(data: []u8) -> string {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data)
	digest: [32]u8
	sha2.final(&h, digest[:])
	out, _ := base64.encode(digest[:], allocator = context.temp_allocator)
	return out
}

@(private = "file")
vault_sleep :: proc(_: rawptr, _: u64) {}

@(private = "file")
vault_head :: proc(s: ^Vault, req: http.Request, status: int, range: string, count: int, allocator: mem.Allocator) -> (http.Head, http.Failure) {
	extra := s.stated[s.version]
	n := 3 if range != "" else 2
	fields, ae := make([]http.Field, n + len(extra), allocator)
	if ae != nil { return {}, {err = .Allocation} }
	fields[0] = {"content-length", fmt.bprintf(s.length[:], "%d", count)}
	fields[1] = {"etag", VAULT_TAGS[s.version]}
	if range != "" { fields[2] = {"content-range", range} }
	copy(fields[n:], extra)
	return {status = status, fields = fields}, {}
}

@(private = "file")
vault_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Vault)(user) // lifetime: the test owns the server until the call returns
	mode := 0
	for f in req.headers {
		if !strings.equal_fold(f.name, CHECKSUM_MODE_HEADER) { continue }
		mode += 1
		s.wrong |= f.value != "ENABLED"
	}
	s.asked += mode
	s.wrong |= mode != (1 if s.ask_on == req.method else 0)
	s.wrong |= mode == 1 && !strings.contains(field_of(req.headers, "authorization"), CHECKSUM_MODE_HEADER)
	if req.method == .HEAD {
		s.heads += 1
		h, bad := vault_head(s, req, 200, "", s.size, allocator)
		if bad.err != .None { return {}, bad }
		s.wrong |= req.decide(req.user, &h).action != .Memory
		return {head = h, allocator = allocator}, {}
	}
	s.gets += 1
	if s.gets == s.move_at { s.version = 1 }
	if tag := field_of(req.headers, "if-match"); tag != "" && tag != VAULT_TAGS[s.version] {
		return {head = {status = 412}, allocator = allocator}, {}
	}
	first, last := 0, s.size - 1
	text := field_of(req.headers, "range")
	if text != "" {
		dash := strings.index_byte(text, '-')
		f, _ := parse_u64_dec(text[len("bytes="):dash])
		l, _ := parse_u64_dec(text[dash + 1:])
		first, last = int(f), int(l)
	}
	data: [VAULT_MAX]u8
	body := data[:last - first + 1]
	for &b, i in body { b = vault_byte(s.version, first + i) + (1 if first + i == s.damage else 0) }
	buffer: [64]u8
	status := 206 if text != "" else 200
	h, bad := vault_head(s, req, status, fmt.bprintf(buffer[:], "bytes %d-%d/%d", first, last, s.size) if text != "" else "", len(body), allocator)
	if bad.err != .None { return {}, bad }
	d := req.decide(req.user, &h)
	keep := d.action == .Memory && s.gets != s.cut
	defer if !keep { http.head_destroy(&h, allocator) }
	#partial switch d.action {
	case .Memory:
	case .File:
		if !pwrite_all(d.region.fd, d.region.offset, body) { return {}, {err = .File_Io, status = status} }
	case .Stream:
		if len(body) > 0 && d.stream(req.user, body) == .Stop { return {}, {err = .Cancelled, status = status} }
	case: return {}, {err = .Head_Rejected, status = status}
	}
	if s.gets == s.cut { return {}, {err = .Truncated, phase = .Body, status = status, committed = 1} }
	if !keep { return {head = {status = status}, count = u64(len(body)), allocator = allocator}, {} }
	out: []u8
	if len(body) > 0 {
		ae: mem.Allocator_Error
		out, ae = make([]u8, len(body), allocator)
		if ae != nil {
			keep = false
			return {}, {err = .Allocation}
		}
		copy(out, body)
	}
	if text != "" { h.fields[2].value = "" } // its text is in this frame; the gate has read it
	return {head = h, body = out, count = u64(len(body)), allocator = allocator}, {}
}

// Seen is what any of the three calls reports.
@(private = "file")
Seen :: struct {
	checksum: Checksum_Seen,
	verified: bool,
	restarts: int,
	data:     []u8, // the bytes, or the content of the file
	dirty:    bool, // something but the destination is in the directory
}

@(private = "file")
Read_Wish :: struct {
	on, details: bool,
	range:       Maybe(Range_Spec),
	expected:    Maybe(string),
	restarts:    int,
	resume:      bool,
	cancel:      Upload_Cancel,
	cancel_user: rawptr,
}

@(private = "file")
OLD_FILE :: "old"

// read makes one call on a Vault. The result keeps no memory of the client. With a fault its allocation
// fail_at of the call fails: the client is made before.
@(private = "file")
read :: proc(t: ^testing.T, s: ^Vault, call: Read_Call, w: Read_Wish, f: ^Failure, fault: ^Fault = nil, fail_at := 0, loc := #caller_location) -> (out: Seen, err: Error) {
	dir := fresh_dir(loc.procedure) // the tests run at the same time
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/book"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(dest, OLD_FILE) == nil) { return }
	s.heads, s.gets, s.asked = 0, 0, 0
	s.ask_on = nil
	if w.on && w.range == nil { s.ask_on = .GET if call == .Bytes else .HEAD }
	hooks := Hooks{user = s, transport = vault_transport, sleep = vault_sleep}
	c: Client
	if !testing.expect_value(t, client_init(&c, test_config(), hooks, fault_allocator(fault) if fault != nil else context.allocator), Error.None) { return }
	defer client_destroy(&c)
	if fault != nil { fault.count, fault.fail_at = 0, fail_at }
	switch call {
	case .Bytes:
		r, e := get_object_bytes(&c, "example-bucket", "book", {range = w.range, checksum = w.on}, f)
		testing.expect(t, e == .None || r.data == nil && r.meta == {} && r.checksum == .Not_Checked)
		data := make([]u8, len(r.data), context.temp_allocator)
		copy(data, r.data)
		out, err = {checksum = r.checksum, data = data}, e
		get_result_destroy(&r, c.allocator)
	case .File:
		r, e := download_file(&c, "example-bucket", "book", dest, {range = w.range, restarts = w.restarts, checksum = w.on}, f)
		testing.expect(t, e == .None || r == {})
		out, err = {checksum = r.checksum, restarts = r.restarts}, e
		download_result_destroy(&r, c.allocator)
	case .Parts:
		o := Parallel_Options {
			part_size = 4, parallel_above = 4, workers = 1, range = w.range, restarts = w.restarts, checksum = w.on,
			expected_sha256 = w.expected, resume = w.resume, cancel = w.cancel, cancel_user = w.cancel_user,
		}
		r, e := download_parallel_limits(&c, "example-bucket", "book", dest, o, 1, f)
		testing.expect(t, e == .None || r == {})
		out, err = {checksum = r.checksum, verified = r.verified, restarts = r.restarts}, e
		parallel_result_destroy(&r, c.allocator)
	}
	if call != .Bytes {
		out.data, _ = os.read_entire_file(dest, context.temp_allocator)
	} else {
		text, _ := os.read_entire_file(dest, context.temp_allocator)
		testing.expect_value(t, string(text), OLD_FILE)
	}
	out.dirty = dir_count(dir) != 1
	testing.expectf(t, !s.wrong, "%v: a wrong request", call)
	return
}

// untouched: a failed call gives no bytes, and the old file stays alone in its directory.
@(private = "file")
untouched :: proc(call: Read_Call, out: Seen) -> bool {
	return !out.dirty && (len(out.data) == 0 if call == .Bytes else string(out.data) == OLD_FILE)
}

@(private = "file")
pieces :: proc(call: Read_Call, size: int) -> int { return (size + 3) / 4 if call == .Parts && size > 4 else 1 }

@(private = "file")
States :: enum { Nothing, Right, Right_Typed, Wrong, Parts, Composite, Twice, Two_Types, Broken }

@(private = "file")
stating :: proc(s: States, right: string) -> []http.Field {
	out := make([dynamic]http.Field, context.temp_allocator)
	parts := strings.concatenate({right, "-2"}, context.temp_allocator)
	switch s {
	case .Nothing:
	case .Right:       append(&out, http.Field{CHECKSUM_HEADER, right})
	case .Right_Typed: append(&out, http.Field{"X-Amz-Checksum-Sha256", right}, http.Field{"X-Amz-Checksum-Type", "FULL_OBJECT"})
	case .Wrong:       append(&out, http.Field{CHECKSUM_HEADER, ABC})
	case .Parts:       append(&out, http.Field{CHECKSUM_HEADER, parts}, http.Field{CHECKSUM_TYPE_HEADER, "COMPOSITE"})
	case .Composite:   append(&out, http.Field{CHECKSUM_HEADER, right}, http.Field{CHECKSUM_TYPE_HEADER, "COMPOSITE"})
	case .Twice:       append(&out, http.Field{CHECKSUM_HEADER, right}, http.Field{CHECKSUM_HEADER, right})
	case .Two_Types:   append(&out, http.Field{CHECKSUM_HEADER, right}, http.Field{CHECKSUM_TYPE_HEADER, "FULL_OBJECT"}, http.Field{CHECKSUM_TYPE_HEADER, "FULL_OBJECT"})
	case .Broken:      append(&out, http.Field{CHECKSUM_HEADER, BROKEN})
	}
	return out[:]
}

@(test)
test_checksum_reads :: proc(t: ^testing.T) {
	for size in ([2]int{10, 0}) {
		right := vault_bytes(0, size)
		for states in States {
			for call in Read_Call {
				for on in ([2]bool{true, false}) {
					for details in ([2]bool{true, false}) {
						s := Vault{size = size, damage = -1, stated = {stating(states, hash_text(right)), nil}}
						f: Failure
						defer failure_destroy(&f)
						out, e := read(t, &s, call, {on = on}, &f if details else nil)
						want, seen := Error.None, Checksum_Seen.Not_Checked
						if on {
							switch states {
							case .Nothing:                    seen = .None_Sent
							case .Right, .Right_Typed:        seen = .Verified
							case .Parts, .Composite:          seen = .Not_Whole
							case .Wrong, .Twice, .Two_Types, .Broken: want = .Invalid_Response
							}
						}
						ok := e == want && out.checksum == seen && s.asked == (1 if on else 0)
						// An unreadable value is known before a file download begins.
						early := on && call != .Bytes && states in bit_set[States]{.Twice, .Two_Types, .Broken}
						ok &= s.heads == (0 if call == .Bytes else 1) && s.gets == (0 if early else pieces(call, size))
						if e == .None {
							ok &= string(out.data) == string(right) && !out.dirty
						} else {
							ok &= untouched(call, out)
							if details {
								ok &= f.err == e && f.digest_mismatch == (states == .Wrong) && f.attempts == (0 if call == .Parts && size > 4 && !early else 1)
								ok &= f.operation == (.Head_Object if early else .Get_Object) && f.effect == .None && !f.cleanup_failed
							}
						}
						testing.expectf(t, ok, "%d bytes, %v, %v, asked %v: %v %v %v", size, states, call, on, e, out, f)
					}
				}
			}
		}
	}
}

@(test)
test_checksum_sees_every_damage :: proc(t: ^testing.T) {
	right := vault_bytes(0, 10)
	for call in Read_Call {
		for damage in -1 ..= 9 {
			s := Vault{size = 10, damage = damage, stated = {stating(.Right, hash_text(right)), nil}}
			f: Failure
			defer failure_destroy(&f)
			out, e := read(t, &s, call, {on = true, restarts = 0 if call == .Bytes else 1}, &f)
			if damage < 0 {
				testing.expectf(t, e == .None && out.checksum == .Verified && string(out.data) == string(right), "%v: %v", call, e)
				continue
			}
			// Nothing is repeated, although a restart is allowed.
			ok := e == .Invalid_Response && f.digest_mismatch && f.restarts == 0 && s.gets == pieces(call, 10) && untouched(call, out)
			testing.expectf(t, ok, "%v, byte %d: %v %v %v", call, damage, e, f, out)
			// Without the option nobody notices.
			out, e = read(t, &s, call, {}, nil)
			testing.expect(t, e == .None && out.checksum == .Not_Checked && len(out.data) == 10)
		}
	}
}

@(test)
test_checksum_not_with_a_range :: proc(t: ^testing.T) {
	right := vault_bytes(0, 10)
	for call in Read_Call {
		for states in ([3]States{.Right, .Wrong, .Broken}) {
			s := Vault{size = 10, damage = -1, stated = {stating(states, hash_text(right)), nil}}
			out, e := read(t, &s, call, {on = true, range = Range_Spec{kind = .Closed, first = 1, last = 9}}, nil)
			ok := e == .None && out.checksum == .Not_Checked && s.asked == 0 && string(out.data) == string(right[1:])
			testing.expectf(t, ok, "%v, %v: %v %v", call, states, e, out)
		}
	}
}

@(test)
test_checksum_with_the_hash_of_the_caller :: proc(t: ^testing.T) {
	for size in ([2]int{10, 3}) { // by parts, and in one request
		right := vault_bytes(0, size)
		good, bad := sigv4.digest_hex(sigv4.sha256(right)), sigv4.digest_hex(sigv4.sha256(right[1:]))
		cases := [?]struct {
			expected: string,
			states:   States,
			ok:       bool,
		} {
			{string(good[:]), .Right, true},
			{string(good[:]), .Wrong, false},
			{string(bad[:]), .Right, false},
			{string(bad[:]), .Nothing, false},
			{string(bad[:]), .Parts, false},
		}
		for item in cases {
			s := Vault{size = size, damage = -1, stated = {stating(item.states, hash_text(right)), nil}}
			f: Failure
			defer failure_destroy(&f)
			out, e := read(t, &s, .Parts, {on = true, expected = item.expected}, &f)
			if item.ok {
				testing.expectf(t, e == .None && out.verified && out.checksum == .Verified, "%v", out)
			} else {
				testing.expectf(t, e == .Invalid_Response && f.digest_mismatch && untouched(.Parts, out), "%v: %v %v", item.states, e, f)
			}
		}
		// The header does not count as the hash of the caller.
		s := Vault{size = size, damage = -1, stated = {stating(.Right, hash_text(right)), nil}}
		out, e := read(t, &s, .Parts, {on = true}, nil)
		testing.expect(t, e == .None && !out.verified && out.checksum == .Verified)
	}
}

@(test)
test_checksum_mismatch_leaves_no_parts :: proc(t: ^testing.T) {
	right := vault_bytes(0, 10)
	s := Vault{size = 10, damage = -1, stated = {stating(.Wrong, hash_text(right)), nil}}
	f: Failure
	defer failure_destroy(&f)
	out, e := read(t, &s, .Parts, {on = true, resume = true}, &f)
	testing.expectf(t, e == .Invalid_Response && f.digest_mismatch && !f.resumable && untouched(.Parts, out), "%v %v", f, out)
	s.stated[0] = stating(.Right, hash_text(right))
	out, e = read(t, &s, .Parts, {on = true, resume = true}, nil)
	testing.expect(t, e == .None && out.checksum == .Verified && !out.dirty && string(out.data) == string(right))
}

@(test)
test_checksum_belongs_to_its_round :: proc(t: ^testing.T) {
	first, second := hash_text(vault_bytes(0, 10)), hash_text(vault_bytes(1, 10))
	for call in ([2]Read_Call{.File, .Parts}) {
		for states in ([4]States{.Right, .Nothing, .Broken, .Wrong}) {
			s := Vault{size = 10, damage = -1, move_at = pieces(call, 10), stated = {stating(.Right, first), stating(states, second)}}
			f: Failure
			defer failure_destroy(&f)
			out, e := read(t, &s, call, {on = true, restarts = 1}, &f)
			ok := s.heads == 2 && s.asked == 2
			#partial switch states {
			case .Right:   ok &= e == .None && out.checksum == .Verified && out.restarts == 1
			case .Nothing: ok &= e == .None && out.checksum == .None_Sent && out.restarts == 1
			case:          ok &= e == .Invalid_Response && f.restarts == 1 && untouched(call, out) && f.digest_mismatch == (states == .Wrong)
			}
			if e == .None { ok &= string(out.data) == string(vault_bytes(1, 10)) }
			testing.expectf(t, ok, "%v, %v: %v %v %v", call, states, e, out, f)
		}
	}
	// A repeated GET of bytes takes the value of the answer that gave the bytes.
	s := Vault{size = 10, damage = -1, cut = 1, move_at = 2, stated = {stating(.Right, first), stating(.Right, second)}}
	out, e := read(t, &s, .Bytes, {on = true}, nil)
	testing.expect(t, e == .None && out.checksum == .Verified && s.gets == 2 && string(out.data) == string(vault_bytes(1, 10)))
}

@(private = "file")
Hash_Cancel :: struct {
	server: ^Vault,
	calls:  int, // after the last GET
	at:     int, // which of them cancels
}

@(private = "file")
hash_cancel :: proc(user: rawptr) -> bool {
	h := (^Hash_Cancel)(user) // lifetime: the test owns it until the call returns
	if h.server.gets < pieces(.Parts, h.server.size) { return false }
	h.calls += 1
	return h.calls == h.at
}

@(test)
test_checksum_cancel_while_hashing :: proc(t: ^testing.T) {
	// One request on the calling thread: the first question after the GET is the one of the hash,
	// the second the last one before the rename.
	right := vault_bytes(0, 3)
	for at in 1 ..= 3 {
		s := Vault{size = 3, damage = -1, stated = {stating(.Right, hash_text(right)), nil}}
		h := Hash_Cancel{server = &s, at = at}
		f: Failure
		defer failure_destroy(&f)
		out, e := read(t, &s, .Parts, {on = true, cancel = hash_cancel, cancel_user = &h}, &f)
		if at == 3 {
			testing.expect(t, e == .None && out.checksum == .Verified && h.calls == 2, "the stage is hashed once")
			continue
		}
		testing.expectf(t, e == .Invalid_Input && f.cancelled && !f.digest_mismatch && untouched(.Parts, out), "question %d: %v %v", at, e, f)
	}
}

@(test)
test_checksum_other_calls_do_not_ask :: proc(t: ^testing.T) {
	s := Vault{size = 10, damage = -1, stated = {stating(.Broken, ""), nil}}
	c: Client
	hooks := Hooks{user = &s, transport = vault_transport, sleep = vault_sleep}
	if !testing.expect_value(t, client_init(&c, test_config(), hooks, context.allocator), Error.None) { return }
	defer client_destroy(&c)
	m, e := head_object(&c, "example-bucket", "book")
	object_meta_destroy(&m, c.allocator)
	r: Reader
	re := reader_open(&r, &c, "example-bucket", "book")
	reader_close(&r)
	testing.expectf(t, e == .None && re == .None && s.heads == 2 && s.asked == 0 && !s.wrong, "%v %v", e, re)
}

// store_transport takes every PUT and states the text behind user. Its allocations may fail.
@(private = "file")
store_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	fields, ae := make([]http.Field, 2, allocator)
	if ae != nil { return {}, {err = .Allocation} }
	fields[0] = {"etag", "\"v1\""}
	fields[1] = {CHECKSUM_HEADER, (^string)(user)^} // lifetime: the test owns the text until the call returns
	return {head = {status = 200, fields = fields}, allocator = allocator}, {}
}

@(test)
test_checksum_allocation_sweep :: proc(t: ^testing.T) {
	right := vault_bytes(0, 10)
	for states in ([2]States{.Right, .Wrong}) {
		for call in Read_Call {
			failed, done := 0, false
			for k in 1 ..= 2000 {
				s := Vault{size = 10, damage = -1, stated = {stating(states, hash_text(right)), nil}}
				fault := Fault{inner = context.allocator}
				f: Failure
				defer failure_destroy(&f)
				out, e := read(t, &s, call, {on = true}, &f if k % 2 == 0 else nil, &fault, k)
				if e == .Allocation {
					failed += 1
					testing.expectf(t, untouched(call, out) && !f.digest_mismatch, "%v, allocation %d: %v", call, k, out)
					continue
				}
				if states == .Right {
					testing.expectf(t, e == .None && out.checksum == .Verified && string(out.data) == string(right), "%v, allocation %d: %v", call, k, e)
				} else {
					testing.expectf(t, e == .Invalid_Response && untouched(call, out), "%v, allocation %d: %v", call, k, e)
				}
				if fault.count < k {
					done = true
					break
				}
			}
			testing.expectf(t, done && failed > 5, "%v: %d allocations failed", call, failed)
		}
	}
	dir, path := abc_file(t, "checksum-put-allocations")
	defer os.remove_all(dir)
	for call in Put_Call {
		for text in ([2]string{ABC, NOT_ABC}) {
			value := text
			failed, done, late := 0, false, false
			for k in 1 ..= 500 {
				fault := Fault{inner = context.allocator}
				c: Client
				hooks := Hooks{user = &value, transport = store_transport, sleep = vault_sleep}
				if !testing.expect_value(t, client_init(&c, test_config(), hooks, fault_allocator(&fault)), Error.None) { return }
				defer client_destroy(&c)
				fault.count, fault.fail_at = 0, k
				f: Failure
				defer failure_destroy(&f)
				p, e := put_abc(&c, call, path, &f)
				defer put_result_destroy(&p, c.allocator)
				if e == .Allocation {
					failed += 1
					// The ETag is copied after the server took the object.
					late |= f.effect == .Committed
					testing.expectf(t, p == {} && !f.digest_mismatch, "%v, allocation %d: %v", call, k, f)
					continue
				}
				if value == ABC {
					testing.expectf(t, e == .None && p.checksum_confirmed && p.etag == "v1", "%v, allocation %d: %v", call, k, e)
				} else {
					testing.expectf(t, e == .Invalid_Response && f.digest_mismatch && f.effect == .Committed && p == {}, "%v, allocation %d: %v", call, k, f)
				}
				if fault.count < k {
					done = true
					break
				}
			}
			testing.expectf(t, done && failed > 5 && late == (value == ABC), "%v: %d allocations failed", call, failed)
		}
	}
}
