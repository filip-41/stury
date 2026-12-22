package hcl

import "base:runtime"
import "core:io"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// HCL2 writer (`write`, `write_to`).
// Reuses `lib/ops/write` (`to_buffer`, `to_sink`, `Tree`, `Out`) and `lib/codec/config`
// (`write_comments`, `write_inline_comment`, `write_double_quoted`).
// Emits idiomatic HCL2 `type "label1" "label2" { ... }` blocks for `STYLE_BLOCK`/`STYLE_IMPLICIT` containers
// (and explicit `.Style = .Block` facts), honors `.Style = .Plain` on valid expressions, and dispatches native
// comment-free HCL documents through the register-hoisted `write_hcl_fast` path.

Write_Options :: write.Options
Write_Error :: write.Error

@(private, rodata)
INDENT_SPACES := "                                                                "
@(private, rodata)
INDENT_TABS := "\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t"

// Writes `depth` indentation levels into `out` according to `opts` (`tab` or `indent` spaces).
// Pretty-print only: `opts.indent <= 0` defaults to 2 spaces (unlike `write.Options.indent == 0` compact semantics).
@(private = "file")
write_indent :: #force_inline proc(out: ^write.Out, depth: int, opts: write.Options) {
	if depth <= 0 {
		return
	}
	if opts.tab {
		total := depth
		for total > 0 {
			take := min(total, len(INDENT_TABS))
			write.put_str(out, INDENT_TABS[:take])
			total -= take
		}
		return
	}
	spaces := int(opts.indent)
	if spaces <= 0 {
		spaces = 2
	}
	total := depth * spaces
	for total > 0 {
		take := min(total, len(INDENT_SPACES))
		write.put_str(out, INDENT_SPACES[:take])
		total -= take
	}
}

@(private = "file")
HELD :: tape.COMMENTS + {.Style, .Template_Syntax}

// Writes value `opts.node` of `doc` (which must be an `.Object`) as HCL2 in a caller-owned buffer from `allocator`.
@(require_results)
write :: proc(doc: ^tape.Document, spec := Spec.Hcl, opts := Write_Options{}, allocator := context.allocator) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	return write.to_buffer(doc, u8(spec), opts, allocator, write_out)
}

// Writes value `opts.node` of `doc` as HCL2 into `sink`.
@(require_results)
write_to :: proc(sink: io.Writer, doc: ^tape.Document, spec := Spec.Hcl, opts := Write_Options{}, allocator := context.allocator) -> (dropped: tape.Facts, err: Write_Error) {
	return write.to_sink(sink, doc, u8(spec), opts, allocator, write_out)
}

@(private)
write_check :: proc "contextless" (spec: u8, opts: Write_Options, allow_node := true) -> Write_Error {
	allowed := write.Option_Flags{.Indent, .Sort_Keys, .Ascii, .Node} if allow_node else write.Option_Flags{.Indent, .Sort_Keys, .Ascii}
	return write.check_options(spec, u8(max(Spec)), opts, allowed)
}

@(private = "file")
Label_Ref :: struct {
	raw_name: string,
	pool_lo:  u32,
	pool_n:   u32,
	in_pool:  bool,
}

@(private = "file")
W_Member :: struct {
	key:      tape.Node_Index,
	value:    tape.Node_Index,
	raw_name: string, // direct slice into `doc.src` when `!in_pool`
	pool_lo:  u32,    // offset into `Writing.key_pool` when `in_pool`
	pool_n:   u32,
	in_pool:  bool,
	is_expr:  bool,
}
when size_of(int) == 8 {
	#assert(size_of(W_Member) == 40)
} else {
	#assert(size_of(W_Member) <= 32)
}

@(private)
Frame_Kind :: enum u8 {
	Body,            // Root or `STYLE_BLOCK` body (keys are bare idents, blocks allowed)
	Literal_Object,  // `STYLE_LITERAL` `{ ... }` object
	Literal_Array,   // `STYLE_LITERAL` `[ ... ]` tuple
	Implicit_Labels, // `STYLE_IMPLICIT` label-map wrapper
	Implicit_Array,  // `STYLE_IMPLICIT` promoted block array
}

@(private = "file")
W_Frame :: struct {
	node:      tape.Node_Index,
	lo:        int,
	cur:       int,
	hi:        int,
	pool_mark: int,
	depth:     int,
	label_lo:  int,
	kind:      Frame_Kind,
}

@(private = "file")
Writing :: struct {
	w:            write.Tree,
	out:          ^write.Out,
	opts:         Write_Options,
	reader:       tape.Reader,
	members:      [dynamic]W_Member,
	key_pool:     [dynamic]u8,
	dup_slots:    [dynamic]u32,
	stack:        [dynamic]W_Frame,
	block_labels: [dynamic]Label_Ref,
	indent_b:     [dynamic]u8,
	is_hcl:       bool,
	native_clean: bool, // `is_hcl && .Tolerated not_in doc.flags`
	comments:     bool,
}


@(private = "file")
member_name :: #force_inline proc "contextless" (t: ^Writing, m: W_Member) -> string #no_bounds_check {
	if !m.in_pool {
		return m.raw_name
	}
	return string(t.key_pool[m.pool_lo : m.pool_lo + m.pool_n])
}

@(private = "file")
member_label :: #force_inline proc "contextless" (m: W_Member) -> Label_Ref {
	return {raw_name = m.raw_name, pool_lo = m.pool_lo, pool_n = m.pool_n, in_pool = m.in_pool}
}

@(private = "file")
ref_name :: #force_inline proc "contextless" (t: ^Writing, r: Label_Ref) -> string #no_bounds_check {
	if !r.in_pool {
		return r.raw_name
	}
	return string(t.key_pool[r.pool_lo : r.pool_lo + r.pool_n])
}

@(private = "file")
is_ascii_str :: #force_inline proc "contextless" (s: string) -> bool {
	b := transmute([]u8)s
	return kernel.ascii_prefix(b) == len(b)
}

