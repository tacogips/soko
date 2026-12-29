// Package batch decides what an answer that lists many keys says about one of them, and about
// the whole request. It never sees a key: the caller compares the names and tells it, in any
// order, every entry of the answer that names the key.
package batch

// Entry is one element of the answer: <Deleted> or <Error>.
Entry :: enum u8 {
	Deleted,
	Error,
}

// Verdict is what the answer says about one requested key.
Verdict :: enum u8 {
	Unanswered, // no entry names it
	Deleted, // named, and only as deleted
	Failed, // named, and only as an error
	Contradiction, // named as both
}

// Whole is what the answer says about the request.
Whole :: enum u8 {
	Done, // every key is deleted
	Unclear, // no key failed, but not every key is known to be deleted
	Failed,
}

hear :: proc(v: Verdict, e: Entry) -> Verdict {
	switch v {
	case .Unanswered:
		if e == .Deleted { return .Deleted }
		return .Failed
	case .Deleted:
		if e == .Deleted { return .Deleted }
	case .Failed:
		if e == .Error { return .Failed }
	case .Contradiction:
	}
	return .Contradiction
}

join :: proc(w: Whole, v: Verdict) -> Whole {
	if w == .Failed || v == .Failed { return .Failed }
	if v != .Deleted { return .Unclear }
	return w
}
