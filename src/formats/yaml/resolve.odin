package yaml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// YAML schema resolution (1.2 Core/JSON/Failsafe and 1.1), tag handle matching, `!!binary` base64 validation,
// and timestamp validation.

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

@(private)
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
classify_json_lexical :: proc "contextless" (text: []u8) -> (class: Class, integer: bool, int_d, frac_d: u64, has_exp: bool) #no_bounds_check {
	n := len(text)
	if n == 0 { return .Text, false, 0, 0, false }
	switch text[0] {
	case 'n': return .Null if n == 4 && intrinsics.unaligned_load((^u32le)(raw_data(text))) == 0x6c6c756e else .Text, false, 0, 0, false
	case 't': return .True if n == 4 && intrinsics.unaligned_load((^u32le)(raw_data(text))) == 0x65757274 else .Text, false, 0, 0, false
	case 'f': return .False if n == 5 && intrinsics.unaligned_load((^u32le)(raw_data(text))) == 0x736c6166 && text[4] == 'e' else .Text, false, 0, 0, false
	case '-', '0' ..= '9':
	case:     return .Text, false, 0, 0, false
	}
	d := scan_decimal(text)
	if !d.ok || d.has_plus || d.int_digits == 0 || (d.int_digits > 1 && text[d.int_start] == '0') || (d.has_dot && d.frac_digits == 0) {
		return .Text, false, 0, 0, false
	}
	return .Decimal, !d.has_dot && !d.has_e, u64(d.int_digits), u64(d.frac_digits), d.has_e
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
	case 4, 5:
		return word_class_alpha(text)
	}
	return .Text
}

@(private = "file")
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

@(private = "file")
apply_date_bits :: #force_inline proc "contextless" (t: ^tape.Token, dk: tape.Date_Kind) {
	if t.role == .Value {
		t.spelling = (t.spelling &~ (tape.TEXT_STYLE | (u16(3) << tape.DATE_SHIFT))) | tape.date_bits(dk)
	}
}

@(private = "file")
finish_plain_class :: #force_inline proc "contextless" (t_in: tape.Token, class: Class, strict: bool, int_d, frac_d: u64, has_exp, has_point: bool) -> tape.Token {
	t := t_in
	#partial switch class {
	case .Null, .True, .False:
		t.kind = .Null if class == .Null else (.True if class == .True else .False)
		if t.role == .Key { t.spelling |= tape.SPELLING_DECODE }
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
resolve_plain_11 :: #force_no_inline proc "contextless" (t_in: tape.Token, text: []u8) -> tape.Token #no_bounds_check {
	class, dk, _, strict, int_d, frac_d, has_exp, has_point := classify_11_lexical(text)
	if class == .Timestamp {
		t := t_in
		t.kind = .String
		apply_date_bits(&t, dk)
		return t
	}
	return finish_plain_class(t_in, class, strict, int_d, frac_d, has_exp, has_point)
}

@(private)
timestamp_kind :: proc "contextless" (s: string) -> tape.Date_Kind #no_bounds_check {
	_, has_time, has_offset, ok := spell.normalize_yaml_timestamp(nil, s)
	if !ok { return .None }
	if !has_time { return .Local_Date }
	return .Datetime if has_offset else .Local_Datetime
}

@(private)
resolve_plain_lexical :: #force_inline proc "contextless" (p: ^Parser, t_in: tape.Token, $JSON: bool) -> tape.Token #no_bounds_check {
	when JSON {
		if t_in.n == 0 { t := t_in; t.kind = .String; return t }
	}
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
	return finish_plain_class(t_in, class, strict, int_d, frac_d, has_exp, has_point)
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
			if merr != nil || len(mem) < need {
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

	st := tape.text_style(t_in.spelling)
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
		apply_date_bits(&t, dk)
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
				t.spelling = u16(Number_Spelling.Hex)
			case .Octal:
				t.spelling = u16(Number_Spelling.Octal)
			case .Binary:
				t.spelling = u16(Number_Spelling.Binary)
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

@(private = "file")
Core_Type :: enum u8 { None, Str, Int, Float, Bool, Null, Binary, Seq, Map, Timestamp }

@(private = "file", rodata)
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

@(private = "file")
CORE_PREFIX :: "tag:yaml.org,2002:"

@(private = "file")
tag_parts :: proc "contextless" (tag: string) -> (handle, suffix: string) {
	if len(tag) > 1 && tag[1] == '<' { return "", tag[2:len(tag) - 1] }
	for k := len(tag) - 1; k > 0; k -= 1 {
		if tag[k] == '!' { return tag[:k + 1], tag[k + 1:] }
	}
	return tag[:1], tag[1:]
}

@(private = "file")
tag_head :: #force_inline proc "contextless" (handle: string) -> string {
	return CORE_PREFIX if handle == "!!" else handle
}

@(private = "file")
core_type :: proc "contextless" (head, suffix: string) -> Core_Type {
	for name, ct in CORE_TAGS {
		if ct != .None && len(head) + len(suffix) == len(name) && name[:len(head)] == head && name[len(head):] == suffix {
			return ct
		}
	}
	return .None
}

@(private = "file")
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
@(private = "file")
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
			break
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
