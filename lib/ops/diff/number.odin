package diff

import "base:runtime"
import "core:math"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Exact mathematical number normalization, equality, and canonical hashing across all `tape.Document` formats.
// All finite numbers normalize into three mutually disjoint canonical forms:
//   - `.Int`     for exact integers in `[-2^63, 2^63 - 1]` (including `-0.0`, `1.0`, `1e2`)
//   - `.Uint`    for exact integers in `[2^63, 2^64 - 1]`
//   - `.Decimal` for all other finite values, represented uniquely as `(-1)^neg * (d_0 . d_1..d_{k-1}) * 10^exp`
//                with no leading or trailing zero digits.

@(private = "file")
EXP_INLINE_DIGITS :: 17 // exponents with <= 17 digits fit comfortably in i64 with room for `adj`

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
	sig:     string, // significant digits (no leading/trailing '0', at most one '.'), or raw bytes for `.Raw_Bytes`
	big_exp: string, // canonical signed decimal exponent when |exp| >= 10^17; empty otherwise
	using _: struct #raw_union {
		i:   i64,
		u:   u64,
		exp: i64, // scientific exponent of leading digit when `big_exp == ""`
	},
	neg:     bool,
	kind:    Num_Kind,
}

// Clones `s` into `alloc` only when `s` aliases the caller's stack `buf` (`owned == nil` and pointer inside `buf`).
@(private = "file", require_results)
persist_slice :: proc(s: string, owned: []u8, buf: []u8, alloc: runtime.Allocator) -> (string, bool) {
	if owned == nil && len(s) > 0 && len(buf) > 0 {
		ptr := uintptr(raw_data(s))
		lo := uintptr(raw_data(buf))
		if ptr >= lo && ptr < lo + uintptr(len(buf)) {
			cloned, err := strings.clone(s, alloc)
			if err != nil {
				return "", false
			}
			return cloned, true
		}
	}
	return s, true
}

// Adds signed `adj` (`|adj| < 10^17`) to a non-zero decimal exponent `(-1)^exp_neg * digits` (`len(digits) >= 18`,
// no leading zeros). Returns an inline `i64` exponent if the adjusted magnitude drops below `10^17`, otherwise a
// canonical signed decimal string allocated in `alloc`.
@(private = "file", cold, require_results)
adjust_big_exp :: proc(exp_neg: bool, digits: string, adj: i64, alloc: runtime.Allocator) -> (exp: i64, big: string, is_big: bool, ok: bool) #no_bounds_check {
	n := len(digits)
	same_sign := (adj >= 0) != exp_neg
	delta := u64(adj) if adj >= 0 else u64(-adj)

	// Allocate room for optional '-', optional carry digit, and `n` digits.
	out, err := make([]u8, n + 2, alloc)
	if err != nil {
		return 0, "", false, false
	}
	w := n + 2
	if same_sign {
		carry := delta
		for i := n - 1; i >= 0; i -= 1 {
			v := u64(digits[i] - '0') + carry
			w -= 1
			out[w] = u8('0' + v % 10)
			carry = v / 10
		}
		for carry > 0 {
			w -= 1
			out[w] = u8('0' + carry % 10)
			carry /= 10
		}
	} else {
		borrow := delta
		for i := n - 1; i >= 0; i -= 1 {
			d := u64(digits[i] - '0')
			b := borrow % 10
			borrow /= 10
			if d < b {
				d += 10
				borrow += 1
			}
			w -= 1
			out[w] = u8('0' + (d - b))
		}
		for w < len(out) && out[w] == '0' {
			w += 1
		}
	}

	res_digits := out[w:]
	if len(res_digits) == 0 {
		return 0, "", false, true
	}
	if len(res_digits) <= EXP_INLINE_DIGITS {
		v: i64 = 0
		for c in res_digits {
			v = v * 10 + i64(c - '0')
		}
		return -v if exp_neg else v, "", false, true
	}
	if exp_neg {
		w -= 1
		out[w] = '-'
	}
	return 0, string(out[w:]), true, true
}

