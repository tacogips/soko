#+test
#+build darwin
package s3

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "../../vendor/odin-http-client/odin/http"

// Every allocation of a request target, of object metadata and of one download fails once, in
// turn. The later ones succeed, so a call that goes on has a hole in its data. The test runner
// reports what a failed call leaves in memory.

SWEEP_LIMIT :: 1000 // no call below makes so many allocations

// ---------------------------------------------------------------- targets

@(private = "file")
Target_Case :: struct {
	name:    string,
	service: bool, // build_service_target, which takes none of the next four
	style:   Addressing,
	key:     Maybe(string),
	query:   Maybe(Page_Query),
	host, path, query_text: string, // expected
	failures: int,
	exact:    bool, // failures is the number, otherwise the least one
}

@(test)
test_build_target_allocation_sweep :: proc(t: ^testing.T) {
	KEY :: "/a//../東 &+%2F"
	KEY_PATH :: "//a//../%E6%9D%B1%20%26%2B%252F"
	LISTING :: "list-type=2&prefix=documents%2Fh%2F&delimiter=%2F&continuation-token=page%2B%2F%3D%26&start-after=a%20b&max-keys=1000"
	listing := Page_Query{prefix = "documents/h/", delimiter = "/", continuation_token = "page+/=&", start_after = "a b", max_keys = 1000}
	blanks := strings.repeat(" ", 1024, context.temp_allocator)
	blanks_path := strings.concatenate({"/api/abc/", strings.repeat("%20", 1024, context.temp_allocator)}, context.temp_allocator)
	cases := [?]Target_Case{
		{name = "path style", style = .Path_Style, key = KEY, host = "store.test:9443", path = "/api/abc" + KEY_PATH, failures = 6},
		{name = "virtual host", style = .Virtual_Host, key = KEY, host = "abc.store.test:9443", path = "/api" + KEY_PATH, failures = 6},
		{name = "listing", style = .Path_Style, query = listing, host = "store.test:9443", path = "/api/abc", query_text = LISTING, failures = 6},
		{name = "long key", style = .Path_Style, key = blanks, host = "store.test:9443", path = blanks_path, failures = 9},
		{name = "service", service = true, host = "store.test:9443", path = "/api", failures = 3, exact = true},
	}
	parts, pe := parse_endpoint("https://store.test:9443/api///")
	if !testing.expect_value(t, pe, Error.None) { return }
	for item in cases {
		tail := strings.concatenate({"?", item.query_text}, context.temp_allocator) if item.query_text != "" else ""
		uri := strings.concatenate({"https://", item.host, item.path, tail}, context.temp_allocator)
		failed, done := 0, false
		for k in 1 ..= SWEEP_LIMIT {
			fault := Fault{fail_at = k, inner = context.allocator}
			allocator := fault_allocator(&fault)
			got: Target
			e: Error
			if item.service {
				got, e = build_service_target(parts, allocator)
			} else {
				got, e = build_target(parts, item.style, "abc", item.key, item.query, allocator)
			}
			defer target_destroy(&got, allocator)
			if fault.count < k {
				testing.expectf(t, e == .None && got == Target{item.host, item.path, item.query_text, uri}, "%s: %v %v", item.name, e, got)
				done = true
				break
			}
			failed += 1
			testing.expectf(t, e == .Allocation && got == {}, "%s, allocation %d: %v %v", item.name, k, e, got)
		}
		testing.expectf(t, done && (failed == item.failures if item.exact else failed >= item.failures), "%s: %d allocations failed", item.name, failed)
	}
}

// ---------------------------------------------------------------- metadata

@(test)
test_object_meta_allocation_sweep :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:     string,
		fields:   []Header_Pair,
		failures: int,
		want:     Object_Meta,
	} {
		{"type and tag", {{"Content-Type", "text/plain"}, {"ETag", "\"v1\""}, {"Content-Length", "5"}}, 2,
			{status = 200, has_length = true, length = 5, content_type = "text/plain", has_type = true, etag = "v1", has_etag = true}},
		{"weak tag", {{"ETag", "W/\"v1\""}}, 1, {status = 200, etag = "v1", etag_weak = true, has_etag = true}},
		{"type", {{"Content-Type", "text/plain"}}, 1, {status = 200, content_type = "text/plain", has_type = true}},
		{"empty texts", {{"ETag", "\"\""}, {"Content-Type", ""}}, 0, {status = 200, has_type = true, has_etag = true}},
	}
	for item in cases {
		failed, done := 0, false
		for k in 1 ..= SWEEP_LIMIT {
			fault := Fault{fail_at = k, inner = context.allocator}
			allocator := fault_allocator(&fault)
			got, e := parse_object_meta(200, item.fields, 2026, allocator)
			defer object_meta_destroy(&got, allocator)
			if fault.count < k {
				testing.expectf(t, e == .None && got == item.want, "%s: %v %v", item.name, e, got)
				done = true
				break
			}
			failed += 1
			testing.expectf(t, e == .Allocation && got == {}, "%s, allocation %d: %v %v", item.name, k, e, got)
		}
		testing.expectf(t, done && failed == item.failures, "%s: %d allocations failed", item.name, failed)
	}
}

// ---------------------------------------------------------------- one download

@(private = "file")
OBJECT :: "0123456789"

// Shelf holds one object of 10 bytes. It answers each request with the next status of its list.
@(private = "file")
Shelf :: struct {
	answers: []int, // borrowed from the case
	asked:   int,
	heads:   int,
	strange: bool, // a request that the case does not expect
}

@(private = "file")
shelf_sleep :: proc(_: rawptr, _: u64) {}

