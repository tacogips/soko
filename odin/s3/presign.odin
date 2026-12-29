package s3

import "core:mem"
import "../sigv4"

// Presigned URLs. Nothing is sent. Path, query and signature are the work of ../sigv4; this file
// decides whether the client may sign, and spells the host as other programs send it.

Presign_Method :: enum u8 {
	Get,
	Head,
	Put,
	Delete,
}

MAX_PRESIGN_SECONDS :: sigv4.MAX_PRESIGN_EXPIRES // 604800, seven days

@(private = "file")
presign_operation :: proc "contextless" (m: Presign_Method) -> (op: Operation, method: string) {
	switch m {
	case .Get:    return .Get_Object, "GET"
	case .Head:   return .Head_Object, "HEAD"
	case .Put:    return .Put_Object, "PUT"
	case .Delete: return .Delete_Object, "DELETE"
	}
	return .Get_Object, ""
}

// presign_endpoint writes the endpoint with its host in lower case and without the default port of
// its scheme. The base path stays as it is. The text is owned by the caller and never empty.
@(private = "file")
presign_endpoint :: proc(p: Endpoint_Parts, allocator: mem.Allocator) -> (text: string, err: Error) {
	b: sigv4.Buf
	sigv4.buf_init(&b, allocator)
	defer sigv4.buf_destroy(&b)
	sigv4.buf_put_string(&b, "https://" if p.https else "http://")
	for ch in transmute([]u8)p.host {
		sigv4.buf_put_byte(&b, ch + ('a' - 'A') if ch >= 'A' && ch <= 'Z' else ch)
	}
	if p.port != 0 && p.port != (443 if p.https else 80) {
		sigv4.buf_put_byte(&b, ':')
		put_u64(&b, u64(p.port))
	}
	sigv4.buf_put_string(&b, p.base)
	if b.err != .None { return "", map_sigv4_error(b.err) }
	return clone_bytes(b.data[:], allocator)
}

// presign_object returns a URL with which any program can make one kind of request for one object,
// from now until `expires_seconds` (1 to MAX_PRESIGN_SECONDS) have passed. Nothing is sent. The
// client needs the capability of the operation and must sign. The URL is owned by the client's
// allocator: delete(url, c.allocator).
//
// The URL is a password: whoever has it can use it until it expires, so do not log it. It holds
// the session token, if there is one, and stops working when that token expires. Only the host is
// signed: the holder of a URL for Put can store any bytes, also over an existing object.
presign_object :: proc(
	c: ^Client,
	method: Presign_Method,
	bucket, key: string,
	expires_seconds: u64,
	fail: ^Failure = nil,
) -> (url: string, err: Error) {
	op, name := presign_operation(method)
	if e := authorize(c, op, fail); e != .None { return "", e }
	if c.auth != .Signed { return "", set_fail(c, fail, op, .Invalid_Credentials, 0, "", "", 0) }
	if expires_seconds < 1 || expires_seconds > MAX_PRESIGN_SECONDS {
		return "", set_fail(c, fail, op, .Invalid_Input, 0, "", "", 0)
	}
	if !valid_bucket(bucket) { return "", set_fail(c, fail, op, .Invalid_Bucket, 0, "", "", 0) }
	if !valid_key(key) { return "", set_fail(c, fail, op, .Invalid_Key, 0, "", "", 0) }
	now, clock_ok := now_unix(c)
	if !clock_ok { return "", set_fail(c, fail, op, .Clock, 0, "", "", 0) }

	endpoint, ee := presign_endpoint(c.parts, c.allocator)
	if ee != .None { return "", set_fail(c, fail, op, ee, 0, "", "", 0) }
	defer delete(endpoint, c.allocator)
	place := sigv4.Endpoint{
		url        = endpoint,
		region     = c.region,
		addressing = .Virtual_Host if c.addressing == .Virtual_Host else .Path_Style,
	}
	creds := sigv4.Credentials{c.access_key, c.secret, c.token}
	made, se := sigv4.presign_url(place, creds, name, bucket, key, expires_seconds, now, c.allocator)
	#partial switch se {
	case .None:
		return made, .None
	case .Invalid_Authority, .Invalid_Endpoint: // the bucket does not fit into the host name
		return "", set_fail(c, fail, op, .Invalid_Endpoint, 0, "", "", 0)
	}
	return "", set_fail(c, fail, op, map_sigv4_error(se), 0, "", "", 0)
}
