package s3

import "core:mem"
import layout "layout"
import "parts"

// Bounded multipart upload: frozen public declarations and the pure upload
// plan (odin/s3/multipart/design.md invariants 2 and 3). Nothing here performs
// I/O. The arithmetic is that of the proved packages ./layout and ./parts.

MIN_MULTIPART_PART_SIZE :: u64(5 << 20)
MAX_MULTIPART_PART_SIZE :: u64(5 << 30)
MAX_MULTIPART_PARTS :: 10_000
@(private = "package")
MAX_UPLOAD_CONCURRENCY :: 64
@(private = "package")
READ_SLICE_BYTES :: 64 * 1024

// Upload_Read delivers at most len(dst) bytes into dst. The final bytes may
// accompany eof. A nonzero err fails the upload. Zero bytes without eof is a
// stalled source and fails the upload.
Upload_Read :: proc(user: rawptr, dst: []u8) -> (n: int, eof: bool, err: Error)
// Upload_Cancel returns true to request cooperative cancellation.
Upload_Cancel :: proc(user: rawptr) -> bool
Upload_Reader :: struct {
	user: rawptr,
	read: Upload_Read,
}

Upload_Options :: struct {
	part_size, multipart_threshold: u64,
	concurrency:                    int,
	max_buffer_bytes:               u64,
	content_type:                   Maybe(string),
	cancel:                         Upload_Cancel,
	cancel_user:                    rawptr,
	// Make the object only if there is none (upload_condition.odin). The upload is refused at its
	// end. A server that ignores the condition replaces the object, and its answer does not tell.
	create_only:                    bool,
	progress:                       Transfer_Progress,
	progress_user:                  rawptr, // lifetime: borrowed from the caller for the upload
}

Upload_Mode :: enum {
	Single,
	Multipart,
	Probe,
}

Upload_Plan :: struct {
	mode:         Upload_Mode,
	part_size:    u64,
	part_count:   u32,
	workers:      int,
	buffer_bytes: u64,
}

Upload_Stage :: enum {
	Validate,
	Read,
	Put,
	Create,
	Part,
	Complete,
	Abort,
}

Upload_Effect :: enum {
	None,
	Session_Unknown,
	Commit_Unknown,
	Committed,
}

Upload_Abort :: enum {
	Unneeded,
	Succeeded,
	Failed,
	Unknown,
}

Upload_Failure :: struct {
	err:                                       Error,
	stage:                                     Upload_Stage,
	part_number:                               u32,
	status, attempts, retries:                 int,
	cancelled, source_changed, cleanup_failed: bool,
	effect:                                    Upload_Effect,
	abort:                                     Upload_Abort,
	abort_err:                                 Error,
	abort_status:                              int,
	refusal:                                   Upload_Refusal, // only with create_only
}

default_upload_options :: proc() -> Upload_Options {
	return Upload_Options{
		part_size = 8 << 20,
		multipart_threshold = 8 << 20,
		concurrency = 8,
		max_buffer_bytes = 64 << 20,
	}
}

// Plan_Limits are the protocol limits. Production uses PROD_LIMITS; tests may
// shrink them privately to explore the reader cap with tiny parts. They are
// package private so callers can never request reduced limits.
@(private = "package")
Plan_Limits :: struct {
	min_part:    u64,
	max_part:    u64,
	max_parts:   u32,
	max_workers: int,
}

@(private = "package")
PROD_LIMITS :: Plan_Limits{
	min_part    = MIN_MULTIPART_PART_SIZE,
	max_part    = MAX_MULTIPART_PART_SIZE,
	max_parts   = MAX_MULTIPART_PARTS,
	max_workers = MAX_UPLOAD_CONCURRENCY,
}

// ceil_div is ceil(n/d) for d > 0 without forming n+d-1. The plan uses layout.pieces.
ceil_div :: proc "contextless" (n, d: u64) -> u64 {
	q := n / d
	if n % d != 0 { q += 1 }
	return q
}

// plan_upload validates the options and chooses the transfer mode. A nil size
// is an unknown-length reader; a known empty file is Some(0). max_upload is the
// resolved positive per-request cap of the client.
plan_upload :: proc(size: Maybe(u64), opts: Upload_Options, max_upload: u64) -> (Upload_Plan, Error) {
	return plan_core(size, opts, max_upload, PROD_LIMITS)
}

