package yaml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// YAML schema resolution (1.2 Core/JSON/Failsafe and 1.1), tag handle matching, `!!binary` base64 validation,
// timestamp validation, and number parsing.

@(private)
Class :: enum u8 {
	Text,
	Timestamp,
	Null,
	False,
	True,
	Decimal,
	Hex,
	Octal,
	Binary,
	Inf,
	Nan,
}

// Lead-byte class for Core Schema plain scalar resolution:
// 0 = always string, 1 = keyword lead (null/true/false), 2 = '~' (null if len 1), 3 = number/.inf/.nan.
@(private, rodata)
RESOLVABLE_LEAD := [256]u8 {
	'n' = 1, 'N' = 1,
	't' = 1, 'T' = 1,
	'f' = 1, 'F' = 1,
	'~' = 2,
	'0' ..= '9' = 3,
	'+' = 3, '-' = 3, '.' = 3,
}

@(private)
classify :: proc "contextless" (text: []u8) -> Class {
	class, _, _, _, _, _, _ := classify_number_lexical(text)
	return class
}

@(private)
word_class_alpha :: #force_inline proc "contextless" (text: []u8) -> Class #no_bounds_check {
	n := len(text)
	if n == 4 {
		w := intrinsics.unaligned_load((^u32le)(raw_data(text)))
		switch w {
		case 0x6c6c756e, 0x6c6c754e, 0x4c4c554e: return .Null // "null", "Null", "NULL"
		case 0x65757274, 0x65757254, 0x45555254: return .True // "true", "True", "TRUE"
		}
		return .Text
	}
	if n == 5 {
		w := intrinsics.unaligned_load((^u32le)(raw_data(text)))
		last := text[4]
		if (w == 0x736c6166 || w == 0x736c6146) && last == 'e' || w == 0x534c4146 && last == 'E' {
			return .False // "false", "False", "FALSE"
		}
	}
	return .Text
}

@(private = "file")
word_class_sign :: #force_inline proc "contextless" (text: []u8) -> Class #no_bounds_check {
	n := len(text)
	if n == 4 {
		w := intrinsics.unaligned_load((^u32le)(raw_data(text)))
		switch w {
		case 0x666e692e, 0x666e492e, 0x464e492e: return .Inf // ".inf", ".Inf", ".INF"
		case 0x6e616e2e, 0x4e614e2e, 0x4e414e2e: return .Nan // ".nan", ".NaN", ".NAN"
		}
		return .Text
	}
	if n == 5 {
		w := intrinsics.unaligned_load((^u32le)(raw_data(text)))
		last := text[4]
		switch w {
		case 0x6e692e2b, 0x6e492e2b, 0x6e692e2d, 0x6e492e2d:
			if last == 'f' { return .Inf } // "+.inf", "+.Inf", "-.inf", "-.Inf"
		case 0x4e492e2b, 0x4e492e2d:
			if last == 'F' { return .Inf } // "+.INF", "-.INF"
		}
	}
	return .Text
}

@(private)
resolve_plain_number :: #force_no_inline proc "contextless" (text: []u8, orig_spelling: u16) -> (tape.Kind, u16) #no_bounds_check {
	n := len(text)
	b0 := text[0]
	if b0 >= '0' && b0 <= '9' {
		if n > 2 && b0 == '0' {
			if text[1] == 'x' {
				if all_digits(text[2:], 16) { return .Number, u16(Number_Spelling.Hex) }
				return .String, orig_spelling
			}
			if text[1] == 'o' {
				if all_digits(text[2:], 8) { return .Number, u16(Number_Spelling.Octal) }
				return .String, orig_spelling
			}
		}
	} else {
		if w := word_class_sign(text); w != .Text {
			return .Number, u16(Number_Spelling.Inf if w == .Inf else Number_Spelling.Nan)
		}
	}
	d := scan_decimal(text)
	if !d.ok { return .String, orig_spelling }
	has_point := d.has_dot && d.frac_digits == 0
	strict := !d.has_plus && d.int_digits > 0 && !(d.int_digits > 1 && text[d.int_start] == '0') && !has_point
	nk := Number_Spelling.Plain if strict else .Decimal
	sp := tape.number_spelling(u16(nk), u64(d.int_digits), u64(d.frac_digits))
	if d.has_e { sp |= tape.NUMBER_EXP }
	if has_point { sp |= tape.NUMBER_POINT }
	return .Number, sp
}

@(private = "file")
Dec_Scan :: struct {
	int_start, int_digits, frac_digits: int,
	neg, has_plus, has_dot, has_e, ok:  bool,
}

