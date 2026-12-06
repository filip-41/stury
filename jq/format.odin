package jq

import "base:runtime"
import "core:math"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/query"

// jq's `@name` formats and the texts of values.

@(private = "file")
int_to_text :: proc(h: ^query.Heap, x: i64) -> (query.Value, query.Status) #no_bounds_check {
	buf: [24]u8 = ---
	n := spell.put_i64(&buf[0], x)
	return query.text_value(h, string(buf[:n]))
}

// `v` as JSON text, as jq's `tojson` writes it.
@(private)
to_json :: proc(h: ^query.Heap, v: query.Value) -> (query.Value, query.Status) {
	#partial switch v.kind {
	case .Absent, .Null:
		return query.text_borrowed("null"), .Ok
	case .True:
		return query.text_borrowed("true"), .Ok
	case .False:
		return query.text_borrowed("false"), .Ok
	case .Int:
		return int_to_text(h, v.i)
	}
	return to_json_slow(h, v)
}

@(private = "file")
to_json_slow :: #force_no_inline proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	if v.kind == .Double {
		buf: [40]u8
		return query.text_value(h, jq_double(buf[:], v.f))
	}
	out := make([dynamic]u8, query.heap_allocator(h))
	defer delete(out)
	query.write_json(h, &out, v, {double = jq_double, too_deep = TOO_DEEP}) or_return
	return query.text_value(h, string(out[:]))
}

// `tostring`: a string as it is, anything else as JSON.
@(private)
to_text :: proc(h: ^query.Heap, v: query.Value) -> (query.Value, query.Status) {
	if query.is_text(v) {
		return query.retain(v), .Ok
	}
	return to_json(h, v)
}

// `v` in format `@name`.
@(private)
format_value :: proc(m: ^Machine, name: string, v: query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	switch name {
	case "text":
		return to_text(h, v)
	case "json":
		return to_json(h, v)
	case "csv", "tsv":
		return format_row(m, v, name == "csv")
	case "sh":
		return format_shell(m, v)
	case "base64":
		if query.is_bytes(v) {
			return query.encode_base(h, string(query.bytes_of(v)), .Base64, true)
		}
	case "base32":
		if query.is_bytes(v) {
			return query.encode_base(h, string(query.bytes_of(v)), .Base32, true)
		}
	}
	t := to_text(h, v) or_return
	defer query.release(h, t)
	s := query.text_of(t)
	switch name {
	case "html":
		return escape_html(h, s)
	case "uri":
		return query.percent_encode(h, s, "-_.~")
	case "urid":
		x, ok := decode_uri_utf8(h, s) or_return
		if !ok {
			return query.NULL, raise_typed(m, t, " is not a valid uri encoding")
		}
		return x, .Ok
	case "base64":
		return query.encode_base(h, s, .Base64, true)
	case "base32":
		return query.encode_base(h, s, .Base32, true)
	case "base64d", "base32d":
		is_64 := name == "base64d"
		in_s := s
		if is_64 {
			// Match jq 1.8.2: stop base64 decoding at the first `=` padding byte (so `"=a"` -> `""`).
			if eq := strings.index_byte(in_s, '='); eq >= 0 {
				in_s = in_s[:eq]
			}
		}
		x, fault := query.decode_base(h, in_s, .Base64 if is_64 else .Base32) or_return
		if fault != .None {
			return query.NULL, raise_typed(m, t, base_fault_text(fault, "base64" if is_64 else "base32"))
		}
		return x, .Ok
	}
	return query.NULL, raise_joined(m, name, " is not a valid format")
}

@(private)
base_fault_text :: proc(fault: query.Decode_Fault, base: string) -> string {
	if fault == .Lone_Digit {
		return " trailing base64 byte found"
	}
	return " is not valid base64 data" if base == "base64" else " is not valid base32 data"
}

// Percent-decodes `s` and rejects invalid UTF-8 byte sequences, matching jq 1.8.2's `@urid`.
@(private = "file")
decode_uri_utf8 :: proc(h: ^query.Heap, s: string) -> (res: query.Value, ok: bool, status: query.Status) {
	out, aerr := make([dynamic]u8, 0, len(s), query.heap_allocator(h))
	if aerr != nil {
		return query.NULL, false, query.fail(h, .Memory, .None)
	}
	defer delete(out)
	raw := transmute([]u8)s
	for i := 0; i < len(raw); {
		b := raw[i]
		if b == '%' {
			if i + 2 >= len(raw) {
				return query.NULL, false, .Ok
			}
			hi := spell.HEX_NIBBLE[raw[i + 1]]
			lo := spell.HEX_NIBBLE[raw[i + 2]]
			if (hi | lo) & 0xF0 != 0 {
				return query.NULL, false, .Ok
			}
			b = (hi << 4) | lo
			i += 3
		} else {
			i += 1
		}
		if _, err := append(&out, b); err != nil {
			return query.NULL, false, query.fail(h, .Memory, .None)
		}
	}
	decoded := string(out[:])
	if !utf8.valid_string(decoded) {
		return query.NULL, false, .Ok
	}
	v := query.text_value(h, decoded) or_return
	return v, true, .Ok
}

