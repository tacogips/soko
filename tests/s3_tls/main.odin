package main

import "core:os"
import "core:strings"
import "core:time"
import "../../odin/s3"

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
	meta, err := s3.head_object(&client, "example-bucket", "book")
	defer s3.object_meta_destroy(&meta, context.allocator)
	switch os.args[3] {
	case "trusted":
		if err != .None || !meta.has_length || meta.length != 10 || !meta.has_etag || meta.etag != "v1" {
			os.exit(1)
		}
	case "refused":
		if err != .Tls_Validation { os.exit(1) }
	case:
		os.exit(2)
	}
}
