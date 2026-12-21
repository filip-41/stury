package query

import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"

// Texts that hold structure: URLs, query strings, logfmt lines, and JSON Pointers.

@(private = "file", require_results)
put_text :: proc(h: ^Heap, o: ^Value, key: string, s: Maybe(string)) -> Status {
	x := NULL
	if txt, ok := s.?; ok {
		x = text_value(h, txt) or_return
	}
	return object_put(h, o, text_borrowed(key), x)
}

// Caller invariant: limit <= (max(i64) - 9) / 10 so n * 10 + d cannot overflow.
@(private)
decimal_below :: proc "contextless" (s: string, limit: i64) -> (n: i64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + i64(c - '0')
		if n >= limit {
			return 0, false
		}
	}
	return n, true
}

@(require_results)
parse_url :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	url := text_of(v)
	for c in transmute([]u8)url {
		if c <= ' ' || c == 0x7F {
			return NULL, fail(h, .Parse, .Url, v, detail = "is not a URL: it holds a space or a control character")
		}
	}
	rest := url
	fragment, qry, scheme, user, host: Maybe(string)
	port := i64(-1)
	if i := strings.index_byte(rest, '#'); i >= 0 { fragment, rest = rest[i + 1:], rest[:i] }
	if i := strings.index_byte(rest, '?'); i >= 0 { qry, rest = rest[i + 1:], rest[:i] }
	if i := strings.index_any(rest, ":/"); i > 0 && rest[i] == ':' && is_url_scheme(rest[:i]) {
		scheme, rest = rest[:i], rest[i + 1:]
	}
	if strings.has_prefix(rest, "//") {
		end := strings.index_byte(rest[2:], '/')
		end = len(rest) if end < 0 else end + 2
		authority := rest[2:end]
		rest = rest[end:]
		if at := strings.last_index_byte(authority, '@'); at >= 0 {
			user, authority = authority[:at], authority[at + 1:]
		}
		port_text := ""
		if strings.has_prefix(authority, "[") {
			close := strings.index_byte(authority, ']')
			after := authority[close + 1:] if close >= 0 else "?"
			if close < 0 || (after != "" && after[0] != ':') {
				return NULL, fail(h, .Parse, .Url, v, detail = "is not a URL: its host is a bad IP literal")
			}
			host, port_text = authority[1:close], after[1:] if after != "" else ""
		} else if colon := strings.last_index_byte(authority, ':'); colon >= 0 {
			host, port_text = authority[:colon], authority[colon + 1:]
		} else {
			host = authority
		}
		if port_text != "" {
			n, ok := decimal_below(port_text, 65536)
			if !ok {
				return NULL, fail(h, .Parse, .Url, v, detail = "is not a URL: its port is not a number up to 65535")
			}
			port = n
		}
	}
	out := make_object(h, 7) or_return
	defer if status != .Ok { release(h, out) }
	put_text(h, &out, "scheme", scheme) or_return
	put_text(h, &out, "user", user) or_return
	put_text(h, &out, "host", host) or_return
	object_put(h, &out, text_borrowed("port"), int_value(port) if port >= 0 else NULL) or_return
	put_text(h, &out, "path", rest) or_return
	put_text(h, &out, "query", qry) or_return
	put_text(h, &out, "fragment", fragment) or_return
	return out, .Ok
}

@(private = "file")
is_url_scheme :: proc "contextless" (s: string) -> bool {
	for c, i in transmute([]u8)s {
		alpha := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
		if !alpha && (i == 0 || !(c >= '0' && c <= '9' || c == '+' || c == '-' || c == '.')) {
			return false
		}
	}
	return true
}

@(require_results)
parse_query_string :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	rest := strings.trim_prefix(text_of(v), "?")
	out := make_object(h, 0) or_return
	defer if status != .Ok { release(h, out) }
	for pair in strings.split_iterator(&rest, "&") {
		if pair == "" {
			continue
		}
		name, _, value := strings.partition(pair, "=")
		key := form_component(h, name) or_return
		x, s := form_component(h, value)
		if s != .Ok {
			release(h, key)
			return NULL, s
		}
		add_member(h, &out, key, x) or_return
	}
	return out, .Ok
}

@(private = "file", require_results)
add_member :: proc(h: ^Heap, o: ^Value, key, x: Value) -> Status {
	prev, ms := member(h, o^, text_of(key))
	if ms != .Ok {
		release(h, key)
		release(h, x)
		return ms
	}
	if prev.kind == .Absent {
		return object_put(h, o, key, x)
	}
	if prev.kind != .Array {
		list, s := make_array(h, 2)
		if s != .Ok {
			release(h, prev)
			release(h, key)
			release(h, x)
			return s
		}
		if s = append_owned(h, &list, prev); s != .Ok {
			release(h, key)
			release(h, x)
			release(h, list)
			return s
		}
		prev = list
	}
	if s := append_owned(h, &prev, x); s != .Ok {
		release(h, key)
		release(h, prev)
		return s
	}
	return object_put(h, o, key, prev)
}

