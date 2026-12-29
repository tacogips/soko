// Package s3 is the signed S3 client for Bukko (Odin port of the Bukko slice of
// soko-client/src/client.rs and soko-s3-core/src/protocol.rs).
//
// It validates configuration and inputs, selects path or virtual-host
// addressing, assembles exact wire targets, interprets status and metadata,
// bounds pagination and orchestrates attempts. Signing is owned by ../sigv4,
// the HTTP/1.1 exchange by ../http and XML decoding by ../s3xml. This package
// never contains a second signer, XML parser or HTTP stack.
//
// Ownership: inputs are borrowed for one synchronous call. Results are owned by
// the caller's allocator and released with the matching *_destroy procedure.
// No partial result is exposed on error. Error values carry no credentials,
// header values, paths, tokens, bodies or server text.
package s3

import "core:mem"
import "core:time"

// Bounds from design.md invariant 2 and the pagination section.
MIN_BUCKET_LEN :: 3
MAX_BUCKET_LEN :: 63
MAX_KEY_LEN :: 1024
DEFAULT_MAX_KEYS :: 1000
DEFAULT_RETRIES :: 3
MAX_RETRY_SHIFT :: 6
BACKOFF_BASE_MS :: 50
ERROR_BODY_CAP :: u64(1 << 20)
DEFAULT_OCTET_STREAM :: "application/octet-stream"

Error :: enum {
	None,
	// Local configuration, input and resource failures. Never retried.
	Invalid_Endpoint,
	Invalid_Region,
	Invalid_Credentials,
	Invalid_Bucket,
	Invalid_Key,
	Invalid_Input,
	Invalid_Header,
	Unsupported,
	Policy_Denied, // capability denied locally, nothing sent
	Plain_Http_Not_Allowed,
	Limit, // local size/budget limit
	Allocation,
	File_Io,
	Clock,
	// Remote outcomes.
	Not_Modified, // 304, no publication
	Not_Found_Object, // 404 on an object
	Not_Found_Bucket, // 404 on the bucket
	Access_Denied, // 401 / 403
	Precondition_Failed, // 412
	Invalid_Range, // 416 or locally known unsatisfiable
	Unavailable, // 408 / 429 / 5xx / transport / timeout
	Tls_Validation, // kept separate from other unavailable causes
	Http_Error, // other HTTP errors
	Invalid_Response, // malformed present metadata or wrong shape
	Redirect_Refused, // 3xx, never followed
	// Pagination.
	Page_Cycle,
	Page_Missing_Token,
	Page_Budget,
	// Cleanup bookkeeping. Reported without losing the original cause.
	Cleanup_Failed,
}

// error_string returns a fixed, input-free description.
error_string :: proc(e: Error) -> string {
	switch e {
	case .None:                   return "ok"
	case .Invalid_Endpoint:       return "invalid endpoint"
	case .Invalid_Region:         return "invalid region"
	case .Invalid_Credentials:    return "invalid credentials"
	case .Invalid_Bucket:         return "invalid bucket name"
	case .Invalid_Key:            return "invalid object key"
	case .Invalid_Input:          return "invalid input"
	case .Invalid_Header:         return "invalid header value"
	case .Unsupported:            return "unsupported request"
	case .Policy_Denied:          return "capability denied"
	case .Plain_Http_Not_Allowed: return "plain http not allowed"
	case .Limit:                  return "limit exceeded"
	case .Allocation:             return "allocation failed"
	case .File_Io:                return "file i/o failed"
	case .Clock:                  return "clock unavailable"
	case .Not_Modified:           return "not modified"
	case .Not_Found_Object:       return "no such key"
	case .Not_Found_Bucket:       return "no such bucket"
	case .Access_Denied:          return "access denied"
	case .Precondition_Failed:    return "precondition failed"
	case .Invalid_Range:          return "invalid range"
	case .Unavailable:            return "storage unavailable"
	case .Tls_Validation:         return "tls validation failed"
	case .Http_Error:             return "http error"
	case .Invalid_Response:       return "invalid response"
	case .Redirect_Refused:       return "redirect refused"
	case .Page_Cycle:             return "pagination cycle"
	case .Page_Missing_Token:     return "missing continuation token"
	case .Page_Budget:            return "pagination budget exhausted"
	case .Cleanup_Failed:         return "cleanup failed"
	}
	return "unknown error"
}

Addressing :: enum {
	Path_Style,
	Virtual_Host,
}

Operation :: enum {
	Head_Bucket,
	Head_Object,
	Get_Object,
	Put_Object,
	Delete_Object,
	List_Objects,
	Copy_Object,
	Delete_Objects,
	Create_Bucket,
	Delete_Bucket,
	List_Buckets,
}

Capability :: enum {
	Read,
	Write,
	Delete,
	List,
	Admin, // make and remove buckets; never given by default
}

Capabilities :: bit_set[Capability]

