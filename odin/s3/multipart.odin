#+build darwin
package s3

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"
import "../s3xml"
import "../sigv4"

// Bounded multipart upload driver (odin/s3/multipart/design.md). The
// coordinator thread reads the source, hashes it in order and dispatches
// parts; at most `workers` joined threads send parts. Every state change goes
// through the pure controller (multipart_plan.odin) under one mutex. Workers
// own attempt-local gates and responses and only hand back copied tags.

@(private = "file")
Slot_State :: enum u8 {
	Free,
	Ready,
	Running,
}

@(private = "file")
Slot :: struct {
	buf:   []u8,
	n:     int,
	part:  u32,
	state: Slot_State,
}

@(private = "file")
Fail_Rec :: struct {
	set:      bool,
	err:      Error,
	stage:    Upload_Stage,
	part:     u32,
	status:   int,
	attempts: int,
	retries:  int,
}

@(private = "file")
Mp :: struct {
	cl:           ^Client,
	opts:         Upload_Options,
	bucket, key:  string,
	lim:          Plan_Limits,
	base:         Target,
	have_base:    bool,
	ct:           [2]sigv4.Header, // content type, then the condition of a create-only upload
	ct_n:         int,
	refusal:      Upload_Refusal, // coordinator only
	meter:        Meter, // coordinator only
	plan:         Upload_Plan,
	ctl:          Ctl,
	have_ctl:     bool,
	mu:           sync.Mutex,
	work, done:   sync.Cond,
	shutdown:     bool,
	threaded:     bool,
	slots:        []Slot,
	tags:         []string,
	tag_bytes:    u64,
	ev:           Create_Evidence,
	have_ev:      bool,
	rec:          Fail_Rec,
	stage:        Upload_Stage,
	sha:          sha2.Context_256,
	total:        u64,
	fd:           c.int,
	fd_open:      bool,
	is_file:      bool,
	size:         u64,
	reader:       Upload_Reader,
	src_eof:      bool,
	cancel_seen:  bool,
	threads:      [MAX_UPLOAD_CONCURRENCY]^thread.Thread,
	started:      int,
	commit:       Commit_Evidence,
	single:       Put_Result,
	cleanup_fail: bool,
	abort_err:    Error,
	abort_status: int,
}

// ---------------------------------------------------------------- public API

// upload_file uploads one regular file. The file is opened once, sized from
// that handle and never reopened by path.
upload_file :: proc(c_: ^Client, bucket, key, path: string, opts: Upload_Options) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, path, {}, true, opts, PROD_LIMITS)
}

// upload_reader uploads a borrowed reader of unknown length. The reader is
// never closed, seeked or replayed.
upload_reader :: proc(c_: ^Client, bucket, key: string, reader: Upload_Reader, opts: Upload_Options) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, "", reader, false, opts, PROD_LIMITS)
}

// Package-private variants with reduced protocol limits for tests.
@(private = "package")
upload_file_limits :: proc(c_: ^Client, bucket, key, path: string, opts: Upload_Options, lim: Plan_Limits) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, path, {}, true, opts, lim)
}

@(private = "package")
upload_reader_limits :: proc(c_: ^Client, bucket, key: string, reader: Upload_Reader, opts: Upload_Options, lim: Plan_Limits) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, "", reader, false, opts, lim)
}

// ---------------------------------------------------------------- helpers

@(private = "file")
pre_fail :: proc(e: Error) -> Upload_Failure {
	return Upload_Failure{err = e, stage = .Validate}
}

@(private = "file")
rec_locked :: proc(m: ^Mp, e: Error, stage: Upload_Stage, part: u32, status, attempts, retries: int) {
	if m.rec.set { return }
	m.rec = Fail_Rec{set = true, err = e, stage = stage, part = part, status = status, attempts = attempts, retries = retries}
}

