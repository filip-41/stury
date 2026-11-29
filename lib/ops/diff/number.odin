package diff

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Exact mathematical number normalization, equality, and canonical hashing across all `tape.Document` formats.

@(private = "file")
TWO_63 :: f64(1 << 63)
@(private = "file")
TWO_64 :: f64(1 << 64)
@(private = "file")
HASH_MOD :: u64((1 << 61) - 1)

// Reduces `v` mod `2^61 - 1` via two Mersenne folds. Invariant: `v < 2^122 - 2^61`.
@(private = "file", require_results)
mod_hash_p :: #force_inline proc "contextless" (v: u128) -> u64 {
	r := (v & u128(HASH_MOD)) + (v >> 61)
	r = (r & u128(HASH_MOD)) + (r >> 61)
	return 0 if u64(r) == HASH_MOD else u64(r)
}

@(private = "file", require_results)
hash_wide_int :: #force_inline proc "contextless" (neg: bool, rem: u64) -> u64 {
	return mix64(rem ~ (0x5555555555555555 if neg else 0xAAAAAAAAAAAAAAAA))
}

@(private = "file")
Num_Kind :: enum u8 {
	Int,
	Uint,
	Float,
	Wide_Int,
	Raw_Bytes, // unspellable binary number past format's decode limit (compared by exact raw bytes)
}

@(private = "file")
Num_Val :: struct {
	using _: struct #raw_union {
		i:   i64,
		u:   u64,
		f:   f64,
		dec: string,
	},
	kind: Num_Kind,
}

when size_of(int) == 8 {
	#assert(size_of(Num_Val) == 24)
} else when size_of(int) == 4 {
	#assert(size_of(Num_Val) == 16)
}

@(private = "file", require_results)
float_num :: #force_inline proc "contextless" (f: f64) -> Num_Val {
	if f == math.trunc(f) && !math.is_inf(f) {
		if f >= -TWO_63 && f < TWO_63 {
			return {kind = .Int, i = i64(f)}
		}
		if f >= TWO_63 && f < TWO_64 {
			return {kind = .Uint, u = u64(f)}
		}
	}
	return {kind = .Float, f = f}
}

@(private = "file", require_results)
strip_plus :: #force_inline proc "contextless" (s: string) -> string {
	return s[1:] if len(s) > 0 && s[0] == '+' else s
}

// Clones `s` into `alloc` only when `s` aliases the caller's stack `buf` (`owned == nil` and pointer inside `buf`).
@(private = "file", require_results)
persist_dec :: proc(s: string, owned: []u8, buf: []u8, alloc: runtime.Allocator) -> Num_Val {
	if owned == nil && len(s) > 0 {
		ptr := uintptr(raw_data(s))
		lo := uintptr(raw_data(buf))
		if ptr >= lo && ptr < lo + uintptr(len(buf)) {
			cloned, err := strings.clone(s, alloc)
			if err != nil {
				return {kind = .Raw_Bytes}
			}
			return {kind = .Wide_Int, dec = cloned}
		}
	}
	return {kind = .Wide_Int, dec = s}
}

// Decodes a `.Number` node through the format's canonical number decoder (forcing `role = .Key` so `tape.node_text`
// invokes `doc.format.decode` uniformly across text and binary formats without gating on `.Binary in caps`).
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", require_results)
decode_number_text :: #force_inline proc(doc: ^tape.Document, at: tape.Node_Index, buf: []u8, alloc: runtime.Allocator) -> (string, []u8, bool) #no_bounds_check {
	if doc.format == nil || doc.format.decode == nil {
		return "", nil, false
	}
	tk := doc.nodes[at]
	tk.role = .Key
	return read_token_text(doc, tk, buf, alloc)
}

// Classifies a `.Float` node with `abs(f) >= TWO_63` (where non-plain integers like JSON/JSON5/YAML `+10^20+1` or
// `min(i64) - 1` round to `f64` and must keep exact decimal precision).
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", cold, require_results)
node_num_float_large :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index, f: f64, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	form, _ := tape.number_form(doc, at)
	if form.kind == 0 {
		if form.frac_digits == 0 && !form.exponent && !form.point {
			t := doc.nodes[at]
			return {kind = .Wide_Int, dec = string(tape.span_bytes(doc, t.lo, t.n))}
		}
		return float_num(f)
	}
	buf: [256]u8 = ---
	if s, owned, ok := decode_number_text(doc, at, buf[:], alloc); ok {
		norm := strip_plus(s)
		if spell.is_plain_int_dec(norm) {
			return persist_dec(norm, owned, buf[:], alloc)
		}
	}
	return float_num(f)
}

