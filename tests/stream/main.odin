// Client half of tests/signing/stream.py: streamed downloads with real sockets.
//
//   stream <port> <sha256 of the object>
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import s3 "../../odin/s3"
import "../../odin/sigv4"

BUCKET :: "example-bucket"
SIZE :: u64(20 << 20) + 3
OVER :: u64(3 << 20) // max_bytes for an object that is longer
PEAK :: 1 << 20
IDLE :: time.Second

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("stream check failed:", what)
		os.exit(1)
	}
}

Heard :: struct {
	opens, chunks: int,
	first:         u64,
	length:        Maybe(u64),
	quoted:        string, // the ETag for If-Match; owned
	count:         u64,
	hash:          sigv4.Sha256,
	stop:          bool, // after the first chunk
	nap:           time.Duration, // in every chunk
}

open :: proc(user: rawptr, head: ^s3.Stream_Head) -> s3.Stream_Action {
	h := (^Heard)(user) // lifetime: main owns it until the call returns
	h.opens += 1
	h.first, h.length = head.first, head.length
	delete(h.quoted)
	h.quoted = strings.concatenate({"\"", head.meta.etag, "\""})
	return .Continue
}

chunk :: proc(user: rawptr, data: []u8) -> s3.Stream_Action {
	h := (^Heard)(user) // lifetime: main owns it until the call returns
	h.chunks += 1
	h.count += u64(len(data))
	sigv4.sha256_update(&h.hash, data)
	if h.nap > 0 { time.sleep(h.nap) }
	return .Stop if h.stop else .Continue
}

heard :: proc() -> (h: Heard) {
	sigv4.sha256_init(&h.hash)
	return
}

get :: proc(c: ^s3.Client, key: string, h: ^Heard, opts: s3.Stream_Options, f: ^s3.Failure) -> (u64, s3.Error) {
	r, e := s3.get_object_stream(c, BUCKET, key, {h, open, chunk}, opts, f)
	defer s3.stream_result_destroy(&r, c.allocator)
	return r.delivered, e
}

right :: proc(h: ^Heard, digest: string) -> bool {
	sum := sigv4.sha256_final(&h.hash)
	hex := sigv4.digest_hex(sum)
	return string(hex[:]) == digest
}

main :: proc() {
	check(len(os.args) == 3, "usage: stream <port> <sha256>")
	port, ok := strconv.parse_uint(os.args[1], 10)
	check(ok && port > 0 && port <= 65535, "port")
	digest := os.args[2]
	endpoint := fmt.aprintf("http://127.0.0.1:%d", port)
	defer delete(endpoint)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)

	cfg := s3.default_config()
	cfg.endpoint = endpoint
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	c, hasty: s3.Client
	check(s3.client_init(&c, cfg, {}, tracked) == .None, "client_init")
	cfg.idle_timeout = IDLE
	check(s3.client_init(&hasty, cfg, {}, tracked) == .None, "client_init with an idle timeout")
	f: s3.Failure

	{
		h := heard()
		defer delete(h.quoted)
		n, e := get(&c, "whole", &h, {}, &f)
		check(e == .None && n == SIZE && h.count == SIZE && h.opens == 1 && h.length == SIZE && h.chunks > 1, "whole")
		check(right(&h, digest), "digest of whole")
		// The object is 20 times as large as what the client may hold.
		check(track.peak_memory_allocated < PEAK, fmt.tprint("peak", track.peak_memory_allocated))
	}
	{
		h := heard()
		defer delete(h.quoted)
		n, e := get(&c, "chunked", &h, {}, &f)
		check(e == .None && n == SIZE && h.opens == 1 && h.length == nil && right(&h, digest), "chunked")
	}
	{
		h := heard()
		defer delete(h.quoted)
		_, e := get(&c, "over", &h, {max_bytes = OVER}, &f)
		check(e == .Limit && h.opens == 1 && f.delivered == h.count && h.count <= OVER && f.attempts == 1, "over")
	}
	{ // a cut, and the way to go on that the README shows
		h := heard()
		defer delete(h.quoted)
		_, e := get(&c, "cut", &h, {}, &f)
		check(e == .Unavailable && f.delivered == h.count && h.count > 0 && h.count < SIZE && f.attempts == 1 && !f.cancelled, "cut")
		tag := strings.clone(h.quoted)
		defer delete(tag)
		from := h.first + f.delivered
		n, again := get(&c, "cut", &h, {range = s3.Range_Spec{kind = .Open, first = from}, if_match = tag}, &f)
		check(again == .None && h.first == from && n == SIZE - from && h.count == SIZE && h.opens == 2, "going on")
		check(right(&h, digest), "digest of both parts")
	}
	{ // the same, but the object is another one by then
		h := heard()
		defer delete(h.quoted)
		_, e := get(&c, "replaced", &h, {}, &f)
		check(e == .Unavailable && f.delivered > 0, "cut before the object is replaced")
		tag := strings.clone(h.quoted)
		defer delete(tag)
		before := h.count
		_, again := get(&c, "replaced", &h, {range = s3.Range_Spec{kind = .Open, first = before}, if_match = tag}, &f)
		check(again == .Precondition_Failed && f.status == 412 && f.delivered == 0 && h.count == before && h.opens == 1, "replaced")
	}
	{
		h := heard()
		defer delete(h.quoted)
		n, e := get(&c, "early", &h, {}, &f)
		check(e == .None && n == SIZE && h.opens == 1 && right(&h, digest), "closed after the head")
	}
	{
		h := heard()
		defer delete(h.quoted)
		h.stop = true
		_, e := get(&c, "stop", &h, {}, &f)
		check(e == .Invalid_Input && f.cancelled && h.chunks == 1 && f.delivered == h.count && f.attempts == 1, "stop")
	}
	{
		h := heard()
		defer delete(h.quoted)
		h.nap = 2 * IDLE
		_, e := get(&hasty, "slow", &h, {}, &f)
		check(e == .Unavailable && !f.cancelled && h.chunks == 1 && f.delivered == h.count && f.attempts == 1, "slow hook")
	}
	s3.failure_destroy(&f)
	s3.client_destroy(&c)
	s3.client_destroy(&hasty)
	check(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "memory of the client")
	fmt.println("stream ok, peak", track.peak_memory_allocated, "bytes")
}
