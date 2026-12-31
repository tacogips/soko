#+build darwin
package s3

import "core:c"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "../sigv4"

// Bounded multipart upload driver (odin/s3/multipart/design.md). The
// coordinator thread reads the source, hashes it in order and dispatches
// parts; at most `workers` joined threads send parts. Every state change goes
// through the pure controller (multipart_plan.odin) under one mutex. Workers
// own attempt-local gates and responses and only hand back copied tags. The
// requests are in multipart_requests.odin; upload_bytes.odin feeds the same
// machine from the caller's memory.

@(private)
Slot_State :: enum u8 {
	Free,
	Ready,
	Running,
}

@(private)
Slot :: struct {
	buf:   []u8, // owned by the upload; for Upload_Source.Bytes a borrowed piece of Upload_Input.data
	n:     int,
	part:  u32,
	state: Slot_State,
}

@(private)
Fail_Rec :: struct {
	set:      bool,
	err:      Error,
	stage:    Upload_Stage,
	part:     u32,
	status:   int,
	attempts: int,
	retries:  int,
}

@(private)
Upload_Source :: enum u8 {
	File,
	Reader, // the length is unknown
	Bytes,
}

// Upload_Input is what the caller gave. Only the field that `source` names is used.
@(private)
Upload_Input :: struct {
	source: Upload_Source,
	path:   string,
	reader: Upload_Reader,
	data:   []u8, // lifetime: borrowed from the caller until every worker was joined
}

@(private)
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
	heard_acked:  u64, // coordinator only: the acked_bytes that report_acked read last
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
	sha:          sigv4.Sha256,
	total:        u64,
	fd:           c.int,
	fd_open:      bool,
	from:         Upload_Input,
	size:         u64, // of a file or of bytes
	src_eof:      bool,
	cancel_seen:  bool,
	cut:          Cancel, // requested with cancel_seen, so that the parts on their way end too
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
	return upload_impl(c_, bucket, key, {source = .File, path = path}, opts, PROD_LIMITS)
}

// upload_reader uploads a borrowed reader of unknown length. The reader is
// never closed, seeked or replayed.
upload_reader :: proc(c_: ^Client, bucket, key: string, reader: Upload_Reader, opts: Upload_Options) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, {source = .Reader, reader = reader}, opts, PROD_LIMITS)
}

// Package-private variants with reduced protocol limits for tests.
@(private = "package")
upload_file_limits :: proc(c_: ^Client, bucket, key, path: string, opts: Upload_Options, lim: Plan_Limits) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, {source = .File, path = path}, opts, lim)
}

@(private = "package")
upload_reader_limits :: proc(c_: ^Client, bucket, key: string, reader: Upload_Reader, opts: Upload_Options, lim: Plan_Limits) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, {source = .Reader, reader = reader}, opts, lim)
}

// ---------------------------------------------------------------- helpers

@(private = "file")
pre_fail :: proc(e: Error) -> Upload_Failure {
	return Upload_Failure{err = e, stage = .Validate}
}

@(private)
rec_locked :: proc(m: ^Mp, e: Error, stage: Upload_Stage, part: u32, status, attempts, retries: int) {
	if m.rec.set { return }
	m.rec = Fail_Rec{set = true, err = e, stage = stage, part = part, status = status, attempts = attempts, retries = retries}
}

@(private)
rec_fail :: proc(m: ^Mp, e: Error, stage: Upload_Stage, part: u32, status, attempts, retries: int) {
	sync.mutex_lock(&m.mu)
	rec_locked(m, e, stage, part, status, attempts, retries)
	sync.mutex_unlock(&m.mu)
}

@(private)
ctl_do :: proc(m: ^Mp, ev: Ctl_Event) -> bool {
	sync.mutex_lock(&m.mu)
	ok := ctl_apply(&m.ctl, ev)
	sync.mutex_unlock(&m.mu)
	return ok
}

// local_fail records the primary cause and moves the controller to its
// failure path (Ready or Parts only).
@(private)
local_fail :: proc(m: ^Mp, e: Error, stage: Upload_Stage, part: u32, cause: Ctl_Cause) {
	sync.mutex_lock(&m.mu)
	rec_locked(m, e, stage, part, 0, 0, 0)
	ctl_apply(&m.ctl, Ctl_Event{op = .Local_Fail, cause = cause})
	sync.mutex_unlock(&m.mu)
}