@(private = "file", require_results)
form_component :: proc(h: ^Heap, s: string) -> (res: Value, status: Status) {
	if strings.index_any(s, "+%") < 0 {
		return text_value(h, s)
	}
	alloc := heap_allocator(h)
	bytes, err := make([dynamic]u8, 0, len(s), alloc)
	if err != nil {
		return NULL, fail_memory(h)
	}
	defer delete(bytes)
	for i := 0; i < len(s); i += 1 {
		b: u8
		switch {
		case s[i] == '+':
			b = ' '
		case s[i] == '%' && i + 2 < len(s):
			if hb, ok := spell.hex_byte(s[i + 1], s[i + 2]); ok {
				b = hb
				i += 2
			} else {
				b = s[i]
			}
		case:
			b = s[i]
		}
		if _, aerr := append(&bytes, b); aerr != nil {
			return NULL, fail_memory(h)
		}
	}
	return text_lossy(h, bytes[:])
}

@(require_results)
parse_logfmt :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	line := text_of(v)
	out := make_object(h, 0) or_return
	defer if status != .Ok { release(h, out) }
	fault :: proc(h: ^Heap, v: Value, at: int, why: string) -> Status {
		return fail(h, .Parse, .Logfmt, v, int_value(i64(at)), why)
	}
	for i := 0; i < len(line); {
		if kernel.is_ws(line[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(line) && !kernel.is_ws(line[i]) && line[i] != '=' && line[i] != '"' {
			i += 1
		}
		key := line[start:i]
		if key == "" {
			return NULL, fault(h, v, i, "unexpected")
		}
		if i >= len(line) || kernel.is_ws(line[i]) {
			object_put(h, &out, text_value(h, key) or_return, TRUE) or_return
			continue
		}
		if line[i] == '"' {
			return NULL, fault(h, v, i, "unexpected")
		}
		i += 1
		value: Value
		if i < len(line) && line[i] == '"' {
			i += 1
			q_start := i
			for i < len(line) && line[i] != '"' && line[i] != '\\' {
				i += 1
			}
			if i < len(line) && line[i] == '"' {
				q_end := i
				i += 1
				if i < len(line) && !kernel.is_ws(line[i]) {
					return NULL, fault(h, v, i, "unexpected")
				}
				value = text_value(h, line[q_start:q_end]) or_return
			} else {
				alloc := heap_allocator(h)
				text, terr := make([dynamic]u8, 0, max(16, (i - q_start) + 16), alloc)
				if terr != nil {
					return NULL, fail_memory(h)
				}
				defer delete(text)
				if _, aerr := append(&text, line[q_start:i]); aerr != nil {
					return NULL, fail_memory(h)
				}
				closed := false
				for ; i < len(line) && !closed; i += 1 {
					b: u8
					switch c := line[i]; c {
					case '"':
						closed = true
						continue
					case '\\':
						i += 1
						switch escaped := line[i] if i < len(line) else 0; escaped {
						case '"', '\\': b = escaped
						case 'n':       b = '\n'
						case 'r':       b = '\r'
						case 't':       b = '\t'
						case:           return NULL, fault(h, v, start, "unknown escape")
						}
					case:
						b = c
					}
					if _, aerr := append(&text, b); aerr != nil {
						return NULL, fail_memory(h)
					}
				}
				if !closed {
					return NULL, fault(h, v, start, "unclosed")
				}
				if i < len(line) && !kernel.is_ws(line[i]) {
					return NULL, fault(h, v, i, "unexpected")
				}
				value = text_lossy(h, text[:]) or_return
			}
		} else {
			from := i
			for i < len(line) && !kernel.is_ws(line[i]) {
				i += 1
			}
			value = text_value(h, line[from:i]) or_return
		}
		k, s := text_value(h, key)
		if s == .Ok {
			s = object_put(h, &out, k, value)
		} else {
			release(h, value)
		}
		if s != .Ok {
			return NULL, s
		}
	}
	return out, .Ok
}

@(require_results)
pointer_tokens :: proc(h: ^Heap, v: Value) -> (res: Value, status: Status) {
	if !is_text(v) {
		return NULL, fail(h, .Parse, .Pointer, v)
	}
	s := text_of(v)
	if len(s) > 0 {
		if s[0] != '/' {
			return NULL, fail(h, .Parse, .Pointer, v)
		}
		limit := depth_limit(h)
		slashes := 0
		for c in transmute([]u8)s {
			if c == '/' {
				slashes += 1
				if slashes > limit {
					return NULL, fail(h, .Depth, .Pointer)
				}
			}
		}
	}
	alloc := heap_allocator(h)
	parts, perr := spell.pointer_split(s, alloc)
	switch perr {
	case .None:
		if len(parts.tokens) > depth_limit(h) {
			spell.pointer_destroy(parts, alloc)
			return NULL, fail(h, .Depth, .Pointer)
		}
	case .Out_Of_Memory:
		return NULL, fail_memory(h)
	case .Missing_Slash, .Bad_Escape:
		return NULL, fail(h, .Parse, .Pointer, v)
	}
	defer spell.pointer_destroy(parts, alloc)
	out := make_array(h, len(parts.tokens)) or_return
	defer if status != .Ok { release(h, out) }
	for token in parts.tokens {
		append_owned(h, &out, text_value(h, token) or_return) or_return
	}
	return out, .Ok
}

pointer_index :: proc "contextless" (token: string) -> (index: i64, ok: bool) {
	at, append_end, found := spell.array_index(token)
	if !found || append_end || i64(at) >= 1 << 31 {
		return 0, false
	}
	return i64(at), true
}
