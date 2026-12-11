// RFC 3986 reference resolution and normalization for `$id` and `$ref`, percent-decoding, and anchor names.
package schema

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/schema/rules"

// Returns the URI scheme and whether `uri` has an explicit RFC 3986 scheme.
@(require_results)
uri_scheme :: proc(uri: string) -> (scheme: string, has_scheme: bool) {
	u := rules.uri_split(uri)
	return u.scheme, u.has_scheme
}

// The reference `ref` resolved against `base`, normalized so equal URIs compare equal as strings: lower-case scheme and
// host, upper-case percent escapes, unreserved bytes unescaped and dot segments removed.
@(require_results)
uri_resolve :: proc(base, ref: string, allocator := context.allocator) -> string {
	tmp_path: string
	defer delete(tmp_path, allocator)
	return normalized(merged(rules.uri_split(base), rules.uri_split(ref), &tmp_path, allocator), allocator)
}

// RFC 3986 section 5.2.2. A merged path is allocated in `tmp_path`, which the caller frees.
@(private = "file")
merged :: proc(b, r: rules.Uri, tmp_path: ^string, allocator: runtime.Allocator) -> (t: rules.Uri) {
	t = r
	if r.has_scheme { return }
	t.scheme, t.has_scheme = b.scheme, b.has_scheme
	if r.has_authority { return }
	t.authority, t.has_authority = b.authority, b.has_authority
	switch {
	case r.path == "":
		t.path = b.path
		if !r.has_query { t.query, t.has_query = b.query, b.has_query }
	case r.path[0] == '/':
	case b.has_authority && b.path == "":
		tmp_path^ = strings.concatenate({"/", r.path}, allocator)
		t.path = tmp_path^
	case:
		tmp_path^ = strings.concatenate({b.path[:strings.last_index_byte(b.path, '/') + 1], r.path}, allocator)
		t.path = tmp_path^
	}
	return
}

@(private = "file")
normalized :: proc(t: rules.Uri, allocator: runtime.Allocator) -> string {
	scheme, scheme_owned := lowered(t.scheme, allocator)
	defer if scheme_owned { delete(scheme, allocator) }

	authority, auth_owned := normal_escapes(t.authority, allocator)
	defer if auth_owned { delete(authority, allocator) }
	host_idx := strings.last_index_byte(authority, '@') + 1
	host, host_owned := lowered(authority[host_idx:], allocator)
	defer if host_owned { delete(host, allocator) }

	norm_path, norm_path_owned := normal_escapes(t.path, allocator)
	defer if norm_path_owned { delete(norm_path, allocator) }
	clean_path, clean_path_owned := remove_dots(norm_path, allocator)
	defer if clean_path_owned { delete(clean_path, allocator) }

	norm_query, norm_query_owned := normal_escapes(t.query, allocator)
	defer if norm_query_owned { delete(norm_query, allocator) }
	norm_frag, norm_frag_owned := normal_escapes(t.fragment, allocator)
	defer if norm_frag_owned { delete(norm_frag, allocator) }

	return strings.concatenate({
		scheme, ":" if t.has_scheme else "", "//" if t.has_authority else "",
		authority[:host_idx], host, clean_path,
		"?" if t.has_query else "", norm_query, "#" if t.has_fragment else "", norm_frag,
	}, allocator)
}

// `s` in lower case outside percent escapes, which keep their upper-case hex digits, and whether it was copied.
@(private = "file")
lowered :: proc(s: string, allocator: runtime.Allocator) -> (string, bool) {
	needs := false
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' { i += 2 } else if 'A' <= s[i] && s[i] <= 'Z' { needs = true; break }
	}
	if !needs { return s, false }
	out, err := make([]u8, len(s), allocator)
	if err != nil { return s, false }
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' {
			for j in i ..< min(i + 3, len(s)) { out[j] = s[j] }
			i += 2
		} else {
			out[i] = s[i] + 32 if 'A' <= s[i] && s[i] <= 'Z' else s[i]
		}
	}
	return string(out), true
}

