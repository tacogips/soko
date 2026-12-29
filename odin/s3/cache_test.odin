#+test
#+build darwin
package s3

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import posix "core:sys/posix"
import "core:testing"
import "core:thread"
import "../../vendor/odin-http-client/odin/http"
import "../sigv4"

@(private = "file")
Say :: enum {
	Serve, // what a right server says
	Weak, // 200 with a weak tag
	Untagged, // 200 without a tag
	Long_Type, // 200 with a type that no head can hold
	Long_Type_Fits, // the longest one that fits
	Other, // 304 with another tag than the one asked for
	Other_If_Asked, // the same, but 200 if there is no condition
	Weak_Same, // 304 with the weak form of the tag asked for
	Garbled, // 304 with an ETag that is none
	Double, // 304 with the right tag twice
	Blank, // 304 without a tag
	Busy, Gone, Denied, Unsatisfiable,
}

// Shop is a server with one object. Fields without a remark are guarded by lock.
@(private = "file")
Shop :: struct {
	size:       u64, // set before the calls, as the next one
	said:       []Say, // one for each request, then Serve
	lock:       sync.Mutex,
	version:    int,
	sent, asked: int, // requests, and those with a condition
	last:       [32]u8, // If-None-Match of the last request
	last_n:     int,
	stray:      bool, // a request with a header that no cached call sends
}

@(private = "file")
shop_byte :: proc(version: int, i: u64) -> u8 { return u8(i * 19 + 3) + u8(version * 101) }

@(private = "file")
shop_sleep :: proc(_: rawptr, _: u64) {}

@(private = "file")
LONGEST_TYPE :: ENTRY_HEAD_MAX - (8 + 12) - (8 + 32) - 4 * 16 - 8 - (8 + 2) // the tag has two bytes

@(private = "file")
shop_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Shop)(user) // lifetime: the test owns the server until every call has returned
	match := field_of(req.headers, "if-none-match")
	sync.mutex_lock(&s.lock)
	say := s.said[s.sent] if s.sent < len(s.said) else Say.Serve
	s.sent += 1
	if match != "" { s.asked += 1 }
	s.last_n = copy(s.last[:], match)
	s.stray ||= req.method != .GET || field_of(req.headers, "if-match") != ""
	version := s.version
	sync.mutex_unlock(&s.lock)
	if say == .Other_If_Asked { say = .Other if match != "" else .Serve }

	// The answer owns its texts: `raw` goes with the head.
	head := http.Head{status = 200}
	ae: mem.Allocator_Error
	if head.raw, ae = make([]u8, 256 + ENTRY_HEAD_MAX, allocator); ae != nil { return {}, {err = .Allocation} }
	if head.fields, ae = make([]http.Field, 5, allocator); ae != nil {
		http.head_destroy(&head, allocator)
		return {}, {err = .Allocation}
	}
	whole_fields := head.fields
	tag := fmt.bprintf(head.raw[:32], "\"v%d\"", version)
	first, length := u64(0), s.size
	n := 0
	add :: proc(f: []http.Field, n: ^int, name, value: string) {
		f[n^] = {name, value}
		n^ += 1
	}
	switch say {
	case .Serve, .Blank: if match == tag { head.status = 304 }
	case .Other, .Weak_Same, .Garbled, .Double: head.status = 304
	case .Busy: head.status = 503
	case .Gone: head.status = 404
	case .Denied: head.status = 403
	case .Unsatisfiable: head.status = 416
	case .Weak, .Untagged, .Long_Type, .Long_Type_Fits, .Other_If_Asked:
	}
	if range := field_of(req.headers, "range"); range != "" && head.status == 200 {
		dash := strings.index_byte(range, '-')
		spec := Range_Spec{kind = .Closed}
		a, ok_a := parse_u64_dec(range[len("bytes="):dash])
		b, ok_b := parse_u64_dec(range[dash + 1:])
		switch {
		case ok_a && ok_b: spec.first, spec.last = a, b
		case ok_a: spec.kind, spec.first = .Open, a
		case: spec.kind, spec.count = .Suffix, b
		}
		r, e := resolve_range(spec, s.size)
		if e == .None {
			head.status, first, length = 206, r.first, r.length
			add(whole_fields, &n, "Content-Range", fmt.bprintf(head.raw[32:128], "bytes %d-%d/%d", r.first, r.last, s.size))
		} else { head.status = 416 }
	}
	switch say {
	case .Weak: add(whole_fields, &n, "ETag", fmt.bprintf(head.raw[128:160], "W/%s", tag))
	case .Weak_Same: add(whole_fields, &n, "ETag", fmt.bprintf(head.raw[128:160], "W/%s", match))
	case .Garbled: add(whole_fields, &n, "ETag", "v1")
	case .Other: add(whole_fields, &n, "ETag", "\"elsewhere\"")
	case .Double:
		add(whole_fields, &n, "ETag", tag)
		add(whole_fields, &n, "ETag", tag)
	case .Untagged, .Blank, .Other_If_Asked:
	case .Serve, .Long_Type, .Long_Type_Fits, .Busy, .Gone, .Denied, .Unsatisfiable: add(whole_fields, &n, "ETag", tag)
	}
	good := head.status == 200 || head.status == 206
	if good {
		type := "text/plain"
		if say == .Long_Type || say == .Long_Type_Fits {
			long := head.raw[256:][:LONGEST_TYPE + int(say == .Long_Type)]
			for &b in long { b = 'a' }
			type = string(long)
		}
		add(whole_fields, &n, "Content-Length", fmt.bprintf(head.raw[160:192], "%d", length))
		add(whole_fields, &n, "Content-Type", type)
		if n < len(whole_fields) { add(whole_fields, &n, "Last-Modified", "Sun, 06 Nov 1994 08:49:37 GMT") }
	}
	for i in n ..< len(whole_fields) { whole_fields[i] = {"X-Rest", ""} }

	decision := req.decide(req.user, &head)
	if decision.action != .Memory {
		http.head_destroy(&head, allocator)
		return {}, {err = .Head_Rejected, status = head.status}
	}
	if !good { return {head = head, allocator = allocator}, {} }
	if length > decision.limit {
		http.head_destroy(&head, allocator)
		return {}, {err = .Limit, status = head.status}
	}
	resp := http.Response{head = head, count = length, allocator = allocator}
	if length > 0 {
		if resp.body, ae = make([]u8, int(length), allocator); ae != nil {
			http.head_destroy(&resp.head, allocator)
			return {}, {err = .Allocation}
		}
		for &b, i in resp.body { b = shop_byte(version, first + u64(i)) }
	}
	return resp, {}
}

