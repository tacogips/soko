package s3xml

import "core:mem"
import "../decimal"

// Bounded, non-recursive XML scanner producing a flat node arena.
//
// Scratch is bounded by: input length (text buffer, reserved once, entity
// decoding never expands), MAX_NODES node records, MAX_DEPTH frames, and
// MAX_NS_BINDINGS bindings. Every loop iteration consumes at least one byte or
// returns. DTDs, entity declarations and external data are rejected, never
// resolved.

@(private)
NONE :: -1

@(private)
XML_NS_URI :: "http://www.w3.org/XML/1998/namespace"

Node :: struct {
	parent:      int,
	first_child: int,
	last_child:  int,
	next:        int,
	name_off:    int, // local name span in Document.input
	name_len:    int,
	text_off:    int, // decoded text span in Document.text (leaf text only)
	text_len:    int,
	in_ns:       bool, // expanded namespace equals the root's
	skip:        bool, // foreign subtree: text is not stored
	mixed:       bool, // container holds non-whitespace character data
}

// Document is the validated tree. `input` is borrowed; `text` and `nodes`
// are owned scratch released by document_destroy.
Document :: struct {
	input:    []u8,
	nodes:    [dynamic]Node,
	text:     [dynamic]u8,
	root_uri: [dynamic]u8,
	verdict:  Verdict,
}

document_destroy :: proc(d: ^Document) {
	delete(d.nodes)
	delete(d.text)
	delete(d.root_uri)
	d^ = {}
}

@(private)
Frame :: struct {
	node:     int,
	qoff:     int,
	qlen:     int,
	ns_mark:  int,
	uri_mark: int,
}

@(private)
Binding :: struct {
	poff, plen: int, // prefix span in input (plen 0 = default namespace)
	uoff, ulen: int, // URI span in ns_text
}

@(private)
Attr :: struct {
	qoff, qlen: int, // qualified name span in input
	voff, vlen: int, // decoded value span in attr_text
}

@(private)
Parser :: struct {
	in_:       []u8,
	pos:       int,
	m:         Machine,
	doc:       ^Document,
	stack:     [MAX_DEPTH]Frame,
	bindings:  [dynamic]Binding,
	ns_text:   [dynamic]u8,
	attrs:     [MAX_ATTRIBUTES]Attr,
	nattrs:    int,
	attr_text: [dynamic]u8,
}

@(private)
starts :: proc(b: []u8, s: string) -> bool {
	return len(b) >= len(s) && string(b[:len(s)]) == s
}

@(private)
is_name_start :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == ':' || b >= 0x80
}

@(private)
is_name_char :: proc(b: u8) -> bool {
	return is_name_start(b) || (b >= '0' && b <= '9') || b == '-' || b == '.'
}

@(private)
scan_name :: proc(p: ^Parser) -> (off, n: int) {
	off = p.pos
	if p.pos < len(p.in_) && is_name_start(p.in_[p.pos]) {
		p.pos += 1
		for p.pos < len(p.in_) && is_name_char(p.in_[p.pos]) {p.pos += 1}
	}
	return off, p.pos - off
}

@(private)
skip_ws :: proc(p: ^Parser) -> bool {
	start := p.pos
	for p.pos < len(p.in_) && is_xml_ws(p.in_[p.pos]) {p.pos += 1}
	return p.pos > start
}

// split_qname splits "p:l" or "l". At most one colon, both parts nonempty.
@(private)
split_qname :: proc(q: []u8) -> (prefix, local: []u8, ok: bool) {
	colon := -1
	for b, i in q {
		if b == ':' {
			if colon >= 0 {return nil, nil, false}
			colon = i
		}
	}
	if colon < 0 {return nil, q, len(q) > 0}
	if colon == 0 || colon == len(q) - 1 {return nil, nil, false}
	return q[:colon], q[colon + 1:], true
}

