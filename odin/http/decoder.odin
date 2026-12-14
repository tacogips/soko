package http

import "core:mem"

// Owned final head. `fields` borrow from `raw`; names and values are views.
Head :: struct {
	status: int,
	raw:    []u8,
	fields: []Field,
}

head_destroy :: proc(h: ^Head, a: mem.Allocator) {
	if h.raw != nil { delete(h.raw, a) }
	if h.fields != nil { delete(h.fields, a) }
	h^ = {}
}

// First field with the name (ASCII case-insensitive), value with outer OWS removed.
head_get :: proc(h: ^Head, name: string) -> (value: string, ok: bool) {
	for f in h.fields {
		if eq_fold(f.name, name) { return trim_ows(f.value), true }
	}
	return "", false
}

head_count :: proc(h: ^Head, name: string) -> (n: int) {
	for f in h.fields {
		if eq_fold(f.name, name) { n += 1 }
	}
	return
}

Framing :: enum {
	None,
	Fixed,
	Chunked,
}

Body_Plan :: struct {
	kind:   Framing,
	length: u64,
}

// Parses a complete head (status line through the blank line). Line endings
// were already validated as strict CRLF by the streaming decoder.
parse_head_bytes :: proc(raw: []u8, a: mem.Allocator) -> (h: Head, err: Error) {
	text := string(raw)
	pos := 0
	next_line :: proc "contextless" (text: string, pos: ^int) -> (line: string, ok: bool) {
		for i := pos^; i + 1 < len(text); i += 1 {
			if text[i] == '\r' && text[i + 1] == '\n' {
				line = text[pos^:i]
				pos^ = i + 2
				return line, true
			}
		}
		return "", false
	}
	status_line, sok := next_line(text, &pos)
	if !sok || len(status_line) < 12 { return {}, .Invalid_Framing }
	if status_line[:9] != "HTTP/1.1 " { return {}, .Invalid_Framing }
	st := 0
	for i in 9 ..< 12 {
		c := status_line[i]
		if c < '0' || c > '9' { return {}, .Invalid_Framing }
		st = st * 10 + int(c - '0')
	}
	if st < 100 || st > 599 { return {}, .Invalid_Framing }
	if len(status_line) > 12 {
		if status_line[12] != ' ' { return {}, .Invalid_Framing }
		if !valid_field_value(status_line[13:]) { return {}, .Invalid_Framing }
	}
	fields, ferr := make([dynamic]Field, 0, 16, a)
	if ferr != nil { return {}, .Allocation }
	for {
		line, lok := next_line(text, &pos)
		if !lok { delete(fields); return {}, .Invalid_Framing }
		if len(line) == 0 { break }
		if len(fields) >= MAX_FIELDS { delete(fields); return {}, .Limit }
		colon := -1
		for i in 0 ..< len(line) {
			if line[i] == ':' { colon = i; break }
		}
		if colon <= 0 || !is_token(line[:colon]) || !valid_field_value(line[colon + 1:]) {
			delete(fields)
			return {}, .Invalid_Framing
		}
		_, e := append(&fields, Field{name = line[:colon], value = line[colon + 1:]})
		if e != nil { delete(fields); return {}, .Allocation }
	}
	// Exact-sized slice: head_destroy frees len*size bytes, which must equal
	// what was allocated (a dynamic array's capacity may be larger).
	exact, eerr := make([]Field, len(fields), a)
	if eerr != nil { delete(fields); return {}, .Allocation }
	copy(exact, fields[:])
	delete(fields)
	return Head{status = st, raw = raw, fields = exact}, .None
}