@(private = "file")
rec_fail :: proc(m: ^Mp, e: Error, stage: Upload_Stage, part: u32, status, attempts, retries: int) {
	sync.mutex_lock(&m.mu)
	rec_locked(m, e, stage, part, status, attempts, retries)
	sync.mutex_unlock(&m.mu)
}

@(private = "file")
ctl_do :: proc(m: ^Mp, ev: Ctl_Event) -> bool {
	sync.mutex_lock(&m.mu)
	ok := ctl_apply(&m.ctl, ev)
	sync.mutex_unlock(&m.mu)
	return ok
}

// local_fail records the primary cause and moves the controller to its
// failure path (Ready or Parts only).
@(private = "file")
local_fail :: proc(m: ^Mp, e: Error, stage: Upload_Stage, part: u32, cause: Ctl_Cause) {
	sync.mutex_lock(&m.mu)
	rec_locked(m, e, stage, part, 0, 0, 0)
	ctl_apply(&m.ctl, Ctl_Event{op = .Local_Fail, cause = cause})
	sync.mutex_unlock(&m.mu)
}

@(private = "file")
failed_now :: proc(m: ^Mp) -> bool {
	sync.mutex_lock(&m.mu)
	f := m.ctl.failed
	sync.mutex_unlock(&m.mu)
	return f
}

// poll_cancel calls the caller's hook (coordinator thread only) and feeds the
// controller. A true result stays true. `idle` marks a poll made while no
// exchange is pending (after a retry backoff): the controller then stops
// before the next attempt instead of waiting for an exchange result.
@(private = "file")
poll_cancel :: proc(m: ^Mp, idle := false) -> bool {
	if !m.cancel_seen {
		if m.opts.cancel == nil { return false }
		if !m.opts.cancel(m.opts.cancel_user) { return false }
		m.cancel_seen = true
		sync.mutex_lock(&m.mu)
		ctl_apply(&m.ctl, Ctl_Event{op = .Cancel, flag = idle})
		rec_locked(m, .Invalid_Input, m.stage, 0, 0, 0, 0)
		sync.mutex_unlock(&m.mu)
		return true
	}
	if idle {
		// Seen earlier, while an exchange was pending: now it is idle.
		sync.mutex_lock(&m.mu)
		ctl_apply(&m.ctl, Ctl_Event{op = .Cancel, flag = true})
		sync.mutex_unlock(&m.mu)
	}
	return true
}

// commit_local reports a proven commit whose local result could not be
// retained. It overrides any earlier record: the commit is the primary fact
// and the upload is never rolled back or cleaned up.
@(private = "file")
commit_local :: proc(m: ^Mp, e: Error, stage: Upload_Stage, status: int) {
	sync.mutex_lock(&m.mu)
	m.rec = Fail_Rec{set = true, err = e, stage = stage, status = status, attempts = m.ctl.attempts, retries = m.ctl.req_retries}
	ctl_apply(&m.ctl, Ctl_Event{op = .Commit_Local})
	sync.mutex_unlock(&m.mu)
}

// report_acked tells the caller about newly acknowledged parts (coordinator thread only).
@(private = "file")
report_acked :: proc(m: ^Mp) {
	if m.meter.call == nil || !m.have_ctl { return }
	sync.mutex_lock(&m.mu)
	quiet := m.ctl.failed || m.cancel_seen
	done, limit, ended := m.ctl.acked_bytes, m.ctl.bytes, m.ctl.eof_seen
	sync.mutex_unlock(&m.mu)
	if quiet { return }
	total: Maybe(u64)
	if m.is_file {
		limit, total = m.size, m.size
	} else if ended {
		total = limit
	}
	meter_report(&m.meter, done, limit, total) // not under the mutex: the hook is the caller's
}

@(private = "file")
wait_done :: proc(m: ^Mp) {
	// The caller holds m.mu.
	if m.opts.cancel != nil {
		_ = sync.cond_wait_with_timeout(&m.done, &m.mu, 5 * time.Millisecond)
	} else {
		sync.cond_wait(&m.done, &m.mu)
	}
}

