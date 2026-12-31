package s3

import "core:time"
import "../../vendor/odin-http-client/odin/http"

// One signal for every request of a client or of one operation. Any thread may request it. It stays
// requested, so the next operation needs a new one.

Cancel :: http.Cancel
cancel_request :: http.cancel_request
cancel_requested :: http.cancel_requested

// ABORT_LIMIT bounds the request that removes the parts of an upload that was or can be cancelled.
ABORT_LIMIT :: 5 * time.Second

@(private)
CANCEL_SLICE_MS :: u64(10)

// client_with_cancel gives a view of c whose requests end when `cancel` is requested. It replaces a
// signal that c has; nil takes it away. The view owns nothing: client_destroy only clears it.
// lifetime: c and cancel outlive every call that is made with the view, and a Reader opened with it.
client_with_cancel :: proc(c: ^Client, cancel: ^Cancel) -> Client {
	view := c^
	view.cancel, view.borrowed = cancel, true
	return view
}

// request_signal is what ends the request: its own signal, or that of the client.
// lifetime: the signal's owner keeps it through the exchange.
@(private)
request_signal :: proc "contextless" (c: ^Client, s: ^Request_Spec) -> ^Cancel {
	return s.cancel if s.cancel != nil else c.cancel
}

// was_cut says that the signal ended the exchange. A stream callback that stops gives the same
// error, but without the signal.
// lifetime: the exchange borrows the signal from the caller or the joined group.
@(private)
was_cut :: proc "contextless" (hf: http.Failure, signal: ^Cancel) -> bool {
	return hf.err == .Cancelled && cancel_requested(signal)
}

// run_cancelled reports a request that the signal ended or that was not sent because of it.
@(private)
run_cancelled :: proc(c: ^Client, s: ^Request_Spec, fail: ^Failure, status, attempts, retries: int) -> Error {
	e := set_fail(c, fail, s.op, .Invalid_Input, status, "", "", attempts, retries)
	if fail != nil { fail.cancelled = true }
	return e
}

// client_sleep waits before a repeat. Only a client with a signal waits in slices, because a sleep
// hook sees them. Workers observe their own signal after the coordinator records cancellation.
// lifetime: c and the signal's owner live through the wait.
@(private)
client_sleep :: proc(c: ^Client, ms: u64, signal: ^Cancel) {
	if c.cancel == nil {
		do_sleep(c, ms)
		return
	}
	for left := ms; left > 0 && !cancel_requested(signal); {
		part := min(left, CANCEL_SLICE_MS)
		do_sleep(c, part)
		left -= part
	}
}
