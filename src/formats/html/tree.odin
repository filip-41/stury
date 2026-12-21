package html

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
	In_Active,
}

@(private)
Node_Flags :: bit_set[Node_Flag; u16]

@(private)
Tree_Node :: struct {
	lo, end:                         u64,
	hi_len:                          u32,
	name_off:                        u32,
	name_n:                          u32,
	parent, first, last, prev, next: u32,
	a, b:                            u32,
	flags:                           Node_Flags,
	kind:                            Node_Kind,
	ns:                              Namespace,
	tag:                             Tag,
	name_mode:                       Mode,
	name_flags:                      Span_Flags,
	elem_c:                          u8, // direct `.Element` child count (`255` = overflow in `t.elem_overflow`)
}
#assert(size_of(Tree_Node) == 64)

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
Select_Cache :: struct {
	sel:      u32,
	content:  u32,
	first:    u32,
	chosen:   u32,
	multiple: bool,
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
	sel_cache:       Select_Cache,
	tentative:       bool,
	misread:         bool,
	seen_high:       bool,
	seen_esc:        bool,
	seen_bad_utf8:   bool,
	in_pieces:       bool,
	utf8_tail_n:     u8,
	utf8_tail:       [3]u8,
	oom:             bool,
	too_deep:        bool,
	too_many:        bool,
	head_done:       bool,
	merged_attrs:    bool,
	max_depth:       int,
	max_nodes:       u32,
	elem_count:      u32,
	at:              u64,
	enc_at:          u64,
	seen_to:         u64,
	body_end:        Span,
	html_hi:         u64,
	tail:            u64,
	taken_to:        u64,
	tok:             ^Html_Token,
	errors:          [dynamic]Parse_Error,
	ctx:             runtime.Context,
	free_node:       u32, // recycled chunk-0 slots (`< 1 << CHUNK_SHIFT`)
	free_node_hi:    u32, // recycled chunk >= 1 slots (`>= 1 << CHUNK_SHIFT`)
	free_piece:      u32,
	close_gen:       u32,
	flush_at:        u32,
	attrs_floor:     u32,
	attrs_trunc_at:  u32,
	reclaim_from:    int,
	elem_overflow:   map[u32]u32,
	flush_ctx:       rawptr,
	flush_cb:        proc "contextless" (ctx: rawptr) -> bool,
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
	streaming := false,
	stop_early := false,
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
	t.flush_at = max(u32)
	t.attrs_trunc_at = 64
	t.reclaim_from = max(int)
	pieces_cap, attrs_cap: int
	if streaming {
		if opts.budget.memory != 0 {
			pieces_cap, attrs_cap = 32, 32
		} else if stop_early {
			pieces_cap, attrs_cap = 64, 64
		} else {
			cap_n := clamp(len(src) / 128, 128, 512)
			pieces_cap, attrs_cap = min(cap_n, 256), cap_n
		}
	} else {
		estimate := min(len(src) / 32 + 16, 4096)
		pieces_cap, attrs_cap = estimate / 2, estimate / 2
	}
	t.pieces = make([dynamic]Text_Piece, 0, pieces_cap, allocator)
	t.attrs = make([dynamic]Attribute, 0, attrs_cap, allocator)
	t.stack = make([dynamic]u32, 0, 64, allocator)
	t.active.allocator = allocator
	t.templates.allocator = allocator
	t.pending.allocator = allocator
	t.scratch.allocator = allocator
	t.errors.allocator = allocator
	t.owned.allocator = allocator
	t.elem_overflow.allocator = allocator
	if t.pieces == nil || t.attrs == nil || t.stack == nil || !alloc_node_chunk(t, 0) {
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
tree_start_sniff :: proc(
	t: ^Html_Tree,
	src: []u8,
	tree_spec: Tree_Spec,
	opts: tape.Options,
	fopts: Fragment_Options,
	lo: u64,
	error_mode: Error_Mode,
	allocator: runtime.Allocator,
	streaming := false,
	stop_early := false,
) -> (
	from: u64,
	start: Content,
	err: tape.Error,
) {
	from = min(lo, u64(len(src)))
	enc := Encoding.Utf_8
	tentative := false
	if tree_spec == .Document && lo == 0 {
		found: bool
		from, enc, found = sniff(src) or_return
		tentative = !found
	}
	t.encoding = enc
	t.tentative = tentative
	start, err = tree_init(t, src, tree_spec, opts, fopts, error_mode, allocator, streaming = streaming, stop_early = stop_early)
	return
}

when ODIN_TEST || INTERNALS {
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
		from, start := tree_start_sniff(&t, src, tree_spec, opts, fopts, lo, error_mode, allocator) or_return
		tok_err := tokenize(src, &t, on_token, start, from = from, in_foreign = t.in_foreign, allocator = allocator, ctx = &t.ctx)
		err = tree_finish(&t, u64(len(src)), tok_err)
		if err != nil {
			tree_destroy(&t)
			return {}, err
		}
		return t, nil
	}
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
	return content_mode_for_tag(tag, t.scripting)
}

@(private)
content_mode_for_tag :: proc "contextless" (tag: Tag, scripting: bool) -> Content {
	#partial switch tag {
	case .Title, .Textarea:
		return .Rcdata
	case .Style, .Xmp, .Iframe, .Noembed, .Noframes:
		return .Rawtext
	case .Noscript:
		return .Rawtext if scripting else .Data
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
	delete(t.elem_overflow)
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
misplaced :: #force_inline proc(t: ^Html_Tree, d: Detail) {
	parse_error(t, d, t.at)
}

