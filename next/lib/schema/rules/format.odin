package rules

import "core:mem"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"

// JSON Schema string formats validated by `format_valid`.
String_Format :: enum u8 {
	None, Date_Time, Date, Time, Duration, Email, Idn_Email, Hostname, Idn_Hostname,
	Ipv4, Ipv6, Uri, Uri_Reference, Iri, Iri_Reference, Uri_Template, Uuid,
	Json_Pointer, Relative_Json_Pointer, Regex,
}

// ECMA-262 regular expressions for the 7 regex-expressible formats, used when writing schemas.
@(rodata)
FORMAT_PATTERNS := #partial [String_Format]string {
	.Date                  = `^(?:\d{4}-(?:(?:0[13578]|1[02])-(?:0[1-9]|[12]\d|3[01])|(?:0[469]|11)-(?:0[1-9]|[12]\d|30)|02-(?:0[1-9]|1\d|2[0-8]))|(?:\d\d(?:0[48]|[2468][048]|[13579][26])|(?:[02468][048]|[13579][26])00)-02-29)$`,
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
		// `regex.refusal` clones `err.message` from its first allocator, except on OOM where it
		// may return the static literal `MEMORY_OUT.message`. Track allocations so we never leak
		// on partial OOM and never free the static literal.
		Msg_Alloc :: struct {
			inner: mem.Allocator,
			ptr:   rawptr,
		}
		msg_proc :: proc(
			data: rawptr,
			mode: mem.Allocator_Mode,
			size, align: int,
			old: rawptr,
			old_size: int,
			loc := #caller_location,
		) -> (
			[]u8,
			mem.Allocator_Error,
		) {
			m := (^Msg_Alloc)(data)
			if m.inner.procedure == nil { return nil, .Out_Of_Memory }
			res, aerr := m.inner.procedure(m.inner.data, mode, size, align, old, old_size, loc)
			if aerr == nil && len(res) > 0 { m.ptr = raw_data(res) }
			return res, aerr
		}
		msg := Msg_Alloc{inner = scratch}
		err := regex.refusal(s, .Ecma, {}, mem.Allocator{msg_proc, &msg}, scratch)
		if msg.ptr != nil && raw_data(err.message) == msg.ptr { delete(err.message, scratch) }
		return err.kind == .None, err.kind == .Memory
	}
	return false, false
}

@(private, require_results)
digits :: proc "contextless" (s: string) -> int {
	n := 0
	for n < len(s) && s[n] >= '0' && s[n] <= '9' { n += 1 }
	return n
}

@(private, require_results)
decimal_u64 :: proc "contextless" (s: string) -> (u64, bool) {
	if len(s) == 0 { return 0, false }
	n: u64
	for c in transmute([]u8)s {
		if c < '0' || c > '9' { return 0, false }
		n = n * 10 + u64(c - '0')
		if n > 1 << 40 { return 0, false }
	}
	return n, true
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
ipv6_valid :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > 45 { return false }
	groups :: proc(part: string, last: bool) -> (n: int, ok: bool) {
		for rest := part; rest != ""; {
			item := rest
			if cut := strings.index_byte(rest, ':'); cut >= 0 {
				item, rest = rest[:cut], rest[cut + 1:]
				if rest == "" { return 0, false }
			} else {
				rest = ""
			}
			switch {
			case last && rest == "" && strings.index_byte(item, '.') >= 0:
				ipv4_valid(item) or_return
				n += 2
			case len(item) > 4 || !all_hex(item):
				return 0, false
			case:
				n += 1
			}
		}
		return n, true
	}
	gap := strings.index(s, "::")
	if gap < 0 { n, ok := groups(s, true); return ok && n == 8 }
	tail := s[gap + 2:]
	if strings.has_prefix(tail, ":") || strings.contains(tail, "::") { return false }
	head, head_ok := groups(s[:gap], false)
	rest, rest_ok := groups(tail, true)
	return head_ok && rest_ok && head + rest <= 7
}

// RFC 4122 / 9562 syntax-only UUID (`8-4-4-4-12` ASCII hex).
@(private = "file", require_results)
uuid_valid :: proc "contextless" (s: string) -> bool {
	if len(s) != 36 { return false }
	for c, i in transmute([]u8)s {
		switch i {
		case 8, 13, 18, 23: if c != '-' { return false }
		case:               if spell.HEX_NIBBLE[c] > 15 { return false }
		}
	}
	return true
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
