package http

import "core:mem"
import "core:sys/posix"
import "core:time"

Io_Status :: enum {
	Ok,
	Eof,
	Timeout,
	Error,
}

// Byte stream for one exchange. The stream does not interpret HTTP.
Conn :: struct {
	user:        rawptr,
	read:        proc(user: rawptr, buf: []u8) -> (int, Io_Status),
	write:       proc(user: rawptr, buf: []u8) -> (int, Io_Status),
	set_timeout: proc(user: rawptr, d: time.Duration), // bound for the next operation
	close:       proc(user: rawptr),
	now:         proc(user: rawptr) -> i64, // monotonic ns; nil uses the OS tick
}

conn_now :: proc(c: ^Conn) -> i64 {
	if c.now != nil { return c.now(c.user) }
	return time.tick_now()._nsec
}

@(private = "file")
wait_budget :: proc(c: ^Conn, deadline: i64) -> Error {
	rem := deadline - conn_now(c)
	if rem <= 0 { return .Timeout }
	if c.set_timeout != nil { c.set_timeout(c.user, time.Duration(rem)) }
	return .None
}

@(private = "file")
write_all :: proc(c: ^Conn, buf: []u8, deadline: i64) -> Error {
	rest := buf
	for len(rest) > 0 {
		if e := wait_budget(c, deadline); e != .None { return e }
		n, st := c.write(c.user, rest)
		switch st {
		case .Ok:
		case .Timeout: return .Timeout
		case .Eof, .Error: return .Socket_Io
		}
		if n <= 0 || n > len(rest) { return .Socket_Io }
		rest = rest[n:]
	}
	return .None
}

source_len :: proc(s: Source) -> u64 {
	switch v in s {
	case []u8: return u64(len(v))
	case File_Region: return v.length
	}
	return 0
}

// Validates region arithmetic and, for sources, that the file holds the bytes.
validate_region :: proc(r: File_Region, need_existing: bool) -> Error {
	if r.fd < 0 { return .Invalid_Input }
	limit := u64(max(i64))
	if r.offset > limit || r.length > limit - r.offset { return .Invalid_Input }
	if need_existing {
		st: posix.stat_t
		if posix.fstat(posix.FD(r.fd), &st) != .OK { return .File_Io }
		if st.st_size < 0 || u64(st.st_size) < r.offset + r.length { return .File_Io }
	}
	return .None
}

@(private = "file")
pread_full :: proc(r: File_Region, pos: u64, buf: []u8) -> bool {
	got := 0
	for got < len(buf) {
		n := posix.pread(posix.FD(r.fd), raw_data(buf[got:]), uint(len(buf[got:])), posix.off_t(r.offset + pos + u64(got)))
		if n <= 0 { return false } // error or short file
		got += int(n)
	}
	return true
}

// Writes all of `buf` at pos; returns bytes actually persisted.
@(private = "file")
pwrite_full :: proc(r: File_Region, pos: u64, buf: []u8) -> (written: int, ok: bool) {
	for written < len(buf) {
		n := posix.pwrite(posix.FD(r.fd), raw_data(buf[written:]), uint(len(buf[written:])), posix.off_t(r.offset + pos + u64(written)))
		if n <= 0 { return written, false } // zero progress fails
		written += int(n)
	}
	return written, true
}

@(private = "file")
mk :: proc(e: Error, p: Phase, status: int = 0, committed: u64 = 0) -> Failure {
	return Failure{err = e, phase = p, status = status, committed = committed}
}

