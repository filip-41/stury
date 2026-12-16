package cli

import "base:runtime"
import "core:fmt"
import "core:io"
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

@(private)
Stream_Frame :: struct {
	is_obj:    bool,
	index:     i64,
	has_key:   bool,
	key:       string,
	seen_keys: map[string]struct{},
	state:     Stream_Frame_State,
}

@(private)
Json_Streamer :: struct {
	bs:            Byte_Stream,
	seq:           bool,
	stream_errors: bool,
	skip_bad:      bool,
	refuse_dups:   bool,
	max_depth:     int,
	display:       string,
	stack:         [dynamic]Stream_Frame,
	str_buf:       [dynamic]u8,
	tok_buf:       [dynamic]u8,
	line:            i64, // 1-based physical line number
	col:             i64, // 1-based column on current line
	bytes_read:      u64, // total input bytes consumed (feeds the query-output cap)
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
	eof:           bool,
	had_err:       bool,
	last_was_error: bool,
	framing_err:   bool,
	oom:           bool,
	err_msg:       string,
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
	refuse_dups := false,
) {
	js^ = {
		bs            = bs,
		seq           = seq,
		stream_errors = stream_errors,
		skip_bad      = skip_bad,
		refuse_dups   = refuse_dups,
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

@(private)
js_destroy_frame :: proc(js: ^Json_Streamer, f: ^Stream_Frame) {
	if f.has_key && f.key != "" {
		delete(f.key, js.alloc)
		f.key = ""
	}
	f.has_key = false
	if f.seen_keys != nil {
		for k in f.seen_keys {
			delete(k, js.alloc)
		}
		delete(f.seen_keys)
		f.seen_keys = nil
	}
}

@(private = "file")
json_streamer_clear_stack :: proc(js: ^Json_Streamer) {
	for &f in js.stack {
		js_destroy_frame(js, &f)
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
	byte_stream_close(&js.bs)
	js^ = {}
}

@(private)
js_reset_line_buf :: proc "contextless" (js: ^Json_Streamer) {
	js.line_head = 0
	js.line_len = 0
	js.line_dropped = 0
	js.line_reset_next = false
}

@(private = "file")
js_record_line_byte :: proc "contextless" (js: ^Json_Streamer, b: u8) {
	if b == '\n' {
		if js.line_reset_next { js_reset_line_buf(js) }
		js.line_reset_next = true
		return
	}
	if js.line_reset_next {
		js_reset_line_buf(js)
	}
	if js.line_len < len(js.line_buf) {
		js.line_buf[(js.line_head + js.line_len) & (len(js.line_buf) - 1)] = b
		js.line_len += 1
	} else {
		js.line_buf[js.line_head] = b
		js.line_head = (js.line_head + 1) & (len(js.line_buf) - 1)
		js.line_dropped += 1
	}
}

// Records a contiguous non-newline span into the 256-byte line ring buffer in 1-2 copies.
@(private = "file")
js_record_line_span :: proc "contextless" (js: ^Json_Streamer, span: []u8) {
	if len(span) == 0 { return }
	if js.line_reset_next {
		js_reset_line_buf(js)
	}
	cap_n := len(js.line_buf)
	n := len(span)
	if n >= cap_n {
		js.line_dropped += i64(js.line_len) + i64(n) - i64(cap_n)
		copy(js.line_buf[:], span[n - cap_n:])
		js.line_head = 0
		js.line_len = cap_n
		return
	}
	write_pos := (js.line_head + js.line_len) & (cap_n - 1)
	first := min(n, cap_n - write_pos)
	copy(js.line_buf[write_pos:write_pos + first], span[:first])
	if first < n {
		copy(js.line_buf[0:n - first], span[first:])
	}
	if js.line_len + n <= cap_n {
		js.line_len += n
	} else {
		overflow := js.line_len + n - cap_n
		js.line_head = (js.line_head + overflow) & (cap_n - 1)
		js.line_len = cap_n
		js.line_dropped += i64(overflow)
	}
}

@(private)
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
	js.bytes_read += 1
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

@(private)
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
js_make_event_pair :: proc(h: ^query.Heap, first, second: query.Value) -> (query.Value, query.Status) {
	ev, est := query.make_array(h, 2)
	if est != .Ok {
		query.release(h, first)
		query.release(h, second)
		return query.NULL, est
	}
	if query.append_owned(h, &ev, first) != .Ok || query.append_owned(h, &ev, second) != .Ok {
		query.release(h, ev)
		return query.NULL, .Error
	}
	return ev, .Ok
}

@(private)
js_make_leaf_event :: proc(js: ^Json_Streamer, h: ^query.Heap, val: query.Value) -> (query.Value, query.Status) {
	path, pst := js_build_path(js, h, false)
	if pst != .Ok {
		query.release(h, val)
		return query.NULL, pst
	}
	return js_make_event_pair(h, path, val)
}

@(private)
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
	ms, mst := query.text_value(h, msg)
	if mst != .Ok {
		query.release(h, path)
		return query.NULL, mst
	}
	return js_make_event_pair(h, ms, path)
}

@(private)
js_fail :: proc(js: ^Json_Streamer, h: ^query.Heap, raw_msg: string, stderr_w: io.Writer, osink: ^Out_Stream, at_eof := false, caret_back := -1) -> (ev: query.Value, has: bool, fatal: bool) {
	l, c := js.line, js.col
	if js.err_msg != "" { delete(js.err_msg, js.alloc); js.err_msg = "" }
	resync :: proc(js: ^Json_Streamer) {
		json_streamer_clear_stack(js)
		if js.seq {
			js.seq_need_rs = true
			return
		}
		// Resync to the next line so trailing tokens from the broken line don't cascade errors.
		for {
			nx, nok := js_next_byte(js)
			if !nok || nx == '\n' { break }
		}
	}
	fmt_full :: proc(js: ^Json_Streamer, raw_msg: string, l, c: i64, at_eof: bool) -> string {
		eof_s := " at EOF" if at_eof else ""
		suffix := " (need RS to resync)" if js.seq else ""
		return fmt.aprintf("%s%s at line %d, column %d%s", raw_msg, eof_s, l, c, suffix, allocator = js.alloc)
	}
	if js.stream_errors {
		js.last_was_error = true
		full_msg := fmt_full(js, raw_msg, l, c, at_eof)
		res, st := js_make_error_event(js, h, full_msg)
		delete(full_msg, js.alloc)
		resync(js)
		if st != .Ok { return query.NULL, false, true }
		return res, true, false
	}
	ignoring := js.seq || js.skip_bad
	if osink != nil { _ = out_stream_flush(osink) }
	if stderr_w.procedure != nil {
		prefix := "ignoring parse error" if ignoring else "parse error"
		snip_buf: [1024]u8
		if snip, has_snip := js_format_snippet(js, snip_buf[:], at_eof, caret_back); has_snip {
			fmt.wprintf(stderr_w, "stury: %s: %s:%d:%d: %s\n%s", prefix, js.display, l, c, raw_msg, snip)
		} else {
			fmt.wprintf(stderr_w, "stury: %s: %s:%d:%d: %s\n", prefix, js.display, l, c, raw_msg)
		}
	}
	js.had_err = true
	if ignoring {
		resync(js)
		return query.ABSENT, false, false
	}
	js.err_msg = fmt_full(js, raw_msg, l, c, at_eof)
	json_streamer_clear_stack(js)
	js.eof = true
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
Js_Hex_Status :: enum u8 { Ok, Eof, Seq_Rs, Bad }

@(private = "file")
js_read_hex4 :: proc(js: ^Json_Streamer) -> (u32, Js_Hex_Status) {
	val := u32(0)
	for _ in 0 ..< 4 {
		c, ok := js_next_byte(js)
		if !ok { return 0, .Eof }
		if js.seq && c == 0x1e { js_unread_byte(js, c); return 0, .Seq_Rs }
		d, dok := js_hex_val(c)
		if !dok {
			if c == '\n' { js_unread_byte(js, c) }
			return 0, .Bad
		}
		val = (val << 4) | d
	}
	return val, .Ok
}

@(private = "file")
js_hex_err :: proc "contextless" (st: Js_Hex_Status) -> (string, bool) {
	#partial switch st {
	case .Eof:    return "Unfinished string", true
	case .Seq_Rs: return "Truncated value", false
	}
	return "Invalid escape", false
}

@(private = "file")
js_append_byte :: #force_inline proc(js: ^Json_Streamer, b: u8) -> bool {
	if _, err := append(&js.str_buf, b); err != nil {
		js.oom = true
		return false
	}
	return true
}

@(private = "file")
js_append_bytes :: #force_inline proc(js: ^Json_Streamer, data: []u8) -> bool {
	if _, err := append(&js.str_buf, ..data); err != nil {
		js.oom = true
		return false
	}
	return true
}

