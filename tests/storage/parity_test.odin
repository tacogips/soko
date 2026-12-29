package main

import "core:os"
import "core:fmt"
import "core:mem"
import "core:strings"
import "../../vendor/odin-http-client/odin/http"
import "../../odin/s3"
import s3xml "../../odin/s3xml"
import "../../odin/sigv4"
import "core:slice"
import "core:testing"
import fs "../../odin/objectfs"

// Exercise the filesystem adapter with distinct raw keys that could alias if
// percent escapes were decoded on input. The directory belongs to this test.
@(test)
test_local_encoded_key_lifecycle :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "soko-storage-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(root)
	defer os.remove_all(root)
	base, be := fs.trusted_dir_open(root)
	if !testing.expect_value(t, be, fs.Error.None) {
		return
	}
	defer fs.trusted_dir_close(&base)
	store, se := fs.store_open(base, "store", BUCKET)
	if !testing.expect_value(t, se, fs.Error.None) {
		return
	}
	defer fs.store_close(store)
	scope := fs.store_default_scope(store)
	keys := []string{"p/a%2Fb", "p/a/b", "p/東 +&%?#"}
	values := []string{"P", "SS", "UUU"}
	for i := len(keys) - 1; i >= 0; i -= 1 {
		result, e := fs.object_put_bytes(scope, keys[i], transmute([]u8)values[i], "text/plain")
		testing.expect_value(t, e, fs.Error.None)
		fs.put_result_destroy(&result, context.allocator)
	}
	for stage in 0 ..< 3 {
		page, e := fs.object_list(scope, fs.List_Request{prefix = "p/", max_keys = u32(3)})
		testing.expect_value(t, e, fs.Error.None)
		start := STAGE_STARTS[stage]
		testing.expect_value(t, len(page.entries), 3 - start)
		testing.expect(t, !page.truncated && page.next_token == "")
		for entry, i in page.entries {
			if i + start < len(keys) {
				testing.expect_value(t, entry.key, keys[i + start])
				testing.expect_value(t, entry.meta.size, u64(len(values[i + start])))
			}
		}
		fs.list_page_destroy(&page, context.allocator)
		for key, i in keys {
			meta, bytes, ge := fs.object_get(scope, key, nil)
			if i < start {
				testing.expect_value(t, ge, fs.Error.Not_Found)
			} else {
				testing.expect_value(t, ge, fs.Error.None)
				testing.expect(t, slice.equal(bytes, transmute([]u8)values[i]))
			}
			fs.object_meta_destroy(&meta, context.allocator)
			fs.object_bytes_destroy(bytes, context.allocator)
		}
		if stage == 0 {
			testing.expect_value(t, fs.object_delete(scope, keys[0]), fs.Error.None)
		}
		if stage == 1 {
			testing.expect_value(t, fs.object_delete(scope, keys[1]), fs.Error.None)
			testing.expect_value(t, fs.object_delete(scope, keys[2]), fs.Error.None)
		}
	}
}

// The transport owns three independent raw-key slots and accepts only literal
// request targets. It exercises the public client without opening a socket.

