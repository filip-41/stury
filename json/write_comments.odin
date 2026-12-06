package json

import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Comment layout for JSONC/JSON5 writes (`lead_comments`, `key_comments`, `foot_comments`, `end_comments`)
// and the rows writer's cold facts path (`rows_row`, `rows_fact_close`, `rows_fact_end`).

// Whether `s` holds U+2028 or U+2029.
@(private)
holds_line_separator :: proc "contextless" (s: []u8) -> bool {
	for c, i in s {
		if c == 0xE2 && is_line_separator(s[i:]) { return true }
	}
	return false
}

// Whether `s` starts with U+2028 or U+2029.
@(private)
is_line_separator :: #force_inline proc "contextless" (s: []u8) -> bool {
	return len(s) >= 3 && s[0] == 0xE2 && s[1] == 0x80 && s[2] | 1 == 0xA9
}

@(private = "file")
put_line_comment :: #force_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, f: tape.Fact, depth: int, indent_now: bool, $T: Spec, $PRETTY: bool) {
	when PRETTY {
		if indent_now {
			line_indent(out, l, depth)
		}
	} else {
		if l.line_value {
			write.put_byte(out, '\n')
		}
	}
	l.line_value = false
	put_comment(out, w, l, f, false, T, PRETTY)
}

// Before value `s`: the inline comments of the value before it, after its comma, then its own lead comments, each on
// a line of its own.
@(private)
lead_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $PRETTY: bool) {
	inline_comments(out, w, l, T, PRETTY)
	for f in s.facts {
		if f.kind == .Comment && !after_key(w, l, s, f) {
			put_line_comment(out, w, l, f, s.depth, l.wrote, T, PRETTY)
			l.wrote = true
		}
	}
}

// Between the key and the value of member `s`: the lead comments of the value that stand after the key in the text,
// each a block comment followed by its value on the line where its body allows.
@(private)
key_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $PRETTY: bool) {
	for f in s.facts {
		if f.kind != .Comment || !after_key(w, l, s, f) {
			continue
		}
		if put_comment(out, w, l, f, true, T, PRETTY) {
			when PRETTY {
				line_indent(out, l, s.depth)
			}
		} else {
			when PRETTY {
				write.put_byte(out, ' ')
			}
		}
	}
}

// Whether lead comment `f` of member `s` stands after its key in the text.
@(private = "file")
after_key :: #force_inline proc(w: ^write.Tree, l: ^Layout, s: write.Step, f: tape.Fact) -> bool {
	return (l.copy_text || l.json5) && s.key != tape.NO_NODE && f.lo > w.nodes[s.key].lo
}

// Whether foot comment `f` of the root container stands after the root's close bracket in the text, so it follows the
// root.
@(private = "file")
after_root :: #force_inline proc(w: ^write.Tree, f: tape.Fact) -> bool {
	doc := w.doc
	return f.node == tape.ROOT && doc.root_close > 0 && doc.root_close <= u64(len(doc.src)) && f.lo >= doc.root_close && doc.src[doc.root_close - 1] | 0x20 == '}'
}

// Before the close of container `s`: the inline comments of its last child, then its foot comments, each on a line of
// its own, but for those of the root that follow it. Returns whether it wrote a foot.
@(private)
foot_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $PRETTY: bool) -> (feet: bool) {
	inline_comments(out, w, l, T, PRETTY)
	for f in s.facts {
		if f.kind == .Comment_Foot && !(s.depth == 0 && after_root(w, f)) {
			put_line_comment(out, w, l, f, s.depth + 1, true, T, PRETTY)
			feet = true
		}
	}
	return
}

// At the end of the text: the inline comments of the root, then the foot comments that follow it, all a scalar root's,
// and a line end after a last line comment.
@(private)
end_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $T: Spec, $PRETTY: bool) {
	l.line_comment = false
	inline_comments(out, w, l, T, PRETTY)
	for f in l.root_facts {
		if f.kind == .Comment_Foot && (w.nodes[f.node].kind < .Array || after_root(w, f)) {
			put_line_comment(out, w, l, f, 0, true, T, PRETTY)
		}
	}
	when PRETTY {
		if l.line_comment {
			write.put_byte(out, '\n')
		}
	}
}

// The inline comments of the value written last, on its line. A line comment ends the line, so one that another
// follows is written as a block comment where its body allows.
// Invariant: `k` is a valid index in `pending`, so `k + 1 <= len(pending)`.
@(private = "file")
inline_comments :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, $T: Spec, $PRETTY: bool) #no_bounds_check {
	pending := l.pending
	l.pending = nil
	for f, k in pending {
		if f.kind != .Comment_Inline {
			continue
		}
		more := false
		for g in pending[k + 1:] {
			more ||= g.kind == .Comment_Inline
		}
		// A block comment that holds U+2028 reads back as several lines in JSON5, so an inline comment after it would be read
		// as the next value's lead comment: it is dropped.
		if body, _ := write.comment_body(w.doc, f); T == .Json5 && more && holds_line_separator(body) {
			w.dropped += {f.kind}
			continue
		}
		when PRETTY {
			write.put_byte(out, ' ')
		}
		put_comment(out, w, l, f, more, T, PRETTY)
	}
}

