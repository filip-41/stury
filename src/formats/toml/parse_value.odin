package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Scalar scanning and iterative inline array / inline table parsing for `Parser`.

// Ends the innermost open array or inline table at its closing byte.
// Under `VALIDATE`, reclaims closed subtree nodes when no index/owned entries were added while open.
@(private = "file")
close_top :: #force_inline proc(p: ^Parser, $VALIDATE: bool) #no_bounds_check {
	frame := pop(&p.stack)
	top := frame.id
	when VALIDATE {
		p.pos += 1
		if p.tree.indexed + p.tree.owned_len == frame.side_used {
			n := &p.tree.nodes[top]
			if parent := &p.tree.nodes[n.parent]; parent.meta.kind == .Array {
				// Anonymous element of an enclosing inline array: drop `top`, all descendants, and unlink from `parent`.
				(^runtime.Raw_Dynamic_Array)(&p.tree.nodes).len = int(top)
				if parent.last == top {
					parent.last = frame.prev_last
					if frame.prev_last != NIL {
						p.tree.nodes[frame.prev_last].next = NIL
					} else {
						parent.first = NIL
					}
					if parent.count > 0 {
						parent.count -= 1
					}
				}
			} else {
				// Keyed inline table/array: keep `top` (with `.inline` / `.Array` intact) and drop its children.
				(^runtime.Raw_Dynamic_Array)(&p.tree.nodes).len = int(top + 1)
				n.first = NIL
				n.last = NIL
				n.count = 0
				n.bloom = 0
			}
		}
	} else {
		take_foots(p, top)
		n := &p.tree.nodes[top]
		n.value.n = u32(u64(p.pos) - n.value.lo)
		p.pos += 1
		p.last, p.inline_ok = top, true
	}
}

@(private = "file")
finish_string :: #force_inline proc(p: ^Parser, id: u32, lo, text_lo, text_hi, end: int, style: tape.Style, escaped, clean: bool, $VALIDATE: bool) -> bool #no_bounds_check {
	text_len := text_hi - text_lo
	if intrinsics.expect(u64(text_len) > u64(max(u32)), false) {
		return fault(p, lo, .Too_Wide, .None)
	}
	when !VALIDATE {
		p.tree.nodes[id].value = {u64(text_lo), u32(text_len), .String, .Value, string_spelling(style, escaped, clean)}
	} else {
		_, _, _ = style, escaped, clean
	}
	p.pos = end
	if intrinsics.expect(end < len(p.src) && !terminator(p.src[end]), false) {
		return fault(p, end, .Bad_Char, .After_Value)
	}
	return true
}

@(private = "file")
array_element :: #force_inline proc(p: ^Parser, top: u32, c: u8, $VALIDATE: bool) -> (slot: u32, is_container: bool, prev_last: u32, ok: bool) #no_bounds_check {
	when VALIDATE {
		if c != '[' && c != '{' {
			scan_scalar_into(p, 0, c, true) or_return
			return 0, false, NIL, true
		}
		prev_last = p.tree.nodes[top].last
		r: Tree_Refusal
		slot, r = add_node(&p.tree, top, nil, {}, {kind = .Scalar}, true, 0)
		refused(p, r, p.pos) or_return
		return slot, true, prev_last, true
	} else {
		r: Tree_Refusal
		slot, r = add_node(&p.tree, top, nil, {}, {kind = .Scalar}, false, 0)
		refused(p, r, p.pos) or_return
		take_heads(p, slot)
		if c != '[' && c != '{' {
			scan_scalar_into(p, slot, c, false) or_return
			p.last, p.inline_ok = slot, true
			return slot, false, NIL, true
		}
		return slot, true, NIL, true
	}
}