// Single shared scanner for YAML 1.2 Core decimal grammar `[-+]?(\.[0-9]+|[0-9]+(\.[0-9]*)?)([eE][-+]?[0-9]+)?`.
@(private = "file")
scan_decimal :: #force_inline proc "contextless" (text: []u8) -> (d: Dec_Scan) #no_bounds_check {
	n := len(text)
	if n == 0 { return }
	i := 0
	if text[0] == '+' || text[0] == '-' {
		d.neg, d.has_plus, i = text[0] == '-', text[0] == '+', 1
		if i >= n { return }
	}
	d.int_start = i
	for i < n && text[i] >= '0' && text[i] <= '9' { i += 1 }
	d.int_digits = i - d.int_start
	if i < n && text[i] == '.' {
		d.has_dot = true
		i += 1
		fs := i
		for i < n && text[i] >= '0' && text[i] <= '9' { i += 1 }
		d.frac_digits = i - fs
	}
	if d.int_digits + d.frac_digits == 0 { return }
	if i < n && (text[i] == 'e' || text[i] == 'E') {
		d.has_e = true
		i += 1
		if i < n && (text[i] == '+' || text[i] == '-') { i += 1 }
		es := i
		for i < n && text[i] >= '0' && text[i] <= '9' { i += 1 }
		if i == es { return }
	}
	d.ok = i == n
	return
}

@(private)
classify_number_lexical :: proc "contextless" (text: []u8) -> (class: Class, integer, strict: bool, int_d, frac_d: u64, has_exp, has_point: bool) #no_bounds_check {
	n := len(text)
	if n == 0 { return .Null, false, false, 0, 0, false, false }
	switch text[0] {
	case '0' ..= '9':
		if n > 2 && text[0] == '0' {
			if text[1] == 'x' { return .Hex if all_digits(text[2:], 16) else .Text, false, false, 0, 0, false, false }
			if text[1] == 'o' { return .Octal if all_digits(text[2:], 8) else .Text, false, false, 0, 0, false, false }
		}
	case '~':                         return .Null if n == 1 else .Text, false, false, 0, 0, false, false
	case 'n', 'N', 't', 'T', 'f', 'F': return word_class_alpha(text), false, false, 0, 0, false, false
	case '+', '-', '.':
		if w := word_class_sign(text); w != .Text { return w, false, false, 0, 0, false, false }
	case:
		return .Text, false, false, 0, 0, false, false
	}
	d := scan_decimal(text)
	if !d.ok { return .Text, false, false, 0, 0, false, false }
	integer = !d.has_dot && !d.has_e
	has_point = d.has_dot && d.frac_digits == 0
	strict = !d.has_plus && d.int_digits > 0 && !(d.int_digits > 1 && text[d.int_start] == '0') && !has_point
	return .Decimal, integer, strict, u64(d.int_digits), u64(d.frac_digits), d.has_e, has_point
}

@(private)
resolve_plain_json :: #force_no_inline proc "contextless" (text: []u8, orig_spelling: u16) -> (tape.Kind, u16) #no_bounds_check {
	n := len(text)
	if n == 0 { return .String, orig_spelling }
	switch text[0] {
	case 'n':
		if n == 4 && intrinsics.unaligned_load((^u32le)(raw_data(text))) == 0x6c6c756e { return .Null, orig_spelling }
		return .String, orig_spelling
	case 't':
		if n == 4 && intrinsics.unaligned_load((^u32le)(raw_data(text))) == 0x65757274 { return .True, orig_spelling }
		return .String, orig_spelling
	case 'f':
		if n == 5 && intrinsics.unaligned_load((^u32le)(raw_data(text))) == 0x736c6166 && text[4] == 'e' { return .False, orig_spelling }
		return .String, orig_spelling
	case '-', '0' ..= '9':
	case:
		return .String, orig_spelling
	}
	d := scan_decimal(text)
	if !d.ok || d.has_plus || d.int_digits == 0 || (d.int_digits > 1 && text[d.int_start] == '0') || (d.has_dot && d.frac_digits == 0) {
		return .String, orig_spelling
	}
	sp := tape.number_spelling(u16(Number_Spelling.Plain), u64(d.int_digits), u64(d.frac_digits))
	if d.has_e { sp |= tape.NUMBER_EXP }
	return .Number, sp
}

@(private)
classify_json_lexical :: proc "contextless" (text: []u8) -> (class: Class, integer: bool, int_d, frac_d: u64, has_exp: bool) #no_bounds_check {
	n := len(text)
	if n == 0 { return .Text, false, 0, 0, false }
	switch text[0] {
	case 'n': return .Null if n == 4 && string(text) == "null" else .Text, false, 0, 0, false
	case 't': return .True if n == 4 && string(text) == "true" else .Text, false, 0, 0, false
	case 'f': return .False if n == 5 && string(text) == "false" else .Text, false, 0, 0, false
	case '-', '0' ..= '9':
	case:     return .Text, false, 0, 0, false
	}
	d := scan_decimal(text)
	if !d.ok || d.has_plus || d.int_digits == 0 || (d.int_digits > 1 && text[d.int_start] == '0') || (d.has_dot && d.frac_digits == 0) {
		return .Text, false, 0, 0, false
	}
	return .Decimal, !d.has_dot && !d.has_e, u64(d.int_digits), u64(d.frac_digits), d.has_e
}

