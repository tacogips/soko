package http

// Pure checked arithmetic mirrored by proofs/Verified.lean.

// acc*base + d without u64 overflow. The test is `acc <= (MAX - d) / base`.
checked_step :: proc "contextless" (acc, base, d: u64) -> (v: u64, ok: bool) {
	if base == 0 { return 0, false }
	if acc > (max(u64) - d) / base { return 0, false }
	return acc * base + d, true
}

digit_value :: proc "contextless" (c: u8, base: u64) -> (d: u64, ok: bool) {
	switch {
	case c >= '0' && c <= '9': d = u64(c - '0')
	case base == 16 && c >= 'a' && c <= 'f': d = u64(c - 'a') + 10
	case base == 16 && c >= 'A' && c <= 'F': d = u64(c - 'A') + 10
	case: return 0, false
	}
	return d, d < base
}

// Nonempty unsigned digits only; no sign, space or list syntax.
parse_u64 :: proc "contextless" (s: string, base: u64) -> (v: u64, ok: bool) {
	if len(s) == 0 { return 0, false }
	for i in 0 ..< len(s) {
		d, dok := digit_value(s[i], base)
		if !dok { return 0, false }
		nv, sok := checked_step(v, base, d)
		if !sok { return 0, false }
		v = nv
	}
	return v, true
}

// committed + n <= limit, checked as n <= limit - committed.
consume :: proc "contextless" (limit, committed, n: u64) -> (c: u64, ok: bool) {
	if committed > limit || n > limit - committed { return committed, false }
	return committed + n, true
}
