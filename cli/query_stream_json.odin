package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"

// True incremental JSON streaming parser for `--stream` and `--stream-errors`.
// Emits `[path, value]` leaf events and `[path]` container-close events directly from a
// `Byte_Stream` in O(depth) memory, emitting all preceding events before any parse error,
// preserving duplicate keys, tracking physical line numbers, and supporting `--seq` resync.

@(private = "file")
Stream_Frame_State :: enum u8 {
	Start,      // just opened '[' or '{'
	After_Key,  // in object, read key string, expecting ':'
	Expect_Val, // after ':' in object or ',' in array
	Expect_Key, // after ',' in object
	After_Val,  // after a complete value in array or object
}

@(private = "file")
Stream_Frame :: struct {
	is_obj:   bool,
	index:    i64,
	has_key:  bool,
	key:      string,
	has_elem: bool,
	state:    Stream_Frame_State,
}

@(private)
Json_Streamer :: struct {
	bs:            Byte_Stream,
	bs_owned:      bool,
	seq:           bool,
	stream_errors: bool,
	skip_bad:      bool,
	max_depth:     int,
	display:       string,
	stack:         [dynamic]Stream_Frame,
	str_buf:       [dynamic]u8,
	tok_buf:       [dynamic]u8,
	line:            i64, // 1-based physical line number
	col:             i64, // 1-based column on current line
	line_buf:        [256]u8, // bounded ring buffer holding the last <=256 bytes of the current line
	line_head:       int,
	line_len:        int,
	line_dropped:    i64,
	line_reset_next: bool,
	started:         bool,
	in_seq_rec:    bool,
	seq_need_rs:   bool,
	has_pending:   bool,
	pending_byte:  u8,
	pending_line:  i64,
	pending_col:   i64,
	pending_val:   query.Value,
	has_val_pend:  bool,
	val_pend_h:    ^query.Heap,
	eof:           bool,
	had_err:       bool,
	err_msg:       string,
	err_line:      i64,
	err_col:       i64,
	alloc:         runtime.Allocator,
}

@(private)
json_streamer_init :: proc(
	js: ^Json_Streamer,
	bs: Byte_Stream,
	display: string,
	seq, stream_errors, skip_bad: bool,
	max_depth: int,
	alloc: runtime.Allocator,
) {
	js^ = {
		bs            = bs,
		bs_owned      = true,
		seq           = seq,
		stream_errors = stream_errors,
		skip_bad      = skip_bad,
		max_depth     = max_depth if max_depth > 0 else int(tape.DEFAULT_DEPTH),
		display       = display,
		stack         = make([dynamic]Stream_Frame, 0, 16, alloc),
		str_buf       = make([dynamic]u8, 0, 128, alloc),
		tok_buf       = make([dynamic]u8, 0, 64, alloc),
		line          = 1,
		col           = 0,
		alloc         = alloc,
	}
}

@(private = "file")
json_streamer_clear_stack :: proc(js: ^Json_Streamer) {
	for &f in js.stack {
		if f.has_key && f.key != "" {
			delete(f.key, js.alloc)
			f.key = ""
		}
	}
	clear(&js.stack)
}

@(private)
json_streamer_destroy :: proc(js: ^Json_Streamer) {
	json_streamer_clear_stack(js)
	delete(js.stack)
	delete(js.str_buf)
	delete(js.tok_buf)
	if js.err_msg != "" { delete(js.err_msg, js.alloc) }
	if js.has_val_pend && js.val_pend_h != nil {
		query.release(js.val_pend_h, js.pending_val)
	}
	if js.bs_owned { byte_stream_close(&js.bs) }
	js^ = {}
}

@(private = "file")
js_reset_line_buf :: proc "contextless" (js: ^Json_Streamer) {
	js.line_head = 0
	js.line_len = 0
	js.line_dropped = 0
	js.line_reset_next = false
}

