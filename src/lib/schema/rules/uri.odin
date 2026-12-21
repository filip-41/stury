package rules

import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"

// RFC 3986 URI components returned by `uri_split` without character validation.
Uri :: struct {
	scheme, authority, path, query, fragment:           string,
	has_scheme, has_authority, has_query, has_fragment: bool,
}

@(private = "file") UB_BASE    :: u8(1 << 0) // RFC 3986 unreserved + sub-delims
@(private = "file") UB_COLON   :: u8(1 << 1)
@(private = "file") UB_AT      :: u8(1 << 2)
@(private = "file") UB_SLASH   :: u8(1 << 3)
@(private = "file") UB_QUEST   :: u8(1 << 4)
@(private = "file") UB_TPL_LIT :: u8(1 << 5) // RFC 6570 §2.1 ASCII literal (excluding '%' and '{')
@(private = "file") UB_VAR     :: u8(1 << 6) // RFC 6570 §2.3 varname ASCII byte
@(private = "file") UB_OP      :: u8(1 << 7) // RFC 6570 §2.2 non-reserved operator

@(private = "file", rodata)
URI_BYTE := [256]u8 {
	'0' ..= '9' = UB_BASE | UB_TPL_LIT | UB_VAR,
	'A' ..= 'Z' = UB_BASE | UB_TPL_LIT | UB_VAR,
	'a' ..= 'z' = UB_BASE | UB_TPL_LIT | UB_VAR,
	'_'         = UB_BASE | UB_TPL_LIT | UB_VAR,
	'.'         = UB_BASE | UB_TPL_LIT | UB_VAR | UB_OP,
	'!'         = UB_BASE | UB_TPL_LIT,
	'$'         = UB_BASE | UB_TPL_LIT,
	'('         = UB_BASE | UB_TPL_LIT,
	')'         = UB_BASE | UB_TPL_LIT,
	'*'         = UB_BASE | UB_TPL_LIT,
	','         = UB_BASE | UB_TPL_LIT,
	'-'         = UB_BASE | UB_TPL_LIT,
	'='         = UB_BASE | UB_TPL_LIT,
	'~'         = UB_BASE | UB_TPL_LIT,
	'&'         = UB_BASE | UB_TPL_LIT | UB_OP,
	'+'         = UB_BASE | UB_TPL_LIT | UB_OP,
	';'         = UB_BASE | UB_TPL_LIT | UB_OP,
	'\''        = UB_BASE | UB_TPL_LIT,
	':'         = UB_COLON | UB_TPL_LIT,
	'@'         = UB_AT | UB_TPL_LIT,
	'/'         = UB_SLASH | UB_TPL_LIT | UB_OP,
	'?'         = UB_QUEST | UB_TPL_LIT | UB_OP,
	'#'         = UB_TPL_LIT | UB_OP,
	'['         = UB_TPL_LIT,
	']'         = UB_TPL_LIT,
}

// Splits `s` into RFC 3986 Appendix B components without validating characters.
@(require_results)
uri_split :: proc "contextless" (s: string) -> (u: Uri) {
	rest := s
	if i := strings.index_byte(rest, '#'); i >= 0 { u.fragment, u.has_fragment, rest = rest[i + 1:], true, rest[:i] }
	if i := strings.index_byte(rest, '?'); i >= 0 { u.query, u.has_query, rest = rest[i + 1:], true, rest[:i] }
	for i in 0 ..< len(rest) {
		if rest[i] == '/' { break }
		if rest[i] == ':' {
			if i > 0 { u.scheme, u.has_scheme, rest = rest[:i], true, rest[i + 1:] }
			break
		}
	}
	if len(rest) >= 2 && rest[0] == '/' && rest[1] == '/' {
		end := strings.index_byte(rest[2:], '/')
		end = len(rest) if end < 0 else end + 2
		u.authority, u.has_authority, rest = rest[2:end], true, rest[end:]
	}
	u.path = rest
	return
}

// RFC 3987 §2.2 `ucschar`.
@(private = "file", require_results)
ucschar :: proc "contextless" (r: rune) -> bool {
	return r >= 0xA0 && r <= 0xD7FF || r >= 0xF900 && r <= 0xFDCF || r >= 0xFDF0 && r <= 0xFFEF || r >= 0x10000 && r <= 0xEFFFD && !(r >= 0xE0000 && r < 0xE1000) && (r & 0xFFFF) < 0xFFFE
}

// RFC 3987 §2.2 `iprivate` (allowed only in `iquery` and RFC 6570 literals).
@(private = "file", require_results)
iprivate :: proc "contextless" (r: rune) -> bool {
	return r >= 0xE000 && r <= 0xF8FF || r >= 0xF0000 && r <= 0xFFFFD || r >= 0x100000 && r <= 0x10FFFD
}

@(private = "file", require_results)
escape_at :: proc "contextless" (s: string, i: int) -> bool {
	if i + 2 >= len(s) { return false }
	_, ok := spell.hex_byte(s[i + 1], s[i + 2])
	return ok
}

@(private = "file", require_results)
uri_part_valid :: proc "contextless" (s: string, allow: u8, iri, private, allow_pct: bool) -> bool {
	mask := UB_BASE | allow
	for i := 0; i < len(s); {
		c := s[i]
		if URI_BYTE[c] & mask != 0 { i += 1; continue }
		if c == '%' {
			if !allow_pct || !escape_at(s, i) { return false }
			i += 3
			continue
		}
		if c < 0x80 || !iri { return false }
		r, n := utf8.decode_rune_in_string(s[i:])
		if !(ucschar(r) || private && iprivate(r)) { return false }
		i += n
	}
	return true
}