// Parses a finite decimal spelling `[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?` into its canonical `Num_Val`.
// Returns `false` for non-decimal spellings (e.g. `Inf`, `NaN`, hex/octal).
@(private = "file", require_results)
parse_decimal_val :: proc(s: string, owned: []u8, buf: []u8, alloc: runtime.Allocator) -> (Num_Val, bool) #no_bounds_check {
	if len(s) == 0 {
		return {}, false
	}
	neg := false
	p := 0
	if s[0] == '-' {
		neg = true
		p = 1
	} else if s[0] == '+' {
		p = 1
	}

	int_lo := p
	for p < len(s) && s[p] >= '0' && s[p] <= '9' {
		p += 1
	}
	int_hi := p

	frac_lo, frac_hi := p, p
	if p < len(s) && s[p] == '.' {
		p += 1
		frac_lo = p
		for p < len(s) && s[p] >= '0' && s[p] <= '9' {
			p += 1
		}
		frac_hi = p
	}
	if int_hi == int_lo && frac_hi == frac_lo {
		return {}, false
	}

	exp_neg := false
	exp_lo, exp_hi := 0, 0
	if p < len(s) && (s[p] == 'e' || s[p] == 'E') {
		p += 1
		if p < len(s) && (s[p] == '-' || s[p] == '+') {
			exp_neg = s[p] == '-'
			p += 1
		}
		exp_lo = p
		for p < len(s) && s[p] >= '0' && s[p] <= '9' {
			p += 1
		}
		exp_hi = p
		if exp_hi == exp_lo {
			return {}, false
		}
	}
	if p != len(s) {
		return {}, false
	}

	// Locate first and last non-zero significant digits; all-zero spells normalize to `.Int{0}`.
	first_nz := -1
	adj: i64 = 0
	for i := int_lo; i < int_hi; i += 1 {
		if s[i] != '0' {
			first_nz = i
			adj = i64(int_hi - 1 - i)
			break
		}
	}
	if first_nz < 0 {
		for i := frac_lo; i < frac_hi; i += 1 {
			if s[i] != '0' {
				first_nz = i
				adj = -i64(i - frac_lo + 1)
				break
			}
		}
	}
	if first_nz < 0 {
		return {kind = .Int, i = 0}, true
	}

	last_nz := -1
	for i := frac_hi - 1; i >= frac_lo; i -= 1 {
		if s[i] != '0' {
			last_nz = i
			break
		}
	}
	if last_nz < 0 {
		for i := int_hi - 1; i >= int_lo; i -= 1 {
			if s[i] != '0' {
				last_nz = i
				break
			}
		}
	}

	sig := s[first_nz:last_nz + 1]
	has_dot := first_nz < int_hi && last_nz >= frac_lo
	sig_len := len(sig) - (1 if has_dot else 0)

	// Compute canonical exponent of the leading significant digit.
	exp: i64 = adj
	big_exp: string
	is_big := false
	if exp_hi > exp_lo {
		ez := exp_lo
		for ez < exp_hi && s[ez] == '0' {
			ez += 1
		}
		edigits := s[ez:exp_hi]
		if len(edigits) <= EXP_INLINE_DIGITS {
			ev: i64 = 0
			for i in 0 ..< len(edigits) {
				ev = ev * 10 + i64(edigits[i] - '0')
			}
			exp = (-ev if exp_neg else ev) + adj
		} else {
			aok: bool
			exp, big_exp, is_big, aok = adjust_big_exp(exp_neg, edigits, adj, alloc)
			if !aok {
				return {kind = .Raw_Bytes}, false
			}
		}
	}

	// Promote exact integers in `[-2^63, 2^64 - 1]` to `.Int` / `.Uint` so all spellings match native integers.
	if !is_big && exp >= i64(sig_len - 1) && exp <= 19 {
		mag: u64 = 0
		over := false
		for i in 0 ..< len(sig) {
			c := sig[i]
			if c == '.' {
				continue
			}
			d := u64(c - '0')
			if mag > (max(u64) - d) / 10 {
				over = true
				break
			}
			mag = mag * 10 + d
		}
		if !over {
			zeros := exp - i64(sig_len - 1)
			for _ in 0 ..< zeros {
				if mag > max(u64) / 10 {
					over = true
					break
				}
				mag *= 10
			}
		}
		if !over {
			if !neg {
				if mag <= u64(max(i64)) {
					return {kind = .Int, i = i64(mag)}, true
				}
				return {kind = .Uint, u = mag}, true
			}
			if mag < u64(1 << 63) {
				return {kind = .Int, i = -i64(mag)}, true
			}
			if mag == u64(1 << 63) {
				return {kind = .Int, i = min(i64)}, true
			}
		}
	}

	psig, pok := persist_slice(sig, owned, buf, alloc)
	if !pok {
		return {kind = .Raw_Bytes}, false
	}
	return {kind = .Decimal, sig = psig, big_exp = big_exp, exp = 0 if is_big else exp, neg = neg}, true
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

