// Package sigv4 implements AWS Signature Version 4 client signing for S3.
//
// It is a port of the signing half of soko-s3-core/src/sigv4.rs: header signing
// (including STS session tokens), presigned URLs, canonical paths and queries,
// SHA-256 payload hashing and an injected clock value. There is no server-side
// verifier, no credential discovery and no network access.
//
// Ownership: every input is borrowed for the duration of one call. Results are
// owned by the caller's allocator and released with the matching *_destroy
// procedure. On failure no partial output exists and the inputs are untouched.
// Errors carry no input data, so they are safe to log.
package sigv4

import "core:mem"

ALGORITHM :: "AWS4-HMAC-SHA256"
UNSIGNED_PAYLOAD :: "UNSIGNED-PAYLOAD"
STREAMING_PAYLOAD :: "STREAMING-AWS4-HMAC-SHA256-PAYLOAD"
SERVICE :: "s3"
MAX_PRESIGN_EXPIRES :: u64(604_800)

// Largest scratch or result buffer. Larger inputs fail with .Overflow.
MAX_BUFFER :: 1 << 30

Error :: enum {
	None,
	Allocation,
	Overflow,
	Invalid_Time,
	Invalid_Method,
	Invalid_Header_Name,
	Invalid_Header_Value,
	Invalid_Uri,
	Invalid_Authority,
	Invalid_Escape,
	Invalid_Access_Key,
	Invalid_Region,
	Invalid_Token,
	Invalid_Payload_Digest,
	Missing_Host,
	Invalid_Endpoint,
	Invalid_Bucket,
	Invalid_Key,
	Invalid_Expiry,
}

// error_string returns a fixed, input-free description.
error_string :: proc(e: Error) -> string {
	switch e {
	case .None:                   return "ok"
	case .Allocation:             return "allocation failed"
	case .Overflow:               return "length overflow"
	case .Invalid_Time:           return "unrepresentable timestamp"
	case .Invalid_Method:         return "invalid method"
	case .Invalid_Header_Name:    return "invalid header name"
	case .Invalid_Header_Value:   return "invalid header value"
	case .Invalid_Uri:            return "invalid request target"
	case .Invalid_Authority:      return "invalid authority"
	case .Invalid_Escape:         return "invalid percent escape"
	case .Invalid_Access_Key:     return "invalid access key id"
	case .Invalid_Region:         return "invalid region"
	case .Invalid_Token:          return "invalid session token"
	case .Invalid_Payload_Digest: return "invalid payload digest"
	case .Missing_Host:           return "no host available"
	case .Invalid_Endpoint:       return "invalid endpoint"
	case .Invalid_Bucket:         return "invalid bucket name"
	case .Invalid_Key:            return "invalid object key"
	case .Invalid_Expiry:         return "invalid expiry"
	}
	return "unknown error"
}

// Header is one ordered request header field. Callers pass slices, never maps,
// so duplicates and order are preserved.
Header :: struct {
	name:  string,
	value: string,
}

// Credentials are borrowed. The secret is opaque key material. A present
// session token (STS) is signed; an empty token is rejected.
Credentials :: struct {
	access_key_id:     string,
	secret_access_key: string,
	session_token:     Maybe(string),
}

Payload_Kind :: enum {
	Body,         // hash exactly `body`
	Exact_Digest, // caller supplied 64 hex digits, case retained
	Unsigned,     // UNSIGNED-PAYLOAD
	Streaming,    // STREAMING-AWS4-HMAC-SHA256-PAYLOAD, initial head only
}

Payload :: struct {
	kind:        Payload_Kind,
	body:        []byte,
	digest:      string,
	content_len: u64,
}

payload_body :: proc(body: []byte) -> Payload {
	return Payload{kind = .Body, body = body}
}

payload_exact_digest :: proc(hex_digest: string) -> Payload {
	return Payload{kind = .Exact_Digest, digest = hex_digest}
}

payload_unsigned :: proc() -> Payload {
	return Payload{kind = .Unsigned}
}

payload_streaming :: proc(decoded_content_len: u64) -> Payload {
	return Payload{kind = .Streaming, content_len = decoded_content_len}
}

// Request is the unsigned head. `uri` is the final request target: either an
// absolute `scheme://authority/path?query` or origin-form `/path?query`.
// Build a fresh Request for each attempt; the signer never mutates it.
Request :: struct {
	method:  string,
	uri:     string,
	headers: []Header,
}

// Signed_Head is the owned, signed header list in wire order.
Signed_Head :: struct {
	headers:   []Header,
	allocator: mem.Allocator,
}

Addressing :: enum {
	Path_Style,
	Virtual_Host,
}

Endpoint :: struct {
	url:        string,
	region:     string,
	addressing: Addressing,
}

// Trace holds owned copies of intermediate values. It exists so tests can
// compare canonical bytes with independently computed fixtures. It never holds
// the secret or derived keys.
Trace :: struct {
	canonical_request: string,
	string_to_sign:    string,
	signature:         string,
	allocator:         mem.Allocator,
}
