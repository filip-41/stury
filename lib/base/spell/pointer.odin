package spell

import "base:runtime"

// RFC 6901 JSON Pointer text.

Pointer_Error :: enum u8 {
	None,
	Missing_Slash,
	Bad_Escape,
	Out_Of_Memory,
}

// The reference tokens of a pointer. A token borrows the pointer text unless it has an escape, and then it lives in `store`.
Pointer :: struct {
	tokens: []string,
	store:  []u8,
}

// Splits `ptr` into its tokens (`~1` is `/`, `~0` is `~`). `""` has none, and a non-empty pointer starts with `/`.
// Free with `pointer_destroy` and the same `allocator`.
@(require_results)
pointer_split :: proc(ptr: string, allocator: runtime.Allocator) -> (p: Pointer, err: Pointer_Error) {
	if len(ptr) == 0 {
		return {}, .None
	}
	if ptr[0] != '/' {
		return {}, .Missing_Slash
	}
	count, store_len, tok_start := 0, 0, 1
	tok_escaped := false
	for i := 0; i < len(ptr); i += 1 {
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
	if allocator.procedure == nil { return {}, .Out_Of_Memory }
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
		raw := pointer_raw_token(ptr, at)
		at += len(raw) + 1
		if store_len > 0 && token_escaped(raw) {
			n := token_unescape(store[used:], raw)
			raw = string(store[used:][:n])
			used += n
		}
		tokens[t] = raw
	}
	return {tokens, store}, .None
}

pointer_destroy :: proc(p: Pointer, allocator: runtime.Allocator) {
	delete(p.store, allocator)
	delete(p.tokens, allocator)
}

// The length of `token` written as a pointer token, with `~` as `~0` and `/` as `~1`.
@(require_results)
token_escaped_len :: proc "contextless" (token: string) -> int {
	n := len(token)
	for c in transmute([]u8)token {
		if c == '~' || c == '/' {
			n += 1
		}
	}
	return n
}

// Writes `token` as a pointer token into `buf`, which holds at least `token_escaped_len(token)` bytes, and returns the
// bytes written.
@(require_results)
token_escape :: proc "contextless" (buf: []u8, token: string) -> (w: int) {
	plain := 0
	for plain < len(token) && token[plain] != '~' && token[plain] != '/' {
		plain += 1
	}
	w = copy(buf, token[:plain])
	for c in transmute([]u8)token[plain:] {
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

// Writes the unescaped pointer token `raw` into `buf` (which holds at least `len(raw) - escapes` bytes) and returns
// the bytes written. Every `~` in `raw` is followed by `0` or `1`, as `pointer_split` checks.
@(private = "file")
token_unescape :: proc "contextless" (buf: []u8, raw: string) -> (w: int) {
	for j := 0; j < len(raw); j += 1 {
		if raw[j] == '~' {
			j += 1
			buf[w] = '~' if raw[j] == '0' else '/'
		} else {
			buf[w] = raw[j]
		}
		w += 1
	}
	return
}

// The index a pointer token names: `-` is the end of an array (`append_end`), a decimal without a leading zero is
// `index`, and anything else, or a value past `int`, is not `ok`.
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

@(private = "file", require_results)
pointer_raw_token :: proc "contextless" (ptr: string, at: int) -> string {
	end := at
	for end < len(ptr) && ptr[end] != '/' {
		end += 1
	}
	return ptr[at:end]
}

@(private = "file", require_results)
token_escaped :: proc "contextless" (raw: string) -> bool {
	for c in transmute([]u8)raw {
		if c == '~' {
			return true
		}
	}
	return false
}