// Normalizes a `.Float` node by exact decimal text when available, falling back to IEEE `±Inf` / `NaN` or shortest
// round-trip decimal for binary floats.
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", cold, require_results)
node_num_float :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index, f: f64, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	if math.is_nan(f) {
		return {kind = .NaN}
	}
	form, _ := tape.number_form(doc, at)
	if form.kind == 0 {
		t := doc.nodes[at]
		s := string(tape.span_bytes(doc, t.lo, t.n))
		if v, ok := parse_decimal_val(s, nil, nil, alloc); ok {
			return v
		}
	} else {
		buf: [256]u8 = ---
		if s, owned, ok := decode_number_text(doc, at, buf[:], alloc); ok {
			if v, dok := parse_decimal_val(s, owned, buf[:], alloc); dok {
				return v
			}
		}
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
	t := doc.nodes[at]
	return {kind = .Raw_Bytes, sig = string(tape.span_bytes(doc, t.lo, t.n))}
}

// Decodes a `.Wide` number node uniformly into its canonical decimal (or `±Inf`/`NaN`/`.Raw_Bytes`) value.
// Invariant: `at` is a valid index in `doc.nodes`.
@(private = "file", cold, require_results)
node_num_wide :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index, alloc: runtime.Allocator) -> Num_Val #no_bounds_check {
	t := doc.nodes[at]
	form, _ := tape.number_form(doc, at)
	if form.kind == 0 {
		s := string(tape.span_bytes(doc, t.lo, t.n))
		if v, ok := parse_decimal_val(s, nil, nil, alloc); ok {
			return v
		}
	}
	buf: [256]u8 = ---
	s, owned, decoded := decode_number_text(doc, at, buf[:], alloc)
	if !decoded {
		return {kind = .Raw_Bytes, sig = string(tape.span_bytes(doc, t.lo, t.n))}
	}
	if v, ok := parse_decimal_val(s, owned, buf[:], alloc); ok {
		return v
	}
	f := spell.wide_double(transmute([]u8)s)
	if math.is_nan(f) {
		return {kind = .NaN}
	}
	if math.is_inf(f) {
		return {kind = .Neg_Inf if math.sign_bit(f) else .Pos_Inf}
	}
	return {kind = .Raw_Bytes, sig = string(tape.span_bytes(doc, t.lo, t.n))}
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
		return node_num_float(doc, at, transmute(f64)n.bits, alloc)
	case .Wide:
		return node_num_wide(doc, at, alloc)
	}
	return {kind = .Int, i = 0}
}

// Compares two significant-digit slices ignoring at most one embedded `'.'`.
@(private = "file", require_results)
dec_sig_equal :: proc "contextless" (a, b: string) -> bool #no_bounds_check {
	ia, ib := 0, 0
	for {
		if ia < len(a) && a[ia] == '.' {
			ia += 1
		}
		if ib < len(b) && b[ib] == '.' {
			ib += 1
		}
		if ia == len(a) || ib == len(b) {
			return ia == len(a) && ib == len(b)
		}
		if a[ia] != b[ib] {
			return false
		}
		ia += 1
		ib += 1
	}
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
	if va.kind != vb.kind {
		return false
	}
	switch va.kind {
	case .Int:
		return va.i == vb.i
	case .Uint:
		return va.u == vb.u
	case .Decimal:
		return va.neg == vb.neg && va.exp == vb.exp && va.big_exp == vb.big_exp && dec_sig_equal(va.sig, vb.sig)
	case .Pos_Inf, .Neg_Inf:
		return true
	case .NaN:
		return false
	case .Raw_Bytes:
		return va.sig == vb.sig
	}
	return false
}

// Canonical hash matching `numbers_equal`: `numbers_equal(a, b) => hash_number(a) == hash_number(b)`.
@(private, require_results)
hash_number :: proc(d: ^Differ, doc: ^tape.Document, at: tape.Node_Index) -> u64 {
	v := node_num(doc, at, d.scratch)
	switch v.kind {
	case .Int:
		return spell.mix64(u64(v.i))
	case .Uint:
		return spell.residue_hash(false, spell.residue(u128(v.u)))
	case .Decimal:
		h := u64(14695981039346656037)
		if v.neg {
			h = (h ~ 1) * 1099511628211
		}
		if len(v.big_exp) > 0 {
			h = (h ~ 0xff) * 1099511628211
			for c in transmute([]u8)v.big_exp {
				h = (h ~ u64(c)) * 1099511628211
			}
		} else {
			h = (h ~ u64(v.exp)) * 1099511628211
		}
		h = (h ~ 0xfe) * 1099511628211
		for c in transmute([]u8)v.sig {
			if c == '.' {
				continue
			}
			h = (h ~ u64(c)) * 1099511628211
		}
		return spell.mix64(h)
	case .Pos_Inf:
		return spell.mix64(0x7FF0000000000000)
	case .Neg_Inf:
		return spell.mix64(0xFFF0000000000000)
	case .NaN:
		d.has_nan = true
		return spell.mix64(0x7FF8000000000000)
	case .Raw_Bytes:
		return hash_bytes(v.sig)
	}
	return 1
}