// Writes a comment's body, under `ascii` with each character past ASCII as the text of a `\u` escape.
@(private = "file")
put_body :: proc(out: ^write.Out, l: ^Layout, body: []u8) {
	if l.ascii {
		put_ascii_span(out, body, false)
	} else {
		write.put(out, body)
	}
}

// Writes comment `f` as a line comment when it was one and its body holds no line end, else as a block comment when
// its body holds no `*/`, else drops it. With `block` it takes the block form where it can. In compact text a line
// comment ends with a line end, which pretty text writes after it anyway. Returns whether it wrote a line comment.
@(private = "file")
put_comment :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, f: tape.Fact, block: bool, $T: Spec, $PRETTY: bool) -> (line_comment: bool) #no_bounds_check {
	body, line := write.comment_body(w.doc, f)
	can_line, can_block := true, true
	for c, i in body {
		switch c {
		case '\n', '\r': can_line = false
		case '*':        can_block &&= i + 1 >= len(body) || body[i + 1] != '/'
		case 0xE2:       if T == .Json5 && is_line_separator(body[i:]) { can_line = false }
		}
	}
	switch {
	case can_line && (line && !(block && can_block) || !can_block):
		write.put(out, transmute([]u8)string("//"))
		put_body(out, l, body)
		when !PRETTY {
			write.put_byte(out, '\n')
			l.line_value = false
		}
		line_comment = true
	case can_block:
		write.put(out, transmute([]u8)string("/*"))
		put_body(out, l, body)
		write.put(out, transmute([]u8)string("*/"))
	case:
		w.dropped += {f.kind}
		return
	}
	l.line_comment = line_comment
	return
}

// `step_value` of the facts path, out of line for the reason `rows_scalar` gives: `put_scalar` writes a number's span
// through `tape.span_bytes`, and the checks of its two slices belong in one copy of the step, not in each
// `rows_fact_value`. The scalar's span is in bounds as `rows_scalar` says.
@(private = "file", cold)
rows_fact_step :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, s: write.Step, $T: Spec, $PRETTY: bool) -> bool {
	return step_value(out, w, l, s, T, true, false, PRETTY)
}

// A container with facts the rows route has open, whose facts are written at its close.
@(private)
Fact_Container :: struct {
	end:   tape.Node_Index,
	level: int, // its place on the stack of rows
	facts: []tape.Fact,
}

// What the rows route of a document with facts keeps beside its rows.
@(private)
Rows_Facts :: struct {
	spec:   Spec,
	row:    tape.Node_Index, // the first row from the one being written whose value holds facts, else the largest
	frames: [dynamic]Fact_Container, // the open containers with facts, the innermost last
}

// Where the innermost open container with facts ends, else the largest index.
@(private)
fact_container_end :: #force_inline proc "contextless" (f: ^Rows_Facts) -> tape.Node_Index {
	if n := len(f.frames); n > 0 {
		return f.frames[n - 1].end
	}
	return max(tape.Node_Index)
}

// Whether the container at `level` of the stack of rows has facts.
@(private)
fact_container_closes :: #force_inline proc "contextless" (f: ^Rows_Facts, level: int) -> bool {
	n := len(f.frames)
	return n > 0 && f.frames[n - 1].level == level
}

// Whether any of `facts` has a kind in `kinds`.
@(private = "file")
has_fact_kind :: proc "contextless" (facts: []tape.Fact, kinds: tape.Facts) -> bool {
	for f in facts {
		if f.kind in kinds {
			return true
		}
	}
	return false
}

// The step of value `at`, as `tree_next` gives it, for the rows route's facts path. `first` is whether the value is
// the first of its container, `key` its member's key or `NO_NODE`. Invariant: `at` is a valid index in `w.doc.nodes`.
@(private = "file", require_results)
value_step :: proc "contextless" (w: ^write.Tree, at, key: tape.Node_Index, depth: int, first: bool) -> write.Step #no_bounds_check {
	lo := write.node_facts(w, at)
	return {facts = w.facts[lo:w.fact], node = at, key = key, depth = depth, kind = .Scalar if w.nodes[at].kind < .Array else .Open, first = first}
}

// The first row from `i` of a walk by rows whose value holds facts, a member's row being its key's, else the largest
// index. Facts on a key are no step's, and are dropped as the facts before a value are.
// Invariant: `0 <= w.fact <= len(w.facts)`, every fact node `< w.end` is in `w.doc.nodes`, and object keys occupy 1 node.
@(private, require_results)
fact_row :: proc "contextless" (w: ^write.Tree, i: tape.Node_Index) -> tape.Node_Index #no_bounds_check {
	for w.fact < len(w.facts) {
		at := w.facts[w.fact].node
		if at >= w.end {
			break
		}
		if w.nodes[at].role != .Key {
			row := at - 1 if at > i && w.nodes[at - 1].role == .Key else at
			if row >= i {
				return row
			}
		}
		w.dropped += {w.facts[w.fact].kind} & w.holds
		w.fact += 1
	}
	return max(tape.Node_Index)
}