Key_Store :: struct {
	t:      ^testing.T,
	values: [3][]u8,
	calls:  int,
}
KEYS :: [3]string{"p/a%2Fb", "p/a/b", "p/東 +&%?#"}
VALUES :: [3]string{"P", "SS", "UUU"}
PATHS :: [3]string{"p/a%252Fb", "p/a/b", "p/%E6%9D%B1%20%2B%26%25%3F%23"}
XML_KEYS :: [3]string{"p/a%2Fb", "p/a/b", "p/東 +&amp;%?#"}
clock_fixture :: proc(user: rawptr) -> (i64, bool) {
	return 1767225600, true
}
transport_fixture :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Key_Store)(user)
	s.calls += 1
	status := 200
	body := ""
	slot := -1
	for path, i in PATHS {
		if req.uri == fmt.tprintf("http://127.0.0.1:9/example-bucket/%s", path) {
			slot = i
		}
	}
	list_target := "http://127.0.0.1:9/example-bucket?list-type=2&prefix=p%2F&max-keys=3"
	if req.method == .GET && req.uri == list_target {
		body = "<ListBucketResult><Name>example-bucket</Name><MaxKeys>3</MaxKeys><IsTruncated>false</IsTruncated>"
		for key, i in XML_KEYS {
			if s.values[i] != nil {
				body = strings.concatenate({body, fmt.tprintf("<Contents><Key>%s</Key><LastModified>2026-01-01T00:00:00Z</LastModified><ETag>test</ETag><Size>%d</Size></Contents>", key, len(s.values[i]))}, context.temp_allocator)
			}
		}
		body = strings.concatenate({body, "</ListBucketResult>"}, context.temp_allocator)
	} else if slot >= 0 {
		#partial switch req.method {
		case .PUT:
			data, ok := req.source.([]u8)
			values := VALUES
			if !testing.expect(s.t, ok && s.values[slot] == nil && slice.equal(data, transmute([]u8)values[slot])) {
				return {}, http.Failure{err = .Timeout}
			}
			s.values[slot] = make([]u8, len(data))
			copy(s.values[slot], data)
		case .GET:
			if s.values[slot] == nil {
				status = 404
				body = "<Error><Code>NoSuchKey</Code></Error>"
			} else {
				body = string(s.values[slot])
			}
		case .DELETE:
			delete(s.values[slot])
			s.values[slot] = nil
			status = 204
		case:
			testing.expect(s.t, false, "unexpected method")
			return {}, http.Failure{err = .Timeout}
		}
	} else {
		testing.expect(s.t, false, "unexpected target")
		return {}, http.Failure{err = .Timeout}
	}
	head := http.Head{status = status}
	head.raw = make([]u8, 1, allocator)
	head.fields = make([]http.Field, 1 + (req.method == .GET && slot >= 0 && status == 200 ? 1 : 0), allocator)
	head.fields[0] = {"ETag", "\"test\""}
	if len(head.fields) == 2 {
		head.fields[1] = {"Content-Length", fmt.tprintf("%d", len(body))}
	}
	dec := http.Decision{action = .Memory, limit = http.DEFAULT_ERROR_CAP}
	if req.decide != nil {
		dec = req.decide(req.user, &head)
	}
	if dec.action == .Reject {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Head_Rejected, phase = .Head, status = status}
	}
	if u64(len(body)) > dec.limit {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Limit, phase = .Body}
	}
	resp := http.Response{head = head, count = u64(len(body)), allocator = allocator}
	if len(body) > 0 {
		resp.body = make([]u8, len(body), allocator)
		copy(resp.body, transmute([]u8)body)
	}
	return resp, {}
}

@(test)
test_s3_encoded_key_lifecycle :: proc(t: ^testing.T) {
	store := Key_Store{t = t}
	defer for data in store.values {
		if data != nil {
			delete(data)
		}
	}
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	client: s3.Client
	e := s3.client_init(&client, cfg, s3.Hooks{user = &store, clock = clock_fixture, transport = transport_fixture})
	if !testing.expect_value(t, e, s3.Error.None) {
		return
	}
	defer s3.client_destroy(&client)
	keys := KEYS
	values := [3]string{"P", "SS", "UUU"}
	for i := 2; i >= 0; i -= 1 {
		result, pe := s3.put_object_bytes(&client, BUCKET, keys[i], transmute([]u8)values[i])
		testing.expect_value(t, pe, s3.Error.None)
		s3.put_result_destroy(&result, context.allocator)
	}
	for stage in 0 ..< 3 {
		listing, le := s3.list_all(&client, BUCKET, s3.List_Options{prefix = "p/", max_keys = 3})
		testing.expect_value(t, le, s3.Error.None)
		start := STAGE_STARTS[stage]
		testing.expect_value(t, len(listing.objects), 3 - start)
		testing.expect_value(t, listing.pages, 1)
		for row, i in listing.objects {
			if i + start < 3 {
				testing.expect_value(t, row.key, keys[i + start])
				testing.expect_value(t, row.size, u64(len(values[i + start])))
			}
		}
		s3.listing_destroy(&listing, context.allocator)
		if stage < 2 {
			for key, i in KEYS {
				result, ge := s3.get_object_bytes(&client, BUCKET, key)
				if i < start {
					testing.expect_value(t, ge, s3.Error.Not_Found_Object)
				} else {
					testing.expect_value(t, ge, s3.Error.None)
					testing.expect(t, slice.equal(result.data, transmute([]u8)values[i]))
				}
				s3.get_result_destroy(&result, context.allocator)
			}
		}
		if stage == 0 {
			testing.expect_value(t, s3.delete_object(&client, BUCKET, KEYS[0]), s3.Error.None)
		}
		if stage == 1 {
			for i in 1 ..< 3 {
				testing.expect_value(t, s3.delete_object(&client, BUCKET, keys[i]), s3.Error.None)
			}
		}
	}
	testing.expect_value(t, store.calls, 15)
}

