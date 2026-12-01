package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Reads the statements of a text into a `Table_Tree`. The statements of a text are keys with values and table headers,
// one to a line, and a value may hold arrays and inline tables inside one another. An explicit stack of open
// containers reads those, so nesting costs the heap and not the call stack. The parser allocates in the context's
// allocator.

@(private)
Open_Container :: struct {
	id:        u32,
	side_used: int, // `t.indexed + t.owned_len` when opened, for safe `$VALIDATE` subtree reclaim
}

@(private)
Parser :: struct {
	src:       []u8,
	pos:       int,
	v11:       bool,
	tree:      Table_Tree,
	cur:       u32,              // the table the statements add to
	fail:      hook.Walk_Result, // the fault, 0 for none
	pending:   u32,              // the first comment no node has taken
	last:      u32,              // the value that most recently ended, which a comment on its line belongs to
	inline_ok: bool,             // no line end has passed since `last` ended
	done:      bool,             // the text's end was read
	final:     bool,             // the window `src` is ends the text, as a whole text's does
	own:       bool,             // a key's name is copied out of `src`, which a text in pieces may not keep
	parts:     [dynamic]Part,
	stack:     [dynamic]Open_Container,
}

@(private)
parser_init :: proc(p: ^Parser, src: []u8, v11: bool, max_depth: u64, init_cap: int, tree_allocator: runtime.Allocator) -> bool {
	p^ = Parser{src = src, v11 = v11, last = NIL, final = true}
	if !tree_init(&p.tree, src, u32(min(max_depth, u64(max(u32)))), init_cap, tree_allocator) {
		return false
	}
	err: runtime.Allocator_Error
	p.parts, err = make([dynamic]Part, 0, 4, tree_allocator)
	if err != nil {
		return false
	}
	p.stack, err = make([dynamic]Open_Container, 0, 8, tree_allocator)
	return err == nil
}

@(private)
parser_destroy :: proc(p: ^Parser) {
	delete(p.parts)
	delete(p.stack)
	tree_destroy(&p.tree)
}

@(private)
fault :: proc "contextless" (p: ^Parser, at: int, kind: tape.Fault_Kind, detail: Detail) -> bool {
	p.fail = bad(at, kind, detail)
	return false
}

@(private, cold)
no_memory :: proc "contextless" (p: ^Parser) -> bool {
	p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
	return false
}

// Turns the tree's refusal `r` of an insertion at byte `at` into its fault, and returns whether there was none.
@(private)
refused :: proc "contextless" (p: ^Parser, r: Tree_Refusal, at: int) -> bool {
	switch r {
	case .None:      return true
	case .Redefined: return fault(p, at, .Bad_Char, .Redefined_Table)
	case .Duplicate: return fault(p, at, .Bad_Char, .Duplicate_Key)
	case .Inline:    return fault(p, at, .Bad_Char, .Extends_Inline)
	case .Static:    return fault(p, at, .Bad_Char, .Extends_Array)
	case .Not_Table: return fault(p, at, .Bad_Char, .Not_Table)
	case .Too_Deep:
		p.fail = hook.walk_result(u64(at), hook.WALK_TOO_DEEP)
		return false
	case .No_Memory: return no_memory(p)
	}
	return false
}

// Gives the comments above the next node to node `id`.
@(private)
take_heads :: #force_inline proc(p: ^Parser, id: u32) {
	if intrinsics.expect(u32(len(p.tree.comments)) != p.pending, false) {
		give_heads(p, id)
	}
}

@(private)
give_heads :: #force_no_inline proc(p: ^Parser, id: u32) {
	n := notes_for(&p.tree, id)
	n.head, n.heads = p.pending, u32(len(p.tree.comments)) - p.pending
	p.pending = u32(len(p.tree.comments))
}

@(private)
skip_ws :: #force_inline proc "contextless" (p: ^Parser) #no_bounds_check {
	src := p.src
	k := p.pos
	for k < len(src) && (src[k] == ' ' || src[k] == '\t') {
		k += 1
	}
	p.pos = k
}

