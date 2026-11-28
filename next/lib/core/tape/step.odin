package tape

import "base:intrinsics"

// Shared path-step semantics used consistently by document readers, `find`, and `scan`.

// Result when a step cannot enter a scalar of `kind`: `.Missing` for null (matching jq), `.Wrong_Kind` for other scalars.
step_refused :: #force_inline proc "contextless" (kind: Kind) -> Presence {
	return .Missing if kind == .Null else .Wrong_Kind
}

// Result when a path stops on null or a missing child after `taken` steps. Past the path's last `All`, jq propagates
// null so the outcome is `.Missing`; before an `All`, iterating null fails with `.Wrong_Kind`.
path_refused :: #force_inline proc "contextless" (taken, alls_end: u64) -> Presence {
	return .Missing if taken >= alls_end else .Wrong_Kind
}

// Reports whether `step` can descend into a container of `kind`.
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

// Resolves array index `i` (negative from the end) against `count` elements, returning false if out of bounds.
index_in :: #force_inline proc "contextless" (i: i64, count: u64) -> (u64, bool) {
	if i < 0 {
		from_end := u64(-i)
		return count - from_end, from_end <= count
	}
	return u64(i), u64(i) < count
}

// Reports whether an `All` step with `limit` accepts child `index`. Under `.Last` (or any policy other than `.First`),
// an object member is not final until the object closes, so `limit` only truncates objects under `.First`.
all_takes :: #force_inline proc "contextless" (limit: i32, index: u64, object: bool, dups: Duplicates) -> bool {
	return limit <= 0 || index < u64(limit) || object && dups != .First
}

// Reports whether positional `step` selects child `e` of a `count`-child container (`object` distinguishes objects from
// arrays). `Name` and `Descend` are handled by key matching / descent in the caller.
child_takes :: proc "contextless" (step: Step, e, count: u64, object: bool, dups: Duplicates) -> bool {
	#partial switch s in step {
	case Index:
		at, in_array := index_in(i64(s), count)
		return !object && in_array && at == e
	case All:
		return all_takes(s.limit, e, object, dups)
	case Slice:
		return !object && count > 0 && slice_takes(s, e, count)
	}
	return false
}

// Action for a `Name` step encountering a matching key when `met` indicates an earlier match in the same object:
// first matches are always taken; later matches are skipped (`.First`), replace the prior match (`.Last`), or kept.
Name_Take :: enum u8 {
	Take,
	Pass,
	Replace,
}

name_take :: #force_inline proc "contextless" (dups: Duplicates, met: bool) -> Name_Take {
	if met {
		#partial switch dups {
		case .First:
			return .Pass
		case .Last:
			return .Replace
		}
	}
	return .Take
}

// Reports whether slice `s` selects element `e` of a `count`-element array. When `count == 0` (length not yet known),
// returns true for any element that a negative bound might still include.
slice_takes :: proc "contextless" (s: Slice, e, count: u64) -> bool {
	hi, bounded := s.hi.?
	if count == 0 {
		if s.lo >= 0 && (e < u64(s.lo) || s.limit > 0 && e - u64(s.lo) >= u64(s.limit)) {
			return false
		}
		return !bounded || hi < 0 || e < u64(hi)
	}
	n := i64(count)
	from := max(i64(s.lo) + n if s.lo < 0 else i64(s.lo), 0)
	to := n
	if bounded {
		to = i64(hi) + n if hi < 0 else min(i64(hi), n)
	}
	if s.limit > 0 && to - from > i64(s.limit) {
		to = from + i64(s.limit)
	}
	return i64(e) >= from && i64(e) < to
}

// First element index past everything `s` can match without knowing array length, or `max(u64)` if unbounded / from-end.
slice_cut :: proc "contextless" (s: Slice) -> u64 {
	hi, bounded := s.hi.?
	if s.lo < 0 || bounded && hi < 0 {
		return max(u64)
	}
	cut := u64(0) if bounded && hi <= s.lo else u64(hi) if bounded else max(u64)
	if s.limit > 0 {
		cut = min(cut, u64(s.lo) + u64(s.limit))
	}
	return cut
}

