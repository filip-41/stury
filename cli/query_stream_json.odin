package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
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
	line:          i64, // 1-based physical line number
	col:           i64, // 1-based column on current line
	started:       bool,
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
js_unread_len :: proc(js: ^Json_Streamer) -> int {
	return len(js.bs.mem_buf) - js.bs.mem_off if js.bs.file == nil else len(js.bs.buf) - js.bs.off
}

@(private = "file")
js_unread_slice :: proc(js: ^Json_Streamer) -> []u8 {
	return js.bs.mem_buf[js.bs.mem_off:] if js.bs.file == nil else js.bs.buf[js.bs.off:]
}

@(private = "file")
js_consume_bytes :: proc(js: ^Json_Streamer, n: int) {
	if js.bs.file == nil {
		js.bs.mem_off += n
	} else {
		js.bs.off += n
	}
}

@(private = "file")
js_refill :: proc(js: ^Json_Streamer) -> bool {
	if js.bs.eof || js.bs.file == nil { return false }
	if js.bs.before_read_fn != nil { js.bs.before_read_fn(js.bs.before_read_data) }
	if js.bs.flush_before_read != nil && js.bs.flush_before_read.cursor > 0 {
		_ = out_stream_flush(js.bs.flush_before_read)
	}
	if js.bs.off > 0 {
		if js.bs.off == len(js.bs.buf) {
			clear(&js.bs.buf)
			js.bs.off = 0
		} else {
			rem := len(js.bs.buf) - js.bs.off
			copy(js.bs.buf[:rem], js.bs.buf[js.bs.off:])
			resize(&js.bs.buf, rem)
			js.bs.off = 0
		}
	}
	chunk: [65536]u8 = ---
	n, err := os.read(js.bs.file, chunk[:])
	if n > 0 {
		if _, aerr := append(&js.bs.buf, ..chunk[:n]); aerr != nil {
			js.bs.err = aerr
			js.bs.eof = true
			return false
		}
		return true
	}
	if err != nil && err != io.Error.EOF && err != os.General_Error.Broken_Pipe {
		js.bs.err = err
	}
	js.bs.eof = true
	return false
}

