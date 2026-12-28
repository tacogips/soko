package main

import "core:fmt"
import "core:os"
import "core:slice"
import fs "../../odin/objectfs"
import "../../odin/s3"

BUCKET :: "example-bucket"
KEY :: "documents/東京 &+%/source.pdf"

check :: proc(e: s3.Error, label: string) {
	if e != .None {
		fmt.eprintln(label, e)
		os.exit(1)
	}
}

main :: proc() {
	root := os.args[2]
	base, be := fs.trusted_dir_open(root)
	if be != .None {panic("fixture directory")}
	defer fs.trusted_dir_close(&base)
	store, se := fs.store_open(base, "store", BUCKET, durable = true)
	if se != .None {panic("open local store")}
	defer fs.store_close(store)
	scope := fs.store_default_scope(store)
	payload := make([]byte, 256 * 1024 + 19)
	defer delete(payload)
	for _, i in payload {payload[i] = u8(i * 29 + i / 251)}
	state: fs.Write_State
	put, pe := fs.object_put_bytes(scope, KEY, payload, "application/pdf", state = &state)
	if pe != .None || state != .Durable {panic("durable local put")}
	defer fs.put_result_destroy(&put, context.allocator)
	cfg := s3.Config{
		endpoint = fmt.tprintf("http://127.0.0.1:%s", os.args[1]),
		region = "ap-northeast-1",
		credentials = {access_key_id = "EXAMPLE", secret_access_key = "fixture-only", session_token = "opaque/+=="},
		addressing = .Path_Style, allow_plain_http = true, scratch_dir = root,
	}
	client: s3.Client
	check(s3.client_init(&client, cfg), "init")
	defer s3.client_destroy(&client)
	check(s3.head_bucket(&client, BUCKET), "bucket")
	src := fmt.tprintf("%s/store/%s/%s", root, BUCKET, KEY)
	for key in ([]string{KEY, "documents/second"}) {
		uploaded, ue := s3.put_object_file(&client, BUCKET, key, src, "application/pdf")
		check(ue, "upload")
		s3.put_result_destroy(&uploaded, context.allocator)
	}
	items, le := s3.list_all(&client, BUCKET)
	check(le, "list")
	defer s3.listing_destroy(&items, context.allocator)
	if items.pages != 2 || len(items.objects) != 2 || items.objects[1].key != KEY {panic("pagination")}
	for partial in ([]bool{false, true}) {
		dest_key := partial ? "range.pdf" : "full.pdf"
		dest := fmt.tprintf("%s/store/%s/%s", root, BUCKET, dest_key)
		opts := s3.Download_Options{durable = true}
		want := payload
		if partial {
			opts.range = s3.Range_Spec{kind = .Closed, first = 65535, last = 131072}
			want = payload[65535:131073]
		}
		result, de := s3.download_file(&client, BUCKET, KEY, dest, opts)
		check(de, "download")
		defer s3.download_result_destroy(&result, context.allocator)
		meta, bytes, ge := fs.object_get(scope, dest_key, nil)
		if ge != .None {panic("local read")}
		defer fs.object_meta_destroy(&meta, context.allocator)
		defer fs.object_bytes_destroy(bytes, context.allocator)
		if !result.durable || !slice.equal(bytes, want) || result.downloaded != u64(len(want)) {panic("byte mismatch")}
	}
	check(s3.delete_object(&client, BUCKET, KEY), "delete")
	_, missing := s3.head_object(&client, BUCKET, KEY)
	if missing != .Not_Found_Object {panic("missing object mapping")}
	fmt.println("Local store, signed file upload, two list pages, full and ranged download, deletion verified")
}