// Desk is a client, a server and an open cache in a fresh directory. It must not move after setup.
@(private = "file")
Desk :: struct {
	root, dir: string,
	shop:      Shop,
	fault:     Stage_Fault,
	client:    Client,
	cache:     Cache,
}

@(private = "file")
desk_open :: proc(t: ^testing.T, d: ^Desk, name: string, opts: Cache_Options = {}, size := u64(10)) -> bool {
	d.root = fresh_dir(fmt.tprintf("cache-%s", name))
	d.dir = fmt.tprintf("%s/cache", d.root)
	d.shop = {size = size, version = 1}
	hooks := Hooks{user = &d.shop, transport = shop_transport, sleep = shop_sleep}
	if !testing.expect_value(t, client_init(&d.client, test_config(), hooks), Error.None) { return false }
	d.client.stage_fault = &d.fault
	return testing.expect_value(t, cache_open(&d.cache, d.dir, opts), Error.None)
}

@(private = "file")
desk_close :: proc(d: ^Desk) {
	cache_close(&d.cache)
	client_destroy(&d.client)
	os.remove_all(d.root)
}

@(private = "file")
no_result :: proc(r: Cached_Result) -> bool {
	return r.meta == {} && r.data == nil && !r.hit && !r.stored && r.trouble == .None
}

@(private = "file")
no_entry :: proc(s: Stored) -> bool { return s.meta == {} && s.data == nil && s.quoted == "" && !s.found }

// Want is what one call must do. `sent` and `asked` count its requests.
@(private = "file")
Want :: struct {
	version:     int, // of the bytes; zero: an error
	hit, stored: bool,
	sent, asked: int,
	trouble:     Cache_Trouble,
	err:         Error,
}

// visit makes one call and compares everything that a caller sees.
@(private = "file")
visit :: proc(t: ^testing.T, d: ^Desk, want: Want, opts: Cached_Options = {}, said: []Say = nil, loc := #caller_location) {
	d.shop.sent, d.shop.asked, d.shop.said = 0, 0, said
	f: Failure
	defer failure_destroy(&f)
	r, e := get_object_cached(&d.client, &d.cache, "example-bucket", "object", opts, &f)
	defer cached_result_destroy(&r, d.client.allocator)
	got := Want{version = want.version, hit = r.hit, stored = r.stored, sent = d.shop.sent, asked = d.shop.asked, trouble = r.trouble, err = e}
	testing.expectf(t, got == want, "got %v, want %v", got, want, loc = loc)
	testing.expect(t, !d.shop.stray, "a request with If-Match, or no GET", loc = loc)
	if e != .None {
		testing.expect(t, no_result(r) && f.err == e && f.operation == .Get_Object, "the error and nothing else", loc = loc)
		return
	}
	testing.expectf(t, f == {}, "a failure after success: %v", f, loc = loc)
	span := Resolved_Range{length = d.shop.size}
	if spec, ranged := opts.range.?; ranged { span, _ = resolve_range(spec, d.shop.size) }
	right := u64(len(r.data)) == span.length && (len(r.data) > 0 || r.data == nil)
	for b, i in r.data { right &&= b == shop_byte(want.version, span.first + u64(i)) }
	testing.expect(t, right, "bytes", loc = loc)
}

@(private = "file")
FIRST :: Want{version = 1, stored = true, sent = 1}
@(private = "file")
HIT :: Want{version = 1, hit = true, sent = 1, asked = 1}

// the_entry is the path of the only entry in the directory, or "".
@(private = "file")
the_entry :: proc(d: ^Desk) -> string {
	infos, e := os.read_directory_by_path(d.dir, -1, context.temp_allocator)
	if e != nil || len(infos) != 1 || !strings.has_prefix(infos[0].name, CACHE_PREFIX) { return "" }
	return fmt.tprintf("%s/%s", d.dir, infos[0].name)
}

@(private = "file")
file_text :: proc(path: string) -> string {
	data, e := os.read_entire_file(path, context.temp_allocator)
	return string(data) if e == nil else "?"
}

@(private = "file")
path_c :: proc(path: string) -> cstring { return strings.clone_to_cstring(path, context.temp_allocator) }

