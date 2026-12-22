package query

import "base:intrinsics"
import "core:math"
import "core:math/big"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Exact integer (`i64` / `big.Int`) and floating-point arithmetic, mathematical comparisons, and numeric hashing.
// A `Big` never holds a value that fits `i64` (`normal_big`). `compare_numbers` orders NaN below every number and
// equal to itself; `numbers_equal` makes it unequal to itself.

@(require_results)
num_add :: proc(h: ^Heap, a, b: Value) -> (res: Value, status: Status) {
	if a.kind == .Int && b.kind == .Int {
		if r, ov := intrinsics.overflow_add(a.i, b.i); !ov {
			return int_value(r), .Ok
		}
	}
	return num_slow(h, .Add, a, b)
}

@(require_results)
num_sub :: proc(h: ^Heap, a, b: Value) -> (res: Value, status: Status) {
	if a.kind == .Int && b.kind == .Int {
		if r, ov := intrinsics.overflow_sub(a.i, b.i); !ov {
			return int_value(r), .Ok
		}
	}
	return num_slow(h, .Subtract, a, b)
}

@(require_results)
num_mul :: proc(h: ^Heap, a, b: Value) -> (res: Value, status: Status) {
	if a.kind == .Int && b.kind == .Int {
		if r, ov := intrinsics.overflow_mul(a.i, b.i); !ov {
			return int_value(r), .Ok
		}
	}
	return num_slow(h, .Multiply, a, b)
}

@(require_results)
num_div :: proc(h: ^Heap, a, b: Value) -> (res: Value, status: Status) {
	if a.kind == .Int && b.kind == .Int && b.i != 0 && !(a.i == min(i64) && b.i == -1) {
		return (int_value(a.i / b.i) if a.i % b.i == 0 else double_value(f64(a.i) / f64(b.i))), .Ok
	}
	return num_slow(h, .Divide, a, b)
}

@(private = "file")
int_rem :: #force_inline proc(h: ^Heap, a, b: i64, orig_a, orig_b: Value) -> (Value, Status) {
	if b == 0 {
		return NULL, fail(h, .Zero_Divisor, .Remainder, orig_a, orig_b)
	}
	return int_value(0 if b == -1 else a % b), .Ok
}

@(require_results)
num_rem :: proc(h: ^Heap, a, b: Value, truncate: bool) -> (res: Value, status: Status) {
	if a.kind == .Int && b.kind == .Int {
		return int_rem(h, a.i, b.i, a, b)
	}
	na := number_of(h, a) or_return
	defer release(h, na)
	nb := number_of(h, b) or_return
	defer release(h, nb)
	if na.kind == .Double || nb.kind == .Double {
		x, y := as_f64(na), as_f64(nb)
		if math.is_nan(x) || math.is_nan(y) {
			return double_value(math.nan_f64()), .Ok
		}
		if !truncate {
			if y == 0 {
				return NULL, fail(h, .Zero_Divisor, .Remainder, a, b)
			}
			return double_value(math.mod(x, y)), .Ok
		}
	}
	ia := integer_part(h, na) or_return
	defer release(h, ia)
	ib := integer_part(h, nb) or_return
	defer release(h, ib)
	if ia.kind == .Int && ib.kind == .Int {
		return int_rem(h, ia.i, ib.i, a, b)
	}
	return big_op(h, .Remainder, ia, ib, a, b)
}

@(private = "file", require_results)
integer_part :: proc(h: ^Heap, x: Value) -> (res: Value, status: Status) {
	if x.kind != .Double {
		return retain(x), .Ok
	}
	f := math.trunc(x.f)
	if f >= -TWO_63 && f < TWO_63 {
		return int_value(i64(f)), .Ok
	}
	if math.is_inf(f) {
		return int_value(max(i64) if f > 0 else min(i64)), .Ok
	}
	buf: [400]u8
	return big_from_text(h, strconv.write_float(buf[:], f, 'f', 0, 64, {}))
}

