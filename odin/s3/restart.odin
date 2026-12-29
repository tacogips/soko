package s3

// Downloads that begin again when the object was replaced. A round is a whole download: HEAD,
// range, limits, a new stage, GETs with If-Match, checks and rename. Only the budget goes from
// one round to the next. The rule that allows a round is `restart` of the proved package ./retry.
// ./replay_restart runs traces of specs/restart.qnt through this code.

import "retry"

MAX_DOWNLOAD_RESTARTS :: 100

@(private)
restarts_ok :: proc "contextless" (n: int) -> bool { return n >= 0 && n <= MAX_DOWNLOAD_RESTARTS }

// Rounds belongs to one call that may begin again. `last` is the failure of the last round. The
// decision needs it even if the caller asked for no details.
@(private = "file")
Rounds :: struct {
	budget: retry.Budget,
	last:   Failure, // owned until rounds_fail or rounds_done
}

@(private = "file")
rounds_begin :: proc(restarts: int) -> Rounds { return {budget = {left = u64(restarts)}} }

// rounds_next charges and allows a new round. Only an answer to a GET says that the object is not
// the one of the HEAD any more. cleanup_failed is final once the round has returned.
@(private = "file")
rounds_next :: proc(r: ^Rounds) -> bool {
	changed := r.last.err == .Precondition_Failed && r.last.operation == .Get_Object
	if !retry.restart(&r.budget, changed, !r.last.cleanup_failed) { return false }
	failure_destroy(&r.last)
	return true
}

// rounds_done ends a successful call and returns the number of restarts.
@(private = "file")
rounds_done :: proc(r: ^Rounds) -> int {
	failure_destroy(&r.last)
	return int(r.budget.used) // at most MAX_DOWNLOAD_RESTARTS
}

// rounds_fail moves the failure of the last round to the caller, or releases it.
@(private = "file")
rounds_fail :: proc(r: ^Rounds, fail: ^Failure) -> Error {
	e := r.last.err
	if fail == nil {
		failure_destroy(&r.last)
		return e
	}
	failure_destroy(fail)
	fail^ = r.last
	r.last = {}
	fail.restarts = int(r.budget.used) // at most MAX_DOWNLOAD_RESTARTS
	return e
}

// download_file fetches an object, or the bytes of opts.range, into a private stage and renames it
// over dest. If the object changes meanwhile, the call begins again up to opts.restarts times.
download_file :: proc(
	c: ^Client,
	bucket, key, dest: string,
	opts: Download_Options = {},
	fail: ^Failure = nil,
) -> (res: Download_Result, err: Error) {
	if e := authorize(c, .Get_Object, fail); e != .None { return {}, e }
	// Local validation first: a bad option or destination never reaches the network and
	// creates no stage.
	if spec, ok := opts.range.?; ok {
		if e := validate_range_spec(spec); e != .None { return {}, set_fail(c, fail, .Get_Object, e, 0, "", "", 0) }
	}
	if !valid_dest(dest) || !restarts_ok(opts.restarts) {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Input, 0, "", "", 0)
	}
	if v, ok := opts.if_none_match.?; ok && !condition_ok(v) {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Header, 0, "", "", 0)
	}
	if opts.restarts == 0 { return download_file_round(c, bucket, key, dest, opts, fail) }

	rounds := rounds_begin(opts.restarts)
	for {
		r, e := download_file_round(c, bucket, key, dest, opts, &rounds.last)
		if e == .None {
			r.restarts = rounds_done(&rounds)
			return r, .None
		}
		if !rounds_next(&rounds) { return {}, rounds_fail(&rounds, fail) }
	}
}

// download_parallel_limits is download_file_parallel with a smaller least part for the tests.
@(private)
download_parallel_limits :: proc(
	c: ^Client, bucket, key, dest: string, opts: Parallel_Options, min_part: u64, fail: ^Failure,
) -> (Parallel_Result, Error) {
	if e := authorize(c, .Get_Object, fail); e != .None { return {}, e }
	o, oe := resolve_parallel_options(opts, min_part)
	if oe != .None || !valid_dest(dest) {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Input, 0, "", "", 0)
	}
	if condition, has := o.if_none_match.?; has && !condition_ok(condition) {
		return {}, set_fail(c, fail, .Get_Object, .Invalid_Header, 0, "", "", 0)
	}
	meter := Meter{call = o.progress, user = o.progress_user}
	kept := false // the files of `resume` hold parts of this call
	if o.restarts == 0 {
		r, e := download_parallel_round(c, bucket, key, dest, &o, fail, &kept, &meter)
		if e != .None && fail != nil { fail.resumable = kept }
		return r, e
	}

	rounds := rounds_begin(o.restarts)
	for {
		r, e := download_parallel_round(c, bucket, key, dest, &o, &rounds.last, &kept, &meter)
		if e == .None {
			r.restarts = rounds_done(&rounds)
			// The last round did not take the files of an earlier one, because the object is empty now.
			if kept && !r.leftover {
				gone, _ := resume_discard(dest, c.allocator)
				r.leftover = gone == .Failed
			}
			return r, .None
		}
		if !rounds_next(&rounds) {
			e = rounds_fail(&rounds, fail)
			if fail != nil { fail.resumable = kept }
			return {}, e
		}
	}
}