@(private = "file")
escape_html :: proc(h: ^query.Heap, s: string) -> (query.Value, query.Status) {
	out, aerr := make([dynamic]u8, 0, len(s), query.heap_allocator(h))
	if aerr != nil {
		return query.NULL, query.fail(h, .Memory, .None)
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
			return query.NULL, query.fail(h, .Memory, .None)
		}
	}
	return query.text_value(h, string(out[:]))
}

@(private = "file")
push_byte :: #force_inline proc(h: ^query.Heap, out: ^[dynamic]u8, b: u8) -> query.Status {
	_, err := append(out, b)
	return .Ok if err == nil else query.fail_memory(h)
}

@(private = "file")
push_str :: #force_inline proc(h: ^query.Heap, out: ^[dynamic]u8, s: string) -> query.Status {
	_, err := append(out, s)
	return .Ok if err == nil else query.fail_memory(h)
}

// `@csv` or `@tsv` of an array.
@(private = "file")
format_row :: proc(m: ^Machine, v: query.Value, csv: bool) -> (res: query.Value, status: query.Status) {
	h := m.h
	if query.type_of(v) != .Array {
		return query.NULL, raise_typed(m, v, " cannot be csv-formatted, only an array can be" if csv else " cannot be tsv-formatted, only an array can be")
	}
	a := query.built(h, v) or_return
	defer query.release(h, a)
	out := make([dynamic]u8, query.heap_allocator(h))
	defer delete(out)
	for x, i in query.items_of(a) {
		if i > 0 {
			push_byte(h, &out, ',' if csv else '\t') or_return
		}
		switch query.type_of(x) {
		case .Absent, .Null:
		case .False:
			push_str(h, &out, "false") or_return
		case .True:
			push_str(h, &out, "true") or_return
		case .Number:
			if !math.is_nan(query.as_f64(x)) {
				query.write_json(h, &out, x, {double = jq_double, too_deep = TOO_DEEP}) or_return
			}
		case .String:
			s := query.text_of(x)
			if csv {
				push_byte(h, &out, '"') or_return
				for c in transmute([]u8)s {
					switch c {
					case '"': push_str(h, &out, `""`) or_return
					case 0:   push_str(h, &out, `\0`) or_return
					case:     push_byte(h, &out, c) or_return
					}
				}
				push_byte(h, &out, '"') or_return
			} else {
				for c in transmute([]u8)s {
					switch c {
					case '\\': push_str(h, &out, `\\`) or_return
					case '\t': push_str(h, &out, `\t`) or_return
					case '\n': push_str(h, &out, `\n`) or_return
					case '\r': push_str(h, &out, `\r`) or_return
					case 0:    push_str(h, &out, `\0`) or_return
					case:      push_byte(h, &out, c) or_return
					}
				}
			}
		case .Bytes:
			b64 := query.encode_base(h, string(query.bytes_of(x)), .Base64, true) or_return
			defer query.release(h, b64)
			if csv {
				push_byte(h, &out, '"') or_return
				push_str(h, &out, query.text_of(b64)) or_return
				push_byte(h, &out, '"') or_return
			} else {
				push_str(h, &out, query.text_of(b64)) or_return
			}
		case .Array, .Object:
			return query.NULL, raise_typed(m, x, " is not valid in a csv row" if csv else " is not valid in a tsv row")
		}
	}
	return query.text_value(h, string(out[:]))
}

// `@sh`: a string quoted for a POSIX shell, or an array's scalars each so, spaced.
@(private = "file")
format_shell :: proc(m: ^Machine, v: query.Value) -> (res: query.Value, status: query.Status) {
	h := m.h
	a := query.ABSENT
	defer query.release(h, a)
	if query.type_of(v) != .Array {
		a = query.make_array(h, 1) or_return
		query.append_owned(h, &a, query.retain(v)) or_return
	} else {
		a = query.built(h, v) or_return
	}
	out := make([dynamic]u8, query.heap_allocator(h))
	defer delete(out)
	for x, i in query.items_of(a) {
		if i > 0 {
			push_byte(h, &out, ' ') or_return
		}
		#partial switch query.type_of(x) {
		case .Array, .Object:
			return query.NULL, raise_typed(m, x, " can not be escaped for shell")
		case .String:
			push_byte(h, &out, '\'') or_return
			for c in transmute([]u8)query.text_of(x) {
				switch c {
				case '\'': push_str(h, &out, `'\''`) or_return
				case 0:    push_str(h, &out, `\0`) or_return
				case:      push_byte(h, &out, c) or_return
				}
			}
			push_byte(h, &out, '\'') or_return
		case .Bytes:
			b64 := query.encode_base(h, string(query.bytes_of(x)), .Base64, true) or_return
			defer query.release(h, b64)
			push_byte(h, &out, '\'') or_return
			push_str(h, &out, query.text_of(b64)) or_return
			push_byte(h, &out, '\'') or_return
		case:
			query.write_json(h, &out, x, {double = jq_double, too_deep = TOO_DEEP}) or_return
		}
	}
	return query.text_value(h, string(out[:]))
}

// Raises jq's message `type (value)` then `why`.
@(private)
raise_typed :: proc(m: ^Machine, v: query.Value, why: string) -> query.Status {
	out := make([dynamic]u8, m.h.allocator)
	defer delete(out)
	typed(m.h, &out, v)
	append(&out, why)
	return raise_owned_text(m, string(out[:]))
}