// acquire_slot returns a free slot owned by the coordinator, or nil once the
// upload failed.
@(private = "file")
acquire_slot :: proc(m: ^Mp) -> ^Slot {
	for {
		report_acked(m)
		sync.mutex_lock(&m.mu)
		if m.ctl.failed {
			sync.mutex_unlock(&m.mu)
			return nil
		}
		for i in 0 ..< len(m.slots) {
			if m.slots[i].state == .Free {
				s := &m.slots[i]
				sync.mutex_unlock(&m.mu)
				return s
			}
		}
		if !m.threaded {
			sync.mutex_unlock(&m.mu)
			return nil
		}
		wait_done(m)
		sync.mutex_unlock(&m.mu)
		poll_cancel(m)
	}
}

// wait_idle blocks until no part is live.
@(private = "file")
wait_idle :: proc(m: ^Mp) {
	for {
		report_acked(m)
		sync.mutex_lock(&m.mu)
		if m.ctl.in_flight == 0 || !m.threaded {
			sync.mutex_unlock(&m.mu)
			return
		}
		wait_done(m)
		sync.mutex_unlock(&m.mu)
		poll_cancel(m)
	}
}

// ---------------------------------------------------------------- source

@(private = "file")
read_chunk :: proc(m: ^Mp, dst: []u8) -> (n: int, eof: bool, err: Error) {
	if m.src_eof { return 0, true, .None }
	if len(dst) == 0 { return 0, false, .None }
	if m.is_file {
		want := min(len(dst), 1 << 20)
		for {
			r := sys_read(m.fd, raw_data(dst), uint(want))
			if r < 0 {
				if last_errno() == EINTR { continue }
				return 0, false, .File_Io
			}
			if r == 0 { return 0, true, .None }
			return int(r), false, .None
		}
	}
	chunk := dst
	if len(chunk) > READ_SLICE_BYTES { chunk = chunk[:READ_SLICE_BYTES] }
	k, e, re := m.reader.read(m.reader.user, chunk)
	if re != .None { return 0, false, re }
	if k < 0 || k > len(chunk) { return 0, false, .File_Io }
	if k == 0 && !e { return 0, false, .File_Io } // stalled source
	return k, e, .None
}

// fill reads until dst is full or the source ends. Accepted bytes are hashed
// once, in order.
@(private = "file")
fill :: proc(m: ^Mp, dst: []u8) -> (n: int, err: Error) {
	for n < len(dst) && !m.src_eof {
		if poll_cancel(m) { return n, .None }
		k, eof, e := read_chunk(m, dst[n:])
		if e != .None { return n, e }
		if k > 0 {
			sha2.update(&m.sha, dst[n:n + k])
			m.total += u64(k)
			n += k
		}
		if eof { m.src_eof = true }
	}
	return n, .None
}

@(private = "file")
close_src :: proc(m: ^Mp) -> bool {
	if !m.fd_open { return true }
	m.fd_open = false
	return sys_close(m.fd) == 0
}

