package hcl

import "base:intrinsics"
import "base:runtime"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// HCL2 parser building the canonical HCL2 JSON-spec tree (`Hcl_Tree`).
// Uses an explicit `config.Frame_Stack(Parse_Frame)` so nested blocks, tuples, and objects
// parse with O(1) native call stack up to full `Budget.depth = 10_000` (and beyond).

@(private)
Parser :: struct {
	src:       []u8,
	pos:       int,
	tree:      Hcl_Tree,
	labels:    [dynamic]Key_Span,
	fail:      hook.Walk_Result,
	templates: bool, // a committed quoted string or heredoc held a live `${...}` / `%{...}` template
}

@(private)
parser_init :: proc(p: ^Parser, src: []u8, max_depth, max_nodes, seed: u64, allocator: runtime.Allocator, pre_size := true) -> bool {
	when size_of(int) > size_of(u32) {
		if u64(len(src)) > u64(max(u32)) {
			return false
		}
	}
	p^ = {
		src = src,
		pos = spell.bom_length(src),
	}
	p.labels.allocator = allocator
	return tree_init(&p.tree, src, max_depth, max_nodes, seed, allocator, pre_size)
}

@(private)
parser_destroy :: proc(p: ^Parser) {
	delete(p.labels)
	tree_destroy(&p.tree)
	p^ = {}
}

// Translates a `Tree_Refusal` at byte offset `at` into `p.fail`.
@(private = "file")
fail_tree :: proc "contextless" (p: ^Parser, at: int, ref: Tree_Refusal) -> bool {
	switch ref {
	case .None:
		return true
	case .Duplicate:
		p.fail = hook.bad(at, .Duplicate_Key, Detail.Duplicate_Key)
	case .Label_Arity:
		p.fail = hook.bad(at, .Bad_Char, Detail.Label_Arity)
	case .Too_Deep:
		p.fail = hook.walk_result(u64(at), hook.WALK_TOO_DEEP)
	case .Too_Many_Nodes:
		p.fail = hook.walk_result(u64(at), hook.WALK_NODES)
	case .No_Memory:
		p.fail = hook.walk_result(u64(at), hook.WALK_NO_MEMORY)
	}
	return false
}

// Reports whether `pos` starts `\n` or `\r\n` (does NOT treat bare `\r` as a line break).
@(private)
is_line_break :: #force_inline proc "contextless" (src: []u8, pos: int) -> bool #no_bounds_check {
	if pos >= len(src) {
		return false
	}
	if src[pos] == '\n' {
		return true
	}
	return src[pos] == '\r' && pos + 1 < len(src) && src[pos + 1] == '\n'
}

// Scans a `#` or `//` single-line comment starting at `p.pos`, validating UTF-8 and stopping before `\n` or `\r\n` or EOF.
@(private)
scan_line_comment :: proc "contextless" (p: ^Parser, lead: u8) -> (c: Comment, ok: bool) #no_bounds_check {
	start := p.pos
	cur := start + int(lead)
	for cur < len(p.src) {
		end, bad_at, trunc, _, cok := config.scan_comment_line(p.src, cur, false)
		if !cok {
			p.fail = hook.bad(bad_at, .Truncated if trunc else .Bad_Char, Detail.Cut_Utf8 if trunc else Detail.Invalid_Utf8)
			return {}, false
		}
		cur = end
		// Bare `\r` not followed by `\n` stays inside the comment line rather than splitting it.
		if cur < len(p.src) && p.src[cur] == '\r' && !(cur + 1 < len(p.src) && p.src[cur + 1] == '\n') {
			cur += 1
			continue
		}
		break
	}
	p.pos = cur
	return {lo = u32(start), n = u32(cur - start), spelling = tape.fact_spelling(lead, 0)}, true
}

// Scans a `/* ... */` block comment starting at `p.pos`, validating UTF-8 and rejecting unterminated comments.
@(private)
scan_block_comment :: proc "contextless" (p: ^Parser) -> (c: Comment, ok: bool) #no_bounds_check {
	start := p.pos
	cur := start + 2
	n := len(p.src)
	for cur < n {
		rel := kernel.index_byte(p.src[cur:], '*')
		if rel < 0 {
			p.fail = hook.bad(start, .Truncated, Detail.Unterminated_Comment)
			return {}, false
		}
		cur += rel
		if cur + 1 < n && p.src[cur + 1] == '/' {
			if bad_at, trunc, uok := config.validate_utf8_range(p.src, start + 2, cur); !uok {
				p.fail = hook.bad(bad_at, .Truncated if trunc else .Bad_Char, Detail.Cut_Utf8 if trunc else Detail.Invalid_Utf8)
				return {}, false
			}
			end := cur + 2
			p.pos = end
			return {lo = u32(start), n = u32(end - start), spelling = tape.fact_spelling(2, 2)}, true
		}
		cur += 1
	}
	p.fail = hook.bad(start, .Truncated, Detail.Unterminated_Comment)
	return {}, false
}

// Skips horizontal whitespace and inline `/* ... */` comments (which may contain internal newlines).
// When `collect` is true, appends scanned block comments into `p.tree.comments` and returns how many were added.
@(private = "file")
skip_hws_comments_collect :: proc(p: ^Parser, collect: bool) -> (start, count: u32, crossed_nl: bool, ok: bool) #no_bounds_check {
	start = u32(len(p.tree.comments))
	n := len(p.src)
	for p.pos < n {
		p.pos = config.skip_hws(p.src, p.pos, n)
		if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
			c, cok := scan_block_comment(p)
			if !cok {
				return 0, 0, false, false
			}
			if kernel.index_byte(p.src[c.lo:][:c.n], '\n') >= 0 {
				crossed_nl = true
			}
			if collect {
				if cnt, err := append(&p.tree.comments, c); err != nil || cnt == 0 {
					p.fail = hook.walk_result(u64(c.lo), hook.WALK_NO_MEMORY)
					return 0, 0, false, false
				}
				count += 1
			}
			continue
		}
		break
	}
	return start, count, crossed_nl, true
}

@(private)
skip_hws_comments :: #force_inline proc(p: ^Parser, collect: bool) -> (crossed_nl: bool, ok: bool) #no_bounds_check {
	n := len(p.src)
	for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
		p.pos += 1
	}
	if intrinsics.expect(!(p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*'), true) {
		return false, true
	}
	_, _, crossed_nl, ok = skip_hws_comments_collect(p, collect)
	return
}