@(require_results)
num_neg :: proc(h: ^Heap, a: Value) -> (res: Value, status: Status) {
	if a.kind == .Int && a.i != min(i64) {
		return int_value(-a.i), .Ok
	}
	x := number_of(h, a) or_return
	defer release(h, x)
	if x.kind == .Double {
		return double_value(-x.f), .Ok
	}
	if x.kind == .Int && x.i != min(i64) {
		return int_value(-x.i), .Ok
	}
	if x.kind == .Int {
		return big_from_u64(h, u64(1) << 63)
	}
	r := alloc_big(h) or_return
	if big.int_neg(&(^Big_Block)(r.p).value, &(^Big_Block)(x.p).value, heap_allocator(h)) != nil {
		release(h, r)
		return NULL, fail_memory(h)
	}
	return normal_big(h, r), .Ok
}

@(private = "file")
checked_int_op :: #force_inline proc "contextless" (op: Op, a, b: i64) -> (r: i64, overflow: bool) {
	#partial switch op {
	case .Add:      return intrinsics.overflow_add(a, b)
	case .Subtract: return intrinsics.overflow_sub(a, b)
	}
	return intrinsics.overflow_mul(a, b)
}

@(private = "file")
num_slow :: proc(h: ^Heap, op: Op, a, b: Value) -> (res: Value, status: Status) {
	x := number_of(h, a) or_return
	defer release(h, x)
	y := number_of(h, b) or_return
	defer release(h, y)
	if x.kind == .Double || y.kind == .Double {
		p, q := as_f64(x), as_f64(y)
		#partial switch op {
		case .Add:      return double_value(p + q), .Ok
		case .Subtract: return double_value(p - q), .Ok
		case .Multiply: return double_value(p * q), .Ok
		case .Divide:
			if q == 0 {
				return NULL, fail(h, .Zero_Divisor, .Divide, a, b)
			}
			return double_value(p / q), .Ok
		}
		return NULL, .Ok
	}
	if x.kind == .Int && y.kind == .Int && op != .Divide {
		r, ov := checked_int_op(op, x.i, y.i)
		if !ov {
			return int_value(r), .Ok
		}
	}
	if op == .Divide {
		if big_is_zero(y) {
			return NULL, fail(h, .Zero_Divisor, .Divide, a, b)
		}
		if x.kind == .Int && y.kind == .Int && !(x.i == min(i64) && y.i == -1) {
			return num_div(h, x, y)
		}
	}
	return big_op(h, op, x, y, a, b)
}

@(private = "file")
big_op :: proc(h: ^Heap, op: Op, x, y: Value, a, b: Value) -> (res: Value, status: Status) {
	bx, by: big.Int
	defer big.int_destroy(&bx, &by)
	px := big_operand(h, x, &bx) or_return
	py := big_operand(h, y, &by) or_return
	r := alloc_big(h) or_return
	dst, alloc := &(^Big_Block)(r.p).value, heap_allocator(h)
	err: big.Error
	#partial switch op {
	case .Add:      err = big.int_add(dst, px, py, alloc)
	case .Subtract: err = big.int_sub(dst, px, py, alloc)
	case .Multiply: err = big.int_mul(dst, px, py, alloc)
	case .Divide:
		rem: big.Int
		defer big.int_destroy(&rem)
		err = big.int_divmod(dst, &rem, px, py, alloc)
		if err == nil {
			if zero, _ := big.int_is_zero(&rem); !zero {
				f, ok := big_div_f64(px, py, alloc)
				release(h, r)
				if !ok {
					return NULL, fail_memory(h)
				}
				return double_value(f), .Ok
			}
		}
	case .Remainder:
		if zero, _ := big.int_is_zero(py); zero {
			release(h, r)
			return NULL, fail(h, .Zero_Divisor, .Remainder, a, b)
		}
		q: big.Int
		defer big.int_destroy(&q)
		err = big.int_divmod(&q, dst, px, py, alloc)
	}
	if err != nil {
		release(h, r)
		return NULL, fail_memory(h)
	}
	return normal_big(h, r), .Ok
}