PARITY_KEYS :: [8]string{"attachments/x.png", "documents/h/pages/000000.png", "documents/h/pages/000001.png", "documents/h/pages/000002.png", "documents/h/pages/000003.png", "documents/h/pages/000004.png", "documents/h/pages/000005.png", "documents/h/pages/000006.png"}
PARITY_SIZES :: [8]int{8, 1, 2, 3, 4, 5, 6, 7}
PARITY_PAGE_SIZE :: 3
PARITY_PREFIX :: "documents/h/"
@(rodata)
STAGE_STARTS := [3]int{0, 1, 3}

// Index of the first PARITY_KEYS entry selected by prefix. The keys are sorted,
// so the selected keys must form one contiguous tail; this asserts that shape
// instead of assuming it from the prefix string.
parity_first_match :: proc(t: ^testing.T, prefix: string) -> int {
	keys := PARITY_KEYS
	first, matched := -1, 0
	for key, i in keys {
		if strings.has_prefix(key, prefix) {
			if first < 0 {
				first = i
			}
			testing.expect_value(t, i, first + matched)
			matched += 1
		} else {
			testing.expect_value(t, matched, 0)
		}
	}
	return first
}

// Number of pages needed for `matched` keys at PARITY_PAGE_SIZE per page.
parity_page_count :: proc(matched: int) -> int {
	return (matched + PARITY_PAGE_SIZE - 1) / PARITY_PAGE_SIZE
}
Parity_Transport :: struct {
	t:      ^testing.T,
	prefix: string,
	calls:  int,
}
parity_transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Parity_Transport)(user)
	keys, sizes := PARITY_KEYS, PARITY_SIZES
	page := s.calls
	s.calls += 1
	if !testing.expect(s.t, s.prefix == "" || s.prefix == PARITY_PREFIX) {
		return {}, http.Failure{err = .Head_Rejected}
	}
	first_match := parity_first_match(s.t, s.prefix)
	pages := parity_page_count(len(keys) - first_match)
	if !testing.expect(s.t, page < pages) {
		return {}, http.Failure{err = .Timeout}
	}
	prefix_query := s.prefix == "" ? "" : "&prefix=documents%2Fh%2F"
	token_query := ""
	if page == 1 {
		token_query = "&continuation-token=cursor%2B1"
	} else if page > 1 {
		token_query = "&continuation-token=cursor%2F2"
	}
	target := fmt.tprintf("http://127.0.0.1:9/example-bucket?list-type=2%s%s&max-keys=%d", prefix_query, token_query, PARITY_PAGE_SIZE)
	if !testing.expect_value(s.t, req.method, http.Method.GET) {
		return {}, http.Failure{err = .Timeout}
	}
	if !testing.expect_value(s.t, req.uri, target) {
		return {}, http.Failure{err = .Timeout}
	}
	start := first_match + page * PARITY_PAGE_SIZE
	end := min(start + PARITY_PAGE_SIZE, len(keys))
	truncated := end < len(keys)
	body := fmt.tprintf("<ListBucketResult><Name>example-bucket</Name><MaxKeys>%d</MaxKeys><IsTruncated>%s</IsTruncated>", PARITY_PAGE_SIZE, truncated ? "true" : "false")
	for i in start ..< end {
		body = strings.concatenate({body, fmt.tprintf("<Contents><Key>%s</Key><LastModified>2026-01-01T00:00:00Z</LastModified><ETag>test</ETag><Size>%d</Size></Contents>", keys[i], sizes[i])}, context.temp_allocator)
	}
	if truncated {
		next_token := "<NextContinuationToken>cursor/2</NextContinuationToken>"
		if page == 0 {
			next_token = "<NextContinuationToken>cursor+1</NextContinuationToken>"
		}
		body = strings.concatenate({body, next_token}, context.temp_allocator)
	}
	body = strings.concatenate({body, "</ListBucketResult>"}, context.temp_allocator)
	head := http.Head{status = 200}
	head.raw = make([]u8, 1, allocator)
	head.fields = make([]http.Field, 0, allocator)
	dec := req.decide(req.user, &head)
	if dec.action != .Memory {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Head_Rejected, phase = .Head, status = 200}
	}
	if u64(len(body)) > dec.limit {
		http.head_destroy(&head, allocator)
		return {}, http.Failure{err = .Limit, phase = .Body}
	}
	resp := http.Response{head = head, count = u64(len(body)), allocator = allocator}
	resp.body = make([]u8, len(body), allocator)
	copy(resp.body, transmute([]u8)body)
	return resp, {}
}