@(private = "file")
hex_text :: proc(data: []u8) -> string {
	out, _ := hex.encode(data, context.temp_allocator)
	return string(out)
}

@(private = "file")
VECTOR :: Entry_Name{
	endpoint = "http://127.0.0.1:9", access_key = "EXAMPLE", scope = "scope", bucket = "example-bucket", key = "object",
}

// ---------------------------------------------------------------- the name

@(test)
test_cache_name_vectors :: proc(t: ^testing.T) {
	digest_text :: proc(n: Entry_Name) -> string {
		d := entry_digest(n)
		return hex_text(d[:])
	}
	testing.expect_value(t, digest_text(VECTOR), "eebeb0f4acce84ea2426c566a04ff04f44e3578e1041023a2baecf4976e9e259")
	second := VECTOR
	second.token, second.scope, second.range = "T", "", Range_Spec{kind = .Closed, first = 2, last = 5}
	testing.expect_value(t, digest_text(second), "e241247b47647fcd7def745f4a66ffbf1712881f4dd225a2efe79a7fbeb0c187")
	leaf := entry_leaf(entry_digest(VECTOR))
	testing.expect_value(t, string(leaf[:]), "soko-cache-eebeb0f4acce84ea2426c566a04ff04f44e3578e1041023a2baecf4976e9e259")

	// Fields that the form does not use do not count.
	open := VECTOR
	open.range = Range_Spec{kind = .Open, first = 3}
	noisy := VECTOR
	noisy.range = Range_Spec{kind = .Open, first = 3, last = 9, count = 9}
	testing.expect_value(t, entry_digest(noisy), entry_digest(open))
}

@(test)
test_cache_names_differ :: proc(t: ^testing.T) {
	changes := [?]proc(n: ^Entry_Name){
		proc(n: ^Entry_Name) {},
		proc(n: ^Entry_Name) { n.endpoint = "http://127.0.0.1:8" },
		proc(n: ^Entry_Name) { n.addressing = .Virtual_Host },
		proc(n: ^Entry_Name) { n.auth = .Anonymous },
		proc(n: ^Entry_Name) { n.access_key = "EXAMPLF" },
		proc(n: ^Entry_Name) { n.token = "" },
		proc(n: ^Entry_Name) { n.token = "T" },
		proc(n: ^Entry_Name) { n.token = "Ts"; n.scope = "cope" }, // a byte moves to the field before
		proc(n: ^Entry_Name) { n.scope = "" },
		proc(n: ^Entry_Name) { n.scope = "scopee"; n.bucket = "xample-bucket" },
		proc(n: ^Entry_Name) { n.bucket = "example-buckeu" },
		proc(n: ^Entry_Name) { n.bucket = "example-bucketo"; n.key = "bject" },
		proc(n: ^Entry_Name) { n.key = "Object" },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Closed} },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Open} },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Closed, first = 2, last = 2} },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Open, first = 2} },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Suffix, count = 2} },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Suffix, count = 3} },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Closed, first = 1, last = 2} },
		proc(n: ^Entry_Name) { n.range = Range_Spec{kind = .Closed, first = 0, last = 2} },
	}
	seen: [len(changes)]Digest
	for change, i in changes {
		n := VECTOR
		change(&n)
		seen[i] = entry_digest(n)
		for other, j in seen[:i] { testing.expectf(t, other != seen[i], "names %d and %d are the same", j, i) }
	}
}

// ---------------------------------------------------------------- the file

@(private = "file")
framed :: proc(fields: ..string) -> string { // written apart from the code under test
	b := strings.builder_make(context.temp_allocator)
	for f in fields {
		n := u64le(len(f))
		strings.write_string(&b, string(mem.ptr_to_bytes(&n)))
		strings.write_string(&b, f)
	}
	return strings.to_string(b)
}

@(private = "file")
eight :: proc(n: u64) -> string {
	n := u64le(n)
	return strings.clone(string(mem.ptr_to_bytes(&n)), context.temp_allocator)
}

@(private = "file")
hashed :: proc(text: string) -> string {
	d := sigv4.sha256(transmute([]u8)text)
	return strings.concatenate({string(d[:]), text}, context.temp_allocator)
}

@(private = "file")
right_head :: proc(name: Digest, status := u64(200), flags := u64(3), tag := "v1") -> [8]string {
	name := name
	return {"soko-cache-1", strings.clone(string(name[:]), context.temp_allocator), eight(status), eight(7), eight(flags), eight(784111777), "text/plain", tag}
}

@(private = "file")
put_file :: proc(path, text: string) -> bool {
	os.remove(path)
	return os.write_entire_file(path, text) == nil
}

@(test)
test_cache_file_vector :: proc(t: ^testing.T) {
	dir := fresh_dir("cache-vector")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/entry", dir)
	name := entry_digest(VECTOR)
	got := Get_Result{
		meta = {status = 200, has_length = true, length = 7, has_type = true, content_type = "text/plain", has_etag = true, etag = "v1", modified_unix = 784111777},
		data = transmute([]u8)string("abc"),
	}
	stored, trouble := entry_write(path, name, &got, 3, context.allocator, nil)
	testing.expect(t, stored && trouble == .None)
	text := file_text(path)
	testing.expect_value(t, len(text), 203)
	head := right_head(name)
	parts := framed(framed(..head[:]), "abc")
	testing.expect_value(t, len(framed(..head[:])), 152)
	testing.expect(t, text == hashed(parts))
	whole := sigv4.sha256(transmute([]u8)text)
	testing.expect_value(t, hex_text(whole[:]), "4c72169d9cad7a3bd73bece4b0369a4b0e03edb45e1961e99712b8867a2b9313")

	back, back_trouble := entry_read(path_c(path), name, 3, context.allocator)
	defer entry_drop(&back, context.allocator)
	testing.expect(t, back.found && back_trouble == .None && back.meta == got.meta && string(back.data) == "abc" && back.quoted == "\"v1\"")
	small, small_trouble := entry_read(path_c(path), name, 2, context.allocator)
	testing.expect(t, no_entry(small) && small_trouble == .None, "a body above the limit is no entry")
}