// Passes white space and comments, and line ends when `newlines`. A comment on the line where the last value ended is
// that value's, and any other waits for the node that follows.
@(private)
blanks :: proc(p: ^Parser, newlines: bool, $VALIDATE: bool) -> bool #no_bounds_check {
	src := p.src
	k := p.pos
	for k < len(src) {
		switch src[k] {
		case ' ', '\t':
			k += 1
		case '#':
			p.pos = k
			comment(p, VALIDATE) or_return
			k = p.pos
		case '\n', '\r':
			if !newlines {
				p.pos = k
				return true
			}
			if src[k] == '\r' && (k + 1 >= len(src) || src[k + 1] != '\n') {
				p.pos = k
				return fault(p, k, .Bad_Char, .Lone_Cr)
			}
			when !VALIDATE {
				p.pos = k
				root_heads(p)
				p.inline_ok = false
			}
			k += 2 if src[k] == '\r' else 1
		case:
			p.pos = k
			return true
		}
	}
	p.pos = k
	return true
}

// Takes the comment whose `#` is at `p.pos`: the inline comment of the value that ended on its line, else one that
// waits for the node that follows. Under `VALIDATE`, validates the comment bytes without storing notes.
@(private)
comment :: #force_no_inline proc(p: ^Parser, $VALIDATE: bool) -> bool #no_bounds_check {
	end, v := scan_comment(p.src, p.pos)
	if v != 0 {
		p.fail = v
		return false
	}
	when !VALIDATE {
		c := Comment{u64(p.pos), u32(end - p.pos)}
		if p.inline_ok && p.last != NIL {
			p.tree.inlines += 1
			if !reserve_notes(&p.tree) {
				return no_memory(p)
			}
			notes_for(&p.tree, p.last).inline = c
		} else if !push_comment(&p.tree, c) {
			return no_memory(p)
		}
	}
	p.pos = end
	return true
}

// Gives the comments no node has taken to the root when no statement came before them and the line that ends at
// `p.pos` is blank: the text's head comment runs to its last blank line before the first statement.
@(private)
root_heads :: #force_inline proc(p: ^Parser) {
	if intrinsics.expect(len(p.tree.nodes) == 1 && p.pending != u32(len(p.tree.comments)), false) {
		root_heads_of_blank_line(p)
	}
}

@(private)
root_heads_of_blank_line :: #force_no_inline proc(p: ^Parser) #no_bounds_check {
	i := p.pos
	for i > 0 && (p.src[i - 1] == ' ' || p.src[i - 1] == '\t') {
		i -= 1
	}
	if i > 0 && p.src[i - 1] == '\n' {
		root := notes_for(&p.tree, 0)
		root.head, root.heads = 0, u32(len(p.tree.comments))
		p.pending = root.heads
	}
}

// Judges (and under `CONSUME_NL`, consumes) the end of a statement: fast-paths immediate `\n` without calling `blanks`.
@(private)
end_of_line :: #force_inline proc(p: ^Parser, $VALIDATE, $CONSUME_NL: bool) -> bool #no_bounds_check {
	src := p.src
	k := p.pos
	if intrinsics.expect(k < len(src) && src[k] == '\n', true) {
		when CONSUME_NL {
			p.pos = k + 1
			when !VALIDATE {
				p.inline_ok = false
			}
		}
		return true
	}
	return end_of_line_slow(p, VALIDATE, CONSUME_NL)
}

@(private)
end_of_line_slow :: #force_no_inline proc(p: ^Parser, $VALIDATE, $CONSUME_NL: bool) -> bool #no_bounds_check {
	blanks(p, false, VALIDATE) or_return
	src := p.src
	k := p.pos
	if k >= len(src) {
		return true
	}
	if src[k] == '\n' {
		when CONSUME_NL {
			p.pos = k + 1
			when !VALIDATE {
				p.inline_ok = false
			}
		}
		return true
	}
	if src[k] == '\r' {
		if k + 1 < len(src) && src[k + 1] == '\n' {
			when CONSUME_NL {
				p.pos = k + 2
				when !VALIDATE {
					p.inline_ok = false
				}
			}
			return true
		}
		return fault(p, k, .Bad_Char, .Lone_Cr)
	}
	return fault(p, k, .Bad_Char, .Expected_Line_End)
}

@(private)
bare_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return BARE_BYTES[b] != 0
}

@(private, rodata)
BARE_BYTES := [256]u8 {
	'a' ..= 'z' = 1,
	'A' ..= 'Z' = 1,
	'0' ..= '9' = 1,
	'_' = 1,
	'-' = 1,
}

