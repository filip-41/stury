// `spell` is unused when `!runtime.HAS_RAND_BYTES` (freestanding wasm32).
#+vet !unused-imports
package tape

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"

// Shared path-step math, key comparison, key hashing, and read-option/budget gates used by readers, `demand`, and `build`.

// Result when a step cannot enter a value of `kind`: `.Missing` for null (matching jq), `.Wrong_Kind` otherwise.
@(require_results)
step_refused :: #force_inline proc "contextless" (kind: Kind) -> Presence {
	return .Missing if kind == .Null else .Wrong_Kind
}

// Resolves array index `i` (negative from the end) against `count` elements, returning false if out of bounds.
@(require_results)
index_in :: #force_inline proc "contextless" (i: i64, count: u64) -> (u64, bool) {
	if i < 0 {
		from_end := 0 - u64(i)
		return count - from_end, from_end <= count
	}
	return u64(i), u64(i) < count
}

// Furthest distance from the end reached by `s`'s negative `lo`/`hi` bounds, or 0 if forward-only.
@(require_results)
slice_reach :: #force_inline proc "contextless" (s: Slice) -> u64 {
	reach := u64(0) if s.lo >= 0 else u64(-i64(s.lo))
	if hi, bounded := s.hi.?; bounded && hi < 0 {
		reach = max(reach, u64(-i64(hi)))
	}
	return reach
}

// First element index past everything `s` can match without knowing array length, or `max(u64)` if unbounded / from-end.
@(require_results)
slice_cut :: proc "contextless" (s: Slice) -> u64 {
	if slice_reach(s) > 0 {
		return max(u64)
	}
	hi, bounded := s.hi.?
	cut := u64(0) if bounded && hi <= s.lo else u64(hi) if bounded else max(u64)
	if s.limit > 0 {
		cut = min(cut, u64(s.lo) + u64(s.limit))
	}
	return cut
}

// Reports whether `step` can descend into a container of `kind`.
@(require_results)
step_enters :: #force_inline proc "contextless" (step: Step, kind: Kind) -> bool {
	switch _ in step {
	case Name:
		return kind == .Object
	case Index, Slice:
		return kind == .Array
	case All, Descend:
		return kind == .Array || kind == .Object
	}
	return false
}

// Reports whether an `All` step with `limit` accepts child `index`. Under `.Last` (or any policy other than `.First`),
// an object member is not final until the object closes, so `limit` only truncates objects under `.First`.
@(require_results)
all_takes :: #force_inline proc "contextless" (limit: i32, index: u64, object: bool, dups: Duplicates) -> bool {
	return limit <= 0 || index < u64(limit) || object && dups != .First
}

// Clamps slice `s` against a known `count`-element range, returning `[from, to)`.
@(require_results)
slice_bounds :: proc "contextless" (s: Slice, count: i64) -> (from, to: i64) {
	from = max(i64(s.lo) + count if s.lo < 0 else i64(s.lo), 0)
	to = count
	if hi, bounded := s.hi.?; bounded {
		to = max(i64(hi) + count, 0) if hi < 0 else min(i64(hi), count)
	}
	if s.limit > 0 && to > from && to - from > i64(s.limit) {
		to = from + i64(s.limit)
	}
	return
}

// Reports whether slice `s` selects element `e` of a `count`-element array. When `count == 0` (length not yet known),
// returns true for any element that a negative bound might still include.
@(require_results)
slice_takes :: proc "contextless" (s: Slice, e, count: u64) -> bool {
	if count == 0 {
		hi, bounded := s.hi.?
		if s.lo >= 0 && (e < u64(s.lo) || s.limit > 0 && e - u64(s.lo) >= u64(s.limit)) {
			return false
		}
		return !bounded || hi < 0 || e < u64(hi)
	}
	from, to := slice_bounds(s, i64(count))
	return i64(e) >= from && i64(e) < to
}

// Bitmask pre-filter for a decoded key name `name`: returns false when no demanded key shares its length, first, or last byte.
@(require_results)
name_maybe :: #force_inline proc "contextless" (name: string, lengths, heads, tails: u64) -> bool #no_bounds_check {
	n := len(name)
	return lengths & (u64(1) << (uint(n) & 63)) != 0 && (n == 0 || (heads & (u64(1) << (uint(name[0]) & 63)) != 0 && tails & (u64(1) << (uint(name[n - 1]) & 63)) != 0))
}

