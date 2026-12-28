// Client half of tests/signing/parallel.py: parallel downloads with real sockets and threads.
//
//   parallel <port> <directory>
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import s3 "../../odin/s3"
import "../../odin/sigv4"

BUCKET :: "example-bucket"
PART :: 65_536
RANGE_FIRST :: 70_000
RANGE_LAST :: 900_000

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("parallel check failed:", what)
		os.exit(1)
	}
}

// started is the caller's cancel button: pressed once a part is in the stage beside the file.
started :: proc(user: rawptr) -> bool {
	directory := (^string)(user)^ // lifetime: main owns the string until the download returns
	infos, err := os.read_directory_by_path(directory, -1, context.allocator)
	check(err == nil, "read the output directory")
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos { if info.name[0] == '.' && info.size > 0 { return true } }
	return false
}

main :: proc() {
	check(len(os.args) == 3, "usage: parallel <port> <directory>")
	port, port_ok := strconv.parse_uint(os.args[1], 10)
	check(port_ok && port > 0 && port <= 65535, "port")
	source, re := os.read_entire_file(fmt.tprintf("%s/source.bin", os.args[2]), context.allocator)
	check(re == nil, "read source")
	defer delete(source)
	out := fmt.tprintf("%s/out", os.args[2])

	cfg := s3.default_config()
	cfg.endpoint = fmt.tprintf("http://127.0.0.1:%d", port)
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	cfg.retries = 2
	c: s3.Client
	check(s3.client_init(&c, cfg) == .None, "client_init")
	defer s3.client_destroy(&c)

	options := s3.Parallel_Options{part_size = PART, parallel_above = PART, workers = 4}
	f: s3.Failure
	{
		hex := sigv4.digest_hex(sigv4.sha256(source))
		o := options
		o.expected_sha256 = string(hex[:])
		r, e := s3.download_file_parallel(&c, BUCKET, "whole", fmt.tprintf("%s/whole", out), o, &f)
		check(e == .None && r.verified && r.parts == 16 && r.downloaded == u64(len(source)), "whole object")
		s3.parallel_result_destroy(&r, c.allocator)

		hex = sigv4.digest_hex(sigv4.sha256(source[RANGE_FIRST:RANGE_LAST + 1]))
		o.range = s3.Range_Spec{kind = .Closed, first = RANGE_FIRST, last = RANGE_LAST}
		r, e = s3.download_file_parallel(&c, BUCKET, "range", fmt.tprintf("%s/range", out), o, &f)
		check(e == .None && r.verified && r.parts == 13 && r.downloaded == RANGE_LAST - RANGE_FIRST + 1, "range")
		check(r.meta.length == u64(len(source)), "length of the whole object")
		s3.parallel_result_destroy(&r, c.allocator)

		r, e = s3.download_file_parallel(&c, BUCKET, "cut-once", fmt.tprintf("%s/cut-once", out), options, &f)
		check(e == .None && r.parts == 16 && !r.verified, "a part that is cut once")
		s3.parallel_result_destroy(&r, c.allocator)
	}

	_, e := s3.download_file_parallel(&c, BUCKET, "cut-always", fmt.tprintf("%s/cut-always", out), options, &f)
	check(e == .Unavailable && f.part_number == 6 && f.attempts == 3 && !f.cancelled, "a part that is always cut")
	_, e = s3.download_file_parallel(&c, BUCKET, "replaced", fmt.tprintf("%s/replaced", out), options, &f)
	check(e == .Precondition_Failed && f.status == 412 && f.part_number > 0, "an object that is replaced")
	o := options
	o.cancel, o.cancel_user = started, &out
	_, e = s3.download_file_parallel(&c, BUCKET, "cancel", fmt.tprintf("%s/cancel", out), o, &f)
	check(e == .Invalid_Input && f.cancelled && f.part_number == 0, "cancel after the first part")
	s3.failure_destroy(&f)
	fmt.println("parallel ok")
}