// capability_for returns the main capability of an operation. A copy needs another one:
// the client checks required_capabilities.
capability_for :: proc "contextless" (op: Operation) -> Capability {
	switch op {
	case .Head_Bucket, .Head_Object, .Get_Object: return .Read
	case .Put_Object, .Copy_Object:               return .Write
	case .Delete_Object, .Delete_Objects:         return .Delete
	case .List_Objects, .List_Buckets:            return .List
	case .Create_Bucket, .Delete_Bucket:          return .Admin
	}
	return .Read
}

// required_capabilities returns every capability checked before opening files
// or sending (invariant 5). A copy reads its source and writes its destination.
required_capabilities :: proc "contextless" (op: Operation) -> Capabilities {
	if op == .Copy_Object { return {.Read, .Write} }
	return {capability_for(op)}
}

// Credentials are borrowed from the caller and copied on client init.
Credentials :: struct {
	access_key_id:     string,
	secret_access_key: string,
	session_token:     Maybe(string),
}

// Auth_Mode makes anonymous access an explicit choice: a missing credential
// never downgrades a signed client to anonymous.
Auth_Mode :: enum {
	Signed,
	Anonymous,
}

Config :: struct {
	endpoint:           string,
	region:             string,
	addressing:         Addressing,
	auth:               Auth_Mode,
	credentials:        Credentials,
	// nil selects ALL_CAPABILITIES, which does not hold Admin. An explicit
	// empty set denies everything; it is never promoted.
	capabilities:       Maybe(Capabilities),
	allow_plain_http:   bool, // explicit test opt-in, loopback only
	retries:            int, // retries after the first attempt; <0 selects default (use default_config)
	max_upload_bytes:   u64, // zero selects the HTTP default (16 MiB)
	scratch_dir:        string, // upload snapshot directory, "" selects /tmp
	max_response_bytes: u64, // zero selects the HTTP default
	max_pages:          int, // zero selects 1000, negative is invalid
	max_entries:        int, // zero selects 1_000_000, negative is invalid
	max_decoded_bytes:  u64, // cumulative decoded list bytes, zero selects 64 MiB
	max_token_bytes:    u64, // retained cursor bytes, zero selects 1 MiB
	// Zero selects 10 s for connect, 60 s for request, and the effective request
	// timeout for idle. Negative durations are invalid.
	connect_timeout:    time.Duration,
	request_timeout:    time.Duration,
	idle_timeout:       time.Duration,
	// Optional extra trust anchors, in addition to the system roots.
	// Set only one field. A present but empty bundle is invalid.
	ca_cert_pem:        Maybe(string),
	ca_cert_path:       Maybe(string),
}

// ALL_CAPABILITIES is every capability for objects. It does not hold Admin, although the Rust
// builder gives it: a caller that makes or removes buckets asks for ALL_CAPABILITIES + {.Admin}.
ALL_CAPABILITIES :: Capabilities{.Read, .Write, .Delete, .List}

DEFAULT_MAX_PAGES :: 1000
DEFAULT_MAX_ENTRIES :: 1_000_000
DEFAULT_MAX_DECODED :: u64(64 << 20)
DEFAULT_MAX_TOKENS :: u64(1 << 20)

// Object metadata. All strings are owned by `allocator`.
Object_Meta :: struct {
	status:        int,
	has_length:    bool,
	length:        u64,
	content_type:  string, // first Content-Type, "" when absent
	has_type:      bool,
	etag:          string, // opaque tag without quotes
	etag_weak:     bool,
	has_etag:      bool,
	has_modified:  bool,
	modified_unix: i64,
}

object_meta_destroy :: proc(m: ^Object_Meta, allocator: mem.Allocator) {
	if len(m.content_type) > 0 { delete(m.content_type, allocator) }
	if len(m.etag) > 0 { delete(m.etag, allocator) }
	m^ = {}
}

// Failure details retained with an error. Never contains server text beyond
// a validated S3 error code.
Failure :: struct {
	err:        Error,
	operation:  Operation,
	status:     int, // final HTTP status, 0 when none
	code:       string, // validated S3 code, owned, "" when absent
	request_id: string, // first x-amz-request-id, owned, "" when absent
	attempts:   int,
	retries:    int,
	// Set when removing an owned stage failed. The original cause stays in err.
	cleanup_failed: bool,
	allocator:  mem.Allocator,
	cancelled: bool,
	digest_mismatch: bool,
	part_number: u64, // one-based, zero when no part failed
	published: bool, // the destination changed before a durability error
	// Operations that write: what this call may have done, for delete_objects to any of its keys. Unknown means that a request
	// may have been carried out although its answer was lost or temporary; Committed that the
	// server accepted one although the call failed. Always None for operations that only read.
	effect: Write_Effect,
	source_changed: bool, // put_object_file: the file changed while it was copied, nothing was sent
	restarts: int, // downloads: rounds before the last one, which the other fields describe
	resumable: bool, // download_file_parallel with `resume`: this call left parts that the same call can use
	delivered: u64, // get_object_stream: bytes that the caller got before the error
}

failure_destroy :: proc(f: ^Failure) {
	if len(f.code) > 0 { delete(f.code, f.allocator) }
	if len(f.request_id) > 0 { delete(f.request_id, f.allocator) }
	f^ = {}
}
