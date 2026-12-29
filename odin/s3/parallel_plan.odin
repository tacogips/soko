package s3

DEFAULT_PART_SIZE :: u64(4 << 20)
MIN_PART_SIZE :: u64(64 << 10)
MAX_PART_SIZE :: u64(1 << 30)
DEFAULT_PARALLEL_ABOVE :: u64(8 << 20)
DEFAULT_DOWNLOAD_WORKERS :: 8
MAX_DOWNLOAD_WORKERS :: 64

// max_bytes, part_size, parallel_above and expected_sha256 speak about the wanted bytes: the
// range if one is given, else the object.
Parallel_Options :: struct {
	if_none_match: Maybe(string),
	max_bytes: u64, // zero: no cap
	part_size: u64, // zero: default
	parallel_above: u64, // zero: default
	workers: int, // zero: default
	expected_sha256: Maybe(string), // exactly 64 lowercase hex digits
	cancel: Upload_Cancel, // called only on the calling thread
	cancel_user: rawptr, // lifetime: borrowed from the caller for the download
	durable: bool,
	range: Maybe(Range_Spec), // nil: the whole object
	restarts: int, // new rounds allowed after the object changed, up to MAX_DOWNLOAD_RESTARTS
	// Keep the parts of a failed or killed call beside dest, and go on with them in the next one.
	// Then everything but an empty object goes by parts. download_discard removes what is left.
	resume: bool,
	progress: Transfer_Progress,
	progress_user: rawptr, // lifetime: borrowed from the caller for the download
	// Compare the file with the SHA-256 that the server states for the object; without a range only.
	checksum: bool,
}

@(private)
resolve_parallel_options :: proc(opts: Parallel_Options, min_part: u64) -> (Parallel_Options, Error) {
	o := opts
	if o.part_size == 0 { o.part_size = DEFAULT_PART_SIZE }
	if o.parallel_above == 0 { o.parallel_above = DEFAULT_PARALLEL_ABOVE }
	if o.workers == 0 { o.workers = DEFAULT_DOWNLOAD_WORKERS }
	if o.part_size < min_part || o.part_size > MAX_PART_SIZE || o.workers < 1 || o.workers > MAX_DOWNLOAD_WORKERS {
		return {}, .Invalid_Input
	}
	if !restarts_ok(o.restarts) { return {}, .Invalid_Input }
	if wanted, has := o.range.?; has {
		if e := validate_range_spec(wanted); e != .None { return {}, e }
	}
	if digest, has := o.expected_sha256.?; has {
		if len(digest) != 64 { return {}, .Invalid_Input }
		for b in transmute([]u8)digest {
			if !(b >= '0' && b <= '9') && !(b >= 'a' && b <= 'f') { return {}, .Invalid_Input }
		}
	}
	return o, .None
}

@(private)
use_parts :: proc(length: u64, opts: Parallel_Options) -> bool {
	if opts.resume { return length > 0 }
	return length > opts.parallel_above && length > opts.part_size
}
