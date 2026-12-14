package sigv4

import "core:testing"

// Correspondence check for proofs/Sort.lean: the production merge sort must
// return a sorted permutation of its input. Verified exhaustively for every
// sequence of length 0..6 over a four-symbol alphabet that includes
// duplicates (multiplicities must be preserved).

@(private = "file")
Item :: struct {
	name:  string,
	value: string,
}

@(private = "file")
item_less :: proc(a, b: Item) -> bool {
	if a.name != b.name {
		return a.name < b.name
	}
	return a.value < b.value
}

@(test)
test_merge_sort_is_sorted_permutation :: proc(t: ^testing.T) {
	alphabet := [4]Item{{"a", "1"}, {"a", "2"}, {"b", ""}, {"", "z"}}
	for length in 0 ..= 6 {
		total := 1
		for _ in 0 ..< length {
			total *= 4
		}
		for code in 0 ..< total {
			input := make([]Item, length, context.allocator)
			defer delete(input)
			counts: [4]int
			c := code
			for i in 0 ..< length {
				input[i] = alphabet[c % 4]
				counts[c % 4] += 1
				c /= 4
			}
			err := merge_sort(input, item_less, context.allocator)
			testing.expect_value(t, err, Error.None)
			for i in 1 ..< length {
				testing.expect(t, !item_less(input[i], input[i - 1]))
			}
			after: [4]int
			for it in input {
				for k in 0 ..< 4 {
					if it == alphabet[k] {
						after[k] += 1
					}
				}
			}
			testing.expect_value(t, after, counts)
		}
	}
}

@(test)
test_merge_sort_large_reverse :: proc(t: ^testing.T) {
	n := 1000
	input := make([]Item, n, context.allocator)
	defer delete(input)
	names := make([]string, n, context.allocator)
	defer delete(names)
	// Two-letter names in descending order (the 676 distinct values repeat).
	for i in 0 ..< n {
		k := n - 1 - i
		b := make([]byte, 2, context.temp_allocator)
		b[0] = byte('a' + k / 26 % 26)
		b[1] = byte('a' + k % 26)
		input[i] = Item{string(b), ""}
	}
	testing.expect_value(t, merge_sort(input, item_less, context.allocator), Error.None)
	for i in 1 ..< n {
		testing.expect(t, !item_less(input[i], input[i - 1]))
	}
}
