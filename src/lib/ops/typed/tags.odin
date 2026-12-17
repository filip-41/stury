package typed

import "base:runtime"

// Struct-member tag lookup, flag parsing, and Odin-name case renaming shared across formats and `lib/schema/model`.

// The tag key every format reads where a member has no tag under the format's own.
@(private = "file")
SHARED_TAG :: "stury"

// Parsed struct-member tag metadata without allocation (escaped names keep raw `head` with `escaped = true`).
@(private)
Tag_Info :: struct {
	head:       string,
	refused:    string,
	found:      bool,
	skip:       bool,
	escaped:    bool,
	required:   bool,
	omit_empty: bool,
	omit_unset: bool,
	unknown:    bool,
	secret:     bool,
	from_stury: bool,
}

@(private)
is_skip_tag :: proc "contextless" (tag_key, tag: string) -> bool {
	value, found := tag_value(tag, tag_key)
	return found && value == "-"
}

// Looks up `tag_key` in struct tag `tag`, falling back to `"stury"` when `tag_key` is absent.
@(require_results)
tag_value :: proc "contextless" (tag, tag_key: string) -> (value: string, found: bool) {
	if value, found = tag_lookup(tag, tag_key); !found && tag_key != SHARED_TAG {
		value, found = tag_lookup(tag, SHARED_TAG)
	}
	return
}

// Parses a member tag under `tag_key` (falling back to `"stury"`): `"-"` sets `skip`, otherwise splits
// `head,flag,...` (honoring `\` escapes in `head`) and trims ASCII whitespace around flags.
// When `allow_model_flags` is true, also recognizes `"unknown"` and `"secret"`.
// Records the first unrecognized flag in `info.refused` and returns `ok = info.refused == ""`.
@(require_results)
tag_parse :: proc "contextless" (tag, tag_key: string, allow_model_flags := false) -> (info: Tag_Info, ok: bool) {
	value, found := tag_lookup(tag, tag_key)
	from_stury := tag_key == SHARED_TAG
	if !found && !from_stury {
		value, found = tag_lookup(tag, SHARED_TAG)
		from_stury = found
	}
	if !found {
		return {}, true
	}
	if value == "-" {
		return {found = true, skip = true, from_stury = from_stury}, true
	}
	info.found = true
	info.from_stury = from_stury
	i := 0
	for ; i < len(value) && value[i] != ','; i += 1 {
		if value[i] == '\\' && i + 1 < len(value) {
			info.escaped = true
			i += 1
		}
	}
	info.head = value[:i]
	flags := value[min(i + 1, len(value)):]
	for len(flags) > 0 {
		k := 0
		for k < len(flags) && flags[k] != ',' {
			k += 1
		}
		lo, hi := 0, k
		for lo < hi && (flags[lo] == ' ' || flags[lo] == '\t' || flags[lo] == '\r' || flags[lo] == '\n') {
			lo += 1
		}
		for hi > lo && (flags[hi - 1] == ' ' || flags[hi - 1] == '\t' || flags[hi - 1] == '\r' || flags[hi - 1] == '\n') {
			hi -= 1
		}
		flag := flags[lo:hi]
		switch flag {
		case "":
		case "omitempty":
			info.omit_empty = true
		case "omitunset":
			info.omit_unset = true
		case "required":
			info.required = true
		case "unknown":
			if allow_model_flags {
				info.unknown = true
			} else if info.refused == "" {
				info.refused = flag
			}
		case "secret":
			if allow_model_flags {
				info.secret = true
			} else if info.refused == "" {
				info.refused = flag
			}
		case:
			if info.refused == "" {
				info.refused = flag
			}
		}
		flags = flags[min(k + 1, len(flags)):]
	}
	return info, info.refused == ""
}

// The value of key `key` in the struct tag `tag`, written `key:"value"`, with a backslash escaping the byte after it.
tag_lookup :: proc "contextless" (tag, key: string) -> (string, bool) {
	t := tag
	for len(t) > 0 {
		i := 0
		for i < len(t) && t[i] <= ' ' {
			i += 1
		}
		t = t[i:]
		k := 0
		for k < len(t) && t[k] > ' ' && t[k] != ':' && t[k] != '"' {
			k += 1
		}
		if k == 0 || k + 1 >= len(t) || t[k] != ':' || t[k + 1] != '"' {
			return "", false
		}
		name := t[:k]
		t = t[k + 2:]
		e := 0
		for e < len(t) && t[e] != '"' {
			if t[e] == '\\' {
				e += 1
			}
			e += 1
		}
		if e >= len(t) {
			return "", false
		}
		if name == key {
			return t[:e], true
		}
		t = t[e + 1:]
	}
	return "", false
}

// Appends `name` to `out` spelled according to `style`. A name splits into words at each `_` and before each uppercase
// letter that follows a lowercase one.
rename_member :: proc(out: ^[dynamic]u8, name: string, style: Rename) -> runtime.Allocator_Error {
	if style == .None {
		_, err := append(out, ..transmute([]u8)name)
		return err
	}
	first := true
	upper_next := false
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		if c == '_' {
			upper_next = !first
			if style == .Kebab || style == .Snake || style == .Screaming {
				if !first {
					append(out, u8('-') if style == .Kebab else u8('_')) or_return
				}
				upper_next = false
			}
			continue
		}
		word_start := i > 0 && is_upper(c) && is_lower(name[i - 1])
		if word_start {
			switch style {
			case .Kebab:
				append(out, u8('-')) or_return
			case .Snake, .Screaming:
				append(out, u8('_')) or_return
			case .Camel, .Pascal:
				upper_next = true
			case .None:
			}
		}
		switch style {
		case .Camel:
			c = to_upper(c) if upper_next else to_lower(c)
		case .Pascal:
			c = to_upper(c) if upper_next || first else to_lower(c)
		case .Kebab, .Snake:
			c = to_lower(c)
		case .Screaming:
			c = to_upper(c)
		case .None:
		}
		append(out, c) or_return
		first, upper_next = false, false
	}
	return nil
}

@(private = "file")
is_upper :: #force_inline proc "contextless" (c: u8) -> bool {return c >= 'A' && c <= 'Z'}
@(private = "file")
is_lower :: #force_inline proc "contextless" (c: u8) -> bool {return c >= 'a' && c <= 'z'}
@(private = "file")
to_upper :: #force_inline proc "contextless" (c: u8) -> u8 {return c - 32 if is_lower(c) else c}
@(private = "file")
to_lower :: #force_inline proc "contextless" (c: u8) -> u8 {return c + 32 if is_upper(c) else c}