// Biggest remembers the largest request to an allocator.
@(private = "file")
Biggest :: struct {
	size:  int,
	inner: mem.Allocator,
}

@(private = "file")
biggest_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	b := (^Biggest)(data) // lifetime: the test owns it
	b.size = max(b.size, size)
	return b.inner.procedure(b.inner.data, mode, size, alignment, old, old_size, loc)
}

@(test)
test_cache_damage_is_seen :: proc(t: ^testing.T) {
	dir := fresh_dir("cache-damage")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/entry", dir)
	name := entry_digest(VECTOR)
	head := right_head(name)
	good := hashed(framed(framed(..head[:]), "abc"))
	big := Biggest{inner = context.allocator}
	refused :: proc(t: ^testing.T, path: string, name: Digest, big: ^Biggest, text: string, what: string, i := 0, loc := #caller_location) {
		if !testing.expect(t, put_file(path, text), loc = loc) { return }
		s, trouble := entry_read(path_c(path), name, 1 << 40, {procedure = biggest_proc, data = big})
		testing.expectf(t, no_entry(s) && trouble == .Damaged, "%s %d: %v", what, i, trouble, loc = loc)
		entry_drop(&s, context.allocator)
	}
	for i in 0 ..< len(good) {
		bad := transmute([]u8)strings.clone(good, context.temp_allocator)
		bad[i] ~= 0x01
		refused(t, path, name, &big, string(bad), "flipped", i)
		bad[i] ~= 0x81
		refused(t, path, name, &big, string(bad), "high bit", i)
		refused(t, path, name, &big, good[:i], "cut", i)
	}
	refused(t, path, name, &big, strings.concatenate({good, "x"}, context.temp_allocator), "longer")
	for at in ([?]int{32, 40 + 152}) {
		for n in ([?]u64{max(u64), max(u64) - 7, 1 << 63, u64(len(good))}) {
			bad := transmute([]u8)strings.clone(good, context.temp_allocator)
			copy(bad[at:], eight(n))
			// Also with a right hash, so that only the length is wrong.
			refused(t, path, name, &big, hashed(string(bad[32:])), "length", at)
		}
	}
	testing.expectf(t, big.size < 256, "an allocation of %d bytes for a file of %d", big.size, len(good))

	// A right hash over a wrong head.
	other := entry_digest(Entry_Name{})
	cases := [?]struct {
		what: string,
		head: [8]string,
	} {
		{"another name", right_head(other)},
		{"status 304", right_head(name, status = 304)},
		{"status 0", right_head(name, status = 0)},
		{"unknown flag", right_head(name, flags = 8)},
		{"a tag with a quote", right_head(name, tag = "v\"1")},
		{"a tag with a line end", right_head(name, tag = "v1\r\nx: y")},
	}
	for item in cases {
		wrong := item.head
		refused(t, path, name, &big, hashed(framed(framed(..wrong[:]), "abc")), item.what)
	}
	refused(t, path, name, &big, hashed(framed(framed(..head[:7]), "abc")), "a field too few")
	refused(t, path, name, &big, hashed(framed(framed(head[0], head[1], head[2], head[3], head[4], head[5], head[6], head[7], ""), "abc")), "a field too many")
	refused(t, path, name, &big, hashed(framed(framed("soko-cache-2", head[1], head[2], head[3], head[4], head[5], head[6], head[7]), "abc")), "another format")
	refused(t, path, name, &big, hashed(framed(framed(head[0], head[1], "200", head[3], head[4], head[5], head[6], head[7]), "abc")), "a short number")
	refused(t, path, name, &big, hashed(framed(framed(head[0], head[1], head[2][:7], head[3], head[4], head[5], head[6], head[7]), "abc")), "seven bytes of a right number")
	long := strings.repeat("x", ENTRY_HEAD_MAX, context.temp_allocator)
	refused(t, path, name, &big, hashed(framed(framed(head[0], head[1], head[2], head[3], head[4], head[5], long, head[7]), "abc")), "a long head")
}

// ---------------------------------------------------------------- the calls

