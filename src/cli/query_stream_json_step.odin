package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/query"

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

@(private = "file")
js_record_obj_key :: proc(js: ^Json_Streamer, top: ^Stream_Frame, raw_key: string) -> (dup: bool) {
	if js.refuse_dups {
		if top.seen_keys == nil {
			top.seen_keys = make(map[string]struct{}, 8, js.alloc)
		}
		if raw_key in top.seen_keys {
			top.key = strings.clone(raw_key, js.alloc)
			top.has_key = true
			top.state = .Expect_Val
			return true
		}
		top.seen_keys[strings.clone(raw_key, js.alloc)] = {}
	}
	top.key = strings.clone(raw_key, js.alloc)
	top.has_key = true
	top.state = .After_Key
	return false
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
	js.last_was_error = false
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
				// Malformed BOM.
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
				if !js.skip_bad && !js.stream_errors {
					if osink != nil { _ = out_stream_flush(osink) }
					_ = report_seq_missing_rs(stderr_w, js.display)
					js.framing_err, js.had_err, js.eof = true, true, true
					return query.NULL, false, true
				}
				// Text before first RS.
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
					js_destroy_frame(js, top)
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
					js_destroy_frame(js, top)
					pop(&js.stack)
					empty_arr, st := query.make_array(h, 0)
					if st != .Ok { return query.NULL, false, true }
					lev, lst := js_make_leaf_event(js, h, empty_arr)
					js_after_value(js)
					if lst != .Ok { return query.NULL, false, true }
					return lev, true, false
				}
				if c == '}' && top.is_obj {
					js_destroy_frame(js, top)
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
					_ = js_record_obj_key(js, top, string(js.str_buf[:]))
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
				if js_record_obj_key(js, top, string(js.str_buf[:])) {
					e, eh, ef := js_fail(js, h, "Duplicate key", stderr_w, osink, false)
					if ef { js.eof = true; return query.NULL, false, true }
					if eh { return e, true, false }
					continue
				}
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
			if hit_eof && len(js.stack) > 0 {
				// A container cut at EOF has no complete final value. jq suppresses the pending leaf; emitting it
				// fabricates a value that was never valid (e.g. `[1,2` -> `[[1],2]`, `{"a":1` -> `[["a"],1]`).
				query.release(h, val)
				js.eof = true
				e, eh, ef := js_fail(js, h, "Unfinished JSON term", stderr_w, osink, true)
				if ef { return query.NULL, false, true }
				if eh { return e, true, false }
				return query.ABSENT, false, false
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