// Reports whether `.Plain` expression `s` contains a `<<` heredoc opener and terminates with a heredoc
// closing marker line (no trailing delimiter/newline), requiring a newline before `,` or inline comments.
@(private)
plain_ends_with_heredoc :: proc(s: string) -> bool #no_bounds_check {
	b := transmute([]u8)s
	n := len(b)
	if n < 5 {
		return false
	}
	last := b[n - 1]
	if last == '\n' || last == ')' || last == ']' || last == '}' || last == '"' {
		return false
	}
	has_opener := false
	for i := 0; i + 2 < n; i += 1 {
		if b[i] == '<' && b[i + 1] == '<' {
			has_opener = true
			break
		}
	}
	if !has_opener {
		return false
	}
	// Find the start of the last line in `s`.
	line_lo := n
	for line_lo > 0 && b[line_lo - 1] != '\n' {
		line_lo -= 1
	}
	if line_lo == 0 {
		return false
	}
	// A heredoc closing marker line consists solely of optional horizontal whitespace + one identifier.
	p := line_lo
	for p < n && config.is_hws(b[p]) {
		p += 1
	}
	return is_hcl_ident(string(b[p:]))
}

// Effective style for `node`: honors native/materialized HCL styles and explicit `.Style` facts on foreign
// documents, while ignoring implicit foreign format styles (e.g. YAML/TOML `.Block` / `.Plain` defaults).
@(private = "file")
node_style :: #force_inline proc "contextless" (t: ^Writing, node: tape.Node_Index) -> tape.Style {
	doc := t.w.doc
	if !t.is_hcl && .Styles in doc.flags {
		return .None
	}
	return tape.style(doc, node)
}

// Returns an indentation string for `depth` levels (zero-alloc for `need <= 64`, otherwise reusing `t.indent_b`).
@(private = "file")
indent_str :: proc(t: ^Writing, depth: int) -> (string, bool) {
	if depth <= 0 {
		return "", true
	}
	need := depth if t.opts.tab else depth * (int(t.opts.indent) if t.opts.indent > 0 else 2)
	if need <= len(INDENT_SPACES) {
		return INDENT_TABS[:need] if t.opts.tab else INDENT_SPACES[:need], true
	}
	old_len := len(t.indent_b)
	if need > old_len {
		if resize(&t.indent_b, need) != nil {
			t.w.err = .Out_Of_Memory
			return "", false
		}
		ch := u8('\t') if t.opts.tab else u8(' ')
		for i in old_len ..< need {
			t.indent_b[i] = ch
		}
	}
	return string(t.indent_b[:need]), true
}

@(private = "file")
read_key_text :: #force_inline proc(t: ^Writing, c: tape.Children, kn: tape.Node_Index) -> (kstr: string, ok: bool) {
	if kn != tape.NO_NODE {
		if t.w.doc.nodes[kn].kind > .Plain {
			return "", false
		}
		return write.text_of(&t.w, kn)
	}
	if c.keys_n != 0 {
		return write.text_of_token(&t.w, tape.cell_key(t.reader, c))
	}
	return "", false
}

// Verifies every direct key of object `node` is a valid HCL2 identifier (and ASCII if `t.opts.ascii`).
@(private = "file")
all_body_keys_valid :: proc(t: ^Writing, node: tape.Node_Index) -> bool {
	c, p, cerr := tape.children(t.reader, node, t.w.allocator, .Group)
	if cerr != nil {
		t.w.err = cerr
		return false
	}
	if p != .Found {
		return true
	}
	defer tape.destroy_children(&c)
	for {
		kn, _, np := tape.next_child(t.reader, &c, .Group)
		if np != .Found {
			break
		}
		kstr, kok := read_key_text(t, c, kn)
		if !kok || !is_hcl_ident(kstr) || (t.opts.ascii && !is_ascii_str(kstr)) {
			return false
		}
	}
	return true
}

// Validates that `node` is a well-formed HCL2 block or uniform-arity label tree terminating in `.Block` objects.
@(private = "file")
check_block_subtree :: proc(t: ^Writing, node: tape.Node_Index, budget: int) -> (label_depth: int, ok: bool) {
	if budget <= 0 {
		return 0, false
	}
	doc := t.w.doc
	nd := doc.nodes[node]
	if (nd.spelling & tape.CONTAINER_PARTIAL) != 0 || tape.child_count(doc, node, nd) < 0 {
		return 0, false
	}
	st := node_style(t, node)
	if nd.kind == .Object && st == .Block {
		return 0, all_body_keys_valid(t, node)
	}
	if st != .Implicit {
		return 0, false
	}
	if nd.kind == .Array {
		c, p, cerr := tape.children(t.reader, node, t.w.allocator, .Group)
		if cerr != nil {
			t.w.err = cerr
			return 0, false
		}
		if p != .Found {
			return 0, false
		}
		defer tape.destroy_children(&c)
		count := 0
		for {
			_, vn, np := tape.next_child(t.reader, &c, .Group)
			if np != .Found {
				break
			}
			count += 1
			if doc.nodes[vn].kind != .Object || node_style(t, vn) != .Block {
				return 0, false
			}
			if !all_body_keys_valid(t, vn) {
				return 0, false
			}
		}
		return 0, count > 0
	}
	if nd.kind == .Object {
		c, p, cerr := tape.children(t.reader, node, t.w.allocator, .Group)
		if cerr != nil {
			t.w.err = cerr
			return 0, false
		}
		if p != .Found {
			return 0, false
		}
		defer tape.destroy_children(&c)
		expected := -1
		for {
			kn, vn, np := tape.next_child(t.reader, &c, .Group)
			if np != .Found {
				break
			}
			if kn != tape.NO_NODE && doc.nodes[kn].kind > .Plain {
				return 0, false
			}
			sub_d, sub_ok := check_block_subtree(t, vn, budget - 1)
			if !sub_ok {
				return 0, false
			}
			if expected < 0 {
				expected = sub_d
			} else if sub_d != expected {
				return 0, false
			}
		}
		return expected + 1, expected >= 0
	}
	return 0, false
}

@(private = "file")
is_block_subtree :: proc(t: ^Writing, node: tape.Node_Index) -> bool {
	if t.native_clean && !t.opts.ascii {
		st := node_style(t, node)
		return st == .Block || st == .Implicit
	}
	_, ok := check_block_subtree(t, node, 32)
	return ok
}