// Reads one key at the position. A quoted key is a basic or literal string on one line, whose token's span leaves its
// quotes out.
@(private)
simple_key :: #force_inline proc(p: ^Parser) -> (part: Part, ok: bool) #no_bounds_check {
	src := p.src
	lo := p.pos
	if intrinsics.expect(lo < len(src), true) {
		c := src[lo]
		if intrinsics.expect(bare_byte(c), true) {
			end := lo + 1
			for end < len(src) && bare_byte(src[end]) {
				end += 1
			}
			if intrinsics.expect(u64(end - lo) > u64(max(u32)), false) {
				return {}, fault(p, lo, .Too_Wide, .None)
			}
			p.pos = end
			return name_part(p, tape.Token{u64(lo), u32(end - lo), .String, .Key, 0}, string(src[lo:end]))
		}
		if c == '"' || c == '\'' {
			return quoted_key(p, c)
		}
		return {}, fault(p, lo, .Bad_Char, .Expected_Key)
	}
	return {}, fault(p, len(src), .Truncated, .Expected_Key)
}

@(private)
quoted_key :: #force_no_inline proc(p: ^Parser, c: u8) -> (part: Part, ok: bool) #no_bounds_check {
	src := p.src
	lo := p.pos
	end: int
	escaped, clean: bool
	v: Verdict
	if c == '"' {
		end, escaped, clean, v = scan_string(src, lo, p.v11, false)
	} else {
		end, escaped, clean, v = scan_string(src, lo, p.v11, true)
	}
	if v != 0 {
		p.fail = v
		return {}, false
	}
	p.pos = end
	if u64(end - lo - 2) > u64(max(u32)) {
		return {}, fault(p, lo, .Too_Wide, .None)
	}
	tok := tape.Token{u64(lo + 1), u32(end - lo - 2), .String, .Key, string_spelling(.Double if c == '"' else .Single, escaped, clean)}
	if !escaped {
		return name_part(p, tok, string(src[lo + 1:end - 1]))
	}
	buf, err := runtime.arena_alloc(&p.tree.names, uint(max(end - lo - 2, 1)), 1)
	if err != nil {
		return {}, no_memory(p)
	}
	text, _ := text_decoded(src, tok, buf, nil)
	return Part{tok, text, true}, true
}

// The key part of token `tok` named `name`, a slice of the text, which the part holds a copy of when the text is read
// in pieces.
@(private)
name_part :: #force_inline proc(p: ^Parser, tok: tape.Token, name: string) -> (part: Part, ok: bool) {
	if intrinsics.expect(!p.own, true) {
		return Part{tok, name, false}, true
	}
	return name_copy(p, tok, name)
}

@(private)
name_copy :: #force_no_inline proc(p: ^Parser, tok: tape.Token, name: string) -> (part: Part, ok: bool) #no_bounds_check {
	buf, err := runtime.arena_alloc(&p.tree.names, uint(max(len(name), 1)), 1)
	if err != nil {
		return {}, no_memory(p)
	}
	copy(buf, name)
	return Part{tok, string(buf[:len(name)]), true}, true
}

// The first byte of key part `part`, its opening quote for a quoted key, where a fault of the key is.
@(private)
part_at :: #force_inline proc "contextless" (part: Part) -> int {
	return int(part.tok.lo) - int(part.tok.spelling & tape.SPELLING_QUOTED != 0)
}

// Reads `=` and the white space after it.
@(private)
equals :: proc(p: ^Parser) -> bool #no_bounds_check {
	if p.pos >= len(p.src) || p.src[p.pos] != '=' {
		return fault(p, p.pos, .Bad_Char, .Expected_Equals)
	}
	p.pos += 1
	skip_ws(p)
	return true
}

// Adds the member `p.parts` names to table `table`, a dotted key's tables on the way. Returns the new value slot. The
// comments above go to the first node the key made.
@(private)
add_member :: proc(p: ^Parser, table: u32, $VALIDATE: bool) -> (slot: u32, ok: bool) #no_bounds_check {
	cur, first := table, NIL
	for i in 0 ..< len(p.parts) - 1 {
		id, created, r := dotted_step(&p.tree, cur, &p.parts[i], u64(part_at(p.parts[i + 1])))
		refused(p, r, part_at(p.parts[i])) or_return
		if created && first == NIL {
			first = id
		}
		cur = id
	}
	last := &p.parts[len(p.parts) - 1]
	id, r := leaf_key(&p.tree, cur, last)
	refused(p, r, part_at(last^)) or_return
	when !VALIDATE {
		take_heads(p, first if first != NIL else id)
	}
	return id, true
}

