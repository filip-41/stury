package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// HTML5 tree construction (WHATWG section 13.2.6): stack of open elements, active formatting elements,
// adoption agency, foster parenting, and explicit chunked arena (`Node_Chunks`) backed by the caller's allocator.

@(private)
Tree_Spec :: enum u8 {
	Document,
	Fragment,
}

Fragment_Options :: struct {
	context_name:      string,
	context_namespace: Namespace,
	scripting:         bool,
}

@(private)
Context :: struct {
	ns:   Namespace,
	tag:  Tag,
	name: u8,
}

#assert(len(FOREIGN_NAMES) <= 256)

@(private)
fragment_context :: proc "contextless" (fopts: Fragment_Options) -> Context {
	name := fopts.context_name if fopts.context_name != "" else "body"
	n := u32(min(u64(len(name)), u64(max(u32))))
	return {
		ns   = fopts.context_namespace,
		tag  = tag_of(transmute([]u8)name, Span{n = n}),
		name = u8(foreign_of(raw_data(name), n)),
	}
}

@(private)
Node_Kind :: enum u8 {
	Document,
	Doctype,
	Element,
	Text,
	Comment,
	Instruction,
}

@(private)
Node_Flag :: enum u8 {
	Implied,
	Cloned,
	Moved,
	Open,
	Integration,
	Text_Integration,
	Annotation,
	Has_Elem,
}

@(private)
Node_Flags :: bit_set[Node_Flag; u8]

@(private)
Tree_Node :: struct {
	lo, end:                         u64,
	hi_len:                          u32,
	name_off:                        u32,
	name_n:                          u32,
	parent, first, last, prev, next: u32,
	a, b:                            u32,
	kind:                            Node_Kind,
	ns:                              Namespace,
	tag:                             Tag,
	flags:                           Node_Flags,
	name_mode:                       Mode,
	name_flags:                      Span_Flags,
}
#assert(size_of(Tree_Node) <= 64)

@(private)
node_hi :: #force_inline proc "contextless" (n: ^Tree_Node) -> u64 {
	return n.end if n.kind == .Text else n.lo + u64(n.hi_len)
}

@(private)
node_name :: #force_inline proc "contextless" (n: ^Tree_Node) -> Span {
	lo: u64
	if .Owned in n.name_flags {
		lo = u64(n.name_off)
	} else if .Missing not_in n.name_flags && (n.name_n != 0 || n.name_off != 0) {
		lo = n.lo + u64(n.name_off)
	}
	return {lo = lo, n = n.name_n, mode = n.name_mode, flags = n.name_flags}
}

@(private)
set_node_name :: #force_inline proc "contextless" (n: ^Tree_Node, s: Span) {
	n.name_n = s.n
	n.name_mode = s.mode
	n.name_flags = s.flags
	if .Owned in s.flags {
		n.name_off = u32(s.lo)
	} else if .Missing in s.flags || (s.n == 0 && s.lo < n.lo) {
		n.name_off = 0
	} else {
		n.name_off = u32(s.lo - n.lo)
	}
}

@(private)
make_node :: #force_inline proc "contextless" (kind: Node_Kind, lo, hi: u64, name: Span = {}, ns := Namespace.Html, tag := Tag.Other, flags := Node_Flags{}, a := u32(0), b := u32(0)) -> Tree_Node {
	n := Tree_Node{
		lo     = lo,
		end    = hi if kind == .Text else 0,
		hi_len = 0 if kind == .Text else u32(hi - lo),
		a      = a,
		b      = b,
		kind   = kind,
		ns     = ns,
		tag    = tag,
		flags  = flags,
	}
	if name.n != 0 || name.lo != 0 || name.flags != {} || name.mode != .Data {
		set_node_name(&n, name)
	}
	return n
}

@(private)
Text_Piece :: struct {
	span: Span,
	next: u32,
}

@(private)
Quirks :: enum u8 {
	No,
	Limited,
	Quirks,
}

@(private)
Insertion_Mode :: enum u8 {
	Initial,
	Before_Html,
	Before_Head,
	In_Head,
	In_Head_Noscript,
	After_Head,
	In_Body,
	Text,
	In_Table,
	In_Table_Text,
	In_Caption,
	In_Column_Group,
	In_Table_Body,
	In_Row,
	In_Cell,
	After_Body,
	In_Frameset,
	After_Frameset,
	After_After_Body,
	After_After_Frameset,
	In_Template,
}

