package query

import "base:runtime"
import "core:encoding/base32"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Byte encodings of texts: base64 (standard and URL alphabets), base32, base58, hex and percent encoding, each way.

Base :: enum u8 {
	Base64,
	Base64_Url,
	Base32,
	Base58,
}

// `s` in `base`, `pad` filling the last group with `=` (ignored for `.Base58`).
@(require_results)
encode_base :: proc(h: ^Heap, s: string, base: Base, pad: bool) -> (res: Value, status: Status) {
	data := transmute([]u8)s
	if base == .Base58 {
		return encode_base58(h, data)
	}
	if base == .Base64 && pad {
		n, ok := spell.base64_room(len(data))
		if !ok {
			return NULL, fail_memory(h)
		}
		v, bytes := make_text(h, n) or_return
		_ = spell.base64_encode(bytes[:n], data)
		return v, .Ok
	}
	options64 := base64.Encode_Options{} if pad else {.No_Padding}
	options32 := base32.Encode_Options{} if pad else {.No_Padding}
	if base == .Base32 {
		if len(data) > (max(int) - 7) / 8 * 5 {
			return NULL, fail_memory(h)
		}
	} else if _, ok := spell.base64_room(len(data)); !ok {
		return NULL, fail_memory(h)
	}
	n := base32.encoded_len(data, options32) if base == .Base32 else base64.encoded_len(data, options64)
	v, bytes := make_text(h, n) or_return
	out := bytes[:n]
	switch base {
	case .Base64:
		_, err := base64.encode_into_buf(out, data, options = options64)
		ensure(err == nil, "the text holds the length the encoder gave")
	case .Base64_Url:
		_, err := base64.encode_into_buf(out, data, base64.ENC_URL_TABLE, options64)
		ensure(err == nil, "the text holds the length the encoder gave")
	case .Base32:
		_, err := base32.encode_into_buf(out, data, options = options32)
		ensure(err == nil, "the text holds the length the encoder gave")
	case .Base58:
		unreachable()
	}
	return v, .Ok
}

Decode_Fault :: enum u8 {
	None,
	Bad_Digit,  // a byte outside the alphabet
	Lone_Digit, // a last digit that holds no whole byte
}

// The text of the bytes base 64, 32, or 58 text `s` in `base` holds, padding optional, each ill-formed UTF-8
// sequence one U+FFFD, or the fault that is in `s`.
@(require_results)
decode_base :: proc(h: ^Heap, s: string, base: Base) -> (res: Value, fault: Decode_Fault, status: Status) {
	if base == .Base58 {
		return decode_base58(h, s)
	}
	alloc := heap_allocator(h)
	room := len(s) / 8 * 5 + 4 if base == .Base32 else len(s) / 4 * 3 + 2
	out := make([]u8, room, alloc)
	if out == nil {
		return NULL, .None, fail_memory(h)
	}
	defer delete(out, alloc)
	decoded: []u8
	malformed, failed: bool
	switch base {
	case .Base64, .Base64_Url:
		tbl := base64.DEC_TABLE if base == .Base64 else base64.DEC_URL_TABLE
		err: base64.Error
		decoded, err = base64.decode_into_buf(out, s, tbl)
		malformed, failed = err == base64.Decode_Error.Malformed_Quantum, err != nil
	case .Base32:
		err: base32.Error
		decoded, err = base32.decode_into_buf(out, s)
		malformed, failed = err == base32.Decode_Error.Malformed_Quantum, err != nil
	case .Base58:
		unreachable()
	}
	if failed {
		if malformed && !has_bad_digit(s, base) {
			return NULL, .Lone_Digit, .Ok
		}
		return NULL, .Bad_Digit, .Ok
	}
	v, st := text_lossy(h, decoded)
	return v, .None, st
}

@(private = "file")
has_bad_digit :: proc(s: string, base: Base) -> bool {
	end := len(s)
	for end > 0 && s[end - 1] == '=' {
		end -= 1
	}
	for c in transmute([]u8)s[:end] {
		d: i8
		switch base {
		case .Base64:
			d = base64.DEC_TABLE[c]
		case .Base64_Url:
			d = base64.DEC_URL_TABLE[c]
		case .Base32:
			d = base32.DEC_TABLE[c]
		case .Base58:
			d = BASE58_DEC_TABLE[c] - 1
		}
		if d < 0 {
			return true
		}
	}
	return false
}

@(private = "file")
BASE58_ALPHABET :: "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