// Validates that `s` can be emitted verbatim as a single HCL2 expression with no trailing comments or newlines.
// When `allow_any_expr` is false (`.@style = "plain"` on a `.String`), requires a symbolic `.Plain` expression;
// when `allow_any_expr` is true (materialized `.Plain` / `.Raw` values), accepts any single valid HCL2 expression.
// Also reports whether the expression is or ends with a heredoc marker and returns any parse fault.
@(private)
validate_hcl_expr :: proc(
	s: string,
	allocator: runtime.Allocator,
	allow_any_expr := false,
) -> (valid: bool, ends_heredoc: bool, parse_err: tape.Error) {
	if len(s) == 0 || s[0] == '\n' || s[0] == '\r' || s[len(s) - 1] == '\n' || s[len(s) - 1] == '\r' {
		return false, false, nil
	}
	wrapped, aerr := make([]u8, 5 + len(s), allocator)
	if aerr != nil {
		return false, false, aerr
	}
	defer delete(wrapped, allocator)
	wrapped[0], wrapped[1], wrapped[2], wrapped[3] = 'v', ' ', '=', ' '
	copy(wrapped[4:], s)
	wrapped[4 + len(s)] = '\n'

	p: Parser
	defer parser_destroy(&p)
	if !parser_init(&p, wrapped, tape.read_depth({}), 0, 0, allocator, pre_size = false) {
		return false, false, .Out_Of_Memory
	}
	if !parse_all(&p, false) {
		_, err, _ := hook.walk_error(p.fail, &RULES)
		return false, false, err
	}
	if len(p.tree.comments) != 0 {
		return false, false, nil
	}
	root := &p.tree.nodes[0]
	if root.first == NIL || p.tree.nodes[root.first].next != NIL {
		return false, false, nil
	}
	child := &p.tree.nodes[root.first]
	if !allow_any_expr {
		if child.meta.kind != .Scalar || child.value.kind != .Plain || child.value.lo != 4 || int(child.value.n) != len(s) {
			return false, false, nil
		}
		return true, plain_ends_with_heredoc(s), nil
	}
	lo, hi: u64
	if child.meta.kind == .Scalar {
		lo, hi = hcl_value_span(wrapped, child.value)
	} else {
		if (child.value.spelling & tape.CONTAINER_STYLE) != STYLE_LITERAL {
			return false, false, nil
		}
		lo = child.value.lo
		hi = child.value.lo + u64(child.value.n) + 1
	}
	if lo != 4 || hi != u64(4 + len(s)) {
		return false, false, nil
	}
	hd := child.meta.kind == .Scalar &&
		((child.value.spelling & SPELLING_HEREDOC_MASK) != 0 ||
			(child.value.kind == .Plain && plain_ends_with_heredoc(string(wrapped[child.value.lo:][:child.value.n]))))
	return true, hd, nil
}

// Collects children of container `node` into `t.members[lo:hi]`, enforcing identifier keys in bodies,
// duplicate-key refusal on non-native/tolerated objects, and optional `opts.sort_keys` ordering.
@(private = "file")
collect_children :: proc(t: ^Writing, node: tape.Node_Index, is_object: bool, in_body: bool) -> (lo, hi, pool_mark: int, ok: bool) #no_bounds_check {
	doc := t.w.doc
	nd := doc.nodes[node]
	if (nd.spelling & tape.CONTAINER_PARTIAL) != 0 || tape.child_count(doc, node, nd) < 0 {
		t.w.err = write.Refused{node, .Partial}
		return 0, 0, 0, false
	}
	lo = len(t.members)
	pool_mark = len(t.key_pool)

	c, p, cerr := tape.children(t.reader, node, t.w.allocator, .Group)
	if cerr != nil {
		t.w.err = cerr
		return 0, 0, 0, false
	}
	if p == .Not_Loaded {
		t.w.err = write.Refused{node, .Partial}
		return 0, 0, 0, false
	}
	if p != .Found {
		return lo, lo, pool_mark, true
	}
	defer tape.destroy_children(&c)

	for {
		kn, vn, np := tape.next_child(t.reader, &c, .Group)
		if np == .Not_Loaded {
			t.w.err = write.Refused{node, .Partial}
			return 0, 0, 0, false
		}
		if np != .Found {
			break
		}
		m := W_Member{
			key     = kn,
			value   = vn,
			is_expr = is_object && !in_body && t.is_hcl && kn != tape.NO_NODE && (doc.nodes[kn].spelling & SPELLING_EXPR_KEY) != 0,
		}
		if is_object {
			kstr, kok := read_key_text(t, c, kn)
			if !kok {
				if t.w.err == nil {
					t.w.err = write.Refused{kn if kn != tape.NO_NODE else vn, .No_Spelling}
				}
				return 0, 0, 0, false
			}
			if in_body {
				if !is_hcl_ident(kstr) || (t.opts.ascii && !is_ascii_str(kstr)) {
					t.w.err = write.Refused{kn if kn != tape.NO_NODE else vn, .No_Spelling}
					return 0, 0, 0, false
				}
			}
			if write.in_scratch(&t.w, kstr) {
				plo := u32(len(t.key_pool))
				if len(kstr) > 0 {
					if cnt, err := append(&t.key_pool, ..transmute([]u8)kstr); err != nil || cnt == 0 {
						t.w.err = err if err != nil else .Out_Of_Memory
						return 0, 0, 0, false
					}
				}
				m.pool_lo = plo
				m.pool_n = u32(len(kstr))
				m.in_pool = true
			} else {
				m.raw_name = kstr
			}
		}
		if cnt, err := append(&t.members, m); err != nil || cnt == 0 {
			t.w.err = err if err != nil else .Out_Of_Memory
			return 0, 0, 0, false
		}
	}
	hi = len(t.members)
	if !is_object || hi - lo <= 1 {
		return lo, hi, pool_mark, true
	}

	// Sort keys when `opts.sort_keys`; check duplicates unless native un-tolerated HCL already enforced uniqueness.
	count := hi - lo
	if t.opts.sort_keys {
		base_sort.by_with_data(t.members[lo:hi], proc(a, b: W_Member, data: rawptr) -> bool {
			w := (^Writing)(data)
			sa := member_name(w, a)
			sb := member_name(w, b)
			if sa != sb {
				return sa < sb
			}
			if a.is_expr != b.is_expr {
				return !a.is_expr
			}
			return a.value < b.value
		}, t)
		if !t.native_clean {
			for i := lo + 1; i < hi; i += 1 {
				if member_name(t, t.members[i]) == member_name(t, t.members[i - 1]) && t.members[i].is_expr == t.members[i - 1].is_expr {
					dup_node := t.members[i].key if t.members[i].key != tape.NO_NODE else t.members[i].value
					t.w.err = write.Refused{dup_node, .No_Spelling}
					return 0, 0, 0, false
				}
			}
		}
		return lo, hi, pool_mark, true
	}

	if t.native_clean {
		return lo, hi, pool_mark, true
	}

	if count < INDEXED_AFTER {
		for i := lo + 1; i < hi; i += 1 {
			si := member_name(t, t.members[i])
			ei := t.members[i].is_expr
			for j := lo; j < i; j += 1 {
				if member_name(t, t.members[j]) == si && t.members[j].is_expr == ei {
					dup_node := t.members[i].key if t.members[i].key != tape.NO_NODE else t.members[i].value
					t.w.err = write.Refused{dup_node, .No_Spelling}
					return 0, 0, 0, false
				}
			}
		}
		return lo, hi, pool_mark, true
	}

	// O(N) open-addressed duplicate check for wide objects (>= INDEXED_AFTER keys).
	size := 64
	for count > size - (size >> 2) {
		size *= 2
	}
	if resize(&t.dup_slots, size) != nil {
		t.w.err = .Out_Of_Memory
		return 0, 0, 0, false
	}
	for i in 0 ..< size {
		t.dup_slots[i] = 0
	}
	mask := size - 1
	for idx in 0 ..< count {
		m := t.members[lo + idx]
		name := member_name(t, m)
		h := int(tape.text_hash(transmute([]u8)name)) & mask
		for t.dup_slots[h] != 0 {
			prev := t.members[lo + int(t.dup_slots[h] - 1)]
			if member_name(t, prev) == name && prev.is_expr == m.is_expr {
				dup_node := m.key if m.key != tape.NO_NODE else m.value
				t.w.err = write.Refused{dup_node, .No_Spelling}
				return 0, 0, 0, false
			}
			h = (h + 1) & mask
		}
		t.dup_slots[h] = u32(idx + 1)
	}
	return lo, hi, pool_mark, true
}