// Scans a non-container scalar starting at `p.pos` (whose first byte is `c`).
// When `!VALIDATE`, stores the token into `p.tree.nodes[id].value`.
// Numbers skip the duplicate terminator check because `scan_num_or_dt` already verified `end == len(src) || terminator(src[end])`.
@(private)
scan_scalar_into :: #force_inline proc(p: ^Parser, id: u32, c: u8, $VALIDATE: bool) -> bool #no_bounds_check {
	src := p.src
	lo := p.pos
	switch c {
	case '"':
		if intrinsics.expect(lo + 2 < len(src) && src[lo + 1] == '"' && src[lo + 2] == '"', false) {
			end, escaped, v := scan_multiline(src, lo, false, p.v11)
			if v != 0 {
				p.fail = v
				return false
			}
			text_lo, text_hi := string_text(src, lo, end, true)
			return finish_string(p, id, lo, text_lo, text_hi, end, .Multiline_Double, escaped, false, VALIDATE)
		}
		end, escaped, clean, v := scan_string(src, lo, p.v11, false)
		if intrinsics.expect(v != 0, false) {
			p.fail = v
			return false
		}
		return finish_string(p, id, lo, lo + 1, end - 1, end, .Double, escaped, clean, VALIDATE)
	case '\'':
		multi := lo + 2 < len(src) && src[lo + 1] == '\'' && src[lo + 2] == '\''
		end: int
		clean: bool
		v: hook.Walk_Result
		style: tape.Style
		if multi {
			end, _, v = scan_multiline(src, lo, true, p.v11)
			style = .Multiline_Single
		} else {
			end, _, clean, v = scan_string(src, lo, p.v11, true)
			style = .Single
		}
		if v != 0 {
			p.fail = v
			return false
		}
		text_lo, text_hi := string_text(src, lo, end, multi)
		return finish_string(p, id, lo, text_lo, text_hi, end, style, false, clean, VALIDATE)
	case '0' ..= '9', '-', '+', 'i', 'n':
		end, kind, spelling, is_dt, v := scan_num_or_dt(src, lo, p.v11)
		if intrinsics.expect(v != 0, false) {
			p.fail = v
			return false
		}
		if intrinsics.expect(u64(end - lo) > u64(max(u32)), false) {
			return fault(p, lo, .Too_Wide, .None)
		}
		when !VALIDATE {
			p.tree.nodes[id].value = {u64(lo), u32(end - lo), kind, .Value, spelling}
			if is_dt {
				p.tree.has_date = true
			}
		} else {
			_, _ = kind, spelling
		}
		p.pos = end
		if is_dt && end < len(src) && !terminator(src[end]) {
			return fault(p, end, .Bad_Char, .After_Value)
		}
		return true
	case 't', 'f':
		word := "true" if c == 't' else "false"
		if lo + len(word) > len(src) || string(src[lo:lo + len(word)]) != word {
			return fault(p, lo, .Bad_Char, .Expected_Value)
		}
		end := lo + len(word)
		when !VALIDATE {
			p.tree.nodes[id].value = {u64(lo), u32(len(word)), .True if c == 't' else .False, .Value, 0}
		}
		p.pos = end
		if end < len(src) && !terminator(src[end]) {
			return fault(p, end, .Bad_Char, .After_Value)
		}
		return true
	}
	return fault(p, lo, .Bad_Char, .Expected_Value)
}

@(private = "file")
open_inline_container :: #force_inline proc(p: ^Parser, id: u32, c: u8, $VALIDATE: bool, prev_last := NIL) -> bool #no_bounds_check {
	lo := p.pos
	n := &p.tree.nodes[id]
	if n.depth >= p.tree.max_depth {
		p.fail = hook.walk_result(u64(lo), hook.WALK_TOO_DEEP)
		return false
	}
	n.value = tape.Token{lo = u64(lo), kind = .Array if c == '[' else .Object, spelling = STYLE_INLINE}
	n.meta.kind = .Array if c == '[' else .Table
	n.meta.inline = c == '{'
	p.tree.deepest = max(p.tree.deepest, n.depth)
	p.pos = lo + 1
	when !VALIDATE {
		p.inline_ok = false
	}
	if n_added, err := append(&p.stack, Open_Container{id = id, prev_last = prev_last, side_used = p.tree.indexed + p.tree.owned_len}); err != nil || n_added == 0 {
		return no_memory(p)
	}
	return true
}