@(private, cold)
yaml_decimal :: #force_no_inline proc "contextless" (text: []u8) -> (num: spell.Number, integer, ok: bool) #no_bounds_check {
	d := scan_decimal(text)
	if !d.ok { return }
	n := len(text)
	norm: [4224]u8 = ---
	if !d.has_dot && !d.has_e {
		k := d.int_start
		for k < n && text[k] == '0' { k += 1 }
		if k == n { return {0, .Int}, true, true }
		sig := n - k
		if sig <= 19 {
			val: u64
			for c in text[k:n] { val = val * 10 + u64(c - '0') }
			if !d.neg && val <= u64(max(i64)) { return {val, .Int}, true, true }
			if d.neg && val <= u64(1) << 63 { return {u64(0) - val, .Int}, true, true }
		}
		if sig > 4096 { return {0, .Wide}, true, true }
		m := 0
		if d.neg { norm[0] = '-'; m = 1 }
		copy(norm[m:], text[k:n]); m += sig
		snum, _ := spell.number_strict(norm[:m], 0, u64(m))
		return snum, true, true
	}
	k := d.int_start
	int_end := d.int_start + d.int_digits
	for k < int_end && text[k] == '0' { k += 1 }
	clean_int := int_end - k
	rest_start := int_end + int(d.has_dot) + d.frac_digits
	if 1 + max(clean_int, 1) + 1 + max(d.frac_digits, 1) + (n - rest_start) > 4200 { return {0, .Wide}, false, true }
	m := 0
	if d.neg { norm[m] = '-'; m += 1 }
	if clean_int == 0 { norm[m] = '0'; m += 1 } else { copy(norm[m:], text[k:int_end]); m += clean_int }
	if d.has_dot {
		norm[m] = '.'; m += 1
		if d.frac_digits == 0 { norm[m] = '0'; m += 1 } else { copy(norm[m:], text[int_end + 1:rest_start]); m += d.frac_digits }
	}
	if rest_start < n { copy(norm[m:], text[rest_start:n]); m += n - rest_start }
	snum, _ := spell.number_strict(norm[:m], 0, u64(m))
	if snum.kind == .Int || snum.kind == .Uint {
		f := f64(i64(snum.bits)) if snum.kind == .Int else f64(snum.bits)
		if d.neg && f == 0 { f = -0.0 }
		return {transmute(u64)f, .Float}, false, true
	}
	return snum, false, true
}

@(private)
all_digits :: proc "contextless" (s: []u8, base: u8) -> bool {
	if len(s) == 0 { return false }
	for b in s { if spell.HEX_NIBBLE[b] >= base { return false } }
	return true
}

@(private = "file")
all_digits_under :: proc "contextless" (s: []u8, base: u8) -> bool #no_bounds_check {
	digits := 0
	for b in s {
		if b == '_' { continue }
		if spell.HEX_NIBBLE[b] >= base { return false }
		digits += 1
	}
	return digits > 0
}

@(private = "file")
word_class_11 :: proc "contextless" (text: []u8) -> Class #no_bounds_check {
	switch len(text) {
	case 1:
		switch text[0] {
		case 'y', 'Y': return .True
		case 'n', 'N': return .False
		case '~':      return .Null
		}
	case 2:
		switch string(text) {
		case "on", "On", "ON": return .True
		case "no", "No", "NO": return .False
		}
	case 3:
		switch string(text) {
		case "yes", "Yes", "YES": return .True
		case "off", "Off", "OFF": return .False
		}
	case 4:
		switch string(text) {
		case "null", "Null", "NULL": return .Null
		case "true", "True", "TRUE": return .True
		}
	case 5:
		switch string(text) {
		case "false", "False", "FALSE": return .False
		}
	}
	return .Text
}

@(private = "file")
Dec11_Scan :: struct {
	int_digits, frac_digits, int_raw: int,
	has_plus, has_dot, has_e, has_under, first_zero, ok: bool,
}

