// Package s3xml is the offline S3 client XML codec: it decodes one complete
// response body (plus the caller-supplied HTTP status) into typed results and
// encodes the two client request bodies (DeleteObjects, CompleteMultipartUpload).
// It performs no IO. Port of soko-s3-core/src/xml.rs and xml_tree.rs, client
// directions only.
//
// Ownership: every decode proc takes the body as borrowed input and a caller
// allocator, and returns one owned result whose strings all point into a single
// `backing` allocation (plus owned record slices). Destroy it exactly once with
// the matching `destroy_*` proc and the same allocator. Nothing aliases the
// input or parser scratch. On any non-success outcome the result is zero and
// nothing is owned except `Outcome.error` (see `destroy_outcome`).
package s3xml

// Limits shared with Rust (xml_tree.rs / xml.rs).
MAX_DEPTH :: 64
MAX_NODES :: 65_536
MAX_DELETE_KEYS :: 1_000
MAX_PARTS :: 10_000

// Additional Odin hardening limits (not present in Rust).
MAX_BYTES :: 16 * 1024 * 1024 // per input document or serialized output, inclusive
MAX_ATTRIBUTES :: 64 // per element, including namespace declarations
MAX_NS_BINDINGS :: 128 // namespace declarations in scope at once

// Failure classifies a local codec failure (never an S3 service answer).
Failure :: enum u8 {
	None,
	Malformed, // lexical/structural XML error, DTD, bad reference, bad UTF-8
	Wrong_Shape, // well-formed but not the expected protocol shape
	Overflow, // numeric field syntactically valid but out of range
	Limit, // depth, node, attribute, namespace or byte limit
	Invalid_Argument, // encoder input rejected before any bytes were produced
	Allocation, // allocator refused a request
}

Outcome_Kind :: enum u8 {
	Success,
	Service_Error,
	Local_Failure,
}

// S3_Error is a service error answer. Strings point into `backing` (or are
// static literals when backing is empty). `resource` and `request_id` are
// absent (nil) versus present-empty ("").
S3_Error :: struct {
	status:     u16,
	code:       string,
	message:    string,
	resource:   Maybe(string),
	request_id: Maybe(string),
	backing:    []u8,
}

// Outcome of every decode. Only `.Success` carries a typed result. A
// `.Service_Error` carries `error`; destroy it with `destroy_outcome`.
Outcome :: struct {
	kind:    Outcome_Kind,
	failure: Failure,
	error:   S3_Error,
}

destroy_outcome :: proc(o: ^Outcome, allocator := context.allocator) {
	delete(o.error.backing, allocator)
	o^ = {}
}

Bucket_Item :: struct {
	name:          string,
	creation_date: string,
}

List_Buckets_Result :: struct {
	buckets: []Bucket_Item,
	backing: []u8,
	more:    bool, // the server says that this list is only a part, or gives a token
}

Object_Item :: struct {
	key:           string,
	last_modified: string,
	etag:          string,
	size:          u64,
}

// One ListObjectsV2 page, exactly as sent by the server (no filtering,
// sorting or token interpretation).
List_Objects_V2_Result :: struct {
	name:                    string,
	prefix:                  string,
	start_after:             Maybe(string),
	continuation_token:      Maybe(string),
	max_keys:                u32,
	is_truncated:            bool,
	next_continuation_token: Maybe(string),
	contents:                []Object_Item,
	common_prefixes:         []string,
	backing:                 []u8,
}

Delete_Error :: struct {
	key:     string,
	code:    string,
	message: string,
}

Delete_Objects_Result :: struct {
	deleted: []string,
	errors:  []Delete_Error,
	backing: []u8,
}

Copy_Object_Result :: struct {
	last_modified: string,
	etag:          string,
	backing:       []u8,
}

Create_Multipart_Result :: struct {
	bucket:    string,
	key:       string,
	upload_id: string,
	backing:   []u8,
}

Complete_Multipart_Result :: struct {
	location: string,
	bucket:   string,
	key:      string,
	etag:     string,
	backing:  []u8,
}

Completed_Part :: struct {
	part_number: u16,
	etag:        string,
}

destroy_list_buckets :: proc(r: ^List_Buckets_Result, allocator := context.allocator) {
	delete(r.buckets, allocator)
	delete(r.backing, allocator)
	r^ = {}
}

destroy_list_objects_v2 :: proc(r: ^List_Objects_V2_Result, allocator := context.allocator) {
	delete(r.contents, allocator)
	delete(r.common_prefixes, allocator)
	delete(r.backing, allocator)
	r^ = {}
}

destroy_delete_objects :: proc(r: ^Delete_Objects_Result, allocator := context.allocator) {
	delete(r.deleted, allocator)
	delete(r.errors, allocator)
	delete(r.backing, allocator)
	r^ = {}
}

destroy_copy_object :: proc(r: ^Copy_Object_Result, allocator := context.allocator) {
	delete(r.backing, allocator)
	r^ = {}
}

destroy_create_multipart :: proc(r: ^Create_Multipart_Result, allocator := context.allocator) {
	delete(r.backing, allocator)
	r^ = {}
}

destroy_complete_multipart :: proc(r: ^Complete_Multipart_Result, allocator := context.allocator) {
	delete(r.backing, allocator)
	r^ = {}
}

@(private)
local_failure :: proc(f: Failure) -> Outcome {
	return Outcome{kind = .Local_Failure, failure = f}
}
