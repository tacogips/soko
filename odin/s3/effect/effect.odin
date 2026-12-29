// Package effect decides what the client may say about the remote object after a write, from
// the evidence of each attempt. It never sees a request: the caller describes how an attempt
// ended (`judge`) and adds it to what is known so far (`add`).
package effect

Effect :: enum u8 {
	None,
	Unknown,
	Committed,
}

Reply :: enum u8 {
	Not_Sent, // no byte of the request left the client
	Refused, // the server answered and did not do it
	Accepted, // the server said that it did it
	Unclear, // the server may have done it
}

// status is 0 when no final response head arrived. complete says that the whole answer was
// read. transient says that the retry policy regards the answer as temporary.
judge :: proc(sent: bool, status: u32, complete: bool, transient: bool) -> Reply {
	if !sent { return .Not_Sent }
	if status >= 200 && status <= 299 { return .Accepted }
	if complete && !transient && status >= 300 && status <= 499 { return .Refused }
	return .Unclear
}

add :: proc(e: Effect, r: Reply) -> Effect {
	if e == .Committed || r == .Accepted { return .Committed }
	if r == .Unclear { return .Unknown }
	return e
}

// Said is what the body of a 2xx answer says, for a request that a server may answer with 200
// before it has done the work.
Said :: enum u8 {
	Nothing, // no document that could be understood
	Done,
	Error,
}

// judge_body is judge for such a request: a 2xx status alone proves nothing.
judge_body :: proc(sent: bool, status: u32, complete: bool, transient: bool, said: Said) -> Reply {
	if !sent || status < 200 || status > 299 { return judge(sent, status, complete, transient) }
	if !complete { return .Unclear }
	switch said {
	case .Done:
		return .Accepted
	case .Error:
		if transient { return .Unclear }
		return .Refused
	case .Nothing:
		return .Unclear
	}
	return .Unclear
}
