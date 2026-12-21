package spell

import "base:runtime"

// RFC 6901 JSON Pointer parsing and escaping.

Pointer_Error :: enum u8 {
	None,
	Missing_Slash,
	Bad_Escape,
	Out_Of_Memory,
}

// Reference tokens of a pointer. Unescaped tokens borrow the source string; unescaped copies live in `store`.
Pointer :: struct {
	tokens: []string,
	store:  []u8,
}

// Validates RFC 6901 JSON Pointer syntax without allocating; when `!allow_empty`, `""` returns `.Missing_Slash`.
@(require_results)
pointer_check :: proc "contextless" (ptr: string, allow_empty := true) -> Pointer_Error {
	if len(ptr) == 0 { return .None if allow_empty else .Missing_Slash }
	if ptr[0] != '/' { return .Missing_Slash }
	for i := 1; i < len(ptr); i += 1 {
		if ptr[i] == '~' {
			if i + 1 >= len(ptr) || (ptr[i + 1] != '0' && ptr[i + 1] != '1') { return .Bad_Escape }
			i += 1
		}
	}
	return .None
}

// Splits a plain RFC 6901 pointer (no `~` escapes, at most `len(buf)` segments) into `buf` without allocating.
@(require_results)
pointer_split_into :: proc "contextless" (ptr: string, buf: []string) -> ([]string, bool) #no_bounds_check {
	if len(ptr) == 0 {
		return buf[:0], true
	}
	if ptr[0] != '/' {
		return nil, false
	}
	n, at := 0, 1
	for i := 1; i < len(ptr); i += 1 {
		c := ptr[i]
		if c == '~' {
			return nil, false
		}
		if c == '/' {
			if n >= len(buf) {
				return nil, false
			}
			buf[n] = ptr[at:i]
			n += 1
			at = i + 1
		}
	}
	if n >= len(buf) {
		return nil, false
	}
	buf[n] = ptr[at:]
	return buf[:n + 1], true
}

// Splits `ptr` into reference tokens (`~1` -> `/`, `~0` -> `~`). Free with `pointer_destroy`.
@(require_results)
pointer_split :: proc(ptr: string, allocator: runtime.Allocator) -> (Pointer, Pointer_Error) {
	if len(ptr) == 0 {
		return {}, .None
	}
	if ptr[0] != '/' {
		return {}, .Missing_Slash
	}
	count, store_len, tok_start := 1, 0, 1
	tok_escaped := false
	for i := 1; i < len(ptr); i += 1 {
		switch ptr[i] {
		case '/':
			if tok_escaped { store_len += i - tok_start; tok_escaped = false }
			count += 1
			tok_start = i + 1
		case '~':
			if i + 1 >= len(ptr) || (ptr[i + 1] != '0' && ptr[i + 1] != '1') { return {}, .Bad_Escape }
			tok_escaped = true
			i += 1
			store_len -= 1
		}
	}
	if tok_escaped { store_len += len(ptr) - tok_start }
	tokens, terr := make([]string, count, allocator)
	if terr != nil || len(tokens) < count { return {}, .Out_Of_Memory }
	store: []u8
	if store_len > 0 {
		serr: runtime.Allocator_Error
		store, serr = make([]u8, store_len, allocator)
		if serr != nil || len(store) < store_len {
			delete(tokens, allocator)
			return {}, .Out_Of_Memory
		}
	}
	used, at := 0, 1
	for t in 0 ..< count {
		end := at
		escaped := false
		for end < len(ptr) && ptr[end] != '/' {
			if ptr[end] == '~' { escaped = true }
			end += 1
		}
		raw := ptr[at:end]
		at = end + 1
		if escaped {
			w := used
			for j := 0; j < len(raw); j += 1 {
				if raw[j] == '~' {
					j += 1
					store[w] = '~' if raw[j] == '0' else '/'
				} else {
					store[w] = raw[j]
				}
				w += 1
			}
			raw = string(store[used:w])
			used = w
		}
		tokens[t] = raw
	}
	return {tokens, store}, .None
}

pointer_destroy :: proc(p: Pointer, allocator: runtime.Allocator) {
	delete(p.store, allocator)
	delete(p.tokens, allocator)
}

@(require_results)
token_escaped_len :: proc "contextless" (token: string) -> u64 {
	n := u64(len(token))
	for c in transmute([]u8)token {
		if c == '~' || c == '/' {
			n += 1
		}
	}
	return n
}

// Escapes `token` (`~` -> `~0`, `/` -> `~1`) into `buf` (caller ensures `len(buf) >= token_escaped_len(token)`).
@(require_results)
token_escape :: proc "contextless" (buf: []u8, token: string) -> (w: int) {
	for c in transmute([]u8)token {
		switch c {
		case '~':
			buf[w], buf[w + 1] = '~', '0'
			w += 2
		case '/':
			buf[w], buf[w + 1] = '~', '1'
			w += 2
		case:
			buf[w] = c
			w += 1
		}
	}
	return
}

// Parses an RFC 6901 array index: `"-"` sets `append_end`, `"0"` or non-leading-zero decimal sets `index`.
@(require_results)
array_index :: proc "contextless" (token: string) -> (index: int, append_end: bool, ok: bool) {
	if token == "-" {
		return 0, true, true
	}
	if token == "0" {
		return 0, false, true
	}
	if len(token) == 0 || token[0] == '0' {
		return 0, false, false
	}
	for c in transmute([]u8)token {
		if c < '0' || c > '9' {
			return 0, false, false
		}
		d := int(c - '0')
		if index > (max(int) - d) / 10 {
			return 0, false, false
		}
		index = index * 10 + d
	}
	return index, false, true
}