// Frames the response per RFC 9112 subset (design.md invariant 3).
decide_framing :: proc(h: ^Head, is_head: bool) -> (plan: Body_Plan, err: Error) {
	cl := head_count(h, "content-length")
	te := head_count(h, "transfer-encoding")
	if h.status < 200 || h.status == 204 {
		if cl > 0 || te > 0 { return {}, .Invalid_Framing }
		return Body_Plan{kind = .None}, .None
	}
	if cl > 0 && te > 0 { return {}, .Invalid_Framing }
	if cl > 1 || te > 1 { return {}, .Invalid_Framing }
	length: u64
	chunked := false
	if cl == 1 {
		v, _ := head_get(h, "content-length")
		n, ok := parse_u64(v, 10)
		if !ok { return {}, .Invalid_Framing }
		length = n
	}
	if te == 1 {
		v, _ := head_get(h, "transfer-encoding")
		if !eq_fold(v, "chunked") { return {}, .Unsupported_Framing }
		chunked = true
	}
	if is_head || h.status == 304 { return Body_Plan{kind = .None, length = length}, .None }
	if chunked { return Body_Plan{kind = .Chunked}, .None }
	if cl == 1 {
		if length == 0 { return Body_Plan{kind = .None}, .None }
		return Body_Plan{kind = .Fixed, length = length}, .None
	}
	return {}, .Unsupported_Framing // close-delimited bodies cannot prove completeness
}

Dphase :: enum {
	Head,
	Gate,
	Fixed,
	Chunk_Size,
	Chunk_Data,
	Chunk_Crlf,
	Trailers,
	Complete,
	Failed,
}

Step :: enum {
	Need_More,
	Head_Ready,
	Data,
	Complete,
	Failed,
	Continue, // internal
}

Decoder :: struct {
	allocator:      mem.Allocator,
	phase:          Dphase,
	is_head:        bool,
	head_buf:       [dynamic]u8,
	head_total:     int,
	line_len:       int,
	interim:        int,
	head:           Head,
	plan:           Body_Plan,
	cap:            u64,
	committed:      u64,
	meta_limit:     u64,
	meta_total:     u64,
	remaining:      u64,
	size_acc:       u64,
	size_digits:    int,
	size_line:      int,
	size_cr:        bool,
	crlf_pos:       int,
	line:           [dynamic]u8,
	trailer_bytes:  int,
	trailer_fields: int,
	err:            Error,
}

decoder_init :: proc(d: ^Decoder, is_head: bool, meta_limit: u64, a: mem.Allocator) -> Error {
	d^ = {}
	d.allocator = a
	d.is_head = is_head
	d.meta_limit = meta_limit
	err: mem.Allocator_Error
	d.head_buf, err = make([dynamic]u8, 0, 512, a)
	if err != nil { return .Allocation }
	d.line, err = make([dynamic]u8, 0, 128, a)
	if err != nil {
		delete(d.head_buf)
		d.head_buf = nil
		return .Allocation
	}
	return .None
}

decoder_destroy :: proc(d: ^Decoder) {
	delete(d.head_buf)
	delete(d.line)
	head_destroy(&d.head, d.allocator)
}

// Moves the final head out of the decoder. The caller owns the result.
decoder_take_head :: proc(d: ^Decoder) -> Head {
	h := d.head
	d.head = {}
	return h
}

@(private = "file")
fail :: proc(d: ^Decoder, e: Error) -> Step {
	d.phase = .Failed
	d.err = e
	return .Failed
}

// Leaves the Gate state once the caller accepted the head. `cap` is the
// decoded byte limit. Declared fixed lengths above `cap` fail before delivery.
decoder_begin_body :: proc(d: ^Decoder, cap: u64) -> Error {
	if d.phase != .Gate { return .Invalid_Input }
	d.cap = cap
	switch d.plan.kind {
	case .None: d.phase = .Complete
	case .Fixed:
		if d.plan.length > cap {
			d.phase = .Failed
			d.err = .Limit
			return .Limit
		}
		d.remaining = d.plan.length
		d.phase = .Fixed
	case .Chunked: d.phase = .Chunk_Size
	}
	return .None
}

// Consumes a prefix of `input`. Payload is returned as a borrowed subslice of
// `input` and counted in `consumed`. Result is independent of read boundaries.
decoder_feed :: proc(d: ^Decoder, input: []u8) -> (consumed: int, step: Step, data: []u8) {
	for {
		n, s, dt := feed_once(d, input[consumed:])
		consumed += n
		if s == .Continue { continue }
		return consumed, s, dt
	}
}

