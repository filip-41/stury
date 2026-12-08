package jq

import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/query"

// Texts that hold structure: URLs, query strings, logfmt lines, and JSON Pointers.

@(private = "file", require_results)
put_text :: proc(h: ^query.Heap, o: ^query.Value, key: string, s: Maybe(string)) -> query.Status {
	x := query.NULL
	if text, ok := s.?; ok {
		x = query.text_value(h, text) or_return
	}
	return query.object_put(h, o, query.text_borrowed(key), x)
}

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
parse_url :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	url := query.text_of(v)
	for c in transmute([]u8)url {
		if c <= ' ' || c == 0x7F {
			return query.NULL, query.fail(h, .Parse, .Url, v, detail = "is not a URL: it holds a space or a control character")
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
				return query.NULL, query.fail(h, .Parse, .Url, v, detail = "is not a URL: its host is a bad IP literal")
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
				return query.NULL, query.fail(h, .Parse, .Url, v, detail = "is not a URL: its port is not a number up to 65535")
			}
			port = n
		}
	}
	out := query.make_object(h, 7) or_return
	defer if status != .Ok { query.release(h, out) }
	put_text(h, &out, "scheme", scheme) or_return
	put_text(h, &out, "user", user) or_return
	put_text(h, &out, "host", host) or_return
	query.object_put(h, &out, query.text_borrowed("port"), query.int_value(port) if port >= 0 else query.NULL) or_return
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
parse_query_string :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	rest := strings.trim_prefix(query.text_of(v), "?")
	out := query.make_object(h, 0) or_return
	defer if status != .Ok { query.release(h, out) }
	for pair in strings.split_iterator(&rest, "&") {
		if pair == "" {
			continue
		}
		name, _, value := strings.partition(pair, "=")
		key := form_component(h, name) or_return
		x, s := form_component(h, value)
		if s != .Ok {
			query.release(h, key)
			return query.NULL, s
		}
		add_member(h, &out, key, x) or_return
	}
	return out, .Ok
}

@(private = "file", require_results)
add_member :: proc(h: ^query.Heap, o: ^query.Value, key, x: query.Value) -> query.Status {
	prev, ms := query.member(h, o^, query.text_of(key))
	if ms != .Ok {
		query.release(h, key)
		query.release(h, x)
		return ms
	}
	if prev.kind == .Absent {
		return query.object_put(h, o, key, x)
	}
	if prev.kind != .Array {
		list, s := query.make_array(h, 2)
		if s != .Ok {
			query.release(h, prev)
			query.release(h, key)
			query.release(h, x)
			return s
		}
		if s = query.append_owned(h, &list, prev); s != .Ok {
			query.release(h, key)
			query.release(h, x)
			query.release(h, list)
			return s
		}
		prev = list
	}
	if s := query.append_owned(h, &prev, x); s != .Ok {
		query.release(h, key)
		query.release(h, prev)
		return s
	}
	return query.object_put(h, o, key, prev)
}

@(private = "file", require_results)
form_component :: proc(h: ^query.Heap, s: string) -> (res: query.Value, status: query.Status) {
	if strings.index_any(s, "+%") < 0 {
		return query.text_value(h, s)
	}
	alloc := query.heap_allocator(h)
	bytes, err := make([dynamic]u8, 0, len(s), alloc)
	if err != nil {
		return query.NULL, query.fail_memory(h)
	}
	defer delete(bytes)
	for i := 0; i < len(s); i += 1 {
		b: u8
		switch {
		case s[i] == '+':
			b = ' '
		case s[i] == '%' && i + 2 < len(s) && spell.HEX_NIBBLE[s[i + 1]] | spell.HEX_NIBBLE[s[i + 2]] <= 15:
			b = spell.HEX_NIBBLE[s[i + 1]] << 4 | spell.HEX_NIBBLE[s[i + 2]]
			i += 2
		case:
			b = s[i]
		}
		if _, aerr := append(&bytes, b); aerr != nil {
			return query.NULL, query.fail_memory(h)
		}
	}
	return query.text_lossy(h, bytes[:])
}

@(require_results)
parse_logfmt :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	line := query.text_of(v)
	out := query.make_object(h, 0) or_return
	defer if status != .Ok { query.release(h, out) }
	fault :: proc(h: ^query.Heap, v: query.Value, at: int, why: string) -> query.Status {
		return query.fail(h, .Parse, .Logfmt, v, query.int_value(i64(at)), why)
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
			return query.NULL, fault(h, v, i, "unexpected")
		}
		if i >= len(line) || kernel.is_ws(line[i]) {
			query.object_put(h, &out, query.text_value(h, key) or_return, query.TRUE) or_return
			continue
		}
		if line[i] == '"' {
			return query.NULL, fault(h, v, i, "unexpected")
		}
		i += 1
		value: query.Value
		if i < len(line) && line[i] == '"' {
			i += 1
			alloc := query.heap_allocator(h)
			text, terr := make([dynamic]u8, 0, 16, alloc)
			if terr != nil {
				return query.NULL, query.fail_memory(h)
			}
			defer delete(text)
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
					case:           return query.NULL, fault(h, v, start, "unknown escape")
					}
				case:
					b = c
				}
				if _, aerr := append(&text, b); aerr != nil {
					return query.NULL, query.fail_memory(h)
				}
			}
			if !closed {
				return query.NULL, fault(h, v, start, "unclosed")
			}
			value = query.text_lossy(h, text[:]) or_return
		} else {
			from := i
			for i < len(line) && !kernel.is_ws(line[i]) {
				i += 1
			}
			value = query.text_value(h, line[from:i]) or_return
		}
		k, s := query.text_value(h, key)
		if s == .Ok {
			s = query.object_put(h, &out, k, value)
		} else {
			query.release(h, value)
		}
		if s != .Ok {
			return query.NULL, s
		}
	}
	return out, .Ok
}

@(require_results)
pointer_tokens :: proc(h: ^query.Heap, v: query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_text(v) {
		return query.NULL, query.fail(h, .Parse, .Pointer, v)
	}
	alloc := query.heap_allocator(h)
	parts, perr := spell.pointer_split(query.text_of(v), alloc)
	switch perr {
	case .None:
		if len(parts.tokens) > query.depth_limit(h) {
			spell.pointer_destroy(parts, alloc)
			return query.NULL, query.fail(h, .Depth, .Pointer)
		}
	case .Out_Of_Memory:
		return query.NULL, query.fail_memory(h)
	case .Missing_Slash, .Bad_Escape:
		return query.NULL, query.fail(h, .Parse, .Pointer, v)
	}
	defer spell.pointer_destroy(parts, alloc)
	out := query.make_array(h, len(parts.tokens)) or_return
	defer if status != .Ok { query.release(h, out) }
	for token in parts.tokens {
		query.append_owned(h, &out, query.text_value(h, token) or_return) or_return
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
