// Client half of tests/signing/buckets.py: buckets over real loopback HTTP, and presigned URLs that
// the script uses without this client. The printed URLs hold only the credentials of the fixture.
//
//   buckets <port>
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import s3 "../../odin/s3"
import "../../odin/s3xml"

BUCKET :: "example-bucket"
KEY :: "a b/猫?x=1&y#z"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("bucket check failed:", what)
		os.exit(1)
	}
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

open_client :: proc(c: ^s3.Client, endpoint: string, admin: bool) {
	cfg := s3.default_config()
	cfg.endpoint = endpoint
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	cfg.retries = 2
	if admin { cfg.capabilities = s3.ALL_CAPABILITIES + {.Admin} }
	check(s3.client_init(c, cfg, {clock = clock}) == .None, "client_init")
}

expect :: proc(name: string, f: ^s3.Failure, got, err: s3.Error, status, attempts: int, code: string, effect: s3.Write_Effect) {
	if got != err || f.err != err || f.status != status || f.attempts != attempts || f.code != code || f.effect != effect {
		fmt.eprintfln("%s: got %v %v, want %v %d %d %q %v", name, got, f^, err, status, attempts, code, effect)
		os.exit(1)
	}
	s3.failure_destroy(f)
}

print_url :: proc(c: ^s3.Client, name: string, method: s3.Presign_Method, seconds: u64) {
	f: s3.Failure
	url, e := s3.presign_object(c, method, BUCKET, KEY, seconds, &f)
	check(e == .None, name)
	defer delete(url, c.allocator)
	fmt.println(name, url)
}

main :: proc() {
	check(len(os.args) == 2, "usage: buckets <port>")
	port, ok := strconv.parse_uint(os.args[1], 10)
	check(ok && port > 0 && port <= 65535, "port")
	endpoint := fmt.tprintf("http://127.0.0.1:%d", port)
	c, plain, far: s3.Client
	open_client(&c, endpoint, true)
	defer s3.client_destroy(&c)
	open_client(&plain, endpoint, false)
	defer s3.client_destroy(&plain)
	open_client(&far, "https://S3.Example.COM:443/Base", false)
	defer s3.client_destroy(&far)
	f: s3.Failure

	check(s3.create_bucket(&c, "new-bucket", &f) == .None, "create a bucket")
	e := s3.create_bucket(&c, "lost-bucket", &f)
	expect("lost-bucket", &f, e, .Http_Error, 409, 2, "BucketAlreadyOwnedByYou", .Unknown)
	e = s3.create_bucket(&c, "foreign-bucket", &f)
	expect("foreign-bucket", &f, e, .Http_Error, 409, 1, "BucketAlreadyExists", .None)
	e = s3.create_bucket(&plain, "never-sent", &f)
	expect("never-sent", &f, e, .Policy_Denied, 0, 0, "", .None)

	e = s3.delete_bucket(&c, "filled-bucket", &f)
	expect("filled-bucket", &f, e, .Http_Error, 409, 1, "BucketNotEmpty", .None)
	check(s3.delete_bucket(&c, "empty-bucket", &f) == .None, "remove an empty bucket")
	e = s3.delete_bucket(&c, "missing-bucket", &f)
	expect("missing-bucket", &f, e, .Not_Found_Bucket, 404, 1, "NoSuchBucket", .None)
	e = s3.delete_bucket(&c, "drop-lost", &f)
	expect("drop-lost", &f, e, .Not_Found_Bucket, 404, 2, "NoSuchBucket", .Unknown)

	list, le := s3.list_buckets(&plain, &f)
	check(le == .None && len(list.buckets) == 4, "list the buckets")
	for want, i in ([]string{BUCKET, "filled-bucket", "lost-bucket", "new-bucket"}) {
		check(list.buckets[i].name == want && list.buckets[i].creation_date == "2026-01-01T00:00:00.000Z", want)
	}
	s3xml.destroy_list_buckets(&list, plain.allocator)
	list, le = s3.list_buckets(&plain, &f) // the script answers this one with a token
	check(list.buckets == nil, "an incomplete list was returned")
	expect("list with a token", &f, le, .Page_Budget, 200, 1, "", .None)

	print_url(&plain, "PUT", .Put, 3600)
	print_url(&plain, "GET", .Get, 3600)
	print_url(&plain, "HEAD", .Head, 3600)
	print_url(&plain, "DELETE", .Delete, 3600)
	print_url(&far, "FAR", .Get, s3.MAX_PRESIGN_SECONDS)
}