// Skips whitespace, line breaks, and comments, optionally recording comments into `p.tree.comments`
// and returning the contiguous range `[start, start + count)`.
@(private = "file")
skip_ws_and_comments_nl :: proc(p: ^Parser, collect: bool) -> (start, count: u32, crossed_nl: bool, ok: bool) #no_bounds_check {
	start = u32(len(p.tree.comments))
	n := len(p.src)
	for p.pos < n {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' {
			p.pos += 1
			continue
		}
		if c == '\n' {
			crossed_nl = true
			p.pos += 1
			continue
		}
		if c == '\r' && p.pos + 1 < n && p.src[p.pos + 1] == '\n' {
			crossed_nl = true
			p.pos += 2
			continue
		}
		cm: Comment
		cok: bool
		if c == '#' {
			cm, cok = scan_line_comment(p, 1)
		} else if c == '/' && p.pos + 1 < n && p.src[p.pos + 1] == '/' {
			cm, cok = scan_line_comment(p, 2)
		} else if c == '/' && p.pos + 1 < n && p.src[p.pos + 1] == '*' {
			cm, cok = scan_block_comment(p)
			if cok && kernel.index_byte(p.src[cm.lo:][:cm.n], '\n') >= 0 {
				crossed_nl = true
			}
		} else {
			break
		}
		if !cok {
			return 0, 0, false, false
		}
		if collect {
			if cnt, err := append(&p.tree.comments, cm); err != nil || cnt == 0 {
				p.fail = hook.walk_result(u64(cm.lo), hook.WALK_NO_MEMORY)
				return 0, 0, false, false
			}
			count += 1
		}
	}
	return start, count, crossed_nl, true
}

@(private)
skip_ws_and_comments :: #force_inline proc(p: ^Parser, collect: bool) -> (start, count: u32, ok: bool) {
	start, count, _, ok = skip_ws_and_comments_nl(p, collect)
	return
}

// Consumes optional horizontal whitespace and an optional inline comment (`#`, `//`, or `/* */`) on the current line.
@(private)
scan_trailing_inline_comment :: proc "contextless" (p: ^Parser) -> (cm: Comment, ok: bool) #no_bounds_check {
	n := len(p.src)
	p.pos = config.skip_hws(p.src, p.pos, n)
	if p.pos >= n {
		return {}, true
	}
	c := p.src[p.pos]
	if c == '#' {
		return scan_line_comment(p, 1)
	}
	if c == '/' && p.pos + 1 < n {
		if p.src[p.pos + 1] == '/' {
			return scan_line_comment(p, 2)
		}
		if p.src[p.pos + 1] == '*' {
			return scan_block_comment(p)
		}
	}
	return {}, true
}

// Scans an HCL2 identifier starting at `p.pos`, returning its `Key_Span` (`SPELLING_ASCII` when pure ASCII).
// Returns `found = false` (without setting `p.fail`) if `p.pos` does not start an identifier;
// sets `p.fail` and returns `found = false` on invalid UTF-8.
@(private)
scan_ident :: proc(p: ^Parser) -> (k: Key_Span, found: bool) #no_bounds_check {
	n := len(p.src)
	if p.pos >= n {
		return {}, false
	}
	start := p.pos
	b := p.src[start]
	is_ascii := true
	if intrinsics.expect(b < 0x80, true) {
		if !IDENT_START[b] {
			return {}, false
		}
		p.pos += 1
	} else {
		base := raw_data(p.src)
		q, step := kernel.utf8_step(base[start:], base[n:])
		switch step {
		case .Ok:
			r, _ := utf8.decode_rune(p.src[start:n])
			if !unicode.is_letter(r) {
				return {}, false
			}
			p.pos = intrinsics.ptr_sub(q, base)
			is_ascii = false
		case .Truncated:
			p.fail = hook.bad(start, .Truncated, Detail.Cut_Utf8)
			return {}, false
		case .Ill:
			p.fail = hook.bad(start, .Bad_Char, Detail.Invalid_Utf8)
			return {}, false
		}
	}
	for p.pos < n && IDENT_CONT[p.src[p.pos]] {
		p.pos += 1
	}
	if intrinsics.expect(p.pos < n && p.src[p.pos] >= 0x80, false) {
		return scan_ident_utf8_tail(p, start, is_ascii)
	}
	return {lo = u32(start), n = u32(p.pos - start), spelling = tape.SPELLING_ASCII if is_ascii else 0}, true
}

@(private = "file", cold)
scan_ident_utf8_tail :: #force_no_inline proc(p: ^Parser, start: int, is_ascii_in: bool) -> (k: Key_Span, found: bool) #no_bounds_check {
	n := len(p.src)
	is_ascii := is_ascii_in
	base := raw_data(p.src)
	end_ptr := base[n:]
	for p.pos < n {
		c := p.src[p.pos]
		if c < 0x80 {
			if !IDENT_CONT[c] {
				break
			}
			p.pos += 1
		} else {
			q, step := kernel.utf8_step(base[p.pos:], end_ptr)
			switch step {
			case .Ok:
				r, _ := utf8.decode_rune(p.src[p.pos:n])
				if !(unicode.is_letter(r) || unicode.is_digit(r)) {
					return {lo = u32(start), n = u32(p.pos - start), spelling = tape.SPELLING_ASCII if is_ascii else 0}, true
				}
				p.pos = intrinsics.ptr_sub(q, base)
				is_ascii = false
			case .Truncated:
				p.fail = hook.bad(p.pos, .Truncated, Detail.Cut_Utf8)
				return {}, false
			case .Ill:
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Invalid_Utf8)
				return {}, false
			}
		}
	}
	return {lo = u32(start), n = u32(p.pos - start), spelling = tape.SPELLING_ASCII if is_ascii else 0}, true
}

// Rollback checkpoint for structured tuple/object literals that turn out to be followed by postfix/binary/ternary ops.
@(private = "file")
Tree_Mark :: struct {
	nodes_len:    int,
	keyed:        int,
	comments_len: int,
	notes_len:    int,
	indexed:      int,
	deepest:      u32,
	p_first:      u32,
	p_last:       u32,
	p_bloom:      u64,
	p_count:      u8,
	p_indexed:    bool,
	templates:    bool,
}

@(private = "file")
save_tree_mark :: proc(p: ^Parser, parent_id: u32) -> Tree_Mark #no_bounds_check {
	t := &p.tree
	nd := &t.nodes[parent_id]
	return {
		nodes_len    = len(t.nodes),
		keyed        = t.keyed,
		comments_len = len(t.comments),
		notes_len    = len(t.notes),
		indexed      = t.indexed,
		deepest      = t.deepest,
		p_first      = nd.first,
		p_last       = nd.last,
		p_bloom      = nd.bloom,
		p_count      = nd.count,
		p_indexed    = nd.meta.indexed,
		templates    = p.templates,
	}
}