@(private = "file")
feed_once :: proc(d: ^Decoder, input: []u8) -> (consumed: int, step: Step, data: []u8) {
	switch d.phase {
	case .Complete: return 0, .Complete, nil
	case .Failed: return 0, .Failed, nil
	case .Gate: return 0, fail(d, .Invalid_Input), nil
	case .Head: return feed_head(d, input)
	case .Fixed:
		n := min(u64(len(input)), d.remaining)
		if n == 0 { return 0, .Need_More, nil }
		c, ok := consume(d.cap, d.committed, n)
		if !ok { return 0, fail(d, .Limit), nil }
		d.committed = c
		d.remaining -= n
		if d.remaining == 0 { d.phase = .Complete }
		return int(n), .Data, input[:n]
	case .Chunk_Data:
		n := min(u64(len(input)), d.remaining)
		if n == 0 { return 0, .Need_More, nil }
		c, ok := consume(d.cap, d.committed, n)
		if !ok { return 0, fail(d, .Limit), nil }
		d.committed = c
		d.remaining -= n
		if d.remaining == 0 { d.phase = .Chunk_Crlf; d.crlf_pos = 0 }
		return int(n), .Data, input[:n]
	case .Chunk_Size: return feed_chunk_size(d, input)
	case .Chunk_Crlf: return feed_chunk_crlf(d, input)
	case .Trailers: return feed_trailers(d, input)
	}
	return 0, fail(d, .Invalid_Input), nil
}

@(private = "file")
feed_head :: proc(d: ^Decoder, input: []u8) -> (consumed: int, step: Step, data: []u8) {
	for i := 0; i < len(input); i += 1 {
		b := input[i]
		consumed = i + 1
		if d.head_total + 1 > MAX_HEAD_BYTES { return consumed, fail(d, .Limit), nil }
		d.head_total += 1
		d.line_len += 1
		if d.line_len > MAX_LINE_BYTES { return consumed, fail(d, .Limit), nil }
		prev: u8 = 0
		if len(d.head_buf) > 0 { prev = d.head_buf[len(d.head_buf) - 1] }
		if b == '\n' {
			if prev != '\r' { return consumed, fail(d, .Invalid_Framing), nil }
		} else if prev == '\r' {
			return consumed, fail(d, .Invalid_Framing), nil
		}
		if _, e := append(&d.head_buf, b); e != nil { return consumed, fail(d, .Allocation), nil }
		if b != '\n' { continue }
		d.line_len = 0
		n := len(d.head_buf)
		if n == 2 { return consumed, fail(d, .Invalid_Framing), nil } // blank first line
		if n < 4 || d.head_buf[n - 4] != '\r' || d.head_buf[n - 3] != '\n' { continue }
		// Complete head.
		// The head owns an exactly sized copy so head_destroy frees exactly
		// what was allocated; head_buf stays decoder-owned and reusable.
		raw, rerr := make([]u8, len(d.head_buf), d.allocator)
		if rerr != nil { return consumed, fail(d, .Allocation), nil }
		copy(raw, d.head_buf[:])
		h, perr := parse_head_bytes(raw, d.allocator)
		if perr != .None {
			delete(raw, d.allocator)
			return consumed, fail(d, perr), nil
		}
		if h.status < 200 {
			if h.status == 101 {
				head_destroy(&h, d.allocator)
				return consumed, fail(d, .Unsupported_Framing), nil
			}
			if head_count(&h, "content-length") > 0 || head_count(&h, "transfer-encoding") > 0 {
				head_destroy(&h, d.allocator)
				return consumed, fail(d, .Invalid_Framing), nil
			}
			head_destroy(&h, d.allocator)
			d.interim += 1
			if d.interim > MAX_INTERIM { return consumed, fail(d, .Limit), nil }
			clear(&d.head_buf)
			continue
		}
		plan, ferr := decide_framing(&h, d.is_head)
		if ferr != .None {
			head_destroy(&h, d.allocator)
			return consumed, fail(d, ferr), nil
		}
		clear(&d.head_buf)
		d.head = h
		d.plan = plan
		d.phase = .Gate
		return consumed, .Head_Ready, nil
	}
	return consumed, .Need_More, nil
}