// Effective duplicate-key policy for path and document reads: resolves `.Default` via `f.dups` (`.Last` if `f == nil`),
// and maps build-only (`.All`/`.Refuse`) or out-of-range values to `.Last`.
@(require_results)
read_dups :: #force_inline proc "contextless" (f: ^Format, dups: Duplicates) -> Duplicates {
	d := (f.dups if f != nil else .Last) if dups == .Default else dups
	return .Last if d == .All || d == .Refuse || d == .Default else d
}

// Depth past which unwinding out of a container settles all answers for path `x` (no more can arrive).
// Caller guarantees `dups` is resolved via `read_dups` (`.First`, `.Last`, or `.Group`).
@(require_results)
path_settles :: #force_inline proc "contextless" (x: Demand_Path, dups: Duplicates) -> u32 {
	return x.repeats if dups == .First else min(x.repeats, x.named)
}

// Depth past which unwinding makes all answers emitted so far for path `x` final (though more may still follow).
// Caller guarantees `dups` is resolved via `read_dups` (`.First`, `.Last`, or `.Group`).
@(require_results)
path_final :: #force_inline proc "contextless" (x: Demand_Path, dups: Duplicates) -> u32 {
	return x.takes_back if dups != .Last else min(x.takes_back, x.named)
}

// Reports whether scalar key `t` in `src` decodes to `name`. Matches any scalar kind by text (e.g. YAML `1` and `"1"`).
// Caller guarantees `t.lo + u64(t.n) <= u64(len(src))` when `!text_decodes(t)`, and `f != nil && f.same_text != nil` when it decodes.
@(require_results)
key_names :: #force_inline proc "contextless" (f: ^Format, src: []u8, t: Token, name: string) -> bool #no_bounds_check {
	if t.kind > .Plain {
		return false
	}
	if text_decodes(t) {
		if u64(len(name)) > u64(max(u32)) {
			return false
		}
		return f.same_text(src, t, transmute([]u8)name, {n = u32(len(name)), kind = .String})
	}
	n := len(name)
	if int(t.n) != n {
		return false
	}
	return raw_key_eq(raw_data(src)[t.lo:], raw_data(name), n)
}

// Inline equality check for two equal-length raw byte spans of at most 16 bytes, using branchless overlapping word loads.
// Split out from `raw_key_eq` so leaf lookup loops never emit SIMD `> 16` setup or stack spills.
// Caller guarantees `0 <= n <= 16` and that `a[:n]` and `b[:n]` are readable.
@(require_results)
raw_key_eq_short :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	switch {
	case n >= 8:
		return ((intrinsics.unaligned_load((^u64)(a)) ~ intrinsics.unaligned_load((^u64)(b))) |
			(intrinsics.unaligned_load((^u64)(a[n - 8:])) ~ intrinsics.unaligned_load((^u64)(b[n - 8:])))) == 0
	case n >= 4:
		return ((intrinsics.unaligned_load((^u32)(a)) ~ intrinsics.unaligned_load((^u32)(b))) |
			(intrinsics.unaligned_load((^u32)(a[n - 4:])) ~ intrinsics.unaligned_load((^u32)(b[n - 4:])))) == 0
	case n >= 2:
		return u32(intrinsics.unaligned_load((^u16)(a)) ~ intrinsics.unaligned_load((^u16)(b))) |
			u32(a[n - 1] ~ b[n - 1]) == 0
	}
	return n == 0 || a[0] == b[0]
}

// Inline equality check for two equal-length raw byte spans, using overlapping word loads up to 16 bytes
// and an out-of-line cold call above 16 bytes to keep caller loops spill-free.
// Caller guarantees `n >= 0` and that `a[:n]` and `b[:n]` are readable.
@(private, require_results)
raw_key_eq :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	if n <= 16 {
		return raw_key_eq_short(a, b, n)
	}
	return raw_key_eq_long(a, b, n)
}

@(private = "file", cold, require_results)
raw_key_eq_long :: #force_no_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	return string(a[:n]) == string(b[:n])
}

// Reports whether keys `a` and `b` represent the same object key (matching both kind and decoded text,
// so YAML `1` and `"1"` are distinct keys).
// Caller guarantees `a.lo + u64(a.n) <= u64(len(src))` and `b.lo + u64(b.n) <= u64(len(other))` when undecoded,
// and `f != nil && f.same_text != nil` when either key decodes.
@(require_results)
same_keys :: #force_inline proc "contextless" (f: ^Format, src: []u8, a: Token, other: []u8, b: Token) -> bool #no_bounds_check {
	if a.kind != b.kind {
		return false
	}
	decodes := (a.role == .Key || b.role == .Key) if a.kind == .Number else (a.spelling | b.spelling) & SPELLING_DECODE != 0
	if !decodes {
		return a.n == b.n && raw_key_eq(raw_data(src)[a.lo:], raw_data(other)[b.lo:], int(a.n))
	}
	return f.same_text(src, a, other, b)
}