// decode_reference decodes one &...; reference starting at in_[pos]=='&'.
@(private)
decode_reference :: proc(in_: []u8, pos: int) -> (r: rune, next: int, ok: bool) {
	i := pos + 1
	if i >= len(in_) {return 0, 0, false}
	if in_[i] == '#' {
		i += 1
		base: u64 = 10
		if i < len(in_) && in_[i] == 'x' {
			base = 16
			i += 1
		}
		digits_start := i
		v: u64 = 0
		for i < len(in_) && in_[i] != ';' {
			d := hex_value(in_[i])
			if d < 0 || u64(d) >= base {return 0, 0, false}
			n := decimal.append_digit(v, u64(d), base, 0x10FFFF)
			if !n.ok {return 0, 0, false}
			v = n.value
			i += 1
		}
		if i == digits_start || i >= len(in_) {return 0, 0, false}
		if !is_xml_char(rune(v)) {return 0, 0, false}
		return rune(v), i + 1, true
	}
	rest := in_[i:]
	switch {
	case starts(rest, "amp;"):
		return '&', i + 4, true
	case starts(rest, "lt;"):
		return '<', i + 3, true
	case starts(rest, "gt;"):
		return '>', i + 3, true
	case starts(rest, "quot;"):
		return '"', i + 5, true
	case starts(rest, "apos;"):
		return '\'', i + 5, true
	}
	return 0, 0, false
}

@(private)
push_bytes :: proc(buf: ^[dynamic]u8, data: []u8) -> Failure {
	if len(data) == 0 {return .None}
	if _, err := append(buf, ..data); err != nil {return .Allocation}
	return .None
}

@(private)
push_scalar :: proc(buf: ^[dynamic]u8, r: rune) -> Failure {
	tmp: [4]u8
	n := encode_scalar(r, &tmp)
	return push_bytes(buf, tmp[:n])
}

@(private)
lookup_ns :: proc(p: ^Parser, prefix: []u8) -> (uri: []u8, ok: bool) {
	#reverse for b in p.bindings {
		if string(p.in_[b.poff:b.poff + b.plen]) == string(prefix) {
			return p.ns_text[b.uoff:b.uoff + b.ulen], true
		}
	}
	if len(prefix) == 0 {return nil, true}
	if string(prefix) == "xml" {
		xml_uri: string = XML_NS_URI
		return transmute([]u8)xml_uri, true
	}
	return nil, false
}

// parse_document validates the whole body and builds the tree. On failure
// nothing is owned by the caller. The limits can only be lowered: they are
// clamped to 0..MAX_DEPTH, the size of Parser.stack, and 0..MAX_NODES.
parse_document :: proc(
	input: []u8,
	allocator: mem.Allocator,
	max_depth := MAX_DEPTH,
	max_nodes := MAX_NODES,
) -> (
	Document,
	Failure,
) {
	if len(input) > MAX_BYTES {return {}, .Limit}
	if !valid_xml_text(input) {return {}, .Malformed}
	doc: Document
	transferred := false
	p: Parser
	p.in_ = input
	p.m = machine_init(clamp(max_depth, 0, MAX_DEPTH), clamp(max_nodes, 0, MAX_NODES))
	p.doc = &doc
	doc.input = input
	defer {
		delete(p.bindings)
		delete(p.ns_text)
		delete(p.attr_text)
		if !transferred {document_destroy(&doc)}
	}
	err: mem.Allocator_Error
	doc.nodes, err = make([dynamic]Node, 0, 8, allocator)
	if err != nil {return {}, .Allocation}
	// Decoded text never exceeds the input size: reserve once.
	doc.text, err = make([dynamic]u8, 0, len(input), allocator)
	if err != nil {return {}, .Allocation}
	doc.root_uri, err = make([dynamic]u8, 0, 0, allocator)
	p.bindings, err = make([dynamic]Binding, 0, 0, allocator)
	p.ns_text, err = make([dynamic]u8, 0, 0, allocator)
	p.attr_text, err = make([dynamic]u8, 0, 0, allocator)

	if starts(input, "<?xml") && len(input) > 5 && is_xml_ws(input[5]) {
		if f := parse_decl(&p); f != .None {return {}, f}
		machine_step(&p.m, .Decl)
	}
	for p.pos < len(input) {
		f: Failure
		if input[p.pos] == '<' {
			f = parse_markup(&p)
		} else {
			f = parse_chardata(&p)
		}
		if f != .None {return {}, f}
	}
	if !machine_step(&p.m, .Eof) {return {}, .Malformed}
	doc.verdict = machine_verdict(&p.m)
	transferred = true
	return doc, .None
}

