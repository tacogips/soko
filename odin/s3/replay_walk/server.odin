#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:strings"
import s3 ".."
import "../../../vendor/odin-http-client/odin/http"
import "../../s3xml"

UNIT :: 4096
BUCKET :: "example-bucket"
OPTIONS :: s3.List_Options{prefix = "documents/h/", delimiter = "/", start_after = "documents/h/!"}
// The same filters as they are on the wire, written out.
URI_HEAD :: "http://127.0.0.1:9/example-bucket?list-type=2&prefix=documents%2Fh%2F&delimiter=%2F"
URI_TAIL :: "&start-after=documents%2Fh%2F%21&max-keys=1000"
DATE :: "2026-01-01T00:00:00Z"

// Token is one opaque token: decoded, inside XML and inside a query.
Token :: struct {
	raw, xml, query: string,
}
TOKENS := [MAX_USED + 1]Token{{}, {"&", "&amp;", "%26"}, {"é", "é", "%C3%A9"}, {"+/", "+/", "%2B%2F"}}

// Mutation makes one part of the runner wrong, to show that the comparison notices it.
Mutation :: enum {
	None,
	Forget_Tokens, // the Walk driver keeps only the newest token
	Cheap_Page, // the Walk driver charges one byte less
	Wrong_Token, // the server gives another next token
	Backwards, // the server lists the objects of a page backwards
	Lost_Prefix, // the server leaves out a common prefix
	Always_Last, // the server says "not truncated"
	Limit_Ignored, // the transport reads whatever the client allows
}

// Server stands for the network. It takes from the trace only what each answer is.
Server :: struct {
	rows:     []Row, // borrowed from the replay
	at:       int, // state after the last exchange
	mutation: Mutation,
	sends:    int,
	given:    List, // listed in the answers that the client read, counted here
	ending:   bool, // the trace ended while the call was running
	broken:   bool, // the runner could not build its own page
	field:    string, // first mismatch
}

miss :: proc(s: ^Server, field: string) {
	if s.field == "" { s.field = field }
}

clock :: proc(_: rawptr) -> (i64, bool) { return 1767225600, true }

// No failure of these traces is repeated, so the client never sleeps.
sleep :: proc(user: rawptr, _: u64) {
	miss((^Server)(user), "sleep") // lifetime: owned by replay_list for the whole call
}

// listed counts the objects or the prefixes of a list. The unused places hold 0.
listed :: proc(l: List, objects: bool) -> (n: int) {
	for x in l.at { if x != 0 && (x > 0) == objects { n += 1 } }
	return
}

@(private = "file")
document :: proc(name_len, fill: int, rest: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "<ListBucketResult><Name>")
	for _ in 0 ..< name_len { strings.write_byte(&b, 'n') }
	strings.write_string(&b, "</Name><!--")
	for _ in 0 ..< fill { strings.write_byte(&b, '.') }
	strings.write_string(&b, "-->")
	strings.write_string(&b, rest)
	strings.write_string(&b, "</ListBucketResult>")
	return strings.to_string(b)
}

@(private = "file")
decoded_length :: proc(body: string) -> (n: int, ok: bool) {
	page, out := s3xml.parse_list_objects_v2(200, body)
	defer s3xml.destroy_outcome(&out)
	defer s3xml.destroy_list_objects_v2(&page)
	return len(page.backing), out.kind == .Success
}

