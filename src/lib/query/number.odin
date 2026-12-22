package query

import "base:runtime"
import "core:math"
import "core:math/big"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Number predicates, conversions (`number_of`, `as_f64`, `as_i64`, `trunc_i64`, `is_integer`), parsing, and formatting.

@(private) TWO_63 :: f64(9223372036854775808)

is_number :: #force_inline proc "contextless" (v: Value) -> bool {
	#partial switch v.kind {
	case .Int, .Double, .Big: return true
	case .Node:               return node_token(v).kind == .Number
	case .Overlay:            return overlay_type(v) == .Number
	}
	return false
}

// True when `v` is a floating-point NaN, whether held inline as `.Double` or inside a `.Node`/`.Overlay`.
is_nan_value :: #force_inline proc(v: Value) -> bool {
	#partial switch v.kind {
	case .Double:
		return math.is_nan(v.f)
	case .Node:
		if node_token(v).kind != .Number {
			return false
		}
		return math.is_nan(as_f64(v))
	case .Overlay:
		if overlay_type(v) != .Number {
			return false
		}
		return math.is_nan(as_f64(v))
	}
	return false
}

@(private)
is_integral_f64 :: #force_inline proc "contextless" (f: f64) -> bool {
	return f == math.trunc(f) && !math.is_inf(f)
}

@(private)
is_plain_int_form :: #force_inline proc "contextless" (form: tape.Number_Form) -> bool {
	return form.frac_digits == 0 && !form.exponent && !form.point && form.kind == 0
}

@(private = "file")
number_to_f64 :: #force_inline proc "contextless" (n: spell.Number, b: []u8) -> f64 {
	switch n.kind {
	case .Int:   return f64(i64(n.bits))
	case .Uint:  return f64(n.bits)
	case .Float: return transmute(f64)n.bits
	case .Wide:  return spell.wide_double(b)
	}
	return 0
}

@(private)
spelled_as_f64 :: proc "contextless" (s: string) -> (f64, bool) {
	b := transmute([]u8)s
	sn, valid := spell.number_loose(b, 0, u64(len(b)))
	if !valid {
		return 0, false
	}
	return number_to_f64(sn, b), true
}

@(private)
spelled_as_i64 :: proc(s: string) -> (i64, bool) {
	b := transmute([]u8)s
	if sn, valid := spell.number_loose(b, 0, u64(len(b))); valid {
		if sn.kind == .Int {
			return i64(sn.bits), true
		}
		if sn.kind == .Float {
			return as_i64(double_value(transmute(f64)sn.bits))
		}
	}
	return 0, false
}

@(private)
spelled_is_integer :: proc "contextless" (s: string) -> bool {
	if spell.is_plain_int_dec(s) {
		return true
	}
	b := transmute([]u8)s
	if sn, valid := spell.number_loose(b, 0, u64(len(b))); valid {
		#partial switch sn.kind {
		case .Int, .Uint: return true
		case .Float:      return is_integral_f64(transmute(f64)sn.bits)
		}
	}
	return false
}

@(require_results)
number_of :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if v.kind == .Overlay {
		return overlay_number_of(h, v)
	}
	if v.kind != .Node {
		return retain(v), .Ok
	}
	d, at := (^Doc_Block)(v.p), tape.Node_Index(v.n)
	n, nok := tape.node_number(&d.doc, at)
	if !nok {
		return NULL, .Ok
	}
	switch n.kind {
	case .Int:  return int_value(i64(n.bits)), .Ok
	case .Uint: return big_from_u64(h, n.bits)
	case .Float, .Wide:
		if d.doc.format != nil && .Binary in d.doc.format.caps {
			buf: [512]u8
			alloc := heap_allocator(h)
			if n.kind == .Float {
				f := transmute(f64)n.bits
				if !math.is_inf(f) && !math.is_nan(f) && abs(f) >= f64(u64(1) << 53) && f == math.trunc(f) {
					s, owned, st := tape.decode_text(&d.doc, at, buf[:], alloc)
					defer delete(owned, alloc)
					if st == .Ok && spell.is_plain_int_dec(s) {
						return big_from_text(h, s)
					}
				}
				return double_value(f), .Ok
			}
			s, owned, st := tape.decode_text(&d.doc, at, buf[:], alloc)
			defer delete(owned, alloc)
			if st == .Ok {
				if spell.is_plain_int_dec(s) {
					return big_from_text(h, s)
				}
				if sn, valid := spell.number_strict(transmute([]u8)s, 0, u64(len(s))); valid {
					switch sn.kind {
					case .Int:   return int_value(i64(sn.bits)), .Ok
					case .Uint:  return big_from_u64(h, sn.bits)
					case .Float: return double_value(transmute(f64)sn.bits), .Ok
					case .Wide:  return double_value(spell.wide_double(transmute([]u8)s)), .Ok
					}
				}
			}
			return double_value(math.nan_f64()), .Ok
		}
		form, _ := tape.number_form(&d.doc, at)
		if is_plain_int_form(form) {
			return big_from_text(h, string(node_bytes(v)))
		}
		return double_value(spell.wide_double(node_bytes(v)) if n.kind == .Wide else transmute(f64)n.bits), .Ok
	}
	return NULL, .Ok
}

