package xpath

import "base:intrinsics"
import "base:runtime"
import "core:strconv"
import "core:strings"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Virtual W3C XDM 1.0 tree projection over `tape.Document` built iteratively in one pass.

@(private)
XML_NAMESPACE_URI   :: "http://www.w3.org/XML/1998/namespace"
@(private)
XHTML_NAMESPACE_URI :: "http://www.w3.org/1999/xhtml"

@(private)
Xdm_Kind :: enum u8 {
	Root,
	Element,
	Attribute,
	Namespace,
	Text,
	Comment,
	Pi,
}

// Node IDs are assigned monotonically in document order, so node index `i` is document order.
@(private)
Xdm_Node :: struct {
	name:         string, // QName for Element/Attr, prefix for Namespace, target for PI
	local:        string, // local name for Element/Attr/Namespace/PI
	ns_uri:       string, // resolved namespace URI
	value:        string, // string-value for leaf nodes (Text/Attribute/Comment/Pi/Namespace)
	parent:       i32,    // -1 for Root
	first_child:  i32,    // -1 for none
	last_child:   i32,    // -1 for none
	next_sibling: i32,    // -1 for none
	prev_sibling: i32,    // -1 for none
	attr_lo:      u32,    // range in `tree.attrs`
	attr_n:       u32,
	ns_lo:        u32,    // range in `tree.ns_nodes`
	tape_node:    tape.Node_Index,
	ns_n:         u16,
	kind:         Xdm_Kind,
}
when size_of(rawptr) == 8 {
	#assert(size_of(Xdm_Node) == 104)
}

@(private)
Xdm_Tree :: struct {
	nodes:        [dynamic]Xdm_Node,
	attrs:        [dynamic]i32, // node IDs of Attribute nodes
	ns_nodes:     [dynamic]i32, // node IDs of Namespace nodes
	id_map:       map[string]i32,
	owned_strs:   [dynamic]string,
	context_node: i32, // XDM node corresponding to `start_node` (0 = Root)
	fold:         bool,
	alloc:        runtime.Allocator,
}

@(private)
Tree_Build_Error :: enum u8 {
	None,
	Memory,
	Depth,
	Budget,
	Stopped,
	Invalid_Start,
}

@(private)
destroy_tree :: proc(tree: ^Xdm_Tree) {
	if tree == nil {
		return
	}
	for s in tree.owned_strs {
		delete(s, tree.alloc)
	}
	delete(tree.owned_strs)
	delete(tree.id_map)
	delete(tree.ns_nodes)
	delete(tree.attrs)
	delete(tree.nodes)
	tree^ = {}
}

@(private = "file")
Tree_Ns_Entry :: struct {
	prefix: string,
	uri:    string,
}

@(private = "file")
Raw_Attr :: struct {
	name:  string,
	value: string,
}

@(private = "file")
Build_Frame_Kind :: enum u8 {
	Object, // iterating Key/Value pairs inside an `.Object` (root or element)
	Array,  // iterating elements of an `.Array` under `tag_name` (`"item"` for non-grouped)
}

@(private = "file")
Build_Frame :: struct {
	tag_name:    string,          // for `.Array`: element tag name (`"item"` when non-grouped)
	ns_mark:     int,             // `len(b.ns_stack)` to restore on frame pop (`-1` if none)
	depth:       int,
	parent_id:   i32,             // XDM node ID of container
	elem_parent: i32,             // parent of `parent_id` for `.Comment_Inline` on element close
	val_idx:     tape.Node_Index, // tape node of this container
	cur:         tape.Node_Index, // next tape child index
	end:         tape.Node_Index, // `tape.node_after(doc, container)`
	src_cursor:  u64,             // current byte offset inside this element's content in `doc.src`
	src_end:     u64,             // byte offset of this element's closing tag `<` in `doc.src`
	kind:        Build_Frame_Kind,
	is_element:  bool,
	src_valid:   bool,            // `src_cursor`/`src_end` track inter-element whitespace gaps in `doc.src`
}

@(private = "file")
Tree_Builder :: struct {
	tree:                  ^Xdm_Tree,
	doc:                   ^tape.Document,
	start_at:              tape.Node_Index,
	ns_stack:              [dynamic]Tree_Ns_Entry,
	ns_seen:               map[string]struct{},
	attr_scratch:          [dynamic]Raw_Attr,
	scratch:               [dynamic]u8,
	text_buf:              [dynamic]u8,
	frames:                [dynamic]Build_Frame,
	pending_text_parent:   i32,
	pending_text_first:    string,
	pending_text_node:     tape.Node_Index,
	pending_text_is_start: bool,
	need_ns:               bool,
	is_markup:             bool,
	found_start:           bool,
	max_depth:             int,
	max_nodes:             u32,
	steps:                 query.Step_Budget,
	err:                   Tree_Build_Error,
}

@(private = "file")
take_build_step :: #force_inline proc "contextless" (b: ^Tree_Builder) -> bool {
	st := query.step_budget_take(&b.steps, check_active = false, count_used = true)
	if intrinsics.expect(st == .Ok, true) {
		return true
	}
	b.err = .Stopped if st == .Stopped else .Budget
	return false
}

@(private = "file")
own_str :: proc(b: ^Tree_Builder, s: string) -> (res: string, ok: bool) {
	if len(s) == 0 {
		return "", true
	}
	cl, err := strings.clone(s, b.tree.alloc)
	if err != nil {
		b.err = .Memory
		return "", false
	}
	if _, aerr := append(&b.tree.owned_strs, cl); aerr != nil {
		delete(cl, b.tree.alloc)
		b.err = .Memory
		return "", false
	}
	return cl, true
}