// Runs one request/response over `conn`. `head_bytes` was built and validated
// by build_request_head. One call equals one attempt: no retry, no redirect.
exchange :: proc(
	conn: ^Conn,
	req: ^Request,
	head_bytes: []u8,
	allocator: mem.Allocator,
) -> (
	resp: Response,
	fail: Failure,
) {
	limits := normalize_limits(req.limits)
	req_deadline := conn_now(conn) + i64(limits.request)

	scratch := make([]u8, SCRATCH_BYTES, allocator)
	if scratch == nil { return {}, mk(.Allocation, .Send) }
	defer delete(scratch, allocator)

	// --- send ---
	if e := write_all(conn, head_bytes, req_deadline); e != .None { return {}, mk(e, .Send) }
	switch s in req.source {
	case []u8:
		if e := write_all(conn, s, req_deadline); e != .None { return {}, mk(e, .Send) }
	case File_Region:
		sent: u64
		for sent < s.length {
			n := min(u64(len(scratch)), s.length - sent)
			chunk := scratch[:n]
			if !pread_full(s, sent, chunk) { return {}, mk(.File_Io, .Send) }
			if e := write_all(conn, chunk, req_deadline); e != .None { return {}, mk(e, .Send) }
			sent += n
		}
	}

	// --- receive ---
	dec: Decoder
	decoder_init(&dec, req.method == .HEAD, limits.max_meta, allocator)
	defer decoder_destroy(&dec)

	mem_buf := make([dynamic]u8, 0, 0, allocator)
	success := false
	defer if !success { delete(mem_buf) }

	gated := false
	phase := Phase.Head
	idle_deadline: i64
	decision: Decision
	to_file := false
	file_cap: u64
	count: u64
	expected: Maybe(u64)
	status := 0

	for {
		deadline := gated ? idle_deadline : req_deadline
		if e := wait_budget(conn, deadline); e != .None { return {}, mk(e, phase, status, count) }
		n, st := conn.read(conn.user, scratch)
		switch st {
		case .Ok:
		case .Eof:
			if dec.phase != .Complete { return {}, mk(.Truncated, phase, status, count) }
		case .Timeout: return {}, mk(.Timeout, phase, status, count)
		case .Error: return {}, mk(.Socket_Io, phase, status, count)
		}
		if st == .Ok && (n <= 0 || n > len(scratch)) { return {}, mk(.Socket_Io, phase, status, count) }
		data := scratch[:n] if st == .Ok else scratch[:0]

		pos := 0
		inner: for {
			c, step, payload := decoder_feed(&dec, data[pos:])
			pos += c
			switch step {
			case .Continue, .Need_More:
				break inner
			case .Failed:
				return {}, mk(dec.err, phase, status, count)
			case .Head_Ready:
				status = dec.head.status
				if req.decide != nil {
					decision = req.decide(req.user, &dec.head)
				} else {
					cap := limits.max_error
					if status >= 200 && status < 300 { cap = limits.max_response }
					decision = Decision{action = .Memory, limit = cap}
				}
				if decision.action == .Reject { return {}, mk(.Head_Rejected, phase, status, 0) }
				cap := decision.limit
				if decision.action == .File {
					if e := validate_region(decision.region, false); e != .None { return {}, mk(e, phase, status, 0) }
					to_file = true
					file_cap = decision.region.length
					cap = min(cap, file_cap)
				}
				expected = decision.expected
				if exp, has := expected.?; has {
					known := dec.plan.kind == .Fixed
					length := dec.plan.length
					if dec.plan.kind == .None && !dec.is_head && status != 304 { known = true; length = 0 }
					if known && length != exp { return {}, mk(.Length_Mismatch, phase, status, 0) }
					if known && exp > cap { return {}, mk(.Limit, phase, status, 0) }
				}
				if e := decoder_begin_body(&dec, cap); e != .None { return {}, mk(e, phase, status, 0) }
				if !to_file && dec.plan.kind == .Fixed {
					if dec.plan.length > u64(max(int)) { return {}, mk(.Limit, phase, status, 0) }
					if rerr := reserve(&mem_buf, int(dec.plan.length)); rerr != nil {
						return {}, mk(.Allocation, phase, status, 0)
					}
				}
				phase = .Body
				gated = true
				idle_deadline = conn_now(conn) + i64(limits.idle)
			case .Data:
				if to_file {
					w, ok := pwrite_full(decision.region, count, payload)
					count += u64(w)
					if !ok { return {}, mk(.File_Io, phase, status, count) }
				} else {
					if _, aerr := append(&mem_buf, ..payload); aerr != nil {
						return {}, mk(.Allocation, phase, status, count)
					}
					count += u64(len(payload))
				}
				idle_deadline = conn_now(conn) + i64(limits.idle) // payload progress only
			case .Complete:
				if exp, has := expected.?; has && count != exp {
					return {}, mk(.Length_Mismatch, phase, status, count)
				}
				resp.head = decoder_take_head(&dec)
				resp.count = count
				resp.allocator = allocator
				if len(mem_buf) > 0 {
					resp.body = mem_buf[:]
				} else {
					delete(mem_buf)
				}
				success = true
				return resp, Failure{}
			}
		}
		if st == .Eof { return {}, mk(.Truncated, phase, status, count) }
	}
}