// The most bytes a binary number's text holds: the formats give no text for a number past it, and `text_room` says 0.
@(private = "file")
BINARY_TEXT_MAX :: 32 * 1024

@(private = "file", require_results)
binary_text :: proc(doc: ^tape.Document, at: tape.Node_Index, buf: []u8) -> (string, bool) {
	room := tape.text_room(doc, at)
	if room <= 0 || room > len(buf) {
		return "", false
	}
	return tape.node_text(doc, at, buf[:room])
}

// NaN for a text that does not decode.
@(private = "file", require_results)
binary_f64 :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index) -> f64 {
	buf: [BINARY_TEXT_MAX]u8
	if s, ok := binary_text(doc, at, buf[:]); ok {
		if f, valid := spelled_as_f64(s); valid {
			return f
		}
	}
	return math.nan_f64()
}

@(private = "file", require_results)
binary_is_integer :: #force_no_inline proc(doc: ^tape.Document, at: tape.Node_Index) -> bool {
	buf: [BINARY_TEXT_MAX]u8
	s, ok := binary_text(doc, at, buf[:])
	return ok && spelled_is_integer(s)
}

as_f64 :: proc(v: Value) -> f64 {
	#partial switch v.kind {
	case .Int:     return f64(v.i)
	case .Double:  return v.f
	case .Big:     f, _ := big.int_get_float(&(^Big_Block)(v.p).value); return f
	case .Overlay: return overlay_as_f64(v)
	case .Node:
		d, at := (^Doc_Block)(v.p), tape.Node_Index(v.n)
		n, _ := tape.node_number(&d.doc, at)
		switch n.kind {
		case .Int:   return f64(i64(n.bits))
		case .Uint:  return f64(n.bits)
		case .Float: return transmute(f64)n.bits
		case .Wide:
			if d.doc.format != nil && .Binary in d.doc.format.caps {
				return binary_f64(&d.doc, at)
			}
			return spell.wide_double(node_bytes(v))
		}
	}
	return 0
}

as_exact_i64 :: proc(v: Value) -> (i64, bool) {
	if v.kind == .Int {
		return v.i, true
	}
	if v.kind == .Node {
		if n, nok := tape.node_number(&(^Doc_Block)(v.p).doc, tape.Node_Index(v.n)); nok && n.kind == .Int {
			return i64(n.bits), true
		}
	}
	if v.kind == .Overlay {
		return overlay_as_exact_i64(v)
	}
	return 0, false
}

as_i64 :: proc(v: Value) -> (i64, bool) {
	#partial switch v.kind {
	case .Int: return v.i, true
	case .Double:
		if v.f == math.trunc(v.f) && v.f >= -TWO_63 && v.f < TWO_63 {
			return i64(v.f), true
		}
	case .Node:
		d, at := (^Doc_Block)(v.p), tape.Node_Index(v.n)
		if n, nok := tape.node_number(&d.doc, at); nok {
			if n.kind == .Int {
				return i64(n.bits), true
			}
			if n.kind == .Float {
				if d.doc.format == nil || .Binary not_in d.doc.format.caps {
					form, _ := tape.number_form(&d.doc, at)
					if is_plain_int_form(form) {
						return 0, false
					}
				}
				return as_i64(double_value(transmute(f64)n.bits))
			}
		}
	case .Overlay: return overlay_as_i64(v)
	}
	return 0, false
}

trunc_i64 :: proc(v: Value) -> i64 {
	if i, ok := as_i64(v); ok {
		return i
	}
	if v.kind == .Big {
		return min(i64) if big_negative(v) else max(i64)
	}
	if _, is_uint, dec, is_big := node_big_int(v); is_big {
		if is_uint {
			return max(i64)
		}
		neg, _ := spell.decimal_parts(dec)
		return min(i64) if neg else max(i64)
	}
	f := as_f64(v)
	if math.is_nan(f) { return 0 }
	if f >= TWO_63    { return max(i64) }
	if f <= -TWO_63   { return min(i64) }
	return i64(f)
}

is_integer :: proc(v: Value) -> bool {
	#partial switch v.kind {
	case .Int, .Big: return true
	case .Double:    return is_integral_f64(v.f)
	case .Overlay:   return overlay_is_integer(v)
	case .Node:
		d, at := (^Doc_Block)(v.p), tape.Node_Index(v.n)
		n, nok := tape.node_number(&d.doc, at)
		if !nok {
			return false
		}
		#partial switch n.kind {
		case .Int, .Uint: return true
		case .Float:      return is_integral_f64(transmute(f64)n.bits)
		}
		if d.doc.format != nil && .Binary in d.doc.format.caps {
			return binary_is_integer(&d.doc, at)
		}
		form, _ := tape.number_form(&d.doc, at)
		return is_plain_int_form(form)
	}
	return false
}