@(private = "file")
decode_tok_str :: proc(b: ^Tree_Builder, t: tape.Token, node_idx := tape.NO_NODE) -> (res: string, ok: bool) {
	#partial switch t.kind {
	case .Null, .Array, .Object, .End:
		return "", true
	case .True:
		return "true", true
	case .False:
		return "false", true
	case .Number, .String, .Plain, .Bytes:
		s, st := tape.decode_text_into(b.doc, t, &b.scratch)
		if st == .Ok {
			if tape.aliases_buf(s, b.scratch[:]) {
				return own_str(b, s)
			}
			return s, true
		}
		if st == .Out_Of_Memory {
			b.err = .Memory
			return "", false
		}
		// Fallback for binary floats (NaN/±Inf) or formats whose `decode` cannot spell a number token.
		if t.kind == .Number && b.doc.format != nil && b.doc.format.number != nil {
			num, nok := tape.node_number(b.doc, node_idx)
			if !nok {
				num = b.doc.format.number(b.doc.src, t)
			}
			buf: [64]u8
			switch num.kind {
			case .Int:
				return own_str(b, strconv.write_int(buf[:], i64(num.bits), 10))
			case .Uint:
				return own_str(b, strconv.write_uint(buf[:], num.bits, 10))
			case .Float:
				fs, owned, ferr := number_to_string(transmute(f64)num.bits, b.tree.alloc)
				if ferr != nil {
					b.err = .Memory
					return "", false
				}
				if owned {
					if _, aerr := append(&b.tree.owned_strs, fs); aerr != nil {
						delete(fs, b.tree.alloc)
						b.err = .Memory
						return "", false
					}
				}
				return fs, true
			case .Wide:
				return string(tape.span_bytes(b.doc, t.lo, t.n)), true
			}
		}
		return string(tape.span_bytes(b.doc, t.lo, t.n)), true
	}
	return "", true
}

@(private = "file")
decode_node_str :: proc(b: ^Tree_Builder, idx: tape.Node_Index) -> (res: string, ok: bool) {
	return decode_tok_str(b, b.doc.nodes[idx], idx)
}

@(private = "file")
resolve_ns :: proc "contextless" (b: ^Tree_Builder, prefix: string) -> string {
	if prefix == "xml" {
		return XML_NAMESPACE_URI
	}
	for i := len(b.ns_stack) - 1; i >= 0; i -= 1 {
		if b.ns_stack[i].prefix == prefix {
			return b.ns_stack[i].uri
		}
	}
	return ""
}

@(private = "file")
add_node :: proc(b: ^Tree_Builder, n: Xdm_Node) -> (id: i32, ok: bool) {
	if b.max_nodes > 0 && u32(len(b.tree.nodes)) >= b.max_nodes {
		b.err = .Budget
		return -1, false
	}
	if len(b.tree.nodes) >= int(max(i32)) {
		b.err = .Memory
		return -1, false
	}
	id = i32(len(b.tree.nodes))
	if _, err := append(&b.tree.nodes, n); err != nil {
		b.err = .Memory
		return -1, false
	}
	return id, true
}

@(private = "file")
link_child :: proc "contextless" (tree: ^Xdm_Tree, parent_id, child_id: i32) {
	p := &tree.nodes[parent_id]
	c := &tree.nodes[child_id]
	c.parent = parent_id
	c.prev_sibling = p.last_child
	c.next_sibling = -1
	if p.last_child >= 0 {
		tree.nodes[p.last_child].next_sibling = child_id
	} else {
		p.first_child = child_id
	}
	p.last_child = child_id
}

@(private = "file")
add_text_node :: proc(b: ^Tree_Builder, parent_id: i32, val: string, node_idx: tape.Node_Index) -> (tid: i32, ok: bool) {
	tid = add_node(b, {
		kind         = .Text,
		parent       = parent_id,
		first_child  = -1,
		last_child   = -1,
		next_sibling = -1,
		prev_sibling = -1,
		value        = val,
		tape_node    = node_idx,
	}) or_return
	link_child(b.tree, parent_id, tid)
	return tid, true
}

@(private = "file")
push_frame :: proc(b: ^Tree_Builder, f: Build_Frame) -> bool {
	if _, err := append(&b.frames, f); err != nil {
		b.err = .Memory
		return false
	}
	return true
}

@(private = "file")
flush_pending_text :: proc(b: ^Tree_Builder) -> bool {
	if b.pending_text_parent < 0 {
		return true
	}
	parent_id := b.pending_text_parent
	is_start := b.pending_text_is_start
	tnode := b.pending_text_node
	b.pending_text_parent = -1
	b.pending_text_node = tape.NO_NODE
	b.pending_text_is_start = false

	val := b.pending_text_first
	b.pending_text_first = ""
	if len(b.text_buf) > 0 {
		owned, ok := own_str(b, string(b.text_buf[:]))
		clear(&b.text_buf)
		if !ok { return false }
		val = owned
	}
	if len(val) == 0 {
		return true
	}
	tid := add_text_node(b, parent_id, val, tnode) or_return
	if is_start {
		b.tree.context_node = tid
		b.found_start = true
	}
	return true
}

@(private = "file")
append_pending_text :: proc(b: ^Tree_Builder, parent_id: i32, txt: string, is_start: bool, node := tape.NO_NODE) -> bool {
	if len(txt) == 0 {
		return true
	}
	if b.pending_text_parent != parent_id {
		flush_pending_text(b) or_return
		b.pending_text_parent = parent_id
		b.pending_text_first = txt
		b.pending_text_node = node
		b.pending_text_is_start = is_start
		return true
	}
	if b.pending_text_node == tape.NO_NODE && node != tape.NO_NODE {
		b.pending_text_node = node
	}
	if len(b.text_buf) == 0 {
		if _, err := append(&b.text_buf, ..transmute([]u8)b.pending_text_first); err != nil {
			b.err = .Memory
			return false
		}
		b.pending_text_first = ""
	}
	if _, err := append(&b.text_buf, ..transmute([]u8)txt); err != nil {
		b.err = .Memory
		return false
	}
	if is_start {
		b.pending_text_is_start = true
	}
	return true
}