@(private)
parse_decl :: proc(p: ^Parser) -> Failure {
	p.pos += 5
	have_version, have_enc, have_standalone := false, false, false
	for {
		had_ws := skip_ws(p)
		if starts(p.in_[p.pos:], "?>") {
			p.pos += 2
			break
		}
		if !had_ws || p.pos >= len(p.in_) {return .Malformed}
		noff, nlen := scan_name(p)
		if nlen == 0 {return .Malformed}
		skip_ws(p)
		if p.pos >= len(p.in_) || p.in_[p.pos] != '=' {return .Malformed}
		p.pos += 1
		skip_ws(p)
		if p.pos >= len(p.in_) {return .Malformed}
		q := p.in_[p.pos]
		if q != '"' && q != '\'' {return .Malformed}
		p.pos += 1
		voff := p.pos
		for p.pos < len(p.in_) && p.in_[p.pos] != q {p.pos += 1}
		if p.pos >= len(p.in_) {return .Malformed}
		name := string(p.in_[noff:noff + nlen])
		value := string(p.in_[voff:p.pos])
		p.pos += 1
		switch {
		case name == "version" && !have_version && !have_enc && !have_standalone:
			if value != "1.0" {return .Malformed}
			have_version = true
		case name == "encoding" && have_version && !have_enc && !have_standalone:
			if !ascii_eq_fold(value, "utf-8") {return .Malformed}
			have_enc = true
		case name == "standalone" && have_version && !have_standalone:
			if value != "yes" && value != "no" {return .Malformed}
			have_standalone = true
		case:
			return .Malformed
		}
	}
	if !have_version {return .Malformed}
	return .None
}

@(private)
ascii_eq_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {x += 32}
		if y >= 'A' && y <= 'Z' {y += 32}
		if x != y {return false}
	}
	return true
}

@(private)
find_seq :: proc(b: []u8, from: int, seq: string) -> int {
	for i := from; i + len(seq) <= len(b); i += 1 {
		if string(b[i:i + len(seq)]) == seq {return i}
	}
	return NONE
}

@(private)
step_or_fail :: proc(p: ^Parser, ev: Event, root_error := false) -> Failure {
	if machine_step(&p.m, ev, root_error) {return .None}
	return p.m.limit_hit ? .Limit : .Malformed
}

@(private)
parse_markup :: proc(p: ^Parser) -> Failure {
	rest := p.in_[p.pos:]
	switch {
	case starts(rest, "<!--"):
		// "--" may only appear as the start of the closing "-->".
		j := find_seq(p.in_, p.pos + 4, "--")
		if j == NONE || j + 2 >= len(p.in_) || p.in_[j + 2] != '>' {return .Malformed}
		p.pos = j + 3
		return step_or_fail(p, .Misc)
	case starts(rest, "<![CDATA["):
		i := p.pos + 9
		j := find_seq(p.in_, i, "]]>")
		if j == NONE {return .Malformed}
		if f := step_or_fail(p, .Text_Data); f != .None {return f}
		if f := add_text(p, p.in_[i:j]); f != .None {return f}
		p.pos = j + 3
		return .None
	case starts(rest, "<!"):
		return .Malformed // DOCTYPE, ENTITY, ELEMENT, ATTLIST, ...
	case starts(rest, "<?"):
		p.pos += 2
		_, tlen := scan_name(p)
		if tlen == 0 {return .Malformed}
		target := string(p.in_[p.pos - tlen:p.pos])
		if ascii_eq_fold(target, "xml") {return .Malformed}
		// PI ::= '<?' PITarget (S (Char* - '?>'))? '?>'
		if p.pos >= len(p.in_) || (!is_xml_ws(p.in_[p.pos]) && !starts(p.in_[p.pos:], "?>")) {
			return .Malformed
		}
		j := find_seq(p.in_, p.pos, "?>")
		if j == NONE {return .Malformed}
		p.pos = j + 2
		return step_or_fail(p, .Misc)
	case starts(rest, "</"):
		return parse_end_tag(p)
	}
	return parse_start_tag(p)
}

@(private)
parse_end_tag :: proc(p: ^Parser) -> Failure {
	p.pos += 2
	noff, nlen := scan_name(p)
	skip_ws(p)
	if nlen == 0 || p.pos >= len(p.in_) || p.in_[p.pos] != '>' {return .Malformed}
	p.pos += 1
	ev := Event.End_Mismatch
	if p.m.depth > 0 {
		top := p.stack[p.m.depth - 1]
		if string(p.in_[noff:noff + nlen]) == string(p.in_[top.qoff:top.qoff + top.qlen]) {
			ev = .End_Match
		}
	}
	if f := step_or_fail(p, ev); f != .None {return f}
	// Machine depth already decremented: the closed frame sits at m.depth.
	fr := p.stack[p.m.depth]
	resize(&p.bindings, fr.ns_mark)
	resize(&p.ns_text, fr.uri_mark)
	return .None
}

