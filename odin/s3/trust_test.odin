#+test
package s3

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

@(test)
test_ca_bundle_validation :: proc(t: ^testing.T) {
	bundle := TEST_CA_A + "\nArbitrary text between blocks.\n" + TEST_CA_B
	store, err := trust_create(bundle, nil, context.allocator)
	defer trust_destroy(store)
	testing.expect_value(t, err, Error.None)
	if store != nil { testing.expect_value(t, len(store.store.roots), 2) }
	testing.expect_value(t, ca_bundle_check(TEST_CA_A, nil), Error.None)

	bad_bundles := [?]string{
		"", "  \n ", "text only", "-----BEGIN CERTIFICATE-----\n",
		"-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n",
		"-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n",
		"-----BEGIN CERTIFICATE----\n" + TEST_CA_A,
		TEST_CA_A + "-----END CERTIFICATE-----\n",
		TEST_CA_A + "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n",
	}
	for bad in bad_bundles {
		testing.expect_value(t, ca_bundle_check(bad, nil), Error.Invalid_Input)
	}
	testing.expect_value(t, ca_bundle_check(TEST_CA_A, "other.pem"), Error.Invalid_Input)

	dir := fresh_dir("ca-bundle")
	defer os.remove_all(dir)
	path, alloc_error := strings.concatenate({dir, "/root.pem"}, context.allocator)
	if alloc_error != nil { testing.expect(t, false, "fixture path allocation"); return }
	defer delete(path, context.allocator)
	testing.expect_value(t, ca_bundle_check(nil, path), Error.File_Io)
	testing.expect_value(t, ca_bundle_check(nil, dir), Error.File_Io)
	if !testing.expect(t, os.write_entire_file(path, transmute([]u8)bundle) == nil, "write CA bundle") { return }
	testing.expect_value(t, ca_bundle_check(nil, path), Error.None)

	too_big, ae := make([]u8, CA_BUNDLE_MAX + 1, context.allocator)
	if ae != nil { testing.expect(t, false, "oversize fixture allocation"); return }
	defer delete(too_big, context.allocator)
	testing.expect_value(t, ca_bundle_check(string(too_big), nil), Error.Limit)
	if !testing.expect(t, os.write_entire_file(path, too_big) == nil, "write oversized bundle") { return }
	testing.expect_value(t, ca_bundle_check(nil, path), Error.Limit)
}

@(test)
test_ca_bundle_allocation_faults :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fault := Fault{inner = mem.tracking_allocator(&track)}
	allocator := fault_allocator(&fault)
	bundle := TEST_CA_A + TEST_CA_B
	testing.expect_value(t, ca_bundle_check(bundle, nil, allocator), Error.None)
	testing.expect_value(t, len(track.allocation_map), 0)
	count := fault.count
	for index in 1 ..= count {
		fault.count = 0
		fault.fail_at = index
		testing.expect_value(t, ca_bundle_check(bundle, nil, allocator), Error.Allocation)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

@(private = "file")
Dial_Log :: struct {
	calls: int,
	stores: [2]rawptr,
	limits: [2]http.Limits,
	errors: [2]http.Error,
	phases: [2]http.Phase,
	tick: i64,
}

@(private = "file")
record_trust_dial :: proc(store: rawptr, _: ^http.Target, limits: http.Limits) -> (http.Conn, http.Error, http.Phase) {
	// lifetime: the test case owns the log through both synchronous dials.
	log := (^Dial_Log)(context.user_ptr)
	index := log.calls
	log.calls += 1
	if index >= len(log.stores) { return {}, .Connect, .Dial }
	log.stores[index] = store
	log.limits[index] = limits
	log.tick += i64(2 * time.Millisecond)
	return {}, log.errors[index], log.phases[index]
}

@(test)
test_ca_bundle_dial_fallback :: proc(t: ^testing.T) {
	limits := http.default_limits()
	initial :: i64(13 * time.Millisecond)
	fixtures := [?]struct {
		tls: bool,
		first, second: http.Error,
		first_phase: http.Phase,
		want: http.Error,
		calls: int,
		exhausted: bool,
	}{
		{true, .None, .None, .Handshake, .None, 1, false},
		{true, .Tls_Validation, .None, .Handshake, .None, 2, false},
		{true, .Tls_Validation, .Tls_Validation, .Handshake, .Tls_Validation, 2, false},
		{true, .Timeout, .None, .Handshake, .Timeout, 1, false},
		{true, .Tls_Validation, .None, .Dial, .Tls_Validation, 1, false},
		{true, .Tls_Validation, .None, .Handshake, .Timeout, 1, true},
		{false, .None, .None, .Dial, .None, 1, false},
	}
	for fixture in fixtures {
		log := Dial_Log{errors = {fixture.first, fixture.second}, phases = {fixture.first_phase, .Handshake}, tick = initial}
		trust := Trust{dial = record_trust_dial, tick = proc() -> i64 {
			// lifetime: the test case owns the context log through trust_dial.
			return (^Dial_Log)(context.user_ptr).tick
		}}
		target := http.Target{tls = fixture.tls}
		// lifetime: this invocation owns the context log.
		saved_user := context.user_ptr
		context.user_ptr = &log
		dial_limits := limits
		if fixture.exhausted { dial_limits.connect = 2 * time.Millisecond }
		conn, e, _ := trust_dial(&trust, &target, dial_limits)
		context.user_ptr = saved_user
		testing.expect_value(t, e, fixture.want)
		testing.expect_value(t, log.calls, fixture.calls)
		testing.expect_value(t, log.stores[0], rawptr(&trust.store) if fixture.tls else nil)
		if fixture.calls == 2 {
			testing.expect(t, log.stores[1] == nil, "second dial uses the system store")
			testing.expect_value(t, log.limits[1].connect, limits.connect - 2 * time.Millisecond)
			testing.expect_value(t, log.limits[1].request, limits.request - 2 * time.Millisecond)
		}
		if fixture.tls && e == .None { testing.expect_value(t, conn.start, Maybe(i64)(initial)) }
	}
}

@(test)
test_transport_hook_keeps_ca_bundle :: proc(t: ^testing.T) {
	log := Dial_Log{errors = {.Connect, .None}, phases = {.Dial, .Handshake}}
	trust := Trust{dial = record_trust_dial, tick = proc() -> i64 {
		// lifetime: the test case owns the context log through do_transport.
		return (^Dial_Log)(context.user_ptr).tick
	}}
	client := Client{trust = &trust, allocator = context.allocator}
	client.hooks = {user = &client, transport = proc(user: rawptr, req: http.Request, allocator: mem.Allocator) -> (http.Response, http.Failure) {
		// lifetime: the test case owns the client through do_transport.
		return client_transport((^Client)(user), req, allocator)
	}}
	// lifetime: this invocation owns the context log.
	saved_user := context.user_ptr
	context.user_ptr = &log
	// The reserved name keeps a transport that ignores the bundle away from any real server.
	response, failure := do_transport(&client, http.new_request(.GET, "https://bucket.invalid/key"))
	context.user_ptr = saved_user
	if failure.err == .None { http.response_destroy(&response) }
	testing.expect_value(t, failure.err, http.Error.Connect)
	testing.expect_value(t, log.calls, 1)
	testing.expect(t, log.stores[0] == rawptr(&trust.store), "the hook dials with the configured bundle")
}
