#+test
#+build darwin
package s3

import "core:testing"
import layout "layout"

// The plan of an upload and the place of its parts come from the packages ./layout and ./parts.
// Here they are compared with the arithmetic that they replaced.

@(private = "file")
SMALL :: Plan_Limits{min_part = 2, max_part = 40, max_parts = 5, max_workers = 4}

@(private = "file")
old_plan :: proc(size: Maybe(u64), opts: Upload_Options, max_upload: u64, lim: Plan_Limits) -> (Upload_Plan, Error) {
	p, t := opts.part_size, opts.multipart_threshold
	if max_upload == 0 { return {}, .Invalid_Input }
	if lim.min_part == 0 || lim.max_part < lim.min_part || lim.max_parts == 0 || lim.max_workers < 1 { return {}, .Invalid_Input }
	if p < lim.min_part || p > lim.max_part { return {}, .Invalid_Input }
	if opts.concurrency < 1 || opts.concurrency > lim.max_workers { return {}, .Invalid_Input }
	if opts.max_buffer_bytes == 0 { return {}, .Invalid_Input }
	if t > lim.max_part { return {}, .Invalid_Input }
	if p > u64(max(int)) || t > u64(max(int)) { return {}, .Limit }
	s, known := size.?
	if !known {
		if t > p { return {}, .Invalid_Input }
		if p > min(opts.max_buffer_bytes, max_upload) { return {}, .Limit }
		return {mode = .Probe, part_size = p, workers = 1, buffer_bytes = p}, .None
	}
	if s <= t {
		if t > min(opts.max_buffer_bytes, max_upload) { return {}, .Limit }
		return {mode = .Single, part_size = p, workers = 1, buffer_bytes = t}, .None
	}
	m := u64(lim.max_parts)
	d := max(p, ceil_div(s, m))
	if d > lim.max_part || d > max_upload || d > u64(max(int)) { return {}, .Limit }
	n := ceil_div(s, d)
	if n < 1 || n > m { return {}, .Limit }
	w := min(u64(opts.concurrency), n)
	if d > opts.max_buffer_bytes / w { return {}, .Limit }
	return {mode = .Multipart, part_size = d, part_count = u32(n), workers = int(w), buffer_bytes = w * d}, .None
}

@(private = "file")
old_extent :: proc(size, d, i: u64) -> (offset, length: u64, ok: bool) {
	if d == 0 || i == 0 { return 0, 0, false }
	if i - 1 > max(u64) / d { return 0, 0, false }
	offset = (i - 1) * d
	if offset >= size { return 0, 0, false }
	return offset, min(d, size - offset), true
}

@(test)
test_upload_plan_equals_the_old_arithmetic :: proc(t: ^testing.T) {
	seen: [Error]int
	modes: [Upload_Mode]int
	compare :: proc(t: ^testing.T, size: Maybe(u64), o: Upload_Options, most: u64, lim: Plan_Limits) -> (Upload_Plan, Error) {
		got, ge := plan_core(size, o, most, lim)
		want, we := old_plan(size, o, most, lim)
		testing.expectf(t, got == want && ge == we, "%v %v %d: got %v %v, want %v %v", size, o, most, got, ge, want, we)
		return got, ge
	}
	for n in -1 ..= 400 {
		size: Maybe(u64)
		if n >= 0 { size = u64(n) }
		for part in ([?]u64{1, 2, 7, 40, 41}) {
			for threshold in ([?]u64{0, 7, 40, 41}) {
				for workers in ([?]int{0, 1, 3, 4, 5}) {
					for buffer in ([?]u64{0, 7, 39, 80, 120, 1 << 20}) {
						for most in ([?]u64{0, 6, 39, 1 << 20}) {
							o := Upload_Options{part_size = part, multipart_threshold = threshold, concurrency = workers, max_buffer_bytes = buffer}
							p, e := compare(t, size, o, most, SMALL)
							seen[e] += 1
							if e == .None { modes[p.mode] += 1 }
						}
					}
				}
			}
		}
	}
	testing.expect(t, seen[.None] > 0 && seen[.Limit] > 0 && seen[.Invalid_Input] > 0)
	for n in modes { testing.expect(t, n > 0) }

	// The edges of u64 and of int.
	top := max(u64)
	wide := Plan_Limits{min_part = 1, max_part = top, max_parts = max(u32), max_workers = 64}
	for size in ([?]u64{1, 2, 1 << 32 - 1, 1 << 32, 1 << 63 - 1, 1 << 63, top - 1, top}) {
		for part in ([?]u64{1, 1 << 31, 1 << 32, 1 << 63 - 1, 1 << 63, top}) {
			for parts_allowed in ([?]u32{1, 2, 10_000, max(u32)}) {
				for buffer in ([?]u64{1, 1 << 63, top - 1, top}) {
					for most in ([?]u64{1, 1 << 63 - 1, 1 << 63, top}) {
						lim := wide
						lim.max_parts = parts_allowed
						compare(t, size, {part_size = part, concurrency = 3, max_buffer_bytes = buffer}, most, lim)
					}
				}
			}
		}
	}
}

@(test)
test_part_extent_equals_the_old_arithmetic :: proc(t: ^testing.T) {
	same :: proc(t: ^testing.T, size, d, i: u64) {
		a, b, c := part_extent(size, d, i)
		x, y, z := old_extent(size, d, i)
		testing.expectf(t, a == x && b == y && c == z, "%d %d %d: got %d %d %v, want %d %d %v", size, d, i, a, b, c, x, y, z)
	}
	for size in u64(0) ..= 400 { for d in u64(0) ..= 40 { for i in u64(0) ..= 12 { same(t, size, d, i) } } }
	top := max(u64)
	edges := [?]u64{0, 1, 2, 3, 1 << 32, 1 << 63 - 1, 1 << 63, 1 << 63 + 1, top - 1, top}
	for size in edges { for d in edges { for i in edges { same(t, size, d, i) } } }
}

@(test)
test_ceil_div_equals_layout_pieces :: proc(t: ^testing.T) {
	for n in u64(0) ..= 400 { for d in u64(1) ..= 40 { testing.expect_value(t, ceil_div(n, d), layout.pieces(n, d)) } }
	top := max(u64)
	edges := [?]u64{1, 2, 3, 1 << 32, 1 << 63, top - 1, top}
	for n in edges { for d in edges { testing.expect_value(t, ceil_div(n, d), layout.pieces(n, d)) } }
}
