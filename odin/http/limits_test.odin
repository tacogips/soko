package http

import "base:runtime"
import tls "../../.raven/tls"
import "core:io"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// ------------------------------------------------------------ test helpers --

// Header lines "X: aaa\r\n" totalling exactly `total` bytes. `total` is zero or
// at least 5 and each line stays far below the 8 KiB line limit.
filler_lines :: proc(total: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	rem := total
	for rem > 0 {
		line := min(rem, 8000)
		if rem - line > 0 && rem - line < 5 { line = rem - 5 }
		strings.write_string(&b, "X: ")
		for _ in 0 ..< line - 5 { strings.write_byte(&b, 'a') }
		strings.write_string(&b, "\r\n")
		rem -= line
	}
	return strings.to_string(b)
}

// Outbound counterpart: fields whose rendered lines total exactly `total`.
filler_fields :: proc(total: int) -> []Field {
	out := make([dynamic]Field, context.temp_allocator)
	rem := total
	for rem > 0 {
		line := min(rem, 8000)
		if rem - line > 0 && rem - line < 5 { line = rem - 5 }
		append(&out, Field{"X", strings.repeat("a", line - 5, context.temp_allocator)})
		rem -= line
	}
	return out[:]
}

OK_EMPTY :: "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"

// Runs one scripted response through the fake stream. The caller destroys resp.
wire_run :: proc(msg: string, req: Request) -> (Response, Failure) {
	pieces := [][]u8{transmute([]u8)msg}
	f := Fake{pieces = pieces, then = .Eof}
	resp, fail := run_fake(&f, req)
	delete(f.out)
	return resp, fail
}

expect_wire :: proc(t: ^testing.T, msg: string, want: Error, req: Request, loc := #caller_location) {
	resp, fail := wire_run(msg, req)
	testing.expect_value(t, fail.err, want, loc)
	response_destroy(&resp)
}

// -------------------------------------------------------------------- uri --

@(test)
test_uri_ambiguous_numeric_hosts :: proc(t: ^testing.T) {
	for bad in ([]string{
			"https://0x7f000001/", "https://0x7f.0.0.1/", "https://foo.123/", "https://127.1/",
			"https://2130706433/", "https://0X7F.1/", "https://1.2.3.4.5/", "https://h:00443/", "https://h:01/",
		}) {
		_, e := parse_uri(bad, true)
		testing.expect(t, e == .Invalid_Input, fmt_case(bad))
	}
	for good in ([]string{"https://x.0xyz/", "https://1password.com/", "https://h:443/", "https://h:1/", "https://a-1.b2/"}) {
		_, e := parse_uri(good, true)
		testing.expect_value(t, e, Error.None)
	}
}

fmt_case :: proc(s: string) -> string {
	return strings.concatenate({"accepted: ", s}, context.temp_allocator)
}

// ---------------------------------------------------- TLS error classification --

@(test)
test_tls_error_classification :: proc(t: ^testing.T) {
	for e in ([]tls.Protocol_Error{
			.Unknown_Ca, .Bad_Certificate, .Certificate_Expired, .Certificate_Revoked, .Certificate_Unknown,
			.Unsupported_Certificate, .Unrecognized_Name,
		}) {
		testing.expect_value(t, classify_tls(e), Error.Tls_Validation)
	}
	for e in ([]tls.Protocol_Error{
			.Decode_Error, .Unexpected_Message, .Protocol_Version, .Handshake_Failure, .Close_Notify,
			.Record_Overflow, .Bad_Record_Mac, .Illegal_Parameter, .Internal_Error,
		}) {
		testing.expect_value(t, classify_tls(e), Error.Tls_Protocol)
	}
	testing.expect_value(t, classify_tls(tls.General_Error.Invalid_SNI_Hostname), Error.Tls_Protocol)
	testing.expect_value(t, classify_tls(net.TCP_Recv_Error.Timeout), Error.Timeout)
	testing.expect_value(t, classify_tls(net.TCP_Recv_Error.Would_Block), Error.Timeout)
	testing.expect_value(t, classify_tls(net.TCP_Recv_Error.Connection_Closed), Error.Socket_Io)
	testing.expect_value(t, classify_tls(net.TCP_Send_Error.Timeout), Error.Timeout)
	testing.expect_value(t, classify_tls(net.TCP_Send_Error.Would_Block), Error.Timeout)
	testing.expect_value(t, classify_tls(net.TCP_Send_Error.Connection_Closed), Error.Socket_Io)
	testing.expect_value(t, classify_tls(io.Error.Unexpected_EOF), Error.Socket_Io)
	testing.expect_value(t, classify_tls(runtime.Allocator_Error.Out_Of_Memory), Error.Allocation)
}

// ------------------------------------------------------- outbound boundaries --