@(private = "package")
plan_core :: proc(size: Maybe(u64), opts: Upload_Options, max_upload: u64, lim: Plan_Limits) -> (Upload_Plan, Error) {
	p := opts.part_size
	t := opts.multipart_threshold
	if max_upload == 0 { return {}, .Invalid_Input }
	// Degenerate limits would divide by zero below.
	if lim.min_part == 0 || lim.max_part < lim.min_part || lim.max_parts == 0 || lim.max_workers < 1 {
		return {}, .Invalid_Input
	}
	if p < lim.min_part || p > lim.max_part { return {}, .Invalid_Input }
	if opts.concurrency < 1 || opts.concurrency > lim.max_workers { return {}, .Invalid_Input }
	if opts.max_buffer_bytes == 0 { return {}, .Invalid_Input }
	if t > lim.max_part { return {}, .Invalid_Input }
	if p > u64(max(int)) || t > u64(max(int)) { return {}, .Limit }

	s, known := size.?
	if !known {
		// Unknown length: Probe, one slot of P bytes.
		if t > p { return {}, .Invalid_Input }
		if p > min(opts.max_buffer_bytes, max_upload) { return {}, .Limit }
		return Upload_Plan{mode = .Probe, part_size = p, part_count = 0, workers = 1, buffer_bytes = p}, .None
	}
	if s <= t {
		if t > min(opts.max_buffer_bytes, max_upload) { return {}, .Limit }
		return Upload_Plan{mode = .Single, part_size = p, part_count = 0, workers = 1, buffer_bytes = t}, .None
	}
	// Multipart. D = max(P, ceil(S/M)), N = ceil(S/D).
	cut := layout.choose(s, p, u64(lim.max_parts), min(lim.max_part, max_upload))
	d, n := cut.size, cut.count
	if !cut.ok || d > u64(max(int)) { return {}, .Limit }
	w := min(u64(opts.concurrency), n)
	if !layout.fits(d, w, opts.max_buffer_bytes) { return {}, .Limit }
	return Upload_Plan{mode = .Multipart, part_size = d, part_count = u32(n), workers = int(w), buffer_bytes = w * d}, .None
}

// part_extent returns the half-open extent of part i (1-based) of a size-byte
// source split into parts of d bytes. The extents partition [0, size).
@(private = "package")
part_extent :: proc(size, d: u64, i: u64) -> (offset, length: u64, ok: bool) {
	if d == 0 || i == 0 || size == 0 { return 0, 0, false }
	whole := parts.Span{first = 0, length = size, size = d}
	if i > parts.count(whole) { return 0, 0, false }
	p := parts.part(whole, i - 1)
	return p.offset, p.length, true
}

// ---------------------------------------------------------------- controller

// The controller is the single owner of one upload's transition state. It is
// pure: no I/O, no clock, no allocation after ctl_init. Both public upload
// paths and the replay driver apply the same events. A rejected event leaves
// the state unchanged and returns false. Mirrors odin/s3/multipart/upload.qnt.

Ctl_Phase :: enum u8 {
	Init,
	Ready, // authorized; reading the probe or about to create
	Single_Put,
	Creating,
	Parts,
	Completing,
	Draining, // failed; waiting for live parts to be released
	Aborting,
	Succeeded,
	Failed,
}

Ctl_Session :: enum u8 {
	None,
	Armed, // trustworthy upload id held
	Unknown, // create may have succeeded without a usable id
	Disarmed,
}

Ctl_Cause :: enum u8 {
	None,
	Denied,
	Invalid,
	Source_Io,
	Source_Changed,
	Cancelled,
	Limit,
	Rejected,
	Exhausted,
	Ambiguous,
	Local,
}

Ctl_Part :: enum u8 {
	Pending,
	Issued,
	Acked,
	Dead,
}

// Xfer_Result classifies one finished logical exchange for the controller.
Xfer_Result :: enum u8 {
	Ok,
	Retryable, // definitive retryable service rejection or retryable part failure
	Rejected, // definitive permanent rejection or invalid success evidence
	Lost, // outcome unknown after dispatch
	Local, // failed before dispatch: no remote effect
}

Ctl_Op :: enum u8 {
	Authorize,
	Probe,
	Begin_Create,
	Create_Result,
	Dispatch,
	End_Input,
	Source_Check,
	Overflow,
	Part_Ack,
	Part_Retry,
	Part_Fail,
	Local_Fail,
	Cancel,
	Begin_Complete,
	Complete_Result,
	Single_Result,
	Abort_Result,
	Commit_Local, // a proven commit whose local result could not be retained
}