// Reads the remainder of a dotted key into `p.parts` starting from its first `part` (already scanned, whitespace skipped).
@(private)
key_path_rest :: #force_no_inline proc(p: ^Parser, first: Part) -> bool #no_bounds_check {
	clear(&p.parts)
	if _, err := append(&p.parts, first); err != nil {
		return no_memory(p)
	}
	for p.pos < len(p.src) && p.src[p.pos] == '.' {
		p.pos += 1
		skip_ws(p)
		part := simple_key(p) or_return
		if _, err := append(&p.parts, part); err != nil {
			return no_memory(p)
		}
		skip_ws(p)
	}
	return true
}

// Reads a `key = value` statement into the current table, taking a direct single-key path when `=` follows immediately
// and inlining scalar values without entering `value_tree`.
@(private)
key_value :: proc(p: ^Parser, $VALIDATE: bool) -> bool #no_bounds_check {
	part := simple_key(p) or_return
	skip_ws(p)
	slot: u32
	if intrinsics.expect(p.pos < len(p.src) && p.src[p.pos] == '=', true) {
		p.pos += 1
		skip_ws(p)
		r: Tree_Refusal
		slot, r = leaf_key(&p.tree, p.cur, &part)
		refused(p, r, part_at(part)) or_return
		when !VALIDATE {
			take_heads(p, slot)
		}
	} else {
		key_path_rest(p, part) or_return
		equals(p) or_return
		slot = add_member(p, p.cur, VALIDATE) or_return
	}
	// Inline scalar value fast path: call `value_tree` ONLY for `[` or `{`.
	src := p.src
	lo := p.pos
	if intrinsics.expect(lo < len(src), true) {
		c := src[lo]
		if intrinsics.expect(c != '[' && c != '{', true) {
			scan_scalar_into(p, slot, c, VALIDATE, true) or_return
			when !VALIDATE {
				p.last, p.inline_ok = slot, true
			}
			return true
		}
	}
	return value_tree(p, slot, VALIDATE)
}

// Reads a `[header]` or `[[header]]` statement and makes its table current.
// Single-key headers bypass `p.parts` and check `p.tree.last_aot` directly on `[[header]]`.
@(private)
header :: proc(p: ^Parser, $VALIDATE: bool) -> bool #no_bounds_check {
	src := p.src
	start := p.pos
	p.pos += 1
	array := p.pos < len(src) && src[p.pos] == '['
	if array {
		p.pos += 1
	}
	skip_ws(p)
	first := simple_key(p) or_return
	skip_ws(p)
	if intrinsics.expect(p.pos < len(src) && src[p.pos] == ']', true) {
		if array {
			if p.pos + 1 >= len(src) || src[p.pos + 1] != ']' {
				return fault(p, p.pos + 1, .Truncated if p.pos + 1 >= len(src) else .Bad_Char, .Expected_Close)
			}
			p.pos += 2
			id: u32
			r: Tree_Refusal
			ext := p.tree.last_aot
			if ext != NIL && node_name(&p.tree, ext) == first.name {
				id, r = array_leaf_known(&p.tree, ext, u64(p.pos), VALIDATE)
			} else {
				id, r = array_leaf(&p.tree, 0, &first, u64(start), u64(p.pos), VALIDATE)
			}
			refused(p, r, part_at(first)) or_return
			when !VALIDATE {
				take_heads(p, id)
				p.last, p.inline_ok = id, true
			}
			p.cur = id
			return true
		}
		p.pos += 1
		id, heads, r := header_leaf(&p.tree, 0, &first, u64(p.pos))
		refused(p, r, part_at(first)) or_return
		when !VALIDATE {
			if heads {
				take_heads(p, id)
			}
			p.last, p.inline_ok = id, true
		} else {
			_ = heads
		}
		p.cur = id
		return true
	}
	return header_dotted(p, first, start, array, VALIDATE)
}

