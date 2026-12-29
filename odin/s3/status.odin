package s3

import "retry"

// Status mapping, retry policy and backoff (design.md "Results, errors and
// retry"). All procedures are pure. The policy itself is the proved package
// ./retry; the procedures here convert statuses, codes and counters for it.

// is_success_status reports completed 2xx responses.
is_success_status :: proc "contextless" (status: int) -> bool {
	return status >= 200 && status <= 299
}

is_bucket_level :: proc "contextless" (op: Operation) -> bool {
	#partial switch op {
	case .Head_Bucket, .List_Objects, .Delete_Objects, .Create_Bucket, .Delete_Bucket:
		return true
	}
	return false // List_Buckets names no bucket
}

// map_status converts a failed final status into a typed error. `code` is the
// validated S3 error code from XML, or "" when no document was available.
// 2xx and 304 must be handled by the caller first, but 304 is mapped here too
// so the table is total.
map_status :: proc "contextless" (op: Operation, status: int, code: string) -> Error {
	switch {
	case status == 304:
		return .Not_Modified
	case status >= 300 && status <= 399:
		return .Redirect_Refused
	case status == 401 || status == 403:
		return .Access_Denied
	case status == 404:
		if code == "NoSuchBucket" || is_bucket_level(op) { return .Not_Found_Bucket }
		if op == .List_Buckets { return .Http_Error } // neither a bucket nor an object was asked for
		return .Not_Found_Object
	case status == 412:
		return .Precondition_Failed
	case status == 416:
		return .Invalid_Range
	case status == 408 || status == 429 || (status >= 500 && status <= 599):
		return .Unavailable
	}
	return .Http_Error
}

// code_error is the error of an S3 code that came inside a 200, where no status
// tells: an error document, or one key of a batch. "" is a code that is not usable.
code_error :: proc "contextless" (code: string) -> Error {
	switch code {
	case "AccessDenied":
		return .Access_Denied
	case "NoSuchKey":
		return .Not_Found_Object
	case "NoSuchBucket":
		return .Not_Found_Bucket
	case "PreconditionFailed":
		return .Precondition_Failed
	}
	return .Unavailable if retryable_code(code) else .Http_Error
}

// fallback_code is the Rust fallback code when no error document is usable.
fallback_code :: proc "contextless" (op: Operation, status: int) -> string {
	switch {
	case status == 304:
		return "NotModified"
	case status == 403:
		return "AccessDenied"
	case status == 404:
		if op == .List_Buckets { return "UnknownError" }
		return is_bucket_level(op) ? "NoSuchBucket" : "NoSuchKey"
	case status == 412:
		return "PreconditionFailed"
	}
	return "UnknownError"
}

// retryable_code lists the S3 codes that may be retried on any status.
retryable_code :: proc "contextless" (code: string) -> bool {
	switch code {
	case "InternalError", "SlowDown", "ServiceUnavailable", "RequestTimeout", "Throttling", "ThrottlingException":
		return true
	}
	return false
}

retryable_status :: proc "contextless" (status: int) -> bool {
	context = {}
	return retry.transient_status(status_u32(status))
}

// Attempt_Failure classifies how one attempt ended for the retry decision:
// Transport, Status, Trust or Local.
Attempt_Failure :: retry.Kind

// should_retry is the pure retry predicate. `remaining` is the number of
// retries still available. Replayable inputs only; 304, 412, redirects, TLS
// validation, policy, local limit and validation failures are never retried.
should_retry :: proc "contextless" (
	kind: Attempt_Failure,
	status: int,
	code: string,
	replayable: bool,
	remaining: int,
) -> bool {
	context = {}
	return retry.again(kind, status_u32(status), retryable_code(code), replayable, count_u64(remaining))
}

// backoff_ms is 50 ms * 2^min(retry_index, 6).
backoff_ms :: proc "contextless" (retry_index: int) -> u64 {
	context = {}
	return retry.wait_ms(count_u64(retry_index))
}

@(private)
count_u64 :: proc "contextless" (n: int) -> u64 {
	return u64(n) if n > 0 else 0
}

// Retry_Budget owns one request's retry accounting.
Retry_Budget :: struct {
	total:     int, // retries allowed after the first attempt
	remaining: int,
	used:      int,
}

retry_budget_init :: proc "contextless" (retries: int) -> Retry_Budget {
	n := retries < 0 ? DEFAULT_RETRIES : retries
	return Retry_Budget{total = n, remaining = n}
}

// retry_take decrements the remaining count before a repeat and returns the
// zero-based retry index used for backoff.
retry_take :: proc "contextless" (b: ^Retry_Budget) -> (index: int, ok: bool) {
	if b.remaining <= 0 { return 0, false }
	index = b.used
	b.remaining -= 1
	b.used += 1
	return index, true
}

// retry_next charges one repeat when the policy allows it and returns the wait
// before it. A refusal changes nothing.
@(private)
retry_next :: proc(
	b: ^Retry_Budget,
	kind: Attempt_Failure,
	status: int,
	code: string,
	replayable: bool,
) -> (wait: u64, repeat: bool) {
	rb := retry.Budget{left = count_u64(b.remaining), used = count_u64(b.used)}
	wait = retry.next(&rb, kind, status_u32(status), retryable_code(code), replayable)
	if wait == 0 { return 0, false }
	// Both fit: left went down, and used + left is still the total of an int budget.
	b.remaining = int(rb.left)
	b.used = int(rb.used)
	return wait, true
}

// max_exchanges is pages * (retries + 1) with overflow reported as false.
max_exchanges :: proc "contextless" (pages, retries: u64) -> (n: u64, ok: bool) {
	if retries == max(u64) { return 0, false }
	per := retries + 1
	if pages != 0 && per > max(u64) / pages { return 0, false }
	return pages * per, true
}