@(private = "file")
feed_chunk_size :: proc(d: ^Decoder, input: []u8) -> (consumed: int, step: Step, data: []u8) {
	for i := 0; i < len(input); i += 1 {
		b := input[i]
		consumed = i + 1
		d.meta_total += 1
		if d.meta_total > d.meta_limit { return consumed, fail(d, .Limit), nil }
		d.size_line += 1
		if d.size_line > MAX_CHUNK_LINE { return consumed, fail(d, .Limit), nil }
		if d.size_cr {
			if b != '\n' { return consumed, fail(d, .Invalid_Framing), nil }
			size := d.size_acc
			d.size_cr = false
			d.size_acc = 0
			d.size_digits = 0
			d.size_line = 0
			if size == 0 {
				d.phase = .Trailers
				clear(&d.line)
				return consumed, .Continue, nil
			}
			if d.committed > d.cap || size > d.cap - d.committed { return consumed, fail(d, .Limit), nil }
			d.remaining = size
			d.phase = .Chunk_Data
			return consumed, .Continue, nil
		}
		if b == '\r' {
			if d.size_digits == 0 { return consumed, fail(d, .Invalid_Framing), nil }
			d.size_cr = true
			continue
		}
		if b == ';' { return consumed, fail(d, .Unsupported_Framing), nil }
		dv, dok := digit_value(b, 16)
		if !dok { return consumed, fail(d, .Invalid_Framing), nil }
		nv, sok := checked_step(d.size_acc, 16, dv)
		if !sok { return consumed, fail(d, .Limit), nil }
		d.size_acc = nv
		d.size_digits += 1
	}
	return consumed, .Need_More, nil
}

@(private = "file")
feed_chunk_crlf :: proc(d: ^Decoder, input: []u8) -> (consumed: int, step: Step, data: []u8) {
	for i := 0; i < len(input); i += 1 {
		b := input[i]
		consumed = i + 1
		d.meta_total += 1
		if d.meta_total > d.meta_limit { return consumed, fail(d, .Limit), nil }
		want: u8 = d.crlf_pos == 0 ? '\r' : '\n'
		if b != want { return consumed, fail(d, .Invalid_Framing), nil }
		d.crlf_pos += 1
		if d.crlf_pos == 2 {
			d.phase = .Chunk_Size
			d.size_line = 0
			return consumed, .Continue, nil
		}
	}
	return consumed, .Need_More, nil
}

@(private = "file")
trailer_forbidden :: proc "contextless" (name: string) -> bool {
	if eq_fold(name, "content-length") || eq_fold(name, "transfer-encoding") { return true }
	if eq_fold(name, "host") || eq_fold(name, "connection") || eq_fold(name, "trailer") { return true }
	if eq_fold(name, "upgrade") || eq_fold(name, "te") || eq_fold(name, "location") { return true }
	return false
}

@(private = "file")
feed_trailers :: proc(d: ^Decoder, input: []u8) -> (consumed: int, step: Step, data: []u8) {
	for i := 0; i < len(input); i += 1 {
		b := input[i]
		consumed = i + 1
		if d.trailer_bytes + 1 > MAX_TRAILER_BYTES { return consumed, fail(d, .Limit), nil }
		d.trailer_bytes += 1
		if len(d.line) + 1 > MAX_LINE_BYTES { return consumed, fail(d, .Limit), nil }
		prev: u8 = 0
		if len(d.line) > 0 { prev = d.line[len(d.line) - 1] }
		if b == '\n' {
			if prev != '\r' { return consumed, fail(d, .Invalid_Framing), nil }
		} else if prev == '\r' {
			return consumed, fail(d, .Invalid_Framing), nil
		}
		if _, e := append(&d.line, b); e != nil { return consumed, fail(d, .Allocation), nil }
		if b != '\n' { continue }
		text := string(d.line[:len(d.line) - 2])
		if len(text) == 0 {
			d.phase = .Complete
			return consumed, .Continue, nil
		}
		d.trailer_fields += 1
		if d.trailer_fields > MAX_TRAILER_FIELDS { return consumed, fail(d, .Limit), nil }
		colon := -1
		for k in 0 ..< len(text) {
			if text[k] == ':' { colon = k; break }
		}
		if colon <= 0 || !is_token(text[:colon]) || !valid_field_value(text[colon + 1:]) {
			return consumed, fail(d, .Invalid_Framing), nil
		}
		if trailer_forbidden(text[:colon]) { return consumed, fail(d, .Invalid_Framing), nil }
		clear(&d.line)
	}
	return consumed, .Need_More, nil
}
