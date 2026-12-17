package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

@(private = "file")
js_is_delim :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
		c == '{' || c == '}' || c == '[' || c == ']' || c == ':' || c == ',' || c == '"' || c == 0x1e
}

@(private = "file")
js_parse_number :: proc(h: ^query.Heap, tok: []u8, alloc: runtime.Allocator) -> (val: query.Value, ok: bool, oom: bool) {
	num, valid := spell.number_strict(tok, 0, u64(len(tok)))
	if !valid { return query.NULL, false, false }
	if num.kind == .Int && string(tok) != "-0" {
		return query.int_value(i64(num.bits)), true, false
	}
	// Preserve exact big integers, `-0`, and decimal/exponent spelling via a JSON tape `.Node`.
	tok_copy, cerr := slice.clone(tok, alloc)
	if cerr != nil { return query.NULL, false, true }
	dv, berr, mem_ok := build_doc_val(h, tok_copy, engine.spec_of_id(.Json), {}, alloc, owns_src = true)
	if berr != nil || !mem_ok {
		delete(tok_copy, alloc)
		return query.NULL, false, !mem_ok
	}
	return dv, true, false
}

@(private = "file")
js_after_value :: proc(js: ^Json_Streamer) {
	if len(js.stack) > 0 {
		js.stack[len(js.stack) - 1].state = .After_Val
	}
}

@(private = "file")
js_fail_oom :: proc(js: ^Json_Streamer, h: ^query.Heap, stderr_w: io.Writer, osink: ^Out_Stream) -> (query.Value, bool, bool) {
	js.eof = true
	js.oom = true
	if osink != nil { _ = out_stream_flush(osink) }
	if stderr_w.procedure != nil {
		_ = print_tape_error(stderr_w, js.display, tape.Exceeded{at = tape.NO_BYTE, kind = .Memory}, nil, nil)
	}
	if h != nil { _ = query.fail(h, .Memory, .None) }
	return query.NULL, false, true
}