@(private = "file")
normal_escapes :: proc(part: string, allocator: runtime.Allocator) -> (string, bool) {
	if strings.index_byte(part, '%') < 0 { return part, false }
	out := make([dynamic]u8, 0, len(part), allocator)
	for i := 0; i < len(part); i += 1 {
		b, ok := u8(0), false
		if part[i] == '%' && i + 2 < len(part) { b, ok = hex_byte(part[i + 1:i + 3]) }
		if !ok { append(&out, part[i]); continue }
		if ('A' <= b && b <= 'Z') || ('a' <= b && b <= 'z') || ('0' <= b && b <= '9') || b == '-' || b == '.' || b == '_' || b == '~' {
			append(&out, b)
		} else {
			c1, c2 := part[i + 1], part[i + 2]
			append(&out, '%', c1 - 32 if 'a' <= c1 && c1 <= 'f' else c1, c2 - 32 if 'a' <= c2 && c2 <= 'f' else c2)
		}
		i += 2
	}
	return string(out[:]), true
}

// The byte two hex digits spell. `digits` has two bytes.
@(private = "file")
hex_byte :: proc "contextless" (digits: string) -> (u8, bool) {
	hi, lo := spell.HEX_NIBBLE[digits[0]], spell.HEX_NIBBLE[digits[1]]
	return hi << 4 | lo, (hi | lo) & 0xf0 == 0
}

// RFC 3986 section 5.2.4.
@(private = "file")
remove_dots :: proc(path: string, allocator: runtime.Allocator) -> (string, bool) {
	if strings.index_byte(path, '.') < 0 { return path, false }
	abs := len(path) > 0 && path[0] == '/'
	out := make([dynamic]u8, 0, len(path), allocator)
	for rest := path; rest != ""; {
		switch {
		case strings.has_prefix(rest, "../"): rest = rest[3:]
		case strings.has_prefix(rest, "./"), strings.has_prefix(rest, "/./"): rest = rest[2:]
		case rest == "/." || rest == "." || rest == "..": rest = "/" if rest == "/." else ""
		case strings.has_prefix(rest, "/../") || rest == "/..":
			rest = "/" if rest == "/.." else rest[3:]
			resize(&out, max(strings.last_index_byte(string(out[:]), '/'), 0))
			if !abs && len(out) == 0 && len(rest) > 0 && rest[0] == '/' {
				rest = rest[1:]
			}
		case:
			end := strings.index_byte(rest[1:], '/')
			end = len(rest) if end < 0 else end + 1
			append(&out, rest[:end])
			rest = rest[end:]
		}
	}
	return string(out[:]), true
}

// The text of a URI fragment with its percent escapes decoded, whether it had any, and whether they were all valid.
@(private)
percent_decode :: proc(s: string, allocator: runtime.Allocator) -> (string, bool, bool) {
	if strings.index_byte(s, '%') < 0 { return s, false, true }
	out := make([dynamic]u8, 0, len(s), allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] != '%' { append(&out, s[i]); continue }
		if i + 2 >= len(s) { delete(out); return "", false, false }
		b, ok := hex_byte(s[i + 1:i + 3])
		if !ok { delete(out); return "", false, false }
		append(&out, b)
		i += 2
	}
	return string(out[:]), true, true
}

// Whether `s` is a plain name for `$anchor` or a `#name` `$id` under `draft`. The drafts up to 2019-09 take a letter
// first and allow colons, 2020-12 takes a letter or underscore first and no colon.
@(private)
is_anchor :: proc "contextless" (s: string, draft: Draft) -> bool {
	for c, i in transmute([]u8)s {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z':
		case '_': if draft <= .D2019_09 && i == 0 { return false }
		case '0' ..= '9', '-', '.': if i == 0 { return false }
		case ':': if draft > .D2019_09 { return false }
			if i == 0 { return false }
		case: return false
		}
	}
	return s != ""
}