// Scanner for YAML 1.1 decimal integers and floats (supports `_` in mantissa; skips sexagesimal).
@(private = "file")
scan_decimal_11 :: proc "contextless" (text: []u8) -> (d: Dec11_Scan) #no_bounds_check {
	scan_digits :: #force_inline proc "contextless" (text: []u8, i: ^int, under: ^bool) -> int #no_bounds_check {
		cnt := 0
		for i^ < len(text) {
			c := text[i^]
			if c >= '0' && c <= '9' { cnt += 1; i^ += 1 } else if c == '_' { under^ = true; i^ += 1 } else { break }
		}
		return cnt
	}
	n := len(text)
	if n == 0 { return }
	i := 0
	if text[0] == '+' || text[0] == '-' {
		d.has_plus, i = text[0] == '+', 1
		if i >= n { return }
	}
	if text[i] == '_' { return }
	int_start := i
	d.first_zero = text[i] == '0'
	d.int_digits = scan_digits(text, &i, &d.has_under)
	d.int_raw = i - int_start
	if i < n && text[i] == '.' {
		d.has_dot = true
		i += 1
		if i < n && text[i] == '_' && d.int_digits == 0 { return }
		d.frac_digits = scan_digits(text, &i, &d.has_under)
	}
	if d.int_digits + d.frac_digits == 0 { return }
	if i < n && (text[i] == 'e' || text[i] == 'E') {
		d.has_e = true
		i += 1
		if i < n && (text[i] == '+' || text[i] == '-') { i += 1 }
		es := i
		for i < n && text[i] >= '0' && text[i] <= '9' { i += 1 }
		if i == es { return }
	}
	if i != n { return }
	// In YAML 1.1, integers with leading `0` followed by non-octal digits (`08`, `09`) or `0_` stay strings.
	if !d.has_dot && !d.has_e && d.first_zero && d.int_raw > 1 { return }
	d.ok = true
	return
}

@(private)
classify_11_lexical :: proc "contextless" (text: []u8) -> (class: Class, dk: tape.Date_Kind, integer, strict: bool, int_d, frac_d: u64, has_exp, has_point: bool) #no_bounds_check {
	n := len(text)
	if n == 0 { return .Null, .None, false, false, 0, 0, false, false }
	switch text[0] {
	case '~':
		return .Null if n == 1 else .Text, .None, false, false, 0, 0, false, false
	case 'y', 'Y', 'n', 'N', 'o', 'O', 't', 'T', 'f', 'F':
		return word_class_11(text), .None, false, false, 0, 0, false, false
	case '0' ..= '9':
		if n >= 10 && text[4] == '-' {
			if tdk := timestamp_kind(string(text)); tdk != .None {
				return .Timestamp, tdk, false, false, 0, 0, false, false
			}
		}
	case '+', '-', '.':
		if w := word_class_sign(text); w != .Text {
			return w, .None, false, false, 0, 0, false, false
		}
	case:
		return .Text, .None, false, false, 0, 0, false, false
	}
	if rest, _ := strip_sign(text); len(rest) > 1 && rest[0] == '0' {
		if len(rest) > 2 && rest[1] == 'x' {
			return .Hex if all_digits_under(rest[2:], 16) else .Text, .None, true, false, 0, 0, false, false
		}
		if len(rest) > 2 && rest[1] == 'b' {
			return .Binary if all_digits_under(rest[2:], 2) else .Text, .None, true, false, 0, 0, false, false
		}
		if all_digits_under(rest[1:], 8) {
			return .Octal, .None, true, false, 0, 0, false, false
		}
	}
	d := scan_decimal_11(text)
	if !d.ok { return .Text, .None, false, false, 0, 0, false, false }
	integer = !d.has_dot && !d.has_e
	has_point = d.has_dot && d.frac_digits == 0
	strict = !d.has_plus && !d.has_under && d.int_digits > 0 && !(d.int_digits > 1 && d.first_zero) && !has_point
	return .Decimal, .None, integer, strict, u64(d.int_digits), u64(d.frac_digits), d.has_e, has_point
}

@(private)
resolve_plain_11 :: #force_no_inline proc "contextless" (t_in: tape.Token, text: []u8) -> tape.Token #no_bounds_check {
	t := t_in
	class, dk, _, strict, int_d, frac_d, has_exp, has_point := classify_11_lexical(text)
	#partial switch class {
	case .Null, .True, .False:
		t.kind = .Null if class == .Null else (.True if class == .True else .False)
		if t.role == .Key { t.spelling |= tape.SPELLING_DECODE }
	case .Timestamp:
		t.kind = .String
		if t.role == .Value {
			t.spelling = (t.spelling &~ (tape.TEXT_STYLE | (u16(3) << tape.DATE_SHIFT))) | tape.date_bits(dk)
		}
	case .Inf:     t.kind, t.spelling = .Number, u16(Number_Spelling.Inf)
	case .Nan:     t.kind, t.spelling = .Number, u16(Number_Spelling.Nan)
	case .Hex:     t.kind, t.spelling = .Number, u16(Number_Spelling.Hex)
	case .Octal:   t.kind, t.spelling = .Number, u16(Number_Spelling.Octal)
	case .Binary:  t.kind, t.spelling = .Number, u16(Number_Spelling.Binary)
	case .Decimal:
		t.kind = .Number
		nk := Number_Spelling.Plain if strict else .Decimal
		sp := tape.number_spelling(u16(nk), int_d, frac_d)
		if has_exp { sp |= tape.NUMBER_EXP }
		if has_point { sp |= tape.NUMBER_POINT }
		t.spelling = sp
	case .Text:
		t.kind = .String
	}
	return t
}