@(private)
parse_attr_value :: proc(p: ^Parser, quote: u8) -> (voff, vlen: int, f: Failure) {
	voff = len(p.attr_text)
	lit := p.pos
	for {
		if p.pos >= len(p.in_) {return 0, 0, .Malformed}
		c := p.in_[p.pos]
		if c == quote {break}
		if c == '<' {return 0, 0, .Malformed}
		if c == '&' {
			if f = push_bytes(&p.attr_text, p.in_[lit:p.pos]); f != .None {return}
			r, next, ok := decode_reference(p.in_, p.pos)
			if !ok {return 0, 0, .Malformed}
			if f = push_scalar(&p.attr_text, r); f != .None {return}
			p.pos = next
			lit = next
			continue
		}
		p.pos += 1
	}
	if f = push_bytes(&p.attr_text, p.in_[lit:p.pos]); f != .None {return}
	p.pos += 1 // closing quote
	return voff, len(p.attr_text) - voff, .None
}

@(private)
parse_start_tag :: proc(p: ^Parser) -> Failure {
	p.pos += 1
	qoff, qlen := scan_name(p)
	if qlen == 0 {return .Malformed}
	p.nattrs = 0
	clear(&p.attr_text)
	empty := false
	for {
		had_ws := skip_ws(p)
		if p.pos >= len(p.in_) {return .Malformed}
		c := p.in_[p.pos]
		if c == '>' {
			p.pos += 1
			break
		}
		if c == '/' {
			if p.pos + 1 >= len(p.in_) || p.in_[p.pos + 1] != '>' {return .Malformed}
			p.pos += 2
			empty = true
			break
		}
		if !had_ws {return .Malformed}
		if p.nattrs >= MAX_ATTRIBUTES {return .Limit}
		aoff, alen := scan_name(p)
		if alen == 0 {return .Malformed}
		skip_ws(p)
		if p.pos >= len(p.in_) || p.in_[p.pos] != '=' {return .Malformed}
		p.pos += 1
		skip_ws(p)
		if p.pos >= len(p.in_) {return .Malformed}
		q := p.in_[p.pos]
		if q != '"' && q != '\'' {return .Malformed}
		p.pos += 1
		voff, vlen, f := parse_attr_value(p, q)
		if f != .None {return f}
		p.attrs[p.nattrs] = Attr{aoff, alen, voff, vlen}
		p.nattrs += 1
	}
	return open_element(p, qoff, qlen, empty)
}

