package sigv4

// Allocation-failure sweep. Fail the Nth allocation for every N until the call
// succeeds, for every payload kind and with and without a trace. fill_trace
// runs last, so its rollback must free the already cloned headers or URL.

import "core:mem"
import "core:testing"

@(private = "file")
trace_equal :: proc(a, b: Trace) -> bool {
	same := a.canonical_request == b.canonical_request
	same = same && a.string_to_sign == b.string_to_sign
	same = same && a.signature == b.signature
	return same
}

@(private = "file")
sweep_payload :: proc(kind: Payload_Kind, body: []byte) -> Payload {
	switch kind {
	case .Body:
		return payload_body(body)
	case .Exact_Digest:
		return payload_exact_digest("E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855")
	case .Unsigned:
		return payload_unsigned()
	case .Streaming:
		return payload_streaming(1 << 20)
	}
	return payload_unsigned()
}

@(test)
test_allocation_failure_sweep_payloads_and_trace :: proc(t: ^testing.T) {
	hs := [?]Header{{"Range", "bytes=0-9"}, {"X-Amz-Meta-A", " a  b "}, {"Authorization", "old"}}
	req := Request{"PUT", "https://examplebucket.s3.amazonaws.com/a/%7E/b?z=1&a=2&a=1", hs[:]}
	body := transmute([]byte)string("payload")

	needed: [Payload_Kind][2]int
	for kind in Payload_Kind {
		pay := sweep_payload(kind, body)
		for with_trace in 0 ..< 2 {
			want_trace: Trace
			wp: ^Trace = &want_trace if with_trace == 1 else nil
			want, werr := sign_impl(req, test_creds("tok"), "us-east-1", pay, T_2013_05_24, context.allocator, wp)
			testing.expect_value(t, werr, Error.None)
			succeeded := false
			for n in 0 ..< 4000 {
				track: mem.Tracking_Allocator
				mem.tracking_allocator_init(&track, context.allocator)
				fa := Fail_Allocator {
					backing   = mem.tracking_allocator(&track),
					remaining = n,
				}
				a := mem.Allocator {
					procedure = fail_allocator_proc,
					data      = &fa,
				}
				got_trace: Trace
				gp: ^Trace = &got_trace if with_trace == 1 else nil
				head, err := sign_impl(req, test_creds("tok"), "us-east-1", pay, T_2013_05_24, a, gp)
				if err == .None {
					testing.expect_value(t, len(head.headers), len(want.headers))
					for i in 0 ..< min(len(head.headers), len(want.headers)) {
						testing.expect_value(t, head.headers[i], want.headers[i])
					}
					if with_trace == 1 {
						testing.expect(t, trace_equal(got_trace, want_trace))
						trace_destroy(&got_trace)
					}
					signed_head_destroy(&head)
					succeeded = true
					needed[kind][with_trace] = n
				} else {
					testing.expect_value(t, err, Error.Allocation)
					testing.expect(t, head.headers == nil)
					testing.expect(t, fa.failed)
					testing.expect_value(t, got_trace.canonical_request, "")
					testing.expect_value(t, got_trace.signature, "")
				}
				testing.expectf(
					t,
					len(track.allocation_map) == 0,
					"kind=%v trace=%d n=%d: %d live allocations",
					kind,
					with_trace,
					n,
					len(track.allocation_map),
				)
				testing.expect_value(t, len(track.bad_free_array), 0)
				mem.tracking_allocator_destroy(&track)
				if succeeded {
					break
				}
			}
			testing.expectf(t, succeeded, "kind=%v trace=%d never succeeded", kind, with_trace)
			if with_trace == 1 {
				trace_destroy(&want_trace)
			}
			signed_head_destroy(&want)
		}
		// The trace adds exactly three clones, so its rollback was exercised.
		testing.expect_value(t, needed[kind][1], needed[kind][0] + 3)
	}
	testing.expect_value(t, hs[2].value, "old")
}

@(test)
test_allocation_failure_presign_with_trace :: proc(t: ^testing.T) {
	ep := Endpoint{"http://localhost:9000/api///", "us-east-1", .Virtual_Host}
	want_trace: Trace
	want, werr := presign_impl(
		ep,
		test_creds("a+/="),
		"PUT",
		"examplebucket",
		"dir/é.txt",
		900,
		T_2013_05_24,
		context.allocator,
		&want_trace,
	)
	testing.expect_value(t, werr, Error.None)
	succeeded := false
	for n in 0 ..< 4000 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		fa := Fail_Allocator {
			backing   = mem.tracking_allocator(&track),
			remaining = n,
		}
		a := mem.Allocator {
			procedure = fail_allocator_proc,
			data      = &fa,
		}
		got_trace: Trace
		url, err := presign_impl(ep, test_creds("a+/="), "PUT", "examplebucket", "dir/é.txt", 900, T_2013_05_24, a, &got_trace)
		if err == .None {
			testing.expect_value(t, url, want)
			testing.expect(t, trace_equal(got_trace, want_trace))
			trace_destroy(&got_trace)
			presigned_url_destroy(url, a)
			succeeded = true
		} else {
			testing.expect_value(t, err, Error.Allocation)
			testing.expect_value(t, url, "")
			testing.expect_value(t, got_trace.canonical_request, "")
		}
		testing.expectf(t, len(track.allocation_map) == 0, "n=%d: %d live allocations", n, len(track.allocation_map))
		testing.expect_value(t, len(track.bad_free_array), 0)
		mem.tracking_allocator_destroy(&track)
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded, "never succeeded")
	trace_destroy(&want_trace)
	presigned_url_destroy(want)
}