@(private = "file")
js_record_line_byte :: proc "contextless" (js: ^Json_Streamer, b: u8) {
	if b == '\n' {
		if js.line_reset_next {
			js.line_head = 0
			js.line_len = 0
			js.line_dropped = 0
		}
		js.line_reset_next = true
		return
	}
	if js.line_reset_next {
		js_reset_line_buf(js)
	}
	if js.line_len < len(js.line_buf) {
		js.line_buf[(js.line_head + js.line_len) % len(js.line_buf)] = b
		js.line_len += 1
	} else {
		js.line_buf[js.line_head] = b
		js.line_head = (js.line_head + 1) % len(js.line_buf)
		js.line_dropped += 1
	}
}

@(private = "file")
js_next_byte :: proc(js: ^Json_Streamer) -> (b: u8, ok: bool) {
	if js.has_pending {
		js.has_pending = false
		return js.pending_byte, true
	}
	s := byte_stream_unread(&js.bs)
	for len(s) == 0 {
		if !byte_stream_fill(&js.bs) { return 0, false }
		s = byte_stream_unread(&js.bs)
	}
	b = s[0]
	byte_stream_consume(&js.bs, 1)
	if b == '\n' {
		js.line += 1
		js.col = 0
	} else {
		js.col += 1
	}
	js_record_line_byte(js, b)
	return b, true
}

@(private = "file")
js_format_snippet :: proc(js: ^Json_Streamer, snip_buf: []u8, at_eof: bool, caret_back := -1) -> (string, bool) {
	if js.line_len == 0 {
		return "", false
	}
	work: [384]u8
	prefix_len := 0
	for i in 0 ..< js.line_len {
		work[prefix_len] = js.line_buf[(js.line_head + i) % len(js.line_buf)]
		prefix_len += 1
	}
	start := 0
	if js.line_dropped > 0 {
		// Trim any split leading UTF-8 continuation bytes after ring wrap so `tape.error_snippet` sees valid UTF-8.
		for start < prefix_len && start < 3 && (work[start] & 0xC0) == 0x80 {
			start += 1
		}
	}
	body := work[start:prefix_len]
	if len(body) == 0 {
		return "", false
	}
	cback := caret_back
	if cback < 0 {
		cback = 0 if (at_eof || js.line_reset_next) else 1
	}
	caret_at := max(len(body) - cback, 0)
	total_len := prefix_len
	if !at_eof && !js.line_reset_next {
		rem := byte_stream_unread(&js.bs)
		avail := len(work) - total_len
		take := 0
		hit_eol := false
		for take < len(rem) && take < avail {
			rb := rem[take]
			if rb == '\n' || rb == '\r' {
				hit_eol = true
				break
			}
			work[total_len + take] = rb
			take += 1
		}
		tail_end := total_len + take
		if !hit_eol && take > 0 {
			// Avoid cutting a multi-byte UTF-8 sequence in the peeked tail.
			k := tail_end
			back := 0
			for k > prefix_len && back < 4 {
				k -= 1
				back += 1
				tb := work[k]
				if (tb & 0xC0) != 0x80 {
					need := 2 if (tb >= 0xC2 && tb <= 0xDF) else (3 if (tb >= 0xE0 && tb <= 0xEF) else (4 if (tb >= 0xF0 && tb <= 0xF4) else 0))
					if need > 0 && k + need > tail_end {
						tail_end = k
					}
					break
				}
			}
		}
		total_len = tail_end
	}
	return tape.error_snippet(snip_buf, work[start:total_len], u64(caret_at))
}

@(private = "file")
js_unread_byte :: proc(js: ^Json_Streamer, b: u8) {
	js.has_pending = true
	js.pending_byte = b
}

@(private = "file")
js_build_path :: proc(js: ^Json_Streamer, h: ^query.Heap, for_error := false) -> (query.Value, query.Status) {
	arr, st := query.make_array(h, len(js.stack))
	if st != .Ok { return query.NULL, st }
	for &f in js.stack {
		elem: query.Value
		est: query.Status = .Ok
		if f.is_obj {
			if f.has_key && (!for_error || f.state == .Expect_Val || f.state == .After_Val) {
				elem, est = query.text_value(h, f.key)
			} else {
				elem = query.NULL
			}
		} else {
			elem = query.int_value(f.index)
		}
		if est != .Ok || query.append_owned(h, &arr, elem) != .Ok {
			query.release(h, arr)
			return query.NULL, .Error
		}
	}
	return arr, .Ok
}

