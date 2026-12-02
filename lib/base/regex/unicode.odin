package regex

// Oniguruma's Unicode character types under UTF-8 (`\w`, `\d`, `\s`, POSIX brackets, and `\p{...}`) and
// ECMA-262 Unicode properties, backed by the generated tables in unicode_tables.odin.

import "core:strings"

// Whether `r` has the Unicode property `name`, spelled as Oniguruma spells `\p{name}`: a general category, a script,
// or a binary property. Case, spaces, `_`, and `-` are ignored. An unknown name matches no rune. Each call searches the
// names: a caller that tests many runes uses `in_property_table`.
@(require_results)
in_property :: proc "contextless" (name: string, r: rune) -> bool {
	it, ok := named_prop(name)
	return ok && in_table(int(it.table), r)
}

// The tables of the properties other packages test per rune, for `in_property_table`. A test checks each against its name.
PROPERTY_HAN :: 96
PROPERTY_HIRAGANA :: 103
PROPERTY_KATAKANA :: 459
PROPERTY_GREEK :: 92
PROPERTY_HEBREW :: 101
PROPERTY_MARK :: 47

// `in_property` for a property named by one of the `PROPERTY_*` constants, which skips the search for its name.
@(require_results)
in_property_table :: proc "contextless" (table: int, r: rune) -> bool {
	return in_table(table, r)
}

// A character type: a property table, or every character outside it.
@(private)
Prop_Item :: struct {
	table: u16,
	neg:   bool,
}

// Two types derived from a stored one: \w in a class, Oniguruma's POSIX word, which lacks the digits ²³¹ and
// fractions ¼½¾, and the grapheme break class Extend, Grapheme_Extend with the emoji modifiers.
@(private)
TABLE_CLASS_WORD :: 0xFFFE
@(private)
TABLE_GCB_EXTEND :: 0xFFFF

// Reports whether `r` belongs to generated property table `table` (or one of the derived `TABLE_*` constants).
// `table` must be a valid index into `PROPERTY_TABLES`.
@(private, require_results)
in_table :: #force_inline proc "contextless" (table: int, r: rune) -> bool {
	if u32(r) > 0x10FFFF {
		return false
	}
	t := table
	switch t {
	case TABLE_CLASS_WORD:
		switch r {
		case 0xB2, 0xB3, 0xB9, 0xBC ..= 0xBE:
			return false
		}
		t = TABLE_WORD
	case TABLE_GCB_EXTEND:
		if r >= 0x1F3FB && r <= 0x1F3FF {
			return true
		}
		t = TABLE_GRAPHEME_EXTEND
	}
	ranges := PROPERTY_RANGES[PROPERTY_TABLES[t]:PROPERTY_TABLES[t + 1]]
	if len(ranges) == 0 {
		return false
	}
	// The last range starting at or below r, found without a branch per step. `base + n <= len(ranges)` holds as an
	// invariant, and `0x10FFFF << 11 | 0x7FF` fits in u32.
	SPAN :: 1 << RANGE_SPAN_BITS - 1
	key := u32(r) << RANGE_SPAN_BITS | SPAN
	base := 0
	#no_bounds_check for n := len(ranges); n > 1; {
		half := n >> 1
		base = base + half if ranges[base + half] <= key else base
		n -= half
	}
	#no_bounds_check e := ranges[base]
	return e <= key && u32(r) - (e >> RANGE_SPAN_BITS) <= e & SPAN
}

// \w, which \b reads too.
@(private, require_results)
is_word :: proc "contextless" (r: rune) -> bool {
	if r < 0x80 {
		return ((r | 0x20) >= 'a' && (r | 0x20) <= 'z') || (r >= '0' && r <= '9') || r == '_'
	}
	return in_table(TABLE_WORD, r)
}

@(private = "file", require_results)
next_nul :: #force_inline proc "contextless" (rest: ^string) -> (entry: string, ok: bool) {
	if len(rest^) == 0 {
		return "", false
	}
	if i := strings.index_byte(rest^, 0); i >= 0 {
		entry, rest^ = rest^[:i], rest^[i + 1:]
	} else {
		entry, rest^ = rest^, ""
	}
	return entry, true
}

// `\p{name}`'s type: a name compared as Oniguruma compares them, without case, spaces, `_` or `-`.
// `PROPERTY_NAMES` has one NUL-terminated entry per slot of `PROPERTY_NAME_TABLES` (generated together).
@(private, require_results)
named_prop :: proc "contextless" (name: string) -> (it: Prop_Item, ok: bool) {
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
	for each in next_nul(&names) {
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
ecma_prop :: proc "contextless" (name: string) -> (it: Prop_Item, ok: bool) {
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
	for each in next_nul(&names) {
		at := strings.index_byte(each, '=')
		if each[at + 1:] == value && (each[:max(at, 0)] == kind || kind == "" && each[:max(at, 0)] == "gc") {
			return {table = ECMA_NAME_TABLES[k]}, true
		}
		k += 1
	}
	return
}

// A group name ECMA takes: an identifier, of ID_Start, `$` and `_`, then ID_Continue, `$`, ZWNJ and ZWJ.
@(private, require_results)
ecma_identifier :: proc "contextless" (name: string) -> bool {
	start, _ := ecma_prop("ID_Start")
	part, _ := ecma_prop("ID_Continue")
	for r, i in name {
		if r == '$' || r == '_' || (i > 0 && (r == 0x200C || r == 0x200D)) {
			continue
		}
		if !in_table(int(start.table if i == 0 else part.table), r) {
			return false
		}
	}
	return name != ""
}
