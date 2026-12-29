// Client half of tests/signing/reader.py: the pinned reader with real sockets and threads.
//
//   reader <port> <directory>
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import s3 "../../odin/s3"

BUCKET :: "example-bucket"
TAIL :: 4096
SUM :: u64(154_003) // bytes of the three joined requests

WANTS := [?]s3.Read_Range{
	{900_000, 100_003}, {0, 1000}, {1500, 1000}, {3400, 600}, {500, 700}, {0, 0}, {500_000, 50_000}, {500_000, 50_000},
}

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("reader check failed:", what)
		os.exit(1)
	}
}

// pressed is the caller's cancel button: the server writes the file once the first answer is out.
pressed :: proc(user: rawptr) -> bool {
	return os.exists((^string)(user)^) // lifetime: main owns the string until the reader is closed
}

// batch opens a reader of its own, asks for WANTS and compares every byte.
batch :: proc(c: ^s3.Client, key: string, o: s3.Reader_Options, source: []u8, f: ^s3.Failure) -> s3.Error {
	r: s3.Reader
	check(s3.reader_open(&r, c, BUCKET, key, o, f) == .None && r.size == u64(len(source)), key)
	defer s3.reader_close(&r)
	got, e := s3.read_ranges(&r, WANTS[:], f)
	defer s3.ranges_destroy(&got)
	if e != .None {
		check(got.data == nil && f.err == e, "nothing after an error")
		return e
	}
	check(len(got.data) == len(WANTS), "one slice for each range")
	for w, i in WANTS { check(string(got.data[i]) == string(source[w.offset:][:w.length]), fmt.tprint(key, "range", i)) }
	return .None
}

main :: proc() {
	check(len(os.args) == 3, "usage: reader <port> <directory>")
	port, port_ok := strconv.parse_uint(os.args[1], 10)
	check(port_ok && port > 0 && port <= 65535, "port")
	source, re := os.read_entire_file(fmt.tprintf("%s/source.bin", os.args[2]), context.allocator)
	check(re == nil, "read source")
	defer delete(source)
	button := fmt.tprintf("%s/pressed", os.args[2])

	track: mem.Tracking_Allocator // it has a lock of its own
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	cfg := s3.default_config()
	cfg.endpoint = fmt.tprintf("http://127.0.0.1:%d", port)
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	cfg.retries = 2
	c: s3.Client
	check(s3.client_init(&c, cfg, {}, mem.tracking_allocator(&track)) == .None, "client_init")

	options := s3.Reader_Options{gap = 1000, max_span = 100_000, max_extra = 1500, workers = 4}
	f: s3.Failure
	check(batch(&c, "batch", options, source, &f) == .None, "batch")
	o := options
	o.max_bytes = SUM
	check(batch(&c, "exact", o, source, &f) == .None, "a batch as long as the limit")
	o.max_bytes = SUM - 1
	check(batch(&c, "limit", o, source, &f) == .Limit && f.attempts == 0, "a batch above the limit")
	check(batch(&c, "cut-once", options, source, &f) == .None, "a request that is cut once")
	check(batch(&c, "cut-always", options, source, &f) == .Unavailable && f.part_number == 2 && f.attempts == 3, "a request that is always cut")
	check(batch(&c, "replaced", options, source, &f) == .Precondition_Failed && f.status == 412, "an object that is replaced")

	{
		r: s3.Reader
		check(s3.reader_open(&r, &c, BUCKET, "tail", options, &f) == .None, "open for the tail")
		defer s3.reader_close(&r)
		tail, e := s3.prefetch_tail(&r, TAIL, &f)
		start := len(source) - TAIL
		check(e == .None && string(tail) == string(source[start:]), "tail")
		// The server has another object by now.
		inside, ie := s3.read_range(&r, u64(start) + 100, 1000, &f)
		check(ie == .None && string(inside) == string(source[start + 100:][:1000]), "a range in the tail")
		delete(inside, c.allocator)
		before, be := s3.read_range(&r, u64(start) - 1, 1000, &f)
		check(be == .Precondition_Failed && before == nil, "a range that begins before the tail")
		check(string(tail) == string(source[start:]), "the tail after a failed call")
	}

	o = options
	o.workers = 3
	o.cancel, o.cancel_user = pressed, &button
	check(batch(&c, "cancel", o, source, &f) == .Invalid_Input && f.cancelled && f.part_number == 0, "cancel after the first answer")

	s3.failure_destroy(&f)
	s3.client_destroy(&c)
	check(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "memory of the client")
	fmt.println("reader ok")
}