@(private = "file")
js_make_leaf_event :: proc(js: ^Json_Streamer, h: ^query.Heap, val: query.Value) -> (query.Value, query.Status) {
	path, pst := js_build_path(js, h, false)
	if pst != .Ok {
		query.release(h, val)
		return query.NULL, pst
	}
	ev, est := query.make_array(h, 2)
	if est != .Ok {
		query.release(h, path)
		query.release(h, val)
		return query.NULL, est
	}
	if query.append_owned(h, &ev, path) != .Ok || query.append_owned(h, &ev, val) != .Ok {
		query.release(h, ev)
		return query.NULL, .Error
	}
	return ev, .Ok
}

@(private = "file")
js_make_close_event :: proc(js: ^Json_Streamer, h: ^query.Heap) -> (query.Value, query.Status) {
	path, pst := js_build_path(js, h, false)
	if pst != .Ok { return query.NULL, pst }
	ev, est := query.make_array(h, 1)
	if est != .Ok {
		query.release(h, path)
		return query.NULL, est
	}
	if query.append_owned(h, &ev, path) != .Ok {
		query.release(h, ev)
		return query.NULL, .Error
	}
	return ev, .Ok
}

@(private = "file")
js_make_error_event :: proc(js: ^Json_Streamer, h: ^query.Heap, msg: string) -> (query.Value, query.Status) {
	path, pst := js_build_path(js, h, true)
	if pst != .Ok { return query.NULL, pst }
	ev, est := query.make_array(h, 2)
	if est != .Ok {
		query.release(h, path)
		return query.NULL, est
	}
	ms, mst := query.text_value(h, msg)
	if mst != .Ok {
		query.release(h, path)
		query.release(h, ev)
		return query.NULL, mst
	}
	if query.append_owned(h, &ev, ms) != .Ok || query.append_owned(h, &ev, path) != .Ok {
		query.release(h, ev)
		return query.NULL, .Error
	}
	return ev, .Ok
}

@(private = "file")
js_fail :: proc(js: ^Json_Streamer, h: ^query.Heap, raw_msg: string, stderr_w: io.Writer, osink: ^Out_Stream, at_eof := false, caret_back := -1) -> (ev: query.Value, has: bool, fatal: bool) {
	l := js.line
	c := js.col
	if js.err_msg != "" { delete(js.err_msg, js.alloc); js.err_msg = "" }
	suffix := " (need RS to resync)" if js.seq else ""
	full_msg: string
	if at_eof {
		full_msg = fmt.aprintf("%s at EOF at line %d, column %d%s", raw_msg, l, c, suffix, allocator = js.alloc)
	} else {
		full_msg = fmt.aprintf("%s at line %d, column %d%s", raw_msg, l, c, suffix, allocator = js.alloc)
	}
	if js.stream_errors {
		res, st := js_make_error_event(js, h, full_msg)
		delete(full_msg, js.alloc)
		json_streamer_clear_stack(js)
		if js.seq {
			js.seq_need_rs = true
		} else {
			// Resync to the next line so trailing tokens from the broken line don't cascade errors.
			for {
				nx, nok := js_next_byte(js)
				if !nok || nx == '\n' { break }
			}
		}
		if st != .Ok { return query.NULL, false, true }
		return res, true, false
	}
	if js.seq || js.skip_bad {
		if osink != nil { _ = out_stream_flush(osink) }
		if stderr_w.procedure != nil {
			snip_buf: [1024]u8
			if snip, has_snip := js_format_snippet(js, snip_buf[:], at_eof, caret_back); has_snip {
				fmt.wprintf(stderr_w, "stury: ignoring parse error: %s:%d:%d: %s\n%s", js.display, l, c, raw_msg, snip)
			} else {
				fmt.wprintf(stderr_w, "stury: ignoring parse error: %s:%d:%d: %s\n", js.display, l, c, raw_msg)
			}
		}
		delete(full_msg, js.alloc)
		json_streamer_clear_stack(js)
		if js.seq { js.seq_need_rs = true }
		js.had_err = true
		return query.ABSENT, false, false
	}
	if osink != nil { _ = out_stream_flush(osink) }
	if stderr_w.procedure != nil {
		snip_buf: [1024]u8
		if snip, has_snip := js_format_snippet(js, snip_buf[:], at_eof, caret_back); has_snip {
			fmt.wprintf(stderr_w, "stury: parse error: %s:%d:%d: %s\n%s", js.display, l, c, raw_msg, snip)
		} else {
			fmt.wprintf(stderr_w, "stury: parse error: %s:%d:%d: %s\n", js.display, l, c, raw_msg)
		}
	}
	js.err_msg, js.err_line, js.err_col, js.had_err = full_msg, l, c, true
	json_streamer_clear_stack(js)
	return query.NULL, false, true
}