// Writes row `i`, and a member's value with its key, and returns the row after. A row that holds facts, or that follows
// a value whose comments are owed, takes the facts path.
@(private)
rows_row :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, r: ^Rows($PRETTY), held: ^int, f: ^Rows_Facts, i: tape.Node_Index, $TEXT: Rows_Text) -> (next: tape.Node_Index, ok: bool) {
	if i == f.row || l.pending != nil {
		return rows_fact_value(out, w, l, r, held, f, i)
	}
	return i + 1, rows_rare(out, w, l, r, held, i, Spec.Json5 when TEXT == .Json5 else Spec.Json)
}

// `rows_fact_value_as` for the spec of the write.
@(private = "file", cold)
rows_fact_value :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, r: ^Rows($PRETTY), held: ^int, f: ^Rows_Facts, i: tape.Node_Index) -> (tape.Node_Index, bool) {
	if f.spec == .Jsonc {
		return rows_fact_value_as(out, w, l, r, held, f, i, .Jsonc)
	}
	return rows_fact_value_as(out, w, l, r, held, f, i, .Json5)
}

// Writes the value of row `i`, or the member whose key it is, as the layout loop of `write_tree` does, with the comments
// on it, and opens its container. Returns the row after, and false with `w.err` set when it cannot.
// Invariant: `i` (and `i + 1` for a key) lies in `w.nodes`, and `r.stack[r.top + 1]` is valid after `grow_stack`.
@(private = "file")
rows_fact_value_as :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, r: ^Rows($PRETTY), held: ^int, f: ^Rows_Facts, i: tape.Node_Index, $T: Spec) -> (tape.Node_Index, bool) #no_bounds_check {
	at, key := i, tape.NO_NODE
	if w.nodes[i].role == .Key {
		key, at = i, i + 1
	}
	t := w.nodes[at]
	if t.kind >= .Array {
		if t.spelling & tape.CONTAINER_PARTIAL != 0 {
			w.err = write.Refused{at, .Partial}
			return i, false
		}
		if r.top + 1 == held^ {
			if aerr := hook.grow_stack(&r.stack, held, ROW_LEVELS, w.allocator); aerr != nil {
				w.err = aerr
				return i, false
			}
		}
	}
	s := value_step(w, at, key, r.top, r.after != 2)
	l.line_value, l.wrote = r.after == 2, r.top > 0 || r.after != 0
	if !rows_fact_step(out, w, l, s, T, PRETTY) {
		return i, false
	}
	if t.kind < .Array {
		r.after = 2
		if !has_fact_kind(l.pending, {.Comment_Inline}) {
			l.pending = nil
		}
		return at + 1, true
	}
	open := bracket_of(t.kind)
	r.top += 1
	r.stack[r.top] = {at + tape.Node_Index(t.n), u32(open) + 2}
	r.after = 1
	if has_fact_kind(s.facts, {.Comment_Inline, .Comment_Foot}) {
		if n_app, err := append(&f.frames, Fact_Container{end = at + tape.Node_Index(t.n), level = r.top, facts = s.facts}); err != nil || n_app == 0 {
			w.err = err if err != nil else .Out_Of_Memory
			return i, false
		}
	}
	return at + 1, true
}

// `rows_fact_close_as` for the spec of the write.
@(private, cold)
rows_fact_close :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, r: ^Rows($PRETTY), f: ^Rows_Facts) {
	if f.spec == .Jsonc {
		rows_fact_close_as(out, w, l, r, f, .Jsonc)
	} else {
		rows_fact_close_as(out, w, l, r, f, .Json5)
	}
}

// Writes the close of the innermost container as the layout loop of `write_tree` does, with the comments before it, and
// its own after.
// Invariant: `1 <= r.top < held` and `len(f.frames) > 0` when `fact_container_closes(f, r.top)` holds.
@(private = "file")
rows_fact_close_as :: proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, r: ^Rows($PRETTY), f: ^Rows_Facts, $T: Spec) #no_bounds_check {
	s := write.Step{depth = r.top - 1, kind = .Close, first = r.after == 1}
	if fact_container_closes(f, r.top) {
		s.facts = f.frames[len(f.frames) - 1].facts
		pop(&f.frames)
	}
	l.line_value, l.wrote = r.after == 2, true
	step_close(out, w, l, s, u8(r.stack[r.top].close), T, true, PRETTY)
	if !has_fact_kind(l.pending, {.Comment_Inline}) {
		l.pending = nil
	}
	r.top -= 1
	r.after = 2
}

// The comments after the last value of the text, for the spec of the write.
@(private, cold)
rows_fact_end :: #force_no_inline proc(out: ^write.Out, w: ^write.Tree, l: ^Layout, spec: Spec, $PRETTY: bool) {
	if w.err != nil {
		return
	}
	if spec == .Jsonc {
		end_comments(out, w, l, .Jsonc, PRETTY)
	} else {
		end_comments(out, w, l, .Json5, PRETTY)
	}
}