@(private)
Core_Type :: enum u8 { None, Str, Int, Float, Bool, Null, Binary, Seq, Map, Timestamp }

@(private, rodata)
CORE_TAGS := [Core_Type]string {
	.None      = "",
	.Str       = "tag:yaml.org,2002:str",
	.Int       = "tag:yaml.org,2002:int",
	.Float     = "tag:yaml.org,2002:float",
	.Bool      = "tag:yaml.org,2002:bool",
	.Null      = "tag:yaml.org,2002:null",
	.Binary    = "tag:yaml.org,2002:binary",
	.Seq       = "tag:yaml.org,2002:seq",
	.Map       = "tag:yaml.org,2002:map",
	.Timestamp = "tag:yaml.org,2002:timestamp",
}

@(private)
CORE_PREFIX :: "tag:yaml.org,2002:"

@(private)
tag_parts :: proc "contextless" (tag: string) -> (handle, suffix: string) {
	if len(tag) > 1 && tag[1] == '<' { return "", tag[2:len(tag) - 1] }
	for k := len(tag) - 1; k > 0; k -= 1 {
		if tag[k] == '!' { return tag[:k + 1], tag[k + 1:] }
	}
	return tag[:1], tag[1:]
}

@(private)
tag_head :: #force_inline proc "contextless" (handle: string) -> string {
	return CORE_PREFIX if handle == "!!" else handle
}

@(private)
core_type :: proc "contextless" (head, suffix: string) -> Core_Type {
	for name, ct in CORE_TAGS {
		if ct != .None && len(head) + len(suffix) == len(name) && name[:len(head)] == head && name[len(head):] == suffix {
			return ct
		}
	}
	return .None
}

@(private)
holds :: proc "contextless" (ct: Core_Type, class: Class, integer: bool) -> bool {
	switch ct {
	case .None, .Str: return true
	case .Int:        return class == .Hex || class == .Octal || class == .Binary || class == .Decimal && integer
	case .Float:      return class == .Decimal || class == .Inf || class == .Nan
	case .Bool:       return class == .True || class == .False
	case .Null:       return class == .Null
	case .Timestamp:  return class == .Timestamp
	case .Binary, .Seq, .Map: return false
	}
	return false
}

// Consumes `p.tag` (if present) and resolves it through `p.handles` to its YAML 1.2 core type.
@(private)
pending_core_type :: proc "contextless" (p: ^Parser) -> (ct: Core_Type, has_tag: bool) #no_bounds_check {
	if p.tag.n == 0 {
		return .None, false
	}
	tag := string(p.src[p.tag.lo:][:p.tag.n])
	p.tag.n = 0
	handle, suffix := tag_parts(tag)
	head := tag_head(handle)
	for h in p.handles {
		if h.handle == handle {
			head = h.prefix
		}
	}
	return core_type(head, suffix), true
}

// Validates an explicit core tag applied to a sequence (`.Array`) or mapping (`.Object`) container.
@(private)
check_container_tag :: proc(p: ^Parser, kind: tape.Kind, at: u64) -> bool #no_bounds_check {
	if p.tag.n == 0 {
		return true
	}
	if p.dialect == .Failsafe {
		p.tag.n = 0
		return true
	}
	ct, _ := pending_core_type(p)
	if p.dialect != .Yaml_1_1 && ct == .Timestamp {
		ct = .None
	}
	if ct == .None || (kind == .Array && ct == .Seq) || (kind == .Object && ct == .Map) {
		return true
	}
	return fault(p, at, .Bad_Char, .Tag_Mismatch)
}

@(private = "file")
strip_sign :: #force_inline proc "contextless" (s: []u8) -> (rest: []u8, neg: bool) #no_bounds_check {
	if len(s) > 0 && (s[0] == '+' || s[0] == '-') {
		return s[1:], s[0] == '-'
	}
	return s, false
}

@(private)
has_underscore :: #force_inline proc "contextless" (s: []u8) -> bool #no_bounds_check {
	for b in s { if b == '_' { return true } }
	return false
}