@(private = "file")
big_div_f64 :: proc(px, py: ^big.Int, alloc := context.allocator) -> (f64, bool) {
	bx, _ := big.count_bits(px)
	by, _ := big.count_bits(py)
	neg := (px.sign == .Negative) != (py.sign == .Negative)
	if bx == 0 || by - bx > 1080 {
		return (-0.0 if neg else 0.0), true
	}
	if bx - by > 1025 {
		return math.inf_f64(-1 if neg else 1), true
	}
	if bx <= 1020 && by <= 1020 {
		fx, _ := big.int_get_float(px)
		fy, _ := big.int_get_float(py)
		return fx / fy, true
	}
	// Exact single-rounding scaled division: normal quotients land in (2^54, 2^56) so bit 0 is strictly sticky;
	// subnormal-boundary quotients (bx - by <= -1022) scale to 2^-1074 and apply round-to-nearest-even directly.
	sub := bx - by <= -1022
	shift := 1074 if sub else (55 - (bx - by))
	num, den, q, rem: big.Int
	defer big.int_destroy(&num, &den, &q, &rem)
	err := big.int_abs(&num, px, alloc)
	if err == nil { err = big.int_abs(&den, py, alloc) }
	if err == nil && shift > 0 { err = big.int_shl(&num, &num, shift, alloc) }
	if err == nil && shift < 0 { err = big.int_shl(&den, &den, -shift, alloc) }
	if err == nil { err = big.int_divmod(&q, &rem, &num, &den, alloc) }
	if err != nil { return 0, false }
	q64, qerr := big.int_get_u64(&q)
	if qerr != nil { return 0, false }
	r: f64
	if sub {
		if err = big.int_shl(&rem, &rem, 1, alloc); err != nil { return 0, false }
		cmp, _ := big.int_compare(&rem, &den)
		if cmp > 0 || (cmp == 0 && (q64 & 1) == 1) { q64 += 1 }
		r = math.ldexp(f64(q64), -1074)
	} else {
		rem_zero, _ := big.int_is_zero(&rem)
		r = math.ldexp(f64(q64 | u64(!rem_zero)), -shift)
	}
	return (-r if neg else r), true
}

@(private = "file")
big_extract_top :: proc(x: ^big.Int, total_bits, count: int) -> (top: u64, tail_nonzero: bool) {
	B :: big._DIGIT_BITS
	lo := total_bits - count
	lo_limb, lo_bit := lo / B, uint(lo % B)
	for k in 0 ..< lo_limb {
		if x.digit[k] != 0 {
			tail_nonzero = true
			break
		}
	}
	tail_nonzero ||= lo_bit > 0 && u64(x.digit[lo_limb]) & ((u64(1) << lo_bit) - 1) != 0
	shift := 0
	for k := lo_limb; k < x.used; k += 1 {
		d := u64(x.digit[k])
		if k == lo_limb {
			top, shift = d >> lo_bit, B - int(lo_bit)
		} else {
			if shift < 64 {
				top |= d << uint(shift)
			}
			shift += B
		}
	}
	return
}

@(private = "file")
big_operand :: proc(h: ^Heap, v: Value, room: ^big.Int) -> (res: ^big.Int, status: Status) {
	if v.kind == .Big {
		return &(^Big_Block)(v.p).value, .Ok
	}
	if big.int_set_from_integer(room, v.i, allocator = heap_allocator(h)) != nil {
		return nil, fail_memory(h)
	}
	return room, .Ok
}

@(private = "file")
alloc_big :: proc(h: ^Heap) -> (res: Value, status: Status) {
	b := alloc_block(h, size_of(Big_Block)) or_return
	(^Big_Block)(b).value = {}
	return {p = b, kind = .Big, held = true}, .Ok
}

@(private)
big_clone :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	r := alloc_big(h) or_return
	if big.int_copy(&(^Big_Block)(r.p).value, &(^Big_Block)(v.p).value, allocator = heap_allocator(h)) != nil {
		release(h, r)
		return NULL, fail_memory(h)
	}
	return r, .Ok
}

@(private = "file")
normal_big :: proc(h: ^Heap, r: Value) -> Value {
	x := &(^Big_Block)(r.p).value
	if i, err := big.int_get_i64(x); err == nil {
		release(h, r)
		return int_value(i)
	}
	return r
}

@(private)
big_negative :: #force_inline proc(v: Value) -> bool { return (^Big_Block)(v.p).value.sign == .Negative }

@(private = "file")
big_is_zero :: proc(v: Value) -> bool {
	if v.kind == .Int {
		return v.i == 0
	}
	z, _ := big.int_is_zero(&(^Big_Block)(v.p).value)
	return z
}

@(private)
big_from_u64 :: proc(h: ^Heap, u: u64) -> (res: Value, status: Status) {
	r := alloc_big(h) or_return
	if big.int_set_from_integer(&(^Big_Block)(r.p).value, u, allocator = heap_allocator(h)) != nil {
		release(h, r)
		return NULL, fail_memory(h)
	}
	return r, .Ok
}

