package rules

import "core:mem"
import "stury:lib/base/regex"
import "stury:lib/base/spell"

// JSON Schema string formats validated by `format_valid`.
String_Format :: enum u8 {
	None, Date_Time, Date, Time, Duration, Email, Idn_Email, Hostname, Idn_Hostname,
	Ipv4, Ipv6, Uri, Uri_Reference, Iri, Iri_Reference, Uri_Template, Uuid,
	Json_Pointer, Relative_Json_Pointer, Regex,
	Local_Time, Local_Date_Time,
}

String_Formats :: bit_set[String_Format; u32]

@(rodata)
FORMAT_NAMES := [?]string {
	"date-time", "date", "time", "duration", "email", "idn-email", "hostname", "idn-hostname",
	"ipv4", "ipv6", "uri", "uri-reference", "iri", "iri-reference", "uri-template", "uuid",
	"json-pointer", "relative-json-pointer", "regex",
}

// Calendar-date regex body (Gregorian leap years, without `^`/`$` anchors), shared by `.Date` and DDL timestamps.
DATE_PATTERN_BODY :: `(?:\d{4}-(?:(?:0[13578]|1[02])-(?:0[1-9]|[12]\d|3[01])|(?:0[469]|11)-(?:0[1-9]|[12]\d|30)|02-(?:0[1-9]|1\d|2[0-8]))|(?:\d\d(?:0[48]|[2468][048]|[13579][26])|(?:[02468][048]|[13579][26])00)-02-29)`

// ECMA-262 regular expressions for the 7 regex-expressible formats, used when writing schemas.
@(rodata)
FORMAT_PATTERNS := #partial [String_Format]string {
	.Date                  = "^" + DATE_PATTERN_BODY + "$",
	.Duration              = `^P(?:\d+W|(?:\d+D|\d+M(?:\d+D)?|\d+Y(?:\d+M(?:\d+D)?)?)(?:T(?:\d+H(?:\d+M(?:\d+S)?)?|\d+M(?:\d+S)?|\d+S))?|T(?:\d+H(?:\d+M(?:\d+S)?)?|\d+M(?:\d+S)?|\d+S))$`,
	.Ipv6                  = `^(?:(?:(?:[\dA-Fa-f]{1,4}:){6}|::(?:[\dA-Fa-f]{1,4}:){5}|(?:[\dA-Fa-f]{1,4})?::(?:[\dA-Fa-f]{1,4}:){4}|(?:(?:[\dA-Fa-f]{1,4}:){0,1}[\dA-Fa-f]{1,4})?::(?:[\dA-Fa-f]{1,4}:){3}|(?:(?:[\dA-Fa-f]{1,4}:){0,2}[\dA-Fa-f]{1,4})?::(?:[\dA-Fa-f]{1,4}:){2}|(?:(?:[\dA-Fa-f]{1,4}:){0,3}[\dA-Fa-f]{1,4})?::[\dA-Fa-f]{1,4}:|(?:(?:[\dA-Fa-f]{1,4}:){0,4}[\dA-Fa-f]{1,4})?::)(?:[\dA-Fa-f]{1,4}:[\dA-Fa-f]{1,4}|(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d))|(?:(?:[\dA-Fa-f]{1,4}:){0,5}[\dA-Fa-f]{1,4})?::[\dA-Fa-f]{1,4}|(?:(?:[\dA-Fa-f]{1,4}:){0,6}[\dA-Fa-f]{1,4})?::)$`,
	.Ipv4                  = `^(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)$`,
	.Uuid                  = `^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`,
	.Json_Pointer          = `^(?:/(?:[^~/]|~[01])*)*$`,
	.Relative_Json_Pointer = `^(?:0|[1-9]\d*)(?:[+-](?:0|[1-9]\d*))?(?:#|(?:/(?:[^~/]|~[01])*)*)$`,
}

