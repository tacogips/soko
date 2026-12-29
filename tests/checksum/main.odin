// Client half of tests/signing/checksum.py: stores and reads objects whose SHA-256 the server keeps.
//
//   checksum <port> <directory>
//
// The directory holds source.bin, and out/ for the downloads.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import s3 "../../odin/s3"

BUCKET :: "example-bucket"

check :: proc(ok: bool, what: ..any) {
	if !ok {
		fmt.eprintln(..what)
		os.exit(1)
	}
}

// read_all reads one object with each of the three calls and compares what they report.
read_all :: proc(c: ^s3.Client, root, key: string, source: []u8, want: s3.Checksum_Seen, err := s3.Error.None, differs := false) {
	f: s3.Failure
	defer s3.failure_destroy(&f)
	bytes, e := s3.get_object_bytes(c, BUCKET, key, {checksum = true}, &f)
	check(e == err && bytes.checksum == want && f.digest_mismatch == differs, "bytes", key, e, bytes.checksum, f)
	check(string(bytes.data) == string(source) if err == .None else bytes.data == nil, "bytes", key, len(bytes.data))
	s3.get_result_destroy(&bytes, c.allocator)

	same :: proc(path: string, source: []u8) -> bool {
		data, e := os.read_entire_file(path, context.allocator)
		defer delete(data)
		return e == nil && string(data) == string(source)
	}
	path := fmt.tprintf("%s/out/%s", root, key)
	r, de := s3.download_file(c, BUCKET, key, path, {checksum = true}, &f)
	check(de == err && r.checksum == want && (de == .None || f.digest_mismatch == differs), "file", key, de, r.checksum, f)
	check(same(path, source) if err == .None else !os.exists(path), "file", key)
	s3.download_result_destroy(&r, c.allocator)

	path = strings.concatenate({path, ".parts"}, context.temp_allocator)
	p, pe := s3.download_file_parallel(c, BUCKET, key, path, {part_size = 8 << 20, parallel_above = 1, workers = 3, checksum = true}, &f)
	check(pe == err && p.checksum == want && (pe == .None || f.digest_mismatch == differs), "parts", key, pe, p.checksum, f)
	check(same(path, source) if err == .None else !os.exists(path), "parts", key)
	check(err != .None || p.parts == u64(3 if len(source) > 16 << 20 else 0), "parts", key, p.parts)
	s3.parallel_result_destroy(&p, c.allocator)
}

main :: proc() {
	check(len(os.args) == 3, "usage: checksum <port> <directory>")
	port, port_ok := strconv.parse_uint(os.args[1], 10)
	check(port_ok && port > 0 && port <= 65535, "port")
	root := os.args[2]
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator) // it has a lock of its own
	defer mem.tracking_allocator_destroy(&track)
	allocator := mem.tracking_allocator(&track)

	cfg := s3.default_config()
	cfg.endpoint = fmt.tprintf("http://127.0.0.1:%d", port)
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	cfg.retries = 1
	cfg.max_upload_bytes = 32 << 20
	cfg.max_response_bytes = 32 << 20
	c: s3.Client
	check(s3.client_init(&c, cfg, {}, allocator) == .None, "client_init")

	path := fmt.tprintf("%s/source.bin", root)
	source, re := os.read_entire_file(path, context.allocator)
	check(re == nil, "source.bin")
	defer delete(source)
	small := source[:1000]

	put :: proc(c: ^s3.Client, key: string, data: []u8, on: bool) {
		r, e := s3.put_object_bytes(c, BUCKET, key, data, checksum = on)
		check(e == .None && r.has_etag && r.checksum_confirmed == on, "put", key, e, r.checksum_confirmed)
		s3.put_result_destroy(&r, c.allocator)
	}
	put(&c, "large", source, true)
	put(&c, "empty", nil, true)
	put(&c, "plain", small, false)
	put(&c, "damaged", source, true) // the server changes one byte after the answer
	r, e := s3.put_object_file(&c, BUCKET, "file", path, checksum = true)
	check(e == .None && r.checksum_confirmed && r.size == u64(len(source)), "put file", e)
	s3.put_result_destroy(&r, allocator)

	read_all(&c, root, "large", source, .Verified)
	read_all(&c, root, "file", source, .Verified)
	read_all(&c, root, "empty", nil, .Verified)
	read_all(&c, root, "plain", small, .None_Sent)
	read_all(&c, root, "composite", small, .Not_Whole)
	read_all(&c, root, "broken", small, .Not_Checked, .Invalid_Response)
	read_all(&c, root, "damaged", source, .Not_Checked, .Invalid_Response, true)

	// The bytes change on their way, after the client has hashed them: the server compares.
	for from_file in ([2]bool{false, true}) {
		f: s3.Failure
		if from_file {
			r, e = s3.put_object_file(&c, BUCKET, "refused", path, fail = &f, checksum = true)
		} else {
			r, e = s3.put_object_bytes(&c, BUCKET, "refused", small, fail = &f, checksum = true)
		}
		check(e == .Http_Error && f.code == "BadDigest" && f.status == 400 && f.attempts == 1 && f.effect == .None && r == {}, "refused", e, f)
		s3.failure_destroy(&f)
	}
	s3.client_destroy(&c)
	check(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "memory")
}