@(private)
Parse_Error :: struct {
	at:     u64,
	detail: Detail,
}

@(private)
Error_Mode :: enum u8 {
	All,
	First,
	None,
}

@(private)
Html_Tree :: struct {
	src:             []u8,
	src_from:        u64,
	owned:           [dynamic]u8,
	nodes:           Node_Chunks,
	count:           u32,
	attrs:           [dynamic]Attribute,
	pieces:          [dynamic]Text_Piece,
	stack:           [dynamic]u32,
	open_tags:       Tags,
	tag_counts:      [len(Tag)]u32,
	active:          [dynamic]u32,
	templates:       [dynamic]Insertion_Mode,
	pending:         [dynamic]Span,
	scratch:         [dynamic]u8,
	public_id:       Span,
	system_id:       Span,
	head, form:      u32,
	foreign_open:    u32,
	context_element: u32,
	tag:             Tag,
	mode:            Insertion_Mode,
	original:        Insertion_Mode,
	quirks:          Quirks,
	action:          Token_Action,
	encoding:        Encoding,
	error_mode:      Error_Mode,
	frameset_ok:     bool,
	foster:          bool,
	skip_lf:         bool,
	acknowledged:    bool,
	pending_text:    bool,
	scripting:       bool,
	in_foreign:      bool,
	selected:        bool,
	tentative:       bool,
	misread:         bool,
	seen_high:       bool,
	seen_esc:        bool,
	oom:             bool,
	too_deep:        bool,
	too_many:        bool,
	max_depth:       int,
	max_nodes:       u32,
	elem_count:      u32,
	at:              u64,
	enc_at:          u64,
	body_end:        Span,
	html_hi:         u64,
	tail:            u64,
	taken_to:        u64,
	tok:             ^Html_Token,
	errors:          [dynamic]Parse_Error,
	ctx:             runtime.Context,
}

@(private)
classes :: #force_inline proc "contextless" (n: ^Tree_Node) -> Tag_Classes {
	if n.ns == .Html {
		return TAG_CLASSES[n.tag]
	}
	return {.Special, .Scope} if n.flags & BOUNDARY != {} else {}
}

@(private)
is_html :: #force_inline proc "contextless" (n: ^Tree_Node, tag: Tag) -> bool {
	return n.tag == tag && n.ns == .Html
}

@(private)
tag_of :: proc "contextless" (src: []u8, name: Span) -> Tag #no_bounds_check {
	if name.n == 0 || name.n > TAG_LONGEST || name.flags & {.Nul, .Invalid} != {} {
		return .Other
	}
	p := raw_data(src)[name.lo:]
	h := (name_key(p, name.n) * TAG_MUL) >> (64 - TAG_BITS)
	for {
		tag := Tag(TAG_SLOTS[h])
		if tag == .Other {
			return .Other
		}
		s := TAG_NAMES[tag]
		if len(s) == int(name.n) && fold_equal(p, transmute([]u8)s) {
			return tag
		}
		h = (h + 1) & (1 << TAG_BITS - 1)
	}
}

@(private)
tree_init :: proc(
	t: ^Html_Tree,
	src: []u8,
	tree_spec: Tree_Spec,
	opts: tape.Options,
	fopts: Fragment_Options,
	error_mode: Error_Mode,
	allocator: runtime.Allocator,
) -> (
	start: Content,
	err: tape.Error,
) {
	context.allocator = allocator
	t.src = src
	t.ctx = context
	t.error_mode = error_mode
	depth := tape.read_depth(opts)
	t.max_depth = int(min(depth, u64(max(int))))
	t.max_nodes = opts.budget.nodes
	t.scripting = fopts.scripting
	t.frameset_ok = true
	estimate := min(len(src) / 32 + 16, 4096)
	t.pieces = make([dynamic]Text_Piece, 0, estimate / 2, allocator)
	t.attrs = make([dynamic]Attribute, 0, estimate / 2, allocator)
	t.stack = make([dynamic]u32, 0, 64, allocator)
	t.active.allocator = allocator
	t.templates.allocator = allocator
	t.pending.allocator = allocator
	t.scratch.allocator = allocator
	t.errors.allocator = allocator
	t.owned.allocator = allocator
	if t.pieces == nil || t.attrs == nil || t.stack == nil {
		tree_destroy(t)
		return .Data, runtime.Allocator_Error.Out_Of_Memory
	}
	new_node(t, {})
	new_node(t, {kind = .Document})
	if t.oom {
		tree_destroy(t)
		return .Data, runtime.Allocator_Error.Out_Of_Memory
	}
	append(&t.pieces, Text_Piece{})
	start = .Data
	if tree_spec == .Fragment {
		start = begin_fragment(t, fragment_context(fopts))
	}
	if t.oom {
		tree_destroy(t)
		return .Data, runtime.Allocator_Error.Out_Of_Memory
	}
	return start, nil
}

