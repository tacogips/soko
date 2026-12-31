#+build darwin
package s3

import "core:sync"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"

// The requests of an upload in parts (multipart.odin): what is sent, how an answer is read, and
// which event the controller gets for it.

@(private = "file")
digest_of :: proc(b: []u8) -> [64]u8 {
	return sigv4.digest_hex(sigv4.sha256(b))
}

@(private = "file")
part_target :: proc(m: ^Mp, uri: string) -> Target {
	return Target{host = m.base.host, path = m.base.path, uri = uri}
}

// finish_part_ok publishes a copied tag and acknowledges the part.
@(private = "file")
finish_part_ok :: proc(m: ^Mp, s: ^Slot, tag: string, attempts, retries: int) {
	cl := m.cl
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	part := s.part
	if m.tag_bytes + u64(len(tag)) > u64(s3xml.MAX_BYTES) {
		delete(tag, cl.allocator)
		rec_locked(m, .Limit, .Part, part, 200, attempts, retries)
		ctl_apply(&m.ctl, Ctl_Event{op = .Part_Fail, part = part, cause = .Limit})
	} else if ctl_apply(&m.ctl, Ctl_Event{op = .Part_Ack, part = part}) {
		m.tags[part - 1] = tag
		m.tag_bytes += u64(len(tag))
	} else {
		delete(tag, cl.allocator)
		rec_locked(m, .Invalid_Input, .Part, part, 200, attempts, retries)
	}
	s.state = .Free
	sync.cond_broadcast(&m.done)
}

@(private = "file")
finish_part_fail :: proc(m: ^Mp, s: ^Slot, e: Error, cause: Ctl_Cause, status, attempts, retries: int) {
	sync.mutex_lock(&m.mu)
	defer sync.mutex_unlock(&m.mu)
	rec_locked(m, e, .Part, s.part, status, attempts, retries)
	ctl_apply(&m.ctl, Ctl_Event{op = .Part_Fail, part = s.part, cause = cause})
	s.state = .Free
	sync.cond_broadcast(&m.done)
}

// run_part sends one buffered part with the same bytes, session, number and
// digest on every attempt. Each retry is authorized by the controller.
@(private)
run_part :: proc(m: ^Mp, s: ^Slot) {
	cl := m.cl
	body := s.buf[:s.n]
	hex := digest_of(body)
	uri, ue := wire_uri(m.base.uri, s.part, m.ev.id_enc, cl.allocator)
	if ue != .None {
		finish_part_fail(m, s, ue, .Local, 0, 0, 0)
		return
	}
	defer delete(uri, cl.allocator)
	t := part_target(m, uri)
	attempts, retries, status := 0, 0, 0
	signal := &m.cut if m.threaded else cl.cancel // without workers nobody would request cut
	for {
		g := Gate{op = .Put_Object, max_memory = ERROR_BODY_CAP}
		spec := Request_Spec{
			op = .Put_Object, method = .PUT, target = t, source = body,
			digest = string(hex[:]), gate = &g, cancel = signal,
		}
		info: Attempt_Info
		attempts += 1
		resp, e := run_once(cl, &spec, &info)
		status = info.status
		res := Xfer_Result.Rejected
		err := e
		if e == .None {
			status = resp.head.status
			tv, ok := part_tag(as_header_pairs_of(&resp))
			if ok && status == 200 {
				tg, ce := clone_bytes(transmute([]u8)tv, cl.allocator)
				http.response_destroy(&resp)
				if ce == .None {
					finish_part_ok(m, s, tg, attempts, retries)
					return
				}
				err = ce
				res = .Local
			} else {
				http.response_destroy(&resp)
				err = .Invalid_Response
				res = .Rejected
			}
		} else if info.cut {
			if !m.threaded { poll_cancel(m) } // else the coordinator has recorded the cancel before cut
			finish_part_fail(m, s, e, .Local, status, attempts, retries)
			return
		} else {
			res = classify(e, info, .Part)
		}
		if res == .Retryable {
			if ctl_do(m, Ctl_Event{op = .Part_Retry, part = s.part}) {
				retries += 1
				client_sleep(cl, backoff_ms(retries - 1), signal)
				// Only the coordinator may call the cancellation hook; a worker
				// observes cancellation and sibling failures through the
				// controller. Either stops the retry before another PUT.
				if !m.threaded { poll_cancel(m) }
				if failed_now(m) {
					finish_part_fail(m, s, err, .Local, status, attempts, retries)
					return
				}
				continue
			}
			finish_part_fail(m, s, err, .Exhausted, status, attempts, retries)
			return
		}
		cause := Ctl_Cause.Rejected
		if res == .Local { cause = .Local }
		finish_part_fail(m, s, err, cause, status, attempts, retries)
		return
	}
}

@(private = "file")
as_header_pairs_of :: proc(r: ^http.Response) -> []Header_Pair {
	return as_pairs(r.head.fields)
}