@(test)
test_outbound_head_limits :: proc(t: ^testing.T) {
	tg, _ := parse_uri("http://127.0.0.1:1/", true)
	host := Field{"Host", "127.0.0.1:1"}

	// Total head: exactly 64 KiB passes, one more byte fails.
	base, e0 := build_request_head(.GET, &tg, []Field{host}, 0, context.allocator)
	testing.expect_value(t, e0, Error.None)
	n0 := len(base)
	delete(base)
	for extra in ([]int{MAX_HEAD_BYTES - n0, MAX_HEAD_BYTES - n0 + 1}) {
		fields := make([dynamic]Field, context.temp_allocator)
		append(&fields, host)
		append(&fields, ..filler_fields(extra))
		head, e := build_request_head(.GET, &tg, fields[:], 0, context.allocator)
		if extra == MAX_HEAD_BYTES - n0 {
			testing.expect_value(t, e, Error.None)
			testing.expect_value(t, len(head), MAX_HEAD_BYTES)
		} else {
			testing.expect_value(t, e, Error.Limit)
		}
		delete(head)
	}

	// Request line: 4 + target + 11 <= 8192.
	for extra in 0 ..= 1 {
		origin := strings.repeat("a", 8177 - 1 + extra, context.temp_allocator)
		tgt, perr := parse_uri(strings.concatenate({"http://127.0.0.1:1/", origin}, context.temp_allocator), true)
		testing.expect_value(t, perr, Error.None)
		head, e := build_request_head(.GET, &tgt, []Field{host}, 0, context.allocator)
		testing.expect_value(t, e, extra == 0 ? Error.None : Error.Limit)
		delete(head)
	}

	// Header line: name + ": " + value + CRLF <= 8192.
	for extra in 0 ..= 1 {
		v := strings.repeat("a", 8187 + extra, context.temp_allocator)
		head, e := build_request_head(.GET, &tg, []Field{host, {"X", v}}, 0, context.allocator)
		testing.expect_value(t, e, extra == 0 ? Error.None : Error.Limit)
		delete(head)
	}

	// Field count: 127 supplied plus the generated Connection field is 128.
	for count in ([]int{127, 128}) {
		fields := make([dynamic]Field, context.temp_allocator)
		append(&fields, host)
		for _ in 1 ..< count { append(&fields, Field{"X-N", "1"}) }
		head, e := build_request_head(.GET, &tg, fields[:], 0, context.allocator)
		testing.expect_value(t, e, count == 127 ? Error.None : Error.Limit)
		delete(head)
	}
}

@(test)
test_upload_cap_and_offsets :: proc(t: ^testing.T) {
	for n in 3 ..= 4 {
		req := plain_req(.PUT)
		body := []u8{1, 2, 3, 4}
		req.source = body[:n]
		req.limits.max_upload = 3
		resp, fail := wire_run(OK_EMPTY, req)
		testing.expect_value(t, fail.err, n == 3 ? Error.None : Error.Limit)
		if n == 4 { testing.expect_value(t, fail.phase, Phase.Validate) }
		response_destroy(&resp)
	}
	// Offset arithmetic never wraps.
	testing.expect_value(t, validate_region(File_Region{fd = 0, offset = u64(max(i64)), length = 1}, true), Error.Invalid_Input)
	testing.expect_value(t, validate_region(File_Region{fd = 0, offset = 1, length = u64(max(i64))}, false), Error.Invalid_Input)
	testing.expect_value(t, validate_region(File_Region{fd = -1}, false), Error.Invalid_Input)
	testing.expect_value(t, validate_region(File_Region{fd = 0, offset = max(u64), length = 1}, false), Error.Invalid_Input)
}

// -------------------------------------------------------- inbound boundaries --

@(test)
test_inbound_head_boundaries :: proc(t: ^testing.T) {
	pre := "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n"
	build :: proc(total: int) -> string {
		lead := "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n"
		return strings.concatenate({lead, filler_lines(total - len(lead) - 2), "\r\n"}, context.temp_allocator)
	}
	expect_wire(t, build(MAX_HEAD_BYTES), .None, plain_req())
	expect_wire(t, build(MAX_HEAD_BYTES + 1), .Limit, plain_req())

	// Aggregate across 4 accepted interim heads and the final head.
	interim := "HTTP/1.1 100 C\r\n\r\n"
	four := strings.repeat(interim, 4, context.temp_allocator)
	expect_wire(t, strings.concatenate({four, build(MAX_HEAD_BYTES - len(four))}, context.temp_allocator), .None, plain_req())
	expect_wire(t, strings.concatenate({four, build(MAX_HEAD_BYTES - len(four) + 1)}, context.temp_allocator), .Limit, plain_req())
	// A fifth interim head is rejected, a fourth is not.
	expect_wire(t, strings.concatenate({four, OK_EMPTY}, context.temp_allocator), .None, plain_req())
	expect_wire(t, strings.concatenate({four, interim, OK_EMPTY}, context.temp_allocator), .Limit, plain_req())

	// Line length 8192 (with CRLF) accepted, 8193 rejected.
	for extra in 0 ..= 1 {
		v := strings.repeat("a", 8187 + extra, context.temp_allocator)
		msg := strings.concatenate({pre, "X: ", v, "\r\n\r\n"}, context.temp_allocator)
		expect_wire(t, msg, extra == 0 ? Error.None : Error.Limit, plain_req())
	}

	// Field count: 128 accepted, 129 rejected.
	for n in ([]int{128, 129}) {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, pre)
		for _ in 1 ..< n { strings.write_string(&b, "X: 1\r\n") }
		strings.write_string(&b, "\r\n")
		expect_wire(t, strings.to_string(b), n == 128 ? Error.None : Error.Limit, plain_req())
	}
}