@(private)
radix_parts :: proc "contextless" (text: []u8, nk: Number_Spelling, spelling: u16) -> (digits: []u8, base: u64, neg, ok: bool) #no_bounds_check {
	rest, is_neg := strip_sign(text)
	if nk == .Octal || nk == .Quoted_Octal || (nk == .Block_Num && (spelling & BLOCK_NUM_OCTAL != 0)) {
		if len(rest) > 2 && rest[0] == '0' && rest[1] == 'o' { return rest[2:], 8, is_neg, true }
		if len(rest) > 1 && rest[0] == '0' { return rest[1:], 8, is_neg, true }
		return nil, 0, false, false
	}
	if len(rest) > 2 && rest[0] == '0' {
		switch rest[1] {
		case 'x': return rest[2:], 16, is_neg, true
		case 'o': return rest[2:], 8, is_neg, true
		case 'b': return rest[2:], 2, is_neg, true
		}
	}
	return nil, 0, false, false
}

@(private = "file")
strip_underscores :: proc "contextless" (s, dst: []u8) -> ([]u8, bool) #no_bounds_check {
	n := 0
	for b in s {
		if b == '_' { continue }
		if n >= len(dst) { return nil, false }
		dst[n] = b
		n += 1
	}
	return dst[:n], true
}

@(private)
number_value :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number #no_bounds_check {
	nk := Number_Spelling(t.spelling & tape.NUMBER_KIND)
	#partial switch nk {
	case .Plain:
		n, _ := spell.number_strict(src, t.lo, t.lo + u64(t.n))
		return n
	case .Inf, .Quoted_Inf:
		return {0x7ff0_0000_0000_0000 | u64(t.n > 0 && src[t.lo] == '-') << 63, .Float}
	case .Nan, .Quoted_Nan:
		return {0x7ff8_0000_0000_0001, .Float}
	}
	return number_value_slow(src, t, nk)
}

@(private = "file", cold)
number_value_slow :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, nk: Number_Spelling) -> spell.Number #no_bounds_check {
	if scalar_needs_decode(t) {
		if t.n <= 256 {
			stack: [256]u8 = ---
			s, ok := decode_number_scalar_bytes(src, t, stack[:])
			if !ok { return {kind = .Wide} }
			return number_value_text(transmute([]u8)s, nk, t.spelling)
		}
		return decode_number_big(src, t, nk)
	}
	return number_value_text(src[t.lo:][:t.n], nk, t.spelling)
}

@(private = "file", cold)
decode_number_big :: #force_no_inline proc "contextless" (src: []u8, t: tape.Node, nk: Number_Spelling) -> spell.Number #no_bounds_check {
	big: [4300]u8 = ---
	s, ok := decode_number_scalar_bytes(src, t, big[:])
	if !ok { return {kind = .Wide} }
	return number_value_text(transmute([]u8)s, nk, t.spelling)
}

@(private = "file", cold)
decimal_underscored :: #force_no_inline proc "contextless" (text: []u8) -> (spell.Number, bool) #no_bounds_check {
	clean_buf: [4300]u8 = ---
	cleaned, ok := strip_underscores(text, clean_buf[:])
	if !ok { return {kind = .Wide}, true }
	num, _, dok := yaml_decimal(cleaned)
	return num, dok
}

@(private = "file")
number_value_text :: #force_inline proc "contextless" (text: []u8, nk: Number_Spelling, spelling: u16) -> spell.Number #no_bounds_check {
	if digits, base, neg, ok := radix_parts(text, nk, spelling); ok {
		r := radix_number_signed(digits, base, neg)
		return force_float(r, neg) if number_is_forced_float(nk) else r
	}
	if w := word_class_sign(text); w != .Text {
		if w == .Inf {
			return {0x7ff0_0000_0000_0000 | u64(len(text) > 0 && text[0] == '-') << 63, .Float}
		}
		return {0x7ff8_0000_0000_0001, .Float}
	}
	num: spell.Number
	dok: bool
	if has_underscore(text) {
		num, dok = decimal_underscored(text)
	} else {
		num, _, dok = yaml_decimal(text)
	}
	if !dok { return {} }
	return force_float(num, len(text) > 0 && text[0] == '-') if number_is_forced_float(nk) else num
}

@(private)
force_float :: #force_inline proc "contextless" (n: spell.Number, minus: bool) -> spell.Number {
	switch n.kind {
	case .Int:          return {u64(1) << 63, .Float} if n.bits == 0 && minus else {transmute(u64)f64(i64(n.bits)), .Float}
	case .Uint:         return {transmute(u64)f64(n.bits), .Float}
	case .Float, .Wide: return n
	}
	return n
}

@(private)
radix_number_signed :: proc "contextless" (digits: []u8, base: u64, neg: bool) -> spell.Number #no_bounds_check {
	value, wide: u64
	approx: f64
	for b in digits {
		if b == '_' { continue }
		d := u64(spell.HEX_NIBBLE[b])
		approx = approx * f64(base) + f64(d)
		if value > (max(u64) - d) / base { wide = 1 }
		value = value * base + d
	}
	if wide != 0 {
		if transmute(u64)approx == 0x7ff0_0000_0000_0000 { return {0, .Wide} }
		if neg { approx = -approx }
		return {transmute(u64)approx, .Float}
	}
	if neg {
		if value == 0 { return {0, .Int} }
		if value <= u64(1) << 63 { return {u64(0) - value, .Int} }
		return {transmute(u64)(-approx), .Float}
	}
	return {value, .Uint if value > u64(max(i64)) else .Int}
}

