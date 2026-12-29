package s3

import "../sigv4"
import "effect"

// Create-only uploads (Upload_Options.create_only). The request that makes the object, a PUT or
// the completing POST, carries `If-None-Match: *`. A refusal and what this call may have done are
// two facts: Upload_Failure.refusal and Upload_Failure.effect.

// Upload_Refusal says why the server did not make the object of a create-only upload. It is about
// the last answer only: read `effect` too, because an earlier attempt of the same call may have
// made the object that refused this one.
Upload_Refusal :: enum u8 {
	None,
	Exists, // an object is there
	Conflict, // another write to this key was in progress; nothing says that an object is there
	Unsupported, // the server says that it cannot check the condition
}

@(private)
ONLY_IF_ABSENT :: sigv4.Header{"if-none-match", "*"}

// refusal_of reads a complete answer. The first match wins.
@(private)
refusal_of :: proc(status: int, code: string) -> Upload_Refusal {
	switch {
	case code == "PreconditionFailed" || status == 412:
		return .Exists
	case code == "ConditionalRequestConflict":
		return .Conflict
	case code == "NotImplemented":
		return .Unsupported
	}
	return .None
}

// refusal_of_failure is refusal_of for a failed run_once. Only an answer that was read to its end
// refuses: one that was cut leaves the outcome open.
@(private)
refusal_of_failure :: proc(info: ^Attempt_Info) -> Upload_Refusal {
	if info.kind != .Status { return .None }
	return refusal_of(info.status, string(info.code[:info.code_n]))
}

// refused is what the upload makes of a refusal, whatever classify said: it is never repeated.
@(private)
refused :: proc(refusal: Upload_Refusal, res: Xfer_Result, err: Error) -> (Xfer_Result, Error) {
	switch refusal {
	case .None:
	case .Exists:
		return .Rejected, .Precondition_Failed
	case .Conflict:
		return .Rejected, .Http_Error
	case .Unsupported:
		return .Rejected, .Unsupported
	}
	return res, err
}

// ---------------------------------------------------------------- controller

// ctl_note_write adds the outcome of one committing request to what is known about the object. The
// rule is the proved package ./effect. Without create_only a temporary error still counts as
// "nothing happened", so Ctl.write stays None.
@(private)
ctl_note_write :: proc(c: ^Ctl, res: Xfer_Result) {
	if !c.cfg.create_only { return }
	reply: effect.Reply
	switch res {
	case .Ok: reply = .Accepted
	case .Retryable, .Lost: reply = .Unclear
	case .Rejected: reply = .Refused
	case .Local: reply = .Not_Sent
	}
	c.write = effect.add(c.write, reply)
}

// ctl_write_effect is the effect of a failure that would be reported as `otherwise`.
@(private)
ctl_write_effect :: proc(c: ^Ctl, otherwise: Upload_Effect) -> Upload_Effect {
	return .Commit_Unknown if c.write == .Unknown else otherwise
}

// ctl_ack_bytes counts part i, which is acknowledged now. Every part but the last issued one is
// full, also for a reader, so the bytes issued so far give its length.
@(private)
ctl_ack_bytes :: proc(c: ^Ctl, i: u32) {
	_, n, _ := part_extent(c.bytes, c.cfg.part_size, u64(i))
	c.acked_bytes += n
}

// ctl_write_safe is the part of ctl_safe about these fields.
@(private)
ctl_write_safe :: proc(c: ^Ctl) -> bool {
	if !c.cfg.create_only && c.write != .None { return false }
	if c.failed && c.write == .Unknown && c.effect == .None { return false }
	if c.acked_bytes > c.bytes { return false }
	return c.acked != c.issued || c.acked_bytes == c.bytes
}