// Furthest distance from the end of an array that `step` can reach (0 for from-start steps).
// Document-free reads buffer a ring of this many trailing elements.
step_reach :: #force_inline proc "contextless" (step: Step) -> u64 {
	#partial switch s in step {
	case Index:
		return u64(-i64(s)) if s < 0 else 0
	case Slice:
		reach := u64(0) if s.lo >= 0 else u64(-i64(s.lo))
		if hi, bounded := s.hi.?; bounded && hi < 0 {
			reach = max(reach, u64(-i64(hi)))
		}
		return reach
	}
	return 0
}

// Reports whether a later child at `step` can supersede an earlier child's answer (repeated key under `.Last`, or a
// from-end array step).
step_replaces :: #force_inline proc "contextless" (step: Step, dups: Duplicates) -> bool {
	if _, named := step.(Name); named {
		return name_take(dups, true) == .Replace
	}
	return step_reach(step) > 0
}

// Reports whether `step` matches at most one child (`Name` under `.First`, or non-negative `Index`), so the path can
// stop searching its container once matched.
step_takes_one :: #force_inline proc "contextless" (step: Step, dups: Duplicates) -> bool {
	#partial switch s in step {
	case Name:
		return name_take(dups, true) == .Pass
	case Index:
		return s >= 0
	}
	return false
}

// Reports whether `find` should skip elements on the first pass and replay the selected trailing elements once array
// length is known. Worthwhile when `rewalks` is true, `steps[at]` starts from the end, and `steps[at + 1]` is a `Name`
// (skipping whole elements beats comparing keys inside every element).
step_replays :: #force_inline proc "contextless" (steps: []Step, at: int, rewalks: bool) -> bool {
	if !rewalks || at < 0 || at + 1 >= len(steps) {
		return false
	}
	#partial switch s in steps[at] {
	case Index:
		if s >= 0 {
			return false
		}
	case Slice:
		if s.lo >= 0 {
			return false
		}
	case:
		return false
	}
	_, named := steps[at + 1].(Name)
	return named
}

// Effective duplicate-key policy for path reads: resolves `.Default` via `f.dups`, and maps build-only `.All`/`.Refuse` to `.Last`.
read_dups :: #force_inline proc "contextless" (f: ^Format, dups: Duplicates) -> Duplicates {
	d := f.dups if dups == .Default else dups
	return .Last if d == .All || d == .Refuse || d == .Default else d
}

// Depth past which unwinding out of a container settles all answers for path `x` (no more can arrive).
path_settles :: #force_inline proc "contextless" (x: Demand_Path, dups: Duplicates) -> u32 {
	return x.repeats if dups == .First else min(x.repeats, x.named)
}

// Reports whether scalar key `t` in `src` decodes to `name`. Matches any scalar kind by text (e.g. YAML `1` and `"1"`).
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
	return raw_key_eq(raw_data(src[t.lo:]), raw_data(name), n)
}

// Inline equality check for two equal-length raw byte spans of at most 16 bytes, using overlapping word loads.
// Split out from `raw_key_eq` so leaf lookup loops never emit SIMD `> 16` setup or stack spills.
@(private, require_results)
raw_key_eq_short :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	switch {
	case n >= 8:
		return intrinsics.unaligned_load((^u64)(a)) == intrinsics.unaligned_load((^u64)(b)) &&
			intrinsics.unaligned_load((^u64)(a[n - 8:])) == intrinsics.unaligned_load((^u64)(b[n - 8:]))
	case n >= 4:
		return intrinsics.unaligned_load((^u32)(a)) == intrinsics.unaligned_load((^u32)(b)) &&
			intrinsics.unaligned_load((^u32)(a[n - 4:])) == intrinsics.unaligned_load((^u32)(b[n - 4:]))
	case n >= 2:
		return intrinsics.unaligned_load((^u16)(a)) == intrinsics.unaligned_load((^u16)(b)) && a[n - 1] == b[n - 1]
	}
	return n == 0 || a[0] == b[0]
}

