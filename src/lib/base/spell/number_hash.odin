package spell

// Integer hashing by residue mod 2^61 - 1, so doubles, big ints, and decimal strings of the same value match.

@(private = "file")
RESIDUE_MOD :: u64((1 << 61) - 1)

@(require_results)
mix64 :: #force_inline proc "contextless" (x: u64) -> u64 {
	x := x
	x = (x ~ (x >> 30)) * 0xbf58476d1ce4e5b9
	x = (x ~ (x >> 27)) * 0x94d049bb133111eb
	return x ~ (x >> 31)
}

@(require_results)
splitmix_next :: #force_inline proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9e3779b97f4a7c15
	return mix64(state^)
}

@(require_results)
splitmix_below :: #force_inline proc "contextless" (state: ^u64, n: int) -> int {
	return int(splitmix_next(state) % u64(max(n, 1)))
}

// `v mod (2^61 - 1)`, exact for all `u128` inputs.
@(require_results)
residue :: #force_inline proc "contextless" (v: u128) -> u64 {
	r := (v & u128(RESIDUE_MOD)) + (v >> 61)
	u := (u64(r) & RESIDUE_MOD) + u64(r >> 61)
	return u - RESIDUE_MOD if u >= RESIDUE_MOD else u
}

@(require_results)
residue_hash :: #force_inline proc "contextless" (neg: bool, rem: u64) -> u64 {
	return mix64(rem ~ (0x5555555555555555 if neg else 0xAAAAAAAAAAAAAAAA))
}

@(require_results)
decimal_hash :: proc "contextless" (s: string) -> u64 {
	neg, digits := decimal_parts(s)
	acc: u64
	for c in transmute([]u8)digits {
		acc = residue(u128(acc) * 10 + u128(c - '0'))
	}
	return residue_hash(neg, acc)
}

// Hash of an integral `f` too large for `i64` (`m * 2^exp` with `m < 2^53`, `exp > 0`).
@(require_results)
integral_double_hash :: proc "contextless" (f: f64) -> u64 {
	bits := transmute(u64)abs(f)
	m := (u64(1) << 52) | (bits & ((u64(1) << 52) - 1))
	exp := int((bits >> 52) & 0x7FF) - 1023 - 52
	// 2^61 ≡ 1 (mod 2^61 - 1), so only `exp % 61` matters.
	rem := residue(u128(m) << uint(exp % 61))
	return residue_hash(f < 0, rem)
}