@(private, require_results)
big_from_text :: proc(h: ^Heap, text: string) -> (res: Value, status: Status) {
	if i, ok := strconv.parse_i64_of_base(text, 10); ok {
		return int_value(i), .Ok
	}
	r := alloc_big(h) or_return
	if big.int_atoi(&(^Big_Block)(r.p).value, text, 10, allocator = heap_allocator(h)) != nil {
		release(h, r)
		return NULL, fail_memory(h)
	}
	return normal_big(h, r), .Ok
}

@(private = "file")
compare_f64 :: #force_inline proc "contextless" (a, b: f64) -> int {
	an, bn := a != a, b != b
	return (int(bn) - int(an)) if (an || bn) else (int(a > b) - int(a < b))
}

compare_numbers :: proc(h: ^Heap, a, b: Value) -> int {
	if a.kind == .Int && b.kind == .Int {
		return int(a.i > b.i) - int(a.i < b.i)
	}
	if a.kind == .Double && b.kind == .Double {
		return compare_f64(a.f, b.f)
	}
	if a.kind == .Int && b.kind == .Double { return -int_against_double(b.f, a.i) }
	if a.kind == .Double && b.kind == .Int { return int_against_double(a.f, b.i) }
	return compare_wide(h, a, b)
}

int_against_double :: #force_inline proc "contextless" (f: f64, i: i64) -> int {
	if f != f || f < -TWO_63 { return -1 }
	if f >= TWO_63           { return 1 }
	t := math.trunc(f)
	if ti := i64(t); ti != i {
		return int(ti > i) - int(ti < i)
	}
	return int(f > t) - int(f < t)
}

@(private = "file")
compare_double_big :: proc(f: f64, y: ^big.Int) -> int {
	if math.is_nan(f) { return -1 }
	if math.is_inf(f) { return 1 if f > 0 else -1 }
	y_neg := y.sign == .Negative
	if f == 0 { return 1 if y_neg else -1 }
	f_neg := f < 0
	if f_neg != y_neg { return -1 if f_neg else 1 }
	bits := transmute(u64)abs(f)
	exp := int((bits >> 52) & 0x7FF) - 1023
	cmp := 0
	if exp < 63 {
		cmp = -1
	} else {
		y_bits, _ := big.count_bits(y)
		if exp + 1 != y_bits {
			cmp = int(exp + 1 > y_bits) - int(exp + 1 < y_bits)
		} else {
			m := (u64(1) << 52) | (bits & ((u64(1) << 52) - 1))
			y_top, y_tail := big_extract_top(y, y_bits, 53)
			cmp = (int(m > y_top) - int(m < y_top)) if m != y_top else (-1 if y_tail else 0)
		}
	}
	return -cmp if f_neg else cmp
}

@(private)
node_big_int :: proc(v: Value) -> (u: u64, is_uint: bool, dec: string, ok: bool) {
	if v.kind == .Overlay {
		return overlay_big_int(v)
	}
	if v.kind != .Node {
		return
	}
	d, at := (^Doc_Block)(v.p), tape.Node_Index(v.n)
	n, _ := tape.node_number(&d.doc, at)
	if n.kind == .Uint {
		return n.bits, true, "", true
	}
	if (n.kind == .Float || n.kind == .Wide) && (d.doc.format == nil || .Binary not_in d.doc.format.caps) {
		form, _ := tape.number_form(&d.doc, at)
		if is_plain_int_form(form) {
			return 0, false, string(node_bytes(v)), true
		}
	}
	return
}

@(private = "file")
compare_decimal :: proc "contextless" (a, b: string) -> int {
	an, ad := spell.decimal_parts(a)
	bn, bd := spell.decimal_parts(b)
	if an != bn {
		return -1 if an else 1
	}
	cmp := int(len(ad) > len(bd)) - int(len(ad) < len(bd))
	if cmp == 0 {
		cmp = int(ad > bd) - int(ad < bd)
	}
	return -cmp if an else cmp
}

@(private = "file")
node_big_decimal :: proc(v: Value, buf: ^[24]u8) -> string {
	u, is_uint, dec, _ := node_big_int(v)
	return strconv.write_uint(buf[:], u, 10) if is_uint else dec
}

