package toml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Reads the statements of a text into a `Table_Tree`: keys, headers, comments, and statement framing.

@(private)
Open_Container :: struct {
	id:        u32,
	prev_last: u32, // previous `parent.last` for `$VALIDATE` anonymous array-element unlink
	side_used: int, // `t.indexed + t.owned_len` when opened, for `$VALIDATE` subtree reclaim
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
	final:      bool,             // the window `src` is ends the text, as a whole text's does
	own:        bool,             // a key's name is copied out of `src`, which a text in pieces may not keep
	skip_notes: bool,             // validate with node budget: skip comment/notes allocation
	parts:      [dynamic]Part,
	stack:     [dynamic]Open_Container,
}

@(private)
parser_init :: proc(p: ^Parser, src: []u8, v11: bool, max_depth: u64, max_nodes: u64, init_cap: int, tree_allocator: runtime.Allocator, mem_budget: u64 = 0, seed: u64 = 0) -> bool {
	p^ = Parser{src = src, pos = spell.bom_length(src), v11 = v11, last = NIL, final = true}
	if !tree_init(&p.tree, src, u32(min(max_depth, u64(max(u32)))), max_nodes, init_cap, tree_allocator, mem_budget, seed) {
		return false
	}
	err: runtime.Allocator_Error
	p.parts, err = make([dynamic]Part, 0, 4, tree_allocator)
	if err != nil || cap(p.parts) == 0 {
		parser_destroy(p)
		return false
	}
	p.stack, err = make([dynamic]Open_Container, 0, 8, tree_allocator)
	if err != nil || cap(p.stack) == 0 {
		parser_destroy(p)
		return false
	}
	return true
}

@(private)
parser_destroy :: proc(p: ^Parser) {
	delete(p.parts)
	delete(p.stack)
	tree_destroy(&p.tree)
	p.parts, p.stack = nil, nil
}

@(private)
fault :: proc "contextless" (p: ^Parser, at: int, kind: tape.Fault_Kind, detail: Detail) -> bool {
	p.fail = hook.bad(at, kind, detail)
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
	case .Too_Many_Nodes:
		p.fail = hook.walk_result(u64(at), hook.WALK_NODES)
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

@(private = "file")
give_heads :: #force_no_inline proc(p: ^Parser, id: u32) {
	if id != 0 && p.last == NIL {
		dir_end := p.pending
		for i in p.pending ..< u32(len(p.tree.comments)) {
			c := p.tree.comments[i]
			if !config.is_file_header_comment(p.src[c.lo : c.lo + u64(c.n)]) {
				break
			}
			dir_end = i + 1
		}
		if dir_end > p.pending {
			root := notes_for(&p.tree, 0)
			root.head, root.heads = 0, dir_end
			p.pending = dir_end
			if p.pending == u32(len(p.tree.comments)) {
				return
			}
		}
	}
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
			next, v := line_end(src, k)
			if v != 0 {
				p.pos = k
				p.fail = v
				return false
			}
			when !VALIDATE {
				p.pos = k
				root_heads(p)
				p.inline_ok = false
			}
			k = next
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
@(private = "file")
comment :: #force_no_inline proc(p: ^Parser, $VALIDATE: bool) -> bool #no_bounds_check {
	end, v := scan_comment(p.src, p.pos)
	if v != 0 {
		p.fail = v
		return false
	}
	when !VALIDATE {
		if intrinsics.expect(!p.skip_notes, true) {
			if u64(end - p.pos) > u64(max(u32)) {
				return fault(p, p.pos, .Too_Wide, .None)
			}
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
	}
	p.pos = end
	return true
}

// Gives the comments no node has taken to the root when no statement came before them and the line that ends at
// `p.pos` is blank: the text's head comment runs to its last blank line before the first statement.
@(private = "file")
root_heads :: #force_inline proc(p: ^Parser) {
	if intrinsics.expect(len(p.tree.nodes) == 1 && p.pending != u32(len(p.tree.comments)), false) {
		root_heads_of_blank_line(p)
	}
}

@(private = "file")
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

// Judges (and under `CONSUME_NL`, consumes) the end of a statement.
@(private = "file")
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

@(private = "file")
end_of_line_slow :: #force_no_inline proc(p: ^Parser, $VALIDATE, $CONSUME_NL: bool) -> bool #no_bounds_check {
	blanks(p, false, VALIDATE) or_return
	src := p.src
	k := p.pos
	if k >= len(src) {
		return true
	}
	if src[k] == '\n' || src[k] == '\r' {
		next, v := line_end(src, k)
		if v != 0 {
			p.fail = v
			return false
		}
		when CONSUME_NL {
			p.pos = next
			when !VALIDATE {
				p.inline_ok = false
			}
		} else {
			_ = next
		}
		return true
	}
	return fault(p, k, .Bad_Char, .Expected_Line_End)
}