@(private = "file")
js_next_byte :: proc(js: ^Json_Streamer) -> (b: u8, ok: bool) {
	if js.has_pending {
		js.has_pending = false
		return js.pending_byte, true
	}
	for js_unread_len(js) == 0 {
		if !js_refill(js) { return 0, false }
	}
	s := js_unread_slice(js)
	b = s[0]
	js_consume_bytes(js, 1)
	if b == '\n' {
		js.line += 1
		js.col = 0
	} else {
		js.col += 1
	}
	return b, true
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
js_fail :: proc(js: ^Json_Streamer, h: ^query.Heap, raw_msg: string, stderr_w: io.Writer, osink: ^Out_Stream, at_eof := false) -> (ev: query.Value, has: bool, fatal: bool) {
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
			fmt.wprintf(stderr_w, "stury: ignoring parse error: %s:%d:%d: %s\n", js.display, l, c, raw_msg)
		}
		delete(full_msg, js.alloc)
		json_streamer_clear_stack(js)
		if js.seq { js.seq_need_rs = true }
		js.had_err = true
		return query.ABSENT, false, false
	}
	if osink != nil { _ = out_stream_flush(osink) }
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: parse error: %s:%d:%d: %s\n", js.display, l, c, raw_msg)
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
					// Check for low surrogate pair `\uDC00..\uDFFF`.
					c1, ok1 := js_next_byte(js)
					if ok1 && c1 == '\\' {
						c2, ok2 := js_next_byte(js)
						if ok2 && c2 == 'u' {
							cp2, hok2, heof2 := js_read_hex4(js)
							if !hok2 { return "Unfinished string" if heof2 else "Invalid escape", heof2 }
							if cp2 >= 0xDC00 && cp2 <= 0xDFFF {
								r = rune(0x10000 + ((cp - 0xD800) << 10) + (cp2 - 0xDC00))
							} else {
								// Lone high surrogate followed by non-low `\uXXXX`: emit U+FFFD then second rune.
								b1, n1 := utf8.encode_rune(utf8.RUNE_ERROR)
								append(&js.str_buf, ..b1[:n1])
								r = utf8.RUNE_ERROR if (cp2 >= 0xD800 && cp2 <= 0xDFFF) else rune(cp2)
							}
						} else {
							b1, n1 := utf8.encode_rune(utf8.RUNE_ERROR)
							append(&js.str_buf, ..b1[:n1])
							if !ok2 { return "Unfinished string", true }
							switch c2 {
							case '"':  append(&js.str_buf, '"')
							case '\\': append(&js.str_buf, '\\')
							case '/':  append(&js.str_buf, '/')
							case 'b':  append(&js.str_buf, '\b')
							case 'f':  append(&js.str_buf, '\f')
							case 'n':  append(&js.str_buf, '\n')
							case 'r':  append(&js.str_buf, '\r')
							case 't':  append(&js.str_buf, '\t')
							case: return "Invalid escape", false
							}
							continue
						}
					} else {
						r = utf8.RUNE_ERROR
						if ok1 { js_unread_byte(js, c1) }
					}
				} else if cp >= 0xDC00 && cp <= 0xDFFF {
					r = utf8.RUNE_ERROR
				}
				eb, en := utf8.encode_rune(r)
				append(&js.str_buf, ..eb[:en])
			case:
				return "Invalid escape", false
			}
			continue
		}
		if c >= 0x80 {
			// Validate/read UTF-8 sequence.
			need := 0
			switch {
			case c & 0xE0 == 0xC0: need = 1
			case c & 0xF0 == 0xE0: need = 2
			case c & 0xF8 == 0xF0: need = 3
			case:
				// Replace invalid UTF-8 lead byte with U+FFFD (jq behavior).
				eb, en := utf8.encode_rune(utf8.RUNE_ERROR)
				append(&js.str_buf, ..eb[:en])
				continue
			}
			seq_b: [4]u8
			seq_b[0] = c
			got := 1
			for got <= need {
				nx, nok := js_next_byte(js)
				if !nok { return "Unfinished string", true }
				if nx & 0xC0 != 0x80 {
					js_unread_byte(js, nx)
					break
				}
				seq_b[got] = nx
				got += 1
			}
			if got == need + 1 {
				r, rsz := utf8.decode_rune(seq_b[:got])
				if r != utf8.RUNE_ERROR && rsz == got {
					append(&js.str_buf, ..seq_b[:got])
					continue
				}
			}
			eb, en := utf8.encode_rune(utf8.RUNE_ERROR)
			append(&js.str_buf, ..eb[:en])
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
js_parse_number :: proc(tok: []u8) -> (val: query.Value, ok: bool) {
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
	if !is_float {
		if s == "-0" { return query.double_value(-0.0), true }
		if iv, iok := strconv.parse_i64_of_base(s, 10); iok {
			return query.int_value(iv), true
		}
	}
	if fv, fok := strconv.parse_f64(s); fok {
		if math.is_inf(fv, 0) {
			return query.double_value(max(f64) if fv > 0 else -max(f64)), true
		}
		return query.double_value(fv), true
	}
	return query.NULL, false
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
				if nv, nok := js_parse_number(js.tok_buf[:]); nok {
					val, valid, is_num = nv, true, true
				}
			}
			if !valid {
				msg := "Invalid literal" if (c == 't' || c == 'f' || c == 'n') else "Invalid numeric literal"
				e, eh, ef := js_fail(js, h, msg, stderr_w, osink, hit_eof)
				if ef { js.eof = true; return query.NULL, false, true }
				if eh { return e, true, false }
				continue
			}
			if js.seq && is_num && len(js.stack) == 0 && !ended_ws {
				e, eh, ef := js_fail(js, h, "Potentially truncated top-level numeric value", stderr_w, osink, hit_eof)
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
						e, eh, ef := js_fail(js, h, "Expected separator between values", stderr_w, osink, false)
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