@(test)
test_chunk_boundaries :: proc(t: ^testing.T) {
	head := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
	// Chunk-size line of 128 bytes with CRLF accepted, 129 rejected.
	for zeros in ([]int{125, 126}) {
		z := strings.repeat("0", zeros, context.temp_allocator)
		msg := strings.concatenate({head, z, "1\r\nx\r\n0\r\n\r\n"}, context.temp_allocator)
		expect_wire(t, msg, zeros == 125 ? Error.None : Error.Limit, plain_req())
	}
	// Aggregate chunk metadata: size lines, post-data CRLFs and the zero line.
	two := strings.concatenate({head, "1\r\na\r\n1\r\nb\r\n0\r\n\r\n"}, context.temp_allocator)
	for lim in ([]u64{13, 12, 0}) {
		req := plain_req()
		req.limits.max_meta = lim
		expect_wire(t, two, lim == 13 ? Error.None : Error.Limit, req)
	}
	// Trailer bytes: 16 KiB including the final blank line.
	for total in ([]int{MAX_TRAILER_BYTES, MAX_TRAILER_BYTES + 1}) {
		msg := strings.concatenate({head, "0\r\n", filler_lines(total - 2), "\r\n"}, context.temp_allocator)
		expect_wire(t, msg, total == MAX_TRAILER_BYTES ? Error.None : Error.Limit, plain_req())
	}
	// Trailer fields: 64 accepted, 65 rejected.
	for n in ([]int{64, 65}) {
		lines := strings.repeat("T: 1\r\n", n, context.temp_allocator)
		msg := strings.concatenate({head, "0\r\n", lines, "\r\n"}, context.temp_allocator)
		expect_wire(t, msg, n == 64 ? Error.None : Error.Limit, plain_req())
	}
}

// ------------------------------------------------------------- file faults --

scratch_file :: proc(name: cstring, fill: u8, size: int) -> posix.FD {
	fd := open_scratch(name)
	if fd < 0 { return fd }
	buf := make([]u8, size)
	defer delete(buf)
	for i in 0 ..< size { buf[i] = fill }
	posix.pwrite(fd, raw_data(buf), uint(size), 0)
	return fd
}

shrink_hook :: proc(f: ^Fake) {
	posix.ftruncate(posix.FD(f.fd), 0)
}

@(test)
test_file_source_faults :: proc(t: ^testing.T) {
	// Empty source region: a zero-length PUT, nothing read from the file.
	name: cstring = ".raven/http/empty.bin"
	fd := scratch_file(name, 0, 0)
	testing.expect(t, fd >= 0)
	if fd < 0 { return }
	defer posix.unlink(name)
	defer posix.close(fd)
	req := plain_req(.PUT)
	req.source = File_Region{fd = i32(fd), offset = 0, length = 0}
	m := "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
	f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
	resp, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.None)
	testing.expect(t, strings.contains(string(f.out[:]), "Content-Length: 0\r\n"))
	response_destroy(&resp)
	delete(f.out)

	// The source shrinks after validation, during the upload.
	name2: cstring = ".raven/http/shrink.bin"
	fd2 := scratch_file(name2, 0x5A, 200000)
	testing.expect(t, fd2 >= 0)
	if fd2 < 0 { return }
	defer posix.unlink(name2)
	defer posix.close(fd2)
	req2 := plain_req(.PUT)
	req2.source = File_Region{fd = i32(fd2), offset = 0, length = 200000}
	f2 := Fake{then = .Eof, hook = shrink_hook, fd = i32(fd2)}
	_, fail2 := run_fake(&f2, req2)
	testing.expect_value(t, fail2.err, Error.File_Io)
	testing.expect_value(t, fail2.phase, Phase.Send)
	delete(f2.out)
}