@(private = "file", require_results)
authority_valid :: proc "contextless" (a: string, iri: bool) -> bool {
	host, port := a, ""
	if at := strings.index_byte(a, '@'); at >= 0 {
		uri_part_valid(a[:at], UB_COLON, iri, false, true) or_return
		host = a[at + 1:]
	}
	if len(host) > 0 && host[0] == '[' {
		end := strings.index_byte(host, ']')
		if end < 0 { return false }
		inner := host[1:end]
		host, port = "", host[end + 1:]
		// RFC 3986 §3.2.2 `IPvFuture = "v" 1*HEXDIG "." 1*( unreserved / sub-delims / ":" )`.
		if inner != "" && (inner[0] | 0x20) == 'v' {
			v := inner[1:]
			dot := strings.index_byte(v, '.')
			if dot < 1 || !all_hex(v[:dot]) || dot + 1 == len(v) || !uri_part_valid(v[dot + 1:], UB_COLON, false, false, false) { return false }
		} else if _, ip6_ok := spell.parse_ip6(inner); !ip6_ok {
			return false
		}
		if port != "" && port[0] != ':' { return false }
		port = port[min(1, len(port)):]
	} else if colon := strings.index_byte(host, ':'); colon >= 0 {
		host, port = host[:colon], host[colon + 1:]
	}
	return digits(port) == len(port) && uri_part_valid(host, 0, iri, false, true)
}

// RFC 3986 / 3987 URI and IRI validator.
@(private, require_results)
uri_valid :: proc "contextless" (s: string, iri, relative: bool) -> bool {
	u := uri_split(s)
	if !relative && !u.has_scheme { return false }
	if u.has_scheme {
		for c, i in transmute([]u8)u.scheme {
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || i > 0 && (c >= '0' && c <= '9' || c == '+' || c == '-' || c == '.')) { return false }
		}
	} else if !u.has_authority {
		slash := strings.index_byte(u.path, '/')
		first := u.path[:slash] if slash >= 0 else u.path
		if strings.index_byte(first, ':') >= 0 { return false }
	}
	if u.has_authority && !authority_valid(u.authority, iri) { return false }
	return uri_part_valid(u.path, UB_COLON | UB_AT | UB_SLASH, iri, false, true) &&
		uri_part_valid(u.query, UB_COLON | UB_AT | UB_SLASH | UB_QUEST, iri, true, true) &&
		uri_part_valid(u.fragment, UB_COLON | UB_AT | UB_SLASH | UB_QUEST, iri, false, true)
}

// RFC 6570 §2.1 URI Template validator; ASCII literals exclude controls, SP, DEL, and `"<>\\^`|}`.
// Note: `'` (%x27) is intentionally permitted to match the JSON Schema Test Suite (`uri-template.json`),
// diverging from strict RFC 6570 §2.1 ABNF.
@(private, require_results)
template_valid :: proc "contextless" (s: string) -> bool {
	for i := 0; i < len(s); {
		c := s[i]
		if URI_BYTE[c] & UB_TPL_LIT != 0 { i += 1; continue }
		switch {
		case c == '{':
			end := strings.index_byte(s[i:], '}')
			if end < 0 || !expression_valid(s[i + 1:i + end]) { return false }
			i += end + 1
		case c >= 0x80:
			r, n := utf8.decode_rune_in_string(s[i:])
			if !ucschar(r) && !iprivate(r) { return false }
			i += n
		case c == '%':
			if !escape_at(s, i) { return false }
			i += 3
		case:
			return false
		}
	}
	return true
}

// RFC 6570 §2.2 expression; `op-reserve` operators (`=`, `,`, `!`, `@`, `|`) are intentionally refused.
@(private = "file", require_results)
expression_valid :: proc "contextless" (e: string) -> bool {
	list := e
	if list != "" && URI_BYTE[list[0]] & UB_OP != 0 { list = list[1:] }
	if list == "" { return false }
	for {
		comma := strings.index_byte(list, ',')
		spec := list if comma < 0 else list[:comma]
		varspec_valid(spec) or_return
		if comma < 0 { return true }
		list = list[comma + 1:]
	}
}

// RFC 6570 §2.3–2.4.1 varspec (`varname [ ":" max-length / "*" ]`).
@(private = "file", require_results)
varspec_valid :: proc "contextless" (v: string) -> bool {
	name := v
	if colon := strings.index_byte(v, ':'); colon >= 0 {
		name = v[:colon]
		p := v[colon + 1:]
		if len(p) == 0 || len(p) > 4 || p[0] < '1' || p[0] > '9' || digits(p) != len(p) { return false }
	} else if len(v) > 0 && v[len(v) - 1] == '*' {
		name = v[:len(v) - 1]
	}
	if name == "" || name[0] == '.' || name[len(name) - 1] == '.' { return false }
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		switch {
		case URI_BYTE[c] & UB_VAR != 0:
			if c == '.' && name[i - 1] == '.' { return false }
		case c == '%' && escape_at(name, i):
			i += 2
		case:
			return false
		}
	}
	return true
}
