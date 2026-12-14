package s3

// Status mapping, retry policy and backoff (design.md "Results, errors and
// retry"). All procedures are pure.

// is_success_status reports completed 2xx responses.
is_success_status :: proc "contextless" (status: int) -> bool {
	return status >= 200 && status <= 299
}

is_bucket_level :: proc "contextless" (op: Operation) -> bool {
	return op == .Head_Bucket || op == .List_Objects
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

// fallback_code is the Rust fallback code when no error document is usable.
fallback_code :: proc "contextless" (op: Operation, status: int) -> string {
	switch {
	case status == 304:
		return "NotModified"
	case status == 403:
		return "AccessDenied"
	case status == 404:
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
	return status == 408 || status == 429 || (status >= 500 && status <= 599)
}

// Attempt_Failure classifies how one attempt ended for the retry decision.
Attempt_Failure :: enum {
	Transport, // reset, truncation, timeout, socket failure
	Status, // a complete HTTP error response
	Trust, // TLS validation or policy refusal
	Local, // validation, limit, I/O or allocation failure
}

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
	if !replayable || remaining <= 0 { return false }
	switch kind {
	case .Trust, .Local:
		return false
	case .Transport:
		return true
	case .Status:
		if status == 304 || status == 412 || (status >= 300 && status <= 399) { return false }
		return retryable_status(status) || retryable_code(code)
	}
	return false
}

// backoff_ms is 50 ms * 2^min(retry_index, 6).
backoff_ms :: proc "contextless" (retry_index: int) -> u64 {
	i := retry_index
	if i < 0 { i = 0 }
	if i > MAX_RETRY_SHIFT { i = MAX_RETRY_SHIFT }
	return u64(BACKOFF_BASE_MS) << u64(i)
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

// max_exchanges is pages * (retries + 1) with overflow reported as false.
max_exchanges :: proc "contextless" (pages, retries: u64) -> (n: u64, ok: bool) {
	if retries == max(u64) { return 0, false }
	per := retries + 1
	if pages != 0 && per > max(u64) / pages { return 0, false }
	return pages * per, true
}
