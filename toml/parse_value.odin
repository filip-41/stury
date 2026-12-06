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
			if p.tree.nodes[n.parent].meta.kind == .Array {
				// Anonymous element of an enclosing inline array: drop `top` and all descendants.
				(^runtime.Raw_Dynamic_Array)(&p.tree.nodes).len = int(top)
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

// Scans a non-container scalar starting at `p.pos` (whose first byte is `c`).
// When `!VALIDATE && WRITE_NODE`, stores the token into `p.tree.nodes[id].value`.
// Numbers skip the duplicate terminator check because `scan_num_or_dt` already verified `end == len(src) || terminator(src[end])`.
@(private)
scan_scalar_into :: #force_inline proc(p: ^Parser, id: u32, c: u8, $VALIDATE, $WRITE_NODE: bool) -> bool #no_bounds_check {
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
			if u64(text_hi - text_lo) > u64(max(u32)) {
				return fault(p, lo, .Too_Wide, .None)
			}
			when !VALIDATE && WRITE_NODE {
				p.tree.nodes[id].value = {u64(text_lo), u32(text_hi - text_lo), .String, .Value, string_spelling(.Multiline_Double, escaped)}
			} else {
				_ = escaped
			}
			p.pos = end
			if end < len(src) && !terminator(src[end]) {
				return fault(p, end, .Bad_Char, .After_Value)
			}
			return true
		}
		end, escaped, clean, v := scan_string(src, lo, p.v11, false)
		if intrinsics.expect(v != 0, false) {
			p.fail = v
			return false
		}
		text_len := end - lo - 2
		if intrinsics.expect(u64(text_len) > u64(max(u32)), false) {
			return fault(p, lo, .Too_Wide, .None)
		}
		when !VALIDATE && WRITE_NODE {
			p.tree.nodes[id].value = {u64(lo + 1), u32(text_len), .String, .Value, string_spelling(.Double, escaped, clean)}
		} else {
			_, _ = escaped, clean
		}
		p.pos = end
		if intrinsics.expect(end < len(src) && !terminator(src[end]), false) {
			return fault(p, end, .Bad_Char, .After_Value)
		}
		return true
	case '\'':
		multi := lo + 2 < len(src) && src[lo + 1] == '\'' && src[lo + 2] == '\''
		end: int
		clean: bool
		v: Verdict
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
		if u64(text_hi - text_lo) > u64(max(u32)) {
			return fault(p, lo, .Too_Wide, .None)
		}
		when !VALIDATE && WRITE_NODE {
			p.tree.nodes[id].value = {u64(text_lo), u32(text_hi - text_lo), .String, .Value, string_spelling(style, false, clean)}
		} else {
			_, _ = style, clean
		}
		p.pos = end
		if end < len(src) && !terminator(src[end]) {
			return fault(p, end, .Bad_Char, .After_Value)
		}
		return true
	case '0' ..= '9', '-', '+', 'i', 'n':
		end, kind, spelling, is_dt, v := scan_num_or_dt(src, lo, p.v11, true)
		if intrinsics.expect(v != 0, false) {
			p.fail = v
			return false
		}
		if intrinsics.expect(u64(end - lo) > u64(max(u32)), false) {
			return fault(p, lo, .Too_Wide, .None)
		}
		when !VALIDATE && WRITE_NODE {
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
		when !VALIDATE && WRITE_NODE {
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

// Opens an array (`[`) or inline table (`{`) on node `id` and pushes it onto `p.stack`.
@(private = "file")
open_inline_container :: #force_inline proc(p: ^Parser, id: u32, c: u8, $VALIDATE: bool) -> bool #no_bounds_check {
	lo := p.pos
	n := &p.tree.nodes[id]
	if n.depth + 1 > p.tree.max_depth {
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
	if n_added, err := append(&p.stack, Open_Container{id = id, side_used = p.tree.indexed + p.tree.owned_len}); err != nil || n_added == 0 {
		return no_memory(p)
	}
	return true
}

// Reads the value of node `id` and the arrays and inline tables in it. Inlines `next_member` and comma skipping.
@(private)
value_tree :: #force_no_inline proc(p: ^Parser, id: u32, $VALIDATE: bool) -> bool #no_bounds_check {
	src := p.src
	base := len(p.stack)
	cur := id
	opened := false
	for {
		if !opened {
			if p.pos >= len(src) {
				return fault(p, len(src), .Truncated, .Expected_Value)
			}
			c := src[p.pos]
			if c == '[' || c == '{' {
				open_inline_container(p, cur, c, VALIDATE) or_return
				opened = true
			} else {
				scan_scalar_into(p, cur, c, VALIDATE, true) or_return
				when !VALIDATE {
					p.last, p.inline_ok = cur, true
				}
			}
		}
		if opened {
			top := p.stack[len(p.stack) - 1].id
			array := p.tree.nodes[top].meta.kind == .Array
			// Fast skip whitespace/newlines before first element.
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
				when VALIDATE {
					if c != '[' && c != '{' {
						scan_scalar_into(p, 0, c, true, false) or_return
						opened = false
					} else {
						slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar}, true)
						refused(p, r, p.pos) or_return
						cur, opened = slot, false
						continue
					}
				} else {
					slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar}, false)
					refused(p, r, p.pos) or_return
					take_heads(p, slot)
					if c != '[' && c != '{' {
						scan_scalar_into(p, slot, c, false, true) or_return
						p.last, p.inline_ok = slot, true
						opened = false
					} else {
						cur, opened = slot, false
						continue
					}
				}
			} else {
				slot := inline_table_member(p, top, VALIDATE) or_return
				cur, opened = slot, false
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
			// Fast path: immediate `,` or `]`/`}` skips `blanks`.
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
			// Skip single space after `,` directly when next byte starts a value/key.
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
				when VALIDATE {
					if c != '[' && c != '{' {
						scan_scalar_into(p, 0, c, true, false) or_return
						continue
					}
					slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar}, true)
					refused(p, r, p.pos) or_return
					cur = slot
					break
				} else {
					slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar}, false)
					refused(p, r, p.pos) or_return
					take_heads(p, slot)
					if c != '[' && c != '{' {
						scan_scalar_into(p, slot, c, false, true) or_return
						p.last, p.inline_ok = slot, true
						continue
					}
					cur = slot
					break
				}
			}
			slot := inline_table_member(p, top, VALIDATE) or_return
			cur = slot
			break
		}
	}
}

@(private = "file")
inline_table_member :: #force_inline proc(p: ^Parser, top: u32, $VALIDATE: bool) -> (slot: u32, ok: bool) #no_bounds_check {
	part := simple_key(p) or_return
	skip_ws(p)
	if intrinsics.expect(p.pos < len(p.src) && p.src[p.pos] == '=', true) {
		p.pos += 1
		skip_ws(p)
		id, r := leaf_key(&p.tree, top, &part, VALIDATE)
		refused(p, r, part_at(part)) or_return
		when !VALIDATE {
			take_heads(p, id)
		}
		return id, true
	}
	key_path_rest(p, part) or_return
	equals(p) or_return
	return add_member(p, top, VALIDATE)
}