@(private = "file")
parse_comment_body :: proc "contextless" (span: []u8) -> string {
	s := string(span)
	if len(s) >= 7 && s[:4] == "<!--" && s[len(s) - 3:] == "-->" {
		return s[4 : len(s) - 3]
	}
	return s
}

@(private = "file")
parse_pi_parts :: proc "contextless" (span: []u8) -> (target, data: string) {
	s := string(span)
	if len(s) >= 4 && s[:2] == "<?" {
		if s[len(s) - 2:] == "?>" {
			s = s[2 : len(s) - 2]
		} else if s[len(s) - 1] == '>' {
			s = s[2 : len(s) - 1]
		}
	}
	i := 0
	for i < len(s) && !kernel.is_ws(s[i]) {
		i += 1
	}
	target = s[:i]
	j := i
	for j < len(s) && kernel.is_ws(s[j]) {
		j += 1
	}
	data = s[j:]
	return target, data
}

@(private = "file")
emit_misc_one :: proc(b: ^Tree_Builder, parent_id: i32, f: tape.Fact) -> bool {
	flush_pending_text(b) or_return
	take_build_step(b) or_return
	span := tape.span_bytes(b.doc, f.lo, f.n)
	if f.kind in tape.COMMENTS {
		cid := add_node(b, {
			kind         = .Comment,
			parent       = parent_id,
			first_child  = -1,
			last_child   = -1,
			next_sibling = -1,
			prev_sibling = -1,
			value        = parse_comment_body(span),
			tape_node    = tape.NO_NODE,
		}) or_return
		link_child(b.tree, parent_id, cid)
	} else if f.kind == .Instruction || f.kind == .Instruction_Foot {
		target, data := parse_pi_parts(span)
		pid := add_node(b, {
			kind         = .Pi,
			parent       = parent_id,
			first_child  = -1,
			last_child   = -1,
			next_sibling = -1,
			prev_sibling = -1,
			name         = target,
			local        = target,
			value        = data,
			tape_node    = tape.NO_NODE,
		}) or_return
		link_child(b.tree, parent_id, pid)
	}
	return true
}

@(private = "file")
emit_misc_children :: proc(b: ^Tree_Builder, parent_id: i32, facts: []tape.Fact, kinds: tape.Facts) -> bool {
	for f in facts {
		if f.kind in kinds {
			emit_misc_one(b, parent_id, f) or_return
		}
	}
	return true
}

@(private = "file")
is_interior_misc :: proc "contextless" (f: tape.Fact, lo, hi: u64) -> bool {
	return f.n > 0 && (f.kind in tape.COMMENTS || f.kind == .Instruction || f.kind == .Instruction_Foot) && f.lo >= lo && f.lo + u64(f.n) <= hi
}

// Emits text for `val_idx` interleaved with any comment/PI facts whose source span lies inside `[vn.lo, vn.lo+vn.n)`.
// Non-interior facts keep before (`{.Comment, .Instruction}`) / after (`{.Comment_Foot, .Instruction_Foot}`, `.Comment_Inline`) order.
@(private = "file")
emit_text_with_embedded_misc :: proc(
	b: ^Tree_Builder,
	parent_id: i32,
	val_idx: tape.Node_Index,
	facts: []tape.Fact,
	is_start: bool,
	inline_parent: i32,
	flush_after: bool,
) -> bool {
	vn := b.doc.nodes[val_idx]
	vlo := vn.lo
	vhi := vn.lo + u64(vn.n)
	can_split := .Held not_in b.doc.flags && b.is_markup && (vn.kind == .String || vn.kind == .Plain) && vn.n > 0 && len(facts) > 0

	interior_n := 0
	if can_split {
		for f in facts {
			if is_interior_misc(f, vlo, vhi) {
				interior_n += 1
			}
		}
	}

	if interior_n == 0 {
		if !flush_after && len(facts) > 0 {
			emit_misc_children(b, parent_id, facts, {.Comment, .Instruction}) or_return
		}
		if vn.kind != .Null && vn.kind < .Array {
			txt := decode_node_str(b, val_idx) or_return
			if flush_after {
				if len(txt) > 0 {
					_ = add_text_node(b, parent_id, txt, val_idx) or_return
				}
			} else {
				append_pending_text(b, parent_id, txt, is_start, val_idx) or_return
			}
		}
		if len(facts) > 0 {
			emit_misc_children(b, parent_id, facts, {.Comment_Foot, .Instruction_Foot}) or_return
			emit_misc_children(b, inline_parent, facts, {.Comment_Inline}) or_return
		}
		return true
	}

	if !flush_after {
		for f in facts {
			if (f.kind == .Comment || f.kind == .Instruction) && !is_interior_misc(f, vlo, vhi) {
				emit_misc_one(b, parent_id, f) or_return
			}
		}
	}

	interior: [dynamic]tape.Fact
	interior.allocator = b.tree.alloc
	defer delete(interior)
	if rerr := reserve(&interior, interior_n); rerr != nil {
		b.err = .Memory
		return false
	}
	for f in facts {
		if is_interior_misc(f, vlo, vhi) {
			append(&interior, f)
		}
	}
	if len(interior) > 1 {
		base_sort.by(interior[:], proc(a, c: tape.Fact) -> bool {
			return a.lo < c.lo
		})
	}

	cur := vlo
	started := false
	for f in interior {
		if f.lo < cur {
			continue
		}
		if f.lo > cur {
			sub := vn
			sub.lo = cur
			sub.n = u32(f.lo - cur)
			txt := decode_tok_str(b, sub, val_idx) or_return
			if len(txt) > 0 {
				append_pending_text(b, parent_id, txt, is_start && !started, val_idx) or_return
				started = true
			}
		}
		flush_pending_text(b) or_return
		emit_misc_one(b, parent_id, f) or_return
		cur = f.lo + u64(f.n)
	}
	if cur < vhi {
		sub := vn
		sub.lo = cur
		sub.n = u32(vhi - cur)
		txt := decode_tok_str(b, sub, val_idx) or_return
		if len(txt) > 0 {
			append_pending_text(b, parent_id, txt, is_start && !started, val_idx) or_return
		}
	}
	if flush_after {
		flush_pending_text(b) or_return
	}

	for f in facts {
		if !is_interior_misc(f, vlo, vhi) {
			if f.kind == .Comment_Foot || f.kind == .Instruction_Foot {
				emit_misc_one(b, parent_id, f) or_return
			} else if f.kind == .Comment_Inline {
				emit_misc_one(b, inline_parent, f) or_return
			}
		}
	}
	return true
}