@(private)
bare_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	return BARE_BYTES[b] != 0
}

@(private = "file", rodata)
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

@(private = "file")
quoted_key :: #force_no_inline proc(p: ^Parser, c: u8) -> (part: Part, ok: bool) #no_bounds_check {
	src := p.src
	lo := p.pos
	end: int
	escaped, clean: bool
	v: hook.Walk_Result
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
	if err != nil || len(buf) == 0 {
		return {}, no_memory(p)
	}
	text, _ := text_decoded(src, tok, buf, nil)
	return Part{tok, text, true}, true
}

// The key part of token `tok` named `name`, a slice of the text, which the part holds a copy of when the text is read
// in pieces.
@(private = "file")
name_part :: #force_inline proc(p: ^Parser, tok: tape.Token, name: string) -> (part: Part, ok: bool) {
	if intrinsics.expect(!p.own, true) {
		return Part{tok, name, false}, true
	}
	return name_copy(p, tok, name)
}

@(private = "file")
name_copy :: #force_no_inline proc(p: ^Parser, tok: tape.Token, name: string) -> (part: Part, ok: bool) #no_bounds_check {
	buf, err := runtime.arena_alloc(&p.tree.names, uint(max(len(name), 1)), 1)
	if err != nil || len(buf) == 0 {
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
equals :: #force_inline proc(p: ^Parser) -> bool #no_bounds_check {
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
		id, created, r := dotted_step(&p.tree, cur, &p.parts[i], u64(part_at(p.parts[i + 1])), VALIDATE)
		refused(p, r, part_at(p.parts[i])) or_return
		if created && first == NIL {
			first = id
		}
		cur = id
	}
	last := &p.parts[len(p.parts) - 1]
	id, r := leaf_key(&p.tree, cur, last, VALIDATE)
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
	if n, err := append(&p.parts, first); err != nil || n == 0 {
		return no_memory(p)
	}
	for p.pos < len(p.src) && p.src[p.pos] == '.' {
		p.pos += 1
		skip_ws(p)
		part := simple_key(p) or_return
		if n, err := append(&p.parts, part); err != nil || n == 0 {
			return no_memory(p)
		}
		skip_ws(p)
	}
	return true
}

// Reads a key (single or dotted), `=`, and inserts its value slot into `table`.
@(private)
key_slot :: #force_inline proc(p: ^Parser, table: u32, $VALIDATE: bool) -> (slot: u32, ok: bool) #no_bounds_check {
	part := simple_key(p) or_return
	skip_ws(p)
	if intrinsics.expect(p.pos < len(p.src) && p.src[p.pos] == '=', true) {
		p.pos += 1
		skip_ws(p)
		id, r := leaf_key(&p.tree, table, &part, VALIDATE)
		refused(p, r, part_at(part)) or_return
		when !VALIDATE {
			take_heads(p, id)
		}
		return id, true
	}
	key_path_rest(p, part) or_return
	equals(p) or_return
	return add_member(p, table, VALIDATE)
}

// Reads a `key = value` statement into the current table, inlining scalar values without entering `value_tree`.
@(private = "file")
key_value :: proc(p: ^Parser, $VALIDATE: bool) -> bool #no_bounds_check {
	slot := key_slot(p, p.cur, VALIDATE) or_return
	src := p.src
	lo := p.pos
	if intrinsics.expect(lo < len(src), true) {
		c := src[lo]
		if intrinsics.expect(c != '[' && c != '{', true) {
			scan_scalar_into(p, slot, c, VALIDATE) or_return
			when !VALIDATE {
				p.last, p.inline_ok = slot, true
			}
			return true
		}
	}
	return value_tree(p, slot, VALIDATE)
}

@(private = "file")
finish_header :: #force_inline proc(p: ^Parser, id: u32, r: Tree_Refusal, at: int, heads: bool, $VALIDATE: bool) -> bool {
	refused(p, r, at) or_return
	// Comments above a header defining a table whose key a walk already gave go to the next node made.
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

// Reads a `[header]` or `[[header]]` statement and makes its table current.
// Single-key headers bypass `p.parts` and check `p.tree.last_aot` directly on `[[header]]`.
@(private = "file")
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
			return finish_header(p, id, r, part_at(first), true, VALIDATE)
		}
		p.pos += 1
		id, heads, r := header_leaf(&p.tree, 0, &first, u64(p.pos), VALIDATE)
		return finish_header(p, id, r, part_at(first), heads, VALIDATE)
	}
	return header_dotted(p, first, start, array, VALIDATE)
}

@(private = "file")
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
		id, r := header_step(&p.tree, cur, &p.parts[i], u64(part_at(p.parts[i + 1])), VALIDATE)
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
		id, heads, r = header_leaf(&p.tree, cur, last, u64(p.pos), VALIDATE)
	}
	return finish_header(p, id, r, part_at(last^), heads, VALIDATE)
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