// sleep_retry waits before the next attempt of a non-part request.
@(private = "file")
sleep_retry :: proc(m: ^Mp) {
	client_sleep(m.cl, backoff_ms(m.ctl.req_retries - 1), m.cl.cancel)
}

// cut_result is what a request that the signal ended may have done. The outcome is open once a byte
// may have left. classify does not see it: it takes Invalid_Input for a request that was not sent.
@(private = "file")
cut_result :: proc(m: ^Mp, info: ^Attempt_Info) -> Xfer_Result {
	m.cancel_seen = true
	return .Lost if info.reached else .Local
}

@(private = "file")
note_request_failure :: proc(m: ^Mp, e: Error, stage: Upload_Stage, status: int) {
	rec_fail(m, e, stage, 0, status, m.ctl.attempts, m.ctl.req_retries)
}

// commit_headers gives the extra headers of the request that makes the object. The condition is
// always there with create_only, also on a repeat.
@(private = "file")
commit_headers :: proc(m: ^Mp, content_type: bool) -> []sigv4.Header {
	from := 0 if content_type else m.ct_n
	return m.ct[from:m.ct_n + (1 if m.opts.create_only else 0)]
}

// do_single sends the buffered body as one PUT.
@(private)
do_single :: proc(m: ^Mp, body: []u8) {
	cl := m.cl
	m.stage = .Put
	hex := digest_of(body)
	for {
		g := Gate{op = .Put_Object, max_memory = ERROR_BODY_CAP}
		spec := Request_Spec{
			op = .Put_Object, method = .PUT, target = m.base, extra = commit_headers(m, true), source = body,
			digest = string(hex[:]), gate = &g,
		}
		info: Attempt_Info
		resp, e := run_once(cl, &spec, &info)
		res := Xfer_Result.Lost
		err := e
		status := info.status
		if e == .None {
			status = resp.head.status
			p, r, pe := eval_single(cl, &resp)
			http.response_destroy(&resp)
			res = r
			err = pe
			if r == .Ok && pe == .None {
				m.single = p
				m.single.size = u64(len(body))
				m.single.sha256 = hex
			}
		} else {
			res = cut_result(m, &info) if info.cut else classify(e, info, .Single)
			if m.opts.create_only { m.refusal = refusal_of_failure(&info) }
		}
		res, err = refused(m.refusal, res, err)
		if res == .Ok && err != .None {
			// The PUT is proven but its tag could not be retained.
			commit_local(m, err, .Put, status)
			return
		}
		// Cancellation is observed before a retry is authorized.
		if res == .Retryable { poll_cancel(m) }
		ctl_do(m, Ctl_Event{op = .Single_Result, res = res, flag = info.cut})
		sync.mutex_lock(&m.mu)
		again := res == .Retryable && m.ctl.phase == .Single_Put
		sync.mutex_unlock(&m.mu)
		if res != .Ok && !again { note_request_failure(m, err, .Put, status) }
		if res == .Ok { meter_report(&m.meter, m.single.size, m.single.size, m.single.size) }
		if again {
			sleep_retry(m)
			// Cancellation during the backoff stops before the next attempt.
			if poll_cancel(m, true) { return }
			continue
		}
		return
	}
}

// do_create sends CreateMultipartUpload; true when a trustworthy id is armed.
@(private)
do_create :: proc(m: ^Mp) -> bool {
	cl := m.cl
	m.stage = .Create
	uri, ue := wire_uri(m.base.uri, 0, "", cl.allocator)
	if ue != .None {
		ctl_do(m, Ctl_Event{op = .Create_Result, res = .Local})
		rec_fail(m, ue, .Create, 0, 0, 0, 0)
		return false
	}
	defer delete(uri, cl.allocator)
	t := part_target(m, uri)
	for {
		g := Gate{op = .Put_Object, max_memory = min(cl.max_resp, u64(s3xml.MAX_BYTES))}
		spec := Request_Spec{
			op = .Put_Object, method = .POST, target = t, extra = m.ct[:m.ct_n],
			digest = EMPTY_SHA256_HEX, gate = &g,
		}
		info: Attempt_Info
		resp, e := run_once(cl, &spec, &info)
		res := Xfer_Result.Lost
		err := e
		status := info.status
		ev: Create_Evidence
		if e == .None {
			status = resp.head.status
			ev, res, err = eval_create(cl, &resp, m.bucket, m.key, m.base.uri)
			http.response_destroy(&resp)
		} else {
			res = cut_result(m, &info) if info.cut else classify(e, info, .Create)
		}
		if res == .Ok {
			m.ev = ev
			m.have_ev = true
		}
		// Cancellation is observed before a retry is authorized.
		if res == .Retryable { poll_cancel(m) }
		ctl_do(m, Ctl_Event{op = .Create_Result, res = res, flag = info.cut})
		sync.mutex_lock(&m.mu)
		again := res == .Retryable && m.ctl.phase == .Creating
		armed := m.ctl.session == .Armed
		sync.mutex_unlock(&m.mu)
		if res != .Ok && !again { note_request_failure(m, err, .Create, status) }
		if res == .Ok && err != .None {
			// The session exists and is armed, but the upload cannot go on
			// (its longest part target does not fit). Clean up through the
			// controller instead of reporting a no-effect failure.
			local_fail(m, err, .Create, 0, .Limit)
			return false
		}
		if again {
			sleep_retry(m)
			// Cancellation during the backoff stops before the next attempt.
			if poll_cancel(m, true) { return false }
			continue
		}
		return armed && !failed_now(m)
	}
}