@(private)
header_dotted :: #force_no_inline proc(p: ^Parser, first: Part, start: int, array: bool, $VALIDATE: bool) -> bool #no_bounds_check {
	src := p.src
	key_path_rest(p, first) or_return
	for _ in 0 ..< 1 + int(array) {
		if p.pos >= len(src) || src[p.pos] != ']' {
			return fault(p, p.pos, .Truncated if p.pos >= len(src) else .Bad_Char, .Expected_Close)
		}
		p.pos += 1
	}
	cur := u32(0)
	for i in 0 ..< len(p.parts) - 1 {
		id, r := header_step(&p.tree, cur, &p.parts[i], u64(part_at(p.parts[i + 1])))
		refused(p, r, part_at(p.parts[i])) or_return
		cur = id
	}
	last := &p.parts[len(p.parts) - 1]
	id: u32
	r: Tree_Refusal
	heads := true
	if array {
		id, r = array_leaf(&p.tree, cur, last, u64(start), u64(p.pos), VALIDATE)
	} else {
		id, heads, r = header_leaf(&p.tree, cur, last, u64(p.pos))
	}
	refused(p, r, part_at(last^)) or_return
	// The comments above a header that defines a table whose key a walk already gave go to the next node made.
	when !VALIDATE {
		if heads {
			take_heads(p, id)
		}
		p.last, p.inline_ok = id, true
	}
	p.cur = id
	return true
}

// Gives pending comments as foot comments of `id`.
@(private)
take_foots :: #force_inline proc(p: ^Parser, id: u32) {
	if foots := u32(len(p.tree.comments)) - p.pending; foots > 0 {
		n := notes_for(&p.tree, id)
		n.foot, n.foots = p.pending, foots
	}
	p.pending = u32(len(p.tree.comments))
}

// Ends the innermost open array or inline table at its closing byte.
// Under `VALIDATE`, reclaims closed subtree nodes when no index/owned entries were added while open.
@(private)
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
		end, kind, spelling, is_dt, v := scan_num_or_dt(src, lo, p.v11)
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
@(private)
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
	if _, err := append(&p.stack, Open_Container{id = id, side_used = p.tree.indexed + p.tree.owned_len}); err != nil {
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
						slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar})
						refused(p, r, p.pos) or_return
						cur, opened = slot, false
						continue
					}
				} else {
					slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar})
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
					slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar})
					refused(p, r, p.pos) or_return
					cur = slot
					break
				} else {
					slot, r := add_node(&p.tree, top, nil, {}, {kind = .Scalar})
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

@(private)
inline_table_member :: #force_inline proc(p: ^Parser, top: u32, $VALIDATE: bool) -> (slot: u32, ok: bool) #no_bounds_check {
	part := simple_key(p) or_return
	skip_ws(p)
	if intrinsics.expect(p.pos < len(p.src) && p.src[p.pos] == '=', true) {
		p.pos += 1
		skip_ws(p)
		id, r := leaf_key(&p.tree, top, &part)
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

// The first byte of the text from `lo`, past one byte order mark there.
@(private)
text_start :: #force_inline proc "contextless" (src: []u8, lo: int) -> int {
	return lo + spell.bom_length(src[lo:])
}

// Reads the whole text into `p.tree`. Returns false with `p.fail` set at the first fault.
@(private)
parse_rest :: proc(p: ^Parser, $VALIDATE: bool) -> bool {
	for !p.done {
		statement(p, VALIDATE, true) or_return
	}
	return true
}

// Reads the next statement into `p.tree`, or sets `p.done` at the text's end. Every node a statement makes is whole
// once it returns, but for the tables a later header or dotted key can still add to.
@(private)
statement :: proc(p: ^Parser, $VALIDATE, $CONSUME_NL: bool) -> bool #no_bounds_check {
	src := p.src
	k := p.pos
	if intrinsics.expect(k < len(src), true) {
		c := src[k]
		if intrinsics.expect(bare_byte(c), true) {
			key_value(p, VALIDATE) or_return
			return end_of_line(p, VALIDATE, CONSUME_NL)
		}
		if c == '[' {
			header(p, VALIDATE) or_return
			return end_of_line(p, VALIDATE, CONSUME_NL)
		}
	}
	blanks(p, true, VALIDATE) or_return
	if p.pos >= len(src) {
		// The comments past the last member end the table open at the text's end, the root when no header opened one.
		when !VALIDATE {
			take_foots(p, p.cur)
		}
		p.done = true
		return true
	}
	if src[p.pos] == '[' {
		header(p, VALIDATE) or_return
	} else {
		key_value(p, VALIDATE) or_return
	}
	return end_of_line(p, VALIDATE, CONSUME_NL)
}
