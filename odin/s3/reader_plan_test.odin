#+test
package s3

import "core:math/bits"
import "core:mem"
import "core:testing"
import "spans"

@(private = "file")
SMALL :: 6 // bytes of the object; a set of bytes is a mask

@(private = "file")
Set_Plan :: struct {
	first, last: [3]uint,
	n:           int,
	of:          [3]int, // request of each range, -1 for an empty one
	total:       u64,
}

@(private = "file")
mask_of :: proc(first, last: uint) -> u32 { return (u32(1) << (last + 1) - 1) &~ (u32(1) << first - 1) }

// set_plan plans on sets of bytes. It shares nothing with read_plan: it looks for the next range by
// scanning, and counts what nobody asks for as bits.
@(private = "file")
set_plan :: proc(wants: []Read_Range, l: spans.Limits) -> (p: Set_Plan) {
	used: [3]bool
	asked: u32
	for &o in p.of { o = -1 }
	for {
		best := -1
		for w, i in wants {
			if used[i] || w.length == 0 { continue }
			if best < 0 || w.offset < wants[best].offset ||
			   w.offset == wants[best].offset && w.length < wants[best].length { best = i }
		}
		if best < 0 { break }
		used[best] = true
		first := uint(wants[best].offset)
		last := first + uint(wants[best].length) - 1
		mine := mask_of(first, last)
		joins := false
		if p.n > 0 {
			k := p.n - 1
			now := mask_of(p.first[k], p.last[k])
			grown := mask_of(p.first[k], max(p.last[k], last))
			new_holes := grown &~ (now | mine)
			joins = grown == now ||
				u64(bits.count_ones(grown)) <= l.span &&
				u64(bits.count_ones(new_holes)) <= l.gap &&
				u64(bits.count_ones(grown &~ (asked | mine))) <= l.extra
			if joins {
				p.last[k] = max(p.last[k], last)
				asked |= mine
			}
		}
		if !joins {
			p.first[p.n], p.last[p.n] = first, last
			p.n += 1
			asked = mine
		}
		p.of[best] = p.n - 1
	}
	for k in 0 ..< p.n { p.total += u64(p.last[k] - p.first[k] + 1) }
	return
}

@(private = "file")
same_plan :: proc(wants: []Read_Range, l: spans.Limits, allocator: mem.Allocator) -> bool {
	want := set_plan(wants, l)
	got, e := read_plan(wants, l, want.total, allocator)
	if e != .None || got.count != want.n || len(got.places) != len(wants) { return false }
	for s, k in got.list[:got.count] {
		if s.first != u64(want.first[k]) || s.last != u64(want.last[k]) { return false }
	}
	for w, i in wants {
		if w.length == 0 { continue }
		k := want.of[i]
		if got.places[i] != (Read_Place{k, w.offset - u64(want.first[k])}) { return false }
	}
	if want.total == 0 || len(wants) == 3 { return true } // the sum is counted span by span: two are enough
	_, e = read_plan(wants, l, want.total - 1, allocator)
	return e == .Limit
}

// Every list of up to three ranges in an object of 6 bytes, on every mix of the limits 0, 1, 2 and 6.
// One test for each gap, so that they run at the same time.
@(test)
test_pinned_plan_gap_0 :: proc(t: ^testing.T) { every_list(t, 0) }
@(test)
test_pinned_plan_gap_1 :: proc(t: ^testing.T) { every_list(t, 1) }
@(test)
test_pinned_plan_gap_2 :: proc(t: ^testing.T) { every_list(t, 2) }
@(test)
test_pinned_plan_gap_6 :: proc(t: ^testing.T) { every_list(t, SMALL) }

@(private = "file")
every_list :: proc(t: ^testing.T, gap: u64) {
	all: [28]Read_Range
	n := 0
	for offset in 0 ..= u64(SMALL) {
		for length in 0 ..= u64(SMALL) - offset {
			all[n] = {offset, length}
			n += 1
		}
	}
	testing.expect_value(t, n, len(all))
	memory: [2048]u8
	arena: mem.Arena
	mem.arena_init(&arena, memory[:])
	allocator := mem.arena_allocator(&arena)
	sizes := [?]u64{0, 1, 2, SMALL}
	count := 0
	for span in sizes { for extra in sizes {
		l := spans.Limits{gap = gap, span = span, extra = extra}
		for length in 0 ..= 3 {
			lists := 1
			for _ in 0 ..< length { lists *= len(all) }
			for code in 0 ..< lists {
				wants: [3]Read_Range
				rest := code
				for i in 0 ..< length {
					wants[i] = all[rest % len(all)]
					rest /= len(all)
				}
				mem.arena_free_all(&arena)
				if !same_plan(wants[:length], l, allocator) {
					testing.expectf(t, false, "%v on %v", wants[:length], l)
					return
				}
				count += 1
			}
		}
	} }
	testing.expect_value(t, count, 16 * (1 + 28 + 28 * 28 + 28 * 28 * 28))
}

@(test)
test_pinned_plan_allocations :: proc(t: ^testing.T) {
	wants := [?]Read_Range{{4, 2}, {0, 1}, {2, 0}}
	failed := 0
	for k in 1 ..= 4 {
		f := Fault{fail_at = k, inner = context.allocator}
		p, e := read_plan(wants[:], {}, 10, fault_allocator(&f))
		testing.expect(t, e == .None || e == .Allocation && p.list == nil && p.places == nil)
		if e != .None { failed += 1 }
		read_plan_destroy(&p)
	}
	testing.expect_value(t, failed, 3)
}