@(private = "file")
compare_node_big_double :: proc(a: Value, f: f64) -> int {
	if math.is_nan(f) { return 1 }
	if math.is_inf(f) { return -1 if f > 0 else 1 }
	abuf: [24]u8
	ad := node_big_decimal(a, &abuf)
	aneg, _ := spell.decimal_parts(ad)
	if f == 0 || aneg != (f < 0) || abs(f) < TWO_63 {
		return -1 if aneg else 1
	}
	fbuf: [320]u8
	return compare_decimal(ad, strconv.write_float(fbuf[:], f, 'f', 0, 64, {}))
}

// The answer is 0 with a `.Memory` error in `h.err` when the heap cannot hold the parsed text. `compare` and `equal` turn
// that into their status.
@(private = "file")
compare_node_big_against_big :: proc(h: ^Heap, a: Value, y: ^big.Int) -> int {
	u, is_uint, dec, _ := node_big_int(a)
	if is_uint {
		if y.sign == .Negative { return 1 }
		if y_bits, _ := big.count_bits(y); y_bits > 64 { return -1 }
		yv, _ := big.int_get_u64(y)
		return int(u > yv) - int(u < yv)
	}
	aneg, ad := spell.decimal_parts(dec)
	if aneg != (y.sign == .Negative) {
		return -1 if aneg else 1
	}
	y_bits, _ := big.count_bits(y)
	d := i64(len(ad))
	yb := i64(y_bits)
	if (d - 1) * 33219 > yb * 10000 { return -1 if aneg else 1 }
	if d * 33220 < (yb - 1) * 10000 { return 1 if aneg else -1 }
	tmp: big.Int
	defer big.int_destroy(&tmp)
	if big.int_atoi(&tmp, dec, 10, allocator = heap_allocator(h)) != nil {
		_ = fail_memory(h)
		return 0
	}
	c, _ := big.int_compare(&tmp, y)
	return c
}

@(private = "file")
compare_wide :: proc(h: ^Heap, a, b: Value) -> int {
	x, y := settle(a), settle(b)
	xw, yw := x.kind == .Node || x.kind == .Overlay, y.kind == .Node || y.kind == .Overlay
	if x.kind != .Big && y.kind != .Big && !xw && !yw {
		if (x.kind != .Int && x.kind != .Double) || (y.kind != .Int && y.kind != .Double) {
			return int(x.kind > y.kind) - int(x.kind < y.kind)
		}
		return compare_numbers(h, x, y)
	}
	if x.kind == .Big && y.kind == .Big {
		c, _ := big.int_compare(&(^Big_Block)(x.p).value, &(^Big_Block)(y.p).value)
		return c
	}
	if xw && yw {
		abuf, bbuf: [24]u8
		return compare_decimal(node_big_decimal(x, &abuf), node_big_decimal(y, &bbuf))
	}
	if xw && y.kind == .Big { return compare_node_big_against_big(h, x, &(^Big_Block)(y.p).value) }
	if x.kind == .Big && yw { return -compare_node_big_against_big(h, y, &(^Big_Block)(x.p).value) }
	if x.kind == .Big || xw { return -compare_wide(h, y, x) }
	if y.kind == .Big {
		return (1 if big_negative(y) else -1) if x.kind == .Int else compare_double_big(x.f, &(^Big_Block)(y.p).value)
	}
	if x.kind == .Int {
		ybuf: [24]u8
		yneg, _ := spell.decimal_parts(node_big_decimal(y, &ybuf))
		return 1 if yneg else -1
	}
	return -compare_node_big_double(y, x.f)
}

@(private)
settle :: proc(v: Value) -> Value {
	if v.kind != .Node && v.kind != .Overlay { return v }
	if v.kind == .Node {
		d, at := (^Doc_Block)(v.p), tape.Node_Index(v.n)
		if n, ok := tape.node_number(&d.doc, at); ok {
			if n.kind == .Int { return int_value(i64(n.bits)) }
			if n.kind == .Float && (d.doc.format == nil || .Binary not_in d.doc.format.caps) {
				form, _ := tape.number_form(&d.doc, at)
				if !is_plain_int_form(form) {
					return double_value(transmute(f64)n.bits)
				}
			}
		}
	}
	if _, _, _, is_big := node_big_int(v); is_big { return v }
	if i, ok := as_i64(v); ok { return int_value(i) }
	return double_value(as_f64(v))
}

