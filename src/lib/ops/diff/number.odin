package ops_diff

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Exact number normalization, equality, and hashing across all `tape.Document` formats.
// Finite numbers normalize into three disjoint forms:
//   - `.Int`     for exact integers in `[-2^63, 2^63 - 1]` (including `-0.0`, `1.0`, `1e2`)
//   - `.Uint`    for exact integers in `[2^63, 2^64 - 1]`
//   - `.Decimal` for all other finite values, represented as a `spell.Decimal`

@(private = "file")
Num_Kind :: enum u8 {
	Int,
	Uint,
	Decimal,
	Pos_Inf,
	Neg_Inf,
	NaN,
	Raw_Bytes, // unspellable binary number past format's decode limit (compared by exact raw bytes)
}

@(private = "file")
Num_Val :: struct {
	using _: struct #raw_union {
		i:   i64,
		u:   u64,
		dec: spell.Decimal,
		raw: string,
	},
	kind: Num_Kind,
}

// Parses a finite decimal spelling into `Num_Val`, promoting exact `i64`/`u64` integers.
// Clones `s` into `alloc` only if `s` aliases the caller's stack `buf` and falls through to `.Decimal`.
@(private = "file", require_results)
parse_decimal_val :: proc(s: string, owned: []u8, buf: []u8, alloc: runtime.Allocator) -> (Num_Val, bool) {
	d, ok := spell.decimal_parse(s)
	if !ok {
		return {}, false
	}
	if d.head == "" {
		return {kind = .Int, i = 0}, true
	}
	if d.wide == "" && d.point <= 20 && d.point >= i128(len(d.head) + len(d.tail)) {
		if iv, iok := spell.decimal_i64(d); iok {
			return {kind = .Int, i = iv}, true
		}
		if uv, uok := spell.decimal_u64(d); uok {
			return {kind = .Uint, u = uv}, true
		}
	}
	if owned == nil && tape.aliases_buf(s, buf) {
		cloned, err := strings.clone(s, alloc)
		if err != nil {
			return {kind = .Raw_Bytes}, false
		}
		d, _ = spell.decimal_parse(cloned)
	}
	return {kind = .Decimal, dec = d}, true
}

// Decodes a `.Number` node through the format's number decoder (forcing `role = .Key` so `tape.node_text`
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

@(private = "file", cold, require_results)
plain_decimal_node :: proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> (v: Num_Val, ok: bool) #no_bounds_check {
	form, _ := tape.number_form(doc, at)
	if form.kind != 0 || (doc.format != nil && .Binary in doc.format.caps) {
		return {}, false
	}
	t := doc.nodes[at]
	return parse_decimal_val(string(tape.span_bytes(doc, t.lo, t.n)), nil, nil, alloc)
}

@(private = "file", cold, require_results)
raw_bytes_val :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> Num_Val #no_bounds_check {
	t := doc.nodes[at]
	return {kind = .Raw_Bytes, raw = string(tape.span_bytes(doc, t.lo, t.n))}
}

@(private = "file", cold, require_results)
decode_decimal_node :: proc(doc: ^tape.Document, at: tape.Node_Index, buf: []u8, alloc: runtime.Allocator) -> (v: Num_Val, s: string, decoded, parsed: bool) #no_bounds_check {
	owned: []u8
	s, owned, decoded = decode_number_text(doc, at, buf, alloc)
	if decoded {
		v, parsed = parse_decimal_val(s, owned, buf, alloc)
		if !parsed {
			if ns, _, nst := spell.normalize_decimal_text(s, nil, alloc); nst == .Ok {
				v, parsed = parse_decimal_val(ns, transmute([]u8)ns, nil, alloc)
			}
		}
	}
	return
}

// Normalizes a `.Float` node by exact decimal text when available, falling back to IEEE `±Inf` / `NaN` or shortest
// round-trip decimal for binary floats.
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", cold, require_results)
node_num_float :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index, f: f64, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	if math.is_nan(f) {
		return {kind = .NaN}
	}
	if v, ok := plain_decimal_node(doc, at, alloc); ok {
		return v
	}
	buf: [256]u8 = ---
	if dv, _, _, dok := decode_decimal_node(doc, at, buf[:], alloc); dok {
		return dv
	}
	if math.is_inf(f) {
		return {kind = .Neg_Inf if math.sign_bit(f) else .Pos_Inf}
	}
	fbuf: [64]u8 = ---
	if fs, ok := spell.float64_text(f, fbuf[:]); ok {
		if cloned, cerr := strings.clone(fs, alloc); cerr == nil {
			if v, dok := parse_decimal_val(cloned, nil, nil, alloc); dok {
				return v
			}
		}
	}
	return raw_bytes_val(doc, at)
}

// Decodes a `.Wide` number node into a decimal (or `±Inf`/`NaN`/`.Raw_Bytes`) value.
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", cold, require_results)
node_num_wide :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	if v, ok := plain_decimal_node(doc, at, alloc); ok {
		return v
	}
	buf: [256]u8 = ---
	v, s, decoded, parsed := decode_decimal_node(doc, at, buf[:], alloc)
	if !decoded {
		return raw_bytes_val(doc, at)
	}
	if parsed {
		return v
	}
	f := spell.wide_double(transmute([]u8)s)
	if math.is_nan(f) {
		return {kind = .NaN}
	}
	if math.is_inf(f) {
		return {kind = .Neg_Inf if math.sign_bit(f) else .Pos_Inf}
	}
	return raw_bytes_val(doc, at)
}