@(private = "file")
emit_namespace_nodes :: proc(b: ^Tree_Builder, elem_id: i32) -> bool {
	ns_lo := u32(len(b.tree.ns_nodes))
	// Always include `xml` namespace node per XPath 1.0 §5.4.
	xml_ns_id := add_node(b, {
		kind         = .Namespace,
		parent       = elem_id,
		first_child  = -1,
		last_child   = -1,
		next_sibling = -1,
		prev_sibling = -1,
		name         = "xml",
		local        = "xml",
		value        = XML_NAMESPACE_URI,
		tape_node    = tape.NO_NODE,
	}) or_return
	if _, err := append(&b.tree.ns_nodes, xml_ns_id); err != nil {
		b.err = .Memory
		return false
	}
	clear(&b.ns_seen)
	for i := len(b.ns_stack) - 1; i >= 0; i -= 1 {
		take_build_step(b) or_return
		ent := b.ns_stack[i]
		if ent.prefix == "xml" {
			continue
		}
		if _, shadowed := b.ns_seen[ent.prefix]; shadowed {
			continue
		}
		if rerr := reserve(&b.ns_seen, len(b.ns_seen) + 1); rerr != nil {
			b.err = .Memory
			return false
		}
		b.ns_seen[ent.prefix] = {}
		if len(ent.uri) == 0 {
			continue
		}
		nid := add_node(b, {
			kind         = .Namespace,
			parent       = elem_id,
			first_child  = -1,
			last_child   = -1,
			next_sibling = -1,
			prev_sibling = -1,
			name         = ent.prefix,
			local        = ent.prefix,
			value        = ent.uri,
			tape_node    = tape.NO_NODE,
		}) or_return
		if _, err := append(&b.tree.ns_nodes, nid); err != nil {
			b.err = .Memory
			return false
		}
	}
	ns_count := len(b.tree.ns_nodes) - int(ns_lo)
	if ns_count > int(max(u16)) {
		b.err = .Budget
		return false
	}
	b.tree.nodes[elem_id].ns_lo = ns_lo
	b.tree.nodes[elem_id].ns_n = u16(ns_count)
	return true
}

@(private = "file")
is_dtd_id_attr :: proc "contextless" (doc: ^tape.Document, tag_name, attr_name: string) -> bool {
	if doc == nil || doc.ext == nil {
		return false
	}
	me, ok := doc.ext.format.(tape.Markup_Ext)
	if !ok || len(me.dtd.attrs) == 0 {
		return false
	}
	bytes := me.dtd.bytes
	for attr in me.dtd.attrs {
		if .Id not_in attr.flags {
			continue
		}
		if int(attr.element_n) != len(tag_name) || int(attr.name_n) != len(attr_name) {
			continue
		}
		if u64(attr.element_lo) + u64(attr.element_n) > u64(len(bytes)) ||
			u64(attr.name_lo) + u64(attr.name_n) > u64(len(bytes)) {
			continue
		}
		if string(bytes[attr.element_lo:][:attr.element_n]) == tag_name &&
			string(bytes[attr.name_lo:][:attr.name_n]) == attr_name {
			return true
		}
	}
	return false
}

// Finds the byte offset right past `>` of the start tag beginning at `tag_lo` (`src[tag_lo] == '<'`).
@(private = "file")
markup_tag_content_start :: proc "contextless" (src: []u8, tag_lo: u64) -> (open: u64, ok: bool) {
	if tag_lo >= u64(len(src)) || src[tag_lo] != '<' {
		return 0, false
	}
	quote: u8
	for i := tag_lo + 1; i < u64(len(src)); i += 1 {
		c := src[i]
		if quote != 0 {
			if c == quote {
				quote = 0
			}
		} else if c == '"' || c == '\'' {
			quote = c
		} else if c == '>' {
			return i + 1, true
		}
	}
	return 0, false
}

// Finds `(open, close)` content byte range of an `.Object` element `val_idx` in `doc.src`.
@(private = "file")
markup_elem_content_bounds :: proc "contextless" (doc: ^tape.Document, val_idx: tape.Node_Index) -> (open, close: u64, ok: bool) {
	if .Held in doc.flags || len(doc.src) == 0 || doc.format == nil || doc.format.id == tape.FORMAT_ID_HTML || doc.format.close_end == nil {
		return 0, 0, false
	}
	src := doc.src
	vnode := doc.nodes[val_idx]
	if vnode.kind != .Object {
		return 0, 0, false
	}
	open, ok = markup_tag_content_start(src, vnode.lo)
	if !ok {
		return 0, 0, false
	}
	hi, has_hi := doc.format.close_end(doc, val_idx)
	if !has_hi || hi < open || hi > u64(len(src)) {
		return 0, 0, false
	}
	close = hi
	for close > open {
		close -= 1
		if src[close] == '<' {
			if close + 1 < hi && src[close + 1] == '/' {
				return open, close, true
			}
			break
		}
	}
	return 0, 0, false
}