@(private = "file")
js_hex_val :: proc "contextless" (c: u8) -> (u32, bool) {
	switch c {
	case '0'..='9': return u32(c - '0'), true
	case 'a'..='f': return u32(c - 'a' + 10), true
	case 'A'..='F': return u32(c - 'A' + 10), true
	}
	return 0, false
}

@(private = "file")
js_read_hex4 :: proc(js: ^Json_Streamer) -> (u32, bool, bool) {
	val := u32(0)
	for _ in 0 ..< 4 {
		c, ok := js_next_byte(js)
		if !ok { return 0, false, true }
		if js.seq && c == 0x1e { js_unread_byte(js, c); return 0, false, true }
		d, dok := js_hex_val(c)
		if !dok { return 0, false, false }
		val = (val << 4) | d
	}
	return val, true, false
}

// Reads a JSON string after the opening '"', writing decoded UTF-8 into `js.str_buf`.
@(private = "file")
js_read_string :: proc(js: ^Json_Streamer) -> (err_msg: string, at_eof: bool) {
	clear(&js.str_buf)
	for {
		c, ok := js_next_byte(js)
		if !ok { return "Unfinished string", true }
		if js.seq && c == 0x1e {
			js_unread_byte(js, c)
			return "Truncated value", false
		}
		if c == '"' {
			return "", false
		}
		if c < 0x20 {
			return "Invalid string: control characters from U+0000 through U+001F must be escaped", false
		}
		if c == '\\' {
			e, eok := js_next_byte(js)
			if !eok { return "Unfinished string", true }
			if js.seq && e == 0x1e { js_unread_byte(js, e); return "Truncated value", false }
			switch e {
			case '"':  append(&js.str_buf, '"')
			case '\\': append(&js.str_buf, '\\')
			case '/':  append(&js.str_buf, '/')
			case 'b':  append(&js.str_buf, '\b')
			case 'f':  append(&js.str_buf, '\f')
			case 'n':  append(&js.str_buf, '\n')
			case 'r':  append(&js.str_buf, '\r')
			case 't':  append(&js.str_buf, '\t')
			case 'u':
				cp, hok, heof := js_read_hex4(js)
				if !hok { return "Unfinished string" if heof else "Invalid escape", heof }
				r := rune(cp)
				if cp >= 0xD800 && cp <= 0xDBFF {
					// High surrogate MUST be paired with low surrogate `\uDC00..\uDFFF`.
					c1, ok1 := js_next_byte(js)
					if !ok1 { return "Unfinished string", true }
					if js.seq && c1 == 0x1e { js_unread_byte(js, c1); return "Truncated value", false }
					if c1 != '\\' {
						if c1 == '\n' { js_unread_byte(js, c1) }
						return "Invalid escape", false
					}
					c2, ok2 := js_next_byte(js)
					if !ok2 { return "Unfinished string", true }
					if js.seq && c2 == 0x1e { js_unread_byte(js, c2); return "Truncated value", false }
					if c2 != 'u' {
						if c2 == '\n' { js_unread_byte(js, c2) }
						return "Invalid escape", false
					}
					cp2, hok2, heof2 := js_read_hex4(js)
					if !hok2 { return "Unfinished string" if heof2 else "Invalid escape", heof2 }
					if cp2 < 0xDC00 || cp2 > 0xDFFF {
						return "Invalid escape", false
					}
					r = rune(0x10000 + ((cp - 0xD800) << 10) + (cp2 - 0xDC00))
				} else if cp >= 0xDC00 && cp <= 0xDFFF {
					return "Invalid escape", false
				}
				eb, en := utf8.encode_rune(r)
				append(&js.str_buf, ..eb[:en])
			case:
				return "Invalid escape", false
			}
			continue
		}
		if c >= 0x80 {
			// Strictly validate UTF-8 sequences (matching the non-stream JSON reader).
			need := 0
			switch {
			case c >= 0xC2 && c <= 0xDF: need = 1
			case c >= 0xE0 && c <= 0xEF: need = 2
			case c >= 0xF0 && c <= 0xF4: need = 3
			case:
				return "Invalid UTF-8", false
			}
			seq_b: [4]u8
			seq_b[0] = c
			for got := 1; got <= need; got += 1 {
				nx, nok := js_next_byte(js)
				if !nok { return "Unfinished string", true }
				if js.seq && nx == 0x1e { js_unread_byte(js, nx); return "Truncated value", false }
				if nx & 0xC0 != 0x80 {
					if nx == '\n' { js_unread_byte(js, nx) }
					return "Invalid UTF-8", false
				}
				seq_b[got] = nx
			}
			if !utf8.valid_string(string(seq_b[:need + 1])) {
				return "Invalid UTF-8", false
			}
			append(&js.str_buf, ..seq_b[:need + 1])
			continue
		}
		append(&js.str_buf, c)
	}
}