@(private = "file")
has_foot_comments :: proc(t: ^Writing, node: tape.Node_Index) -> bool {
	if !t.comments || .Comment_Foot not_in t.w.doc.present {
		return false
	}
	for cf in tape.facts_of(t.w.doc, node) {
		if cf.kind == .Comment_Foot {
			return true
		}
	}
	return false
}

@(private = "file")
shrink :: #force_inline proc "contextless" (arr: ^[dynamic]$T, n: int) {
	(^runtime.Raw_Dynamic_Array)(arr).len = n
}

@(private = "file")
push_frame :: #force_inline proc(t: ^Writing, frame: W_Frame) -> bool {
	if cnt, err := append(&t.stack, frame); err != nil || cnt == 0 {
		t.w.err = err if err != nil else .Out_Of_Memory
		return false
	}
	return true
}

@(private = "file")
open_implicit_frame :: #force_inline proc(t: ^Writing, node: tape.Node_Index, depth, label_lo: int) -> bool {
	if t.comments {
		ind, iok := indent_str(t, depth)
		if !iok {
			return false
		}
		config.write_comments(&t.w, t.out, node, ind)
	}
	next_is_obj := t.w.doc.nodes[node].kind == .Object
	c_lo, c_hi, c_pool, cc_ok := collect_children(t, node, next_is_obj, false)
	if !cc_ok {
		return false
	}
	return push_frame(t, W_Frame{
		node      = node,
		lo        = c_lo,
		cur       = c_lo,
		hi        = c_hi,
		pool_mark = c_pool,
		depth     = depth,
		label_lo  = label_lo,
		kind      = .Implicit_Labels if next_is_obj else .Implicit_Array,
	})
}

@(private = "file")
write_block_open :: proc(t: ^Writing, node: tape.Node_Index, depth: int, label_lo: int, extra_label: Maybe(Label_Ref)) -> bool {
	if t.comments {
		ind, iok := indent_str(t, depth)
		if !iok {
			return false
		}
		config.write_comments(&t.w, t.out, node, ind)
	}
	if depth > 0 {
		write_indent(t.out, depth, t.opts)
	}
	write.put_str(t.out, ref_name(t, t.block_labels[label_lo]))
	for li := label_lo + 1; li < len(t.block_labels); li += 1 {
		write.put_byte(t.out, ' ')
		config.write_double_quoted(t.out, ref_name(t, t.block_labels[li]), t.opts.ascii, escape_hcl_templates = true)
	}
	if ex, has_ex := extra_label.?; has_ex {
		write.put_byte(t.out, ' ')
		config.write_double_quoted(t.out, ref_name(t, ex), t.opts.ascii, escape_hcl_templates = true)
	}
	write.put_byte(t.out, ' ')

	c_lo, c_hi, c_pool, cc_ok := collect_children(t, node, true, true)
	if !cc_ok {
		return false
	}
	if c_lo == c_hi && !has_foot_comments(t, node) {
		write.put_str(t.out, "{}")
		if t.comments {
			config.write_inline_comment(&t.w, t.out, node)
		}
		write.put_byte(t.out, '\n')
		return t.out.err == nil
	}
	write.put_str(t.out, "{\n")
	if !push_frame(t, W_Frame{
		node      = node,
		lo        = c_lo,
		cur       = c_lo,
		hi        = c_hi,
		pool_mark = c_pool,
		depth     = depth + 1,
		kind      = .Body,
	}) {
		return false
	}
	return t.out.err == nil
}

// Trims ASCII spaces and tabs from both ends of `s` without a context or allocation.
@(private = "file")
heredoc_trim_hws :: proc "contextless" (s: string) -> string #no_bounds_check {
	i, j := 0, len(s)
	for i < j && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r') {
		i += 1
	}
	for j > i && (s[j - 1] == ' ' || s[j - 1] == '\t' || s[j - 1] == '\r') {
		j -= 1
	}
	return s[i:j]
}

// Reports whether `s` has a line whose only non-space text is `marker`, which would close a heredoc early.
@(private = "file")
heredoc_marker_used :: proc "contextless" (s, marker: string) -> bool #no_bounds_check {
	start := 0
	for start <= len(s) {
		end := strings.index_byte(s[start:], '\n')
		line := s[start:] if end < 0 else s[start:start+end]
		if heredoc_trim_hws(line) == marker {
			return true
		}
		if end < 0 {
			break
		}
		start += end + 1
	}
	return false
}