@(private)
timestamp_kind :: proc "contextless" (s: string) -> tape.Date_Kind #no_bounds_check {
	_, has_time, has_offset, ok := spell.normalize_yaml_timestamp(nil, s)
	if !ok { return .None }
	if !has_time { return .Local_Date }
	return .Datetime if has_offset else .Local_Datetime
}

@(private)
resolve_plain_fast :: #force_inline proc "contextless" (p: ^Parser, t_in: tape.Token) -> tape.Token #no_bounds_check {
	return resolve_plain_lexical(p, t_in, false)
}

@(private)
resolve_plain_json_fast :: #force_inline proc "contextless" (p: ^Parser, t_in: tape.Token) -> tape.Token #no_bounds_check {
	if t_in.n == 0 { t := t_in; t.kind = .String; return t }
	return resolve_plain_lexical(p, t_in, true)
}

@(private = "file")
resolve_plain_lexical :: #force_inline proc "contextless" (p: ^Parser, t_in: tape.Token, $JSON: bool) -> tape.Token #no_bounds_check {
	t := t_in
	span := p.src[t_in.lo:][:t_in.n]
	class: Class
	strict, has_exp, has_point: bool
	int_d, frac_d: u64
	when JSON {
		class, _, int_d, frac_d, has_exp = classify_json_lexical(span)
		strict = true
	} else {
		class, _, strict, int_d, frac_d, has_exp, has_point = classify_number_lexical(span)
	}
	#partial switch class {
	case .Null, .True, .False:
		t.kind = .Null if class == .Null else (.True if class == .True else .False)
		if t.role == .Key { t.spelling |= tape.SPELLING_DECODE }
	case .Inf:     t.kind, t.spelling = .Number, u16(Number_Spelling.Inf)
	case .Nan:     t.kind, t.spelling = .Number, u16(Number_Spelling.Nan)
	case .Hex:     t.kind, t.spelling = .Number, u16(Number_Spelling.Hex)
	case .Octal:   t.kind, t.spelling = .Number, u16(Number_Spelling.Octal)
	case .Decimal:
		t.kind = .Number
		nk := Number_Spelling.Plain if strict else .Decimal
		sp := tape.number_spelling(u16(nk), int_d, frac_d)
		if has_exp { sp |= tape.NUMBER_EXP }
		if has_point { sp |= tape.NUMBER_POINT }
		t.spelling = sp
	case .Text:
		t.kind = .String
	}
	return t
}