@(private = "file")
js_record_obj_key :: proc(js: ^Json_Streamer, top: ^Stream_Frame, raw_key: string) -> (dup: bool) {
	if js.refuse_dups {
		if top.seen_keys == nil {
			m, merr := make(map[string]struct{}, 8, js.alloc)
			if merr != nil { js.oom = true; return false }
			top.seen_keys = m
		}
		if raw_key in top.seen_keys {
			k, err := strings.clone(raw_key, js.alloc)
			if err != nil { js.oom = true; return false }
			top.key = k
			top.has_key = true
			top.state = .Expect_Val
			return true
		}
		sk, serr := strings.clone(raw_key, js.alloc)
		if serr != nil { js.oom = true; return false }
		if rerr := reserve(&top.seen_keys, len(top.seen_keys) + 1); rerr != nil {
			delete(sk, js.alloc)
			js.oom = true
			return false
		}
		top.seen_keys[sk] = {}
	}
	k, kerr := strings.clone(raw_key, js.alloc)
	if kerr != nil { js.oom = true; return false }
	top.key = k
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
		if !ok0 {
			if js.bs.budget_exceeded { return js_fail_oom(js, h, stderr_w, osink) }
			js.eof = true
			return query.ABSENT, false, false
		}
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
					js.seq_need_rs, js.in_seq_rec = false, true
					if ef || eh { return e, eh, ef }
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
						if ef || eh { return e, eh, ef }
						return query.ABSENT, false, false
					}
					if nx == 0x1e {
						js.seq_need_rs, js.in_seq_rec = false, true
						break
					}
				}
				continue
			}
			break
		}

		if !ok {
			if js.bs.budget_exceeded { return js_fail_oom(js, h, stderr_w, osink) }
			js.eof = true
			if len(js.stack) > 0 {
				e, eh, ef := js_fail(js, h, "Unfinished JSON term", stderr_w, osink, true)
				if ef || eh { return e, eh, ef }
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
						top.has_key, top.state = false, .Expect_Key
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
					if cst != .Ok { return js_fail_oom(js, h, stderr_w, osink) }
					return cev, true, false
				}
				msg := "Unmatched ']' in the middle of an object" if (c == ']' && top.is_obj) else
					"Unmatched '}' in the middle of an array" if (c == '}' && !top.is_obj) else
					"Object keys must be strings" if (c == ':' && top.is_obj) else
					"Expected separator between values"
				if e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false); ef || eh { return e, eh, ef }
				continue

			case .After_Key:
				if c == ':' {
					top.state = .Expect_Val
					continue
				}
				msg := "Objects must consist of key:value pairs" if c == '}' else "Expected separator between values"
				if e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false); ef || eh { return e, eh, ef }
				continue

			case .Start, .Expect_Key:
				if top.state == .Start {
					if (c == ']' && !top.is_obj) || (c == '}' && top.is_obj) {
						is_obj := top.is_obj
						js_destroy_frame(js, top)
						pop(&js.stack)
						empty: query.Value
						st: query.Status
						if is_obj { empty, st = query.make_object(h, 0) } else { empty, st = query.make_array(h, 0) }
						if st != .Ok { return js_fail_oom(js, h, stderr_w, osink) }
						lev, lst := js_make_leaf_event(js, h, empty)
						js_after_value(js)
						if lst != .Ok { return js_fail_oom(js, h, stderr_w, osink) }
						return lev, true, false
					}
					if !top.is_obj {
						// Array .Start with non-']': fall through to parse element value.
						break
					}
				}
				if c != '"' {
					msg: string
					if top.state == .Start {
						msg = "Expected value before ','" if c == ',' else
							"Expected string key after '{', not '['" if c == '[' else
							"Expected string key after '{', not '{'" if c == '{' else
							"Object keys must be strings"
					} else {
						msg = "Expected another key:value pair" if c == '}' else
							"Expected string key after ',' in object, not '['" if c == '[' else
							"Expected string key after ',' in object, not '{'" if c == '{' else
							"Object keys must be strings"
					}
					if e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false); ef || eh { return e, eh, ef }
					continue
				}
				serr, seof := js_read_string(js)
				if js.oom || js.bs.budget_exceeded { return js_fail_oom(js, h, stderr_w, osink) }
				if serr != "" {
					if e, eh, ef := js_fail(js, h, serr, stderr_w, osink, seof); ef || eh { return e, eh, ef }
					continue
				}
				dup := js_record_obj_key(js, top, string(js.str_buf[:]))
				if js.oom { return js_fail_oom(js, h, stderr_w, osink) }
				if dup {
					if e, eh, ef := js_fail(js, h, "Duplicate key", stderr_w, osink, false); ef || eh { return e, eh, ef }
				}
				continue

			case .Expect_Val:
				msg: string
				if c == ']' && !top.is_obj {
					msg = "Expected another array element"
				} else if c == '}' && top.is_obj {
					msg = "Missing value in key:value pair"
				} else if c == ',' {
					msg = "Expected value before ','"
				}
				if msg != "" {
					if e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false); ef || eh { return e, eh, ef }
					continue
				}
			}
		}

		// Parse a JSON value starting with byte `c`.
		switch c {
		case '[', '{':
			if len(js.stack) >= js.max_depth {
				if e, eh, ef := js_fail(js, h, "Exceeds depth limit for parsing", stderr_w, osink, false); ef || eh { return e, eh, ef }
				continue
			}
			if _, aerr := append(&js.stack, Stream_Frame{is_obj = (c == '{'), state = .Start}); aerr != nil {
				return js_fail_oom(js, h, stderr_w, osink)
			}
			continue

		case '"':
			serr, seof := js_read_string(js)
			if js.oom || js.bs.budget_exceeded { return js_fail_oom(js, h, stderr_w, osink) }
			if serr != "" {
				if e, eh, ef := js_fail(js, h, serr, stderr_w, osink, seof); ef || eh { return e, eh, ef }
				continue
			}
			sv, st := query.text_value(h, string(js.str_buf[:]))
			if st != .Ok { return js_fail_oom(js, h, stderr_w, osink) }
			lev, lst := js_make_leaf_event(js, h, sv)
			js_after_value(js)
			if lst != .Ok { return js_fail_oom(js, h, stderr_w, osink) }
			return lev, true, false

		case ']', '}', ':', ',':
			msg := "Unmatched ']' at the top-level" if c == ']' else
				"Unmatched '}' at the top-level" if c == '}' else
				"':' not as part of an object" if c == ':' else
				"Expected value before ','"
			if e, eh, ef := js_fail(js, h, msg, stderr_w, osink, false); ef || eh { return e, eh, ef }
			continue

		case:
			// Primitive token: number, true, false, null, or invalid token.
			clear(&js.tok_buf)
			if _, aerr := append(&js.tok_buf, c); aerr != nil { return js_fail_oom(js, h, stderr_w, osink) }
			hit_eof := false
			ended_ws := false
			for {
				nx, nok := js_next_byte(js)
				if !nok {
					if js.bs.budget_exceeded { return js_fail_oom(js, h, stderr_w, osink) }
					hit_eof = true
					break
				}
				if js_is_delim(nx) {
					ended_ws = (nx == ' ' || nx == '\t' || nx == '\r' || nx == '\n')
					js_unread_byte(js, nx)
					break
				}
				if _, aerr := append(&js.tok_buf, nx); aerr != nil { return js_fail_oom(js, h, stderr_w, osink) }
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
				nv, nok, noom := js_parse_number(h, js.tok_buf[:], js.alloc)
				if noom { return js_fail_oom(js, h, stderr_w, osink) }
				if nok { val, valid, is_num = nv, true, true }
			}
			if !valid {
				msg := "Invalid literal" if (c == 't' || c == 'f' || c == 'n') else "Invalid numeric literal"
				tok_back := len(js.tok_buf) + (0 if (hit_eof || js.line_reset_next) else 1)
				if e, eh, ef := js_fail(js, h, msg, stderr_w, osink, hit_eof, caret_back = tok_back); ef || eh { return e, eh, ef }
				continue
			}
			if js.seq && is_num && len(js.stack) == 0 && !ended_ws {
				query.release(h, val)
				tok_back := len(js.tok_buf) + (0 if (hit_eof || js.line_reset_next) else 1)
				if e, eh, ef := js_fail(js, h, "Potentially truncated top-level numeric value", stderr_w, osink, hit_eof, caret_back = tok_back); ef || eh { return e, eh, ef }
				continue
			}
			if hit_eof && len(js.stack) > 0 {
				// A container cut at EOF has no complete final value. jq suppresses the pending leaf; emitting it
				// fabricates a value that was never valid (e.g. `[1,2` -> `[[1],2]`, `{"a":1` -> `[["a"],1]`).
				query.release(h, val)
				js.eof = true
				if e, eh, ef := js_fail(js, h, "Unfinished JSON term", stderr_w, osink, true); ef || eh { return e, eh, ef }
				return query.ABSENT, false, false
			}
			if len(js.stack) > 0 && ended_ws {
				// Inside a container, verify the next non-whitespace byte is a valid delimiter before emitting,
				// so `{"k":[1   tru]}` fails before emitting the `1` leaf (matching jq).
				for {
					nx, nok := js_next_byte(js)
					if !nok {
						if js.bs.budget_exceeded {
							query.release(h, val)
							return js_fail_oom(js, h, stderr_w, osink)
						}
						break
					}
					if nx == ' ' || nx == '\t' || nx == '\r' || nx == '\n' { continue }
					js_unread_byte(js, nx)
					if nx != ',' && nx != ']' && nx != '}' {
						query.release(h, val)
						if e, eh, ef := js_fail(js, h, "Expected separator between values", stderr_w, osink, false, caret_back = 1); ef || eh { return e, eh, ef }
						continue loop
					}
					break
				}
			}
			lev, lst := js_make_leaf_event(js, h, val)
			js_after_value(js)
			if lst != .Ok { return js_fail_oom(js, h, stderr_w, osink) }
			return lev, true, false
		}
	}
}