// Returns a non-zero 64-bit hash seed from OS entropy when available, or `0` on targets without `rand_bytes`.
@(require_results)
random_seed :: proc "contextless" () -> u64 {
	when runtime.HAS_RAND_BYTES {
		x: u64
		runtime.rand_bytes((^[8]u8)(&x)[:])
		x = spell.mix64(x)
		return x if x != 0 else 1
	} else {
		return 0
	}
}

// Loop-free `text_hash` for short keys (`0 <= n <= 16`), keeping hot leaf lookup paths free of loop registers.
// Caller guarantees `0 <= n <= 16` and that `p[:n]` is readable.
@(private, require_results)
text_hash_short :: #force_inline proc "contextless" (p: [^]u8, n: int, seed: u64 = 0) -> u32 #no_bounds_check {
	return text_hash_short_init(p, n, text_hash_init(seed))
}

@(private, require_results)
text_hash_short_init :: #force_inline proc "contextless" (p: [^]u8, n: int, h_init: u64) -> u32 #no_bounds_check {
	h := h_init
	tail: u64
	if n >= 8 {
		h = text_hash_word(h, u64(intrinsics.unaligned_load((^u64le)(p))))
		if intrinsics.expect(n < 16, true) {
			if intrinsics.expect(n > 8, true) {
				tail = u64(intrinsics.unaligned_load((^u64le)(p[n - 8:]))) >> (uint(16 - n) << 3)
			}
		} else {
			h = text_hash_word(h, u64(intrinsics.unaligned_load((^u64le)(p[8:]))))
		}
		return text_hash_end(h, tail, n)
	}
	if n >= 4 {
		lo := u64(intrinsics.unaligned_load((^u32le)(p)))
		hi := u64(intrinsics.unaligned_load((^u32le)(p[n - 4:])))
		tail = lo | (hi << (8 * uint(n - 4)))
	} else if n > 0 {
		tail = u64(p[0]) | (u64(p[n >> 1]) << (8 * uint(n >> 1))) | (u64(p[n - 1]) << (8 * uint(n - 1)))
	}
	return text_hash_end(h, tail, n)
}

// Hashes a key's decoded text (excluding kind, since `Name` matches any scalar kind by text and tables disambiguate
// kinds via `same_keys`). `Format.key_hash` must agree with this function on decoded bytes.
@(require_results)
text_hash :: proc "contextless" (text: []u8, seed: u64 = 0) -> u32 #no_bounds_check {
	return text_hash_with_init(text, text_hash_init(seed))
}

@(private, require_results)
text_hash_with_init :: #force_inline proc "contextless" (text: []u8, h_init: u64) -> u32 #no_bounds_check {
	return u32(text_hash_raw(text, h_init) >> 32)
}

// 64-bit keyed hash of `text` under `seed`, sharing the core compression of `text_hash`.
@(require_results)
text_hash64 :: proc "contextless" (text: []u8, seed: u64 = 0) -> u64 #no_bounds_check {
	h := text_hash_raw(text, text_hash_init(seed))
	return h ~ (h >> 32)
}

@(private = "file", require_results)
text_hash_raw :: #force_inline proc "contextless" (text: []u8, h_init: u64) -> u64 #no_bounds_check {
	p, n := raw_data(text), len(text)
	h := h_init
	if n >= 8 {
		i := 0
		for {
			h = text_hash_word(h, u64(intrinsics.unaligned_load((^u64le)(p[i:]))))
			i += 8
			if n - i < 8 {
				break
			}
		}
		tail: u64
		if rem := uint(n) & 7; rem != 0 {
			tail = u64(intrinsics.unaligned_load((^u64le)(p[n - 8:]))) >> ((8 - rem) << 3)
		}
		return text_hash_end_raw(h, tail, n)
	}
	tail: u64
	if n >= 4 {
		lo := u64(intrinsics.unaligned_load((^u32le)(p)))
		hi := u64(intrinsics.unaligned_load((^u32le)(p[n - 4:])))
		tail = lo | (hi << (8 * uint(n - 4)))
	} else if n > 0 {
		tail = u64(p[0]) | (u64(p[n >> 1]) << (8 * uint(n >> 1))) | (u64(p[n - 1]) << (8 * uint(n - 1)))
	}
	return text_hash_end_raw(h, tail, n)
}

// `text_hash` of a text given a byte at a time, for a format that decodes a key as it hashes it.
Text_Hasher :: struct {
	h, tail: u64,
	n:       int,
}