// Writes heredoc body text, doubling `${` / `%{` when the value is literal rather than a live template.
@(private = "file")
write_heredoc_text :: proc(out: ^write.Out, s: string, escape_templates: bool) {
	if !escape_templates {
		write.put_str(out, s)
		return
	}
	i := 0
	for i < len(s) {
		c := s[i]
		if (c == '$' || c == '%') && i + 1 < len(s) && s[i + 1] == '{' {
			write.put_byte(out, c)
			write.put_byte(out, c)
			write.put_byte(out, '{')
			i += 2
			continue
		}
		write.put_byte(out, c)
		i += 1
	}
}

// Picks an unused marker from `EOT`, `EOT1..EOT999` in at most one extra pass over `s`.
@(private = "file")
heredoc_pick_marker :: proc "contextless" (s: string, buf: ^[32]u8) -> (marker: string, ok: bool) #no_bounds_check {
	if !heredoc_marker_used(s, "EOT") {
		return "EOT", true
	}
	used: [128]u8
	start := 0
	for start <= len(s) {
		end := strings.index_byte(s[start:], '\n')
		line := heredoc_trim_hws(s[start:] if end < 0 else s[start : start + end])
		if len(line) > 3 && len(line) <= 6 && line[0] == 'E' && line[1] == 'O' && line[2] == 'T' && line[3] >= '1' && line[3] <= '9' {
			num := 0
			valid := true
			for k in 3 ..< len(line) {
				c := line[k]
				if c < '0' || c > '9' {
					valid = false
					break
				}
				num = num * 10 + int(c - '0')
			}
			if valid && num >= 1 && num < 1000 {
				used[num >> 3] |= u8(1) << uint(num & 7)
			}
		}
		if end < 0 {
			break
		}
		start += end + 1
	}
	buf[0], buf[1], buf[2] = 'E', 'O', 'T'
	for i in 1 ..< 1000 {
		if (used[i >> 3] & (u8(1) << uint(i & 7))) == 0 {
			n := 3 + spell.put_i64(&buf[3], i64(i))
			return string(buf[:n]), true
		}
	}
	return "", false
}

// Writes `s` as an HCL heredoc at `depth`, preserving the native marker when the document came from HCL. False when
// `s` cannot be spelled as a heredoc (no trailing newline, CRLF, marker collision, or tab/space fallback).
@(private)
write_heredoc :: proc(
	out: ^write.Out,
	doc: ^tape.Document,
	opts: Write_Options,
	node: tape.Node_Index,
	s: string,
	depth: int,
	style: tape.Style,
	native_clean: bool,
) -> bool #no_bounds_check {
	if len(s) == 0 || s[len(s) - 1] != '\n' {
		return false
	}
	vn := doc.nodes[node]
	in_bounds := vn.lo <= u64(len(doc.src)) && u64(vn.n) <= u64(len(doc.src)) - vn.lo
	indented := style == .Literal
	marker := ""
	if .Held not_in doc.flags && vn.spelling & SPELLING_HEREDOC_MASK != 0 && in_bounds {
		indented = vn.spelling & SPELLING_HEREDOC_INDENT != 0
		raw := doc.src[vn.lo:][:vn.n]
		if nl := strings.index_byte(string(raw), '\n'); nl > 2 {
			m := raw[2:nl]
			if len(m) > 0 && m[len(m) - 1] == '\r' {
				m = m[:len(m) - 1]
			}
			if len(m) > 0 && m[0] == '-' {
				m = m[1:]
			}
			if len(m) > 0 && is_hcl_ident(string(m)) {
				marker = string(m)
			}
		}
	}
	marker_buf: [32]u8 = ---
	if marker == "" {
		mok: bool
		marker, mok = heredoc_pick_marker(s, &marker_buf)
		if !mok {
			return false
		}
	} else if heredoc_marker_used(s, marker) {
		return false
	}

	escape_templates := !tape.template_syntax(doc, node)
	use_raw_body := false
	raw_body: []u8
	raw_min_indent := 0
	if !escape_templates && native_clean && .Held not_in doc.flags && vn.spelling & SPELLING_HEREDOC_MASK != 0 && in_bounds {
		if rb, rmin, rok := heredoc_body_and_indent(doc.src[vn.lo:][:vn.n], (vn.spelling & SPELLING_HEREDOC_INDENT) != 0); rok && len(rb) > 0 {
			use_raw_body, raw_body, raw_min_indent = true, rb, rmin
		}
	}

	if indented && opts.tab {
		// HCL2 `<<-` strips leading Unicode whitespace grapheme clusters (never skips all-ws lines),
		// but keep the `opts.tab` quoted fallback until writer tab-indentation rules are revised.
		return false
	}
	// Single pass over `s`: refuse `\r\n` (HCL2 normalizes CRLF -> LF on reparse), and for indented
	// non-raw bodies refuse all-space strings and drop `<<-` when every non-space line starts with `' '`.
	has_non_space := false
	min_leading_spaces := max(int)
	at_line_start := true
	line_spaces := 0
	line_has_non_space := false
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '\r' && i + 1 < len(s) && s[i + 1] == '\n' {
			return false
		}
		if indented && !use_raw_body {
			if c == '\n' {
				if line_has_non_space && line_spaces < min_leading_spaces {
					min_leading_spaces = line_spaces
				}
				at_line_start = true
				line_spaces = 0
				line_has_non_space = false
			} else if c != ' ' && c != '\r' {
				has_non_space = true
				line_has_non_space = true
				at_line_start = false
			} else if at_line_start && c == ' ' {
				line_spaces += 1
			}
		}
	}
	if indented && !use_raw_body {
		if !has_non_space {
			return false
		}
		if min_leading_spaces > 0 {
			indented = false
		}
	}

	write.put_str(out, "<<-" if indented else "<<")
	write.put_str(out, marker)
	write.put_byte(out, '\n')

	if use_raw_body {
		start := 0
		for start < len(raw_body) {
			end := start
			for end < len(raw_body) && raw_body[end] != '\n' {
				end += 1
			}
			line_hi := end - 1 if (end > start && raw_body[end - 1] == '\r') else end
			line_lo := start
			strip := 0
			for strip < raw_min_indent && line_lo + strip < line_hi && raw_body[line_lo + strip] == ' ' {
				strip += 1
			}
			line := string(raw_body[line_lo + strip : line_hi])
			if indented && len(line) > 0 {
				write_indent(out, depth + 1, opts)
			}
			if len(line) > 0 {
				write.put_str(out, line)
			}
			write.put_byte(out, '\n')
			if end >= len(raw_body) {
				break
			}
			start = end + 1
		}
		if indented {
			write_indent(out, depth, opts)
		}
	} else if indented {
		start := 0
		for start < len(s) {
			end := strings.index_byte(s[start:], '\n')
			line := s[start:] if end < 0 else s[start:start + end]
			if len(line) > 0 {
				write_indent(out, depth + 1, opts)
				write_heredoc_text(out, line, escape_templates)
			}
			write.put_byte(out, '\n')
			if end < 0 {
				break
			}
			start += end + 1
		}
		write_indent(out, depth, opts)
	} else {
		write_heredoc_text(out, s, escape_templates)
	}
	write.put_str(out, marker)
	return out.err == nil
}

