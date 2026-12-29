package s3

import "../../vendor/odin-http-client/odin/http"
import "effect"

// What a failed write may have done. The rule itself is the proved package ./effect;
// this file translates transport failures and HTTP answers into its evidence.

Write_Effect :: effect.Effect // None, Unknown, Committed

@(private)
is_write :: proc "contextless" (op: Operation) -> bool {
	switch op {
	case .Put_Object, .Delete_Object, .Copy_Object, .Delete_Objects, .Create_Bucket, .Delete_Bucket:
		return true
	case .Head_Bucket, .Head_Object, .Get_Object, .List_Objects, .List_Buckets:
	}
	return false
}

// request_sent is false only when no byte of the request can have reached the server. A
// failed send counts as sent: its last write may have arrived.
@(private)
request_sent :: proc "contextless" (hf: http.Failure) -> bool {
	switch hf.phase {
	case .Dial, .Handshake:
		return false
	case .Validate:
		// The zero phase with a network error comes from a custom transport that did not
		// report one, so nothing is known.
		#partial switch hf.err {
		case .Invalid_Input, .Policy_Denied, .Limit, .File_Io, .Allocation:
			return false
		}
	case .Send, .Head, .Body, .Done:
	}
	return true
}

@(private)
status_u32 :: proc "contextless" (status: int) -> u32 {
	return u32(status) if status >= 0 && status <= 999 else 0
}

// body_decides: a 2xx status alone does not say that the work was done, so a cut 200 proves nothing.
@(private)
reply_of_failure :: proc(hf: http.Failure, body_decides := false) -> effect.Reply {
	if body_decides { return effect.judge_body(request_sent(hf), status_u32(hf.status), false, false, .Nothing) }
	return effect.judge(request_sent(hf), status_u32(hf.status), false, false)
}

// An answer that the retry policy would repeat decides nothing, also when no retry is left:
// "internal error" says that the server failed, not that it did nothing.
@(private)
reply_of_status :: proc(status: int, code: string) -> effect.Reply {
	return effect.judge(true, status_u32(status), true, retryable_status(status) || retryable_code(code))
}

@(private)
add_reply :: proc(info: ^Run_Info, op: Operation, reply: effect.Reply) {
	if !is_write(op) { return }
	info.before = info.effect
	info.effect = effect.add(info.effect, reply)
}

// fail_after_write reports a local failure that follows an accepted write.
@(private)
fail_after_write :: proc(c: ^Client, fail: ^Failure, op: Operation, e: Error, status: int, info: ^Run_Info) -> Error {
	set_fail(c, fail, op, e, status, "", "", info.attempts, info.retries)
	if fail != nil { fail.effect = info.effect }
	return e
}
