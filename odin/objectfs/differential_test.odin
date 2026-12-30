#+test
#+build darwin
package objectfs

// Differential tests. Each compares the implementation against an oracle that shares no code
// with it: brute-force byte scans, naive insertion sorts, a plain in-memory map, and the
// invalid-key table of the Rust adapter (`local_dir_adapter.rs`, path_traversal_and_invalid_keys_rejected).
// All randomness comes from a seeded generator so a failure reproduces from the seed alone.

import "core:fmt"
import "core:strings"
import "core:testing"

// SplitMix64.
Prng :: struct {
	state: u64,
}

prng_next :: proc(p: ^Prng) -> u64 {
	p.state += 0x9E3779B97F4A7C15
	z := p.state
	z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
	z = (z ~ (z >> 27)) * 0x94D049BB133111EB
	return z ~ (z >> 31)
}

prng_below :: proc(p: ^Prng, n: int) -> int {
	return int(prng_next(p) % u64(n))
}

// Unsigned bytewise comparison written out by hand (not strings.compare).
ref_cmp :: proc(a, b: string) -> int {
	n := min(len(a), len(b))
	for i in 0 ..< n {
		if a[i] != b[i] {
			if a[i] < b[i] {
				return -1
			}
			return 1
		}
	}
	if len(a) == len(b) {
		return 0
	}
	if len(a) < len(b) {
		return -1
	}
	return 1
}

// Insertion sort with duplicate removal.
ref_sorted_unique :: proc(keys: []string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	for k in keys {
		pos := len(out)
		dup := false
		for j in 0 ..< len(out) {
			c := ref_cmp(k, out[j])
			if c == 0 {
				dup = true
				break
			}
			if c < 0 {
				pos = j
				break
			}
		}
		if !dup {
			inject_at(&out, pos, k)
		}
	}
	return out
}

// Keys strictly after `cursor` (when nonempty), at most `limit`, and whether more remain.
ref_page :: proc(sorted: []string, cursor: string, limit: int) -> (page: [dynamic]string, truncated: bool) {
	page = make([dynamic]string, context.temp_allocator)
	if limit <= 0 {
		return page, false
	}
	eligible := make([dynamic]string, context.temp_allocator)
	for k in sorted {
		if len(cursor) == 0 || ref_cmp(k, cursor) > 0 {
			append(&eligible, k)
		}
	}
	if len(eligible) > limit {
		append(&page, ..eligible[:limit])
		return page, true
	}
	append(&page, ..eligible[:])
	return page, false
}