@(test)
test_cache_hits_in_every_form :: proc(t: ^testing.T) {
	forms := [?]Maybe(Range_Spec){
		nil, Range_Spec{kind = .Closed, first = 2, last = 5}, Range_Spec{kind = .Open, first = 4}, Range_Spec{kind = .Suffix, count = 3},
	}
	d: Desk
	if !desk_open(t, &d, "forms") { return }
	defer desk_close(&d)
	for form, i in forms {
		opts := Cached_Options{range = form}
		visit(t, &d, FIRST, opts)
		testing.expect_value(t, dir_count(d.dir), i + 1)
		visit(t, &d, HIT, opts)
		testing.expect_value(t, string(d.shop.last[:d.shop.last_n]), "\"v1\"")
		// The stored answer is the answer.
		plain, pe := get_object_bytes(&d.client, "example-bucket", "object", {range = form})
		defer get_result_destroy(&plain, d.client.allocator)
		again, ae := get_object_cached(&d.client, &d.cache, "example-bucket", "object", opts)
		defer cached_result_destroy(&again, d.client.allocator)
		testing.expect(t, pe == .None && ae == .None && again.hit && again.meta == plain.meta && string(again.data) == string(plain.data))
	}
	e: Desk
	if !desk_open(t, &e, "empty", size = 0) { return }
	defer desk_close(&e)
	visit(t, &e, FIRST)
	visit(t, &e, HIT)
	visit(t, &e, {version = 1, hit = true, sent = 3, asked = 3}, said = {.Busy, .Busy}) // the failure of the repeats is gone too
}

@(test)
test_cache_follows_the_object :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "follows") { return }
	defer desk_close(&d)
	visit(t, &d, FIRST)
	d.shop.version = 2
	visit(t, &d, {version = 2, stored = true, sent = 1, asked = 1})
	visit(t, &d, {version = 2, hit = true, sent = 1, asked = 1})
	visit(t, &d, {version = 2, hit = true, sent = 1, asked = 1}, said = {.Blank})
	// A 304 that is not about the stored version: once more without the condition.
	for say in ([?]Say{.Other, .Weak_Same, .Garbled, .Double}) {
		visit(t, &d, {version = 2, stored = true, sent = 2, asked = 1}, said = {say})
		visit(t, &d, {version = 2, stored = true, sent = 4, asked = 2}, said = {.Busy, say, .Busy})
	}
	before := file_text(the_entry(&d))
	visit(t, &d, {err = .Not_Found_Object, sent = 2, asked = 1}, said = {.Other, .Gone})
	visit(t, &d, {err = .Not_Modified, sent = 2, asked = 1}, said = {.Other, .Other})
	testing.expect(t, file_text(the_entry(&d)) == before)
	visit(t, &d, {version = 2, hit = true, sent = 2, asked = 2}, said = {.Busy, .Blank})
	// The note about a 304 is of the last head that the gate has seen.
	g := Gate{op = .Get_Object, max_memory = 1, same_tag = "v1"}
	for step in ([?]struct {
		status: int,
		tag:    string,
		other:  bool,
	}{{304, "\"v2\"", true}, {304, "\"v1\"", false}, {304, "\"v2\"", true}, {503, "\"v2\"", false}}) {
		fields := [1]http.Field{{"ETag", step.tag}}
		head := http.Head{status = step.status, fields = fields[:]}
		gate_decide(&g, &head)
		testing.expect_value(t, g.other_tag, step.other)
	}
}

@(test)
test_cache_stores_only_what_it_can_check :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "stores", {max_entry = 10}) { return }
	defer desk_close(&d)
	UNSTORED :: Want{version = 1, sent = 1}
	for say in ([?]Say{.Weak, .Untagged, .Long_Type}) {
		visit(t, &d, UNSTORED, said = {say})
		testing.expect_value(t, dir_count(d.dir), 0)
	}
	visit(t, &d, FIRST, said = {.Long_Type_Fits})
	visit(t, &d, HIT)
	d.shop.size = 11
	d.shop.version = 2
	before := file_text(the_entry(&d))
	visit(t, &d, {version = 2, sent = 1, asked = 1}) // one byte above max_entry; the older entry stays
	testing.expect(t, before != "?" && file_text(the_entry(&d)) == before)
	visit(t, &d, {err = .Not_Modified, sent = 1}, {range = Range_Spec{kind = .Open, first = 1}}, {.Other}) // nobody asked for it
}

@(test)
test_cache_errors_are_those_of_the_get :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "errors") { return }
	defer desk_close(&d)
	d.client.retries = 2
	visit(t, &d, FIRST)
	before := file_text(the_entry(&d))
	visit(t, &d, {err = .Limit, sent = 1}, {max_bytes = 9}) // the stored body is no entry for this call
	visit(t, &d, HIT, {max_bytes = 10})
	visit(t, &d, {err = .Not_Found_Object, sent = 1, asked = 1}, said = {.Gone})
	visit(t, &d, {err = .Access_Denied, sent = 1, asked = 1}, said = {.Denied})
	visit(t, &d, {err = .Invalid_Range, sent = 1, asked = 1}, said = {.Unsatisfiable})
	visit(t, &d, {err = .Unavailable, sent = 3, asked = 3}, said = {.Busy, .Busy, .Busy})
	testing.expect(t, before != "?" && file_text(the_entry(&d)) == before)
	// The cap of the client counts as well.
	d.client.max_resp = 9
	visit(t, &d, {err = .Limit, sent = 1})
	d.client.max_resp = 1 << 20

	// Refused before anything is sent.
	visit(t, &d, {err = .Invalid_Input}, {range = Range_Spec{kind = .Closed, first = 2, last = 1}})
	f: Failure
	defer failure_destroy(&f)
	_, e := get_object_cached(&d.client, &d.cache, "b", "object", {}, &f)
	testing.expect(t, e == .Invalid_Bucket && f.err == e)
	_, e = get_object_cached(&d.client, &d.cache, "example-bucket", "", {}, &f)
	testing.expect(t, e == .Invalid_Key && f.err == e)
	d.client.caps = {.Write}
	visit(t, &d, {err = .Policy_Denied})
	counter := Fault{inner = d.client.allocator}
	d.client.allocator = fault_allocator(&counter)
	_, e = get_object_cached(&d.client, &d.cache, "example-bucket", "object")
	testing.expect(t, e == .Policy_Denied && counter.count == 0, "refused before the entry is looked for")
	d.client.allocator = counter.inner
	d.client.caps = {.Read}
	closed: Cache
	_, e = get_object_cached(&d.client, &closed, "example-bucket", "object", {}, &f)
	testing.expect(t, e == .Invalid_Input && f.err == e)
	_, e = cache_clear(&closed)
	testing.expect_value(t, e, Error.Invalid_Input)
	testing.expect_value(t, d.shop.sent, 0)
	testing.expect_value(t, dir_count(d.dir), 1)
}