@(private)
open_element :: proc(p: ^Parser, qoff, qlen: int, empty: bool) -> Failure {
	ns_mark := len(p.bindings)
	uri_mark := len(p.ns_text)
	// 1. namespace declarations of this element.
	for i in 0 ..< p.nattrs {
		a := p.attrs[i]
		q := p.in_[a.qoff:a.qoff + a.qlen]
		b := Binding{}
		switch {
		case string(q) == "xmlns":
		case starts(q, "xmlns:"):
			pfx := q[6:]
			if len(pfx) == 0 || string(pfx) == "xmlns" || string(pfx) == "xml" {return .Malformed}
			for c in pfx {if c == ':' {return .Malformed}}
			if a.vlen == 0 {return .Malformed}
			b.poff = a.qoff + 6
			b.plen = len(pfx)
		case:
			continue
		}
		if len(p.bindings) >= MAX_NS_BINDINGS {return .Limit}
		b.uoff = len(p.ns_text)
		b.ulen = a.vlen
		if f := push_bytes(&p.ns_text, p.attr_text[a.voff:a.voff + a.vlen]); f != .None {return f}
		if _, err := append(&p.bindings, b); err != nil {return .Allocation}
	}
	// 2. duplicate attributes (raw and expanded).
	for i in 0 ..< p.nattrs {
		ai := p.attrs[i]
		qi := p.in_[ai.qoff:ai.qoff + ai.qlen]
		pi, li, oki := split_qname(qi)
		if !oki {return .Malformed}
		for j in i + 1 ..< p.nattrs {
			aj := p.attrs[j]
			qj := p.in_[aj.qoff:aj.qoff + aj.qlen]
			if string(qi) == string(qj) {return .Malformed}
			pj, lj, okj := split_qname(qj)
			if !okj {return .Malformed}
			if len(pi) == 0 || len(pj) == 0 || string(li) != string(lj) {continue}
			if string(pi) == "xmlns" || string(pj) == "xmlns" {continue}
			ui, oku1 := lookup_ns(p, pi)
			uj, oku2 := lookup_ns(p, pj)
			if !oku1 || !oku2 {return .Malformed}
			if string(ui) == string(uj) {return .Malformed}
		}
		// Unbound attribute prefix.
		if len(pi) > 0 && string(pi) != "xmlns" {
			if _, ok := lookup_ns(p, pi); !ok {return .Malformed}
		}
	}
	// 3. element expanded name.
	qname := p.in_[qoff:qoff + qlen]
	pfx, local, ok := split_qname(qname)
	if !ok {return .Malformed}
	uri, uok := lookup_ns(p, pfx)
	if !uok {return .Malformed}
	depth_before := p.m.depth
	is_root := depth_before == 0 && p.m.phase == .Prolog
	in_ns := true
	if is_root {
		if f := push_bytes(&p.doc.root_uri, uri); f != .None {return f}
	} else {
		in_ns = string(uri) == string(p.doc.root_uri[:])
	}
	// 4. machine (limits, single root, ordering).
	is_error_root := is_root && string(local) == "Error"
	if f := step_or_fail(p, empty ? .Empty : .Start, is_error_root); f != .None {return f}
	// 5. node record.
	parent := NONE
	if depth_before > 0 {parent = p.stack[depth_before - 1].node}
	if parent != NONE {
		par := &p.doc.nodes[parent]
		if par.first_child == NONE && par.text_len > 0 {
			// Becoming a container: retract the whitespace-or-mixed text.
			if !all_xml_ws(p.doc.text[par.text_off:par.text_off + par.text_len]) {par.mixed = true}
			resize(&p.doc.text, par.text_off)
			par.text_len = 0
		}
	}
	idx := len(p.doc.nodes)
	n := Node {
		parent      = parent,
		first_child = NONE,
		last_child  = NONE,
		next        = NONE,
		name_off    = qoff + qlen - len(local),
		name_len    = len(local),
		text_off    = len(p.doc.text),
		in_ns       = in_ns,
		skip        = !in_ns || (parent != NONE && p.doc.nodes[parent].skip),
	}
	if _, err := append(&p.doc.nodes, n); err != nil {return .Allocation}
	if parent != NONE {
		par := &p.doc.nodes[parent]
		if par.last_child == NONE {
			par.first_child = idx
		} else {
			p.doc.nodes[par.last_child].next = idx
		}
		par.last_child = idx
	}
	if empty {
		resize(&p.bindings, ns_mark)
		resize(&p.ns_text, uri_mark)
	} else {
		p.stack[depth_before] = Frame{idx, qoff, qlen, ns_mark, uri_mark}
	}
	return .None
}

// add_text appends decoded character data to the innermost open element.
@(private)
add_text :: proc(p: ^Parser, data: []u8) -> Failure {
	if len(data) == 0 || p.m.depth == 0 {return .None}
	cur := &p.doc.nodes[p.stack[p.m.depth - 1].node]
	if cur.skip {return .None}
	if cur.first_child != NONE {
		if !all_xml_ws(data) {cur.mixed = true}
		return .None
	}
	if f := push_bytes(&p.doc.text, data); f != .None {return f}
	cur.text_len += len(data)
	return .None
}

@(private)
parse_chardata :: proc(p: ^Parser) -> Failure {
	end := p.pos
	for end < len(p.in_) && p.in_[end] != '<' {end += 1}
	if p.m.depth == 0 {
		ev := all_xml_ws(p.in_[p.pos:end]) ? Event.Text_Ws : Event.Text_Data
		if f := step_or_fail(p, ev); f != .None {return f}
		p.pos = end
		return .None
	}
	if f := step_or_fail(p, .Text_Data); f != .None {return f}
	lit := p.pos
	i := p.pos
	for i < end {
		switch p.in_[i] {
		case '&':
			if f := add_text(p, p.in_[lit:i]); f != .None {return f}
			r, next, ok := decode_reference(p.in_, i)
			if !ok || next > end {return .Malformed}
			tmp: [4]u8
			n := encode_scalar(r, &tmp)
			if f := add_text(p, tmp[:n]); f != .None {return f}
			i = next
			lit = next
		case ']':
			if i + 2 < end && p.in_[i + 1] == ']' && p.in_[i + 2] == '>' {return .Malformed}
			i += 1
		case:
			i += 1
		}
	}
	if f := add_text(p, p.in_[lit:end]); f != .None {return f}
	p.pos = end
	return .None
}
