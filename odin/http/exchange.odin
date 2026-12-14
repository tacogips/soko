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
	user:         rawptr,
	read:         proc(user: rawptr, buf: []u8) -> (int, Io_Status),
	write:        proc(user: rawptr, buf: []u8) -> (int, Io_Status),
	set_timeout:  proc(user: rawptr, d: time.Duration) -> bool, // bound for the next operation
	set_deadline: proc(user: rawptr, deadline: i64), // absolute deadline for the active deadline guard
	fired:        proc(user: rawptr) -> bool, // true once the deadline guard interrupted the socket
	close:        proc(user: rawptr),
	now:          proc(user: rawptr) -> i64, // monotonic ns; nil uses the OS tick
	start:        Maybe(i64), // monotonic ns at the start of the call, set by the dialer
}

conn_now :: proc(c: ^Conn) -> i64 {
	if c.now != nil { return c.now(c.user) }
	return time.tick_now()._nsec
}

// Applies the remaining budget to the next blocking operation. Any positive
// remainder below a microsecond is raised to a microsecond by the stream
// because a zero timeval would disable the timeout.
@(private = "file")
wait_budget :: proc(c: ^Conn, deadline: i64) -> Error {
	rem := deadline - conn_now(c)
	if rem <= 0 { return .Timeout }
	if c.set_deadline != nil { c.set_deadline(c.user, deadline) }
	if c.set_timeout != nil {
		if !c.set_timeout(c.user, time.Duration(max(rem, i64(time.Microsecond)))) { return .Socket_Io }
	}
	return .None
}

// A failed or closed stream after the deadline is a timeout, not an I/O error:
// the guard interrupts blocked sockets with shutdown at the deadline.
@(private = "file")
expired :: proc(c: ^Conn, deadline: i64) -> bool {
	if c.fired != nil && c.fired(c.user) { return true }
	return conn_now(c) >= deadline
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
		case .Eof, .Error:
			if expired(c, deadline) { return .Timeout }
			return .Socket_Io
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

// Validates region arithmetic and that the descriptor is a regular file. For
// sources it also checks that the file holds the bytes.
validate_region :: proc(r: File_Region, need_existing: bool) -> Error {
	if r.fd < 0 { return .Invalid_Input }
	limit := u64(max(i64))
	if r.offset > limit || r.length > limit - r.offset { return .Invalid_Input }
	st: posix.stat_t
	if posix.fstat(posix.FD(r.fd), &st) != .OK { return .File_Io }
	if !posix.S_ISREG(st.st_mode) { return .Invalid_Input }
	if need_existing {
		if st.st_size < 0 || u64(st.st_size) < r.offset + r.length { return .File_Io }
	}
	return .None
}

@(private = "file")
pread_full :: proc(r: File_Region, pos: u64, buf: []u8) -> bool {
	got := 0
	for got < len(buf) {
		n := posix.pread(posix.FD(r.fd), raw_data(buf[got:]), uint(len(buf[got:])), posix.off_t(r.offset + pos + u64(got)))
		if n < 0 && posix.errno() == .EINTR { continue }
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
		if n < 0 && posix.errno() == .EINTR { continue }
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
	limits, lerr := normalize_limits(req.limits)
	if lerr != .None { return {}, mk(lerr, .Send) }
	start := conn_now(conn)
	if s, has := conn.start.?; has { start = s }
	req_deadline, rok := deadline_add(start, limits.request)
	if !rok { return {}, mk(.Invalid_Input, .Send) }

	scratch, serr := make([]u8, SCRATCH_BYTES, allocator)
	if serr != nil { return {}, mk(.Allocation, .Send) }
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
	if e := decoder_init(&dec, req.method == .HEAD, limits.max_meta, allocator); e != .None {
		return {}, mk(e, .Head)
	}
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
			if expired(conn, deadline) { return {}, mk(.Timeout, phase, status, count) }
			if dec.phase != .Complete { return {}, mk(.Truncated, phase, status, count) }
		case .Timeout: return {}, mk(.Timeout, phase, status, count)
		case .Error:
			if expired(conn, deadline) { return {}, mk(.Timeout, phase, status, count) }
			return {}, mk(.Socket_Io, phase, status, count)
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
				dl, dok := deadline_add(conn_now(conn), limits.idle)
				if !dok { return {}, mk(.Invalid_Input, phase, status, 0) }
				idle_deadline = dl
				if conn.set_deadline != nil {conn.set_deadline(conn.user, dl)}
				// The default policy and any caller decision share the same
				// ceiling: the tighter of the two applies.
				default_cap := limits.max_error
				if status >= 200 && status < 300 { default_cap = limits.max_response }
				if req.decide != nil {
					decision = req.decide(req.user, &dec.head)
				} else {
					decision = Decision{action = .Memory, limit = default_cap}
				}
				if decision.action == .Reject { return {}, mk(.Head_Rejected, phase, status, 0) }
				cap := decision.limit
				if decision.action == .File {
					if e := validate_region(decision.region, false); e != .None { return {}, mk(e, phase, status, 0) }
					to_file = true
					file_cap = decision.region.length
					cap = min(cap, file_cap)
				} else {
					cap = min(cap, default_cap)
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
			case .Data:
				if to_file {
					w, ok := pwrite_full(decision.region, count, payload)
					count += u64(w)
					if !ok { return {}, mk(.File_Io, phase, status, count) }
					// A blocking file write cannot be interrupted: fail closed
					// if it overran the idle budget instead of resetting it.
					if conn_now(conn) >= idle_deadline { return {}, mk(.Timeout, phase, status, count) }
				} else {
					if _, aerr := append(&mem_buf, ..payload); aerr != nil {
						return {}, mk(.Allocation, phase, status, count)
					}
					count += u64(len(payload))
				}
				dl, dok := deadline_add(conn_now(conn), limits.idle) // payload progress only
				if !dok { return {}, mk(.Invalid_Input, phase, status, count) }
				idle_deadline = dl
				if conn.set_deadline != nil {conn.set_deadline(conn.user, dl)}
			case .Complete:
				if exp, has := expected.?; has && count != exp {
					return {}, mk(.Length_Mismatch, phase, status, count)
				}
				resp.head = decoder_take_head(&dec)
				resp.count = count
				resp.allocator = allocator
				if len(mem_buf) > 0 {
					// Exactly sized so response_destroy frees what was allocated.
					body, berr := make([]u8, len(mem_buf), allocator)
					if berr != nil {
						head_destroy(&resp.head, allocator)
						return {}, mk(.Allocation, phase, status, count)
					}
					copy(body, mem_buf[:])
					resp.body = body
				}
				success = true
				delete(mem_buf)
				return resp, Failure{}
			}
		}
		if st == .Eof { return {}, mk(.Truncated, phase, status, count) }
	}
}
