package main

import "core:fmt"
import "core:os"
import "core:strconv"
import s3 "../../odin/s3"

Reader :: struct {
	data: []u8,
	at: int,
}

// Deliberately return short, non-aligned chunks, including EOF with data.
read_some :: proc(user: rawptr, dst: []u8) -> (n: int, eof: bool, err: s3.Error) {
	r := (^Reader)(user)
	n = min(len(dst), len(r.data)-r.at, 32771)
	copy(dst[:n], r.data[r.at:r.at+n])
	r.at += n
	return n, r.at == len(r.data), .None
}

main :: proc() {
	assert(len(os.args) == 5)
	port, valid := strconv.parse_uint(os.args[1], 10)
	assert(valid && port > 0 && port <= 65535)
	cfg := s3.default_config()
	cfg.endpoint = fmt.aprintf("http://127.0.0.1:%d", port)
	defer delete(cfg.endpoint)
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.auth = .Signed
	cfg.allow_plain_http = true
	cfg.credentials = s3.Credentials{"EXAMPLE", "fixture-only", "opaque/+=="}
	c: s3.Client
	assert(s3.client_init(&c, cfg) == .None)
	defer s3.client_destroy(&c)

	opts := s3.default_upload_options()
	opts.part_size = 5 << 20
	opts.multipart_threshold = opts.part_size
	opts.concurrency = 2
	opts.max_buffer_bytes = 2 * opts.part_size
	bucket, key := "example-bucket", "試験 +.bin"
	result: s3.Put_Result
	f: s3.Upload_Failure
	if os.args[2] == "reader" {
		opts.max_buffer_bytes = opts.part_size
		data, err := os.read_entire_file(os.args[3], context.allocator)
		assert(err == nil)
		defer delete(data)
		r := Reader{data=data}
		result, f = s3.upload_reader(&c, bucket, key, {&r, read_some}, opts)
		assert(r.at == len(data))
	} else {
		result, f = s3.upload_file(&c, bucket, key, os.args[3], opts)
	}
	defer s3.put_result_destroy(&result, c.allocator)
	mode := os.args[2]
	if mode == "reject" || mode == "lost-abort" || mode == "bad-tag" {
		assert(f.err != .None && !result.has_etag && result.size == 0)
		if mode == "bad-tag" {
			assert(f.stage == .Part && f.part_number == 3)
		} else {
			assert(f.stage == .Complete)
		}
		if mode == "lost-abort" {
			assert(f.abort == .Unknown && f.cleanup_failed)
		} else {
			assert(f.abort == .Succeeded && !f.cleanup_failed)
		}
	} else {
		if f.err != .None {
			fmt.eprintln("Signed upload failed", f)
			os.exit(1)
		}
		assert(result.has_etag && !result.weak && result.etag == "final")
		assert(result.size == (10 << 20) + 5)
		assert(string(result.sha256[:]) == os.args[4])
	}
}