@(test)
test_cache_keys_the_client :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "keys") { return }
	defer desk_close(&d)
	visit(t, &d, FIRST)
	token := d.client.token
	d.client.token = "opaque/+==x"
	visit(t, &d, FIRST)
	d.client.token = token
	scoped: Cache
	defer cache_close(&scoped)
	testing.expect_value(t, cache_open(&scoped, d.dir, {scope = "other"}), Error.None)
	r, e := get_object_cached(&d.client, &scoped, "example-bucket", "object")
	testing.expect(t, e == .None && r.stored && !r.hit)
	cached_result_destroy(&r, d.client.allocator)
	visit(t, &d, HIT)
	testing.expect_value(t, dir_count(d.dir), 3)
	infos, _ := os.read_directory_by_path(d.dir, -1, context.temp_allocator)
	for info in infos {
		text := file_text(fmt.tprintf("%s/%s", d.dir, info.name))
		for secret in ([?]string{"fixture-only", "opaque", "EXAMPLE", "example-bucket", "object", "other"}) {
			testing.expectf(t, !strings.contains(text, secret), "%s is in the file", secret)
		}
		testing.expect(t, info.mode & {.Read_Group, .Write_Group, .Read_Other, .Write_Other} == {})
	}
}

// ---------------------------------------------------------------- the directory

@(test)
test_cache_open_looks_at_the_directory :: proc(t: ^testing.T) {
	root := fresh_dir("cache-open")
	defer os.remove_all(root)
	at :: proc(root, name: string) -> string { return fmt.tprintf("%s/%s", root, name) }
	testing.expect(t, put_file(at(root, "file"), "x"))
	testing.expect(t, os.make_directory(at(root, "real")) == nil)
	testing.expect(t, posix.symlink(path_c("real"), path_c(at(root, "link"))) == .OK)
	for mode, i in ([?]posix.mode_t{{.IRUSR, .IWUSR, .IXUSR, .IWGRP}, {.IRUSR, .IWUSR, .IXUSR, .IWOTH}, transmute(posix.mode_t)posix._mode_t(0o777)}) {
		p := at(root, fmt.tprintf("open%d", i))
		testing.expect(t, os.make_directory(p) == nil && posix.chmod(path_c(p), mode) == .OK)
		k: Cache
		testing.expectf(t, cache_open(&k, p) == .Invalid_Input && k == {}, "mode %v", mode)
	}
	for bad in ([?]string{"", at(root, "file"), at(root, "file/"), at(root, "link"), at(root, "link/"), "/", "a\x00b"}) {
		k: Cache
		testing.expectf(t, cache_open(&k, bad) == .Invalid_Input && k == {}, "%q was accepted", bad)
		cache_close(&k)
	}
	k: Cache
	testing.expect_value(t, cache_open(&k, at(root, "x"), {max_entry = u64(max(int) / 2) + 1}), Error.Invalid_Input)
	testing.expect(t, !os.exists(at(root, "x")))
	testing.expect_value(t, cache_open(&k, at(root, "file/x")), Error.File_Io)
	for good in ([?]string{at(root, "real"), at(root, "a/b/c"), at(root, "a/b/c//"), at(root, "slash/")}) { // all relative
		testing.expectf(t, cache_open(&k, good, {max_entry = u64(max(int) / 2)}) == .None && k.open, "%q", good)
		st: posix.stat_t
		testing.expect(t, posix.lstat(path_c(k.dir), &st) == .OK && posix.S_ISDIR(st.st_mode))
		if good != at(root, "real") { testing.expectf(t, st.st_mode & {.IRGRP, .IXGRP, .IROTH, .IXOTH} == {}, "%q: %v", good, st.st_mode) }
		cache_close(&k)
		cache_close(&k)
		testing.expect(t, k == {})
	}
	testing.expect_value(t, DEFAULT_CACHE_ENTRY, u64(64 << 20))
}