numbers_equal :: proc(h: ^Heap, a, b: Value) -> bool {
	if a.kind == .Int && b.kind == .Int {
		return a.i == b.i
	}
	if (a.kind != .Int && a.kind != .Big && math.is_nan(as_f64(a))) || (b.kind != .Int && b.kind != .Big && math.is_nan(as_f64(b))) {
		return false
	}
	cmp := compare_numbers(h, a, b)
	return cmp == 0 && h.err.kind != .Memory
}

// A value hashes by its residue modulo 2^61-1, so a double, a `Big` and a wide node of one value agree. The `as_i64`
// return above the residue step is what keeps `e % 61` non-negative there.
@(private)
hash_number :: proc(v: Value, seed: u64 = 0) -> u64 {
	h: u64
	if i, ok := as_i64(v); ok {
		h = spell.mix64(u64(i))
	} else if v.kind == .Big {
		x := &(^Big_Block)(v.p).value
		acc: u64
		#reverse for d in x.digit[:x.used] {
			acc = spell.residue((u128(acc) << big._DIGIT_BITS) + u128(d))
		}
		h = spell.residue_hash(x.sign == .Negative, acc)
	} else if u, is_uint, dec, is_big := node_big_int(v); is_big {
		h = spell.residue_hash(false, spell.residue(u128(u))) if is_uint else spell.decimal_hash(dec)
	} else {
		f := as_f64(v)
		if math.is_nan(f) {
			h = spell.mix64(0x7ff8000000000000 ~ 0x9E3779B97F4A7C15)
		} else if f == 0 {
			h = spell.mix64(0)
		} else if is_integral_f64(f) {
			h = spell.integral_double_hash(f)
		} else {
			h = spell.mix64(transmute(u64)f ~ 0x9E3779B97F4A7C15)
		}
	}
	return h if seed == 0 else spell.mix64(h ~ seed)
}

// Shared numeric rounding with `digits` decimal places (negative rounds left of the decimal point).
// Negative `digits` operate in `f64` (lossy for large `.Big` integers).
// When `js_int_cap` is true (jq), integer results stay within `±2^53`; otherwise `[-2^63, 2^63)` (sq).
@(require_results)
num_round :: proc(x: Value, digits: i64, js_int_cap := false) -> Value {
	if digits >= 0 && is_integer(x) {
		if x.kind != .Int && x.kind != .Big {
			if a := as_f64(x); a == 0 {
				return int_value(0) if digits == 0 else double_value(0)
			}
			if digits == 0 {
				if iv, ok := as_i64(x); ok {
					TWO_53 :: i64(1 << 53)
					if !js_int_cap || (iv >= -TWO_53 && iv <= TWO_53) {
						return int_value(iv)
					}
				}
			}
		}
		return retain(x)
	}
	a := as_f64(x)
	if math.is_nan(a) || math.is_inf(a, 0) {
		return double_value(a)
	}
	TWO_53 :: f64(1 << 53)
	fits_int :: #force_inline proc "contextless" (r: f64, js_cap: bool) -> bool {
		return (r >= -TWO_53 && r <= TWO_53) if js_cap else (r >= -TWO_63 && r < TWO_63)
	}
	if digits == 0 {
		r := math.round(a)
		if r == 0 {
			return int_value(0)
		}
		if fits_int(r, js_int_cap) {
			return int_value(i64(r))
		}
		return double_value(r)
	}
	if digits > 0 {
		if digits > 300 {
			return double_value(a)
		}
		scale := math.pow10_f64(f64(digits))
		scaled := a * scale
		if math.is_inf(scaled, 0) || abs(scaled) >= 4503599627370496.0 {
			return double_value(a)
		}
		r := math.round(scaled) / scale
		return double_value(0 if r == 0 else r)
	}
	if digits < -308 {
		return retain(x) if (x.kind == .Big && math.is_inf(a, 0)) else int_value(0)
	}
	scale := math.pow10_f64(f64(-digits))
	r := math.round(a / scale) * scale
	if r == 0 {
		return int_value(0)
	}
	if !math.is_inf(r, 0) && fits_int(r, js_int_cap) {
		return int_value(i64(r))
	}
	return double_value(r)
}

