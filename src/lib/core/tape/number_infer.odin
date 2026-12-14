package tape

import "base:intrinsics"
import "stury:lib/base/spell"

// Fast number-kind classification and numeric-domain widening shared by typed/columnar writers
// (Arrow, Parquet) during schema inference.

// Widened numeric domain of a column/field across observed values.
// Distinguishes non-negative signed integers (`Int_Non_Neg`) from signed integers with at least one
// negative value (`Int_Signed`) so mixing `0..=max(i64)` with `Uint` promotes to `Uint`, while mixing
// `< 0` with `Uint` widens to `Float`.
Number_Domain :: enum u8 {
	None,        // no number observed yet
	Int_Non_Neg, // `0..=max(i64)` only (materializes as signed `i64`; promotes to `.Uint` on `.Uint`)
	Int_Signed,  // at least one `< 0` `i64` (materializes as signed `i64`; widens to `.Float` on `.Uint`)
	Uint,        // unsigned `u64` (materializes as unsigned `u64`; widens to `.Float` on negative `.Int`)
	Float,       // IEEE 754 `f64` (absorbing for all non-`.Wide` numbers)
}

// Reports whether `doc`'s plain unflagged `.Number` nodes can be classified directly from `doc.src`
// without invoking `doc.format.number`.
@(require_results)
has_fast_text_numbers :: #force_inline proc "contextless" (doc: ^Document) -> bool {
	return .Held not_in doc.flags && is_standard_decimal_format(doc.format)
}

// Short ASCII decimal scan for unspelled tokens (`t.spelling == 0`, `1..=18` bytes).
@(private = "file", cold, require_results)
classify_unspelled_text_number :: #force_no_inline proc "contextless" (src: []u8, t: Node) -> (kind: spell.Number_Kind, is_neg: bool, ok: bool) #no_bounds_check {
	n := int(t.n)
	if n == 0 || n > 18 || t.lo + u64(n) > u64(len(src)) {
		return {}, false, false
	}
	b := src[t.lo:][:n]
	i := 0
	neg := false
	if b[0] == '-' {
		if n < 2 {
			return {}, false, false
		}
		neg = true
		i = 1
	}
	first := b[i]
	if first - '0' > 9 {
		return {}, false, false
	}
	i += 1
	if first == '0' {
		if i == n {
			// `"0"` or `"-0"` -> Int, non-negative (`i64(0) < 0` is false).
			return .Int, false, true
		}
		if b[i] != '.' {
			return {}, false, false
		}
	}
	has_dot := false
	for ; i < n; i += 1 {
		c := b[i]
		if c - '0' <= 9 {
			continue
		}
		if c == '.' && !has_dot && i + 1 < n {
			has_dot = true
			continue
		}
		return {}, false, false
	}
	if has_dot {
		return .Float, false, true
	}
	return .Int, neg, true
}

// Fast classification of short unheld RFC 8259 ASCII decimal numbers during schema inference, avoiding
// full float/int parsing when only `.Int`/`.Float` and negative-integer sign matter.
// - On spelled tokens (`t.spelling != 0`), uses pre-scanned `number_digits(t.spelling)` with zero
//   reads from `src` for non-negative integers (`1..=18` digits) and non-saturated fractions
//   (`1..=30` integer digits, `1..=30` fraction digits, guaranteed `< 10^30` and `<= 60 <= MAX_NUMBER_DIGITS`).
// - On unspelled tokens (`t.spelling == 0`), scans `1..=18`-byte ASCII decimals directly.
// - Returns `is_neg = true` iff `kind == .Int` and the integer value is strictly negative (`< 0`;
//   `"-0"` parses as `i64(0)`, so `is_neg == false`).
// - Returns `ok = false` for exponents, 19+ digit integers, saturated digit counts, non-decimal kinds,
//   or invalid/out-of-range spans; callers fall back to `node_number`.
@(require_results)
classify_short_text_number :: #force_inline proc "contextless" (src: []u8, t: Node) -> (kind: spell.Number_Kind, is_neg: bool, ok: bool) #no_bounds_check {
	if t.kind != .Number {
		return {}, false, false
	}
	sp := t.spelling
	if intrinsics.expect(sp != 0, true) {
		if intrinsics.expect(sp & (NUMBER_KIND | NUMBER_EXP | NUMBER_POINT) == 0, true) {
			idig, fdig := number_digits(sp)
			if fdig == 0 {
				if intrinsics.expect(uint(idig - 1) < 18, true) {
					if intrinsics.expect(int(t.n) == idig, true) {
						return .Int, false, true
					}
					if int(t.n) == idig + 1 && t.lo + u64(t.n) <= u64(len(src)) && src[t.lo] == '-' {
						// `"-0"` parses as `i64(0)`, which is non-negative (`i64(0) < 0` is false).
						return .Int, t.n != 2 || src[t.lo + 1] != '0', true
					}
				}
			} else if intrinsics.expect(uint(idig - 1) < 30 && fdig < 31, true) {
				return .Float, false, true
			}
		}
		return {}, false, false
	}
	return classify_unspelled_text_number(src, t)
}