@(private = "file")
can_copy_raw_hcl_quoted :: proc "contextless" (t: ^Writing, node: tape.Node_Index) -> bool #no_bounds_check {
	doc := t.w.doc
	if !t.native_clean || .Held in doc.flags {
		return false
	}
	nd := doc.nodes[node]
	if nd.kind != .String || (nd.spelling & tape.SPELLING_QUOTED) == 0 || (nd.spelling & SPELLING_HEREDOC_MASK) != 0 {
		return false
	}
	if (nd.spelling & tape.SPELLING_TEMPLATE) == 0 {
		return false
	}
	return nd.lo <= u64(len(doc.src)) && u64(nd.n) <= u64(len(doc.src)) - nd.lo
}

@(private = "file")
write_quoted_node :: proc(t: ^Writing, node: tape.Node_Index, s: string) #no_bounds_check {
	doc := t.w.doc
	template := tape.template_syntax(doc, node)
	if template && can_copy_raw_hcl_quoted(t, node) {
		nd := doc.nodes[node]
		raw := string(doc.src[nd.lo:][:nd.n])
		write.put_byte(t.out, '"')
		if !t.opts.ascii {
			write.put_str(t.out, raw)
		} else {
			config.write_hcl_raw_quoted_ascii(t.out, raw)
		}
		write.put_byte(t.out, '"')
		return
	}
	if template && t.native_clean && .Held not_in doc.flags {
		nd := doc.nodes[node]
		if (nd.spelling & SPELLING_HEREDOC_MASK) != 0 && nd.lo <= u64(len(doc.src)) && u64(nd.n) <= u64(len(doc.src)) - nd.lo {
			if rb, rmin, rok := heredoc_body_and_indent(doc.src[nd.lo:][:nd.n], (nd.spelling & SPELLING_HEREDOC_INDENT) != 0); rok {
				if rmin == 0 && !strings.contains(string(rb), "\r\n") {
					_ = config.emit_hcl_quoted_template(t.out, string(rb), t.opts.ascii)
					return
				}
				tmp, merr := make([dynamic]u8, 0, len(rb), t.w.allocator)
				if merr != nil {
					t.w.err = merr
					return
				}
				defer delete(tmp)
				p := 0
				at_start := true
				for p < len(rb) {
					if at_start && rmin > 0 {
						strip := 0
						for strip < rmin && p + strip < len(rb) && rb[p + strip] == ' ' {
							strip += 1
						}
						after := p + strip
						if after < len(rb) && rb[after] != '\n' && !(rb[after] == '\r' && after + 1 < len(rb) && rb[after + 1] == '\n') {
							p = after
						}
					}
					at_start = false
					b := rb[p]
					if (b == '$' || b == '%') && p + 2 < len(rb) && rb[p + 1] == b && rb[p + 2] == '{' {
						if _, aerr := append(&tmp, b, b, '{'); aerr != nil {
							t.w.err = aerr
							return
						}
						p += 3
						continue
					}
					if (b == '$' || b == '%') && p + 1 < len(rb) && rb[p + 1] == '{' {
						if end, tok := config.skip_hcl_template_span(rb, p); tok {
							for q := p; q < end; q += 1 {
								if rb[q] == '\r' && q + 1 < end && rb[q + 1] == '\n' {
									continue
								}
								if _, aerr := append(&tmp, rb[q]); aerr != nil {
									t.w.err = aerr
									return
								}
							}
							p = end
							continue
						}
					}
					if b == '\r' && p + 1 < len(rb) && rb[p + 1] == '\n' {
						p += 1
						continue
					}
					if _, aerr := append(&tmp, b); aerr != nil {
						t.w.err = aerr
						return
					}
					if b == '\n' {
						at_start = true
					}
					p += 1
				}
				_ = config.emit_hcl_quoted_template(t.out, string(tmp[:]), t.opts.ascii)
				return
			}
		}
	}
	if !template {
		config.write_double_quoted(t.out, s, t.opts.ascii, escape_hcl_templates = true)
		return
	}
	_ = config.emit_hcl_quoted_template(t.out, s, t.opts.ascii)
}