@(test)
test_non_regular_descriptors_rejected :: proc(t: ^testing.T) {
	fds: [2]posix.FD
	testing.expect(t, posix.pipe(&fds) == .OK)
	defer posix.close(fds[0])
	defer posix.close(fds[1])

	// As a source: rejected before dialing.
	req := plain_req(.PUT)
	req.source = File_Region{fd = i32(fds[0]), offset = 0, length = 0}
	f := Fake{then = .Eof}
	_, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.Invalid_Input)
	testing.expect_value(t, fail.phase, Phase.Validate)
	testing.expect_value(t, f.dials, 0)

	// As a sink: rejected at the head gate, before any write.
	sink := File_Region{fd = i32(fds[1]), offset = 0, length = 3}
	dreq := plain_req()
	dreq.user = &sink
	dreq.decide = proc(user: rawptr, h: ^Head) -> Decision {
		return Decision{action = .File, limit = 3, expected = u64(3), region = (^File_Region)(user)^}
	}
	m := "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc"
	f2 := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
	_, fail2 := run_fake(&f2, dreq)
	testing.expect_value(t, fail2.err, Error.Invalid_Input)
	testing.expect_value(t, fail2.committed, u64(0))
	delete(f2.out)
}

@(test)
test_file_sink_faults :: proc(t: ^testing.T) {
	name: cstring = ".raven/http/sink.bin"
	fd := scratch_file(name, 0xAA, 64)
	testing.expect(t, fd >= 0)
	if fd < 0 { return }
	defer posix.unlink(name)
	defer posix.close(fd)

	// Head rejection and length mismatch leave the destination untouched.
	Sink :: struct { region: File_Region, expected: u64 }
	sink := Sink{File_Region{fd = i32(fd), offset = 8, length = 16}, 5}
	req := plain_req()
	req.user = &sink
	req.decide = proc(user: rawptr, h: ^Head) -> Decision {
		s := (^Sink)(user)
		return Decision{action = .File, limit = s.region.length, expected = s.expected, region = s.region}
	}
	m := "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc"
	f := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
	_, fail := run_fake(&f, req)
	testing.expect_value(t, fail.err, Error.Length_Mismatch)
	testing.expect_value(t, fail.committed, u64(0))
	delete(f.out)

	// A chunked body overrunning the region reports exactly the prefix written.
	sink.expected = 0
	sink.region.length = 6
	req.decide = proc(user: rawptr, h: ^Head) -> Decision {
		s := (^Sink)(user)
		return Decision{action = .File, limit = s.region.length, region = s.region}
	}
	ch := "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nabcd\r\n4\r\nefgh\r\n0\r\n\r\n"
	f2 := Fake{pieces = [][]u8{transmute([]u8)ch}, then = .Eof}
	_, fail2 := run_fake(&f2, req)
	testing.expect_value(t, fail2.err, Error.Limit)
	testing.expect_value(t, fail2.committed, u64(4))
	delete(f2.out)
	back: [64]u8
	posix.pread(fd, raw_data(back[:]), 64, 0)
	testing.expect(t, string(back[8:12]) == "abcd")
	testing.expect(t, back[7] == 0xAA && back[12] == 0xAA && back[63] == 0xAA)

	// A write failure (descriptor opened read-only) is File_Io with nothing committed.
	rname: cstring = ".raven/http/sink.bin"
	rfd := posix.open(rname, {})
	testing.expect(t, rfd >= 0)
	if rfd >= 0 {
		defer posix.close(rfd)
		sink.region = File_Region{fd = i32(rfd), offset = 0, length = 16}
		sink.expected = 3
		req.decide = proc(user: rawptr, h: ^Head) -> Decision {
			s := (^Sink)(user)
			return Decision{action = .File, limit = s.region.length, expected = s.expected, region = s.region}
		}
		f3 := Fake{pieces = [][]u8{transmute([]u8)m}, then = .Eof}
		_, fail3 := run_fake(&f3, req)
		testing.expect_value(t, fail3.err, Error.File_Io)
		testing.expect_value(t, fail3.committed, u64(0))
		delete(f3.out)
	}
}

@(test)
test_custom_decision_cannot_exceed_default_caps :: proc(t: ^testing.T) {
	req := plain_req()
	req.limits.max_response = 4
	req.decide = proc(user: rawptr, h: ^Head) -> Decision {
		return Decision{action = .Memory, limit = 1 << 30}
	}
	m := "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabcde"
	resp, fail := wire_run(m, req)
	testing.expect_value(t, fail.err, Error.Limit)
	response_destroy(&resp)
	// Error responses use the tighter error cap.
	req.limits.max_error = 2
	m2 := "HTTP/1.1 500 E\r\nContent-Length: 3\r\n\r\nabc"
	resp2, fail2 := wire_run(m2, req)
	testing.expect_value(t, fail2.err, Error.Limit)
	response_destroy(&resp2)
}