@(private = "file")
restore_tree_mark :: proc(p: ^Parser, parent_id: u32, m: Tree_Mark) #no_bounds_check {
	t := &p.tree
	(^runtime.Raw_Dynamic_Array)(&t.nodes).len = m.nodes_len
	t.keyed = m.keyed
	(^runtime.Raw_Dynamic_Array)(&t.comments).len = m.comments_len
	(^runtime.Raw_Dynamic_Array)(&t.notes).len = m.notes_len
	t.deepest = m.deepest
	p.templates = m.templates
	nd := &t.nodes[parent_id]
	nd.first = m.p_first
	nd.last = m.p_last
	nd.bloom = m.p_bloom
	nd.count = m.p_count
	nd.meta.indexed = m.p_indexed
	if nd.last != NIL {
		t.nodes[nd.last].next = NIL
	}
	if t.indexed != m.indexed {
		tree_rebuild_index_before(t, u32(m.nodes_len))
	}
}

// Fast-path EOL check after a scalar literal in a newline-terminated statement:
// true iff `src[pos] == '\n'` followed by optional horizontal whitespace and a byte that cannot start
// a comment (`#`/`/`), or blank line. (`G270-F06`: `?` no longer continues across newlines.)
@(private = "file")
fast_eol :: #force_inline proc "contextless" (src: []u8, pos: int, stop_at_nl: bool) -> bool #no_bounds_check {
	if !stop_at_nl || pos >= len(src) || src[pos] != '\n' {
		return false
	}
	q := pos + 1
	for q < len(src) && (src[q] == ' ' || src[q] == '\t') {
		q += 1
	}
	if q >= len(src) {
		return true
	}
	ch := src[q]
	return ch != '#' && ch != '/' && ch != '\n' && ch != '\r'
}

@(private = "file")
insert_scalar :: #force_inline proc(p: ^Parser, parent_id: u32, has_key: bool, key: Key_Span, tok: tape.Token, head_lo, head_n: u32, $VAL: bool) -> (u32, bool) {
	when VAL {
		// `R1-D4`: array elements have no keys or duplicate checks in `$VALIDATE`.
		if !has_key && p.tree.max_nodes == 0 {
			return 0, true
		}
	}
	nid: u32
	ref: Tree_Refusal
	if has_key {
		nid, ref = insert_member(&p.tree, parent_id, key, tok, .Scalar)
	} else {
		nid, ref = insert_element(&p.tree, parent_id, tok, .Scalar)
	}
	if ref != .None {
		return NIL, fail_tree(p, int(u64(key.lo) if has_key else tok.lo), ref)
	}
	if tok.kind == .String && (tok.spelling & tape.SPELLING_TEMPLATE) != 0 {
		p.templates = true
	}
	when !VAL {
		if head_n != 0 && !attach_range(&p.tree, nid, head_lo, head_n, false) {
			p.fail = hook.walk_result(tok.lo, hook.WALK_NO_MEMORY)
			return NIL, false
		}
	} else {
		_, _ = head_lo, head_n
	}
	return nid, true
}

@(private = "file")
parse_plain_expr :: proc(
	p: ^Parser,
	parent_id: u32,
	has_key: bool,
	key: Key_Span,
	depth: int,
	stop_at_nl: bool,
	head_lo, head_n: u32,
	$VALIDATE: bool,
) -> (id: u32, ok: bool) #no_bounds_check {
	expr_lo := p.pos
	expr_end, eok := scan_expr(p, depth, stop_at_nl)
	if !eok {
		return NIL, false
	}
	when VALIDATE {
		if !has_key && p.tree.max_nodes == 0 {
			return 0, true
		}
	}
	trimmed_hi := config.trim_right_hws(p.src, expr_lo, expr_end)
	raw := p.src[expr_lo:trimmed_hi]
	sp := tape.SPELLING_ASCII if kernel.ascii_prefix(raw) == len(raw) else u16(0)
	tok := tape.Token{lo = u64(expr_lo), n = u32(trimmed_hi - expr_lo), kind = .Plain, spelling = sp}
	nid: u32
	ref: Tree_Refusal
	if has_key {
		nid, ref = insert_member(&p.tree, parent_id, key, tok, .Scalar)
	} else {
		nid, ref = insert_element(&p.tree, parent_id, tok, .Scalar)
	}
	if ref != .None {
		return NIL, fail_tree(p, int(u64(key.lo) if has_key else u64(expr_lo)), ref)
	}
	when !VALIDATE {
		if head_n != 0 && !attach_range(&p.tree, nid, head_lo, head_n, false) {
			p.fail = hook.walk_result(u64(expr_lo), hook.WALK_NO_MEMORY)
			return NIL, false
		}
	} else {
		_, _ = head_lo, head_n
	}
	return nid, true
}

// Appends `ic` to `p.tree.comments` if needed and folds it into `[carry_lo, carry_lo + carry_n)`.
@(private = "file")
append_carry_comment :: proc(p: ^Parser, carry_lo, carry_n: ^u32, ic: Comment) -> bool {
	if ic.n == 0 {
		return true
	}
	idx := u32(len(p.tree.comments))
	if cnt, err := append(&p.tree.comments, ic); err != nil || cnt == 0 {
		p.fail = hook.walk_result(u64(ic.lo), hook.WALK_NO_MEMORY)
		return false
	}
	if carry_n^ == 0 {
		carry_lo^ = idx
	}
	carry_n^ += 1
	return true
}

@(private = "file")
INLINE_PARSE_FRAMES :: 64

@(private = "file")
Parse_Frame_Kind :: enum u8 {
	Body,
	Tuple,
	Object,
}

@(private = "file")
Parse_Frame :: struct {
	kind:         Parse_Frame_Kind,
	is_root:      bool,
	saw_nl:       bool,
	has_key:      bool,
	stop_at_nl:   bool,
	node_id:      u32,
	parent_id:    u32,
	child_id:     u32, // pending child awaiting inline comment / EOL / comma / reclaim
	carry_lo:     u32,
	carry_n:      u32,
	head_lo:      u32,
	head_n:       u32,
	open_blocks:  u32,
	open_at:      int,
	depth:        int,
	parent_depth: int,
	mark_idx:     int, // index into `spec_marks` for `.Tuple`/`.Object`, or saved `mark_nodes` for `.Body`
	mark_indexed: int,
	mark_keyed:   int,
	key:          Key_Span,
}

// Checks whether a closing container at `expr_lo` turns out to be followed by postfix/binary/ternary ops.
// Used by `R1-C3` (avoid O(D^2) speculative rollback on deep continued containers) and `R1-C5` (avoid false
// `.Too_Many_Nodes` on continued containers like `[1, 2, 3, 4, 5][0]`).
@(private = "file")
container_is_continued :: proc "contextless" (src: []u8, expr_lo: int, stop_at_nl: bool) -> bool {
	end, ok := scan_balanced_end(src, u64(expr_lo))
	return ok && has_expr_continuation(src, int(end), stop_at_nl)
}

