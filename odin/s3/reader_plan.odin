package s3

// Which requests a pinned reader sends for a list of ranges, and where each range lies in the
// answers. The rule that joins two ranges is the proved package ./spans; here are the sort and the
// loop over the ranges.

import "core:mem"
import "core:slice"
import "spans"

// Read_Place says where a range begins: byte `at` of the answer to request number `span`. It means
// nothing for an empty range.
@(private)
Read_Place :: struct {
	span: int,
	at:   u64,
}

@(private)
Read_Plan :: struct {
	list:      []spans.Span, // the requests are list[:count], in the order of the object; owned
	count:     int,
	places:    []Read_Place, // one for each range, in the caller's order; owned
	allocator: mem.Allocator,
}

@(private)
read_plan_destroy :: proc(p: ^Read_Plan) {
	delete(p.list, p.allocator)
	delete(p.places, p.allocator)
	p^ = {}
}

@(private = "file")
Read_Order :: struct {
	first, last: u64,
	index:       int, // of the caller
}

@(private = "file")
read_before :: proc(a, b: Read_Order) -> bool {
	if a.first != b.first { return a.first < b.first }
	return a.last < b.last // two equal ranges get the same place in either order
}

// read_plan joins the ranges, each of which ends in the object. Limit: the answers together would
// be longer than max_bytes. After an error the plan is empty.
@(private)
read_plan :: proc(wants: []Read_Range, l: spans.Limits, max_bytes: u64, allocator: mem.Allocator) -> (Read_Plan, Error) {
	p := Read_Plan{allocator = allocator}
	done := false
	defer if !done { read_plan_destroy(&p) } // a local: success returns a copy and leaves it alone
	filled := 0
	for w in wants { if w.length > 0 { filled += 1 } }
	ae: mem.Allocator_Error
	if p.places, ae = make([]Read_Place, len(wants), allocator); ae != nil { return {}, .Allocation }
	if p.list, ae = make([]spans.Span, filled, allocator); ae != nil { return {}, .Allocation }
	order, oe := make([]Read_Order, filled, allocator)
	if oe != nil { return {}, .Allocation }
	defer delete(order, allocator)

	n := 0
	for w, i in wants {
		if w.length == 0 { continue }
		order[n] = {first = w.offset, last = w.offset + (w.length - 1), index = i}
		n += 1
	}
	slice.sort_by(order, read_before)
	for o in order {
		w := wants[o.index]
		if p.count == 0 || !spans.add(&p.list[p.count - 1], w, l) {
			p.list[p.count] = spans.single(w)
			p.count += 1
		}
		// The first byte of a span never changes, so the place stays right when the span grows.
		p.places[o.index] = {span = p.count - 1, at = spans.place(p.list[p.count - 1], w)}
	}
	room := spans.Room{limit = max_bytes}
	for s in p.list[:p.count] { if !spans.take(&room, s) { return {}, .Limit } }
	done = true
	return p, .None
}