// Value is `digit + 1` (1..58); 0 marks bytes outside the Base58 alphabet.
@(private = "file", rodata)
BASE58_DEC_TABLE := [256]i8 {
	'1' = 1,  '2' = 2,  '3' = 3,  '4' = 4,  '5' = 5,  '6' = 6,  '7' = 7,  '8' = 8,  '9' = 9,
	'A' = 10, 'B' = 11, 'C' = 12, 'D' = 13, 'E' = 14, 'F' = 15, 'G' = 16, 'H' = 17,
	'J' = 18, 'K' = 19, 'L' = 20, 'M' = 21, 'N' = 22, 'P' = 23, 'Q' = 24, 'R' = 25,
	'S' = 26, 'T' = 27, 'U' = 28, 'V' = 29, 'W' = 30, 'X' = 31, 'Y' = 32, 'Z' = 33,
	'a' = 34, 'b' = 35, 'c' = 36, 'd' = 37, 'e' = 38, 'f' = 39, 'g' = 40, 'h' = 41,
	'i' = 42, 'j' = 43, 'k' = 44, 'm' = 45, 'n' = 46, 'o' = 47, 'p' = 48, 'q' = 49,
	'r' = 50, 's' = 51, 't' = 52, 'u' = 53, 'v' = 54, 'w' = 55, 'x' = 56, 'y' = 57, 'z' = 58,
}

@(private = "file", require_results)
encode_base58 :: proc(h: ^Heap, data: []u8) -> (res: Value, status: Status) {
	if len(data) == 0 {
		return text_value(h, "")
	}
	zeros := 0
	for zeros < len(data) && data[zeros] == 0 {
		zeros += 1
	}
	rem := data[zeros:]
	if len(rem) == 0 {
		v, out := make_text(h, zeros) or_return
		for i in 0 ..< zeros {
			out[i] = '1'
		}
		return v, .Ok
	}
	if len(rem) > (max(int) - 100) / 138 {
		return NULL, fail_memory(h)
	}
	size := len(rem) * 138 / 100 + 1
	alloc := heap_allocator(h)
	buf, berr := make([]u8, size, alloc)
	if berr != nil {
		return NULL, fail_memory(h)
	}
	defer delete(buf, alloc)

	length := 0
	for b in rem {
		carry := int(b)
		i := 0
		for j := size - 1; (carry != 0 || i < length) && j >= 0; j -= 1 {
			carry += 256 * int(buf[j])
			buf[j] = u8(carry % 58)
			carry /= 58
			i += 1
		}
		length = i
	}
	start := size - length
	for start < size && buf[start] == 0 {
		start += 1
	}
	n := zeros + (size - start)
	v, out := make_text(h, n) or_return
	for i in 0 ..< zeros {
		out[i] = '1'
	}
	alpha := BASE58_ALPHABET
	for i := start; i < size; i += 1 {
		out[zeros + (i - start)] = alpha[buf[i]]
	}
	return v, .Ok
}

@(private = "file", require_results)
decode_base58 :: proc(h: ^Heap, s: string) -> (res: Value, fault: Decode_Fault, status: Status) {
	if len(s) == 0 {
		v := text_value(h, "") or_return
		return v, .None, .Ok
	}
	raw := transmute([]u8)s
	zeros := 0
	for zeros < len(raw) && raw[zeros] == '1' {
		zeros += 1
	}
	rem := raw[zeros:]
	for c in rem {
		if BASE58_DEC_TABLE[c] == 0 {
			return NULL, .Bad_Digit, .Ok
		}
	}
	alloc := heap_allocator(h)
	if len(rem) == 0 {
		out, oerr := make([]u8, zeros, alloc)
		if oerr != nil {
			return NULL, .None, fail_memory(h)
		}
		defer delete(out, alloc)
		v := text_lossy(h, out) or_return
		return v, .None, .Ok
	}
	if len(rem) > (max(int) - 1000) / 733 {
		return NULL, .None, fail_memory(h)
	}
	size := len(rem) * 733 / 1000 + 1
	buf, berr := make([]u8, size, alloc)
	if berr != nil {
		return NULL, .None, fail_memory(h)
	}
	defer delete(buf, alloc)

	length := 0
	for c in rem {
		carry := int(BASE58_DEC_TABLE[c] - 1)
		i := 0
		for j := size - 1; (carry != 0 || i < length) && j >= 0; j -= 1 {
			carry += 58 * int(buf[j])
			buf[j] = u8(carry & 0xFF)
			carry >>= 8
			i += 1
		}
		length = i
	}
	start := size - length
	for start < size && buf[start] == 0 {
		start += 1
	}
	if zeros <= start {
		for i in start - zeros ..< start {
			buf[i] = 0
		}
		v := text_lossy(h, buf[start - zeros:size]) or_return
		return v, .None, .Ok
	}
	total := zeros + (size - start)
	out, oerr := make([]u8, total, alloc)
	if oerr != nil {
		return NULL, .None, fail_memory(h)
	}
	defer delete(out, alloc)
	copy(out[zeros:], buf[start:size])
	v := text_lossy(h, out) or_return
	return v, .None, .Ok
}

// A string of `bytes`, each ill-formed UTF-8 sequence one U+FFFD, as `utf8_sequence` reads them.
@(require_results)
text_lossy :: proc(h: ^Heap, bytes: []u8) -> (res: Value, status: Status) {
	if kernel.utf8_valid(bytes) {
		return text_value(h, string(bytes))
	}
	// Each byte becomes at most one three-byte U+FFFD, so the appends below never grow the array.
	if len(bytes) > max(int) / 3 {
		return NULL, fail_memory(h)
	}
	fixed, err := make([dynamic]u8, 0, 3 * len(bytes), heap_allocator(h))
	if err != nil {
		return NULL, fail_memory(h)
	}
	defer delete(fixed)
	s := string(bytes)
	replacement := spell.REPLACEMENT
	for i := 0; i < len(s); {
		_, w, ok := utf8_sequence(s, i)
		if ok {
			append(&fixed, ..bytes[i:i + w])
		} else {
			append(&fixed, ..replacement[:])
		}
		i += w
	}
	return text_value(h, string(fixed[:]))
}