// page_text lists the next objects and prefixes. Its decoded text and its length are exactly
// the units of the page; the name and a comment fill them up.
page_text :: proc(s: ^Server, p: Page) -> (body: string, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	more := p.more && s.mutation != .Always_Last
	fmt.sbprintf(&b, "<MaxKeys>1000</MaxKeys><IsTruncated>%v</IsTruncated>", more)
	tok := p.tok
	if tok != 0 && s.mutation == .Wrong_Token { tok = tok % MAX_USED + 1 }
	if tok != 0 { fmt.sbprintf(&b, "<NextContinuationToken>%s</NextContinuationToken>", TOKENS[tok].xml) }
	k, first := listed(s.given, true), listed(s.given, false)
	if s.given.n + p.objects + p.prefixes > MAX_LISTED { return "", false }
	for i in 1 ..= p.objects {
		s.given.at[s.given.n] = k + i
		s.given.n += 1
		key := k + (p.objects + 1 - i if s.mutation == .Backwards else i)
		fmt.sbprintf(&b, `<Contents><Key>documents/h/k%d</Key><LastModified>%s</LastModified><ETag>"v%d"</ETag><Size>%d</Size></Contents>`, key, DATE, key, key)
	}
	for i in 1 ..= p.prefixes {
		s.given.at[s.given.n] = -(first + i)
		s.given.n += 1
		if s.mutation == .Lost_Prefix { continue }
		fmt.sbprintf(&b, "<CommonPrefixes><Prefix>documents/h/p%d/</Prefix></CommonPrefixes>", first + i)
	}
	rest := strings.to_string(b)
	used := decoded_length(document(1, 0, rest)) or_return
	name := p.text * UNIT - used + 1
	fill := p.size * UNIT - len(document(name, 0, rest))
	if name < 1 || fill < 0 { return "", false }
	body = document(name, fill, rest)
	n := decoded_length(body) or_return
	return body, n == p.text * UNIT && len(body) == p.size * UNIT
}

check_request :: proc(s: ^Server, req: http.Request) {
	row := s.rows[s.at]
	if row.phase == "done" { miss(s, "sends") }
	if req.method != .GET { miss(s, "request") }
	token, query := "", req.uri
	for part in strings.split_iterator(&query, "&") {
		if strings.has_prefix(part, "continuation-token=") { token = part }
	}
	want, middle := "", ""
	if row.used.n > 0 {
		want = fmt.tprintf("continuation-token=%s", TOKENS[row.used.at[row.used.n - 1]].query)
		middle = fmt.tprintf("&%s", want)
	}
	if token != want { miss(s, "token") }
	if req.uri != fmt.tprintf("%s%s%s", URI_HEAD, middle, URI_TAIL) { miss(s, "request") }
	// Whatever comes next, the client must be ready to read exactly the room that is left.
	head := http.Head{status = 200}
	probe := req.decide(req.user, &head)
	if probe.action != .Memory || probe.limit != u64(row.room * UNIT) { miss(s, "room") }
}

// stop ends the call with a failure that the client never repeats.
stop :: proc() -> (http.Response, http.Failure) {
	return {}, {err = .Tls_Validation, phase = .Handshake}
}

transport :: proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
	s := (^Server)(user) // lifetime: owned by replay_list, which makes the only call
	s.sends += 1
	check_request(s, req)
	if s.field != "" { return stop() }
	if s.at + 1 >= len(s.rows) {
		s.ending = true
		return stop()
	}
	s.at += 1
	row := s.rows[s.at]
	before := s.given
	status, body := 200, "<ListBucketResult><Name>cut" // "garbage"
	switch {
	case row.act == "page":
		ok: bool
		if body, ok = page_text(s, row.page); !ok {
			s.broken = true
			return stop()
		}
	case row.why == "gone":
		status, body = 404, "<Error><Code>NoSuchBucket</Code></Error>"
	}
	head := http.Head{status = status}
	decision := req.decide(req.user, &head)
	if u64(len(body)) > decision.limit && s.mutation != .Limit_Ignored {
		s.given = before // the client never saw this page
		return {}, {err = .Limit, phase = .Body, status = status}
	}
	kept, err := make([]u8, len(body), allocator)
	if err != nil { return {}, {err = .Allocation, phase = .Body, status = status} }
	copy(kept, body)
	return {head = head, body = kept, count = u64(len(kept)), allocator = allocator}, {}
}