@(test)
test_cache_odd_things_in_the_place :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "place") { return }
	defer desk_close(&d)
	visit(t, &d, FIRST)
	path := the_entry(&d)
	aside := fmt.tprintf("%s/aside", d.root)
	WRITTEN_OVER :: Want{version = 1, stored = true, sent = 1, trouble = .Read_Failed}

	testing.expect(t, os.rename(path, aside) == nil && posix.symlink(path_c("../aside"), path_c(path)) == .OK)
	good := file_text(aside)
	visit(t, &d, WRITTEN_OVER)
	visit(t, &d, HIT)
	testing.expect(t, file_text(aside) == good)

	os.remove(path)
	testing.expect(t, posix.mkfifo(path_c(path), {.IRUSR, .IWUSR}) == .OK)
	visit(t, &d, WRITTEN_OVER) // at once: a FIFO without a writer does not hold the call
	visit(t, &d, HIT)

	testing.expect(t, posix.chmod(path_c(path), {}) == .OK)
	visit(t, &d, WRITTEN_OVER)
	visit(t, &d, HIT)

	os.remove(path)
	testing.expect(t, os.make_directory(path) == nil)
	visit(t, &d, {version = 1, sent = 1, trouble = .Write_Failed}) // a rename cannot replace a directory
	testing.expect_value(t, dir_count(d.dir), 1)
	os.remove(path)

	testing.expect(t, put_file(path, good[:len(good) - 1]))
	visit(t, &d, {version = 1, stored = true, sent = 1, trouble = .Damaged})
	visit(t, &d, HIT)
	testing.expect_value(t, open_files(d.root), 0)
	n, e := cache_clear(&d.cache)
	testing.expect(t, n == 1 && e == .None && open_files(d.root) == 0)
}

@(test)
test_cache_directory_goes_away :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "goes") { return }
	defer desk_close(&d)
	visit(t, &d, FIRST)
	os.remove_all(d.dir)
	n, e := cache_clear(&d.cache)
	testing.expect(t, n == 0 && e == .None)
	visit(t, &d, FIRST) // it is made again
	testing.expect(t, posix.chmod(path_c(d.dir), {.IRUSR, .IXUSR}) == .OK)
	visit(t, &d, HIT)
	d.shop.version = 2
	visit(t, &d, {version = 2, sent = 1, asked = 1, trouble = .Write_Failed})
	n, e = cache_clear(&d.cache)
	testing.expect(t, n == 0 && e == .File_Io)
	testing.expect(t, posix.chmod(path_c(d.dir), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	visit(t, &d, {version = 2, stored = true, sent = 1, asked = 1})
}

@(test)
test_cache_store_faults :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "faults") { return }
	defer desk_close(&d)
	visit(t, &d, FIRST)
	before := file_text(the_entry(&d))
	d.shop.version = 2
	for point in ([?]Stage_Fault_Point{.Sync, .Close, .Rename}) {
		d.fault = {point = point, remaining = 1}
		visit(t, &d, {version = 2, sent = 1, asked = 1, trouble = .Write_Failed})
		testing.expectf(t, before != "?" && file_text(the_entry(&d)) == before, "%v", point) // and no stage beside it
	}
	d.fault = {point = .Rename, remaining = 1, deny_cleanup = true}
	visit(t, &d, {version = 2, sent = 1, asked = 1, trouble = .Cleanup_Failed})
	testing.expect_value(t, dir_count(d.dir), 2)
	d.fault = {}
	n, e := cache_clear(&d.cache)
	testing.expect(t, n == 2 && e == .None && dir_count(d.dir) == 0)

	// cache_clear takes the stage of a store that runs. Nothing is left, so it is no failed cleanup.
	d.fault = {on_stage = proc(user: rawptr, _: ^Stage) { cache_clear((^Cache)(user)) }, user = &d.cache}
	visit(t, &d, {version = 2, sent = 1, trouble = .Write_Failed})
	testing.expect_value(t, dir_count(d.dir), 0)
}

@(test)
test_cache_clear_takes_only_its_own :: proc(t: ^testing.T) {
	d: Desk
	if !desk_open(t, &d, "clear") { return }
	defer desk_close(&d)
	visit(t, &d, FIRST)
	visit(t, &d, FIRST, {range = Range_Spec{kind = .Open, first = 1}})
	zeros := strings.repeat("0", 64, context.temp_allocator)
	at :: proc(d: ^Desk, parts: ..string) -> string { return fmt.tprintf("%s/%s", d.dir, strings.concatenate(parts, context.temp_allocator)) }
	stays := [?]string{
		at(&d, "soko-cache-x"), at(&d, "book"), at(&d, CACHE_PREFIX, zeros[:63]), at(&d, CACHE_PREFIX, zeros, "0"),
		at(&d, CACHE_PREFIX, zeros[:63], "A"), at(&d, CACHE_PREFIX, zeros[:63], "g"), at(&d, STAGE_PREFIX, zeros[:15]),
		at(&d, STAGE_PREFIX, zeros[:15], "G"), at(&d, "soko-cachf-", zeros),
	}
	for p in stays { testing.expect(t, put_file(p, "x")) }
	testing.expect(t, put_file(at(&d, STAGE_PREFIX, "0123456789abcdef"), "x"))
	n, e := cache_clear(&d.cache)
	testing.expect(t, n == 3 && e == .None)
	for p in stays { testing.expectf(t, os.exists(p), "%s is gone", p) }
	testing.expect_value(t, dir_count(d.dir), len(stays))

	// More than one buffer of the directory, and one that cannot go.
	testing.expect(t, os.make_directory(at(&d, CACHE_PREFIX, zeros)) == nil)
	MANY :: 700
	for i in 0 ..< MANY { testing.expect(t, put_file(at(&d, CACHE_PREFIX, fmt.tprintf("%064x", i + 0x1000)), "")) }
	n, e = cache_clear(&d.cache)
	testing.expect_value(t, n, MANY)
	testing.expect_value(t, e, Error.File_Io)
	testing.expect_value(t, dir_count(d.dir), len(stays) + 1)
}

// ---------------------------------------------------------------- threads and memory