// Reads the value of node `id` and the arrays and inline tables in it.
@(private)
value_tree :: #force_no_inline proc(p: ^Parser, id: u32, $VALIDATE: bool) -> bool #no_bounds_check {
	src := p.src
	base := len(p.stack)
	cur := id
	prev_last := NIL
	opened := false
	for {
		if !opened {
			if p.pos >= len(src) {
				return fault(p, len(src), .Truncated, .Expected_Value)
			}
			c := src[p.pos]
			if c == '[' || c == '{' {
				open_inline_container(p, cur, c, VALIDATE, prev_last) or_return
				prev_last = NIL
				opened = true
			} else {
				scan_scalar_into(p, cur, c, VALIDATE) or_return
				when !VALIDATE {
					p.last, p.inline_ok = cur, true
				}
			}
		}
		if opened {
			top := p.stack[len(p.stack) - 1].id
			array := p.tree.nodes[top].meta.kind == .Array
			blanks(p, array || p.v11, VALIDATE) or_return
			if p.pos >= len(src) {
				return fault(p, len(src), .Truncated, .Expected_Close)
			}
			c := src[p.pos]
			if c == (']' if array else '}') {
				close_top(p, VALIDATE)
			} else if c == ',' {
				return fault(p, p.pos, .Bad_Char, .Expected_Value)
			} else if array {
				slot, is_cont, pl := array_element(p, top, c, VALIDATE) or_return
				if is_cont {
					cur, prev_last, opened = slot, pl, false
					continue
				}
				opened = false
			} else {
				slot := key_slot(p, top, VALIDATE) or_return
				cur, prev_last, opened = slot, NIL, false
				continue
			}
		}
		// A value has ended, and the open containers around it expect a comma or their close.
		opened = false
		for {
			if len(p.stack) == base {
				return true
			}
			top := p.stack[len(p.stack) - 1].id
			array := p.tree.nodes[top].meta.kind == .Array
			if p.pos < len(src) {
				c0 := src[p.pos]
				if c0 != ',' && c0 != ']' && c0 != '}' {
					blanks(p, array || p.v11, VALIDATE) or_return
				}
			}
			if p.pos >= len(src) {
				return fault(p, len(src), .Truncated, .Expected_Close)
			}
			c := src[p.pos]
			if c == (']' if array else '}') {
				close_top(p, VALIDATE)
				continue
			}
			if c != ',' {
				return fault(p, p.pos, .Bad_Char, .Expected_Comma)
			}
			p.pos += 1
			if p.pos < len(src) && src[p.pos] == ' ' {
				p.pos += 1
			}
			if p.pos < len(src) {
				c1 := src[p.pos]
				if c1 == ' ' || c1 == '\t' || c1 == '\n' || c1 == '\r' || c1 == '#' {
					blanks(p, array || p.v11, VALIDATE) or_return
				}
			}
			if p.pos >= len(src) {
				return fault(p, len(src), .Truncated, .Expected_Close)
			}
			c = src[p.pos]
			if c == (']' if array else '}') {
				if !array && !p.v11 {
					return fault(p, p.pos, .Bad_Char, .Trailing_Comma)
				}
				close_top(p, VALIDATE)
				continue
			}
			if c == ',' {
				return fault(p, p.pos, .Bad_Char, .Expected_Value)
			}
			if array {
				slot, is_cont, pl := array_element(p, top, c, VALIDATE) or_return
				if !is_cont {
					continue
				}
				cur, prev_last = slot, pl
				break
			}
			slot := key_slot(p, top, VALIDATE) or_return
			cur, prev_last = slot, NIL
			break
		}
	}
}