@(private)
HEX_DIGITS :: "0123456789abcdef"
@(private = "file")
HEX_DIGITS_UPPER :: "0123456789ABCDEF"

// `s` as lowercase hex.
@(require_results)
encode_hex :: proc(h: ^Heap, s: string) -> (res: Value, status: Status) {
	v, out := make_text(h, 2 * len(s)) or_return
	digits := HEX_DIGITS
	for c, i in transmute([]u8)s {
		out[2 * i], out[2 * i + 1] = digits[c >> 4], digits[c & 15]
	}
	return v, .Ok
}

// The text of the bytes hex text `s` holds, each ill-formed UTF-8 sequence one U+FFFD.
@(require_results)
decode_hex :: proc(h: ^Heap, s: string) -> (res: Value, ok: bool, status: Status) {
	alloc := heap_allocator(h)
	out := make([]u8, len(s) / 2, alloc)
	if out == nil && len(s) >= 2 {
		return NULL, false, fail_memory(h)
	}
	defer delete(out, alloc)
	decoded, valid := hex.decode_into_buffer(transmute([]u8)s, out)
	if !valid {
		return NULL, false, .Ok
	}
	v, st := text_lossy(h, decoded)
	return v, true, st
}

// `s` with every byte but ASCII letters, digits and those of `keep` as `%XX`.
@(require_results)
percent_encode :: proc(h: ^Heap, s: string, keep: string) -> (res: Value, status: Status) {
	kept :: proc(c: u8, keep: string) -> bool {
		if c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' {
			return true
		}
		for k in transmute([]u8)keep {
			if k == c {
				return true
			}
		}
		return false
	}
	n := 0
	for c in transmute([]u8)s {
		n += 1 if kept(c, keep) else 3
	}
	v, out := make_text(h, n) or_return
	upper := HEX_DIGITS_UPPER
	k := 0
	for c in transmute([]u8)s {
		if kept(c, keep) {
			out[k] = c
			k += 1
		} else {
			out[k], out[k + 1], out[k + 2] = '%', upper[c >> 4], upper[c & 15]
			k += 3
		}
	}
	return v, .Ok
}

// RFC 3986 percent-encoding of `s`: ASCII letters, digits and `-_.~` stay as they are.
@(require_results)
uri_encode :: proc(h: ^Heap, s: string) -> (res: Value, status: Status) {
	return percent_encode(h, s, "-_.~")
}

// Percent-decodes `s` and rejects invalid UTF-8 byte sequences.
@(require_results)
uri_decode :: proc(h: ^Heap, s: string) -> (res: Value, ok: bool, status: Status) {
	out, aerr := make([dynamic]u8, 0, len(s), heap_allocator(h))
	if aerr != nil {
		return NULL, false, fail(h, .Memory, .None)
	}
	defer delete(out)
	raw := transmute([]u8)s
	for i := 0; i < len(raw); {
		b := raw[i]
		if b == '%' {
			if i + 2 >= len(raw) {
				return NULL, false, .Ok
			}
			hi := spell.HEX_NIBBLE[raw[i + 1]]
			lo := spell.HEX_NIBBLE[raw[i + 2]]
			if (hi | lo) & 0xF0 != 0 {
				return NULL, false, .Ok
			}
			b = (hi << 4) | lo
			i += 3
		} else {
			i += 1
		}
		if _, err := append(&out, b); err != nil {
			return NULL, false, fail(h, .Memory, .None)
		}
	}
	decoded := string(out[:])
	if !utf8.valid_string(decoded) {
		return NULL, false, .Ok
	}
	v := text_value(h, decoded) or_return
	return v, true, .Ok
}

// Escapes `&<>'"` and NUL as jq's `@html` does.
@(require_results)
html_escape :: proc(h: ^Heap, s: string) -> (res: Value, status: Status) {
	out, aerr := make([dynamic]u8, 0, len(s), heap_allocator(h))
	if aerr != nil {
		return NULL, fail(h, .Memory, .None)
	}
	defer delete(out)
	for c in transmute([]u8)s {
		err: runtime.Allocator_Error
		switch c {
		case '<':  _, err = append(&out, "&lt;")
		case '>':  _, err = append(&out, "&gt;")
		case '&':  _, err = append(&out, "&amp;")
		case '\'': _, err = append(&out, "&apos;")
		case '"':  _, err = append(&out, "&quot;")
		case 0:    _, err = append(&out, `\0`)
		case:      _, err = append(&out, c)
		}
		if err != nil {
			return NULL, fail(h, .Memory, .None)
		}
	}
	return text_value(h, string(out[:]))
}