// Classifies number node `at` of `doc` into its `spell.Number_Kind` and strictly-negative-int flag,
// using `classify_short_text_number` when `fast_text_num` is true and falling back to `node_number`.
@(require_results)
classify_number :: #force_inline proc "contextless" (
	doc: ^Document,
	at: Node_Index,
	fast_text_num: bool,
) -> (kind: spell.Number_Kind, is_neg: bool, ok: bool) #no_bounds_check {
	if at == NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return {}, false, false
	}
	if fast_text_num {
		if nk, neg, fast_ok := classify_short_text_number(doc.src, doc.nodes[at]); fast_ok {
			return nk, neg, true
		}
	}
	num, nok := node_number(doc, at)
	if !nok {
		return {}, false, false
	}
	return num.kind, num.kind == .Int && i64(num.bits) < 0, true
}

// Widens `cur` with a classified number (`kind`, `is_neg`). Returns `ok = false` for `.Wide`.
@(require_results)
widen_number_domain :: #force_inline proc "contextless" (
	cur: Number_Domain,
	kind: spell.Number_Kind,
	is_neg: bool,
) -> (next: Number_Domain, ok: bool) {
	switch kind {
	case .Int:
		switch cur {
		case .None, .Int_Non_Neg: return .Int_Signed if is_neg else .Int_Non_Neg, true
		case .Int_Signed:         return .Int_Signed, true
		case .Uint:               return .Float if is_neg else .Uint, true
		case .Float:              return .Float, true
		}
	case .Uint:
		switch cur {
		case .None, .Int_Non_Neg, .Uint: return .Uint, true
		case .Int_Signed, .Float:        return .Float, true
		}
	case .Float:
		return .Float, true
	case .Wide:
		return cur, false
	}
	return cur, false
}

@(private = "file", cold, require_results)
widen_number_slow :: #force_no_inline proc "contextless" (
	cur: Number_Domain,
	doc: ^Document,
	at: Node_Index,
) -> (next: Number_Domain, ok: bool) {
	num, nok := node_number(doc, at)
	if !nok {
		return cur, false
	}
	return widen_number_domain(cur, num.kind, num.kind == .Int && i64(num.bits) < 0)
}

// Hot-path widening for a preloaded `.Number` node `t == doc.nodes[at]` with hoisted `src == doc.src`.
// Avoids reloading `doc.nodes`/`doc.src` inside tight inference loops and keeps `node_number` out of line.
// Precondition: `at < len(doc.nodes)` and `t == doc.nodes[at]` with `t.kind == .Number`.
@(require_results)
widen_number_node :: #force_inline proc "contextless" (
	cur: Number_Domain,
	doc: ^Document,
	src: []u8,
	at: Node_Index,
	t: Node,
	fast_text_num: bool,
) -> (next: Number_Domain, ok: bool) #no_bounds_check {
	if intrinsics.expect(fast_text_num, true) {
		sp := t.spelling
		if intrinsics.expect(sp != 0, true) {
			if intrinsics.expect(sp & (NUMBER_KIND | NUMBER_EXP | NUMBER_POINT) == 0, true) {
				idig, fdig := number_digits(sp)
				if fdig == 0 {
					if intrinsics.expect(uint(idig - 1) < 18, true) {
						if intrinsics.expect(int(t.n) == idig, true) {
							return .Int_Non_Neg if cur == .None else cur, true
						}
						if int(t.n) == idig + 1 && t.lo + u64(t.n) <= u64(len(src)) && src[t.lo] == '-' {
							return widen_number_domain(cur, .Int, t.n != 2 || src[t.lo + 1] != '0')
						}
					}
				} else if intrinsics.expect(uint(idig - 1) < 30 && fdig < 31, true) {
					return .Float, true
				}
			}
			return widen_number_slow(cur, doc, at)
		}
		if nk, is_neg, fast_ok := classify_unspelled_text_number(src, t); fast_ok {
			return widen_number_domain(cur, nk, is_neg)
		}
	}
	return widen_number_slow(cur, doc, at)
}

// Classifies number node `at` of `doc` and widens `cur`. Returns `ok = false` on invalid index,
// non-number node, decode failure, or `.Wide`.
@(require_results)
widen_number :: #force_inline proc "contextless" (
	cur: Number_Domain,
	doc: ^Document,
	at: Node_Index,
	fast_text_num: bool,
) -> (next: Number_Domain, ok: bool) #no_bounds_check {
	if at == NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return cur, false
	}
	t := doc.nodes[at]
	if t.kind != .Number {
		return cur, false
	}
	return widen_number_node(cur, doc, doc.src, at, t, fast_text_num)
}