// Decodes a `.Wide` number node uniformly through the format's canonical number decoder into `alloc` (`d.scratch`).
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", cold, require_results)
node_num_wide :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	t := doc.nodes[at]
	form, _ := tape.number_form(doc, at)
	if form.kind == 0 && form.frac_digits == 0 && !form.exponent && !form.point {
		return {kind = .Wide_Int, dec = string(tape.span_bytes(doc, t.lo, t.n))}
	}
	buf: [256]u8 = ---
	s, owned, decoded := decode_number_text(doc, at, buf[:], alloc)
	if !decoded {
		return {kind = .Raw_Bytes, dec = string(tape.span_bytes(doc, t.lo, t.n))}
	}
	norm := strip_plus(s)
	sn, valid := spell.number_strict(transmute([]u8)norm, 0, u64(len(norm)))
	if valid {
		switch sn.kind {
		case .Int:
			return {kind = .Int, i = i64(sn.bits)}
		case .Uint:
			if sn.bits <= u64(max(i64)) {
				return {kind = .Int, i = i64(sn.bits)}
			}
			return {kind = .Uint, u = sn.bits}
		case .Float:
			if spell.is_plain_int_dec(norm) {
				return persist_dec(norm, owned, buf[:], alloc)
			}
			return float_num(transmute(f64)sn.bits)
		case .Wide:
			if spell.is_plain_int_dec(norm) {
				return persist_dec(norm, owned, buf[:], alloc)
			}
		}
	} else if spell.is_plain_int_dec(norm) {
		// Leading-zero wide ints (e.g. YAML `!!int "001000..."`) rejected by `number_strict`.
		neg, digits := spell.decimal_parts(norm)
		if digits == "0" {
			return {kind = .Int, i = 0}
		}
		if len(digits) <= 20 {
			tmp: [24]u8 = ---
			w := 0
			if neg {
				tmp[0] = '-'
				w = 1
			}
			w += copy(tmp[w:], digits)
			if cn, cok := spell.number_strict(tmp[:w], 0, u64(w)); cok {
				switch cn.kind {
				case .Int:
					return {kind = .Int, i = i64(cn.bits)}
				case .Uint:
					if cn.bits <= u64(max(i64)) {
						return {kind = .Int, i = i64(cn.bits)}
					}
					return {kind = .Uint, u = cn.bits}
				case .Float, .Wide:
				}
			}
		}
		return persist_dec(norm, owned, buf[:], alloc)
	}
	return float_num(spell.wide_double(transmute([]u8)s))
}

// Extracts canonical mathematical representation of a number node. Any heap-decoded text lives in `alloc` (`d.scratch`).
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", require_results)
node_num :: #force_inline proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	n, _ := tape.node_number(doc, at)
	switch n.kind {
	case .Int:
		return {kind = .Int, i = i64(n.bits)}
	case .Uint:
		if n.bits <= u64(max(i64)) {
			return {kind = .Int, i = i64(n.bits)}
		}
		return {kind = .Uint, u = n.bits}
	case .Float:
		f := transmute(f64)n.bits
		if abs(f) >= TWO_63 && !math.is_inf(f) {
			return node_num_float_large(doc, at, f, alloc)
		}
		return float_num(f)
	case .Wide:
		return node_num_wide(doc, at, alloc)
	}
	return {kind = .Int, i = 0}
}

@(private = "file", require_results)
decimal_equal :: proc "contextless" (a, b: string) -> bool {
	an, ad := spell.decimal_parts(a)
	bn, bd := spell.decimal_parts(b)
	return an == bn && ad == bd
}