// Ctl_Event carries every input of one transition.
Ctl_Event :: struct {
	op:         Ctl_Op,
	// Authorize ok, Probe eof, Dispatch eof, Source_Check ok, Cancel idle; Create_Result, Single_Result
	// and Complete_Result: the signal ended the request, res is Local (nothing was sent) or Lost
	flag:       bool,
	flag2:      bool, // Dispatch carry_next
	part:       u32,
	n:          u64,
	res:        Xfer_Result,
	cause:      Ctl_Cause,
}

Ctl_Config :: struct {
	mode:        Upload_Mode,
	known:       bool,
	size:        u64,
	part_size:   u64,
	part_count:  u32, // known multipart: N; otherwise zero
	max_parts:   u32,
	workers:     int,
	retries:     int,
	needs_check: bool, // file multipart: a handle probe must verify the source; false for a reader and for bytes
	create_only: bool,
}

Ctl :: struct {
	cfg:         Ctl_Config,
	mode:        Upload_Mode, // Probe may resolve to Single
	phase:       Ctl_Phase,
	session:     Ctl_Session,
	authorized:  bool,
	failed:      bool,
	cause:       Ctl_Cause,
	effect:      Upload_Effect,
	abort:       Upload_Abort,
	cancelled:   bool,
	eof_seen:    bool,
	verified:    bool,
	carry:       bool,
	issued:      u32,
	acked:       u32,
	in_flight:   int,
	bytes:       u64,
	attempts:    int, // exchanges of the current create/single/complete request
	req_retries: int,
	completes:   int,
	aborts:      int,
	parts:       []Ctl_Part,
	part_tries:  []u32,
	write:       Write_Effect, // what the committing requests may have done; only with create_only
	acked_bytes: u64,
}

ctl_init :: proc(c: ^Ctl, cfg: Ctl_Config, allocator: mem.Allocator) -> Error {
	c^ = {}
	if cfg.workers < 1 || cfg.retries < 0 || cfg.part_size == 0 { return .Invalid_Input }
	if cfg.max_parts == 0 { return .Invalid_Input }
	slots := int(cfg.max_parts)
	if cfg.known && cfg.mode == .Multipart { slots = int(cfg.part_count) }
	if slots > 0 {
		ps, e1 := make([]Ctl_Part, slots, allocator)
		if e1 != nil { return .Allocation }
		pt, e2 := make([]u32, slots, allocator)
		if e2 != nil {
			delete(ps, allocator)
			return .Allocation
		}
		c.parts = ps
		c.part_tries = pt
	}
	c.cfg = cfg
	c.mode = cfg.mode
	c.phase = .Init
	return .None
}

ctl_destroy :: proc(c: ^Ctl, allocator: mem.Allocator) {
	if c.parts != nil { delete(c.parts, allocator) }
	if c.part_tries != nil { delete(c.part_tries, allocator) }
	c^ = {}
}

ctl_terminal :: proc "contextless" (c: ^Ctl) -> bool {
	return c.phase == .Succeeded || c.phase == .Failed
}

// ctl_fail records the first cause and effect only, then settles.
@(private = "file")
ctl_fail :: proc(c: ^Ctl, cause: Ctl_Cause, effect: Upload_Effect) {
	if !c.failed {
		c.failed = true
		c.cause = cause
		c.effect = effect
	}
	ctl_settle(c)
}

// ctl_settle leaves a failed upload through Draining (live parts), Aborting
// (armed session) or Failed.
@(private = "file")
ctl_settle :: proc(c: ^Ctl) {
	if c.in_flight > 0 {
		c.phase = .Draining
	} else if c.session == .Armed {
		c.phase = .Aborting
	} else {
		c.phase = .Failed
	}
}

@(private = "file")
ctl_part_len :: proc(c: ^Ctl, i: u64) -> (n: u64, ok: bool) {
	_, l, good := part_extent(c.cfg.size, c.cfg.part_size, i)
	return l, good
}

// ctl_cut accepts the result of a request that the signal ended. A cut request has no other result.
@(private = "file")
ctl_cut :: proc(c: ^Ctl, ev: Ctl_Event) -> bool {
	if !ev.flag { return true }
	if ev.res != .Local && ev.res != .Lost { return false }
	c.cancelled = true
	return true
}