// Inline equality check for two equal-length raw byte spans, using overlapping word loads up to 16 bytes.
@(private, require_results)
raw_key_eq :: #force_inline proc "contextless" (a, b: [^]u8, n: int) -> bool #no_bounds_check {
	if n <= 16 {
		return raw_key_eq_short(a, b, n)
	}
	return string(a[:n]) == string(b[:n])
}

// Reports whether keys `a` and `b` represent the same object key (matching both kind and decoded text,
// so YAML `1` and `"1"` are distinct keys).
same_keys :: #force_inline proc "contextless" (f: ^Format, src: []u8, a: Token, other: []u8, b: Token) -> bool #no_bounds_check {
	if a.kind != b.kind {
		return false
	}
	decodes := (a.role == .Key || b.role == .Key) if a.kind == .Number else (a.spelling | b.spelling) & SPELLING_DECODE != 0
	if !decodes {
		return a.n == b.n && string(src[a.lo:][:a.n]) == string(other[b.lo:][:b.n])
	}
	return f.same_text(src, a, other, b)
}

// Depth past which unwinding makes all answers emitted so far for path `x` final (though more may still follow).
path_final :: #force_inline proc "contextless" (x: Demand_Path, dups: Duplicates) -> u32 {
	return x.takes_back if dups != .Last else min(x.takes_back, x.named)
}

// Hashes a key's decoded text (excluding kind, since `Name` matches any scalar kind by text and tables disambiguate
// kinds via `same_keys`). `Format.key_hash` must agree with this function on decoded bytes.
text_hash :: proc "contextless" (text: []u8) -> u32 #no_bounds_check {
	p, n := raw_data(text), len(text)
	h := TEXT_SEED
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
		if rem := uint(n - i); rem != 0 {
			tail = u64(intrinsics.unaligned_load((^u64le)(p[n - 8:]))) >> ((8 - rem) << 3)
		}
		return text_hash_end(h, tail, n)
	}
	tail: u64
	if n >= 4 {
		lo := u64(intrinsics.unaligned_load((^u32le)(p)))
		hi := u64(intrinsics.unaligned_load((^u32le)(p[n - 4:])))
		tail = lo | (hi << (8 * uint(n - 4)))
	} else if n > 0 {
		tail = u64(p[0]) | (u64(p[n >> 1]) << (8 * uint(n >> 1))) | (u64(p[n - 1]) << (8 * uint(n - 1)))
	}
	return text_hash_end(h, tail, n)
}

// `text_hash` of a text given a byte at a time, for a format that decodes a key as it hashes it.
Text_Hasher :: struct {
	h, tail: u64,
	n:       int,
}

text_hasher :: #force_inline proc "contextless" () -> Text_Hasher {
	return {h = TEXT_SEED}
}

text_hash_byte :: #force_inline proc "contextless" (x: ^Text_Hasher, b: u8) {
	x.tail |= u64(b) << (8 * uint(x.n & 7))
	x.n += 1
	if x.n & 7 == 0 {
		x.h, x.tail = text_hash_word(x.h, x.tail), 0
	}
}

text_hasher_end :: #force_inline proc "contextless" (x: ^Text_Hasher) -> u32 {
	return text_hash_end(x.h, x.tail, x.n)
}

@(private = "file")
TEXT_SEED :: u64(0x9E3779B97F4A7C15)

@(private = "file")
text_hash_word :: #force_inline proc "contextless" (seed, word: u64) -> u64 {
	h := (seed ~ word) * TEXT_SEED
	return h ~ h >> 29
}

@(private = "file")
text_hash_end :: #force_inline proc "contextless" (seed, tail: u64, n: int) -> u32 {
	h := (seed ~ tail ~ u64(n) << 56) * TEXT_SEED
	h ~= h >> 32
	h *= TEXT_SEED
	return u32(h >> 32)
}
