package query

import "base:runtime"
import "core:math"
import "core:math/big"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// A number written by a printf-like format text.

@(private)
MOST_WIDTH :: 1000
@(private)
MOST_PRECISION :: 100
// The largest double has 309 digits, and a sign and a point come with the precision digits.
#assert(1 + 309 + 1 + MOST_PRECISION <= 512)

// Number `x` as text by the format text `spec`, `%[flags][width][.precision]conversion` between literal text (`%%` is a
// percent sign). The conversions are `d` (the number cut toward zero, exact for integers of any size), `f` and `e`, the
// flags `,` (thousands separators), `0` (pad with zeros) and `-` (pad on the right). One conversion is in `spec`.
// `.Types` for a `spec` that is no string, `.Types` for an `x` that is no number, `.Range` for a number that cannot be
// written as finite for the conversion, and `.Parse` for a `spec` that does not read as above.
@(require_results)
number_format :: proc(h: ^Heap, x, spec: Value) -> (res: Value, status: Status) {
	if !is_text(spec) {
		return NULL, fail(h, .Types, .Number_Format, spec)
	}
	if !is_number(x) {
		return NULL, fail(h, .Types, .Number_Format, x)
	}
	if x.kind == .Double && (math.is_nan(x.f) || math.is_inf(x.f)) {
		return NULL, fail(h, .Range, .Number_Format, x)
	}
	text := text_of(spec)
	out, made := make([dynamic]u8, 0, len(text) + 16, heap_allocator(h))
	if made != nil {
		return NULL, fail_memory(h)
	}
	defer delete(out)
	converted := false
	for i := 0; i < len(text); i += 1 {
		if text[i] != '%' || (i + 1 < len(text) && text[i + 1] == '%') {
			if !put(&out, text[i:i + 1]) {
				return NULL, fail_memory(h)
			}
			if text[i] == '%' {
				i += 1
			}
			continue
		}
		if converted {
			return NULL, fail(h, .Parse, .Number_Format, spec)
		}
		used, conv_status := write_conversion(h, &out, text[i + 1:], x, spec)
		if conv_status != .Ok {
			return NULL, conv_status
		}
		converted = true
		i += used
	}
	if !converted {
		return NULL, fail(h, .Parse, .Number_Format, spec)
	}
	return text_value(h, string(out[:]))
}

@(private)
put :: proc(out: ^[dynamic]u8, text: string) -> bool {
	_, err := append(out, text)
	return err == nil
}

@(private)
put_fill :: proc(out: ^[dynamic]u8, c: u8, count: int) -> bool {
	at := len(out)
	if resize(out, at + count) != nil {
		return false
	}
	for k in at ..< len(out) {
		out[k] = c
	}
	return true
}

// Exact decimal integer digits of `x` (truncating toward zero for doubles), with `owned` non-empty when heap-allocated.
@(private)
format_decimal_int :: proc(h: ^Heap, x: Value, buf: []u8, alloc: runtime.Allocator) -> (neg: bool, digits: string, owned: string, status: Status) {
	#partial switch x.kind {
	case .Int:
		raw := strconv.write_int(buf, x.i, 10)
		if raw[0] == '-' {
			return true, raw[1:], "", .Ok
		}
		return false, raw, "", .Ok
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
					raw := strconv.write_int(buf, i64(n.bits), 10)
					if raw[0] == '-' {
						return true, raw[1:], "", .Ok
					}
					return false, raw, "", .Ok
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

// The conversion `spec` starts with, after its `%`, written for `x` onto `out`, and the bytes it took.
@(private)
write_conversion :: proc(h: ^Heap, out: ^[dynamic]u8, spec: string, x, whole_spec: Value) -> (used: int, status: Status) {
	thousands, zero_pad, left := false, false, false
	flags: for ; used < len(spec); used += 1 {
		switch spec[used] {
		case ',':
			thousands = true
		case '0':
			zero_pad = true
		case '-':
			left = true
		case:
			break flags
		}
	}
	width, precision := 0, 6
	for ; used < len(spec) && spec[used] >= '0' && spec[used] <= '9'; used += 1 {
		width = width * 10 + int(spec[used] - '0')
		if width > MOST_WIDTH {
			return 0, fail(h, .Parse, .Number_Format, whole_spec)
		}
	}
	if used < len(spec) && spec[used] == '.' {
		used += 1
		precision = 0
		for ; used < len(spec) && spec[used] >= '0' && spec[used] <= '9'; used += 1 {
			precision = precision * 10 + int(spec[used] - '0')
			if precision > MOST_PRECISION {
				return 0, fail(h, .Parse, .Number_Format, whole_spec)
			}
		}
	}
	if used >= len(spec) {
		return 0, fail(h, .Parse, .Number_Format, whole_spec)
	}
	conversion := spec[used]
	used += 1
	spelled: [512]u8
	owned_text: string
	defer if owned_text != "" {
		delete(owned_text, out.allocator)
	}
	negative: bool
	text: string
	switch conversion {
	case 'd':
		negative, text, owned_text, status = format_decimal_int(h, x, spelled[:], out.allocator)
		if status != .Ok {
			return 0, status
		}
	case 'f', 'e':
		f := as_f64(x)
		if math.is_nan(f) || math.is_inf(f) {
			return 0, fail(h, .Range, .Number_Format, x)
		}
		// `write_float` leads with the sign.
		raw := strconv.write_float(spelled[:], f, conversion, precision, 64)
		negative = raw[0] == '-'
		text = raw[1:]
	case:
		return 0, fail(h, .Parse, .Number_Format, whole_spec)
	}
	sign := "-" if negative else ""
	grouped := make([dynamic]u8, 0, 0, out.allocator)
	defer delete(grouped)
	if thousands && conversion != 'e' {
		point := strings.index_byte(text, '.')
		whole := text if point < 0 else text[:point]
		for c, k in transmute([]u8)whole {
			if k > 0 && (len(whole) - k) % 3 == 0 {
				if _, err := append(&grouped, ','); err != nil {
					return 0, fail_memory(h)
				}
			}
			if _, err := append(&grouped, c); err != nil {
				return 0, fail_memory(h)
			}
		}
		if !put(&grouped, text[len(whole):]) {
			return 0, fail_memory(h)
		}
		text = string(grouped[:])
	}
	pad := max(0, width - len(sign) - len(text))
	room: bool
	switch {
	case left:
		room = put(out, sign) && put(out, text) && put_fill(out, ' ', pad)
	case zero_pad:
		room = put(out, sign) && put_fill(out, '0', pad) && put(out, text)
	case:
		room = put_fill(out, ' ', pad) && put(out, sign) && put(out, text)
	}
	if !room {
		return 0, fail_memory(h)
	}
	return used, .Ok
}