@(private = "file")
js_is_delim :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
		c == '{' || c == '}' || c == '[' || c == ']' || c == ':' || c == ',' || c == '"' || c == 0x1e
}

@(private = "file")
js_parse_number :: proc(h: ^query.Heap, tok: []u8, alloc: runtime.Allocator) -> (val: query.Value, ok: bool) {
	if len(tok) == 0 { return query.NULL, false }
	i := 0
	if tok[i] == '-' {
		i += 1
		if i >= len(tok) { return query.NULL, false }
	}
	if tok[i] == '0' {
		i += 1
		if i < len(tok) && tok[i] >= '0' && tok[i] <= '9' { return query.NULL, false }
	} else if tok[i] >= '1' && tok[i] <= '9' {
		for i < len(tok) && tok[i] >= '0' && tok[i] <= '9' { i += 1 }
	} else {
		return query.NULL, false
	}
	is_float := false
	if i < len(tok) && tok[i] == '.' {
		is_float = true
		i += 1
		if i >= len(tok) || tok[i] < '0' || tok[i] > '9' { return query.NULL, false }
		for i < len(tok) && tok[i] >= '0' && tok[i] <= '9' { i += 1 }
	}
	if i < len(tok) && (tok[i] == 'e' || tok[i] == 'E') {
		is_float = true
		i += 1
		if i < len(tok) && (tok[i] == '+' || tok[i] == '-') { i += 1 }
		if i >= len(tok) || tok[i] < '0' || tok[i] > '9' { return query.NULL, false }
		for i < len(tok) && tok[i] >= '0' && tok[i] <= '9' { i += 1 }
	}
	if i != len(tok) { return query.NULL, false }
	s := string(tok)
	if !is_float && s != "-0" {
		if iv, iok := strconv.parse_i64_of_base(s, 10); iok {
			return query.int_value(iv), true
		}
	}
	// Preserve exact big integers, `-0`, and decimal/exponent spelling via a JSON tape `.Node`.
	tok_copy, cerr := slice.clone(tok, alloc)
	if cerr != nil { return query.NULL, false }
	dv, berr, mem_ok := build_doc_val(h, tok_copy, engine.spec_of_id(.Json), {}, alloc, owns_src = true)
	if berr != nil || !mem_ok {
		delete(tok_copy, alloc)
		return query.NULL, false
	}
	return dv, true
}

