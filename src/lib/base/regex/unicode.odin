package regex

// Oniguruma's Unicode character types under UTF-8 (`\w`, `\d`, `\s`, POSIX brackets, and `\p{...}`) and
// ECMA-262 Unicode properties, backed by the generated tables in unicode_tables.odin.

import "core:strings"

// Named Unicode properties exported for direct per-rune checks via `in_property`.
Property :: enum u16 {
	Han      = TABLE_HAN,
	Hiragana = TABLE_HIRAGANA,
	Katakana = TABLE_KATAKANA,
	Greek    = TABLE_GREEK,
	Hebrew   = TABLE_HEBREW,
	Mark     = TABLE_MARK,
}

// Reports whether `name` is an RFC 9485 / W3C XSD Unicode general category name (e.g. "L", "Lu", "Nd").
@(require_results)
is_unicode_category :: proc "contextless" (name: string) -> bool {
	switch name {
	case "L", "Lu", "Ll", "Lt", "Lm", "Lo",
		"M", "Mn", "Mc", "Me",
		"N", "Nd", "Nl", "No",
		"P", "Pc", "Pd", "Ps", "Pe", "Pi", "Pf", "Po",
		"S", "Sm", "Sc", "Sk", "So",
		"Z", "Zs", "Zl", "Zp",
		"C", "Cc", "Cf", "Co", "Cn":
		return true
	}
	return false
}

// Decodes an RFC 9485 / W3C XSD single-character escape byte (the character after `\`).
@(require_results)
single_char_esc :: proc "contextless" (c: u8) -> (b: u8, ok: bool) {
	switch c {
	case 'n': return '\n', true
	case 'r': return '\r', true
	case 't': return '\t', true
	case '\\', '|', '.', '-', '^', '?', '*', '+', '{', '}', '(', ')', '[', ']':
		return c, true
	}
	return 0, false
}

// Parses a `{Cat}` Unicode general category escape starting at `{`.
@(require_results)
parse_prop_escape :: proc "contextless" (pat: string, i: int) -> (cat: string, next_i: int, ok: bool) {
	if i >= len(pat) || pat[i] != '{' { return "", i, false }
	close := strings.index_byte(pat[i + 1:min(len(pat), i + 4)], '}')
	if close <= 0 { return "", i, false }
	cat = pat[i + 1:i + 1 + close]
	if !is_unicode_category(cat) { return "", i, false }
	return cat, i + 1 + close + 1, true
}

// Parses `{n}`, `{n,}`, or `{n,m}` starting at `{` with `n <= m <= max_repeat`.
@(require_results)
parse_quantifier_brace :: proc "contextless" (pat: string, start, max_repeat: int) -> (next_i, lo: int, ok: bool) {
	i, n := start + 1, len(pat)
	min_val, min_digits, _ := number(pat, &i, max_repeat + 1)
	if min_digits == 0 || min_val > max_repeat || i >= n { return start, 0, false }
	if pat[i] == ',' {
		i += 1
		if i < n && pat[i] != '}' {
			max_val, max_digits, _ := number(pat, &i, max_repeat + 1)
			if max_digits == 0 || max_val > max_repeat || max_val < min_val { return start, 0, false }
		}
	}
	if i >= n || pat[i] != '}' { return start, 0, false }
	return i + 1, min_val, true
}

// Reports whether `r` belongs to the Unicode property `prop`.
@(require_results)
in_property :: proc "contextless" (prop: Property, r: rune) -> bool {
	t := int(prop)
	if t + 1 >= len(PROPERTY_TABLES) {
		return false
	}
	return in_table(t, r)
}

// A character type: a property table, or every character outside it.
@(private)
Prop_Item :: struct {
	table: u16,
	neg:   bool,
}

// Derived character type: `\w` inside a bracket class (Oniguruma's POSIX word), which excludes ²³¹ and ¼½¾.
@(private)
TABLE_CLASS_WORD :: 0xFFFE

@(private)
RANGE_SPAN_MASK :: 1 << RANGE_SPAN_BITS - 1