// Reads a JSON string after the opening '"', writing decoded UTF-8 into `js.str_buf`.
@(private)
js_read_string :: proc(js: ^Json_Streamer) -> (err_msg: string, at_eof: bool) {
	clear(&js.str_buf)
	for {
		if !js.has_pending {
			rem := byte_stream_unread(&js.bs)
			if len(rem) > 0 {
				i := 0
				for i < len(rem) {
					ch := rem[i]
					if ch < 0x20 || ch >= 0x80 || ch == '"' || ch == '\\' {
						break
					}
					i += 1
				}
				if i > 0 {
					if !js_append_bytes(js, rem[:i]) { return "", false }
				}
				closed := i < len(rem) && rem[i] == '"'
				adv := i + (1 if closed else 0)
				if adv > 0 {
					byte_stream_consume(&js.bs, adv)
					js.bytes_read += u64(adv)
					js.col += i64(adv)
					js_record_line_span(js, rem[:adv])
				}
				if closed { return "", false }
			}
		}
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
			if c == '\n' { js_unread_byte(js, c) }
			return "Invalid string: control characters from U+0000 through U+001F must be escaped", false
		}
		if c == '\\' {
			e, eok := js_next_byte(js)
			if !eok { return "Unfinished string", true }
			if js.seq && e == 0x1e { js_unread_byte(js, e); return "Truncated value", false }
			switch e {
			case '"':  if !js_append_byte(js, '"')  { return "", false }
			case '\\': if !js_append_byte(js, '\\') { return "", false }
			case '/':  if !js_append_byte(js, '/')  { return "", false }
			case 'b':  if !js_append_byte(js, '\b') { return "", false }
			case 'f':  if !js_append_byte(js, '\f') { return "", false }
			case 'n':  if !js_append_byte(js, '\n') { return "", false }
			case 'r':  if !js_append_byte(js, '\r') { return "", false }
			case 't':  if !js_append_byte(js, '\t') { return "", false }
			case 'u':
				cp, hst := js_read_hex4(js)
				if hst != .Ok { return js_hex_err(hst) }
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
					cp2, hst2 := js_read_hex4(js)
					if hst2 != .Ok { return js_hex_err(hst2) }
					if cp2 < 0xDC00 || cp2 > 0xDFFF {
						return "Invalid escape", false
					}
					r = rune(0x10000 + ((cp - 0xD800) << 10) + (cp2 - 0xDC00))
				} else if cp >= 0xDC00 && cp <= 0xDFFF {
					return "Invalid escape", false
				}
				eb, en := utf8.encode_rune(r)
				if !js_append_bytes(js, eb[:en]) { return "", false }
			case:
				if e == '\n' { js_unread_byte(js, e) }
				return "Invalid escape", false
			}
			continue
		}
		if c >= 0x80 {
			// Validate UTF-8 sequences (matching the non-stream JSON reader).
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
			if !js_append_bytes(js, seq_b[:need + 1]) { return "", false }
			continue
		}
		if !js_append_byte(js, c) { return "", false }
	}
}