// Finds `(lo, hi)` outer byte span of child element `(key_idx, val_idx)` in `doc.src`.
@(private = "file")
markup_child_span :: proc "contextless" (doc: ^tape.Document, key_idx, val_idx: tape.Node_Index) -> (lo, hi: u64, ok: bool) {
	src := doc.src
	vnode := doc.nodes[val_idx]
	if vnode.kind == .Object {
		lo = vnode.lo
		if doc.format == nil || doc.format.close_end == nil {
			return 0, 0, false
		}
		hi, ok = doc.format.close_end(doc, val_idx)
		if !ok || lo >= hi || hi > u64(len(src)) || src[lo] != '<' {
			return 0, 0, false
		}
		return lo, hi, true
	}
	if key_idx != tape.NO_NODE && doc.nodes[key_idx].lo > 0 && doc.nodes[key_idx].lo <= u64(len(src)) && src[doc.nodes[key_idx].lo - 1] == '<' {
		lo = doc.nodes[key_idx].lo - 1
	} else {
		if vnode.lo == 0 || vnode.lo > u64(len(src)) {
			return 0, 0, false
		}
		p := vnode.lo
		// Skip backwards over any leading `<!--...-->` / `<?...?>` (and whitespace between them) so
		// repeated scalar elements like `<item><!-- c -->2</item>` find `<item`, not `<!--`.
		for p > 0 {
			for p > 0 && kernel.is_ws(src[p - 1]) {
				p -= 1
			}
			if p >= 7 && src[p - 3] == '-' && src[p - 2] == '-' && src[p - 1] == '>' {
				q := p - 3
				for q >= 4 && !(src[q - 4] == '<' && src[q - 3] == '!' && src[q - 2] == '-' && src[q - 1] == '-') {
					q -= 1
				}
				if q < 4 {
					return 0, 0, false
				}
				p = q - 4
				continue
			}
			if p >= 4 && src[p - 2] == '?' && src[p - 1] == '>' {
				q := p - 2
				for q >= 2 && !(src[q - 2] == '<' && src[q - 1] == '?') {
					q -= 1
				}
				if q < 2 {
					return 0, 0, false
				}
				p = q - 2
				continue
			}
			break
		}
		found_lt := false
		quote: u8
		for p > 0 {
			p -= 1
			c := src[p]
			if quote != 0 {
				if c == quote {
					quote = 0
				}
			} else if c == '"' || c == '\'' {
				quote = c
			} else if c == '<' {
				lo = p
				found_lt = true
				break
			}
		}
		if !found_lt {
			return 0, 0, false
		}
	}
	if vnode.kind == .Null && vnode.n == 0 && vnode.lo + 1 < u64(len(src)) && src[vnode.lo] == '/' && src[vnode.lo + 1] == '>' {
		hi = vnode.lo + 2
		return lo, hi, lo < hi
	}
	pos := vnode.lo + u64(vnode.n)
	for pos < u64(len(src)) {
		next, sok, matched := skip_misc_at(src, pos)
		if !matched {
			break
		}
		if !sok {
			return 0, 0, false
		}
		pos = next
	}
	if pos >= u64(len(src)) || src[pos] != '<' {
		return 0, 0, false
	}
	for pos < u64(len(src)) && src[pos] != '>' {
		pos += 1
	}
	if pos >= u64(len(src)) {
		return 0, 0, false
	}
	hi = pos + 1
	return lo, hi, lo < hi
}

@(private = "file")
skip_misc_at :: proc "contextless" (src: []u8, pos: u64) -> (next: u64, ok, matched: bool) {
	if pos + 3 < u64(len(src)) && src[pos] == '<' && src[pos + 1] == '!' && src[pos + 2] == '-' && src[pos + 3] == '-' {
		end := strings.index(string(src[pos + 4:]), "-->")
		if end < 0 {
			return pos, false, true
		}
		return pos + 4 + u64(end) + 3, true, true
	}
	if pos + 1 < u64(len(src)) && src[pos] == '<' && src[pos + 1] == '?' {
		end := strings.index(string(src[pos + 2:]), "?>")
		if end < 0 {
			return pos, false, true
		}
		return pos + 2 + u64(end) + 2, true, true
	}
	return pos, true, false
}