@(private = "file", cold, require_results)
node_num_from :: proc(doc: ^tape.Document, at: tape.Node_Index, n: spell.Number, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	switch n.kind {
	case .Int:
		return {kind = .Int, i = i64(n.bits)}
	case .Uint:
		if n.bits <= u64(max(i64)) {
			return {kind = .Int, i = i64(n.bits)}
		}
		return {kind = .Uint, u = n.bits}
	case .Float:
		return node_num_float(doc, at, transmute(f64)n.bits, alloc)
	case .Wide:
		return node_num_wide(doc, at, alloc)
	}
	return {kind = .Int, i = 0}
}

// Whether number nodes `a` and `b` spell one digit-led value in the same bytes of one text format, so they are equal
// with no decoding. A leading digit rules out `nan`, whose spelling alone does not make two NaNs equal.
// Invariant: `a` and `b` are valid indices in `d.docs[0].nodes` and `d.docs[1].nodes`.
@(private = "file", require_results)
same_digit_text :: #force_inline proc "contextless" (d: ^Differ, a, b: tape.Node_Index, $SA, $SB: int) -> bool #no_bounds_check {
	da, db := d.docs[SA], d.docs[SB]
	ta, tb := da.nodes[a], db.nodes[b]
	if da.format == nil || da.format != db.format || ta.n != tb.n || ta.spelling != tb.spelling || ta.n == 0 || .Binary in da.format.caps {
		return false
	}
	xa, xb := tape.span_bytes(da, ta.lo, ta.n), tape.span_bytes(db, tb.lo, tb.n)
	return len(xa) == len(xb) && len(xa) > 0 && xa[0] - '0' < 10 && string(xa) == string(xb)
}

@(private = "file", cold, require_results)
numbers_equal_slow :: #force_no_inline proc(d: ^Differ, a, b: tape.Node_Index, na, nb: spell.Number, $SA, $SB: int) -> bool {
	va := node_num_from(d.docs[SA], a, na, d.scratch)
	vb := node_num_from(d.docs[SB], b, nb, d.scratch)
	if va.kind != vb.kind {
		return false
	}
	switch va.kind {
	case .Int:
		return va.i == vb.i
	case .Uint:
		return va.u == vb.u
	case .Decimal:
		return spell.decimal_compare(va.dec, vb.dec) == 0
	case .Pos_Inf, .Neg_Inf:
		return true
	case .NaN:
		return false
	case .Raw_Bytes:
		return va.raw == vb.raw
	}
	return false
}

@(private, require_results)
numbers_equal :: proc(d: ^Differ, a, b: tape.Node_Index, $SA, $SB: int) -> bool {
	if same_digit_text(d, a, b, SA, SB) {
		return true
	}
	na, _ := tape.node_number(d.docs[SA], a)
	nb, _ := tape.node_number(d.docs[SB], b)
	if na.kind == nb.kind && na.kind <= .Uint {
		return na.bits == nb.bits
	}
	if na.kind == .Float && nb.kind == .Float {
		if (transmute(f64)na.bits) != (transmute(f64)nb.bits) {
			return false
		}
	}
	return numbers_equal_slow(d, a, b, na, nb, SA, SB)
}

@(private = "file", require_results)
hash_num_val :: #force_inline proc "contextless" (d: ^Differ, v: Num_Val) -> u64 {
	switch v.kind {
	case .Int:
		return spell.mix64(u64(v.i))
	case .Uint:
		return spell.residue_hash(false, spell.residue(u128(v.u)))
	case .Decimal:
		return spell.hash_decimal(v.dec)
	case .Pos_Inf:
		return spell.mix64(0x7FF0000000000000)
	case .Neg_Inf:
		return spell.mix64(0xFFF0000000000000)
	case .NaN:
		d.has_nan = true
		return spell.mix64(0x7FF8000000000000)
	case .Raw_Bytes:
		return tape.text_hash64(transmute([]u8)v.raw)
	}
	return 1
}

@(private = "file", cold, require_results)
hash_number_slow :: #force_no_inline proc(d: ^Differ, doc: ^tape.Document, at: tape.Node_Index, n: spell.Number) -> u64 {
	return hash_num_val(d, node_num_from(doc, at, n, d.scratch))
}

@(private = "file", require_results)
hash_plain_decimal :: #force_no_inline proc(d: ^Differ, doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	t := doc.nodes[at]
	s := string(tape.span_bytes(doc, t.lo, t.n))
	if v, ok := parse_decimal_val(s, nil, nil, d.scratch); ok {
		return hash_num_val(d, v), true
	}
	return 0, false
}

// Hash matching `numbers_equal`: `numbers_equal(a, b) => hash_number(a) == hash_number(b)`.
@(private, require_results)
hash_number :: proc(d: ^Differ, doc: ^tape.Document, at: tape.Node_Index) -> u64 #no_bounds_check {
	h := u64(1)
	// Plain decimal floats/exponents bypass `tape.node_number` (which would parse f64 only to discard it and re-parse decimal).
	sp := doc.nodes[at].spelling
	if intrinsics.expect(sp != 0, false) && sp & tape.NUMBER_KIND == 0 && sp & (tape.NUMBER_EXP | tape.NUMBER_POINT | tape.NUMBER_FRAC) != 0 && doc.format != nil && .Binary not_in doc.format.caps {
		if dh, ok := hash_plain_decimal(d, doc, at); ok {
			h = dh
			return h if d.opts.seed == 0 else spell.mix64(h ~ d.opts.seed)
		}
	}
	n, _ := tape.node_number(doc, at)
	switch n.kind {
	case .Int:
		h = spell.mix64(n.bits)
	case .Uint:
		if n.bits <= u64(max(i64)) {
			h = spell.mix64(n.bits)
		} else {
			h = spell.residue_hash(false, spell.residue(u128(n.bits)))
		}
	case .Float, .Wide:
		h = hash_number_slow(d, doc, at, n)
	}
	return h if d.opts.seed == 0 else spell.mix64(h ~ d.opts.seed)
}