@(private = "file")
Crowd :: struct {
	desk:    ^Desk, // lifetime: the test owns it and joins every thread
	wrong:   int, // atomic
	hits:    int, // atomic
	working: int, // atomic: readers that are not done
}

@(private = "file")
crowd_read :: proc(c: ^Crowd) {
	defer sync.atomic_sub(&c.working, 1)
	d := c.desk
	for i in 0 ..< 60 {
		if i % 20 == 10 {
			sync.mutex_lock(&d.shop.lock)
			d.shop.version = 3 - d.shop.version // 1 and 2 in turn
			sync.mutex_unlock(&d.shop.lock)
		}
		r, e := get_object_cached(&d.client, &d.cache, "example-bucket", "object")
		good := e == .None && len(r.data) == int(d.shop.size) && len(r.meta.etag) == 2
		if good {
			version := int(r.meta.etag[1] - '0')
			good = version == 1 || version == 2
			for b, j in r.data { good &&= b == shop_byte(version, u64(j)) }
			good &&= r.trouble == .None || r.trouble == .Write_Failed // cache_clear took the stage
		}
		if !good { sync.atomic_add(&c.wrong, 1) }
		if r.hit { sync.atomic_add(&c.hits, 1) }
		cached_result_destroy(&r, d.client.allocator)
	}
}

@(private = "file")
crowd_clear :: proc(c: ^Crowd) {
	for sync.atomic_load(&c.working) > 0 {
		if _, e := cache_clear(&c.desk.cache); e != .None { sync.atomic_add(&c.wrong, 1) }
		thread.yield()
	}
}

@(test)
test_cache_threads_share_a_directory :: proc(t: ^testing.T) {
	d: Desk
	locked: mem.Mutex_Allocator
	mem.mutex_allocator_init(&locked, context.allocator)
	d.root = fresh_dir("cache-threads")
	d.dir = fmt.tprintf("%s/cache", d.root)
	d.shop = {size = 5000, version = 1}
	hooks := Hooks{user = &d.shop, transport = shop_transport, sleep = shop_sleep}
	testing.expect_value(t, client_init(&d.client, test_config(), hooks, mem.mutex_allocator(&locked)), Error.None)
	testing.expect_value(t, cache_open(&d.cache, d.dir, {}, mem.mutex_allocator(&locked)), Error.None)
	defer desk_close(&d)
	READERS :: 8
	crowd := Crowd{desk = &d, working = READERS}
	handles: [READERS + 1]^thread.Thread
	for &h, i in handles {
		h = thread.create_and_start_with_poly_data(&crowd, crowd_read if i < READERS else crowd_clear) // lifetime: joined below
		if h == nil {
			sync.atomic_add(&crowd.wrong, 1)
			if i < READERS { sync.atomic_sub(&crowd.working, 1) }
		}
	}
	for h in handles { if h != nil { thread.destroy(h) } }
	testing.expect_value(t, crowd.wrong, 0)
	d.shop.version = 1
	n, e := cache_clear(&d.cache)
	testing.expect(t, n <= 1 && e == .None && dir_count(d.dir) == 0, "no stage is left")
	visit(t, &d, FIRST)
	visit(t, &d, HIT)
}

@(test)
test_cache_allocation_sweep :: proc(t: ^testing.T) {
	root := fresh_dir("cache-sweep")
	defer os.remove_all(root)
	clean_runs := 0
	for k in 1 ..= 400 {
		dir := fmt.tprintf("%s/c%d", root, k)
		shop := Shop{size = 10, version = 1}
		c: Client
		hooks := Hooks{user = &shop, transport = shop_transport, sleep = shop_sleep}
		if !testing.expect_value(t, client_init(&c, test_config(), hooks), Error.None) { return }
		f := Fault{fail_at = k, inner = context.allocator}
		c.allocator = fault_allocator(&f)
		failed := false
		cache: Cache
		if e := cache_open(&cache, dir, {scope = "s"}, c.allocator); e != .None {
			testing.expect_value(t, e, Error.Allocation)
			testing.expect(t, cache == {})
			failed = true
		}
		// Store, hit, and an answer that sends the call around again.
		for said, i in ([3][]Say{nil, nil, {.Other_If_Asked}}) {
			if failed && !cache.open { break }
			shop.sent, shop.said = 0, said
			r, e := get_object_cached(&c, &cache, "example-bucket", "object")
			if e != .None {
				testing.expectf(t, e == .Allocation && no_result(r), "allocation %d, call %d: %v", k, i, e)
				failed = true
			} else {
				right := len(r.data) == 10
				for b, j in r.data { right &&= b == shop_byte(1, u64(j)) }
				testing.expectf(t, right && r.trouble != .Damaged && r.trouble != .Cleanup_Failed, "allocation %d, call %d: %v", k, i, r.trouble)
			}
			cached_result_destroy(&r, c.allocator)
		}
		if cache.open {
			// What is in the directory is whole, and no stage is in it.
			left := dir_count(dir)
			testing.expectf(t, left == 0 || left == 1, "allocation %d: %d files", k, left)
			n, e := cache_clear(&cache)
			if e != .None { testing.expectf(t, e == .Allocation && n == 0, "allocation %d: %v", k, e) } else { testing.expect_value(t, n, left) }
		}
		cache_close(&cache)
		c.allocator = context.allocator
		client_destroy(&c)
		if f.count < k { clean_runs += 1 }
		if clean_runs == 2 { return }
	}
	testing.expect(t, false, "the sweep did not reach its end")
}