// ctl_apply applies one event. It returns false and changes nothing when the
// guard rejects the event, including every event after a terminal state.
ctl_apply :: proc(c: ^Ctl, ev: Ctl_Event) -> bool {
	if ctl_terminal(c) { return false }
	switch ev.op {
	case .Authorize:
		if c.phase != .Init { return false }
		if ev.flag {
			c.authorized = true
			c.phase = .Ready
		} else {
			c.failed = true
			c.cause = .Denied
			c.phase = .Failed
		}
		return true

	case .Probe:
		// Reader or file Single/Probe: the first fill reached eof, or one more byte.
		if c.phase != .Ready || !c.authorized || c.mode == .Multipart { return false }
		if ev.flag {
			c.mode = .Single
			c.phase = .Single_Put
			c.attempts = 1
			c.req_retries = 0
			return true
		}
		if c.mode == .Single {
			// Growth beyond the threshold of a known file.
			ctl_fail(c, .Source_Changed, .None)
			return true
		}
		c.carry = true
		c.phase = .Creating
		c.attempts = 1
		c.req_retries = 0
		return true

	case .Begin_Create:
		if c.phase != .Ready || !c.authorized || c.mode != .Multipart { return false }
		c.phase = .Creating
		c.attempts = 1
		c.req_retries = 0
		return true

	case .Create_Result:
		if c.phase != .Creating || !ctl_cut(c, ev) { return false }
		switch ev.res {
		case .Ok:
			c.session = .Armed
			c.phase = .Parts
			if c.cancelled { ctl_fail(c, .Cancelled, .None) }
		case .Retryable:
			if c.cancelled {
				ctl_fail(c, .Cancelled, .None)
			} else if c.req_retries < c.cfg.retries {
				c.req_retries += 1
				c.attempts += 1
			} else {
				ctl_fail(c, .Exhausted, .None)
			}
		case .Rejected:
			ctl_fail(c, .Rejected, .None)
		case .Local:
			ctl_fail(c, .Cancelled if ev.flag else .Local, .None)
		case .Lost:
			c.session = .Unknown
			ctl_fail(c, .Cancelled if ev.flag else .Ambiguous, .Session_Unknown)
		}
		return true

	case .Dispatch:
		if c.phase != .Parts || c.failed || c.cancelled || c.session != .Armed || c.eof_seen { return false }
		i := u64(ev.part)
		if i == 0 || i != u64(c.issued) + 1 || i > u64(c.cfg.max_parts) { return false }
		if c.in_flight >= c.cfg.workers { return false }
		if int(i) > len(c.parts) { return false }
		if ev.n == 0 || ev.n > c.cfg.part_size { return false }
		if c.cfg.known {
			want, ok := ctl_part_len(c, i)
			if !ok || ev.n != want { return false }
			if ev.flag != (i == u64(c.cfg.part_count)) { return false }
			if ev.flag2 { return false }
		} else {
			if !ev.flag && ev.n != c.cfg.part_size { return false } // short part needs eof
			if ev.flag2 && (ev.flag || !c.carry) { return false }
		}
		if ev.n > max(u64) - c.bytes { return false }
		c.bytes += ev.n
		c.parts[i - 1] = .Issued
		c.issued = ev.part
		c.in_flight += 1
		if !ev.flag2 { c.carry = false }
		if ev.flag {
			c.eof_seen = true
			c.verified = !c.cfg.needs_check
		}
		return true

	case .End_Input:
		if c.phase != .Parts || c.failed || c.cancelled || c.eof_seen || c.carry || c.issued < 1 { return false }
		c.eof_seen = true
		c.verified = !c.cfg.needs_check
		return true

	case .Source_Check:
		if c.phase != .Parts || c.failed || !c.eof_seen || !c.cfg.needs_check || c.verified { return false }
		if ev.flag {
			c.verified = true
		} else {
			ctl_fail(c, .Source_Changed, .None)
		}
		return true

	case .Overflow:
		if c.phase != .Parts || c.failed || c.eof_seen || c.issued != c.cfg.max_parts { return false }
		ctl_fail(c, .Limit, .None)
		return true

	case .Part_Ack:
		if c.phase != .Parts && c.phase != .Draining { return false }
		i := int(ev.part)
		if i < 1 || i > len(c.parts) || c.parts[i - 1] != .Issued { return false }
		c.parts[i - 1] = .Acked
		ctl_ack_bytes(c, ev.part)
		c.acked += 1
		c.in_flight -= 1
		if c.phase == .Draining { ctl_settle(c) }
		return true

	case .Part_Retry:
		if c.phase != .Parts || c.failed || c.cancelled { return false }
		i := int(ev.part)
		if i < 1 || i > len(c.parts) || c.parts[i - 1] != .Issued { return false }
		if int(c.part_tries[i - 1]) >= c.cfg.retries { return false }
		c.part_tries[i - 1] += 1
		return true

	case .Part_Fail:
		if c.phase != .Parts && c.phase != .Draining { return false }
		i := int(ev.part)
		if i < 1 || i > len(c.parts) || c.parts[i - 1] != .Issued { return false }
		c.parts[i - 1] = .Dead
		c.in_flight -= 1
		pcause := ev.cause
		if pcause == .None { pcause = .Local }
		ctl_fail(c, pcause, .None)
		return true

	case .Local_Fail:
		if c.phase != .Ready && c.phase != .Parts { return false }
		if c.failed { return false }
		lcause := ev.cause
		if lcause == .None { lcause = .Local }
		ctl_fail(c, lcause, .None)
		return true

	case .Cancel:
		if c.phase == .Init { return false }
		c.cancelled = true
		switch c.phase {
		case .Ready, .Parts:
			ctl_fail(c, .Cancelled, .None)
		case .Single_Put, .Creating, .Completing:
			// An exchange may be in flight: it resolves first and a proven
			// commit wins. flag marks a cancellation observed while idle
			// (retry backoff, after a definitive rejection): nothing is
			// pending, so stop before the next attempt.
			if ev.flag { ctl_fail(c, .Cancelled, ctl_write_effect(c, .None)) }
		case .Init, .Draining, .Aborting, .Succeeded, .Failed:
		}
		return true

	case .Begin_Complete:
		if c.phase != .Parts || c.failed || c.cancelled || c.session != .Armed { return false }
		if !c.eof_seen || !c.verified || c.in_flight != 0 || c.carry || c.issued < 1 { return false }
		if c.acked != c.issued || c.completes != 0 { return false }
		c.phase = .Completing
		c.completes = 1
		c.attempts = 1
		c.req_retries = 0
		return true

	case .Complete_Result:
		if c.phase != .Completing || !ctl_cut(c, ev) { return false }
		ctl_note_write(c, ev.res)
		switch ev.res {
		case .Ok:
			c.phase = .Succeeded
			c.effect = .Committed
			c.session = .Disarmed
		case .Retryable:
			// Nothing is pending, so a cancellation seen meanwhile stops the retry.
			if c.cancelled {
				ctl_fail(c, .Cancelled, ctl_write_effect(c, .None))
			} else if c.req_retries < c.cfg.retries {
				c.req_retries += 1
				c.attempts += 1
				c.completes += 1
			} else {
				ctl_fail(c, .Exhausted, ctl_write_effect(c, .None))
			}
		case .Rejected:
			ctl_fail(c, .Rejected, ctl_write_effect(c, .None))
		case .Local:
			ctl_fail(c, .Cancelled if ev.flag else .Local, ctl_write_effect(c, .None))
		case .Lost:
			ctl_fail(c, .Cancelled if ev.flag else .Ambiguous, .Commit_Unknown)
		}
		return true

	case .Single_Result:
		if c.phase != .Single_Put || !ctl_cut(c, ev) { return false }
		ctl_note_write(c, ev.res)
		switch ev.res {
		case .Ok:
			c.phase = .Succeeded
			c.effect = .Committed
		case .Retryable:
			if c.cancelled {
				ctl_fail(c, .Cancelled, ctl_write_effect(c, .None))
			} else if c.req_retries < c.cfg.retries {
				c.req_retries += 1
				c.attempts += 1
			} else {
				ctl_fail(c, .Exhausted, ctl_write_effect(c, .None))
			}
		case .Rejected:
			ctl_fail(c, .Rejected, ctl_write_effect(c, .None))
		case .Local:
			ctl_fail(c, .Cancelled if ev.flag else .Local, ctl_write_effect(c, .None))
		case .Lost:
			ctl_fail(c, .Cancelled if ev.flag else .Ambiguous, .Commit_Unknown)
		}
		return true

	case .Abort_Result:
		if c.phase != .Aborting { return false }
		c.aborts += 1
		switch ev.res {
		case .Ok:
			c.abort = .Succeeded
		case .Lost:
			c.abort = .Unknown
		case .Retryable, .Rejected, .Local:
			c.abort = .Failed
		}
		c.session = .Disarmed
		c.phase = .Failed
		return true

	case .Commit_Local:
		// The service proved the commit but the local result could not be
		// retained. Disarm cleanup, report Committed with a local failure and
		// never claim rollback.
		if c.phase != .Completing && c.phase != .Single_Put { return false }
		ctl_note_write(c, .Ok)
		if c.phase == .Completing { c.session = .Disarmed }
		c.failed = true
		c.cause = .Local
		c.effect = .Committed
		c.phase = .Failed
		return true
	}
	return false
}

