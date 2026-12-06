package spell

// A number hashes by its residue modulo 2^61-1, so a double, a big integer and the decimal text of one value agree.
@(private = "file")
RESIDUE_MOD :: u64((1 << 61) - 1)

@(require_results)
mix64 :: #force_inline proc "contextless" (x: u64) -> u64 {
	x := x
	x = (x ~ (x >> 30)) * 0xbf58476d1ce4e5b9
	x = (x ~ (x >> 27)) * 0x94d049bb133111eb
	return x ~ (x >> 31)
}

// `v` mod 2^61-1 by two Mersenne folds. Invariant: `v < 2^122 - 2^61`.
@(require_results)
residue :: #force_inline proc "contextless" (v: u128) -> u64 {
	r := (v & u128(RESIDUE_MOD)) + (v >> 61)
	r = (r & u128(RESIDUE_MOD)) + (r >> 61)
	return 0 if u64(r) == RESIDUE_MOD else u64(r)
}

// The hash of an integer of sign `neg` whose magnitude has residue `rem`.
@(require_results)
residue_hash :: #force_inline proc "contextless" (neg: bool, rem: u64) -> u64 {
	return mix64(rem ~ (0x5555555555555555 if neg else 0xAAAAAAAAAAAAAAAA))
}

// The hash of an integer spelled as decimal text.
@(require_results)
decimal_hash :: proc "contextless" (s: string) -> u64 {
	neg, digits := decimal_parts(s)
	acc: u64
	for c in transmute([]u8)digits {
		acc = residue(u128(acc) * 10 + u128(c - '0'))
	}
	return residue_hash(neg, acc)
}

// The hash of an integral `f` too large for `i64`, which is `m * 2^exp` with `m < 2^53` and `exp > 0`.
@(require_results)
integral_double_hash :: proc "contextless" (f: f64) -> u64 {
	bits := transmute(u64)abs(f)
	m := (u64(1) << 52) | (bits & ((u64(1) << 52) - 1))
	exp := int((bits >> 52) & 0x7FF) - 1023 - 52
	// 2^61 is 1 mod 2^61-1, so only the exponent mod 61 matters, and m < 2^53 < 2^61-1.
	rem := residue(u128(m) << uint(exp % 61))
	return residue_hash(f < 0, rem)
}