@(private = "file")
write_scalar :: proc(t: ^Writing, node: tape.Node_Index, depth: int) -> (ends_heredoc: bool, ok: bool) #no_bounds_check {
	doc := t.w.doc
	nd := doc.nodes[node]
	switch nd.kind {
	case .Null:
		write.put_str(t.out, "null")
	case .False:
		write.put_str(t.out, "false")
	case .True:
		write.put_str(t.out, "true")
	case .Number:
		nbuf: [write.NUMBER_ROOM]u8 = ---
		num_s, nok := write.number_text(&t.w, node, &nbuf)
		if !nok {
			if t.w.err == nil {
				t.w.err = write.Refused{node, .No_Spelling}
			}
			return false, false
		}
		if !t.native_clean && !tape.is_json_number(transmute([]u8)num_s) {
			t.w.err = write.Refused{node, .No_Spelling}
			return false, false
		}
		write.put_str(t.out, num_s)
	case .String:
		s, sok := write.text_of(&t.w, node)
		if !sok {
			if t.w.err == nil {
				t.w.err = write.Refused{node, .No_Spelling}
			}
			return false, false
		}
		if !t.native_clean && !utf8.valid_string(s) {
			t.w.err = write.Refused{node, .No_Spelling}
			return false, false
		}
		style := node_style(t, node)
		// Honor explicit `.Style = .Plain` on HCL documents (e.g. `.@style = "plain"`) when `s` is a valid HCL expression.
		if t.is_hcl && style == .Plain && (!t.opts.ascii || is_ascii_str(s)) {
			valid, hd, perr := validate_hcl_expr(s, t.w.allocator)
			if alloc_err, is_alloc := perr.(runtime.Allocator_Error); is_alloc {
				t.w.err = alloc_err
				return false, false
			}
			if valid {
				ends_heredoc = hd
				write.put_str(t.out, s)
				return ends_heredoc, t.out.err == nil
			}
		}
		if t.is_hcl && (style == .Literal || style == .Multiline_Single) && (!t.opts.ascii || is_ascii_str(s)) && write_heredoc(t.out, doc, t.opts, node, s, depth, style, t.native_clean) {
			ends_heredoc = true
		} else {
			if t.w.err != nil || t.out.err != nil {
				return false, false
			}
			if style != .None && style != .Double {
				t.w.dropped += {.Style}
			}
			write_quoted_node(t, node, s)
		}
	case .Plain:
		s, sok := write.text_of(&t.w, node)
		if !sok {
			if t.w.err == nil {
				t.w.err = write.Refused{node, .No_Spelling}
			}
			return false, false
		}
		if !t.native_clean && !utf8.valid_string(s) {
			t.w.err = write.Refused{node, .No_Spelling}
			return false, false
		}
		if (t.is_hcl || (doc.format != nil && .Plain_Exprs in doc.format.caps)) && node_style(t, node) != .Double && (!t.opts.ascii || is_ascii_str(s)) {
			if !t.native_clean {
				valid, _, perr := validate_hcl_expr(s, t.w.allocator, allow_any_expr = true)
				if alloc_err, is_alloc := perr.(runtime.Allocator_Error); is_alloc {
					t.w.err = alloc_err
					return false, false
				}
				if !valid {
					t.w.err = write.Refused{node, .No_Spelling}
					return false, false
				}
			}
			// Preserve native HCL symbolic expressions verbatim (`var.region`, `merge(...)`, etc.).
			ends_heredoc = plain_ends_with_heredoc(s)
			write.put_str(t.out, s)
		} else {
			if node_style(t, node) != .Double {
				t.w.dropped += {.Style}
			}
			config.write_double_quoted(t.out, s, t.opts.ascii, escape_hcl_templates = true)
		}
	case .Bytes:
		b64, bok := write.bytes_base64(&t.w, node)
		if !bok {
			if t.w.err == nil {
				t.w.err = write.Refused{node, .No_Spelling}
			}
			return false, false
		}
		config.write_double_quoted(t.out, b64, t.opts.ascii, escape_hcl_templates = true)
	case .Array, .Object, .End:
		t.w.err = write.Refused{node, .No_Spelling}
		return false, false
	}
	return ends_heredoc, t.out.err == nil
}