@(private = "file")
js_after_value :: proc(js: ^Json_Streamer) {
	if len(js.stack) > 0 {
		top := &js.stack[len(js.stack) - 1]
		top.has_elem = true
		top.state = .After_Val
	}
}

// Returns the next streaming event (`[path, val]`, `[path]`, or `[err_msg, path]`).
// Returns `has = false, fatal = false` on clean EOF, or `has = false, fatal = true` on fatal parse error.
@(private)
json_streamer_next :: proc(
	js: ^Json_Streamer,
	h: ^query.Heap,
	stderr_w: io.Writer,
	osink: ^Out_Stream,
) -> (ev: query.Value, has: bool, fatal: bool) {
	if js.eof { return query.ABSENT, false, false }
	if !js.started {
		js.started = true
		// Check/strip leading UTF-8 BOM at byte 0 of stream.
		b0, ok0 := js_next_byte(js)
		if !ok0 { js.eof = true; return query.ABSENT, false, false }
		if b0 == 0xEF {
			b1, ok1 := js_next_byte(js)
			b2, ok2 := js_next_byte(js)
			if ok1 && ok2 && b1 == 0xBB && b2 == 0xBF {
				js.col = 0
				js_reset_line_buf(js)
			} else {
				// Malformed BOM!
				if osink != nil { _ = out_stream_flush(osink) }
				if js.seq && js.stream_errors {
					// `--stream-errors --seq`: skip malformed BOM prefix up to first valid token.
					if ok2 { js_unread_byte(js, b2) }
				} else {
					if stderr_w.procedure != nil {
						fmt.wprintf(stderr_w, "stury: parse error: %s:1:1: Malformed BOM\n", js.display)
					}
					js.had_err, js.eof = true, true
					return query.NULL, false, true
				}
			}
		} else {
			js_unread_byte(js, b0)
		}
	}

	loop: for {
		// Skip whitespace.
		c: u8
		ok: bool
		for {
			c, ok = js_next_byte(js)
			if !ok { break }
			if js.seq_need_rs {
				if c == 0x1e {
					js.seq_need_rs = false
					js.in_seq_rec = true
					continue
				}
				continue
			}
			if c == ' ' || c == '\t' || c == '\r' || c == '\n' { continue }
			if js.seq && c == 0x1e {
				if len(js.stack) > 0 {
					e, eh, ef := js_fail(js, h, "Truncated value", stderr_w, osink, false)
					js.seq_need_rs = false
					js.in_seq_rec = true
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
				js.in_seq_rec = true
				continue
			}
			if js.seq && !js.in_seq_rec {
				// Text before first RS!
				js.seq_need_rs = true
				for {
					nx, nok := js_next_byte(js)
					if !nok {
						e, eh, ef := js_fail(js, h, "Unfinished abandoned text", stderr_w, osink, true)
						js.eof = true
						if ef { return query.NULL, false, true }
						if eh { return e, true, false }
						return query.ABSENT, false, false
					}
					if nx == 0x1e {
						js.seq_need_rs = false
						js.in_seq_rec = true
						break
					}
				}
				continue
			}
			break
		}

		if !ok {
			js.eof = true
			if len(js.stack) > 0 {
				e, eh, ef := js_fail(js, h, "Unfinished JSON term", stderr_w, osink, true)
				if ef { return query.NULL, false, true }
				if eh { return e, true, false }
			}
			return query.ABSENT, false, false
		}

		// Handle structural expectations when inside an array or object.
		if len(js.stack) > 0 {
			top := &js.stack[len(js.stack) - 1]
			switch top.state {
			case .After_Val:
				if c == ',' {
					if top.is_obj {
						if top.has_key && top.key != "" { delete(top.key, js.alloc); top.key = "" }
						top.has_key = false
						top.state = .Expect_Key
					} else {
						top.index += 1
						top.state = .Expect_Val
					}
					continue
				}
				if (c == ']' && !top.is_obj) || (c == '}' && top.is_obj) {
					cev, cst := js_make_close_event(js, h)
					if top.has_key && top.key != "" { delete(top.key, js.alloc); top.key = "" }
					pop(&js.stack)
					js_after_value(js)
					if cst != .Ok { return query.NULL, false, true }
					return cev, true, false
				}
				msg := "Unmatched ']' in the middle of an object" if (c == ']' && top.is_obj) else
					"Unmatched '}' in the middle of an array" if (c == '}' && !top.is_obj) else
					"Object keys must be strings" if (c == ':' && top.is_obj) else
					"Expected separator between values"
				e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue

			case .After_Key:
				if c == ':' {
					top.state = .Expect_Val
					continue
				}
				msg := "Objects must consist of key:value pairs" if c == '}' else "Expected separator between values"
				e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue

			case .Start:
				if c == ']' && !top.is_obj {
					pop(&js.stack)
					empty_arr, st := query.make_array(h, 0)
					if st != .Ok { return query.NULL, false, true }
					lev, lst := js_make_leaf_event(js, h, empty_arr)
					js_after_value(js)
					if lst != .Ok { return query.NULL, false, true }
					return lev, true, false
				}
				if c == '}' && top.is_obj {
					pop(&js.stack)
					empty_obj, st := query.make_object(h, 0)
					if st != .Ok { return query.NULL, false, true }
					lev, lst := js_make_leaf_event(js, h, empty_obj)
					js_after_value(js)
					if lst != .Ok { return query.NULL, false, true }
					return lev, true, false
				}
				if top.is_obj {
					if c != '"' {
						msg := "Expected value before ','" if c == ',' else
							"Expected string key after '{', not '['" if c == '[' else
							"Expected string key after '{', not '{'" if c == '{' else
							"Object keys must be strings"
						e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false)
						if ef { js.eof = true; return query.NULL, false, true }
						if eh { return e, true, false }
						continue
					}
					serr, seof := js_read_string(js)
					if serr != "" {
						e, eh, ef := js_fail(js, h, serr, stderr_w, osink, seof)
						if ef { js.eof = true; return query.NULL, false, true }
						if eh { return e, true, false }
						continue
					}
					top.key = strings.clone(string(js.str_buf[:]), js.alloc)
					top.has_key = true
					top.state = .After_Key
					continue
				}
				// Array .Start with non-']': fall through to parse element value.

			case .Expect_Key:
				if c == '}' {
					e, eh, ef := js_fail(js, h, "Expected another key:value pair", stderr_w, osink, false)
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
				if c != '"' {
					msg := "Expected string key after ',' in object, not '['" if c == '[' else
						"Expected string key after ',' in object, not '{'" if c == '{' else
						"Object keys must be strings"
					e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false)
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
				serr, seof := js_read_string(js)
				if serr != "" {
					e, eh, ef := js_fail(js, h, serr, stderr_w, osink, seof)
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
				top.key = strings.clone(string(js.str_buf[:]), js.alloc)
				top.has_key = true
				top.state = .After_Key
				continue

			case .Expect_Val:
				if c == ']' && !top.is_obj {
					e, eh, ef := js_fail(js, h, "Expected another array element", stderr_w, osink, false)
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
				if c == '}' && top.is_obj {
					e, eh, ef := js_fail(js, h, "Missing value in key:value pair", stderr_w, osink, false)
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
				if c == ',' {
					e, eh, ef := js_fail(js, h, "Expected value before ','", stderr_w, osink, false)
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
			}
		}

		// Parse a JSON value starting with byte `c`.
		switch c {
		case '[':
			if len(js.stack) >= js.max_depth {
				e, eh, ef := js_fail(js, h, "Exceeds depth limit for parsing", stderr_w, osink, false)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue
			}
			append(&js.stack, Stream_Frame{is_obj = false, index = 0, state = .Start})
			continue

		case '{':
			if len(js.stack) >= js.max_depth {
				e, eh, ef := js_fail(js, h, "Exceeds depth limit for parsing", stderr_w, osink, false)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue
			}
			append(&js.stack, Stream_Frame{is_obj = true, state = .Start})
			continue

		case '"':
			serr, seof := js_read_string(js)
			if serr != "" {
				e, eh, ef := js_fail(js, h, serr, stderr_w, osink, seof)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue
			}
			sv, st := query.text_value(h, string(js.str_buf[:]))
			if st != .Ok { return query.NULL, false, true }
			lev, lst := js_make_leaf_event(js, h, sv)
			js_after_value(js)
			if lst != .Ok { return query.NULL, false, true }
			return lev, true, false

		case ']':
			e, eh, ef := js_fail(js, h, "Unmatched ']' at the top-level", stderr_w, osink, false)
			if ef { js.eof = true; return query.NULL, false, true }
			if eh { return e, true, false }
			continue

		case '}':
			e, eh, ef := js_fail(js, h, "Unmatched '}' at the top-level", stderr_w, osink, false)
			if ef { js.eof = true; return query.NULL, false, true }
			if eh { return e, true, false }
			continue

		case ':':
			e, eh, ef := js_fail(js, h, "':' not as part of an object", stderr_w, osink, false)
			if ef { js.eof = true; return query.NULL, false, true }
			if eh { return e, true, false }
			continue

		case ',':
			e, eh, ef := js_fail(js, h, "Expected value before ','", stderr_w, osink, false)
			if ef { js.eof = true; return query.NULL, false, true }
			if eh { return e, true, false }
			continue

		case:
			// Primitive token: number, true, false, null, or invalid token.
			clear(&js.tok_buf)
			append(&js.tok_buf, c)
			hit_eof := false
			ended_ws := false
			for {
				nx, nok := js_next_byte(js)
				if !nok {
					hit_eof = true
					break
				}
				if js_is_delim(nx) {
					ended_ws = (nx == ' ' || nx == '\t' || nx == '\r' || nx == '\n')
					js_unread_byte(js, nx)
					break
				}
				append(&js.tok_buf, nx)
			}
			ts := string(js.tok_buf[:])
			val: query.Value
			valid := false
			is_num := false
			switch ts {
			case "null":  val, valid = query.NULL, true
			case "true":  val, valid = query.TRUE, true
			case "false": val, valid = query.FALSE, true
			case:
				if nv, nok := js_parse_number(h, js.tok_buf[:], js.alloc); nok {
					val, valid, is_num = nv, true, true
				}
			}
			if !valid {
				msg := "Invalid literal" if (c == 't' || c == 'f' || c == 'n') else "Invalid numeric literal"
				tok_back := len(js.tok_buf) + (0 if (hit_eof || js.line_reset_next) else 1)
				e, eh, ef := js_fail(js, h, msg, stderr_w, osink, hit_eof, caret_back = tok_back)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue
			}
			if js.seq && is_num && len(js.stack) == 0 && !ended_ws {
				tok_back := len(js.tok_buf) + (0 if (hit_eof || js.line_reset_next) else 1)
				e, eh, ef := js_fail(js, h, "Potentially truncated top-level numeric value", stderr_w, osink, hit_eof, caret_back = tok_back)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue
			}
			if len(js.stack) > 0 && ended_ws {
				// Inside a container, verify the next non-whitespace byte is a valid delimiter before emitting,
				// so `{"k":[1   tru]}` fails before emitting the `1` leaf (matching jq).
				for {
					nx, nok := js_next_byte(js)
					if !nok { break }
					if nx == ' ' || nx == '\t' || nx == '\r' || nx == '\n' { continue }
					js_unread_byte(js, nx)
					if nx != ',' && nx != ']' && nx != '}' {
						query.release(h, val)
						e, eh, ef := js_fail(js, h, "Expected separator between values", stderr_w, osink, false, caret_back = 1)
						if ef { js.eof = true; return query.NULL, false, true }
						if eh { return e, true, false }
						continue loop
					}
					break
				}
			}
			lev, lst := js_make_leaf_event(js, h, val)
			js_after_value(js)
			if lst != .Ok { return query.NULL, false, true }
			return lev, true, false
		}
	}
}
