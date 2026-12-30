// Offline comparisons against the Rust and Python corpus, with dummy credentials.
package main

import sig "../../odin/sigv4"
import "../../odin/testdir"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

verify :: proc(row: string) -> bool {
	fields := strings.split(row, "\t")
	defer delete(fields)
	if len(fields) != 7 {return false}
	seconds, ok := strconv.parse_i64(fields[3])
	if !ok {return false}
	headers := [2]sig.Header{{"Host", "objects.example.test:9443"}, {"x-amz-meta-label", "  a   b  "}}
	req := sig.Request{method = fields[0], uri = fields[1], headers = headers[:]}
	creds := sig.Credentials{access_key_id = "EXAMPLE", secret_access_key = "fixture-only"}
	if fields[4] != "" {creds.session_token = fields[4]}
	binary := [5]byte{0, 255, 'a', 'b', 'c'}
	payload: []byte
	if req.method == "PUT" {payload = binary[:]}
	modes := [2]sig.Payload{sig.payload_body(payload), sig.payload_exact_digest(fields[5])}
	for mode in modes {
		head, err := sig.sign_request(req, creds, fields[2], mode, seconds)
		if err != .None {
			fmt.eprintln(sig.error_string(err))
			return false
		}
		defer sig.signed_head_destroy(&head)
		hits := 0
		for h in head.headers {
			if h.name == "authorization" {
				if h.value != fields[6] {return false}
				hits += 1
			}
		}
		if hits != 1 {return false}
	}
	return true
}

main :: proc() {
	path := fmt.tprintf("%s/signing-oracle/vectors.tsv", testdir.root())
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {panic("missing offline signing corpus")}
	defer delete(data)
	rows := strings.split_lines(string(data))
	defer delete(rows)
	count := 0
	for row in rows {
		if len(row) == 0 {continue}
		if !verify(row) {
			fmt.eprintln("signature mismatch at row", count)
			os.exit(1)
		}
		count += 1
	}
	if count != 768 {panic("incomplete corpus")}
	fmt.println(count, "S3 authorization headers match Rust and Python in both payload modes")
}