// Clamps numeric value `x` to `[lo, hi]`, rejecting NaN or inverted bounds and propagating NaN `x`.
@(require_results)
num_clamp :: proc(h: ^Heap, x, lo, hi: Value) -> (res: Value, status: Status) {
	if is_nan_value(lo) || is_nan_value(hi) {
		return NULL, raise_text(h, "clamp: bounds must not be NaN")
	}
	cmp_lh := compare_numbers(h, lo, hi)
	if h.err.kind != .None {
		return NULL, .Error
	}
	if cmp_lh > 0 {
		return NULL, raise_text(h, "clamp: lower bound must not exceed upper bound")
	}
	if is_nan_value(x) {
		return double_value(math.nan_f64()), .Ok
	}
	cmp_xl := compare_numbers(h, x, lo)
	if h.err.kind != .None {
		return NULL, .Error
	}
	if cmp_xl < 0 {
		return retain(lo), .Ok
	}
	cmp_xh := compare_numbers(h, x, hi)
	if h.err.kind != .None {
		return NULL, .Error
	}
	if cmp_xh > 0 {
		return retain(hi), .Ok
	}
	return retain(x), .Ok
}

// Exact magnitude of numeric value `x` (keeps exact `i64`/`Big` and converts `-0.0` to `+0.0`).
@(require_results)
num_abs :: proc(h: ^Heap, x: Value) -> (res: Value, status: Status) {
	if x.kind == .Int {
		if x.i >= 0 {
			return x, .Ok
		}
		return num_neg(h, x)
	}
	if x.kind == .Double {
		return double_value(abs(x.f)), .Ok
	}
	if is_nan_value(x) {
		return double_value(math.nan_f64()), .Ok
	}
	negative := compare_numbers(h, x, int_value(0)) < 0
	if h.err.kind != .None {
		return NULL, .Error
	}
	if negative {
		return num_neg(h, x)
	}
	if x.kind != .Big {
		f := as_f64(x)
		if f == 0 && math.sign_bit(f) {
			return double_value(0.0), .Ok
		}
	}
	return retain(x), .Ok
}

// Exact `i128` fast-path + Neumaier compensated `f64` numeric accumulator for `sum` / `avg`.
Num_Accum :: struct {
	count:    u64,
	is_float: bool,
	sum_i:    i128,
	sum_f:    f64,
	comp_f:   f64,
}

@(private = "file")
num_accum_neumaier :: #force_inline proc "contextless" (a: ^Num_Accum, x: f64) {
	t := a.sum_f + x
	if math.is_nan(t) || math.is_inf(t) {
		a.sum_f, a.comp_f = t, 0
		return
	}
	if abs(a.sum_f) >= abs(x) {
		a.comp_f += (a.sum_f - t) + x
	} else {
		a.comp_f += (x - t) + a.sum_f
	}
	a.sum_f = t
}

num_accum_add_i128 :: proc "contextless" (a: ^Num_Accum, v: i128) {
	if a.count == 0 {
		a.count, a.is_float, a.sum_i = 1, false, v
		return
	}
	a.count += 1
	if a.is_float {
		num_accum_neumaier(a, f64(v))
		return
	}
	if r, ov := intrinsics.overflow_add(a.sum_i, v); !ov {
		a.sum_i = r
		return
	}
	a.is_float = true
	a.sum_f, a.comp_f = f64(a.sum_i), 0
	num_accum_neumaier(a, f64(v))
}

@(private = "file")
num_accum_add_i64 :: proc "contextless" (a: ^Num_Accum, v: i64) {
	num_accum_add_i128(a, i128(v))
}

@(private = "file")
num_accum_add_f64 :: proc "contextless" (a: ^Num_Accum, x: f64) {
	if a.count == 0 {
		a.count, a.is_float, a.sum_f, a.comp_f = 1, true, x, 0
		return
	}
	a.count += 1
	if !a.is_float {
		a.is_float = true
		a.sum_f, a.comp_f = f64(a.sum_i), 0
	}
	num_accum_neumaier(a, x)
}

num_accum_add_spell :: proc "contextless" (a: ^Num_Accum, num: spell.Number) -> bool {
	switch num.kind {
	case .Int:
		num_accum_add_i128(a, i128(i64(num.bits)))
	case .Uint:
		num_accum_add_i128(a, i128(num.bits))
	case .Float:
		num_accum_add_f64(a, transmute(f64)num.bits)
	case .Wide:
		return false
	}
	return true
}

num_accum_add_value :: proc(a: ^Num_Accum, v: Value) {
	if iv, exact := as_exact_i64(v); exact {
		num_accum_add_i64(a, iv)
	} else {
		num_accum_add_f64(a, as_f64(v))
	}
}