@(private)
write_out :: proc(out: ^write.Out, doc: ^tape.Document, spec: u8, opts: Write_Options, allocator: runtime.Allocator) -> (tape.Facts, write.Error) {
	if e := write_check(spec, opts); e != nil {
		return {}, e
	}
	if e := write.tree_check_root(doc, opts.node); e != nil {
		return {}, e
	}
	if doc.nodes[opts.node].kind != .Object {
		return {}, write.Refused{opts.node, .No_Spelling}
	}

	// Register-hoisted fast path for native un-tolerated, comment-free HCL documents (1 allocation).
	if opts.node == tape.ROOT &&
		doc.format == &FORMATS[.Hcl] &&
		.Tolerated not_in doc.flags &&
		.Held not_in doc.flags &&
		.Templates not_in doc.flags &&
		.Styles in doc.flags &&
		len(doc.facts) == 0 &&
		(doc.present & tape.COMMENTS) == {} &&
		!opts.sort_keys &&
		!opts.ascii &&
		doc.partial == nil &&
		(doc.present & ~HELD) == {} {
		if ferr := write_hcl_fast(out, doc, opts, allocator); ferr != nil {
			return {}, ferr
		}
		return {}, nil
	}

	t := Writing{
		out          = out,
		opts         = opts,
		is_hcl       = doc.format == &FORMATS[.Hcl],
		native_clean = doc.format == &FORMATS[.Hcl] && doc.flags & {.Tolerated, .Synthetic_Src} == {},
	}
	t.members.allocator = allocator
	t.key_pool.allocator = allocator
	t.dup_slots.allocator = allocator
	t.stack.allocator = allocator
	t.block_labels.allocator = allocator
	t.indent_b.allocator = allocator
	defer {
		delete(t.members)
		delete(t.key_pool)
		delete(t.dup_slots)
		delete(t.stack)
		delete(t.block_labels)
		delete(t.indent_b)
		write.tree_end(&t.w)
	}
	if e := write.tree_start(&t.w, doc, opts, HELD, allocator); e != nil {
		return {}, e
	}
	if !t.is_hcl && .Styles in doc.flags && .Style in doc.present {
		t.w.dropped += {.Style}
	}
	t.reader = {doc, nil}
	t.comments = (doc.present & tape.COMMENTS) != {}

	if t.comments {
		config.write_comments(&t.w, out, opts.node, "")
	}

	lo, hi, pool_mark, cok := collect_children(&t, opts.node, true, true)
	if !cok {
		return {}, t.w.err
	}
	if !push_frame(&t, W_Frame{
		node      = opts.node,
		lo        = lo,
		cur       = lo,
		hi        = hi,
		pool_mark = pool_mark,
		depth     = 0,
		kind      = .Body,
	}) {
		return {}, t.w.err
	}

	for len(t.stack) > 0 && out.err == nil && t.w.err == nil {
		f := &t.stack[len(t.stack) - 1]
		if f.cur >= f.hi {
			closed_node := f.node
			closed_depth := f.depth
			closed_kind := f.kind
			shrink(&t.members, f.lo)
			shrink(&t.key_pool, f.pool_mark)
			shrink(&t.stack, len(t.stack) - 1)

			if closed_kind == .Implicit_Labels || closed_kind == .Implicit_Array {
				if t.comments {
					for cf in tape.facts_of(doc, closed_node) {
						if cf.kind == .Comment_Foot || cf.kind == .Comment_Inline {
							t.w.dropped += {cf.kind}
						}
					}
				}
				shrink(&t.block_labels, len(t.block_labels) - 1)
				continue
			}

			if t.comments {
				ind, iok := indent_str(&t, closed_depth)
				if !iok {
					break
				}
				config.write_comments(&t.w, out, closed_node, ind, kind = .Comment_Foot)
			}
			if closed_depth == 0 {
				break
			}
			write_indent(out, closed_depth - 1, opts)
			write.put_byte(out, ']' if closed_kind == .Literal_Array else '}')
			if len(t.stack) > 0 {
				parent := &t.stack[len(t.stack) - 1]
				if parent.kind == .Literal_Array && parent.cur < parent.hi {
					write.put_byte(out, ',')
				}
			}
			if t.comments {
				config.write_inline_comment(&t.w, out, closed_node)
			}
			write.put_byte(out, '\n')
			continue
		}

		m := t.members[f.cur]
		f.cur += 1
		is_last := f.cur >= f.hi
		cur_depth := f.depth
		cur_kind := f.kind
		cur_label_lo := f.label_lo

		// Promoted repeated-block array: emit each element as a block with accumulated `t.block_labels`.
		if cur_kind == .Implicit_Array {
			if !write_block_open(&t, m.value, cur_depth, cur_label_lo, nil) {
				break
			}
			continue
		}

		// Implicit label-map wrapper: either open a leaf `.Block` or descend into nested `.Implicit` labels/array.
		if cur_kind == .Implicit_Labels {
			vnd := doc.nodes[m.value]
			st := node_style(&t, m.value)
			if t.is_hcl && .Template_Syntax in doc.present && m.key != tape.NO_NODE && tape.template_syntax(doc, m.key) {
				t.w.dropped += {.Template_Syntax}
			}
			if vnd.kind == .Object && st == .Block {
				if !write_block_open(&t, m.value, cur_depth, cur_label_lo, member_label(m)) {
					break
				}
				continue
			}
			if cnt, err := append(&t.block_labels, member_label(m)); err != nil || cnt == 0 {
				t.w.err = err if err != nil else .Out_Of_Memory
				break
			}
			if !open_implicit_frame(&t, m.value, cur_depth, cur_label_lo) {
				break
			}
			continue
		}

		// Inside a body (root or block body), emit `STYLE_BLOCK` / `STYLE_IMPLICIT` using idiomatic block syntax.
		vnd := doc.nodes[m.value]
		if cur_kind == .Body && vnd.kind >= .Array {
			st := node_style(&t, m.value)
			is_blk := (st == .Block || st == .Implicit) && is_block_subtree(&t, m.value)
			if t.w.err != nil {
				break
			}
			if is_blk {
				if t.is_hcl && .Template_Syntax in doc.present && m.key != tape.NO_NODE && tape.template_syntax(doc, m.key) {
					t.w.dropped += {.Template_Syntax}
				}
				llo := len(t.block_labels)
				if cnt, err := append(&t.block_labels, member_label(m)); err != nil || cnt == 0 {
					t.w.err = err if err != nil else .Out_Of_Memory
					break
				}
				if vnd.kind == .Object && st == .Block {
					ok_open := write_block_open(&t, m.value, cur_depth, llo, nil)
					shrink(&t.block_labels, llo)
					if !ok_open {
						break
					}
					continue
				}
				if !open_implicit_frame(&t, m.value, cur_depth, llo) {
					break
				}
				continue
			}
		}

		// Attribute, literal object entry, or tuple element.
		cur_is_obj := cur_kind != .Literal_Array
		if t.comments {
			ind, iok := indent_str(&t, cur_depth)
			if !iok {
				break
			}
			config.write_comments(&t.w, out, m.value, ind)
		}
		if cur_depth > 0 {
			write_indent(out, cur_depth, opts)
		}
		if cur_is_obj {
			kstr := member_name(&t, m)
			if m.is_expr && opts.ascii && !is_ascii_str(kstr) {
				t.w.err = write.Refused{m.key, .No_Spelling}
				break
			}
			if cur_kind == .Body || m.is_expr || (is_hcl_ident(kstr) && (!opts.ascii || is_ascii_str(kstr))) {
				write.put_str(out, kstr)
			} else {
				write_quoted_node(&t, m.key, kstr)
			}
			write.put_str(out, " = ")
		}

		if vnd.kind <= .Plain {
			ends_hd, sok := write_scalar(&t, m.value, cur_depth)
			if !sok {
				break
			}
			need_comma := !cur_is_obj && !is_last
			if need_comma {
				if ends_hd {
					write.put_byte(out, '\n')
				}
				write.put_byte(out, ',')
			}
			if t.comments {
				if ends_hd && !need_comma && .Comment_Inline in doc.present {
					for cf in tape.facts_of(doc, m.value) {
						if cf.kind == .Comment_Inline && !config.has_line_break(string(tape.fact_body(doc, cf))) {
							write.put_byte(out, '\n')
							break
						}
					}
				}
				config.write_inline_comment(&t.w, out, m.value)
			}
			write.put_byte(out, '\n')
			continue
		}

		child_is_obj := vnd.kind == .Object
		c_lo, c_hi, c_pool, cc_ok := collect_children(&t, m.value, child_is_obj, false)
		if !cc_ok {
			break
		}
		if c_lo == c_hi && !has_foot_comments(&t, m.value) {
			write.put_str(out, "{}" if child_is_obj else "[]")
			if !cur_is_obj && !is_last {
				write.put_byte(out, ',')
			}
			if t.comments {
				config.write_inline_comment(&t.w, out, m.value)
			}
			write.put_byte(out, '\n')
			continue
		}

		write.put_str(out, "{\n" if child_is_obj else "[\n")
		if !push_frame(&t, W_Frame{
			node      = m.value,
			lo        = c_lo,
			cur       = c_lo,
			hi        = c_hi,
			pool_mark = c_pool,
			depth     = cur_depth + 1,
			kind      = .Literal_Object if child_is_obj else .Literal_Array,
		}) {
			break
		}
	}

	if t.w.err != nil {
		return {}, t.w.err
	}
	if out.err != nil {
		return {}, out.err
	}
	// Report key-attached comments and unplaceable comment facts (root inline, scalar foot) as dropped.
	config.drop_unplaced_comments(&t.w, opts.node)
	return t.w.dropped, nil
}
