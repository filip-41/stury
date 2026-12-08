package rules

import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"

Decimal :: spell.Decimal
valid_decimal_text :: spell.valid_decimal_text
normalize_decimal_text :: spell.normalize_decimal_text
decimal_of :: spell.decimal_parse
decimal_compare :: spell.decimal_compare
decimal_i64 :: spell.decimal_i64
decimal_u64 :: spell.decimal_u64
integral :: spell.decimal_integral
decimal_multiple_of :: spell.decimal_multiple_of

@(private = "file") PLAIN_ZEROS :: 20

write_decimal :: proc(b: ^strings.Builder, d: Decimal) {
	if d.head == "" { strings.write_byte(b, '0'); return }
	if d.neg { strings.write_byte(b, '-') }
	n := i128(len(d.head) + len(d.tail))
	if d.wide == "" && -PLAIN_ZEROS <= d.point && d.point <= n + PLAIN_ZEROS {
		switch {
		case d.point <= 0:
			strings.write_string(b, "0.")
			for _ in 0 ..< int(-d.point) { strings.write_byte(b, '0') }
			strings.write_string(b, d.head); strings.write_string(b, d.tail)
		case d.point >= n:
			strings.write_string(b, d.head); strings.write_string(b, d.tail)
			for _ in 0 ..< int(d.point - n) { strings.write_byte(b, '0') }
		case:
			p := int(d.point)
			if p <= len(d.head) {
				strings.write_string(b, d.head[:p]); strings.write_byte(b, '.')
				strings.write_string(b, d.head[p:]); strings.write_string(b, d.tail)
			} else {
				split := p - len(d.head)
				strings.write_string(b, d.head); strings.write_string(b, d.tail[:split])
				strings.write_byte(b, '.'); strings.write_string(b, d.tail[split:])
			}
		}
		return
	}
	strings.write_byte(b, d.head[0])
	if n > 1 { strings.write_byte(b, '.'); strings.write_string(b, d.head[1:]); strings.write_string(b, d.tail) }
	strings.write_byte(b, 'e')
	write_point(b, d, -1)
}

@(private)
write_point :: proc(b: ^strings.Builder, d: Decimal, offset: i128 = 0) {
	if d.wide == "" {
		buf: [41]u8 = ---
		strings.write_string(b, strconv.write_bits_128(buf[:], u128(d.point + offset), 10, true, 128, strconv.digits, {}))
		return
	}
	if d.wide_neg { strings.write_byte(b, '-') }
	start := len(b.buf)
	strings.write_string(b, d.wide)
	delta := -(d.point + offset) if d.wide_neg else d.point + offset
	digits := b.buf[start:]
	left, add, carry := u128(abs(delta)), delta >= 0, 0
	for i := len(digits) - 1; i >= 0 && (left > 0 || carry != 0); i -= 1 {
		digit, step := int(digits[i] - '0'), int(left % 10)
		left /= 10
		if add {
			digit += step + carry
			carry, digit = digit / 10, digit % 10
		} else {
			digit -= step + carry
			carry = 0
			if digit < 0 { digit, carry = digit + 10, 1 }
		}
		digits[i] = u8('0' + digit)
	}
	if add && carry != 0 { inject_at(&b.buf, start, u8('1')) }
	for start + 1 < len(b.buf) && b.buf[start] == '0' { ordered_remove(&b.buf, start) }
}