// ctl_cleanup_failed reports an abort that did not provably succeed.
ctl_cleanup_failed :: proc "contextless" (c: ^Ctl) -> bool {
	return c.abort == .Failed || c.abort == .Unknown
}

// ctl_safe is the invariant of the model, written independently of the
// transition guards (design.md invariants 1-6).
ctl_safe :: proc(c: ^Ctl) -> bool {
	n_issued, n_acked, n_dead := 0, 0, 0
	for st, idx in c.parts {
		switch st {
		case .Pending:
			if idx < int(c.issued) { return false } // issued parts are contiguous from 1
		case .Issued:
			n_issued += 1
			if idx >= int(c.issued) { return false }
		case .Acked:
			n_acked += 1
			if idx >= int(c.issued) { return false }
		case .Dead:
			n_dead += 1
			if idx >= int(c.issued) { return false }
		}
	}
	if int(c.issued) != n_issued + n_acked + n_dead { return false }
	if int(c.issued) > len(c.parts) || c.issued > c.cfg.max_parts { return false }
	if c.in_flight != n_issued || c.in_flight < 0 || c.in_flight > c.cfg.workers { return false }
	if int(c.acked) != n_acked { return false }
	if c.bytes > u64(c.issued) * c.cfg.part_size { return false }
	for t in c.part_tries { if int(t) > c.cfg.retries { return false } }
	if c.req_retries > c.cfg.retries || c.attempts > c.cfg.retries + 1 { return false }
	if c.completes > c.cfg.retries + 1 || c.aborts > 1 { return false }
	// Authorization precedes any activity.
	if c.phase != .Init && !c.authorized && !(c.phase == .Failed && c.cause == .Denied) { return false }
	if !c.authorized && (c.issued > 0 || c.session != .None || c.bytes > 0) { return false }
	// Session ownership.
	if c.session == .Armed {
		#partial switch c.phase {
		case .Parts, .Completing, .Draining, .Aborting:
		case:
			return false
		}
	}
	if ctl_terminal(c) && (c.session == .Armed || c.in_flight != 0) { return false }
	if c.phase == .Aborting && (c.in_flight != 0 || c.session != .Armed || !c.failed) { return false }
	if c.phase == .Draining && (c.in_flight == 0 || !c.failed) { return false }
	if c.session == .Unknown && c.effect != .Session_Unknown { return false }
	if c.effect == .Session_Unknown && (c.session != .Unknown || !c.failed) { return false }
	// Completion evidence.
	if c.completes > 0 {
		if !c.eof_seen || !c.verified || c.issued < 1 || c.acked != c.issued || n_dead != 0 { return false }
	}
	if c.phase == .Completing && (c.failed || c.in_flight != 0 || c.session != .Armed) { return false }
	if c.phase == .Succeeded {
		if c.failed || c.effect != .Committed || c.abort != .Unneeded || c.aborts != 0 { return false }
		if c.completes > 0 {
			if c.session != .Disarmed { return false }
		} else if c.session != .None {
			return false
		}
	}
	// A proven commit never coexists with cleanup. It may be a failure only as a
	// terminal post-commit local failure (Commit_Local).
	if c.effect == .Committed && (c.abort != .Unneeded || c.session == .Armed) { return false }
	if c.effect == .Committed && c.failed {
		if c.phase != .Failed || c.cause != .Local || c.aborts != 0 { return false }
		if c.completes > 0 {
			if c.session != .Disarmed { return false }
		} else if c.session != .None {
			return false
		}
	}
	if c.effect == .Commit_Unknown && !c.failed { return false }
	if c.phase == .Failed && (!c.failed || c.cause == .None) { return false }
	if c.failed && c.cause == .None { return false }
	if c.abort != .Unneeded && (!c.failed || c.effect == .Committed || c.aborts != 1) { return false }
	if c.cancelled && !c.failed && c.phase != .Completing && c.phase != .Single_Put &&
	   c.phase != .Creating && c.phase != .Succeeded {
		return false
	}
	// A multipart commit needs the whole input.
	if c.phase == .Succeeded && c.completes > 0 && c.acked != c.issued { return false }
	return ctl_write_safe(c)
}