// Reports whether `r` belongs to generated property table `table` (`0 <= table < len(PROPERTY_TABLES) - 1`)
// or `TABLE_CLASS_WORD`.
@(private, require_results)
in_table :: #force_inline proc "contextless" (table: int, r: rune) -> bool {
	if u32(r) > 0x10FFFF {
		return false
	}
	t := table
	if t == TABLE_CLASS_WORD {
		switch r {
		case 0xB2, 0xB3, 0xB9, 0xBC ..= 0xBE:
			return false
		}
		t = TABLE_WORD
	}
	// Internal callers pass generated indices < len(PROPERTY_TABLES) - 1; `in_property` bounds-checks public calls.
	#no_bounds_check ranges := PROPERTY_RANGES[PROPERTY_TABLES[t]:PROPERTY_TABLES[t + 1]]
	if len(ranges) == 0 {
		return false
	}
	// The last range starting at or below r, found without a branch per step. `base + n <= len(ranges)` holds as an
	// invariant, and `0x10FFFF << 11 | 0x7FF` fits in u32.
	key := u32(r) << RANGE_SPAN_BITS | RANGE_SPAN_MASK
	base := 0
	#no_bounds_check for n := len(ranges); n > 1; {
		half := n >> 1
		base = base + half if ranges[base + half] <= key else base
		n -= half
	}
	#no_bounds_check e := ranges[base]
	return e <= key && u32(r) - (e >> RANGE_SPAN_BITS) <= e & RANGE_SPAN_MASK
}

// \w, which \b reads too.
@(private, require_results)
is_word :: proc "contextless" (r: rune) -> bool {
	if r < 0x80 {
		return ((r | 0x20) >= 'a' && (r | 0x20) <= 'z') || (r >= '0' && r <= '9') || r == '_'
	}
	return in_table(TABLE_WORD, r)
}

// `\p{name}`'s type: a name compared as Oniguruma compares them, without case, spaces, `_` or `-`.
// `PROPERTY_NAMES` has one NUL-terminated entry per slot of `PROPERTY_NAME_TABLES` (generated together).
@(private, require_results)
named_prop :: proc(name: string) -> (it: Prop_Item, ok: bool) {
	buf: [64]byte // no property name exceeds 64 bytes, and all stored names are lowercase ASCII
	n := 0
	for c in transmute([]byte)name {
		if c != ' ' && c != '_' && c != '-' {
			if c >= 0x80 || n >= len(buf) {
				return
			}
			buf[n] = c | 0x20 if c >= 'A' && c <= 'Z' else c
			n += 1
		}
	}
	if n == 0 {
		return
	}
	want := string(buf[:n])
	names, k := PROPERTY_NAMES, 0
	for each in strings.split_by_byte_iterator(&names, 0) {
		if each == want {
			return {table = PROPERTY_NAME_TABLES[k]}, true
		}
		k += 1
	}
	return
}

// ECMA's `\p{...}` type for `name`, compared as written: a binary property or a General_Category value, or
// `General_Category=`, `gc=`, `Script=`, `sc=`, `Script_Extensions=` or `scx=` and a value.
// `ECMA_NAMES` has one NUL-terminated entry per slot of `ECMA_NAME_TABLES` (generated together).
@(private, require_results)
ecma_prop :: proc(name: string) -> (it: Prop_Item, ok: bool) {
	if len(name) == 0 {
		return
	}
	kind, value := "", name
	if eq := strings.index_byte(name, '='); eq >= 0 {
		kind, value = name[:eq], name[eq + 1:]
		if kind == "" || value == "" {
			return
		}
		switch kind {
		case "General_Category":
			kind = "gc"
		case "Script":
			kind = "sc"
		case "Script_Extensions":
			kind = "scx"
		}
	}
	names, k := ECMA_NAMES, 0
	for each in strings.split_by_byte_iterator(&names, 0) {
		at := strings.index_byte(each, '=')
		if each[at + 1:] == value && (each[:max(at, 0)] == kind || kind == "" && each[:max(at, 0)] == "gc") {
			return {table = ECMA_NAME_TABLES[k]}, true
		}
		k += 1
	}
	return
}

// A group name ECMA takes: an identifier of ID_Start, `$`, or `_`, then ID_Continue, `$`, ZWNJ, or ZWJ.
@(private, require_results)
ecma_identifier :: proc "contextless" (name: string) -> bool {
	for r, i in name {
		if r == '$' || r == '_' || (i > 0 && (r == 0x200C || r == 0x200D)) {
			continue
		}
		if !in_table(TABLE_ID_START if i == 0 else TABLE_ID_CONTINUE, r) {
			return false
		}
	}
	return name != ""
}