// shelf_transport reports each failed allocation, as the real transport does.
@(private = "file")
shelf_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Shelf)(user) // lifetime: the test owns it until the call returns, on this thread
	if s.asked >= len(s.answers) {
		s.strange = true
		return {}, {err = .Socket_Io, phase = .Send}
	}
	status := s.answers[s.asked]
	s.asked += 1
	text: string
	range := field_of(req.headers, "range")
	switch {
	case req.method == .HEAD: s.heads += 1
	case field_of(req.headers, "if-match") != "\"v1\"": s.strange = true
	case status == 503: text = "<Error><Code>SlowDown</Code></Error>"
	case status == 200: text = OBJECT
	case status == 206: text = OBJECT[2:6]
	}
	s.strange ||= range != ("bytes=2-5" if status == 206 else "")

	fields, fe := make([]http.Field, 3, allocator)
	if fe != nil { return {}, {err = .Allocation, phase = .Head} }
	length := "10"
	switch len(text) {
	case 4: length = "4"
	case 36: length = "36"
	}
	fields[0], fields[1] = {"content-length", length}, {"etag", "\"v1\""}
	fields[2] = {"content-range", "bytes 2-5/10"} if status == 206 else {"content-type", "text/plain"}
	resp := http.Response{head = {status = status, fields = fields}, count = u64(len(text)), allocator = allocator}
	d := req.decide(req.user, &resp.head)
	switch d.action {
	case .Reject:
		http.head_destroy(&resp.head, allocator)
		return {}, {err = .Head_Rejected, phase = .Head, status = status}
	case .File:
		if sys_write(i32(d.region.fd), raw_data(text), uint(len(text))) != len(text) {
			http.head_destroy(&resp.head, allocator)
			return {}, {err = .File_Io, phase = .Body, status = status}
		}
	case .Memory, .Stream:
		if len(text) == 0 { break }
		body, be := make([]u8, len(text), allocator)
		if be != nil {
			http.head_destroy(&resp.head, allocator)
			return {}, {err = .Allocation, phase = .Body, status = status}
		}
		copy(body, text)
		resp.body = body
	}
	return resp, {}
}

@(test)
test_download_file_allocation_sweep :: proc(t: ^testing.T) {
	dir := fresh_dir("download-allocations")
	defer os.remove_all(dir)
	dest := strings.concatenate({dir, "/out.bin"}, context.temp_allocator)
	cases := [?]struct {
		name:    string,
		opts:    Download_Options,
		answers: []int,
		want:    string,
		// error_details leaves out a code that it cannot copy, and the status alone says what comes
		// next. So these failures are harmless if the call repeats or begins again.
		harmless: int,
	} {
		{"whole", {}, {200, 200}, OBJECT, 0},
		{"range", {range = Range_Spec{kind = .Closed, first = 2, last = 5}}, {200, 206}, OBJECT[2:6], 0},
		{"repeat", {}, {200, 503, 200}, OBJECT, 4}, // two in the parser, its copy of the code, and ours
		{"durable", {durable = true}, {200, 200}, OBJECT, 0},
		{"restart", {restarts = 1}, {200, 412, 200, 200}, OBJECT, 1}, // the code in the failure of the first round
	}
	for item in cases {
		for details in ([2]bool{true, false}) {
			failed, harmless, done := 0, 0, false
			for k in 1 ..= SWEEP_LIMIT {
				if !testing.expect(t, os.write_entire_file(dest, "old") == nil) { return }
				shelf := Shelf{answers = item.answers}
				fault := Fault{inner = context.allocator}
				hooks := Hooks{user = &shelf, transport = shelf_transport, sleep = shelf_sleep}
				c: Client
				if !testing.expect_value(t, client_init(&c, test_config(), hooks, fault_allocator(&fault)), Error.None) { return }
				defer client_destroy(&c)
				fault.count, fault.fail_at = 0, k // the allocations of client_init do not count
				f: Failure
				defer failure_destroy(&f)
				r, e := download_file(&c, "example-bucket", "book", dest, item.opts, &f if details else nil)
				defer download_result_destroy(&r, c.allocator)
				label := fmt.tprintf("%s, details %v, allocation %d", item.name, details, k)
				data, re := os.read_entire_file(dest, context.temp_allocator)
				testing.expectf(t, re == nil && dir_count(dir) == 1 && !shelf.strange, "%s: %v, %d entries, %v", label, re, dir_count(dir), shelf)
				if e == .None {
					meta := Object_Meta{status = 200, has_length = true, length = 10, content_type = "text/plain", has_type = true, etag = "v1", has_etag = true}
					want := Download_Result{meta = meta, downloaded = u64(len(item.want)), durable = item.opts.durable, restarts = item.opts.restarts}
					testing.expectf(t, string(data) == item.want && r == want && f == {}, "%s: %v %v %v", label, r, string(data), f)
					testing.expectf(t, shelf.asked == len(item.answers), "%s: %d requests", label, shelf.asked)
					if fault.count < k {
						done = true
						break
					}
					harmless += 1
					continue
				}
				failed += 1
				testing.expectf(t, e == .Allocation && r == {} && string(data) == "old", "%s: %v %v %v", label, e, r, string(data))
				if details {
					testing.expectf(t, f.err == .Allocation && !f.published && !f.cleanup_failed, "%s: %v", label, f)
					testing.expectf(t, f.restarts == max(shelf.heads - 1, 0) || f.restarts == shelf.heads, "%s: %v", label, f)
				}
			}
			testing.expectf(t, done && failed > 20 && harmless == item.harmless, "%s: %d failures ended the call, %d did not", item.name, failed, harmless)
		}
	}
}
