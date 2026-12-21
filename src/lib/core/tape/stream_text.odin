package tape

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Shared streaming piece-by-piece text helpers for binary, columnar, spreadsheet, and tabular formats:
// tolerated UTF-8 replacement, buffer decode, comparison, and hashing.

// Returns the next well-formed UTF-8 slice from `src[pos^:end]`, or a read-only U+FFFD slice for a maximal
// ill-formed subpart, advancing `pos^` past the bytes consumed. Caller guarantees `pos^ < end <= u64(len(src))`.
@(require_results)
lax_utf8_piece :: proc "contextless" (src: []u8, pos: ^u64, end: u64) -> []u8 #no_bounds_check {
	base := raw_data(src)
	end_p := base[end:]
	q := pos^
	for q < end {
		if base[q] < 0x80 {
			q += u64(kernel.ascii_prefix(src[q:end]))
			continue
		}
		next, step := kernel.utf8_step(base[q:], end_p)
		if step != .Ok {
			if q == pos^ {
				pos^ = u64(intrinsics.ptr_sub(next, base))
				return spell.REPLACEMENT[:]
			}
			break
		}
		q = u64(intrinsics.ptr_sub(next, base))
	}
	piece := src[pos^:q]
	pos^ = q
	return piece
}

// Copies every piece produced by `next(r)` into `buf`, returning false when `buf` is too short.
@(require_results)
stream_text_decoded :: #force_inline proc "contextless" (r: ^$R, buf: []u8, $next: proc "contextless" (r: ^R) -> ([]u8, bool)) -> (string, bool) {
	w := 0
	for piece in next(r) {
		if len(piece) > len(buf) - w {
			return "", false
		}
		w += copy(buf[w:], piece)
	}
	return string(buf[:w]), true
}

// Compares the decoded text of scalar `t` of `src` and scalar `o` of `other` using piece reader `init`/`next`.
// Caller guarantees `t.lo + u64(t.n) <= u64(len(src))` and `o.lo + u64(o.n) <= u64(len(other))` when undecoded.
@(require_results)
stream_same_text :: #force_inline proc "contextless" (
	src: []u8,
	t: Token,
	other: []u8,
	o: Token,
	$init: proc "contextless" (src: []u8, t: Token) -> $R,
	$next: proc "contextless" (r: ^R) -> ([]u8, bool),
) -> bool #no_bounds_check {
	if !text_decodes(t) && !text_decodes(o) {
		return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	a, b := init(src, t), init(other, o)
	x, y: []u8
	for {
		ok := true
		for len(x) == 0 && ok { x, ok = next(&a) }
		ok = true
		for len(y) == 0 && ok { y, ok = next(&b) }
		if len(x) == 0 || len(y) == 0 {
			return len(x) == 0 && len(y) == 0
		}
		k := min(len(x), len(y))
		if string(x[:k]) != string(y[:k]) {
			return false
		}
		x, y = x[k:], y[k:]
	}
}

// Computes `text_hash` of scalar `t` of `src` using piece reader `init`/`next`.
// Caller guarantees `t.lo + u64(t.n) <= u64(len(src))` when undecoded.
@(require_results)
stream_key_hash :: #force_inline proc "contextless" (
	src: []u8,
	t: Token,
	$init: proc "contextless" (src: []u8, t: Token) -> $R,
	$next: proc "contextless" (r: ^R) -> ([]u8, bool),
	seed: u64 = 0,
) -> u32 {
	if !text_decodes(t) {
		return text_hash(src[t.lo:][:t.n], seed)
	}
	r := init(src, t)
	x := text_hasher(seed)
	for piece in next(&r) {
		for b in piece {
			text_hash_byte(&x, b)
		}
	}
	return text_hasher_end(&x)
}

@(private = "file")
Lax_Text_Run :: struct {
	src: []u8,
	pos: u64,
	end: u64,
	lax: bool,
}

@(private = "file")
lax_text_run :: proc "contextless" (src: []u8, t: Token) -> Lax_Text_Run {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	return Lax_Text_Run{
		src = src,
		pos = t.lo,
		end = t.lo + u64(t.n),
		lax = t.spelling & SPELLING_LAX != 0,
	}
}

// Invariant: `r` was constructed by `lax_text_run`, so `r.pos <= r.end <= u64(len(r.src))`.
@(private = "file")
lax_text_next :: proc "contextless" (r: ^Lax_Text_Run) -> ([]u8, bool) #no_bounds_check {
	if r.pos >= r.end {
		return nil, false
	}
	if r.lax {
		return lax_utf8_piece(r.src, &r.pos, r.end), true
	}
	piece := r.src[r.pos:r.end]
	r.pos = r.end
	return piece, true
}

// Decodes scalar `t` from `src` into `buf` when `SPELLING_LAX` is set (replacing ill-formed UTF-8 subparts with
// U+FFFD), or returns the raw slice when undecoded. Returns false on out-of-bounds spans or short `buf`.
@(require_results)
lax_text_decode :: proc "contextless" (src: []u8, t: Token, buf: []u8) -> (s: string, ok: bool) #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return "", false
	}
	if t.spelling & SPELLING_LAX != 0 {
		r := lax_text_run(src, t)
		return stream_text_decoded(&r, buf, lax_text_next)
	}
	return string(src[t.lo:][:t.n]), true
}

// Neutral `Format` callbacks for decoded UTF-8 byte spans.
plain_same_text :: proc "contextless" (src: []u8, t: Token, other: []u8, o: Token) -> bool {
	return t.n == o.n && string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
}

plain_key_hash :: proc "contextless" (src: []u8, t: Token, seed: u64 = 0) -> u32 {
	return text_hash(src[t.lo:][:t.n], seed)
}

// Compares decoded text of scalar `t` of `src` and scalar `o` of `other` for formats whose only decoding is
// `SPELLING_LAX`. Assignable directly to `Format.same_text`.
@(require_results)
lax_same_text :: proc "contextless" (src: []u8, t: Token, other: []u8, o: Token) -> bool {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return false
	}
	if o.lo > u64(len(other)) || u64(o.n) > u64(len(other)) - o.lo {
		return false
	}
	if (t.spelling | o.spelling) & SPELLING_LAX == 0 {
		return string(src[t.lo:][:t.n]) == string(other[o.lo:][:o.n])
	}
	t_lax, o_lax := t, o
	if t_lax.spelling & SPELLING_LAX != 0 {
		t_lax = Token{lo = t.lo, n = t.n, kind = .String, spelling = t.spelling | SPELLING_DECODE}
	}
	if o_lax.spelling & SPELLING_LAX != 0 {
		o_lax = Token{lo = o.lo, n = o.n, kind = .String, spelling = o.spelling | SPELLING_DECODE}
	}
	return stream_same_text(src, t_lax, other, o_lax, lax_text_run, lax_text_next)
}

// Computes `text_hash` of scalar `t` of `src` for formats whose only decoding is `SPELLING_LAX`.
// Assignable directly to `Format.key_hash`.
@(require_results)
lax_key_hash :: proc "contextless" (src: []u8, t: Token, seed: u64 = 0) -> u32 {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return text_hash(nil, seed)
	}
	if t.spelling & SPELLING_LAX == 0 {
		return text_hash(src[t.lo:][:t.n], seed)
	}
	t_lax := Token{lo = t.lo, n = t.n, kind = .String, spelling = t.spelling | SPELLING_DECODE}
	return stream_key_hash(src, t_lax, lax_text_run, lax_text_next, seed)
}
