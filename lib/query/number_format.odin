package query

import "core:math"
import "core:strconv"
import "core:strings"

// A number written by a printf-like format text.

@(private)
MOST_WIDTH :: 1000
@(private)
MOST_PRECISION :: 100
// The largest double has 309 digits, and a sign and a point come with the precision digits.
#assert(1 + 309 + 1 + MOST_PRECISION <= 512)

// Number `x` as text by the format text `spec`, `%[flags][width][.precision]conversion` between literal text (`%%` is a
// percent sign). The conversions are `d` (the number cut toward zero), `f` and `e`, the flags `,` (thousands
// separators), `0` (pad with zeros) and `-` (pad on the right). One conversion is in `spec`. `.Types` for a `spec` that
// is no string, `.Types` for an `x` that is no number, `.Range` for a number that is not finite, and `.Parse` for a
// `spec` that does not read as above. The number goes through a double, so `d` of an integer past 2^53 loses digits.
@(require_results)
number_format :: proc(h: ^Heap, x, spec: Value) -> (res: Value, status: Status) {
	if !is_text(spec) {
		return NULL, fail(h, .Types, .Number_Format, spec)
	}
	if !is_number(x) {
		return NULL, fail(h, .Types, .Number_Format, x)
	}
	n := as_f64(x)
	if math.is_nan(n) || math.is_inf(n) {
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
		used, valid, room := write_conversion(&out, text[i + 1:], n)
		if !room {
			return NULL, fail_memory(h)
		}
		if !valid || converted {
			return NULL, fail(h, .Parse, .Number_Format, spec)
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

// The conversion `spec` starts with, after its `%`, written for `x` onto `out`, and the bytes it took. `room` is false
// when `out` could not grow.
@(private)
write_conversion :: proc(out: ^[dynamic]u8, spec: string, x: f64) -> (used: int, ok, room: bool) {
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
			return 0, false, true
		}
	}
	if used < len(spec) && spec[used] == '.' {
		used += 1
		precision = 0
		for ; used < len(spec) && spec[used] >= '0' && spec[used] <= '9'; used += 1 {
			precision = precision * 10 + int(spec[used] - '0')
			if precision > MOST_PRECISION {
				return 0, false, true
			}
		}
	}
	if used >= len(spec) {
		return 0, false, true
	}
	conversion := spec[used]
	used += 1
	spelled: [512]u8
	text: string
	switch conversion {
	case 'd':
		text = strconv.write_float(spelled[:], math.trunc(x), 'f', 0, 64)
	case 'f':
		text = strconv.write_float(spelled[:], x, 'f', precision, 64)
	case 'e':
		text = strconv.write_float(spelled[:], x, 'e', precision, 64)
	case:
		return 0, false, true
	}
	// `write_float` leads with the sign.
	negative := text[0] == '-'
	text = text[1:]
	if conversion == 'd' && text == "0" {
		negative = false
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
					return used, true, false
				}
			}
			if _, err := append(&grouped, c); err != nil {
				return used, true, false
			}
		}
		if !put(&grouped, text[len(whole):]) {
			return used, true, false
		}
		text = string(grouped[:])
	}
	pad := max(0, width - len(sign) - len(text))
	switch {
	case left:
		room = put(out, sign) && put(out, text) && put_fill(out, ' ', pad)
	case zero_pad:
		room = put(out, sign) && put_fill(out, '0', pad) && put(out, text)
	case:
		room = put_fill(out, ' ', pad) && put(out, sign) && put(out, text)
	}
	return used, true, room
}