// Maps a JSON Schema `format` keyword string to its `String_Format`, or `.None` if unknown.
@(require_results)
format_of :: proc "contextless" (name: string) -> String_Format {
	if name == "" { return .None }
	switch name {
	case "date-time":             return .Date_Time
	case "date":                  return .Date
	case "time":                  return .Time
	case "duration":              return .Duration
	case "email":                 return .Email
	case "idn-email":             return .Idn_Email
	case "hostname":              return .Hostname
	case "idn-hostname":          return .Idn_Hostname
	case "ipv4":                  return .Ipv4
	case "ipv6":                  return .Ipv6
	case "uri":                   return .Uri
	case "uri-reference":         return .Uri_Reference
	case "iri":                   return .Iri
	case "iri-reference":         return .Iri_Reference
	case "uri-template":          return .Uri_Template
	case "uuid":                  return .Uuid
	case "json-pointer":          return .Json_Pointer
	case "relative-json-pointer": return .Relative_Json_Pointer
	case "regex":                 return .Regex
	case "local-time":            return .Local_Time
	case "local-date-time":       return .Local_Date_Time
	}
	return .None
}

// Validates `s` against `fmt`. `scratch` is used only for `.Regex`; all other formats allocate nothing.
@(require_results)
format_valid :: proc(fmt: String_Format, s: string, scratch := context.allocator) -> bool {
	ok, _ := format_valid_ex(fmt, s, scratch)
	return ok
}

// Validates `s` against `fmt`, distinguishing allocator failure (`oom`) on `.Regex` from invalid syntax.
@(private, require_results)
format_valid_ex :: proc(fmt: String_Format, s: string, scratch := context.allocator) -> (ok, oom: bool) {
	switch fmt {
	case .None:                  return true, false
	case .Date_Time:             return spell.is_date_time(s), false
	case .Date:                  return spell.is_full_date(s), false
	case .Time:                  return spell.is_full_time(s), false
	case .Duration:              return duration_valid(s), false
	case .Email:                 return mailbox_valid(s, false), false
	case .Idn_Email:             return mailbox_valid(s, true), false
	case .Hostname:              return domain_valid(s, false), false
	case .Idn_Hostname:          return domain_valid(s, true), false
	case .Ipv4:                  return ipv4_valid(s), false
	case .Ipv6:                  return ipv6_valid(s), false
	case .Uri:                   return uri_valid(s, false, false), false
	case .Uri_Reference:         return uri_valid(s, false, true), false
	case .Iri:                   return uri_valid(s, true, false), false
	case .Iri_Reference:         return uri_valid(s, true, true), false
	case .Uri_Template:          return template_valid(s), false
	case .Uuid:                  return uuid_valid(s), false
	case .Json_Pointer:          return pointer_valid(s), false
	case .Relative_Json_Pointer: return relative_pointer_valid(s), false
	case .Regex:
		return regex_format_valid(s, scratch)
	case .Local_Time:
		return spell.classify_toml_datetime(s) == .Local_Time, false
	case .Local_Date_Time:
		k := spell.classify_toml_datetime(s)
		return k == .Local_Datetime || k == .Datetime, false
	}
	return false, false
}

// Validates an ECMA-262 regex pattern without keeping `regex.refusal`'s 4 KiB stack frame inside `format_valid_ex`.
// Any syntax error message is discarded into a tiny stack arena so `scratch` is never hit for unused messages.
@(private = "file", require_results)
regex_format_valid :: #force_no_inline proc(s: string, scratch: mem.Allocator) -> (ok, oom: bool) {
	msg_buf: [256]u8 = ---
	msg_arena: mem.Arena
	mem.arena_init(&msg_arena, msg_buf[:])
	err := regex.refusal(s, .Ecma, {}, mem.arena_allocator(&msg_arena), scratch)
	return err.kind == .None, err.kind == .Memory
}

@(private, require_results)
digits :: proc "contextless" (s: string) -> int {
	n := 0
	for n < len(s) && s[n] >= '0' && s[n] <= '9' { n += 1 }
	return n
}

@(private, require_results)
all_hex :: proc "contextless" (s: string) -> bool {
	for c in transmute([]u8)s { if spell.HEX_NIBBLE[c] > 15 { return false } }
	return s != ""
}

// RFC 3339 Appendix A duration: contiguous units only (no skipped units, fractional values, or signs).
@(private = "file", require_results)
duration_valid :: proc "contextless" (s: string) -> bool {
	if len(s) < 3 || s[0] != 'P' { return false }
	r := s[1:]
	if r[len(r) - 1] == 'W' { return digits(r) == len(r) - 1 }
	date, time := duration_units(&r, "YMD"), false
	if len(r) > 0 && r[0] == 'T' {
		r = r[1:]
		if time = duration_units(&r, "HMS"); !time { return false }
	}
	return r == "" && (date || time)
}

