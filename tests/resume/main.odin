// Client half of tests/signing/resume.py: a parallel download that is killed and made again.
//
//   resume <port> <directory> <key> <sha256>
//
// Prints the bytes that were taken from the disk.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import s3 "../../odin/s3"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("resume check failed:", what)
		os.exit(1)
	}
}

main :: proc() {
	check(len(os.args) == 5, "usage: resume <port> <directory> <key> <sha256>")
	port, port_ok := strconv.parse_uint(os.args[1], 10)
	check(port_ok && port > 0 && port <= 65535, "port")

	cfg := s3.default_config()
	cfg.endpoint = fmt.tprintf("http://127.0.0.1:%d", port)
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	c: s3.Client
	check(s3.client_init(&c, cfg) == .None, "client_init")
	defer s3.client_destroy(&c)

	options := s3.Parallel_Options{part_size = 65_536, workers = 4, resume = true, expected_sha256 = os.args[4]}
	f: s3.Failure
	defer s3.failure_destroy(&f)
	r, e := s3.download_file_parallel(&c, "example-bucket", os.args[3], fmt.tprintf("%s/%s", os.args[2], os.args[3]), options, &f)
	check(e == .None && r.verified && r.parts == 16 && !r.leftover, fmt.tprint(e, f))
	fmt.println(r.reused)
	s3.parallel_result_destroy(&r, c.allocator)
}