@(private)
write_integer :: proc(h: ^Heap, out: ^[dynamic]u8, v: Value) -> Status {
	if v.kind == .Int {
		buf: [24]u8
		return put_bytes(h, out, string(buf[:spell.put_i64(raw_data(&buf), v.i)]))
	}
	alloc := heap_allocator(h)
	s, err := big.int_itoa_string(&(^Big_Block)(v.p).value, 10, false, alloc)
	if err != nil {
		return fail_memory(h)
	}
	defer delete(s, alloc)
	return put_bytes(h, out, s)
}

// Whether `s` is a signed or unsigned spelling of NaN or Infinity (case-insensitive).
is_named_nonfinite :: proc(s: string) -> bool {
	name := s[1:] if len(s) > 0 && (s[0] == '+' || s[0] == '-') else s
	return strings.equal_fold(name, "nan") || strings.equal_fold(name, "inf") || strings.equal_fold(name, "infinity")
}

@(require_results)
parse_number :: proc(h: ^Heap, text: string, loose := false) -> (v: Value, ok: bool, status: Status) {
	b := transmute([]u8)text
	if len(b) == 0 {
		return NULL, false, .Ok
	}
	if !loose {
		n, good := spell.number_strict(b, 0, u64(len(b)))
		if !good {
			return NULL, false, .Ok
		}
		if spell.is_plain_int_dec(text) {
			if n.kind == .Int {
				return int_value(i64(n.bits)), true, .Ok
			}
			x, s := big_from_text(h, text)
			return x, s == .Ok, s
		}
		return double_value(number_to_f64(n, b)), true, .Ok
	}
	if is_named_nonfinite(text) {
		name := text[1:] if text[0] == '+' || text[0] == '-' else text
		f := math.nan_f64() if strings.equal_fold(name, "nan") else math.inf_f64(-1 if text[0] == '-' else 1)
		return double_value(f), true, .Ok
	}
	body := text[1:] if text[0] == '+' else text
	if spell.is_plain_int_dec(body) {
		x, s := big_from_text(h, body)
		return x, s == .Ok, s
	}
	if !is_loose_decimal_text(text) {
		return NULL, false, .Ok
	}
	f, nr, good := strconv.parse_f64_prefix(text)
	if nr != len(text) {
		return NULL, false, .Ok
	}
	if !good {
		f = spell.wide_double(b)
	}
	return double_value(f), true, .Ok
}

@(private = "file")
is_loose_decimal_text :: proc "contextless" (s: string) -> bool {
	digits := false
	for c, i in transmute([]u8)s {
		switch c {
		case '0' ..= '9':
			digits = true
		case '+', '-':
			if i > 0 && s[i - 1] != 'e' && s[i - 1] != 'E' {
				return false
			}
		case '.', 'e', 'E':
		case:
			return false
		}
	}
	return digits
}

@(private = "file")
split_int_digits :: proc(buf: []u8, v: i64) -> (neg: bool, digits: string) {
	raw := strconv.write_int(buf, v, 10)
	if raw[0] == '-' {
		return true, raw[1:]
	}
	return false, raw
}

// Exact decimal integer digits of `x` (truncating toward zero for doubles), with `owned` non-empty when heap-allocated.
// Precondition: `len(buf) >= 310`.
@(private)
format_decimal_int :: proc(h: ^Heap, x: Value, buf: []u8, alloc: runtime.Allocator) -> (neg: bool, digits: string, owned: string, status: Status) {
	#partial switch x.kind {
	case .Int:
		neg, digits = split_int_digits(buf, x.i)
		return neg, digits, "", .Ok
	case .Big:
		s, err := big.int_itoa_string(&(^Big_Block)(x.p).value, 10, false, alloc)
		if err != nil {
			return false, "", "", fail_memory(h)
		}
		if len(s) > 0 && s[0] == '-' {
			return s[1:] != "0", s[1:], s, .Ok
		}
		return false, s, s, .Ok
	case .Double:
		if math.is_nan(x.f) || math.is_inf(x.f) {
			return false, "", "", fail(h, .Range, .Number_Format, x)
		}
		raw := strconv.write_float(buf, math.trunc(x.f), 'f', 0, 64)
		d := raw[1:]
		return raw[0] == '-' && d != "0", d, "", .Ok
	case .Node, .Overlay:
		if x.kind == .Node {
			d, at := (^Doc_Block)(x.p), tape.Node_Index(x.n)
			if n, ok := tape.node_number(&d.doc, at); ok {
				#partial switch n.kind {
				case .Int:
					neg, digits = split_int_digits(buf, i64(n.bits))
					return neg, digits, "", .Ok
				case .Uint:
					return false, strconv.write_uint(buf, n.bits, 10), "", .Ok
				}
			}
		}
		if u, is_uint, dec, is_big := node_big_int(x); is_big {
			if is_uint {
				return false, strconv.write_uint(buf, u, 10), "", .Ok
			}
			if len(dec) > 0 && dec[0] == '+' {
				dec = dec[1:]
			}
			neg, digits = spell.decimal_parts(dec)
			return neg, digits, "", .Ok
		}
		num, ns := number_of(h, x)
		if ns != .Ok {
			return false, "", "", ns
		}
		defer release(h, num)
		return format_decimal_int(h, num, buf, alloc)
	}
	return false, "", "", fail(h, .Types, .Number_Format, x)
}