strings_equal :: proc(a, b: []string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

gen_key :: proc(p: ^Prng) -> string {
	alphabet := [?]string{"a", "b", "/", ".", "\xc3\xa9", "\xff", "A"}
	b := strings.builder_make(context.temp_allocator)
	n := 1 + prng_below(p, 5)
	for _ in 0 ..< n {
		strings.write_string(&b, alphabet[prng_below(p, len(alphabet))])
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------
// Pure algorithms against brute force
// ---------------------------------------------------------------------------------------

@(test)
test_diff_range_select_against_byte_scan :: proc(t: ^testing.T) {
	bounds := []u64{0, 1, 2, 3, 4, 5, 6, 7, 8, max(u64) - 1, max(u64)}
	for size in u64(0) ..= 8 {
		for a in bounds {
			for b in bounds {
				// Oracle: visit every index and keep those inside the inclusive bounds.
				first: u64
				count: u64
				seen := false
				for i in u64(0) ..< size {
					if a <= i && i <= b {
						if !seen {
							first = i
							seen = true
						}
						count += 1
					}
				}
				off, n, ok := range_select(size, Range{a, b})
				if ok != seen {
					testing.expectf(t, false, "size %d [%d,%d]: ok=%v, oracle=%v", size, a, b, ok, seen)
					continue
				}
				if seen {
					testing.expectf(t, off == first && n == count, "size %d [%d,%d]: got (%d,%d), oracle (%d,%d)", size, a, b, off, n, first, count)
				}
			}
		}
	}
	// Sizes near the u64 ceiling cannot overflow: the oracle is closed-form there.
	off, n, ok := range_select(max(u64), Range{max(u64) - 1, max(u64)})
	testing.expect(t, ok && off == max(u64) - 1 && n == 1)
	off, n, ok = range_select(max(u64), Range{0, max(u64)})
	testing.expect(t, ok && off == 0 && n == max(u64))
	_, _, ok = range_select(max(u64), Range{max(u64), max(u64)})
	testing.expect(t, !ok)
	for size in ([]u64{0, 1, 6, max(u64) - 2, max(u64) - 1, max(u64)}) {
		for a in ([]u64{0, 1, 5, 6, max(u64) - 2, max(u64) - 1, max(u64)}) {
			for b in ([]u64{0, 1, 5, 6, max(u64) - 2, max(u64) - 1, max(u64)}) {
				want := a <= b && a < size
				last := min(u128(b), u128(size) - 1) if want else 0
				off, n, ok = range_select(size, Range{a, b})
				same := ok == want && (!want || (off == a && u128(n) == last - u128(a) + 1)) && (want || (off == 0 && n == 0))
				testing.expectf(t, same, "size %d [%d,%d]: %d %d %v", size, a, b, off, n, ok)
			}
		}
	}
}

@(test)
test_diff_sort_and_pagination_against_naive_model :: proc(t: ^testing.T) {
	r := Prng {
		state = 0x50C0_0B1E,
	}
	for round in 0 ..< 300 {
		n := prng_below(&r, 30)
		raw := make([dynamic]string, context.temp_allocator)
		for _ in 0 ..< n {
			append(&raw, gen_key(&r))
		}
		mine := make([dynamic]string, context.temp_allocator)
		append(&mine, ..raw[:])
		sort_unique_keys(&mine)
		ref := ref_sorted_unique(raw[:])
		if !strings_equal(mine[:], ref[:]) {
			testing.expectf(t, false, "round %d: sort_unique_keys differs from the insertion-sort oracle", round)
			continue
		}

		for _ in 0 ..< 12 {
			cursor := ""
			switch prng_below(&r, 3) {
			case 1:
				cursor = gen_key(&r)
			case 2:
				if len(ref) > 0 {
					cursor = ref[prng_below(&r, len(ref))]
				}
			}
			limit := prng_below(&r, 6) // includes 0
			lo, hi, truncated := page_bounds(mine[:], cursor, limit)
			want, want_trunc := ref_page(ref[:], cursor, limit)
			if hi < lo || hi > len(mine) || !strings_equal(mine[lo:hi], want[:]) || truncated != want_trunc {
				testing.expectf(t, false, "round %d cursor %q limit %d: got [%d,%d) trunc=%v, oracle %v trunc=%v", round, cursor, limit, lo, hi, truncated, want[:], want_trunc)
			}
		}

		// Draining with any positive limit reproduces the whole sorted set once.
		for limit in 1 ..= 4 {
			drained := make([dynamic]string, context.temp_allocator)
			cursor := ""
			for _ in 0 ..< 64 {
				lo, hi, truncated := page_bounds(mine[:], cursor, limit)
				append(&drained, ..mine[lo:hi])
				if !truncated {
					break
				}
				cursor = mine[hi - 1]
			}
			testing.expectf(t, strings_equal(drained[:], ref[:]), "round %d limit %d: drain differs", round, limit)
		}
	}
}

// ---------------------------------------------------------------------------------------
// Rust adapter contract: invalid keys fail on every operation, before any mutation
// ---------------------------------------------------------------------------------------

@(test)
test_diff_rust_invalid_key_table_on_every_operation :: proc(t: ^testing.T) {
	f := fixture_begin(t, "diff-rust-keys")
	defer fixture_end(&f)
	testing.expect(t, write_plain(fx_path(&f, "io/src.bin"), bs("payload")))

	bad := []string {
		"",
		"/leading.txt",
		"trailing/",
		"..",
		"../outside.txt",
		"a/../b.txt",
		"./a.txt",
		"a/./b.txt",
		"a//b.txt",
		"a\\b.txt",
		"a\x00b.txt",
	}
	for key in bad {
		what := fmt.tprintf("%q", key)
		_, found, herr := object_head(f.sc, key)
		testing.expect(t, !found)
		expect_err(t, herr, .Invalid_Input, fmt.tprintf("head %s", what))
		expect_err(t, get_err(f.sc, key), .Invalid_Input, fmt.tprintf("get %s", what))
		expect_err(t, object_delete(f.sc, key), .Invalid_Input, fmt.tprintf("delete %s", what))
		expect_err(t, put_err(f.sc, key, bs("x")), .Invalid_Input, fmt.tprintf("put %s", what))
		_, ferr := object_put_file(f.sc, key, f.io, "src.bin", "")
		expect_err(t, ferr, .Invalid_Input, fmt.tprintf("put_file %s", what))
		cl := Collect {
			data = make([dynamic]u8, context.temp_allocator),
		}
		_, serr := object_stream(f.sc, key, nil, collect_sink, &cl)
		expect_err(t, serr, .Invalid_Input, fmt.tprintf("stream %s", what))
		_, eerr := object_export(f.sc, key, nil, f.io, "exported.bin")
		expect_err(t, eerr, .Invalid_Input, fmt.tprintf("export %s", what))
	}
	// Nothing was created anywhere: the bucket is empty and the import directory holds only the source.
	testing.expect_value(t, len(dir_names(fx_path(&f, "store/bukko-library"))), 0)
	testing.expect_value(t, len(dir_names(fx_path(&f, "io"))), 1)
	testing.expect_value(t, len(dir_names(fx_path(&f, "outside"))), 0)
}

// ---------------------------------------------------------------------------------------
// Whole-store model: random operations against an in-memory map
// ---------------------------------------------------------------------------------------

// Pairwise "not a directory prefix of each other", so every put/delete is legal at any time.
MODEL_POOL := [?]string{"a", "ab", "a.b", "b/c", "b/d", "b/e/f", "b/e/g", "\xc3\xa9/x", "z/0", "z/1", "z/10"}
MODEL_PREFIXES := [?]string{"", "a", "a.", "b/", "b/e/", "b/e", "z/1", "\xc3\xa9", "q"}
MODEL_SIZES := [?]int{0, 1, 100, 65535, 65536, 65537, 140000}

model_expected_keys :: proc(model: map[string][]u8, prefix: string) -> [dynamic]string {
	present := make([dynamic]string, context.temp_allocator)
	for k in MODEL_POOL {
		if _, ok := model[k]; ok && strings.has_prefix(k, prefix) {
			append(&present, k)
		}
	}
	return ref_sorted_unique(present[:])
}

model_verify_listing :: proc(t: ^testing.T, sc: Scope, model: map[string][]u8, prefix: string, limit: int, tag: string) {
	expected := model_expected_keys(model, prefix)
	got := make([dynamic]string, context.temp_allocator)
	token := ""
	for _ in 0 ..< 64 {
		page, err := object_list(sc, List_Request{prefix = prefix, continuation_token = token, max_keys = u32(limit)})
		expect_err(t, err, .None, fmt.tprintf("%s list %q", tag, prefix))
		if err != .None {
			return
		}
		for e in page.entries {
			append(&got, strings.clone(e.key, context.temp_allocator))
			want, present := model[e.key]
			testing.expectf(t, present && e.meta.size == u64(len(want)), "%s: listed %q with wrong size %d", tag, e.key, e.meta.size)
		}
		more := page.truncated
		token = strings.clone(page.next_token, context.temp_allocator)
		testing.expectf(t, more == (len(token) > 0), "%s: truncated=%v but token=%q", tag, more, token)
		if more {
			testing.expectf(t, len(page.entries) == limit, "%s: interior page has %d entries, limit %d", tag, len(page.entries), limit)
		}
		list_page_destroy(&page, context.allocator)
		if !more {
			break
		}
	}
	testing.expectf(t, strings_equal(got[:], expected[:]), "%s prefix %q limit %d: listed %v, model %v", tag, prefix, limit, got[:], expected[:])
}

model_verify_all :: proc(t: ^testing.T, sc: Scope, model: map[string][]u8, tag: string) {
	for k in MODEL_POOL {
		want, present := model[k]
		meta, found, herr := object_head(sc, k)
		expect_err(t, herr, .None, fmt.tprintf("%s head %q", tag, k))
		testing.expectf(t, found == present, "%s head %q: found=%v, model=%v", tag, k, found, present)
		if found && present {
			testing.expect_value(t, meta.size, u64(len(want)))
			testing.expectf(t, meta.etag == md5_hex(want, context.temp_allocator), "%s head %q: etag %s", tag, k, meta.etag)
		}
		if found {
			m := meta
			object_meta_destroy(&m, context.allocator)
		}
		if present {
			expect_get(t, sc, k, want)
		} else {
			expect_err(t, get_err(sc, k), .Not_Found, fmt.tprintf("%s get %q", tag, k))
		}
	}
	for prefix, i in MODEL_PREFIXES {
		model_verify_listing(t, sc, model, prefix, 1 + i % 4, tag)
	}
	model_verify_listing(t, sc, model, "", 1000, tag)
}

@(test)
test_diff_store_against_in_memory_model :: proc(t: ^testing.T) {
	f := fixture_begin(t, "diff-model")
	defer fixture_end(&f)

	model := make(map[string][]u8, context.temp_allocator)
	r := Prng {
		state = 0xB0CC0,
	}
	for step in 0 ..< 300 {
		key := MODEL_POOL[prng_below(&r, len(MODEL_POOL))]
		switch op := prng_below(&r, 10); op {
		case 0, 1, 2, 3:
			data := pattern(MODEL_SIZES[prng_below(&r, len(MODEL_SIZES))], step)
			res, err := object_put_bytes(f.sc, key, data, "")
			expect_err(t, err, .None, fmt.tprintf("step %d put %q", step, key))
			if err == .None {
				testing.expect_value(t, res.size, u64(len(data)))
				testing.expect_value(t, res.sha256, sha256_hex(data, context.temp_allocator))
				testing.expect_value(t, res.etag, md5_hex(data, context.temp_allocator))
				put_result_destroy(&res, context.allocator)
				model[key] = data
			}
		case 4:
			expect_err(t, object_delete(f.sc, key), .None, fmt.tprintf("step %d delete %q", step, key))
			delete_key(&model, key)
		case 5, 6:
			want, present := model[key]
			if present {
				expect_get(t, f.sc, key, want)
			} else {
				expect_err(t, get_err(f.sc, key), .Not_Found, fmt.tprintf("step %d get %q", step, key))
			}
		case 7:
			_, present := model[key]
			found, herr := head_status(f.sc, key)
			expect_err(t, herr, .None, fmt.tprintf("step %d head %q", step, key))
			testing.expectf(t, found == present, "step %d head %q: found=%v, model=%v", step, key, found, present)
		case:
			prefix := MODEL_PREFIXES[prng_below(&r, len(MODEL_PREFIXES))]
			model_verify_listing(t, f.sc, model, prefix, 1 + prng_below(&r, 4), fmt.tprintf("step %d", step))
		}
		if step % 75 == 74 {
			model_verify_all(t, f.sc, model, fmt.tprintf("checkpoint %d", step))
		}
	}
	model_verify_all(t, f.sc, model, "final")

	// Reopening reads the same on-disk state, writable and read-only.
	fixture_reopen(&f, false)
	model_verify_all(t, f.sc, model, "reopened")
	fixture_reopen(&f, true)
	model_verify_all(t, f.sc, model, "read-only")

	// Raw layout oracle: every modelled object is a plain file at <root>/<bucket>/<key>.
	for k, want in model {
		testing.expectf(t, file_equals(fx_path(&f, fmt.tprintf("store/bukko-library/%s", k)), want), "%q is not at its layout path", k)
	}
	for dir in ([]string{"store/bukko-library", "store/bukko-library/b", "store/bukko-library/b/e", "store/bukko-library/z"}) {
		testing.expect(t, count_stages(&f, dir) <= 0)
	}
}
