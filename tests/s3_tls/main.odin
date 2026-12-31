package main

import "core:os"
import "core:strings"
import "core:thread"
import "core:time"
import "../../odin/s3"

// Watch passes the signal to the thread that waits for the fixture.
Watch :: struct { signal: ^s3.Cancel } // lifetime: main joins the thread before its frame ends

// hear requests the signal when the fixture writes a byte, or closes the pipe.
hear :: proc(w: Watch) {
	b: [1]u8
	_, _ = os.read(os.stdin, b[:])
	s3.cancel_request(w.signal)
}

// The loopback fixture owns the listener and passes its authority and chosen CA.
main :: proc() {
	if len(os.args) != 4 { os.exit(2) }
	endpoint, ae := strings.concatenate({"https://", os.args[1]}, context.allocator)
	if ae != nil { os.exit(2) }
	defer delete(endpoint, context.allocator)

	cfg := s3.default_config()
	cfg.endpoint = endpoint
	cfg.region = "us-east-1"
	cfg.auth = .Anonymous
	cfg.addressing = .Path_Style
	cfg.retries = 0
	cfg.connect_timeout = 10 * time.Second
	cfg.request_timeout = 20 * time.Second
	if os.args[2] != "-" { cfg.ca_cert_path = os.args[2] }
	client: s3.Client
	if s3.client_init(&client, cfg) != .None { os.exit(2) }
	defer s3.client_destroy(&client)
	signal: s3.Cancel
	watch: ^thread.Thread
	if os.args[3] == "cancelled" {
		client.cancel = &signal
		// lifetime: main owns signal until the deferred join.
		watch = thread.create_and_start_with_poly_data(Watch{&signal}, hear)
		if watch == nil { os.exit(2) }
	}
	defer if watch != nil { thread.destroy(watch) }
	fail: s3.Failure
	defer s3.failure_destroy(&fail)
	meta, err := s3.head_object(&client, "example-bucket", "book", nil, &fail)
	defer s3.object_meta_destroy(&meta, context.allocator)
	switch os.args[3] {
	case "trusted":
		if err != .None || !meta.has_length || meta.length != 10 || !meta.has_etag || meta.etag != "v1" {
			os.exit(1)
		}
	case "refused":
		if err != .Tls_Validation { os.exit(1) }
	case "cancelled":
		if err != .Invalid_Input || !fail.cancelled || fail.attempts != 1 { os.exit(1) }
	case:
		os.exit(2)
	}
}
