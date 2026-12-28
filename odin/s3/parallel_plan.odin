package s3

DEFAULT_PART_SIZE :: u64(4 << 20)
MIN_PART_SIZE :: u64(64 << 10)
MAX_PART_SIZE :: u64(1 << 30)
DEFAULT_PARALLEL_ABOVE :: u64(8 << 20)
DEFAULT_DOWNLOAD_WORKERS :: 8
MAX_DOWNLOAD_WORKERS :: 64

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
	return length > opts.parallel_above && length > opts.part_size
}

@(private)
part_count :: proc(length, part_size: u64) -> u64 {
	return ceil_div(length, part_size)
}

// The caller supplies an index below part_count and a positive part size.
@(private)
part_bounds :: proc(length, part_size, index: u64) -> Resolved_Range {
	first := index * part_size
	count := min(part_size, length - first)
	return {first = first, last = first + count - 1, length = count}
}