// Scans `doc.src[lo:hi]` skipping comments (`<!--...-->`) and PIs (`<?...?>`), normalizes `\r\n`/`\r` to `\n`,
// and emits any non-empty pure-whitespace gap via `append_pending_text`.
@(private = "file")
emit_ws_gap :: proc(b: ^Tree_Builder, parent_id: i32, lo, hi: u64) -> bool {
	if lo >= hi || hi > u64(len(b.doc.src)) {
		return true
	}
	gap := b.doc.src[lo:hi]
	has_ws := false
	using_buf := false
	run_start := 0
	flush_run :: proc(b: ^Tree_Builder, using_buf: ^bool, gap: []u8, start, end: int) -> bool {
		if !using_buf^ {
			clear(&b.scratch)
			using_buf^ = true
		}
		if end > start {
			if _, err := append(&b.scratch, ..gap[start:end]); err != nil {
				b.err = .Memory
				return false
			}
		}
		return true
	}
	i := 0
	for i < len(gap) {
		c := gap[i]
		if c == ' ' || c == '\t' || c == '\n' {
			has_ws = true
			i += 1
			continue
		}
		if c == '\r' {
			flush_run(b, &using_buf, gap, run_start, i) or_return
			if _, err := append(&b.scratch, '\n'); err != nil {
				b.err = .Memory
				return false
			}
			has_ws = true
			i += 2 if i + 1 < len(gap) && gap[i + 1] == '\n' else 1
			run_start = i
		} else if next, sok, matched := skip_misc_at(gap, u64(i)); matched {
			if !sok {
				return true
			}
			flush_run(b, &using_buf, gap, run_start, i) or_return
			i = int(next)
			run_start = i
		} else {
			return true
		}
	}
	if !has_ws {
		return true
	}
	if !using_buf {
		return append_pending_text(b, parent_id, string(gap), false)
	}
	flush_run(b, &using_buf, gap, run_start, len(gap)) or_return
	if len(b.scratch) == 0 {
		return true
	}
	owned, ok := own_str(b, string(b.scratch[:]))
	if !ok {
		return false
	}
	return append_pending_text(b, parent_id, owned, false)
}

@(private = "file")
open_element :: proc(
	b: ^Tree_Builder,
	parent_id: i32,
	tag_name: string,
	val_idx: tape.Node_Index,
	depth: int,
) -> bool {
	if depth > b.max_depth {
		b.err = .Depth
		return false
	}
	flush_pending_text(b) or_return
	take_build_step(b) or_return

	facts := tape.facts_of(b.doc, val_idx)
	if len(facts) > 0 {
		emit_misc_children(b, parent_id, facts, {.Comment, .Instruction}) or_return
	}

	ns_mark := len(b.ns_stack)
	attr_mark := len(b.attr_scratch)
	defer (^runtime.Raw_Dynamic_Array)(&b.attr_scratch).len = attr_mark

	known_ns_uri := ""
	has_default_xmlns := false

	for f in facts {
		#partial switch f.kind {
		case .Namespace:
			if f.spelling <= u16(max(tape.Known_Namespace)) {
				known_ns_uri = tape.KNOWN_NAMESPACES[tape.Known_Namespace(f.spelling)]
			}
		case .Attribute:
			kt, vt := tape.attribute(b.doc, f)
			aname := decode_tok_str(b, kt) or_return
			aval := decode_tok_str(b, vt) or_return
			if pfx, ok := tape.xmlns_prefix(aname); ok {
				if len(pfx) == 0 { has_default_xmlns = true }
				if _, err := append(&b.ns_stack, Tree_Ns_Entry{prefix = pfx, uri = aval}); err != nil {
					b.err = .Memory
					return false
				}
			} else {
				if _, err := append(&b.attr_scratch, Raw_Attr{name = aname, value = aval}); err != nil {
					b.err = .Memory
					return false
				}
			}
		}
	}
	if !has_default_xmlns && len(known_ns_uri) > 0 {
		if _, err := append(&b.ns_stack, Tree_Ns_Entry{prefix = "", uri = known_ns_uri}); err != nil {
			b.err = .Memory
			return false
		}
	}

	eprefix, elocal := tape.split_qname(tag_name)
	ens_uri := resolve_ns(b, eprefix)

	elem_id := add_node(b, {
		kind         = .Element,
		parent       = parent_id,
		first_child  = -1,
		last_child   = -1,
		next_sibling = -1,
		prev_sibling = -1,
		name         = tag_name,
		local        = elocal,
		ns_uri       = ens_uri,
		tape_node    = val_idx,
	}) or_return
	link_child(b.tree, parent_id, elem_id)

	if val_idx == b.start_at {
		b.tree.context_node = elem_id
		b.found_start = true
	}

	// Only materialize Namespace nodes when the compiled XPath expression uses `namespace::`.
	if b.need_ns {
		emit_namespace_nodes(b, elem_id) or_return
	}

	// Build attribute nodes.
	attr_lo := u32(len(b.tree.attrs))
	for a in b.attr_scratch[attr_mark:] {
		aprefix, alocal := tape.split_qname(a.name)
		ans_uri := resolve_ns(b, aprefix) if len(aprefix) > 0 else ""
		aid := add_node(b, {
			kind         = .Attribute,
			parent       = elem_id,
			first_child  = -1,
			last_child   = -1,
			next_sibling = -1,
			prev_sibling = -1,
			name         = a.name,
			local        = alocal,
			ns_uri       = ans_uri,
			value        = a.value,
			tape_node    = tape.NO_NODE,
		}) or_return
		if _, err := append(&b.tree.attrs, aid); err != nil {
			b.err = .Memory
			return false
		}
		is_id_attr := a.name == "xml:id" || (b.tree.fold && ascii_eq_ci(a.name, "id")) || (!b.tree.fold && is_dtd_id_attr(b.doc, tag_name, a.name))
		if is_id_attr && len(a.value) > 0 {
			if _, exists := b.tree.id_map[a.value]; !exists {
				if rerr := reserve(&b.tree.id_map, len(b.tree.id_map) + 1); rerr != nil {
					b.err = .Memory
					return false
				}
				b.tree.id_map[a.value] = elem_id
			}
		}
	}
	b.tree.nodes[elem_id].attr_lo = attr_lo
	b.tree.nodes[elem_id].attr_n = u32(len(b.tree.attrs)) - attr_lo

	// Push container frame onto explicit work stack, or finish leaf element immediately.
	vnode := b.doc.nodes[val_idx]
	if vnode.kind == .Object || vnode.kind == .Array {
		fkind := Build_Frame_Kind.Object if vnode.kind == .Object else Build_Frame_Kind.Array
		src_cur, src_end: u64
		src_ok := false
		if vnode.kind == .Object && b.is_markup {
			src_cur, src_end, src_ok = markup_elem_content_bounds(b.doc, val_idx)
		}
		push_frame(b, {
			kind        = fkind,
			tag_name    = "item",
			parent_id   = elem_id,
			elem_parent = parent_id,
			val_idx     = val_idx,
			cur         = val_idx + 1,
			end         = tape.node_after(b.doc, val_idx),
			ns_mark     = ns_mark,
			depth       = depth + 1,
			is_element  = true,
			src_cursor  = src_cur,
			src_end     = src_end,
			src_valid   = src_ok,
		}) or_return
		return true
	}

	emit_text_with_embedded_misc(b, elem_id, val_idx, facts, false, parent_id, true) or_return
	(^runtime.Raw_Dynamic_Array)(&b.ns_stack).len = ns_mark
	return true
}