@(private)
parse_all :: proc(p: ^Parser, $VALIDATE: bool) -> bool #no_bounds_check {
	frames_buf: [INLINE_PARSE_FRAMES]Parse_Frame = ---
	fs := config.frame_stack_inline(frames_buf[:], p.tree.allocator)
	defer config.frame_stack_destroy(&fs)

	marks_buf: [16]Tree_Mark = ---
	spec_marks := config.frame_stack_inline(marks_buf[:], p.tree.allocator)
	defer config.frame_stack_destroy(&spec_marks)

	n := len(p.src)
	if !config.frame_push(&fs, Parse_Frame{kind = .Body, is_root = true, saw_nl = true, node_id = 0, child_id = NIL}) {
		p.fail = hook.walk_result(0, hook.WALK_NO_MEMORY)
		return false
	}

	// Tracks speculative tuple/object nesting depth (`R1-C3`) and whether we rolled back in this statement.
	spec_depth := 0
	spec_rolled := false

	// Helper: unwinds to the outermost speculative container on `.Too_Many_Nodes` (`R1-C5`),
	// returning `(handled = true)` when it recovered into `parse_plain_expr`.
	try_unwind_nodes :: #force_no_inline proc(p: ^Parser, fs: ^config.Frame_Stack(Parse_Frame), spec_marks: ^config.Frame_Stack(Tree_Mark), spec_depth: ^int, spec_rolled: ^bool, $VAL: bool) -> (handled: bool, ok: bool) {
		if p.fail != 0 && u8(p.fail) != hook.WALK_NODES {
			return false, false
		}
		target := -1
		for i := fs.len - 1; i >= 1; i -= 1 {
			if fs.data[i].kind == .Tuple || fs.data[i].kind == .Object {
				target = i
			}
		}
		if target < 0 {
			return false, false
		}
		tf := fs.data[target]
		if !container_is_continued(p.src, tf.open_at, tf.stop_at_nl) {
			return false, false
		}
		// Unwind all inner speculative frames and restore `target`'s tree mark.
		p.fail = 0
		restore_tree_mark(p, tf.parent_id, spec_marks.data[tf.mark_idx])
		spec_marks.len = tf.mark_idx
		fs.len = target
		spec_depth^ = 0
		for i in 1 ..< fs.len {
			if fs.data[i].kind == .Tuple || fs.data[i].kind == .Object {
				spec_depth^ += 1
			}
		}
		spec_rolled^ = true
		p.pos = tf.open_at
		nid, pok := parse_plain_expr(p, tf.parent_id, tf.has_key, tf.key, tf.parent_depth, tf.stop_at_nl, tf.head_lo, tf.head_n, VAL)
		if !pok {
			return true, false
		}
		fs.data[fs.len - 1].child_id = nid
		return true, true
	}

	// Helper: starts parsing a value under `parent_id`. Returns `pushed = true` when a `.Tuple`/`.Object` frame was pushed.
	begin_value :: #force_inline proc(
		p: ^Parser,
		fs: ^config.Frame_Stack(Parse_Frame),
		spec_marks: ^config.Frame_Stack(Tree_Mark),
		parent_id: u32,
		has_key: bool,
		key: Key_Span,
		parent_depth: int,
		stop_at_nl: bool,
		head_lo, head_n: u32,
		spec_depth: ^int,
		spec_rolled: ^bool,
		$VAL: bool,
	) -> (nid: u32, fast_done: bool, pushed: bool, ok: bool) #no_bounds_check {
		n := len(p.src)
		if p.pos >= n {
			p.fail = hook.bad(p.pos, .Truncated, Detail.Expected_Value)
			return NIL, false, false, false
		}
		expr_lo := p.pos
		c := p.src[expr_lo]

		// 1. Double-quoted string literal.
		if c == '"' {
			tok, sok := scan_quoted_string(p, parent_depth)
			if !sok {
				return NIL, false, false, false
			}
			if fast_eol(p.src, p.pos, stop_at_nl) {
				id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
				return id, true, false, iok
			}
			if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
				id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
				return id, false, false, iok
			}
			p.pos = expr_lo
			id, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VAL)
			return id, false, false, pok
		}

		// 2. Heredoc literal `<<EOF` / `<<-EOF`.
		if c == '<' && expr_lo + 1 < n && p.src[expr_lo + 1] == '<' {
			tok, hok := scan_heredoc(p, parent_depth)
			if !hok {
				return NIL, false, false, false
			}
			if fast_eol(p.src, p.pos, stop_at_nl) {
				id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
				return id, true, false, iok
			}
			if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
				id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
				return id, false, false, iok
			}
			p.pos = expr_lo
			id, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VAL)
			return id, false, false, pok
		}

		// 3. Number literal (including negative `-42`, `-3.14`).
		if (c >= '0' && c <= '9') || (c == '-' && expr_lo + 1 < n && p.src[expr_lo + 1] >= '0' && p.src[expr_lo + 1] <= '9') {
			tok, nok := scan_number_literal(p)
			if nok {
				if fast_eol(p.src, p.pos, stop_at_nl) {
					id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
					return id, true, false, iok
				}
				if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
					id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
					return id, false, false, iok
				}
			} else if p.fail != 0 {
				return NIL, false, false, false
			}
			p.pos = expr_lo
			id, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VAL)
			return id, false, false, pok
		}

		// 4. Keyword literals: `true`, `false`, `null`.
		if c == 't' || c == 'f' || c == 'n' {
			if ik, found := scan_ident(p); found {
				kw := string(p.src[ik.lo:][:ik.n])
				kind := tape.Kind.Plain
				if kw == "true" {
					kind = .True
				} else if kw == "false" {
					kind = .False
				} else if kw == "null" {
					kind = .Null
				}
				if kind != .Plain {
					tok := tape.Token{lo = u64(ik.lo), n = ik.n, kind = kind}
					if fast_eol(p.src, p.pos, stop_at_nl) {
						id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
						return id, true, false, iok
					}
					if !has_expr_continuation(p.src, p.pos, stop_at_nl) {
						id, iok := insert_scalar(p, parent_id, has_key, key, tok, head_lo, head_n, VAL)
						return id, false, false, iok
					}
				}
			} else if p.fail != 0 {
				return NIL, false, false, false
			}
			p.pos = expr_lo
			id, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VAL)
			return id, false, false, pok
		}

		// 5. Tuple `[...]` or 6. Object `{...}`.
		if c == '[' || c == '{' {
			is_obj := c == '{'
			if !looks_like_for_expr(p.src, expr_lo + 1, c) {
				// `R1-C3`: avoid O(D^2) speculative rollback when deeply nested or after a rollback.
				if (spec_depth^ >= 16 || spec_rolled^) && container_is_continued(p.src, expr_lo, stop_at_nl) {
					id, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VAL)
					return id, false, false, pok
				}
				mark := save_tree_mark(p, parent_id)
				tkind := tape.Kind.Object if is_obj else tape.Kind.Array
				nkind := Node_Kind.Object if is_obj else Node_Kind.Array
				tok := tape.Token{lo = u64(expr_lo), kind = tkind, spelling = STYLE_LITERAL}
				cid: u32
				ref: Tree_Refusal
				if has_key {
					cid, ref = insert_member(&p.tree, parent_id, key, tok, nkind)
				} else {
					cid, ref = insert_element(&p.tree, parent_id, tok, nkind)
				}
				if ref != .None {
					// `R1-C5`: false `Too_Many_Nodes` on continued container (e.g. `x = [1, 2, 3, 4, 5][0]`).
					if ref == .Too_Many_Nodes && container_is_continued(p.src, expr_lo, stop_at_nl) {
						restore_tree_mark(p, parent_id, mark)
						p.pos = expr_lo
						spec_rolled^ = true
						id, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VAL)
						return id, false, false, pok
					}
					return NIL, false, false, fail_tree(p, int(u64(key.lo) if has_key else u64(expr_lo)), ref)
				}
				when !VAL {
					if head_n != 0 && !attach_range(&p.tree, cid, head_lo, head_n, false) {
						p.fail = hook.walk_result(u64(expr_lo), hook.WALK_NO_MEMORY)
						return NIL, false, false, false
					}
				}
				mark_idx := spec_marks.len
				if !config.frame_push(spec_marks, mark) {
					p.fail = hook.walk_result(u64(expr_lo), hook.WALK_NO_MEMORY)
					return NIL, false, false, false
				}
				p.pos = expr_lo + 1
				if !config.frame_push(fs, Parse_Frame{
					kind         = .Object if is_obj else .Tuple,
					node_id      = cid,
					parent_id    = parent_id,
					child_id     = NIL,
					has_key      = has_key,
					key          = key,
					head_lo      = head_lo,
					head_n       = head_n,
					stop_at_nl   = stop_at_nl,
					open_at      = expr_lo,
					depth        = parent_depth + 1,
					parent_depth = parent_depth,
					mark_idx     = mark_idx,
				}) {
					spec_marks.len = mark_idx
					p.fail = hook.walk_result(u64(expr_lo), hook.WALK_NO_MEMORY)
					return NIL, false, false, false
				}
				spec_depth^ += 1
				return cid, false, true, true
			}
		}

		// 7. Symbolic HCL2 expression -> `.Plain` zero-copy slice into `src`.
		id, pok := parse_plain_expr(p, parent_id, has_key, key, parent_depth, stop_at_nl, head_lo, head_n, VAL)
		return id, false, false, pok
	}

	// Main iterative loop over `fs`.
	for fs.len > 0 {
		f := &fs.data[fs.len - 1]
		switch f.kind {
		case .Body:
			// Resume after a nested block body or attribute value completed.
			if f.child_id != NIL {
				cid := f.child_id
				f.child_id = NIL
				if f.mark_idx != 0 {
					// Completed a nested block body (`f.mark_idx > 0`).
					when VALIDATE {
						// Reclaim completed closed block body's children from `p.tree.nodes` when no node budget
						// is active and future array-promotion depth bumps cannot exceed `max_depth` (`R1-D4`).
						child_open := f.open_blocks + 1
						if p.tree.max_nodes == 0 && u64(p.tree.deepest) + u64(child_open) <= p.tree.max_depth {
							(^runtime.Raw_Dynamic_Array)(&p.tree.nodes).len = f.mark_idx
							p.tree.keyed = f.mark_keyed
							bn := &p.tree.nodes[cid]
							bn.first = NIL
							bn.last = NIL
							bn.count = 0
							bn.bloom = 0
							bn.meta.indexed = false
							if p.tree.indexed != f.mark_indexed {
								tree_rebuild_index_before(&p.tree, u32(f.mark_idx))
							}
						}
					}
					f.mark_idx = 0
					if p.pos < n && p.src[p.pos] == '\n' {
						p.pos += 1
						f.saw_nl = true
						continue
					}
				}
				// Trailing inline comment and end-of-line after attribute value or block's closing `}`.
				ic, cok := scan_trailing_inline_comment(p)
				if !cok {
					return false
				}
				if !VALIDATE {
					if ic.n != 0 && !attach_inline(&p.tree, cid, ic) {
						p.fail = hook.walk_result(u64(ic.lo), hook.WALK_NO_MEMORY)
						return false
					}
				} else {
					_ = ic
				}
				crossed_hc, wok := skip_hws_comments(p, false)
				if !wok {
					return false
				}
				if crossed_hc {
					f.saw_nl = true
				}
				if p.pos >= n {
					continue
				}
				if is_line_break(p.src, p.pos) {
					p.pos = config.step_eol(p.src, p.pos, false)
					f.saw_nl = true
					continue
				}
				if !f.is_root && p.src[p.pos] == '}' {
					continue
				}
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Line_End)
				return false
			}

			// Start of next statement in body: reset statement-level rollback tracker at root.
			if f.is_root {
				spec_rolled = false
			}
			// Fast-skip common ASCII whitespace; only call comment scanner on `#`, `/`, or `\r`.
			saw_nl := f.saw_nl
			for p.pos < n {
				ch := p.src[p.pos]
				if ch == '\n' {
					saw_nl = true
					p.pos += 1
				} else if ch == ' ' || ch == '\t' {
					p.pos += 1
				} else {
					break
				}
			}
			f.saw_nl = saw_nl
			c_lo, c_n: u32
			if p.pos < n {
				ch := p.src[p.pos]
				if ch == '#' || ch == '/' || ch == '\r' {
					nl: bool
					wok: bool
					c_lo, c_n, nl, wok = skip_ws_and_comments_nl(p, !VALIDATE)
					if !wok {
						return false
					}
					if nl {
						f.saw_nl = true
					}
				}
			}
			if p.pos >= n {
				if !f.is_root {
					p.fail = hook.bad(f.open_at, .Truncated, Detail.Unterminated_Block)
					return false
				}
				when !VALIDATE {
					if c_n != 0 && !attach_range(&p.tree, f.node_id, c_lo, c_n, true) {
						p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
						return false
					}
				}
				fs.len -= 1
				continue
			}
			if p.src[p.pos] == '}' {
				if f.is_root {
					p.fail = hook.bad(p.pos, .Bad_Char, Detail.Unexpected_Close)
					return false
				}
				when !VALIDATE {
					if c_n != 0 && !attach_range(&p.tree, f.node_id, c_lo, c_n, true) {
						p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
						return false
					}
				}
				p.tree.nodes[f.node_id].value.n = u32(p.pos - f.open_at)
				p.pos += 1
				fs.len -= 1
				continue
			}

			// Statement starts with an identifier (attribute name or block type).
			name_at := p.pos
			name_k, found := scan_ident(p)
			if !found {
				if p.fail == 0 {
					p.fail = hook.bad(name_at, .Bad_Char, Detail.Expected_Ident)
				}
				return false
			}
			for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
				p.pos += 1
			}
			// `G270-F02`: collect `/* ... */` comment between statement name and `=` / label / `{`.
			if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
				st, cnt, nl, wok := skip_hws_comments_collect(p, !VALIDATE)
				if !wok {
					return false
				}
				if nl {
					f.saw_nl = true
				}
				if cnt != 0 {
					if c_n == 0 {
						c_lo = st
					}
					c_n += cnt
				}
			}
			if p.pos >= n {
				p.fail = hook.bad(p.pos, .Truncated, Detail.Expected_Equals)
				return false
			}

			body_depth := int(p.tree.nodes[f.node_id].depth)

			// Attribute: `ident = expr`
			if p.src[p.pos] == '=' {
				if p.pos + 1 < n && (p.src[p.pos + 1] == '=' || p.src[p.pos + 1] == '>') {
					p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Equals)
					return false
				}
				p.pos += 1
				for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
					p.pos += 1
				}
				if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
					st, cnt, nl, wok := skip_hws_comments_collect(p, !VALIDATE)
					if !wok {
						return false
					}
					if nl {
						f.saw_nl = true
					}
					if cnt != 0 {
						if c_n == 0 {
							c_lo = st
						}
						c_n += cnt
					}
				}
				if p.pos >= n || is_line_break(p.src, p.pos) {
					p.fail = hook.bad(p.pos, .Truncated if p.pos >= n else .Bad_Char, Detail.Expected_Value)
					return false
				}
				vid, fast_done, pushed, vok := begin_value(p, &fs, &spec_marks, f.node_id, true, name_k, body_depth, true, c_lo, c_n, &spec_depth, &spec_rolled, VALIDATE)
				if !vok {
					return false
				}
				if pushed {
					continue
				}
				if fast_done {
					p.pos += 1
					f.saw_nl = true
					continue
				}
				// Inline attribute EOL / trailing comment tail to avoid re-dispatching `switch f.kind`.
				ic, cok := scan_trailing_inline_comment(p)
				if !cok {
					return false
				}
				when !VALIDATE {
					if ic.n != 0 && !attach_inline(&p.tree, vid, ic) {
						p.fail = hook.walk_result(u64(ic.lo), hook.WALK_NO_MEMORY)
						return false
					}
				} else {
					_, _ = vid, ic
				}
				crossed_hc, wok_eol := skip_hws_comments(p, false)
				if !wok_eol {
					return false
				}
				if crossed_hc {
					f.saw_nl = true
				}
				if p.pos >= n {
					continue
				}
				if is_line_break(p.src, p.pos) {
					p.pos = config.step_eol(p.src, p.pos, false)
					f.saw_nl = true
					continue
				}
				if !f.is_root && p.src[p.pos] == '}' {
					continue
				}
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Line_End)
				return false
			}

			// Block: `type [label1 [label2 ...]] { body }`
			// `G270-F08`: single-line block `{ ... }` may not contain nested blocks.
			if !f.is_root && !f.saw_nl {
				p.fail = hook.bad(name_at, .Bad_Char, Detail.Expected_Line_End)
				return false
			}
			// Enforce `depth` budget BEFORE collecting each label to prevent unbounded label allocation DoS!
			if u64(body_depth) + 1 > p.tree.max_depth {
				p.fail = hook.walk_result(u64(name_at), hook.WALK_TOO_DEEP)
				return false
			}
			inline_labels: [4]Key_Span = ---
			label_cnt := 0
			using_dyn := false
			for p.pos < n && p.src[p.pos] != '{' {
				if is_line_break(p.src, p.pos) {
					p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Equals)
					return false
				}
				next_cnt := len(p.labels) + 1 if using_dyn else label_cnt + 1
				if u64(body_depth) + 1 + u64(next_cnt) > p.tree.max_depth {
					p.fail = hook.walk_result(u64(p.pos), hook.WALK_TOO_DEEP)
					return false
				}
				lbl: Key_Span
				if p.src[p.pos] == '"' {
					tok, sok := scan_quoted_string(p, body_depth + 1)
					if !sok {
						return false
					}
					// `R1-C9`: block labels may not contain template interpolations/directives.
					if (tok.spelling & tape.SPELLING_TEMPLATE) != 0 {
						p.fail = hook.bad(int(tok.lo), .Bad_Char, Detail.Expected_Equals)
						return false
					}
					lbl = {lo = u32(tok.lo), n = tok.n, spelling = tok.spelling}
				} else if ik, ik_found := scan_ident(p); ik_found {
					lbl = ik
				} else {
					if p.fail == 0 {
						p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Equals)
					}
					return false
				}
				if !using_dyn {
					if label_cnt < len(inline_labels) {
						inline_labels[label_cnt] = lbl
						label_cnt += 1
					} else {
						clear(&p.labels)
						if cnt, err := append(&p.labels, ..inline_labels[:]); err != nil || cnt == 0 {
							p.fail = hook.walk_result(u64(lbl.lo), hook.WALK_NO_MEMORY)
							return false
						}
						if cnt, err := append(&p.labels, lbl); err != nil || cnt == 0 {
							p.fail = hook.walk_result(u64(lbl.lo), hook.WALK_NO_MEMORY)
							return false
						}
						using_dyn = true
					}
				} else {
					if cnt, err := append(&p.labels, lbl); err != nil || cnt == 0 {
						p.fail = hook.walk_result(u64(lbl.lo), hook.WALK_NO_MEMORY)
						return false
					}
				}
				for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t') {
					p.pos += 1
				}
				if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
					st, cnt, nl, wok := skip_hws_comments_collect(p, !VALIDATE)
					if !wok {
						return false
					}
					if nl {
						f.saw_nl = true
					}
					if cnt != 0 {
						if c_n == 0 {
							c_lo = st
						}
						c_n += cnt
					}
				}
			}
			if p.pos >= n || p.src[p.pos] != '{' {
				p.fail = hook.bad(p.pos, .Truncated if p.pos >= n else .Bad_Char, Detail.Expected_Equals)
				return false
			}
			brace_lo := p.pos
			p.pos += 1

			labels_slice := p.labels[:] if using_dyn else inline_labels[:label_cnt]
			bid, bref := insert_block(&p.tree, f.node_id, name_k, labels_slice, u64(brace_lo))
			if bref != .None {
				return fail_tree(p, name_at, bref)
			}
			when !VALIDATE {
				if c_n != 0 && !attach_range(&p.tree, bid, c_lo, c_n, false) {
					p.fail = hook.walk_result(u64(name_at), hook.WALK_NO_MEMORY)
					return false
				}
			}
			when VALIDATE {
				f.mark_idx = len(p.tree.nodes)
				f.mark_indexed = p.tree.indexed
				f.mark_keyed = p.tree.keyed
			}
			f.child_id = bid
			if !config.frame_push(&fs, Parse_Frame{
				kind        = .Body,
				node_id     = bid,
				child_id    = NIL,
				open_at     = brace_lo,
				open_blocks = f.open_blocks + 1,
			}) {
				p.fail = hook.walk_result(u64(brace_lo), hook.WALK_NO_MEMORY)
				return false
			}
			continue

		case .Tuple:
			// Resume after an element value completed.
			if f.child_id != NIL {
				eid := f.child_id
				f.child_id = NIL
				p.pos = config.skip_hws(p.src, p.pos, n)
				ic: Comment
				if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
					bc, bok := scan_block_comment(p)
					if !bok {
						return false
					}
					ic = bc
					p.pos = config.skip_hws(p.src, p.pos, n)
				}
				saw_comma := false
				if p.pos < n && p.src[p.pos] == ',' {
					saw_comma = true
					p.pos += 1
				}
				ic2, cok := scan_trailing_inline_comment(p)
				if !cok {
					return false
				}
				when !VALIDATE {
					if ic.n == 0 {
						ic = ic2
					} else if ic2.n != 0 {
						if !append_carry_comment(p, &f.carry_lo, &f.carry_n, ic2) {
							return false
						}
					}
					if ic.n != 0 && !attach_inline(&p.tree, eid, ic) {
						p.fail = hook.walk_result(u64(ic.lo), hook.WALK_NO_MEMORY)
						return false
					}
				} else {
					_, _ = eid, ic2
				}
				if saw_comma {
					continue
				}
				f_lo, f_n, wok2 := skip_ws_and_comments(p, !VALIDATE)
				if !wok2 {
					return false
				}
				if p.pos >= n {
					p.fail = hook.bad(f.open_at, .Truncated, Detail.Expected_Close)
					return false
				}
				if p.src[p.pos] == ',' {
					when !VALIDATE {
						if f.carry_n == 0 {
							f.carry_lo, f.carry_n = f_lo, f_n
						} else {
							f.carry_n += f_n
						}
					} else {
						_, _ = f_lo, f_n
					}
					p.pos += 1
					continue
				}
				if p.src[p.pos] == ']' {
					when !VALIDATE {
						if f.carry_n != 0 {
							f_lo = f.carry_lo
							f_n += f.carry_n
							f.carry_lo, f.carry_n = 0, 0
						}
						if f_n != 0 && !attach_range(&p.tree, f.node_id, f_lo, f_n, true) {
							p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
							return false
						}
					} else {
						_, _ = f_lo, f_n
					}
					p.tree.nodes[f.node_id].value.n = u32(p.pos - f.open_at)
					p.pos += 1
					done_f := f^
					fs.len -= 1
					spec_depth -= 1
					if fast_eol(p.src, p.pos, done_f.stop_at_nl) {
						spec_marks.len = done_f.mark_idx
						p.pos += 1
						fs.data[fs.len - 1].saw_nl = true
						fs.data[fs.len - 1].child_id = NIL
						continue
					}
					if !has_expr_continuation(p.src, p.pos, done_f.stop_at_nl) {
						spec_marks.len = done_f.mark_idx
						fs.data[fs.len - 1].child_id = done_f.node_id
						continue
					}
					// Speculative container turned out to be continued -> rollback and re-parse as plain expr!
					restore_tree_mark(p, done_f.parent_id, spec_marks.data[done_f.mark_idx])
					spec_marks.len = done_f.mark_idx
					p.pos = done_f.open_at
					spec_rolled = true
					nid, pok := parse_plain_expr(p, done_f.parent_id, done_f.has_key, done_f.key, done_f.parent_depth, done_f.stop_at_nl, done_f.head_lo, done_f.head_n, VALIDATE)
					if !pok {
						if handled, uok := try_unwind_nodes(p, &fs, &spec_marks, &spec_depth, &spec_rolled, VALIDATE); handled {
							if !uok {
								return false
							}
							continue
						}
						return false
					}
					fs.data[fs.len - 1].child_id = nid
					continue
				}
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Comma)
				return false
			}

			// Next element or closing `]`.
			for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t' || p.src[p.pos] == '\n') {
				p.pos += 1
			}
			c_lo, c_n: u32
			if p.pos < n {
				ch := p.src[p.pos]
				if ch == '#' || ch == '/' || ch == '\r' {
					wok: bool
					c_lo, c_n, wok = skip_ws_and_comments(p, !VALIDATE)
					if !wok {
						return false
					}
				}
			}
			when !VALIDATE {
				if f.carry_n != 0 {
					c_lo = f.carry_lo
					c_n += f.carry_n
					f.carry_lo, f.carry_n = 0, 0
				}
			}
			if p.pos >= n {
				p.fail = hook.bad(f.open_at, .Truncated, Detail.Expected_Close)
				return false
			}
			if p.src[p.pos] == ']' {
				when !VALIDATE {
					if c_n != 0 && !attach_range(&p.tree, f.node_id, c_lo, c_n, true) {
						p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
						return false
					}
				}
				p.tree.nodes[f.node_id].value.n = u32(p.pos - f.open_at)
				p.pos += 1
				done_f := f^
				fs.len -= 1
				spec_depth -= 1
				if fast_eol(p.src, p.pos, done_f.stop_at_nl) {
					spec_marks.len = done_f.mark_idx
					p.pos += 1
					fs.data[fs.len - 1].saw_nl = true
					fs.data[fs.len - 1].child_id = NIL
					continue
				}
				if !has_expr_continuation(p.src, p.pos, done_f.stop_at_nl) {
					spec_marks.len = done_f.mark_idx
					fs.data[fs.len - 1].child_id = done_f.node_id
					continue
				}
				restore_tree_mark(p, done_f.parent_id, spec_marks.data[done_f.mark_idx])
				spec_marks.len = done_f.mark_idx
				p.pos = done_f.open_at
				spec_rolled = true
				nid, pok := parse_plain_expr(p, done_f.parent_id, done_f.has_key, done_f.key, done_f.parent_depth, done_f.stop_at_nl, done_f.head_lo, done_f.head_n, VALIDATE)
				if !pok {
					if handled, uok := try_unwind_nodes(p, &fs, &spec_marks, &spec_depth, &spec_rolled, VALIDATE); handled {
						if !uok {
							return false
						}
						continue
					}
					return false
				}
				fs.data[fs.len - 1].child_id = nid
				continue
			}
			eid, _, pushed, vok := begin_value(p, &fs, &spec_marks, f.node_id, false, {}, f.depth, false, c_lo, c_n, &spec_depth, &spec_rolled, VALIDATE)
			if !vok {
				if handled, uok := try_unwind_nodes(p, &fs, &spec_marks, &spec_depth, &spec_rolled, VALIDATE); handled {
					if !uok {
						return false
					}
					continue
				}
				return false
			}
			if pushed {
				continue
			}
			// Inline fast comma check for scalar tuple elements (e.g. `[80, 443, 8000]`).
			if p.pos < n && p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			f.child_id = eid
			continue

		case .Object:
			// Resume after an entry value completed.
			if f.child_id != NIL {
				vid := f.child_id
				f.child_id = NIL
				p.pos = config.skip_hws(p.src, p.pos, n)
				ic: Comment
				if p.pos + 1 < n && p.src[p.pos] == '/' && p.src[p.pos + 1] == '*' {
					bc, bok := scan_block_comment(p)
					if !bok {
						return false
					}
					ic = bc
					p.pos = config.skip_hws(p.src, p.pos, n)
				}
				saw_comma := false
				if p.pos < n && p.src[p.pos] == ',' {
					saw_comma = true
					p.pos += 1
				}
				ic2, cok := scan_trailing_inline_comment(p)
				if !cok {
					return false
				}
				when !VALIDATE {
					if ic.n == 0 {
						ic = ic2
					} else if ic2.n != 0 {
						if !append_carry_comment(p, &f.carry_lo, &f.carry_n, ic2) {
							return false
						}
					}
					if ic.n != 0 && !attach_inline(&p.tree, vid, ic) {
						p.fail = hook.walk_result(u64(ic.lo), hook.WALK_NO_MEMORY)
						return false
					}
				} else {
					_, _ = vid, ic2
				}
				if saw_comma {
					continue
				}
				if _, wok := skip_hws_comments(p, false); !wok {
					return false
				}
				if p.pos >= n {
					p.fail = hook.bad(f.open_at, .Truncated, Detail.Expected_Close)
					return false
				}
				if is_line_break(p.src, p.pos) {
					p.pos = config.step_eol(p.src, p.pos, false)
					continue
				}
				if p.src[p.pos] == '}' {
					when !VALIDATE {
						if f.carry_n != 0 && !attach_range(&p.tree, f.node_id, f.carry_lo, f.carry_n, true) {
							p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
							return false
						}
						f.carry_lo, f.carry_n = 0, 0
					}
					p.tree.nodes[f.node_id].value.n = u32(p.pos - f.open_at)
					p.pos += 1
					done_f := f^
					fs.len -= 1
					spec_depth -= 1
					if fast_eol(p.src, p.pos, done_f.stop_at_nl) {
						spec_marks.len = done_f.mark_idx
						p.pos += 1
						fs.data[fs.len - 1].saw_nl = true
						fs.data[fs.len - 1].child_id = NIL
						continue
					}
					if !has_expr_continuation(p.src, p.pos, done_f.stop_at_nl) {
						spec_marks.len = done_f.mark_idx
						fs.data[fs.len - 1].child_id = done_f.node_id
						continue
					}
					restore_tree_mark(p, done_f.parent_id, spec_marks.data[done_f.mark_idx])
					spec_marks.len = done_f.mark_idx
					p.pos = done_f.open_at
					spec_rolled = true
					nid, pok := parse_plain_expr(p, done_f.parent_id, done_f.has_key, done_f.key, done_f.parent_depth, done_f.stop_at_nl, done_f.head_lo, done_f.head_n, VALIDATE)
					if !pok {
						if handled, uok := try_unwind_nodes(p, &fs, &spec_marks, &spec_depth, &spec_rolled, VALIDATE); handled {
							if !uok {
								return false
							}
							continue
						}
						return false
					}
					fs.data[fs.len - 1].child_id = nid
					continue
				}
				p.fail = hook.bad(p.pos, .Bad_Char, Detail.Expected_Comma)
				return false
			}

			// Next object entry or closing `}`.
			for p.pos < n && (p.src[p.pos] == ' ' || p.src[p.pos] == '\t' || p.src[p.pos] == '\n') {
				p.pos += 1
			}
			c_lo, c_n: u32
			if p.pos < n {
				ch := p.src[p.pos]
				if ch == '#' || ch == '/' || ch == '\r' {
					wok: bool
					c_lo, c_n, wok = skip_ws_and_comments(p, !VALIDATE)
					if !wok {
						return false
					}
				}
			}
			when !VALIDATE {
				if f.carry_n != 0 {
					c_lo = f.carry_lo
					c_n += f.carry_n
					f.carry_lo, f.carry_n = 0, 0
				}
			}
			if p.pos >= n {
				p.fail = hook.bad(f.open_at, .Truncated, Detail.Expected_Close)
				return false
			}
			if p.src[p.pos] == '}' {
				when !VALIDATE {
					if c_n != 0 && !attach_range(&p.tree, f.node_id, c_lo, c_n, true) {
						p.fail = hook.walk_result(u64(p.pos), hook.WALK_NO_MEMORY)
						return false
					}
				}
				p.tree.nodes[f.node_id].value.n = u32(p.pos - f.open_at)
				p.pos += 1
				done_f := f^
				fs.len -= 1
				spec_depth -= 1
				if fast_eol(p.src, p.pos, done_f.stop_at_nl) {
					spec_marks.len = done_f.mark_idx
					p.pos += 1
					fs.data[fs.len - 1].saw_nl = true
					fs.data[fs.len - 1].child_id = NIL
					continue
				}
				if !has_expr_continuation(p.src, p.pos, done_f.stop_at_nl) {
					spec_marks.len = done_f.mark_idx
					fs.data[fs.len - 1].child_id = done_f.node_id
					continue
				}
				restore_tree_mark(p, done_f.parent_id, spec_marks.data[done_f.mark_idx])
				spec_marks.len = done_f.mark_idx
				p.pos = done_f.open_at
				spec_rolled = true
				nid, pok := parse_plain_expr(p, done_f.parent_id, done_f.has_key, done_f.key, done_f.parent_depth, done_f.stop_at_nl, done_f.head_lo, done_f.head_n, VALIDATE)
				if !pok {
					if handled, uok := try_unwind_nodes(p, &fs, &spec_marks, &spec_depth, &spec_rolled, VALIDATE); handled {
						if !uok {
							return false
						}
						continue
					}
					return false
				}
				fs.data[fs.len - 1].child_id = nid
				continue
			}
			k, kok := scan_object_key(p, f.depth)
			if !kok {
				return false
			}
			if _, wok2 := skip_hws_comments(p, false); !wok2 {
				return false
			}
			if !scan_object_separator(p) {
				return false
			}
			// `G270-F06`: after `=` / `:`, honor `stop_at_nl` (use `skip_hws_comments`, not `skip_ws_and_comments`).
			if _, wok3 := skip_hws_comments(p, false); !wok3 {
				return false
			}
			vid, fast_done, pushed, vok := begin_value(p, &fs, &spec_marks, f.node_id, true, k, f.depth, true, c_lo, c_n, &spec_depth, &spec_rolled, VALIDATE)
			if !vok {
				if handled, uok := try_unwind_nodes(p, &fs, &spec_marks, &spec_depth, &spec_rolled, VALIDATE); handled {
					if !uok {
						return false
					}
					continue
				}
				return false
			}
			if pushed {
				continue
			}
			if fast_done {
				p.pos += 1
				continue
			}
			if p.pos < n && p.src[p.pos] == ',' {
				p.pos += 1
				continue
			}
			f.child_id = vid
			continue
		}
	}
	return true
}
