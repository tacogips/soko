package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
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

Heard :: struct {
	calls: int,
	last: u64,
	total: Maybe(u64),
	thread: int,
	wrong: bool, // a fall, a value above the total, or a call from another thread
}

hear :: proc(user: rawptr, done: u64, total: Maybe(u64)) {
	h := (^Heard)(user) // lifetime: main owns it until the upload returns
	h.wrong ||= done <= h.last || done > (total.? or_else done) || sync.current_thread_id() != h.thread
	h.calls += 1
	h.last, h.total = done, total
}

SIZE :: u64((10 << 20) + 5)

// check_only checks what a create-only upload reports; the server checks what it sent.
check_only :: proc(mode: string, r: s3.Put_Result, f: s3.Upload_Failure, h: Heard) {
	want := s3.Upload_Failure{stage = .Complete, attempts = 1, abort = .Succeeded, abort_status = 204}
	switch mode {
	case "only":
		assert(f == {} && r.has_etag && r.etag == "final" && r.size == SIZE)
	case "exists", "bytes-exists":
		want.err, want.refusal, want.status = .Precondition_Failed, .Exists, 412
	case "own": // the first request made the object that refuses the second
		want.err, want.refusal, want.status = .Precondition_Failed, .Exists, 412
		want.attempts, want.retries, want.effect = 2, 1, .Commit_Unknown
		want.abort, want.abort_err, want.abort_status, want.cleanup_failed = .Failed, .Not_Found_Object, 404, true
	case "quiet":
		want.err, want.effect = .Unavailable, .Commit_Unknown
		want.abort, want.abort_err, want.abort_status, want.cleanup_failed = .Failed, .Not_Found_Object, 404, true
	case "old-server":
		want.err, want.refusal, want.status = .Unsupported, .Unsupported, 501
	case:
		assert(false, "unknown mode")
	}
	if mode != "only" && (f != want || r != {}) {
		fmt.eprintln(mode, "got", f, "want", want)
		os.exit(1)
	}
	assert(!h.wrong && h.calls >= 1 && h.calls <= 3 && h.last == SIZE && h.total == SIZE)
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
	mode := os.args[2]
	heard := Heard{thread = sync.current_thread_id()}
	opts.progress, opts.progress_user = hear, &heard
	switch mode { case "only", "exists", "bytes-exists", "own", "quiet", "old-server": opts.create_only = true }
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
	} else if strings.has_prefix(mode, "bytes") {
		opts.max_buffer_bytes = 0 // not read
		data, err := os.read_entire_file(os.args[3], context.allocator)
		assert(err == nil)
		defer delete(data)
		result, f = s3.upload_bytes(&c, bucket, key, data, opts)
	} else {
		result, f = s3.upload_file(&c, bucket, key, os.args[3], opts)
	}
	defer s3.put_result_destroy(&result, c.allocator)
	if opts.create_only {
		check_only(mode, result, f, heard)
		return
	}
	assert(!heard.wrong && f.refusal == .None)
	if mode == "reject" || mode == "bytes-reject" || mode == "lost-abort" || mode == "bad-tag" {
		assert(f.err != .None && !result.has_etag && result.size == 0)
		if mode == "bad-tag" {
			assert(f.stage == .Part && f.part_number == 3)
		} else {
			assert(f.stage == .Complete && heard.last == SIZE) // every part was stored before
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
		assert(result.size == SIZE && heard.last == SIZE && heard.calls <= 3)
		assert(string(result.sha256[:]) == os.args[4])
	}
}
