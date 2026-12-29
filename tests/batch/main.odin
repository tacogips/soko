// Client half of tests/signing/batch.py: copies and batch deletes over real loopback HTTP.
//
//   batch <port>
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import s3 "../../odin/s3"

SOURCE :: "source-bucket"
TARGET :: "example-bucket"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("batch check failed:", what)
		os.exit(1)
	}
}

open_client :: proc(c: ^s3.Client, port: uint, retries: int) {
	cfg := s3.default_config()
	cfg.endpoint = fmt.tprintf("http://127.0.0.1:%d", port)
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	cfg.retries = retries
	check(s3.client_init(c, cfg) == .None, "client_init")
}

expect :: proc(name: string, f: ^s3.Failure, err: s3.Error, status, attempts: int, code: string, effect: s3.Write_Effect) {
	if f.err != err || f.status != status || f.attempts != attempts || f.code != code || f.effect != effect {
		fmt.eprintfln("%s: got %v, want %v %d %d %q %v", name, f^, err, status, attempts, code, effect)
		os.exit(1)
	}
	s3.failure_destroy(f)
}

copied :: proc(c: ^s3.Client, key: string, opts: s3.Copy_Options = {}) {
	f: s3.Failure
	r, e := s3.copy_object(c, SOURCE, key, TARGET, key, opts, &f)
	defer s3.copy_result_destroy(&r, c.allocator)
	check(e == .None && r.has_etag && len(r.etag) == 64 && r.last_modified == "2026-01-01T00:00:00.000Z", key)
}

main :: proc() {
	check(len(os.args) == 2, "usage: batch <port>")
	port, ok := strconv.parse_uint(os.args[1], 10)
	check(ok && port > 0 && port <= 65535, "port")
	c, once: s3.Client
	open_client(&c, port, 2)
	defer s3.client_destroy(&c)
	open_client(&once, port, 0)
	defer s3.client_destroy(&once)
	f: s3.Failure
	wrong := s3.Copy_Options{source_if_match = "\"not-the-tag\""}

	copied(&c, "plain/a b+猫?versionId=1&x=%2F")
	_, e := s3.copy_object(&c, SOURCE, "wrong-tag", TARGET, "wrong-tag", wrong, &f)
	check(e == .Precondition_Failed, "copy with a wrong tag")
	expect("wrong-tag", &f, .Precondition_Failed, 412, 1, "PreconditionFailed", .None)
	copied(&c, "late")
	_, e = s3.copy_object(&once, SOURCE, "lost", TARGET, "lost", {}, &f)
	check(e == .Unavailable, "copy with a lost answer")
	expect("lost", &f, .Unavailable, 0, 1, "", .Unknown)

	{ // the largest request, with characters that XML escapes
		keys: [1000]string
		for &k, i in keys { k = fmt.tprintf("many/<%d>&\"'猫\r", i) }
		r, be := s3.delete_objects(&c, TARGET, keys[:], &f)
		defer s3.delete_report_destroy(&r, c.allocator)
		check(be == .None && r.deleted == 1000 && r.strangers == 0 && len(r.keys) == 1000, "1000 keys")
	}
	{
		r, be := s3.delete_objects(&c, TARGET, {"free", "denied", "not-there"}, &f)
		defer s3.delete_report_destroy(&r, c.allocator)
		check(be == .Access_Denied && len(r.keys) == 3 && r.deleted == 2 && r.failed == 1, "one denied key")
		check(r.keys[0] == {.Deleted, .Committed, ""} && r.keys[1] == {.Failed, .None, "AccessDenied"} && r.keys[2] == {.Deleted, .Committed, ""}, "lines with a denied key")
		expect("denied", &f, .Access_Denied, 200, 1, "AccessDenied", .Committed)
	}
	{
		r, be := s3.delete_objects(&c, TARGET, {"named", "silent"}, &f)
		defer s3.delete_report_destroy(&r, c.allocator)
		check(be == .Invalid_Response && len(r.keys) == 2 && r.unclear == 1, "a key left out")
		check(r.keys[0] == {.Deleted, .Committed, ""} && r.keys[1] == {.Unclear, .Unknown, ""}, "lines with a key left out")
		expect("silent", &f, .Invalid_Response, 200, 1, "", .Committed)
	}
	{
		r, be := s3.delete_objects(&c, TARGET, {"answer-lost", "second"}, &f)
		defer s3.delete_report_destroy(&r, c.allocator)
		check(be == .None && r.deleted == 2, "batch with a lost answer")
	}
	fmt.println("batch ok")
}
