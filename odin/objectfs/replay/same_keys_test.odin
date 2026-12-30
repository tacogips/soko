#+build darwin
package main

// Targeted tests for the replay driver's key-set comparison (review finding 3).
//   mise exec -- odin test odin/objectfs/replay -vet -out:"$(mise exec -- raven home --create)/objectfs-replay-test"

import "core:testing"

keys :: proc(xs: ..string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	for x in xs {
		append(&out, x)
	}
	return out
}

@(test)
test_same_keys_is_symmetric_set_equality :: proc(t: ^testing.T) {
	testing.expect(t, same_keys(keys(), keys()))
	testing.expect(t, same_keys(keys("k1"), keys("k1")))
	testing.expect(t, same_keys(keys("a", "b"), keys("b", "a")))
	testing.expect(t, !same_keys(keys("a"), keys("b")))
	testing.expect(t, !same_keys(keys("a"), keys("a", "b")))
	testing.expect(t, !same_keys(keys("a", "b"), keys("a")))
}

@(test)
test_same_keys_rejects_duplicates_on_either_side :: proc(t: ^testing.T) {
	// Same length, every element of `a` is in `b`, but `b` has a key `a` lacks.
	testing.expect(t, !same_keys(keys("a", "a"), keys("a", "b")))
	testing.expect(t, !same_keys(keys("a", "b"), keys("a", "a")))
	testing.expect(t, !same_keys(keys("a", "a"), keys("a", "a")))
}