i128_to_value :: proc(h: ^Heap, v: i128) -> (Value, Status) {
	if v >= i128(min(i64)) && v <= i128(max(i64)) {
		return int_value(i64(v)), .Ok
	}
	buf: [64]u8 = ---
	s: string
	if v < 0 {
		buf[0] = '-'
		mag := u128(-(v + 1)) + 1
		rest := strconv.write_u128(buf[1:], mag, 10)
		s = string(buf[:1 + len(rest)])
	} else {
		s = strconv.write_u128(buf[:], u128(v), 10)
	}
	out, ok, st := parse_number(h, s)
	if st != .Ok {
		return ABSENT, st
	}
	if !ok {
		return double_value(f64(v)), .Ok
	}
	return out, .Ok
}

num_accum_sum :: proc "contextless" (a: ^Num_Accum) -> Value {
	if a.count == 0 {
		return NULL
	}
	if !a.is_float {
		if a.sum_i >= i128(min(i64)) && a.sum_i <= i128(max(i64)) {
			return int_value(i64(a.sum_i))
		}
		return double_value(f64(a.sum_i))
	}
	return double_value(a.sum_f + a.comp_f)
}

num_accum_sum_exact :: proc(h: ^Heap, a: ^Num_Accum) -> (Value, Status) {
	if a.count == 0 {
		return NULL, .Ok
	}
	if !a.is_float {
		return i128_to_value(h, a.sum_i)
	}
	return double_value(a.sum_f + a.comp_f), .Ok
}

num_accum_avg :: proc "contextless" (a: ^Num_Accum) -> Value {
	if a.count == 0 {
		return NULL
	}
	if !a.is_float {
		den := i128(a.count)
		if a.sum_i % den == 0 {
			q := a.sum_i / den
			if q >= i128(min(i64)) && q <= i128(max(i64)) {
				return int_value(i64(q))
			}
		}
		return double_value(f64(a.sum_i) / f64(a.count))
	}
	return double_value((a.sum_f + a.comp_f) / f64(a.count))
}

num_accum_avg_exact :: proc(h: ^Heap, a: ^Num_Accum) -> (Value, Status) {
	if a.count == 0 {
		return NULL, .Ok
	}
	if !a.is_float {
		den := i128(a.count)
		if a.sum_i % den == 0 {
			return i128_to_value(h, a.sum_i / den)
		}
		return double_value(f64(a.sum_i) / f64(a.count)), .Ok
	}
	return double_value((a.sum_f + a.comp_f) / f64(a.count)), .Ok
}

@(private = "file")
uint_against_double :: #force_inline proc "contextless" (u: u64, f: f64) -> int {
	if f != f || f < 0 {
		return 1
	}
	TWO_64 :: f64(18446744073709551616.0)
	if f >= TWO_64 {
		return -1
	}
	tr := math.trunc(f)
	if tr == f {
		tu := u64(tr)
		return int(u > tu) - int(u < tu)
	}
	fl := u64(tr)
	return -1 if u <= fl else 1
}

// Deterministic total order over non-wide `spell.Number` values (`NaN` orders below every number and equal to itself).
compare_spell_numbers :: proc "contextless" (a, b: spell.Number) -> int {
	switch a.kind {
	case .Int:
		ai := i64(a.bits)
		#partial switch b.kind {
		case .Int:   bi := i64(b.bits); return int(ai > bi) - int(ai < bi)
		case .Uint:  return -1 if ai < 0 else (int(u64(ai) > b.bits) - int(u64(ai) < b.bits))
		case .Float: return -int_against_double(transmute(f64)b.bits, ai)
		}
	case .Uint:
		#partial switch b.kind {
		case .Int:   bi := i64(b.bits); return 1 if bi < 0 else (int(a.bits > u64(bi)) - int(a.bits < u64(bi)))
		case .Uint:  return int(a.bits > b.bits) - int(a.bits < b.bits)
		case .Float: return uint_against_double(a.bits, transmute(f64)b.bits)
		}
	case .Float:
		af := transmute(f64)a.bits
		#partial switch b.kind {
		case .Int:   return int_against_double(af, i64(b.bits))
		case .Uint:  return -uint_against_double(b.bits, af)
		case .Float:
			return compare_f64(af, transmute(f64)b.bits)
		}
	case .Wide:
	}
	return 0
}
