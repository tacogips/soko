package http

// Replays Quint ITF traces of specs/http.qnt against the independent pure
// transition function in model.odin. After every step the model state must
// equal the traced state: phase, cap, authorization, counters, ownership.
//
// mise run test:http generates the batch and enables mandatory replay.
// Standalone Odin tests exercise the embedded samples without external files.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

@(private = "file")
itf_int :: proc(v: json.Value) -> (n: int, ok: bool) {
	#partial switch x in v {
	case json.Integer:
		return int(x), true
	case json.Float:
		return int(x), true
	case json.Object:
		if big, has := x["#bigint"]; has {
			if str, is_str := big.(json.String); is_str {
				return strconv.parse_int(string(str), 10)
			}
		}
	}
	return 0, false
}

@(private = "file")
itf_bool :: proc(v: json.Value) -> (b: bool, ok: bool) {
	if x, is_bool := v.(json.Boolean); is_bool { return bool(x), true }
	return false, false
}

@(private = "file")
mop_from_name :: proc(name: string) -> (Mop, bool) {
	for m in Mop {
		if fmt.tprintf("%v", m) == name { return m, true }
	}
	return {}, false
}

@(private = "file")
itf_decode :: proc(rec: json.Object) -> (s: Mstate, ok: bool) {
	pobj, is_obj := rec["phase"].(json.Object)
	if !is_obj { return s, false }
	tag, is_str := pobj["tag"].(json.String)
	if !is_str { return s, false }
	found := false
	for p in Mphase {
		if fmt.tprintf("%v", p) == string(tag) {
			s.phase = p
			found = true
		}
	}
	if !found { return s, false }
	ints := [?]struct {
		name: string,
		dst:  ^int,
	}{
		{"cap", &s.cap}, {"attempts", &s.attempts}, {"interim", &s.interim}, {"remaining", &s.remaining},
		{"committed", &s.committed}, {"trailers", &s.trailers}, {"opened", &s.opened}, {"closed", &s.closed},
	}
	for f in ints {
		n, nok := itf_int(rec[f.name])
		if !nok { return s, false }
		f.dst^ = n
	}
	bools := [?]struct {
		name: string,
		dst:  ^bool,
	}{
		{"authorized", &s.authorized}, {"tls", &s.tls}, {"sent", &s.sent}, {"bodyless", &s.bodyless},
		{"chunked", &s.chunked}, {"finalChunk", &s.finalChunk}, {"accepted", &s.accepted},
		{"delivered", &s.delivered}, {"sock", &s.sock},
	}
	for f in bools {
		b, bok := itf_bool(rec[f.name])
		if !bok { return s, false }
		f.dst^ = b
	}
	return s, true
}

// Replays one ITF document. Returns the number of states compared.
@(private = "file")
replay_itf :: proc(t: ^testing.T, data: []u8, label: string) -> int {
	root, perr := json.parse(data, parse_integers = true)
	if perr != .None {
		testing.expect(t, false, fmt.tprintf("%s: unparsable ITF %v", label, perr))
		return 0
	}
	defer json.destroy_value(root)
	doc, is_doc := root.(json.Object)
	if !is_doc {
		testing.expect(t, false, "ITF root is not an object")
		return 0
	}
	states, has_states := doc["states"].(json.Array)
	if !has_states {
		testing.expect(t, false, "ITF has no states")
		return 0
	}
	model: Mstate
	checked := 0
	for st, i in states {
		so, is_obj := st.(json.Object)
		op_name, op_ok := so["op"].(json.String)
		arg, arg_ok := itf_int(so["arg"])
		flag, flag_ok := itf_bool(so["flag"])
		rec, rec_ok := so["s"].(json.Object)
		if !is_obj || !op_ok || !rec_ok || !arg_ok || !flag_ok {
			testing.expect(t, false, fmt.tprintf("%s: malformed state %d", label, i))
			return checked
		}
		got, dok := itf_decode(rec)
		testing.expect(t, dok, fmt.tprintf("%s: undecodable state %d", label, i))
		if !dok { return checked }
		if i == 0 {
			testing.expect_value(t, string(op_name), "init")
			model = Mstate{cap = arg}
		} else {
			mop, known := mop_from_name(string(op_name))
			testing.expect(t, known, fmt.tprintf("%s: unknown op %s", label, op_name))
			if !known { return checked }
			next, stepped := m_step(model, mop, arg, flag)
			testing.expect(t, stepped, fmt.tprintf("%s: model refuses %s at step %d", label, op_name, i))
			if !stepped { return checked }
			model = next
		}
		same := model == got
		testing.expect(t, same, fmt.tprintf("%s: step %d (%s) diverged\n model %v\n trace %v", label, i, op_name, model, got))
		if !same { return checked }
		checked += 1
	}
	return checked
}