@(private)
tree_finish :: proc(t: ^Html_Tree, end_at: u64, tok_err: tape.Error) -> tape.Error {
	err := tok_err
	if err == nil && !t.oom && !t.too_deep && !t.misread {
		eof := Html_Token{kind = EOF, lo = end_at, hi = end_at}
		t.at = eof.lo
		t.tok = &eof
		dispatch(t, &eof)
		pop_to(t, 0)
		t.tok = nil
	}
	switch {
	case t.too_many:
		err = tape.Exceeded{at = t.at, kind = .Nodes}
	case t.oom:
		err = runtime.Allocator_Error.Out_Of_Memory
	case t.too_deep:
		err = tape.Exceeded{at = t.at, kind = .Depth}
	case t.misread:
		err = tape.Fault{at = t.at, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Encoding)}
	}
	return err
}

@(private)
build_tree :: proc(
	src: []u8,
	tree_spec: Tree_Spec,
	opts: tape.Options,
	fopts: Fragment_Options,
	lo := u64(0),
	allocator := context.allocator,
	error_mode := Error_Mode.All,
) -> (
	t: Html_Tree,
	err: tape.Error,
) {
	from := min(lo, u64(len(src)))
	if tree_spec == .Document && lo == 0 {
		found: bool
		from, t.encoding, found = sniff(src) or_return
		t.tentative = !found
	}
	start := tree_init(&t, src, tree_spec, opts, fopts, error_mode, allocator) or_return
	_, tok_err, _ := tokenize(src, &t, on_token, start, from = from, in_foreign = t.in_foreign, allocator = allocator, ctx = &t.ctx)
	err = tree_finish(&t, u64(len(src)), tok_err)
	if err != nil {
		tree_destroy(&t)
		return {}, err
	}
	return t, nil
}

@(private)
begin_fragment :: proc(t: ^Html_Tree, c: Context) -> (start: Content) {
	ns, tag := c.ns, c.tag
	f := &FOREIGN_NAMES[c.name]
	t.context_element = new_node(t, {kind = .Element, ns = ns, tag = tag, flags = {.Implied} + foreign_flags(f, ns, false)})
	root := implied(t, .Html)
	if t.oom {
		return
	}
	link(t, DOCUMENT, root, 0)
	if !t.oom && !push(t, root) {
		return
	}
	t.in_foreign = ns != .Html
	t.foreign_open = u32(t.in_foreign)
	if !t.in_foreign {
		#partial switch tag {
		case .Template:
			if _, err := append(&t.templates, Insertion_Mode.In_Template); err != nil {
				t.oom = true
			}
		case .Form:
			t.form = t.context_element
		}
	}
	reset_insertion_mode(t)
	if t.in_foreign {
		return .Data
	}
	#partial switch tag {
	case .Title, .Textarea:
		return .Rcdata
	case .Style, .Xmp, .Iframe, .Noembed, .Noframes:
		return .Rawtext
	case .Noscript:
		return .Rawtext if t.scripting else .Data
	case .Script:
		return .Script_Data
	case .Plaintext:
		return .Plaintext
	}
	return .Data
}

@(private)
tree_destroy :: proc(t: ^Html_Tree) {
	for chunk, k in t.nodes {
		if chunk != nil {
			runtime.mem_free_with_size(chunk, chunk_size(k) * size_of(Tree_Node), t.ctx.allocator)
		}
	}
	delete(t.attrs)
	delete(t.pieces)
	delete(t.stack)
	delete(t.active)
	delete(t.templates)
	delete(t.errors)
	delete(t.pending)
	delete(t.scratch)
	delete(t.owned)
	t^ = {}
}

@(private)
parse_error :: proc(t: ^Html_Tree, d: Detail, at: u64) {
	if t.error_mode == .None || (t.error_mode == .First && len(t.errors) > 0) {
		return
	}
	if _, err := append(&t.errors, Parse_Error{at = at, detail = d}); err != nil {
		t.oom = true
	}
}