// Resolves scalar `t_in` (`.Plain` or `.String` before resolution) against any pending `p.tag` and the active YAML 1.2
// schema dialect (`p.dialect`) into its final typed `tape.Token` (`.Null`, `.False`, `.True`, `.Number`, `.Bytes`, or
// `.String`) and spelling.
@(private)
resolve_emitted_scalar :: proc(p: ^Parser, t_in: tape.Token) -> (t: tape.Token, ok: bool) #no_bounds_check {
	t = t_in
	if p.dialect == .Failsafe {
		p.tag.n = 0
		t.kind = .String
		return t, true
	}
	ct, has_tag := pending_core_type(p)
	if p.dialect != .Yaml_1_1 && ct == .Timestamp {
		ct = .None
	}
	if t_in.kind == .String && (ct == .None || ct == .Str) {
		t.kind = .String
		return t, true
	}

	raw_head := u64(1 if (t_in.kind == .String && t_in.spelling & tape.SPELLING_QUOTED != 0) else 0)
	fault_at := t_in.lo - raw_head

	if ct == .Str {
		t.kind = .String
		return t, true
	}
	if ct == .Seq || ct == .Map {
		return t, fault(p, fault_at, .Bad_Char, .Tag_Mismatch)
	}

	stack: [512]u8 = ---
	text: []u8
	heap_buf: []u8
	defer if heap_buf != nil {
		delete(heap_buf, p.scratch)
	}
	span := p.src[t_in.lo:][:t_in.n]
	if t_in.spelling & tape.SPELLING_DECODE != 0 {
		need := decode_room(p.src, t_in, nil)
		if need <= len(stack) {
			s, dok := decode_scalar_bytes(span, t_in.spelling, stack[:])
			if !dok {
				return t, fault(p, fault_at, .Bad_Char, .Tag_Mismatch)
			}
			text = transmute([]u8)s
		} else {
			mem, merr := runtime.mem_alloc_non_zeroed(need, 1, p.scratch)
			if merr != nil {
				return t, oom_fault(p, fault_at)
			}
			heap_buf = mem
			s, dok := decode_scalar_bytes(span, t_in.spelling, heap_buf)
			if !dok {
				return t, fault(p, fault_at, .Bad_Char, .Tag_Mismatch)
			}
			text = transmute([]u8)s
		}
	} else {
		text = span
	}

	if ct == .Binary {
		if !spell.base64_valid(text) {
			return t, fault(p, fault_at, .Bad_Char, .Tag_Mismatch)
		}
		t.kind = .Bytes
		t.spelling |= tape.SPELLING_DECODE
		return t, true
	}

	class: Class
	dk: tape.Date_Kind
	integer, strict, has_exp, has_point: bool
	int_d, frac_d: u64
	if p.dialect == .Core {
		class, integer, strict, int_d, frac_d, has_exp, has_point = classify_number_lexical(text)
	} else if p.dialect == .Yaml_1_1 {
		class, dk, integer, strict, int_d, frac_d, has_exp, has_point = classify_11_lexical(text)
	} else {
		class, integer, int_d, frac_d, has_exp = classify_json_lexical(text)
		strict = true
	}
	if ct != .None {
		if !holds(ct, class, integer) {
			return t, fault(p, fault_at, .Bad_Char, .Tag_Mismatch)
		}
	}

	st := text_style_of(t_in.spelling)
	switch {
	case ct == .Null || (!has_tag && ct == .None && t_in.kind == .Plain && class == .Null):
		t.kind = .Null
		if t.role == .Key {
			t.spelling |= tape.SPELLING_DECODE
		} else {
			t.spelling &~= tape.SPELLING_DECODE
		}
		return t, true
	case ct == .Bool || (!has_tag && ct == .None && t_in.kind == .Plain && (class == .True || class == .False)):
		t.kind = .True if class == .True else .False
		if t.role == .Key {
			t.spelling |= tape.SPELLING_DECODE
		} else {
			t.spelling &~= tape.SPELLING_DECODE
		}
		return t, true
	// Plain `!!timestamp` sets `date_bits` alongside the `.Tag` fact so cross-format writers recognize
	// the date kind directly; quoted/block `!!timestamp` keep their `TEXT_STYLE` bits and rely on `.Tag`.
	case (ct == .Timestamp || (!has_tag && ct == .None)) && t_in.kind == .Plain && class == .Timestamp:
		t.kind = .String
		if t.role == .Value {
			t.spelling = (t.spelling &~ (tape.TEXT_STYLE | (u16(3) << tape.DATE_SHIFT))) | tape.date_bits(dk)
		}
		return t, true
	case ct == .Int || ct == .Float || (!has_tag && ct == .None && t_in.kind == .Plain && class >= .Decimal):
		t.kind = .Number
		forced := ct == .Float && class == .Decimal && integer
		#partial switch st {
		case .Literal, .Folded:
			nk := Number_Spelling.Block_Forced_Float if forced else .Block_Num
			t.spelling = u16(nk) | (t_in.spelling & (tape.TEXT_STYLE | BLOCK_INDENT_MASK))
			if p.dialect == .Yaml_1_1 && class == .Octal && !forced {
				t.spelling |= BLOCK_NUM_OCTAL
			}
		case .Single, .Double:
			nk: Number_Spelling
			if forced {
				nk = .Quoted_Forced_Float
			} else {
				#partial switch class {
				case .Decimal, .Binary: nk = .Quoted_Decimal
				case .Hex:              nk = .Quoted_Hex
				case .Octal:            nk = .Quoted_Octal
				case .Inf:              nk = .Quoted_Inf
				case .Nan:              nk = .Quoted_Nan
				}
			}
			t.spelling = u16(nk) | (t_in.spelling & tape.TEXT_STYLE)
		case .Plain:
			#partial switch class {
			case .Inf:
				t.spelling = u16(Number_Spelling.Inf)
			case .Nan:
				t.spelling = u16(Number_Spelling.Nan)
			case .Hex:
				t.spelling = u16(Number_Spelling.Forced_Float if forced else Number_Spelling.Hex)
			case .Octal:
				t.spelling = u16(Number_Spelling.Forced_Float if forced else Number_Spelling.Octal)
			case .Binary:
				t.spelling = u16(Number_Spelling.Forced_Float if forced else Number_Spelling.Binary)
			case .Decimal:
				nk := Number_Spelling.Forced_Float if forced else (.Plain if strict else .Decimal)
				sp := tape.number_spelling(u16(nk), int_d, frac_d)
				if has_exp {
					sp |= tape.NUMBER_EXP
				}
				if has_point {
					sp |= tape.NUMBER_POINT
				}
				t.spelling = sp
			}
		}
		return t, true
	}

	t.kind = .String
	return t, true
}
