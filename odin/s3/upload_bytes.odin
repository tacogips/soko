#+build darwin
package s3

import "../sigv4"

// Uploads of bytes that the caller already holds. They share the controller, the workers and the
// requests of upload_file (multipart.odin). Only the source differs: every request sends a piece
// of the caller's memory, so there are no part buffers.

// BYTES_HASH_PIECE is how much is hashed between two looks at `cancel` and `progress`.
@(private = "file")
BYTES_HASH_PIECE :: 1 << 20

// upload_bytes uploads `data`: in one PUT up to multipart_threshold bytes, else in parts, at most
// `concurrency` at the same time. max_buffer_bytes is not read, because nothing is copied; the
// other options mean what they mean for upload_file.
//
// `data` is borrowed until the call returns and must not change before that. A change is not
// detected: Put_Result.sha256 may then differ from the object.
upload_bytes :: proc(c_: ^Client, bucket, key: string, data: []u8, opts: Upload_Options) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, {source = .Bytes, data = data}, opts, PROD_LIMITS)
}

// The variant with reduced protocol limits for tests.
@(private)
upload_bytes_limits :: proc(c_: ^Client, bucket, key: string, data: []u8, opts: Upload_Options, lim: Plan_Limits) -> (Put_Result, Upload_Failure) {
	return upload_impl(c_, bucket, key, {source = .Bytes, data = data}, opts, lim)
}

// flow_bytes sends one PUT, or creates the session and keeps up to `workers` parts in flight. The
// caller of the flow drains, joins the workers, and completes or aborts.
@(private)
flow_bytes :: proc(m: ^Mp) {
	data := m.from.data
	if m.plan.mode == .Single {
		m.stage = .Put
		if poll_cancel(m) { return }
		if !ctl_do(m, Ctl_Event{op = .Probe, flag = true}) { return }
		do_single(m, data)
		return
	}
	m.stage = .Create
	if poll_cancel(m) { return }
	if !ctl_do(m, Ctl_Event{op = .Begin_Create}) { return }
	if !do_create(m) { return }
	if m.cancel_seen { return }
	m.stage = .Part
	if m.plan.workers > 1 && !start_workers(m) {
		local_fail(m, .Allocation, .Part, 0, .Local)
		return
	}
	n_parts := u64(m.plan.part_count)
	for i in 1 ..= n_parts {
		s := acquire_slot(m)
		if s == nil || poll_cancel(m) { return }
		offset, length, ok := part_extent(m.size, m.plan.part_size, i)
		if !ok {
			local_fail(m, .Limit, .Part, u32(i), .Local)
			return
		}
		piece := data[int(offset):][:int(length)]
		s.buf = piece // a free slot belongs to this thread until dispatch
		if !dispatch(m, s, u32(i), len(piece), i == n_parts, false) { return }
		if !hash_piece(m, piece) { return }
	}
	wait_idle(m)
}

// hash_piece adds the piece to the hash of the whole upload, while the piece is on its way. It
// returns false once the upload has failed or was cancelled.
@(private = "file")
hash_piece :: proc(m: ^Mp, piece: []u8) -> bool {
	for rest := piece; len(rest) > 0; {
		if failed_now(m) || poll_cancel(m) { return false }
		report_acked(m)
		n := min(len(rest), BYTES_HASH_PIECE)
		sigv4.sha256_update(&m.sha, rest[:n])
		m.total += u64(n)
		rest = rest[n:]
	}
	return true
}