@(private)
span_src :: #force_inline proc "contextless" (t: ^Html_Tree, s: Span) -> []u8 {
	return t.owned[:] if .Owned in s.flags else t.src
}

@(private)
names_equal_tree :: #force_inline proc "contextless" (t: ^Html_Tree, a, b: Span) -> bool {
	return names_equal_two(raw_data(span_src(t, a)), a, raw_data(span_src(t, b)), b)
}

@(private)
tree_own_span :: proc(t: ^Html_Tree, s: ^Span) {
	if s.n == 0 || .Owned in s.flags {
		return
	}
	off := u64(len(t.owned))
	if _, err := append(&t.owned, ..t.src[s.lo:][:s.n]); err != nil {
		t.oom = true
		return
	}
	s.lo = off
	s.flags += {.Owned}
}

@(private)
tree_own_node_name :: proc(t: ^Html_Tree, n: ^Tree_Node) {
	s := node_name(n)
	tree_own_span(t, &s)
	set_node_name(n, s)
}

@(private)
tree_detach_window :: proc(t: ^Html_Tree) {
	for m, si in t.stack {
		n := tree_node(t, m)
		if n.tag == .Other {
			tree_own_node_name(t, n)
		}
		if si <= 1 && n.b > 0 {
			for &a in t.attrs[n.a:][:n.b] {
				tree_own_span(t, &a.name)
			}
		}
	}
	for e in t.active {
		if e == 0 {
			continue
		}
		n := tree_node(t, e)
		if n.tag == .Other {
			tree_own_node_name(t, n)
		}
		for &a in t.attrs[n.a:][:n.b] {
			tree_own_span(t, &a.name)
			tree_own_span(t, &a.value)
		}
	}
	if .Select in t.open_tags {
		for m in t.stack {
			if is_html(tree_node(t, m), .Select) {
				sel_node := tree_node(t, m)
				for &a in t.attrs[sel_node.a:][:sel_node.b] {
					tree_own_span(t, &a.name)
				}
				for k := next_in(t, m, m); k != 0; k = next_in(t, m, k) {
					kn := tree_node(t, k)
					if kn.ns == .Html && (kn.tag == .Option || kn.tag == .Optgroup) {
						for &a in t.attrs[kn.a:][:kn.b] {
							tree_own_span(t, &a.name)
						}
					}
				}
			}
		}
	}
}

@(private)
check_tree_steps :: proc "contextless" (t: ^Html_Tree, spec: Tree_Spec, steps_in: u64) -> (u64, bool) {
	steps := steps_in
	top := DOCUMENT
	if spec == .Fragment {
		top = tree_node(t, DOCUMENT).first
	}
	first_elem := tree_node(t, top).first
	for first_elem != 0 && tree_node(t, first_elem).kind != .Element {
		first_elem = tree_node(t, first_elem).next
	}
	root_lo := tree_node(t, first_elem).lo if first_elem != 0 && spec == .Document else 0
	steps -= 1
	if steps == 0 {
		return root_lo, true
	}
	cur := first_elem
	for cur != 0 {
		cn := tree_node(t, cur)
		if .Has_Elem in cn.flags {
			c := cn.first
			for c != 0 && tree_node(t, c).kind != .Element {
				c = tree_node(t, c).next
			}
			if c != 0 {
				steps -= 1
				if steps == 0 {
					return cn.lo, true
				}
				cur = c
				continue
			}
		}
		for {
			nxt := tree_node(t, cur).next
			for nxt != 0 && tree_node(t, nxt).kind != .Element {
				nxt = tree_node(t, nxt).next
			}
			if nxt != 0 {
				cur = nxt
				break
			}
			cur = tree_node(t, cur).parent
			if cur == top || cur == 0 {
				return 0, false
			}
		}
	}
	return 0, false
}

@(private)
misplaced :: #force_inline proc(t: ^Html_Tree, d: Detail) {
	parse_error(t, d, t.at)
}

@(private)
Node_Chunks :: [32 - CHUNK_SHIFT][^]Tree_Node

@(private)
CHUNK_SHIFT :: 6

@(private)
chunk_size :: #force_inline proc "contextless" (k: int) -> int {
	return 1 << uint(CHUNK_SHIFT + k)
}

@(private)
tree_node :: #force_inline proc "contextless" (t: ^Html_Tree, n: u32) -> ^Tree_Node #no_bounds_check {
	m := u64(n) + (1 << CHUNK_SHIFT)
	k := 63 - intrinsics.count_leading_zeros(m) - CHUNK_SHIFT
	return &t.nodes[k][m - (1 << CHUNK_SHIFT << k)]
}

