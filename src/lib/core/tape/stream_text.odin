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

// Shared little-endian binary numeric kind packed into `tape.Node.spelling & NUMBER_KIND` (4 bits, 0..15).
BIN_NUM_I8   :: u16(0)
BIN_NUM_I16  :: u16(1)
BIN_NUM_I32  :: u16(2)
BIN_NUM_I64  :: u16(3)
BIN_NUM_U8   :: u16(4)
BIN_NUM_U16  :: u16(5)
BIN_NUM_U32  :: u16(6)
BIN_NUM_U64  :: u16(7)
BIN_NUM_F16  :: u16(8)
BIN_NUM_F32  :: u16(9)
BIN_NUM_F64  :: u16(10)
BIN_NUM_TEXT :: u16(11) // ASCII decimal number stored in decoded slab (Decimal128/256)

@(private = "file", rodata)
BIN_NUM_WIDTHS := [BIN_NUM_TEXT]u8{1, 2, 4, 8, 1, 2, 4, 8, 2, 4, 8}

zero_bounds :: proc "contextless" (src: []u8, t: Token) -> (head, tail: u8) {
	_, _ = src, t
	return 0, 0
}

root_close_end :: proc "contextless" (doc: ^Document, at: Node_Index) -> (u64, bool) {
	if at == ROOT {
		return doc.root_close, true
	}
	return 0, false
}

// Zero-copy little-endian decode of a binary numeric node directly from `doc.src`.
binary_number_value :: proc "contextless" (src: []u8, t: Node) -> spell.Number #no_bounds_check {
	if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
		return {}
	}
	p := raw_data(src)[t.lo:]
	switch t.spelling & NUMBER_KIND {
	case BIN_NUM_I32:
		if t.n < 4 { return {} }
		return {u64(i64(intrinsics.unaligned_load((^i32le)(p)))), .Int}
	case BIN_NUM_I64:
		if t.n < 8 { return {} }
		return {u64(i64(intrinsics.unaligned_load((^i64le)(p)))), .Int}
	case BIN_NUM_U32:
		if t.n < 4 { return {} }
		return {u64(u32(intrinsics.unaligned_load((^u32le)(p)))), .Int}
	case BIN_NUM_U64:
		if t.n < 8 { return {} }
		u := u64(intrinsics.unaligned_load((^u64le)(p)))
		return {u, .Int if u <= u64(max(i64)) else .Uint}
	case BIN_NUM_F32:
		if t.n < 4 { return {} }
		bits := u32(intrinsics.unaligned_load((^u32le)(p)))
		return {transmute(u64)f64(transmute(f32)bits), .Float}
	case BIN_NUM_F64:
		if t.n < 8 { return {} }
		bits := u64(intrinsics.unaligned_load((^u64le)(p)))
		return {bits, .Float}
	case BIN_NUM_I8:
		if t.n < 1 { return {} }
		return {u64(i64(i8(p[0]))), .Int}
	case BIN_NUM_I16:
		if t.n < 2 { return {} }
		return {u64(i64(intrinsics.unaligned_load((^i16le)(p)))), .Int}
	case BIN_NUM_U8:
		if t.n < 1 { return {} }
		return {u64(p[0]), .Int}
	case BIN_NUM_U16:
		if t.n < 2 { return {} }
		return {u64(u16(intrinsics.unaligned_load((^u16le)(p)))), .Int}
	case BIN_NUM_F16:
		if t.n < 2 { return {} }
		bits := u16(intrinsics.unaligned_load((^u16le)(p)))
		return {transmute(u64)f64(transmute(f16)bits), .Float}
	case BIN_NUM_TEXT:
		num, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
		return num
	}
	return {}
}

binary_text_decoded :: proc "contextless" (src: []u8, t: Node, buf: []u8, _: ^Format_Ext) -> (s: string, ok: bool) #no_bounds_check {
	if t.kind == .Number {
		if t.lo > u64(len(src)) || u64(t.n) > u64(len(src)) - t.lo {
			return "", false
		}
		nk := t.spelling & NUMBER_KIND
		if nk == BIN_NUM_TEXT {
			return string(src[t.lo:][:t.n]), true
		}
		if nk >= BIN_NUM_TEXT || u64(t.n) < u64(BIN_NUM_WIDTHS[nk]) {
			return "", false
		}
		return spell.format_number_text(binary_number_value(src, t), buf)
	}
	return lax_text_decode(src, t, buf)
}

binary_decode_room :: proc "contextless" (src: []u8, t: Node, _: ^Format_Ext) -> int {
	if t.kind == .Number {
		nk := t.spelling & NUMBER_KIND
		if nk == BIN_NUM_TEXT {
			return -1 if u64(t.n) > u64(max(int)) else int(t.n)
		}
		return 40 if nk >= BIN_NUM_F16 else 24
	}
	return room_lax(src, t, nil)
}