@(private = "file")
close_frame :: proc(b: ^Tree_Builder, f: Build_Frame) -> bool {
	if f.src_valid && f.src_cursor < f.src_end {
		emit_ws_gap(b, f.parent_id, f.src_cursor, f.src_end) or_return
	}
	flush_pending_text(b) or_return
	pop(&b.frames)
	if f.is_element {
		facts := tape.facts_of(b.doc, f.val_idx)
		if len(facts) > 0 {
			emit_misc_children(b, f.parent_id, facts, {.Comment_Foot, .Instruction_Foot}) or_return
			emit_misc_children(b, f.elem_parent, facts, {.Comment_Inline}) or_return
		}
		if f.ns_mark >= 0 {
			(^runtime.Raw_Dynamic_Array)(&b.ns_stack).len = f.ns_mark
		}
	}
	return true
}

@(private = "file")
run_build_frames :: proc(b: ^Tree_Builder) -> bool {
	for len(b.frames) > 0 {
		top_idx := len(b.frames) - 1
		f := b.frames[top_idx]

		switch f.kind {
		case .Object:
			if f.cur + 1 >= f.end {
				close_frame(b, f) or_return
				continue
			}
			kn := b.doc.nodes[f.cur]
			if kn.role != .Key {
				b.frames[top_idx].cur = tape.node_after(b.doc, f.cur)
				continue
			}
			key_idx := f.cur
			val_idx := key_idx + 1
			next := tape.node_after(b.doc, val_idx)
			b.frames[top_idx].cur = next

			if b.is_markup && kn.spelling & tape.SPELLING_TEXT_KEY != 0 {
				vn := b.doc.nodes[val_idx]
				if f.src_valid && vn.lo >= f.src_cursor && vn.lo + u64(vn.n) <= f.src_end {
					if vn.lo > f.src_cursor {
						emit_ws_gap(b, f.parent_id, f.src_cursor, vn.lo) or_return
					}
					b.frames[top_idx].src_cursor = vn.lo + u64(vn.n)
				}
				tfacts := tape.facts_of(b.doc, val_idx)
				emit_text_with_embedded_misc(b, f.parent_id, val_idx, tfacts, val_idx == b.start_at, f.parent_id, false) or_return
			} else {
				kname := decode_node_str(b, key_idx) or_return
				if b.doc.nodes[val_idx].kind == .Array {
					flush_pending_text(b) or_return
					push_frame(b, {
						kind       = .Array,
						parent_id  = f.parent_id,
						val_idx    = val_idx,
						cur        = val_idx + 1,
						end        = next,
						tag_name   = kname,
						ns_mark    = -1,
						depth      = f.depth,
						is_element = false,
					}) or_return
				} else {
					if f.src_valid {
						if clo, chi, cok := markup_child_span(b.doc, key_idx, val_idx); cok && clo >= f.src_cursor && chi <= f.src_end {
							if clo > f.src_cursor {
								emit_ws_gap(b, f.parent_id, f.src_cursor, clo) or_return
							}
							b.frames[top_idx].src_cursor = chi
						}
					}
					flush_pending_text(b) or_return
					open_element(b, f.parent_id, kname, val_idx, f.depth) or_return
				}
			}

		case .Array:
			if f.cur >= f.end {
				close_frame(b, f) or_return
				continue
			}
			item := f.cur
			b.frames[top_idx].cur = tape.node_after(b.doc, item)
			if top_idx > 0 && b.frames[top_idx - 1].kind == .Object && b.frames[top_idx - 1].src_valid {
				pf := &b.frames[top_idx - 1]
				if clo, chi, cok := markup_child_span(b.doc, tape.NO_NODE, item); cok && clo >= pf.src_cursor && chi <= pf.src_end {
					if clo > pf.src_cursor {
						emit_ws_gap(b, f.parent_id, pf.src_cursor, clo) or_return
					}
					pf.src_cursor = chi
				}
			}
			open_element(b, f.parent_id, f.tag_name, item, f.depth) or_return
		}
	}
	return true
}