// do_complete commits the upload from the ordered, acknowledged tags.
@(private)
do_complete :: proc(m: ^Mp) {
	cl := m.cl
	m.stage = .Complete
	if poll_cancel(m) { return }
	xml, xe := build_complete_xml(cl, m.tags[:m.ctl.issued])
	if xe != .None {
		local_fail(m, xe, .Complete, 0, .Local)
		return
	}
	defer delete(xml, cl.allocator)
	hex := digest_of(xml)
	if !ctl_do(m, Ctl_Event{op = .Begin_Complete}) {
		local_fail(m, .Invalid_Input, .Complete, 0, .Local)
		return
	}
	t := part_target(m, m.ev.abort_uri) // same ?uploadId= form
	for {
		g := Gate{op = .Put_Object, max_memory = min(cl.max_resp, u64(s3xml.MAX_BYTES))}
		spec := Request_Spec{
			op = .Put_Object, method = .POST, target = t, extra = commit_headers(m, false), source = xml,
			digest = string(hex[:]), gate = &g,
		}
		info: Attempt_Info
		resp, e := run_once(cl, &spec, &info)
		res := Xfer_Result.Lost
		err := e
		status := info.status
		if e == .None {
			status = resp.head.status
			ev: Commit_Evidence
			ev, res, err = eval_complete(cl, &resp, m.bucket, m.key)
			http.response_destroy(&resp)
			if res == .Ok && err == .None { m.commit = ev }
			if m.opts.create_only { m.refusal = ev.refusal }
		} else {
			res = cut_result(m, &info) if info.cut else classify(e, info, .Complete)
			if m.opts.create_only { m.refusal = refusal_of_failure(&info) }
		}
		res, err = refused(m.refusal, res, err)
		if res == .Ok && err != .None {
			// The commit is proven but its tag could not be retained: no
			// abort, no rollback claim.
			commit_local(m, err, .Complete, status)
			return
		}
		// A definitive rejection leaves nothing pending: observe cancellation
		// before the retry is authorized.
		if res == .Retryable { poll_cancel(m) }
		ctl_do(m, Ctl_Event{op = .Complete_Result, res = res, flag = info.cut})
		sync.mutex_lock(&m.mu)
		again := res == .Retryable && m.ctl.phase == .Completing
		sync.mutex_unlock(&m.mu)
		if res != .Ok && !again { note_request_failure(m, err, .Complete, status) }
		if again {
			sleep_retry(m)
			// Cancellation during the backoff stops before the next attempt.
			if poll_cancel(m, true) { return }
			continue
		}
		return
	}
}

// do_abort makes the one best-effort signed DELETE of the session. It ignores
// caller cancellation and is never retried.
@(private)
do_abort :: proc(m: ^Mp) {
	cl := m.cl
	m.stage = .Abort
	res := Xfer_Result.Local
	// Cleanup is only for an armed, validated session, and only while the
	// controller is in its abort phase. Anything else records a cleanup
	// failure without sending a mutation.
	sync.mutex_lock(&m.mu)
	armed := m.have_ev && len(m.ev.abort_uri) > 0 && m.ctl.phase == .Aborting && m.ctl.session == .Armed
	sync.mutex_unlock(&m.mu)
	if !armed {
		m.abort_err = .Invalid_Input
		ctl_do(m, Ctl_Event{op = .Abort_Result, res = .Local})
		return
	}
	t := part_target(m, m.ev.abort_uri)
	g := Gate{op = .Put_Object, max_memory = ERROR_BODY_CAP}
	own: Cancel // lifetime: this frame, through the exchange. Nobody requests it: that of the client would stop the abort
	spec := Request_Spec{
		op = .Put_Object, method = .DELETE, target = t, digest = EMPTY_SHA256_HEX, gate = &g,
		cancel = &own, limit = ABORT_LIMIT if m.cancel_seen || cl.cancel != nil else 0,
	}
	info: Attempt_Info
	resp, e := run_once(cl, &spec, &info)
	if e == .None {
		st := resp.head.status
		m.abort_status = st
		if st == 204 || (st == 200 && len(resp.body) == 0) {
			res = .Ok
		} else {
			res = .Lost
			m.abort_err = .Invalid_Response
		}
		http.response_destroy(&resp)
	} else {
		res = classify(e, info, .Abort)
		m.abort_err = e
		m.abort_status = info.status
	}
	ctl_do(m, Ctl_Event{op = .Abort_Result, res = res})
}
