#+build darwin
package s3

// One file of a cache directory: the answer to one GET. The rules for its lengths are the proved
// package ./partial. The file is a SHA-256 of all that follows, then a framed head and a framed body.
// The head holds the name of the entry again, so a file under a wrong name is not used.

import "core:c"
import "core:mem"
import "core:strings"
import posix "core:sys/posix"
import "../sigv4"
import "partial"

CACHE_PREFIX :: "soko-cache-"

@(private)
ENTRY_LEAF :: len(CACHE_PREFIX) + 2 * partial.ENTRY

@(private)
ENTRY_HEAD_MAX :: 8192

@(private = "file")
MAGIC :: "soko-cache-1"

@(private = "file")
HEAD_NUMBERS :: 4 // status, content length, flags, date

@(private = "file")
Head_Flag :: enum u64 {
	Length,
	Type,
	Date,
}

@(private = "file")
Head_Flags :: bit_set[Head_Flag; u64]

// Entry_Name is everything that decides whether two calls may share an entry.
@(private)
Entry_Name :: struct {
	endpoint:    string, // as configured
	addressing:  Addressing,
	auth:        Auth_Mode,
	access_key:  string,
	token:       Maybe(string),
	scope:       string,
	bucket, key: string,
	range:       Maybe(Range_Spec),
}

// entry_digest hashes the framed fields. No two different names have the same text (Entry.lean).
@(private)
entry_digest :: proc(n: Entry_Name) -> Digest {
	token, has_token := n.token.?
	form, first, last, count := "whole", u64(0), u64(0), u64(0)
	if r, ok := n.range.?; ok {
		switch r.kind {
		case .Closed: form, first, last = "closed", r.first, r.last
		case .Open:   form, first = "open", r.first
		case .Suffix: form, count = "suffix", r.count
		}
	}
	h: sigv4.Sha256
	sigv4.sha256_init(&h)
	for text in ([?]string{
		MAGIC, n.endpoint, "path" if n.addressing == .Path_Style else "host",
		"signed" if n.auth == .Signed else "anonymous", n.access_key, "token" if has_token else "none", token,
		n.scope, n.bucket, n.key, form,
	}) { hash_field(&h, transmute([]u8)text) }
	for number in ([?]u64{first, last, count}) {
		bytes := eight_bytes(number)
		hash_field(&h, bytes[:])
	}
	return sigv4.sha256_final(&h)
}

@(private)
entry_leaf :: proc(digest: Digest) -> (leaf: [ENTRY_LEAF]u8) {
	digest := digest
	copy(leaf[:], CACHE_PREFIX)
	sigv4.hex_lower(digest[:], leaf[len(CACHE_PREFIX):])
	return
}

@(private = "file")
read_number :: proc(b: []u8) -> (n: u64) {
	#reverse for x in b[:8] { n = partial.number_add(n, x) }
	return
}

// take_field gives the first field of a text and moves the text behind it. The field is a view.
@(private = "file")
take_field :: proc(text: ^[]u8) -> (field: []u8, ok: bool) {
	if len(text) < 8 { return nil, false }
	left := partial.field_left(u64(len(text)), read_number(text^))
	if !left.ok { return nil, false }
	cut := len(text) - int(left.size)
	field = text[8:cut]
	text^ = text[cut:]
	return field, true
}

@(private = "file")
Head_Out :: struct {
	data: [ENTRY_HEAD_MAX]u8,
	n:    int,
	full: bool,
}

@(private = "file")
put_field :: proc(o: ^Head_Out, field: []u8) {
	if o.full || len(field) > len(o.data) - 8 - o.n {
		o.full = true
		return
	}
	size := eight_bytes(u64(len(field)))
	copy(o.data[o.n:], size[:])
	copy(o.data[o.n + 8:], field)
	o.n += 8 + len(field)
}

// Stored is an entry that was read. entry_drop releases it.
@(private)
Stored :: struct {
	using got: Get_Result, // owned, as the answer that brought the bytes
	quoted:    string, // owned: the ETag as a header has it
	found:     bool,
}