@(private, require_results)
build_tree :: proc(
	doc: ^tape.Document,
	start_node: tape.Node_Index,
	fold: bool,
	need_ns: bool,
	budget: tape.Budget,
	cancel: ^u32,
	allocator: runtime.Allocator,
) -> (tree: Xdm_Tree, steps_used: u64, err: Tree_Build_Error) {
	tree = {
		nodes        = make([dynamic]Xdm_Node, allocator),
		attrs        = make([dynamic]i32, allocator),
		ns_nodes     = make([dynamic]i32, allocator),
		id_map       = make(map[string]i32, allocator),
		owned_strs   = make([dynamic]string, allocator),
		context_node = 0,
		fold         = fold,
		alloc        = allocator,
	}
	if doc == nil || len(doc.nodes) == 0 {
		return tree, 0, .None
	}
	if start_node >= tape.Node_Index(len(doc.nodes)) {
		destroy_tree(&tree)
		return {}, 0, .Invalid_Start
	}

	// If `start_node` is a grouped `.Array` under an object key, project that array as the tree root
	// rather than silently falling back to Document Root.
	root_src := tape.ROOT
	if start_node != tape.ROOT && doc.nodes[start_node].kind == .Array && doc.nodes[start_node - 1].role == .Key {
		root_src = start_node
	}

	eff_depth := int(budget.depth) if budget.depth > 0 else int(tape.DEFAULT_DEPTH)
	max_steps := budget.steps if budget.steps > 0 else tape.DEFAULT_MAX_STEPS

	b := Tree_Builder {
		tree                = &tree,
		doc                 = doc,
		start_at            = start_node,
		pending_text_parent = -1,
		pending_text_node   = tape.NO_NODE,
		need_ns             = need_ns,
		is_markup           = doc.format != nil && .Attribute in doc.format.facts,
		found_start         = start_node == root_src,
		max_depth           = eff_depth,
		max_nodes           = budget.nodes,
		steps               = query.step_budget_init(max_steps, cancel, chunk = 1024, check_cancel_immediately = false),
	}
	b.ns_stack.allocator = allocator
	b.ns_seen.allocator = allocator
	b.attr_scratch.allocator = allocator
	b.scratch.allocator = allocator
	b.text_buf.allocator = allocator
	b.frames.allocator = allocator
	defer {
		delete(b.ns_stack)
		delete(b.ns_seen)
		delete(b.attr_scratch)
		delete(b.scratch)
		delete(b.text_buf)
		delete(b.frames)
	}

	// Node 0: XDM Document Root.
	root_id, rok := add_node(&b, {
		kind         = .Root,
		parent       = -1,
		first_child  = -1,
		last_child   = -1,
		next_sibling = -1,
		prev_sibling = -1,
		tape_node    = root_src,
	})
	if !rok {
		destroy_tree(&tree)
		return {}, b.steps.used, b.err
	}

	root_facts := tape.facts_of(doc, root_src)
	if len(root_facts) > 0 {
		if !emit_misc_children(&b, root_id, root_facts, {.Comment, .Instruction}) {
			destroy_tree(&tree)
			return {}, b.steps.used, b.err
		}
	}

	rnode := doc.nodes[root_src]
	ok := true
	if rnode.kind == .Object || rnode.kind == .Array {
		fkind := Build_Frame_Kind.Object if rnode.kind == .Object else Build_Frame_Kind.Array
		root_tag := "item"
		if rnode.kind == .Array && root_src != tape.ROOT {
			root_tag, ok = decode_node_str(&b, root_src - 1)
		}
		if ok {
			ok = push_frame(&b, {
				kind       = fkind,
				tag_name   = root_tag,
				parent_id  = root_id,
				val_idx    = root_src,
				cur        = root_src + 1,
				end        = tape.node_after(doc, root_src),
				ns_mark    = -1,
				depth      = 0,
				is_element = false,
			}) && run_build_frames(&b)
		}
	} else if rnode.kind != .Null {
		txt, tok := decode_node_str(&b, root_src)
		if !tok {
			ok = false
		} else if len(txt) > 0 {
			_, ok = add_text_node(&b, root_id, txt, root_src)
		}
	}
	if !ok {
		destroy_tree(&tree)
		return {}, b.steps.used, b.err
	}

	if len(root_facts) > 0 {
		if !emit_misc_children(&b, root_id, root_facts, {.Comment_Foot, .Instruction_Foot, .Comment_Inline}) {
			destroy_tree(&tree)
			return {}, b.steps.used, b.err
		}
	}
	if !b.found_start {
		destroy_tree(&tree)
		return {}, b.steps.used, .Invalid_Start
	}
	return tree, b.steps.used, .None
}

@(private)
ascii_eq_ci :: #force_inline proc "contextless" (a, b: string) -> bool {
	return spell.ascii_eq_fold(a, b)
}

// Computes the XPath 1.0 string-value of node `id` (concatenation of descendant Text nodes for Root/Element).
@(private)
node_string_value :: proc(tree: ^Xdm_Tree, id: i32, alloc: runtime.Allocator) -> (s: string, owned: bool, err: runtime.Allocator_Error) {
	if id < 0 || int(id) >= len(tree.nodes) {
		return "", false, nil
	}
	n := &tree.nodes[id]
	if n.kind != .Root && n.kind != .Element {
		return n.value, false, nil
	}
	// Fast path: single Text child.
	if n.first_child >= 0 && n.first_child == n.last_child && tree.nodes[n.first_child].kind == .Text {
		return tree.nodes[n.first_child].value, false, nil
	}
	if n.first_child < 0 {
		return "", false, nil
	}

	// Iterative DFS concatenation of all descendant Text nodes.
	b := strings.builder_make(alloc)
	stack: [dynamic]i32
	stack.allocator = alloc
	defer delete(stack)

	cur := n.first_child
	for cur >= 0 {
		cn := &tree.nodes[cur]
		if cn.kind == .Text {
			if _, werr := append(&b.buf, ..transmute([]u8)cn.value); werr != nil {
				strings.builder_destroy(&b)
				return "", false, werr
			}
		} else if cn.kind == .Element && cn.first_child >= 0 {
			if cn.next_sibling >= 0 {
				if _, aerr := append(&stack, cn.next_sibling); aerr != nil {
					strings.builder_destroy(&b)
					return "", false, aerr
				}
			}
			cur = cn.first_child
			continue
		}
		if cn.next_sibling >= 0 {
			cur = cn.next_sibling
		} else if len(stack) > 0 {
			cur = pop(&stack)
		} else {
			cur = -1
		}
	}
	return strings.to_string(b), true, nil
}