@(private)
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
@(private)
poll_cancel :: proc(m: ^Mp, idle := false) -> bool {
	if !m.cancel_seen {
		asked := cancel_requested(m.cl.cancel) || (m.opts.cancel != nil && m.opts.cancel(m.opts.cancel_user))
		if !asked { return false }
		m.cancel_seen = true
		sync.mutex_lock(&m.mu)
		ctl_apply(&m.ctl, Ctl_Event{op = .Cancel, flag = idle})
		rec_locked(m, .Invalid_Input, m.stage, 0, 0, 0, 0)
		cancel_request(&m.cut) // after the controller has failed, so a part that is cut is no first cause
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
@(private)
commit_local :: proc(m: ^Mp, e: Error, stage: Upload_Stage, status: int) {
	sync.mutex_lock(&m.mu)
	m.rec = Fail_Rec{set = true, err = e, stage = stage, status = status, attempts = m.ctl.attempts, retries = m.ctl.req_retries}
	ctl_apply(&m.ctl, Ctl_Event{op = .Commit_Local})
	sync.mutex_unlock(&m.mu)
}

// report_acked tells the caller about newly acknowledged parts (coordinator thread only).
@(private)
report_acked :: proc(m: ^Mp) {
	if m.meter.call == nil || !m.have_ctl { return }
	sync.mutex_lock(&m.mu)
	quiet := m.ctl.failed || m.cancel_seen
	done, limit, ended := m.ctl.acked_bytes, m.ctl.bytes, m.ctl.eof_seen
	sync.mutex_unlock(&m.mu)
	m.heard_acked = done // also when quiet, or wait_done would never wait
	if quiet { return }
	total: Maybe(u64)
	if m.from.source != .Reader {
		limit, total = m.size, m.size
	} else if ended {
		total = limit
	}
	meter_report(&m.meter, done, limit, total) // not under the mutex: the hook is the caller's
}

// wait_done sleeps until a part has ended. It returns at once if a part was acknowledged since the
// last report_acked: no other part may end before the caller hears of it. The caller holds m.mu.
@(private = "file")
wait_done :: proc(m: ^Mp) {
	if m.meter.call != nil && m.ctl.acked_bytes != m.heard_acked { return }
	if m.opts.cancel != nil || m.cl.cancel != nil {
		_ = sync.cond_wait_with_timeout(&m.done, &m.mu, 5 * time.Millisecond)
	} else {
		sync.cond_wait(&m.done, &m.mu)
	}
}

// acquire_slot returns a free slot owned by the coordinator, or nil once the
// upload failed.
@(private)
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
@(private)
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
	if m.from.source == .File {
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
	k, e, re := m.from.reader.read(m.from.reader.user, chunk)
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
			sigv4.sha256_update(&m.sha, dst[n:n + k])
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

// ---------------------------------------------------------------- workers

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

@(private)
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

@(private)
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
	if m.from.source == .File {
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
	if m.from.source == .File {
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
				sigv4.sha256_update(&m.sha, carry[:])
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
	// The pieces of Upload_Source.Bytes belong to the caller.
	if m.from.source != .Bytes { for s in m.slots { if s.buf != nil { delete(s.buf, cl.allocator) } } }
	if m.slots != nil { delete(m.slots, cl.allocator) }
	for t in m.tags { if len(t) > 0 { delete(t, cl.allocator) } }
	if m.tags != nil { delete(m.tags, cl.allocator) }
	if m.have_ev { evidence_destroy(&m.ev, cl.allocator) }
	if len(m.commit.tag) > 0 { delete(m.commit.tag, cl.allocator) }
	if len(m.single.etag) > 0 { delete(m.single.etag, cl.allocator) }
	if m.have_base { target_destroy(&m.base, cl.allocator) }
	if m.have_ctl { ctl_destroy(&m.ctl, cl.allocator) }
}

// upload_impl is the shared body of the public entry points.
@(private)
upload_impl :: proc(
	cl: ^Client,
	bucket, key: string,
	from: Upload_Input,
	options: Upload_Options,
	lim: Plan_Limits,
) -> (res: Put_Result, fail: Upload_Failure) {
	opts := options
	if from.source == .Bytes { opts.max_buffer_bytes = max(u64) } // there are no buffers
	// 1. Authorization and static validation precede any source access.
	if cl == nil || cl.allocator.procedure == nil { return {}, pre_fail(.Invalid_Input) }
	if cl.auth != .Signed || len(cl.access_key) == 0 || len(cl.secret) == 0 { return {}, pre_fail(.Invalid_Credentials) }
	if capability_for(.Put_Object) not_in cl.caps { return {}, pre_fail(.Policy_Denied) }
	if from.source == .Reader && from.reader.read == nil { return {}, pre_fail(.Invalid_Input) }
	if e := validate_static(opts, lim, from.source == .Reader); e != .None { return {}, pre_fail(e) }

	m: Mp
	m.cl = cl
	m.opts = opts
	m.bucket = bucket
	m.key = key
	m.lim = lim
	m.from = from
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
	if cancel_requested(cl.cancel) || (opts.cancel != nil && opts.cancel(opts.cancel_user)) {
		return {}, Upload_Failure{err = .Invalid_Input, stage = .Validate, cancelled = true}
	}

	// 2. Open the source once and plan from that handle.
	size: Maybe(u64)
	switch from.source {
	case .Reader:
	case .Bytes:
		m.size = u64(len(from.data))
		size = m.size
	case .File:
		cp, ce := path_cstr(from.path, cl.allocator)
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
	sigv4.sha256_init(&m.sha)

	retries := cl.retries
	if retries < 0 { retries = DEFAULT_RETRIES }
	cfg := Ctl_Config{
		mode = plan.mode, known = from.source != .Reader, size = m.size, part_size = plan.part_size,
		part_count = plan.part_count, max_parts = lim.max_parts, workers = plan.workers,
		retries = retries, needs_check = from.source == .File && plan.mode == .Multipart,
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
	if from.source == .Bytes { slot_len = 0 }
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
	switch {
	case from.source == .Bytes:
		flow_bytes(&m)
	case plan.mode == .Multipart:
		flow_file_multipart(&m)
	case:
		flow_probe(&m)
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
		if m.from.source == .File && !close_src(m) {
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
			out.sha256 = sigv4.digest_hex(sigv4.sha256_final(&m.sha))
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