@(private = "file", require_results)
duration_units :: proc "contextless" (r: ^string, order: string) -> bool {
	take :: proc "contextless" (r: ^string, unit: u8) -> bool {
		t := r^
		n := digits(t)
		if n == 0 || n == len(t) || t[n] != unit { return false }
		r^ = t[n + 1:]
		return true
	}
	for i in 0 ..< len(order) {
		if take(r, order[i]) {
			for j in i + 1 ..< len(order) { take(r, order[j]) or_break }
			return true
		}
	}
	return false
}

// RFC 2673 §3.2 dotted-quad IPv4 address (`7..=15` bytes, no leading zeros).
@(private, require_results)
ipv4_valid :: proc "contextless" (s: string) -> bool {
	if len(s) < 7 || len(s) > 15 { return false }
	i := 0
	for part in 0 ..< 4 {
		if part > 0 {
			if i >= len(s) || s[i] != '.' { return false }
			i += 1
		}
		start := i
		val := 0
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			val = val * 10 + int(s[i] - '0')
			i += 1
			if i - start > 3 || val > 255 { return false }
		}
		if i == start || (i - start > 1 && s[start] == '0') { return false }
	}
	return i == len(s)
}

// RFC 4291 §2.2 IPv6 address (`2..=45` bytes, no zone IDs).
@(private, require_results)
ipv6_valid :: proc "contextless" (s: string) -> bool {
	if len(s) < 2 || len(s) > 45 { return false }
	groups := 0
	has_gap := false
	i := 0
	if s[0] == ':' {
		if s[1] != ':' { return false }
		has_gap = true
		i = 2
		if i == len(s) { return true }
	}
	for i < len(s) {
		if groups == 8 { return false }
		start := i
		for i < len(s) && spell.HEX_NIBBLE[s[i]] < 16 { i += 1 }
		if i < len(s) && s[i] == '.' {
			if !ipv4_valid(s[start:]) { return false }
			groups += 2
			break
		}
		if i == start || i - start > 4 { return false }
		groups += 1
		if i == len(s) { break }
		if s[i] != ':' { return false }
		i += 1
		if i == len(s) { return false }
		if s[i] == ':' {
			if has_gap { return false }
			has_gap = true
			i += 1
			if i == len(s) { break }
		}
	}
	return groups <= 7 if has_gap else groups == 8
}

// RFC 4122 / 9562 syntax-only UUID (`8-4-4-4-12` ASCII hex).
@(private = "file", require_results)
uuid_valid :: proc "contextless" (s: string) -> bool {
	if len(s) != 36 || s[8] != '-' || s[13] != '-' || s[18] != '-' || s[23] != '-' { return false }
	return all_hex(s[0:8]) && all_hex(s[9:13]) && all_hex(s[14:18]) && all_hex(s[19:23]) && all_hex(s[24:36])
}

// RFC 6901 JSON Pointer (`""` or leading `'/'`, only `~0` and `~1` escapes).
@(private = "file", require_results)
pointer_valid :: proc "contextless" (s: string) -> bool {
	if s != "" && s[0] != '/' { return false }
	for i in 0 ..< len(s) {
		if s[i] == '~' && (i + 1 == len(s) || s[i + 1] != '0' && s[i + 1] != '1') { return false }
	}
	return true
}

// `draft-bhutton-relative-json-pointer-00` with optional `[+-]<non-negative-integer>` index manipulation.
@(private = "file", require_results)
relative_pointer_valid :: proc "contextless" (s: string) -> bool {
	number :: proc "contextless" (s: string) -> (n: int, ok: bool) {
		n = digits(s)
		return n, n > 0 && (n == 1 || s[0] != '0')
	}
	n := number(s) or_return
	rest := s[n:]
	if rest != "" && (rest[0] == '+' || rest[0] == '-') {
		n = number(rest[1:]) or_return
		rest = rest[n + 1:]
	}
	return rest == "#" || pointer_valid(rest)
}