@(private)
new_node :: proc(t: ^Html_Tree, n: Tree_Node) -> u32 {
	if t.oom || t.too_many {
		return 0
	}
	if n.kind == .Element {
		// Every emitted element produces 2 tape nodes (key + value); allow 3 setup/unlinked elements
		// (fragment context, implied html, and at most one body replaced by frameset) so exact node
		// budgets never false-positive while quadratic active-formatting clones abort immediately.
		if t.max_nodes != 0 && u64(t.elem_count) >= u64(t.max_nodes) / 2 + 3 {
			t.too_many = true
			t.oom = true
			return 0
		}
		t.elem_count += 1
	}
	i := t.count
	m := u64(i) + (1 << CHUNK_SHIFT)
	k := int(63 - intrinsics.count_leading_zeros(m) - CHUNK_SHIFT)
	if k >= len(t.nodes) {
		t.oom = true
		return 0
	}
	if t.nodes[k] == nil {
		chunk, err := runtime.mem_alloc_non_zeroed(chunk_size(k) * size_of(Tree_Node), align_of(Tree_Node), t.ctx.allocator)
		if err != nil {
			t.oom = true
			return 0
		}
		t.nodes[k] = ([^]Tree_Node)(raw_data(chunk))
	}
	t.count += 1
	tree_node(t, i)^ = n
	return i
}

@(private)
element_for :: proc(t: ^Html_Tree, tok: ^Html_Token, tag: Tag, ns := Namespace.Html) -> u32 {
	if t.oom || t.too_many {
		return 0
	}
	a := len(t.attrs)
	if _, err := append(&t.attrs, ..tok.attrs); err != nil {
		t.oom = true
		return 0
	}
	return new_node(t, make_node(.Element, tok.lo, tok.hi, tok.name, ns = ns, tag = tag, a = u32(a), b = u32(len(tok.attrs))))
}

@(private)
implied :: proc(t: ^Html_Tree, tag: Tag) -> u32 {
	return new_node(t, make_node(.Element, t.at, t.at, tag = tag, flags = {.Implied}))
}

@(private)
clone_node :: proc(t: ^Html_Tree, n: u32) -> u32 {
	if t.oom || t.too_many || t.too_deep {
		return 0
	}
	c := tree_node(t, n)^
	c.parent, c.first, c.last, c.prev, c.next = 0, 0, 0, 0, 0
	c.flags = c.flags - {.Open, .Moved, .Has_Elem} + {.Cloned}
	return new_node(t, c)
}

@(private)
link :: proc(t: ^Html_Tree, parent, n, before: u32) {
	if tree_node(t, n).kind == .Element {
		taken(t)
		tree_node(t, parent).flags += {.Has_Elem}
	}
	tree_node(t, n).parent = parent
	tree_node(t, n).next = before
	prev := tree_node(t, before).prev if before != 0 else tree_node(t, parent).last
	tree_node(t, n).prev = prev
	if prev != 0 {
		tree_node(t, prev).next = n
	} else {
		tree_node(t, parent).first = n
	}
	if before != 0 {
		tree_node(t, before).prev = n
	} else {
		tree_node(t, parent).last = n
	}
}

@(private)
unlink :: proc(t: ^Html_Tree, n: u32) {
	node := tree_node(t, n)
	parent := node.parent
	if parent == 0 {
		return
	}
	is_elem := node.kind == .Element
	prev, next := node.prev, node.next
	if prev != 0 {
		tree_node(t, prev).next = next
	} else {
		tree_node(t, parent).first = next
	}
	if next != 0 {
		tree_node(t, next).prev = prev
	} else {
		tree_node(t, parent).last = prev
	}
	node.parent, node.prev, node.next = 0, 0, 0
	if is_elem {
		p := tree_node(t, parent)
		has_elem := false
		for c := p.first; c != 0; c = tree_node(t, c).next {
			if tree_node(t, c).kind == .Element {
				has_elem = true
				break
			}
		}
		if !has_elem {
			p.flags -= {.Has_Elem}
		}
	}
}

@(private)
is_inclusive_ancestor :: proc(t: ^Html_Tree, a, n: u32) -> bool {
	for m := n; m != 0; m = tree_node(t, m).parent {
		if m == a {
			return true
		}
	}
	return false
}