@(private)
entry_drop :: proc(s: ^Stored, allocator: mem.Allocator) {
	get_result_destroy(&s.got, allocator)
	free_str(s.quoted, allocator)
	s^ = {}
}

// head_parse checks a head and copies what it says into s, which the caller releases.
@(private = "file")
head_parse :: proc(s: ^Stored, head: []u8, digest: Digest, allocator: mem.Allocator) -> Cache_Trouble {
	rest := head
	magic, ok := take_field(&rest)
	if !ok || string(magic) != MAGIC { return .Damaged }
	digest := digest
	name, name_ok := take_field(&rest)
	if !name_ok || string(name) != string(digest[:]) { return .Damaged }
	numbers: [HEAD_NUMBERS]u64
	for &n in numbers {
		field, field_ok := take_field(&rest)
		if !field_ok || len(field) != 8 { return .Damaged }
		n = read_number(field)
	}
	type, type_ok := take_field(&rest)
	tag, tag_ok := take_field(&rest)
	if !type_ok || !tag_ok || len(rest) != 0 { return .Damaged }
	status := numbers[0]
	if status != 200 && status != 206 { return .Damaged }
	flags := transmute(Head_Flags)numbers[2]
	if flags - {.Length, .Type, .Date} != {} { return .Damaged }

	quoted, qe := strings.concatenate({"\"", string(tag), "\""}, allocator)
	if qe != nil { return .Read_Failed }
	s.quoted = quoted
	etag, etag_ok := parse_etag(quoted) // so a bad one never gets into a header
	if !etag_ok || etag.weak { return .Damaged }
	s.meta = Object_Meta{
		status = int(status),
		has_length = .Length in flags, length = numbers[1],
		has_type = .Type in flags, has_etag = true,
		has_modified = .Date in flags, modified_unix = i64(numbers[3]),
	}
	e: Error
	if s.meta.content_type, e = clone_bytes(type, allocator); e != .None { return .Read_Failed }
	if s.meta.etag, e = clone_bytes(tag, allocator); e != .None { return .Read_Failed }
	return .None
}

// entry_read reads the entry at path. A body above `most` bytes is no entry for this call. Without
// `found` nothing is held; trouble then says whether that is because something is wrong.
@(private)
entry_read :: proc(path: cstring, digest: Digest, most: u64, allocator: mem.Allocator) -> (s: Stored, trouble: Cache_Trouble) {
	fd: c.int
	for {
		fd = sys_open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
		if fd >= 0 || last_errno() != EINTR { break }
	}
	if fd < 0 { return {}, .None if posix.get_errno() == .ENOENT else .Read_Failed }
	entry: Stored
	entry, trouble = entry_read_fd(fd, digest, most, allocator)
	sys_close(fd) // it was only read
	if !entry.found { entry_drop(&entry, allocator) }
	return entry, trouble
}

// entry_read_fd fills an entry. If it is not `found`, the caller releases what is in it.
@(private = "file")
entry_read_fd :: proc(fd: c.int, digest: Digest, most: u64, allocator: mem.Allocator) -> (s: Stored, trouble: Cache_Trouble) {
	st: Stat
	if sys_fstat(fd, &st) != 0 || st.mode & S_IFMT != S_IFREG || st.size < 0 { return s, .Read_Failed }
	size := u64(st.size)
	FRONT :: partial.ENTRY + 8
	if size < FRONT { return s, .Damaged }
	front: [FRONT]u8
	if !pread_all(fd, 0, front[:]) { return s, .Read_Failed }

	// Both lengths are checked against the size of the file before anything is allocated.
	head_n := read_number(front[partial.ENTRY:])
	behind_head := partial.field_left(size - partial.ENTRY, head_n)
	if !behind_head.ok || head_n > ENTRY_HEAD_MAX || behind_head.size < 8 { return s, .Damaged }
	buffer: [ENTRY_HEAD_MAX + 8]u8
	head := buffer[:int(head_n) + 8] // with the length of the body
	if !pread_all(fd, FRONT, head) { return s, .Read_Failed }
	body_n := read_number(head[head_n:])
	behind_body := partial.field_left(behind_head.size, body_n)
	if !behind_body.ok || behind_body.size != 0 { return s, .Damaged }
	if body_n > most { return s, .None }

	if body_n > 0 {
		data, ae := make([]u8, int(body_n), allocator)
		if ae != nil { return s, .Read_Failed }
		s.data = data
		if !pread_all(fd, FRONT + u64(len(head)), data) { return s, .Read_Failed }
	}
	h: sigv4.Sha256
	sigv4.sha256_init(&h)
	sigv4.sha256_update(&h, front[partial.ENTRY:])
	sigv4.sha256_update(&h, head)
	sigv4.sha256_update(&h, s.data)
	if sigv4.sha256_final(&h) != (^Digest)(&front)^ { return s, .Damaged }
	trouble = head_parse(&s, head[:head_n], digest, allocator)
	s.found = trouble == .None
	return s, trouble
}

