// Client half of tests/signing/cache.py: one program makes one call and ends.
//
//   cache <port> <directory> <token> <scope> get|range|hang|clear
//
// Prints the error, whether it was a hit, whether it was stored, the trouble, the number of bytes and
// their SHA-256. `hang` stops while the new entry is written beside the old one, to be killed there.
// `clear` empties the directory and prints the number of files.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:time"
import s3 "../../odin/s3"
import "../../odin/sigv4"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("cache check failed:", what)
		os.exit(1)
	}
}

hang :: proc(_: rawptr, _: ^s3.Stage) {
	fmt.println("staged")
	time.sleep(60 * time.Second) // the other program kills this one
	check(false, "nobody killed the program")
}

main :: proc() {
	check(len(os.args) == 6, "usage: cache <port> <directory> <token> <scope> get|range|hang|clear")
	port, port_ok := strconv.parse_uint(os.args[1], 10)
	check(port_ok && port > 0 && port <= 65535, "port")
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	allocator := mem.tracking_allocator(&track)

	k: s3.Cache
	check(s3.cache_open(&k, os.args[2], {scope = os.args[4]}, allocator) == .None, "cache_open")
	if os.args[5] == "clear" {
		n, e := s3.cache_clear(&k)
		check(e == .None, "cache_clear")
		fmt.println(n)
		s3.cache_close(&k)
		return
	}

	cfg := s3.default_config()
	cfg.endpoint = fmt.tprintf("http://127.0.0.1:%d", port)
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", os.args[3]}
	cfg.retries = 1
	c: s3.Client
	check(s3.client_init(&c, cfg, {}, allocator) == .None, "client_init")
	fault := s3.Stage_Fault{on_stage = hang}
	if os.args[5] == "hang" { c.stage_fault = &fault } // lifetime: main owns it until the end

	o: s3.Cached_Options
	if os.args[5] == "range" { o.range = s3.Range_Spec{kind = .Suffix, count = 1000} }
	f: s3.Failure
	r, e := s3.get_object_cached(&c, &k, "example-bucket", "object", o, &f)
	check(f.err == e && (e == .None || r.data == nil), "failure")
	hex := sigv4.digest_hex(sigv4.sha256(r.data))
	fmt.println(e, r.hit, r.stored, r.trouble, len(r.data), string(hex[:]))
	s3.cached_result_destroy(&r, allocator)
	s3.failure_destroy(&f)
	s3.cache_close(&k)
	s3.client_destroy(&c)
	check(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "memory")
}