@(require_results)
text_hasher :: #force_inline proc "contextless" (seed: u64 = 0) -> Text_Hasher {
	return {h = text_hash_init(seed)}
}

text_hash_byte :: #force_inline proc "contextless" (x: ^Text_Hasher, b: u8) {
	x.tail |= u64(b) << (8 * uint(x.n & 7))
	x.n += 1
	if x.n & 7 == 0 {
		x.h, x.tail = text_hash_word(x.h, x.tail), 0
	}
}

@(require_results)
text_hasher_end :: #force_inline proc "contextless" (x: ^Text_Hasher) -> u32 {
	return text_hash_end(x.h, x.tail, x.n)
}

@(private = "file")
TEXT_SEED :: u64(0x9E3779B97F4A7C15)

@(private, require_results)
text_hash_init :: #force_inline proc "contextless" (seed: u64) -> u64 {
	return TEXT_SEED ~ seed
}

@(private = "file", require_results)
text_hash_word :: #force_inline proc "contextless" (seed, word: u64) -> u64 {
	h := (seed ~ word) * TEXT_SEED
	return h ~ (h >> 29)
}

@(private = "file", require_results)
text_hash_end_raw :: #force_inline proc "contextless" (seed, tail: u64, n: int) -> u64 {
	h := (seed ~ tail ~ (u64(n) << 56)) * TEXT_SEED
	h ~= h >> 32
	return h * TEXT_SEED
}

@(private = "file", require_results)
text_hash_end :: #force_inline proc "contextless" (seed, tail: u64, n: int) -> u32 {
	return u32(text_hash_end_raw(seed, tail, n) >> 32)
}

// Reports whether a read under `opts` needs the walk variant that counts `Budget.steps` or streams in pieces.
@(require_results)
read_lax :: #force_inline proc "contextless" (opts: Options) -> bool {
	return opts.budget.steps != 0 || opts.pieces != nil
}

// Maximum nesting depth allowed under `opts` (`Budget.depth`, or `DEFAULT_DEPTH`).
@(require_results)
read_depth :: #force_inline proc "contextless" (opts: Options) -> u64 {
	return u64(opts.budget.depth) if opts.budget.depth != 0 else DEFAULT_DEPTH
}

// One more than `steps` (or `max(u64)` when unlimited/saturating), so 0 marks stepping past the budget.
@(require_results)
steps_left :: #force_inline proc "contextless" (steps: u64) -> u64 {
	return steps + 1 if steps != 0 && steps < max(u64) else max(u64)
}

// One more than the container opens allowed by `Budget.steps` (or `max(u64)` when unlimited).
@(require_results)
read_steps :: #force_inline proc "contextless" (opts: Options) -> u64 {
	return steps_left(opts.budget.steps)
}

// Charges `n` steps against `limit` (no-op when `limit == 0`), returning `Exceeded{.Steps}` on overflow or overrun.
@(require_results)
step_charge :: #force_inline proc "contextless" (steps: ^u64, limit: u64, n: u64 = 1, at: u64 = 0) -> Error {
	if limit == 0 {
		return nil
	}
	if n > max(u64) - steps^ || steps^ + n > limit {
		return Exceeded{at = at, kind = .Steps}
	}
	steps^ += n
	return nil
}

// Maximum node count allowed by `opts.budget.nodes`, or `NO_NODE - 1` when unset.
@(require_results)
node_limit :: #force_inline proc "contextless" (opts: Options) -> u64 {
	return min(u64(opts.budget.nodes), u64(NO_NODE) - 1) if opts.budget.nodes != 0 else u64(NO_NODE) - 1
}

// Maximum node count a read may allocate, clamped by `bound`, `Budget.nodes`, 32-bit `Node_Index`, and `int` byte size.
@(require_results)
node_most :: #force_inline proc "contextless" (bound: u64, opts: Options) -> int {
	return int(min(bound, node_limit(opts), u64(max(int) / size_of(Node))))
}

// Reports whether a path read of `format` accepts `opts.dups` (`.All` is build-only; `.Refuse` requires `.Names_Ahead`).
@(require_results)
path_dups :: #force_inline proc "contextless" (format: ^Format, opts: Options) -> bool {
	return opts.dups != .All && validate_dups(format, opts)
}

// Reports whether `validate` of `format` accepts `opts.dups` (`.Refuse` requires `.Names_Ahead`).
@(require_results)
validate_dups :: #force_inline proc "contextless" (format: ^Format, opts: Options) -> bool {
	return opts.dups <= max(Duplicates) && (opts.dups != .Refuse || format != nil && .Names_Ahead in format.caps)
}