// entry_front writes what comes before the body: hash, framed head and the length of the body. ok is
// false if the head is too long to be stored.
@(private = "file")
entry_front :: proc(out: ^[partial.ENTRY + 8 + ENTRY_HEAD_MAX + 8]u8, digest: Digest, got: ^Get_Result) -> (n: int, ok: bool) {
	digest := digest
	m := &got.meta
	flags: Head_Flags
	if m.has_length { flags += {.Length} }
	if m.has_type { flags += {.Type} }
	if m.has_modified { flags += {.Date} }
	head: Head_Out
	put_field(&head, transmute([]u8)string(MAGIC))
	put_field(&head, digest[:])
	for number in ([HEAD_NUMBERS]u64{u64(m.status), m.length, transmute(u64)flags, u64(m.modified_unix)}) {
		bytes := eight_bytes(number)
		put_field(&head, bytes[:])
	}
	put_field(&head, transmute([]u8)m.content_type)
	put_field(&head, transmute([]u8)m.etag)
	if head.full { return 0, false }

	text := out[partial.ENTRY:]
	head_size, body_size := eight_bytes(u64(head.n)), eight_bytes(u64(len(got.data)))
	n = copy(text, head_size[:])
	n += copy(text[n:], head.data[:head.n])
	n += copy(text[n:], body_size[:])
	h: sigv4.Sha256
	sigv4.sha256_init(&h)
	sigv4.sha256_update(&h, text[:n])
	sigv4.sha256_update(&h, got.data)
	hash := sigv4.sha256_final(&h)
	copy(out[:], hash[:])
	return partial.ENTRY + n, true
}

// entry_write puts an answer at path: beside the old entry first, then over it with a rename. An
// answer that may not be stored is no trouble.
@(private)
entry_write :: proc(
	path: string, digest: Digest, got: ^Get_Result, most: u64, allocator: mem.Allocator, fault: ^Stage_Fault,
) -> (stored: bool, trouble: Cache_Trouble) {
	m := &got.meta
	if m.status != 200 && m.status != 206 || !m.has_etag || m.etag_weak || u64(len(got.data)) > most { return false, .None }
	front: [partial.ENTRY + 8 + ENTRY_HEAD_MAX + 8]u8
	n, fits := entry_front(&front, digest, got)
	if !fits { return false, .None }

	s, e := stage_create(path, allocator, false, fault)
	if e != .None { return false, .Write_Failed }
	if pwrite_all(s.fd, 0, front[:n]) && pwrite_all(s.fd, u64(n), got.data) && stage_promote(&s) == .None {
		return true, .None
	}
	// cache_clear may have taken the stage away. Then nothing is left, although it cannot be removed.
	name: [1024]u8 // PATH_MAX: the stage was opened under this path
	copy(name[:len(name) - 1], string(s.path_c))
	if stage_discard(&s) == .None { return false, .Write_Failed }
	st: posix.stat_t
	gone := posix.lstat(cstring(&name[0]), &st) != .OK && posix.get_errno() == .ENOENT
	return false, .Write_Failed if gone else .Cleanup_Failed
}