// ----------------------------------------------------------- sample trace --

Itf_Step :: struct {
	op:   Mop,
	arg:  int,
	flag: bool,
}

@(private = "file")
render_state :: proc(b: ^strings.Builder, s: Mstate, op: string, arg: int, flag: bool, index: int) {
	big :: proc(n: int) -> string {
		return fmt.tprintf("{{\"#bigint\":\"%d\"}}", n)
	}
	// Escape JSON braces in Odin format strings.
	fmt.sbprintf(b, "{{\"#meta\":{{\"index\":%d}},\"s\":{{", index)
	fmt.sbprintf(b, "\"phase\":{{\"tag\":\"%v\",\"value\":{{\"#tup\":[]}}}},", s.phase)
	fmt.sbprintf(b, "\"cap\":%s,\"attempts\":%s,\"interim\":%s,", big(s.cap), big(s.attempts), big(s.interim))
	fmt.sbprintf(b, "\"remaining\":%s,\"committed\":%s,\"trailers\":%s,", big(s.remaining), big(s.committed), big(s.trailers))
	fmt.sbprintf(b, "\"opened\":%s,\"closed\":%s,", big(s.opened), big(s.closed))
	fmt.sbprintf(b, "\"authorized\":%t,\"tls\":%t,\"sent\":%t,\"bodyless\":%t,", s.authorized, s.tls, s.sent, s.bodyless)
	fmt.sbprintf(b, "\"chunked\":%t,\"finalChunk\":%t,\"accepted\":%t,", s.chunked, s.finalChunk, s.accepted)
	fmt.sbprintf(b, "\"delivered\":%t,\"sock\":%t}},", s.delivered, s.sock)
	fmt.sbprintf(b, "\"op\":\"%s\",\"arg\":%s,\"flag\":%t}}", op, big(arg), flag)
}

// Renders an ITF document for `cap` and the given steps. Independent of the
// replay path: it only serializes the states m_step produces.
@(private = "file")
render_itf :: proc(cap: int, steps: []Itf_Step) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\"#meta\":{\"format\":\"ITF\"},\"vars\":[\"s\",\"op\",\"arg\",\"flag\"],\"states\":[")
	model := Mstate{cap = cap}
	render_state(&b, model, "init", cap, false, 0)
	for st, i in steps {
		next, ok := m_step(model, st.op, st.arg, st.flag)
		if !ok { break }
		model = next
		strings.write_string(&b, ",")
		render_state(&b, model, fmt.tprintf("%v", st.op), st.arg, st.flag, i + 1)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(test)
test_itf_replay_sample_traces :: proc(t: ^testing.T) {
	chunked := []Itf_Step{
		{.Validate_Ok, 0, false}, {.Dial_Plain_Loopback, 0, false}, {.Send_Done, 0, false}, {.Interim, 0, false},
		{.Final_Head_Chunked, 0, false}, {.Accept, 0, false}, {.Chunk_Size_Line, 2, false}, {.Body_Bytes, 2, false},
		{.Chunk_Crlf, 0, false}, {.Chunk_Size_Line, 0, false}, {.Trailer_Field, 0, false}, {.Trailer_End, 0, false},
	}
	json_text := render_itf(2, chunked)
	testing.expect_value(t, replay_itf(t, transmute([]u8)json_text, "chunked"), len(chunked) + 1)

	tls_timeout := []Itf_Step{{.Validate_Ok, 0, false}, {.Dial_Tls, 0, false}, {.Trust_Ok, 0, false}, {.Send_Done, 0, false}, {.Timeout, 0, false}}
	json2 := render_itf(0, tls_timeout)
	testing.expect_value(t, replay_itf(t, transmute([]u8)json2, "tls-timeout"), len(tls_timeout) + 1)
}

@(test)
test_itf_replay_generated :: proc(t: ^testing.T) {
	trace_count := #config(HTTP_ITF_COUNT, 0)
	for i in 0 ..< trace_count {
		path := fmt.tprintf(".raven/http/trace-%d.itf.json", i)
		data, err := os.read_entire_file(path, context.allocator)
		if !testing.expect(t, err == nil, path) {return}
		defer delete(data)
		testing.expect(t, replay_itf(t, data, path) > 1)
	}
}
