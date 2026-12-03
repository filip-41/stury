package jq

import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/query"

// A number written by a printf-like format text.

@(private = "file")
MOST_WIDTH :: 1000
@(private = "file")
MOST_PRECISION :: 100
// The largest double has 309 digits, and a sign and a point come with the precision digits.
#assert(1 + 309 + 1 + MOST_PRECISION <= 512)

// Number `x` as text by the format text `spec`, `%[flags][width][.precision]conversion` between literal text (`%%` is a
// percent sign). The conversions are `d` (the number cut toward zero, exact for integers of any size), `f` and `e`, the
// flags `,` (thousands separators), `0` (pad with zeros) and `-` (pad on the right). One conversion is in `spec`.
// `.Types` for a `spec` that is no string, `.Types` for an `x` that is no number, `.Range` for a number that cannot be
// written as finite for the conversion, and `.Parse` for a `spec` that does not read as above.
@(require_results)
number_format :: proc(h: ^query.Heap, x, spec: query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_text(spec) {
		return query.NULL, query.fail(h, .Types, .Number_Format, spec)
	}
	if !query.is_number(x) {
		return query.NULL, query.fail(h, .Types, .Number_Format, x)
	}
	if x.kind == .Double && (math.is_nan(x.f) || math.is_inf(x.f)) {
		return query.NULL, query.fail(h, .Range, .Number_Format, x)
	}
	text := query.text_of(spec)
	out, made := make([dynamic]u8, 0, len(text) + 16, query.heap_allocator(h))
	if made != nil {
		return query.NULL, query.fail_memory(h)
	}
	defer delete(out)
	converted := false
	for i := 0; i < len(text); i += 1 {
		if text[i] != '%' || (i + 1 < len(text) && text[i + 1] == '%') {
			if !put(&out, text[i:i + 1]) {
				return query.NULL, query.fail_memory(h)
			}
			if text[i] == '%' {
				i += 1
			}
			continue
		}
		if converted {
			return query.NULL, query.fail(h, .Parse, .Number_Format, spec)
		}
		used, conv_status := write_conversion(h, &out, text[i + 1:], x, spec)
		if conv_status != .Ok {
			return query.NULL, conv_status
		}
		converted = true
		i += used
	}
	if !converted {
		return query.NULL, query.fail(h, .Parse, .Number_Format, spec)
	}
	return query.text_value(h, string(out[:]))
}

@(private = "file")
put :: proc(out: ^[dynamic]u8, text: string) -> bool {
	_, err := append(out, text)
	return err == nil
}

@(private = "file")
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

// The conversion `spec` starts with, after its `%`, written for `x` onto `out`, and the bytes it took.
@(private = "file")
write_conversion :: proc(h: ^query.Heap, out: ^[dynamic]u8, spec: string, x, whole_spec: query.Value) -> (used: int, status: query.Status) {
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
			return 0, query.fail(h, .Parse, .Number_Format, whole_spec)
		}
	}
	if used < len(spec) && spec[used] == '.' {
		used += 1
		precision = 0
		for ; used < len(spec) && spec[used] >= '0' && spec[used] <= '9'; used += 1 {
			precision = precision * 10 + int(spec[used] - '0')
			if precision > MOST_PRECISION {
				return 0, query.fail(h, .Parse, .Number_Format, whole_spec)
			}
		}
	}
	if used >= len(spec) {
		return 0, query.fail(h, .Parse, .Number_Format, whole_spec)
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
		negative, text, owned_text, status = query.format_decimal_int(h, x, spelled[:], out.allocator)
		if status != .Ok {
			return 0, status
		}
	case 'f', 'e':
		f := query.as_f64(x)
		if math.is_nan(f) || math.is_inf(f) {
			return 0, query.fail(h, .Range, .Number_Format, x)
		}
		// `write_float` leads with the sign.
		raw := strconv.write_float(spelled[:], f, conversion, precision, 64)
		negative = raw[0] == '-'
		text = raw[1:]
	case:
		return 0, query.fail(h, .Parse, .Number_Format, whole_spec)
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
					return 0, query.fail_memory(h)
				}
			}
			if _, err := append(&grouped, c); err != nil {
				return 0, query.fail_memory(h)
			}
		}
		if !put(&grouped, text[len(whole):]) {
			return 0, query.fail_memory(h)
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
		return 0, query.fail_memory(h)
	}
	return used, .Ok
}
