// Client half of tests/signing/writes.py: real files, and answers that get lost on loopback.
//
//   writes <port> <closed port> <directory>
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import s3 "../../odin/s3"
import "../../odin/sigv4"

BUCKET :: "example-bucket"
RANGE_FIRST :: 70_000
RANGE_LAST :: 140_000

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("write check failed:", what)
		os.exit(1)
	}
}

port_argument :: proc(text: string) -> uint {
	port, ok := strconv.parse_uint(text, 10)
	check(ok && port > 0 && port <= 65535, "port")
	return port
}

open_client :: proc(c: ^s3.Client, port: uint, retries: int, scratch: string) {
	endpoint := fmt.tprintf("http://127.0.0.1:%d", port)
	cfg := s3.default_config()
	cfg.endpoint = endpoint
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	cfg.retries = retries
	cfg.scratch_dir = scratch
	check(s3.client_init(c, cfg) == .None, "client_init")
}

expect :: proc(name: string, f: ^s3.Failure, err: s3.Error, status: int, effect: s3.Write_Effect) {
	if f.err != err || f.status != status || f.effect != effect || f.source_changed {
		fmt.eprintfln("%s: got %v %d %v, want %v %d %v", name, f.err, f.status, f.effect, err, status, effect)
		os.exit(1)
	}
	s3.failure_destroy(f)
}

main :: proc() {
	check(len(os.args) == 4, "usage: writes <port> <closed port> <directory>")
	root := os.args[3]
	source := fmt.tprintf("%s/source.bin", root)
	scratch := fmt.tprintf("%s/scratch", root)
	check(os.make_directory(scratch) == nil, "scratch directory")
	c, once, nobody: s3.Client
	open_client(&c, port_argument(os.args[1]), 2, scratch)
	defer s3.client_destroy(&c)
	open_client(&once, port_argument(os.args[1]), 0, scratch)
	defer s3.client_destroy(&once)
	open_client(&nobody, port_argument(os.args[2]), 0, scratch)
	defer s3.client_destroy(&nobody)
	f: s3.Failure
	ours := transmute([]u8)string("ours")

	{ // a file there and back
		data, re := os.read_entire_file(source, context.allocator)
		check(re == nil, "read source")
		defer delete(data)
		p, e := s3.put_object_file(&c, BUCKET, "file", source, "", &f)
		check(e == .None && p.size == u64(len(data)), "put file")
		check(p.sha256 == sigv4.digest_hex(sigv4.sha256(data)), "digest of the file")
		s3.put_result_destroy(&p, c.allocator)
		r, de := s3.download_file(&c, BUCKET, "file", fmt.tprintf("%s/out/whole.bin", root), {}, &f)
		check(de == .None && r.downloaded == u64(len(data)), "download")
		s3.download_result_destroy(&r, c.allocator)
		part := s3.Range_Spec{kind = .Closed, first = RANGE_FIRST, last = RANGE_LAST}
		r, de = s3.download_file(&c, BUCKET, "file", fmt.tprintf("%s/out/range.bin", root), {range = part}, &f)
		check(de == .None && r.downloaded == RANGE_LAST - RANGE_FIRST + 1, "download a range")
		s3.download_result_destroy(&r, c.allocator)
	}

	create := s3.Put_Conditions{if_none_match = "*"}
	s3.put_object_bytes(&c, BUCKET, "create-lost", ours, "", &f, create)
	expect("create-lost", &f, .Precondition_Failed, 412, .Unknown)
	s3.put_object_bytes(&c, BUCKET, "create-cut", ours, "", &f, create)
	expect("create-cut", &f, .Precondition_Failed, 412, .Committed)
	s3.put_object_bytes(&c, BUCKET, "create-exists", ours, "", &f, create)
	expect("create-exists", &f, .Precondition_Failed, 412, .None)
	s3.delete_object(&c, BUCKET, "delete-lost", &f)
	expect("delete-lost", &f, .Not_Found_Object, 404, .Unknown)
	s3.put_object_file(&once, BUCKET, "file-lost", source, "", &f)
	expect("file-lost", &f, .Unavailable, 0, .Unknown)
	s3.put_object_bytes(&nobody, BUCKET, "nobody", ours, "", &f)
	expect("nobody listens", &f, .Unavailable, 0, .None)

	r, e := s3.download_file(&c, BUCKET, "download-cut-once", fmt.tprintf("%s/out/once.bin", root), {}, &f)
	check(e == .None, "download after a cut body")
	s3.download_result_destroy(&r, c.allocator)
	_, e = s3.download_file(&c, BUCKET, "download-cut-always", fmt.tprintf("%s/out/always.bin", root), {}, &f)
	check(e == .Unavailable && f.effect == .None && f.attempts == 3, "download of cut bodies only")
	s3.failure_destroy(&f)
	fmt.println("writes ok")
}