@(test)
test_ordered_list_parity :: proc(t: ^testing.T) {
	keys, sizes := PARITY_KEYS, PARITY_SIZES
	root, err := os.make_directory_temp("", "soko-parity-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer delete(root)
	defer os.remove_all(root)
	base, be := fs.trusted_dir_open(root)
	if !testing.expect_value(t, be, fs.Error.None) {
		return
	}
	defer fs.trusted_dir_close(&base)
	store, se := fs.store_open(base, "store", BUCKET)
	if !testing.expect_value(t, se, fs.Error.None) {
		return
	}
	defer fs.store_close(store)
	scope := fs.store_default_scope(store)
	for i := len(keys) - 1; i >= 0; i -= 1 {
		data := make([]u8, sizes[i], context.temp_allocator)
		put, pe := fs.object_put_bytes(scope, keys[i], data, "text/plain")
		testing.expect_value(t, pe, fs.Error.None)
		fs.put_result_destroy(&put, context.allocator)
	}
	transport := Parity_Transport{t = t}
	cfg := s3.default_config()
	cfg.endpoint = "http://127.0.0.1:9"
	cfg.region = "ap-northeast-1"
	cfg.addressing = .Path_Style
	cfg.allow_plain_http = true
	cfg.credentials = {"EXAMPLE", "fixture-only", "opaque/+=="}
	client: s3.Client
	if !testing.expect_value(t, s3.client_init(&client, cfg, s3.Hooks{user = &transport, clock = clock_fixture, transport = parity_transport}), s3.Error.None) {
		return
	}
	defer s3.client_destroy(&client)
	for prefix in ([]string{"", PARITY_PREFIX}) {
		transport.prefix = prefix
		transport.calls = 0
		start := parity_first_match(t, prefix)
		testing.expect_value(t, start, prefix == "" ? 0 : 1)
		pages := parity_page_count(len(keys) - start)
		testing.expect_value(t, pages, 3)
		local_token, remote_token := "", ""
		for page in 0 ..< pages {
			last_page := page == pages - 1
			offset := start + page * PARITY_PAGE_SIZE
			count := min(PARITY_PAGE_SIZE, len(keys) - offset)
			local, le := fs.object_list(scope, fs.List_Request{prefix = prefix, max_keys = u32(PARITY_PAGE_SIZE), continuation_token = local_token})
			testing.expect_value(t, le, fs.Error.None)
			query := s3.Page_Query{max_keys = u32(PARITY_PAGE_SIZE)}
			if prefix != "" {
				query.prefix = prefix
			}
			if remote_token != "" {
				query.continuation_token = remote_token
			}
			remote, re := s3.list_page(&client, BUCKET, query)
			testing.expect_value(t, re, s3.Error.None)
			testing.expect_value(t, len(local.entries), count)
			testing.expect_value(t, len(remote.contents), count)
			testing.expect_value(t, local.truncated, !last_page)
			testing.expect_value(t, remote.is_truncated, !last_page)
			token, has_token := remote.next_continuation_token.?
			testing.expect_value(t, has_token && token != "", !last_page)
			testing.expect_value(t, local.next_token != "", !last_page)
			for i in 0 ..< min(count, min(len(local.entries), len(remote.contents))) {
				testing.expect_value(t, local.entries[i].key, keys[offset + i])
				testing.expect_value(t, local.entries[i].meta.size, u64(sizes[offset + i]))
				testing.expect_value(t, remote.contents[i].key, keys[offset + i])
				testing.expect_value(t, remote.contents[i].size, u64(sizes[offset + i]))
			}
			local_token = strings.clone(local.next_token, context.temp_allocator)
			remote_token = strings.clone(token, context.temp_allocator)
			fs.list_page_destroy(&local, context.allocator)
			s3xml.destroy_list_objects_v2(&remote, context.allocator)
		}
		testing.expect_value(t, transport.calls, pages)
		transport.calls = 0
		all, ae := s3.list_all(&client, BUCKET, s3.List_Options{prefix = prefix, max_keys = PARITY_PAGE_SIZE})
		testing.expect_value(t, ae, s3.Error.None)
		testing.expect_value(t, all.pages, pages)
		testing.expect_value(t, len(all.objects), len(keys) - start)
		for row, i in all.objects {
			if i + start < len(keys) {
				testing.expect_value(t, row.key, keys[i + start])
				testing.expect_value(t, row.size, u64(sizes[i + start]))
			}
		}
		s3.listing_destroy(&all, context.allocator)
		testing.expect_value(t, transport.calls, pages)
		ids, ie := fs.object_list_ids(scope, prefix)
		testing.expect_value(t, ie, fs.Error.None)
		testing.expect_value(t, len(ids), len(keys) - start)
		for id, i in ids {
			if i + start < len(keys) {
				testing.expect_value(t, id.key, keys[i + start])
			}
		}
		fs.object_ids_destroy(ids, context.allocator)
	}
}

// objectfs hashes on its own, because it must not depend on the S3 side. Both give one digest for the
// same bytes, however each side cuts them.
@(test)
test_both_sides_hash_alike :: proc(t: ^testing.T) {
	data, e := make([]u8, 1 << 20 + 1)
	if !testing.expect(t, e == nil) { return }
	defer delete(data)
	for &b, i in data { b = u8(i ~ i >> 8 ~ i >> 16) }
	same :: proc(t: ^testing.T, text: []u8, fs_piece, s3_piece: int) {
		d: fs.Digests
		h: sigv4.Sha256
		fs.digests_init(&d)
		sigv4.sha256_init(&h)
		for at := 0; at < len(text); at += fs_piece {
			if !testing.expect(t, fs.digests_update(&d, text[at:min(at + fs_piece, len(text))])) { return }
		}
		for at := 0; at < len(text); at += s3_piece { sigv4.sha256_update(&h, text[at:min(at + s3_piece, len(text))]) }
		sums := fs.digests_final(&d)
		testing.expectf(t, sums.sha == sigv4.sha256_final(&h), "%d bytes in pieces of %d and %d", len(text), fs_piece, s3_piece)
	}
	for n in 0 ..= 260 {
		same(t, data[:n], 7, 64)
		same(t, data[:n], 65, 1)
	}
	same(t, data, 64 * 1024, 1000)
	same(t, data, 4095, len(data))
}