// ---------------------------------------------------------------- exchanges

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
@(private = "file")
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
	for {
		g := Gate{op = .Put_Object, max_memory = ERROR_BODY_CAP}
		spec := Request_Spec{
			op = .Put_Object, method = .PUT, target = t, source = body,
			digest = string(hex[:]), gate = &g,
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
		} else {
			res = classify(e, info, .Part)
		}
		if res == .Retryable {
			if ctl_do(m, Ctl_Event{op = .Part_Retry, part = s.part}) {
				retries += 1
				client_sleep(cl, backoff_ms(retries - 1))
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

@(private = "file")
worker_main :: proc(data: rawptr) {
	m := (^Mp)(data)
	for {
		sync.mutex_lock(&m.mu)
		var_slot: ^Slot
		for {
			for i in 0 ..< len(m.slots) {
				if m.slots[i].state == .Ready {
					var_slot = &m.slots[i]
					break
				}
			}
			if var_slot != nil || m.shutdown { break }
			sync.cond_wait(&m.work, &m.mu)
		}
		if var_slot == nil {
			sync.mutex_unlock(&m.mu)
			return
		}
		var_slot.state = .Running
		sync.mutex_unlock(&m.mu)
		run_part(m, var_slot)
	}
}

// run_inline sends every ready slot on the coordinator thread (one worker).
@(private = "file")
run_inline :: proc(m: ^Mp) {
	for {
		sync.mutex_lock(&m.mu)
		var_slot: ^Slot
		for i in 0 ..< len(m.slots) {
			if m.slots[i].state == .Ready {
				var_slot = &m.slots[i]
				break
			}
		}
		if var_slot != nil { var_slot.state = .Running }
		sync.mutex_unlock(&m.mu)
		if var_slot == nil { return }
		run_part(m, var_slot)
	}
}

@(private = "file")
dispatch :: proc(m: ^Mp, s: ^Slot, part: u32, n: int, eof, carry_next: bool) -> bool {
	sync.mutex_lock(&m.mu)
	ok := ctl_apply(&m.ctl, Ctl_Event{op = .Dispatch, part = part, n = u64(n), flag = eof, flag2 = carry_next})
	if ok {
		s.part = part
		s.n = n
		s.state = .Ready
		if m.threaded { sync.cond_signal(&m.work) }
	} else {
		rec_locked(m, .Invalid_Input, .Part, part, 0, 0, 0)
		ctl_apply(&m.ctl, Ctl_Event{op = .Local_Fail, cause = .Local})
	}
	sync.mutex_unlock(&m.mu)
	if ok && !m.threaded {
		run_inline(m)
		report_acked(m)
	}
	return ok
}

@(private = "file")
start_workers :: proc(m: ^Mp) -> bool {
	m.threaded = true
	for _ in 0 ..< m.plan.workers {
		th := thread.create_and_start_with_data(m, worker_main)
		if th == nil { break }
		m.threads[m.started] = th
		m.started += 1
	}
	if m.started == 0 {
		m.threaded = false
		return false
	}
	return true
}

@(private = "file")
stop_workers :: proc(m: ^Mp) {
	if m.started == 0 { return }
	sync.mutex_lock(&m.mu)
	m.shutdown = true
	sync.cond_broadcast(&m.work)
	sync.mutex_unlock(&m.mu)
	for i in 0 ..< m.started {
		thread.join(m.threads[i])
		thread.destroy(m.threads[i])
		m.threads[i] = nil
	}
	m.started = 0
	m.threaded = false
}

// sleep_retry waits before the next attempt of a non-part request.
@(private = "file")
sleep_retry :: proc(m: ^Mp) {
	client_sleep(m.cl, backoff_ms(m.ctl.req_retries - 1))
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
@(private = "file")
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
			res = classify(e, info, .Single)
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
		ctl_do(m, Ctl_Event{op = .Single_Result, res = res})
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
@(private = "file")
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
			res = classify(e, info, .Create)
		}
		if res == .Ok {
			m.ev = ev
			m.have_ev = true
		}
		// Cancellation is observed before a retry is authorized.
		if res == .Retryable { poll_cancel(m) }
		ctl_do(m, Ctl_Event{op = .Create_Result, res = res})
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
@(private = "file")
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
			res = classify(e, info, .Complete)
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
		ctl_do(m, Ctl_Event{op = .Complete_Result, res = res})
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
@(private = "file")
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
	spec := Request_Spec{
		op = .Put_Object, method = .DELETE, target = t, digest = EMPTY_SHA256_HEX, gate = &g,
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

// ---------------------------------------------------------------- flows

// flow_single reads up to the threshold, probes one more byte and sends one
// PUT (files within T, or readers that ended at T).
@(private = "file")
flow_probe :: proc(m: ^Mp) {
	cl := m.cl
	m.stage = .Read
	if poll_cancel(m) { return }
	t := int(m.opts.multipart_threshold)
	buf := m.slots[0].buf
	n, e := fill(m, buf[:t])
	if e != .None {
		local_fail(m, e, .Read, 0, .Source_Io)
		return
	}
	if m.cancel_seen { return }
	carry: [1]u8
	extra := false
	if !m.src_eof {
		k, eof, pe := read_chunk(m, carry[:])
		if pe != .None {
			local_fail(m, pe, .Read, 0, .Source_Io)
			return
		}
		if eof { m.src_eof = true }
		extra = k > 0
	}
	if m.is_file {
		if !close_src(m) {
			local_fail(m, .File_Io, .Read, 0, .Source_Io)
			return
		}
	}
	// Cancellation is observed after the probe and before any request.
	if poll_cancel(m) { return }
	if !extra {
		if !ctl_do(m, Ctl_Event{op = .Probe, flag = true}) { return }
		do_single(m, buf[:n])
		return
	}
	if m.is_file {
		// Growth beyond the threshold of a known file: the source changed.
		rec_fail(m, .Invalid_Input, .Read, 0, 0, 0, 0)
		ctl_do(m, Ctl_Event{op = .Probe, flag = false})
		return
	}
	// Reader: T+1 bytes consumed. Create, then upload serially.
	if !ctl_do(m, Ctl_Event{op = .Probe, flag = false}) { return }
	if !do_create(m) { return }
	if m.cancel_seen { return }
	m.stage = .Part
	d := int(m.plan.part_size)
	slot := &m.slots[0]
	carry_pending := true
	fill_n := n
	max_parts := m.lim.max_parts
	for part := u32(1); ; part += 1 {
		if poll_cancel(m) { return }
		// Place the carried probe byte once.
		carry_next := false
		if carry_pending {
			if fill_n < d {
				buf[fill_n] = carry[0]
				sha2.update(&m.sha, carry[:])
				m.total += 1
				fill_n += 1
				carry_pending = false
			} else {
				carry_next = true
			}
		}
		if fill_n < d && !m.src_eof {
			k, fe := fill(m, buf[fill_n:d])
			if fe != .None {
				local_fail(m, fe, .Read, part, .Source_Io)
				return
			}
			fill_n += k
		}
		if m.cancel_seen || failed_now(m) { return }
		if fill_n == 0 && m.src_eof {
			ctl_do(m, Ctl_Event{op = .End_Input})
			return
		}
		// EOF attached to a carried byte belongs to the next part.
		eof := m.src_eof && !carry_next
		if !dispatch(m, slot, part, fill_n, eof, carry_next) { return }
		if failed_now(m) { return }
		if eof { return }
		fill_n = 0
		if carry_next { carry_pending = true }
		if part == max_parts {
			// M full parts: any further byte is an overflow, EOF ends the input.
			more := carry_next
			if !more {
				var_probe: [1]u8
				k, eof2, pe := read_chunk(m, var_probe[:])
				if pe != .None {
					local_fail(m, pe, .Read, part, .Source_Io)
					return
				}
				if eof2 { m.src_eof = true }
				more = k > 0
			}
			if more {
				rec_fail(m, .Limit, .Read, part, 0, 0, 0)
				ctl_do(m, Ctl_Event{op = .Overflow})
			} else {
				ctl_do(m, Ctl_Event{op = .End_Input})
			}
			return
		}
		_ = cl
	}
}

// flow_file_multipart creates the session, fills each planned extent exactly
// and keeps up to `workers` parts in flight.
@(private = "file")
flow_file_multipart :: proc(m: ^Mp) {
	m.stage = .Read
	if poll_cancel(m) { return }
	if !ctl_do(m, Ctl_Event{op = .Begin_Create}) { return }
	if !do_create(m) { return }
	if m.cancel_seen { return }
	if m.plan.workers > 1 {
		if !start_workers(m) {
			local_fail(m, .Allocation, .Part, 0, .Local)
			return
		}
	}
	n_parts := u64(m.plan.part_count)
	for i := u64(1); i <= n_parts; i += 1 {
		m.stage = .Part
		s := acquire_slot(m)
		if s == nil { return }
		if poll_cancel(m) { return }
		_, want, ok := part_extent(m.size, m.plan.part_size, i)
		if !ok {
			local_fail(m, .Limit, .Read, u32(i), .Local)
			return
		}
		k, fe := fill(m, s.buf[:int(want)])
		if fe != .None {
			local_fail(m, fe, .Read, u32(i), .Source_Io)
			return
		}
		if m.cancel_seen || failed_now(m) { return }
		if u64(k) != want {
			// Premature EOF: the file shrank after it was sized.
			rec_fail(m, .Invalid_Input, .Read, u32(i), 0, 0, 0)
			local_fail(m, .Invalid_Input, .Read, u32(i), .Source_Changed)
			return
		}
		if !dispatch(m, s, u32(i), k, i == n_parts, false) { return }
		if failed_now(m) { return }
	}
	// Drain the workers first, so a mutation made while the final parts were
	// uploading is still seen by the growth probe and the length recheck.
	wait_idle(m)
	if failed_now(m) || poll_cancel(m) { return }
	m.stage = .Read
	probe: [1]u8
	k, _, pe := read_chunk(m, probe[:])
	if pe != .None {
		local_fail(m, pe, .Read, 0, .Source_Io)
		return
	}
	st: Stat
	changed := k > 0
	if sys_fstat(m.fd, &st) != 0 {
		// An I/O error on the handle is not evidence of a changed source.
		local_fail(m, .File_Io, .Read, 0, .Source_Io)
		return
	}
	if st.size < 0 || u64(st.size) != m.size { changed = true }
	if changed { rec_fail(m, .Invalid_Input, .Read, 0, 0, 0, 0) }
	ctl_do(m, Ctl_Event{op = .Source_Check, flag = !changed})
}

// ---------------------------------------------------------------- driver

@(private = "file")
path_cstr :: proc(path: string, allocator: mem.Allocator) -> (cstring, Error) {
	if len(path) == 0 { return nil, .Invalid_Input }
	for b in transmute([]u8)path { if b == 0 { return nil, .Invalid_Input } }
	r, e := strings.clone_to_cstring(path, allocator)
	if e != nil { return nil, .Allocation }
	return r, .None
}

@(private = "file")
validate_static :: proc(opts: Upload_Options, lim: Plan_Limits, reader: bool) -> Error {
	p := opts.part_size
	t := opts.multipart_threshold
	if p < lim.min_part || p > lim.max_part { return .Invalid_Input }
	if opts.concurrency < 1 || opts.concurrency > lim.max_workers { return .Invalid_Input }
	if opts.max_buffer_bytes == 0 { return .Invalid_Input }
	if t > lim.max_part { return .Invalid_Input }
	if reader && t > p { return .Invalid_Input }
	return .None
}

@(private = "file")
mp_destroy :: proc(m: ^Mp) {
	cl := m.cl
	stop_workers(m)
	if m.fd_open { close_src(m) }
	for s in m.slots { if s.buf != nil { delete(s.buf, cl.allocator) } }
	if m.slots != nil { delete(m.slots, cl.allocator) }
	for t in m.tags { if len(t) > 0 { delete(t, cl.allocator) } }
	if m.tags != nil { delete(m.tags, cl.allocator) }
	if m.have_ev { evidence_destroy(&m.ev, cl.allocator) }
	if len(m.commit.tag) > 0 { delete(m.commit.tag, cl.allocator) }
	if len(m.single.etag) > 0 { delete(m.single.etag, cl.allocator) }
	if m.have_base { target_destroy(&m.base, cl.allocator) }
	if m.have_ctl { ctl_destroy(&m.ctl, cl.allocator) }
}

// upload_impl is the shared body of both public entry points.
@(private = "file")
upload_impl :: proc(
	cl: ^Client,
	bucket, key, path: string,
	reader: Upload_Reader,
	is_file: bool,
	opts: Upload_Options,
	lim: Plan_Limits,
) -> (res: Put_Result, fail: Upload_Failure) {
	// 1. Authorization and static validation precede any source access.
	if cl == nil || cl.allocator.procedure == nil { return {}, pre_fail(.Invalid_Input) }
	if cl.auth != .Signed || len(cl.access_key) == 0 || len(cl.secret) == 0 { return {}, pre_fail(.Invalid_Credentials) }
	if capability_for(.Put_Object) not_in cl.caps { return {}, pre_fail(.Policy_Denied) }
	if !is_file && reader.read == nil { return {}, pre_fail(.Invalid_Input) }
	if e := validate_static(opts, lim, !is_file); e != .None { return {}, pre_fail(e) }

	m: Mp
	m.cl = cl
	m.opts = opts
	m.bucket = bucket
	m.key = key
	m.lim = lim
	m.reader = reader
	m.is_file = is_file
	m.fd = -1
	m.stage = .Validate
	m.meter = {call = opts.progress, user = opts.progress_user}
	if ct, has := opts.content_type.?; has {
		v := trim_ows(ct)
		if len(v) == 0 { v = DEFAULT_OCTET_STREAM }
		if !sigv4.valid_field_value(v) { return {}, pre_fail(.Invalid_Header) }
		m.ct[0] = sigv4.Header{"content-type", v}
		m.ct_n = 1
	}
	m.ct[m.ct_n] = ONLY_IF_ABSENT // sent only by commit_headers
	t, te := build_target(cl.parts, cl.addressing, bucket, key, nil, cl.allocator)
	if te != .None { return {}, pre_fail(te) }
	m.base = t
	m.have_base = true
	defer mp_destroy(&m)

	// Cancellation is polled before any source access.
	if opts.cancel != nil && opts.cancel(opts.cancel_user) {
		return {}, Upload_Failure{err = .Invalid_Input, stage = .Validate, cancelled = true}
	}

	// 2. Open the source once and plan from that handle.
	size: Maybe(u64)
	if is_file {
		cp, ce := path_cstr(path, cl.allocator)
		if ce != .None { return {}, pre_fail(ce) }
		fd := sys_open(cp, O_RDONLY | O_CLOEXEC)
		delete(cp, cl.allocator)
		if fd < 0 { return {}, Upload_Failure{err = .File_Io, stage = .Read} }
		m.fd = fd
		m.fd_open = true
		st: Stat
		if sys_fstat(fd, &st) != 0 || (st.mode & S_IFMT) != S_IFREG || st.size < 0 {
			return {}, Upload_Failure{err = .File_Io, stage = .Read}
		}
		m.size = u64(st.size)
		size = m.size
	}
	plan, pe := plan_core(size, opts, cl.max_upload, lim)
	if pe != .None { return {}, pre_fail(pe) }
	m.plan = plan
	sha2.init_256(&m.sha)

	retries := cl.retries
	if retries < 0 { retries = DEFAULT_RETRIES }
	cfg := Ctl_Config{
		mode = plan.mode, known = is_file, size = m.size, part_size = plan.part_size,
		part_count = plan.part_count, max_parts = lim.max_parts, workers = plan.workers,
		retries = retries, needs_check = is_file && plan.mode == .Multipart,
		create_only = opts.create_only,
	}
	if ie := ctl_init(&m.ctl, cfg, cl.allocator); ie != .None { return {}, Upload_Failure{err = ie, stage = .Validate} }
	m.have_ctl = true
	ctl_apply(&m.ctl, Ctl_Event{op = .Authorize, flag = true})

	// Cancellation is polled again before the large buffers are allocated.
	if poll_cancel(&m) { return {}, finish(&m, &res) }

	// 3. Buffers are allocated before the session exists.
	slot_len := int(plan.part_size)
	if plan.mode == .Single { slot_len = int(opts.multipart_threshold) }
	slots, se := make([]Slot, plan.workers, cl.allocator)
	if se != nil {
		local_fail(&m, .Allocation, .Validate, 0, .Local)
		return {}, finish(&m, &res)
	}
	m.slots = slots
	alloc_ok := true
	for i in 0 ..< len(m.slots) {
		if slot_len > 0 {
			b, be := make([]u8, slot_len, cl.allocator)
			if be != nil {
				alloc_ok = false
				break
			}
			m.slots[i].buf = b
		}
	}
	ntags := int(lim.max_parts)
	if plan.mode == .Multipart { ntags = int(plan.part_count) }
	if plan.mode != .Single {
		tg, tge := make([]string, ntags, cl.allocator)
		if tge != nil { alloc_ok = false } else { m.tags = tg }
	}
	if !alloc_ok {
		local_fail(&m, .Allocation, .Validate, 0, .Local)
		return {}, finish(&m, &res)
	}

	// 4. Run the selected flow, then settle: drain, join, abort, report.
	switch plan.mode {
	case .Single, .Probe:
		flow_probe(&m)
	case .Multipart:
		flow_file_multipart(&m)
	}
	wait_idle(&m)
	fail = finish(&m, &res)
	return res, fail
}

// finish completes the upload after the flow: it commits a multipart upload
// whose parts are all acknowledged, joins workers, aborts a failed session and
// builds the sanitized result.
@(private = "file")
finish :: proc(m: ^Mp, out: ^Put_Result) -> Upload_Failure {
	cl := m.cl
	// Commit when every part is in and verified.
	if m.have_ctl && m.ctl.phase == .Parts && !m.ctl.failed && m.ctl.eof_seen && m.ctl.verified {
		wait_idle(m)
		if m.is_file && !close_src(m) {
			local_fail(m, .File_Io, .Read, 0, .Source_Io)
		} else {
			do_complete(m)
		}
	}
	wait_idle(m)
	stop_workers(m)
	// Safety net: never leave a live non-terminal phase behind.
	sync.mutex_lock(&m.mu)
	if m.have_ctl && (m.ctl.phase == .Ready || m.ctl.phase == .Parts) {
		rec_locked(m, .Invalid_Input, m.stage, 0, 0, 0, 0)
		ctl_apply(&m.ctl, Ctl_Event{op = .Local_Fail, cause = .Local})
	}
	phase := m.ctl.phase
	sync.mutex_unlock(&m.mu)
	if phase == .Aborting { do_abort(m) }
	if m.fd_open && !close_src(m) { m.cleanup_fail = true }

	ct := &m.ctl
	if ct.phase == .Succeeded {
		if ct.completes > 0 {
			out.size = m.total
			sum: [32]u8
			sha2.final(&m.sha, sum[:])
			sigv4.hex_lower(sum[:], out.sha256[:])
			out.has_etag = true
			out.etag = m.commit.tag
			m.commit.tag = ""
		} else {
			out^ = m.single
			m.single.etag = ""
		}
		return {}
	}
	f := Upload_Failure{
		err = m.rec.err, stage = m.rec.stage, part_number = m.rec.part, status = m.rec.status,
		attempts = m.rec.attempts, retries = m.rec.retries,
		cancelled = ct.cause == .Cancelled, source_changed = ct.cause == .Source_Changed,
		effect = ct.effect, abort = ct.abort, abort_err = m.abort_err, abort_status = m.abort_status,
		refusal = m.refusal,
	}
	if !m.rec.set { f.err = .Invalid_Input }
	if f.err == .None { f.err = .Invalid_Input }
	f.cleanup_failed = ctl_cleanup_failed(ct) || m.cleanup_fail
	_ = cl
	return f
}