// Whether number nodes `a` and `b` spell one digit-led value in the same bytes of one text format, so they are equal
// with no decoding. A leading digit rules out `nan`, whose spelling alone does not make two NaNs equal.
// Invariant: `a` and `b` are valid indices in `d.docs[0].nodes` and `d.docs[1].nodes`.
@(private = "file", require_results)
same_digit_text :: #force_inline proc "contextless" (d: ^Differ, a, b: tape.Node_Index) -> bool #no_bounds_check {
	da, db := d.docs[0], d.docs[1]
	ta, tb := da.nodes[a], db.nodes[b]
	if da.format == nil || da.format != db.format || ta.n != tb.n || ta.spelling != tb.spelling || ta.n == 0 || .Binary in da.format.caps {
		return false
	}
	xa, xb := tape.span_bytes(da, ta.lo, ta.n), tape.span_bytes(db, tb.lo, tb.n)
	return len(xa) == len(xb) && len(xa) > 0 && xa[0] - '0' < 10 && string(xa) == string(xb)
}

@(private, require_results)
numbers_equal :: proc(d: ^Differ, a, b: tape.Node_Index) -> bool {
	if same_digit_text(d, a, b) {
		return true
	}
	va := node_num(d.docs[0], a, d.scratch)
	vb := node_num(d.docs[1], b, d.scratch)
	if va.kind == .Float && math.is_nan(va.f) || vb.kind == .Float && math.is_nan(vb.f) {
		return false
	}
	if va.kind == vb.kind {
		switch va.kind {
		case .Int:
			return va.i == vb.i
		case .Uint:
			return va.u == vb.u
		case .Float:
			return va.f == vb.f
		case .Wide_Int:
			return decimal_equal(va.dec, vb.dec)
		case .Raw_Bytes:
			return va.dec == vb.dec
		}
	}
	// Cross-kind equality: `.Wide_Int` (strictly outside `[-2^63, 2^64-1]`) vs exact integer `.Float`.
	if va.kind == .Float && vb.kind == .Wide_Int {
		va, vb = vb, va
	}
	if va.kind == .Wide_Int && vb.kind == .Float {
		return wide_int_equals_float(va.dec, vb.f)
	}
	return false
}

@(private = "file", require_results)
wide_int_equals_float :: proc(dec: string, f: f64) -> bool {
	if math.is_nan(f) || math.is_inf(f) || f != math.trunc(f) {
		return false
	}
	if abs(f) < TWO_63 {
		return false
	}
	buf: [320]u8 = ---
	fd := strconv.write_float(buf[:], f, 'f', 0, 64, {})
	return decimal_equal(dec, fd)
}

// Canonical hash matching `numbers_equal`: `numbers_equal(a, b) => hash_number(a) == hash_number(b)`.
// Integers in `[-2^63, 2^63-1]` hash via `mix64(u64(i))`; all integers outside `i64` (`.Uint`, `.Wide_Int`,
// and integral `.Float`) hash via `hash_wide_int(neg, |n| mod (2^61 - 1))`.
@(private, require_results)
hash_number :: proc(d: ^Differ, doc: ^tape.Document, at: tape.Node_Index) -> u64 {
	v := node_num(doc, at, d.scratch)
	switch v.kind {
	case .Int:
		return mix64(u64(v.i))
	case .Uint:
		return hash_wide_int(false, mod_hash_p(u128(v.u)))
	case .Wide_Int:
		neg, digits := spell.decimal_parts(v.dec)
		acc: u64
		for c in transmute([]u8)digits {
			acc = mod_hash_p(u128(acc) * 10 + u128(c - '0'))
		}
		return hash_wide_int(neg, acc)
	case .Raw_Bytes:
		return hash_bytes(v.dec)
	case .Float:
		f := v.f
		if math.is_nan(f) {
			d.has_nan = true
			return mix64(0x7FF8000000000000)
		}
		if f == math.trunc(f) && !math.is_inf(f) {
			bits := transmute(u64)abs(f)
			m := (u64(1) << 52) | (bits & ((u64(1) << 52) - 1))
			// `float_num` already mapped every integer in `[-2^63, 2^64)` to `.Int`/`.Uint`, so `|f| >= 2^63 + 2048`
			// and `exp >= 11 > 0` here.
			exp := int((bits >> 52) & 0x7FF) - 1023 - 52
			rem := mod_hash_p(u128(m))
			if exp > 0 {
				// Multiply by 2^exp mod (2^61 - 1): 2^61 == 1 mod (2^61 - 1).
				shift := uint(exp % 61)
				rem = mod_hash_p(u128(rem) << shift)
			}
			return hash_wide_int(f < 0, rem)
		}
		return mix64(transmute(u64)f)
	}
	return 1
}
