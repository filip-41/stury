package markup

import "base:runtime"
import "core:container/handle_map"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Markup-family composer (XML 1.0 + Namespaces, HTML5).
// Preserves untargeted tags, attributes, CDATA, PIs, DOCTYPE, and comments verbatim.

// Byte offsets of a markup element in `doc.src`:
// - `lo`: `<` of the start tag; `name`: byte just past the start tag name; `hi`: byte just past
//   the element's end tag (or `/>`, or content end when `end_tag == false`).
// - When `empty == false`, `open` is the byte past `>` of the start tag and `close` is `<` of the
//   end tag (or content end when `end_tag == false`).
// - When `empty == true`, `open` points at `/` of `/>` (so `src[open:hi]` is `"/>"`).
Element :: struct {
	lo, name, open, close, hi: u64,
	empty, end_tag:            bool,
}

Compose_Spec :: struct {
	target:         ^tape.Format,
	self_closing:   bool,
	// When true, ASCII element and attribute names match case-insensitively (HTML5).
	case_fold:      bool,
	// When true, root replacements may emit multiple elements or `#text` runs (HTML5 fragments).
	multi_root:     bool,
	// Returns the `Element` offsets of node `v` (`tape.ROOT` returns the root element or fragment range).
	element:        proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> Element,
	is_name:        proc "contextless" (name: []u8) -> bool,
	// Optional: reports void elements that cannot hold content or foot comments (nil in XML).
	is_void:        proc "contextless" (name: string) -> bool,
	// Optional: validates a comment body (nil defaults to XML 1.0 `--` / trailing-`-` / control-char rules).
	comment_valid:  proc(body: string, padded: bool) -> bool,
	// Spells element content for overlay handle `h`, or untouched `base_node` when `h == edit.NO_HANDLE`.
	spell_content:  proc(data: rawptr, ov: ^edit.Overlay, h: edit.Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error,
	spell_attr_val: proc(data: rawptr, val: string, quote: u8, out: ^[dynamic]u8) -> edit.Error,
	// Optional: validates the committed output bytes.
	validate:       proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error,
	data:           rawptr,
}

@(private = "file")
Markup_Cx :: struct {
	ov:        ^edit.Overlay,
	doc:       ^tape.Document,
	src:       []u8,
	spec:      ^Compose_Spec,
	opts:      edit.Options,
	eol:       string,
	splices:   ^[dynamic]edit.Splice,
	dropped:   tape.Facts,
	allocator: runtime.Allocator, // always `edit.run_text_commit`'s scratch arena; bulk-freed on return
}

@(private = "file")
Markup_Array_Group :: struct {
	name:    string,
	first_h: edit.Handle,
	first_n: ^edit.Edit_Node,
	occ:     [dynamic]tape.Node_Index,
}

@(private = "file")
markup_array_group_append :: proc(groups: []Markup_Array_Group, ename: string, vn: tape.Node_Index, case_fold: bool) -> (matched: bool, err: runtime.Allocator_Error) {
	for &g in groups {
		if markup_name_eq(g.name, ename, case_fold) {
			append(&g.occ, vn) or_return
			return true, nil
		}
	}
	return false, nil
}

@(private = "file")
markup_array_group_add :: proc(
	groups: ^[dynamic]Markup_Array_Group,
	ename: string,
	vn: tape.Node_Index,
	first_h: edit.Handle,
	first_n: ^edit.Edit_Node,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	occ := make([dynamic]tape.Node_Index, 0, 4, allocator) or_return
	append(&occ, vn) or_return
	append(groups, Markup_Array_Group{name = ename, first_h = first_h, first_n = first_n, occ = occ}) or_return
	return nil
}

@(private = "file")
Child_Item :: struct {
	kn, vn:                           tape.Node_Index,
	name:                             string,
	ren_to:                           string,
	lead, lo, hi, head_lo, inline_hi: u64,
	deleted, renamed, is_text:        bool,
}

@(require_results)
commit :: proc(ov: ^edit.Overlay, spec: ^Compose_Spec, opts := edit.Options{}, allocator := context.allocator) -> (edit.Commit_Result, edit.Error) {
	if spec == nil {
		return {}, edit.refuse(.Bad_Handle, "commit requires a spec")
	}
	cx := Markup_Cx{
		ov   = ov,
		doc  = ov.base if ov != nil else nil,
		src  = ov.base.src if ov != nil && ov.base != nil else nil,
		spec = spec,
		opts = opts,
	}
	tc := edit.Text_Composer{
		target        = spec.target,
		extra_clean   = true,
		req_root      = .Object,
		root_msg      = "markup document root must be an object",
		validate      = spec.validate,
		validate_data = spec.data,
		fast_emit     = markup_fast_emit,
		struct_emit   = markup_struct_emit,
		frag_check    = markup_frag_check,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
markup_fast_emit :: proc(user: rawptr, ov: ^edit.Overlay, doc: ^tape.Document, splices: ^[dynamic]edit.Splice, scratch: runtime.Allocator) -> (ok: bool, err: edit.Error) {
	cx := (^Markup_Cx)(user)
	cx.allocator, cx.splices = scratch, splices
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if n.state == .Replaced && n.has_edits && n.base != tape.NO_NODE && doc.nodes[n.base].role == .Value {
			bn := doc.nodes[n.base]
			if cx.spec.is_void == nil && n.val.kind == .Raw && !(bn.n == 0 && bn.lo < u64(len(doc.src)) && doc.src[bn.lo] == '/') {
				edit.push_splice(cx.splices, bn.lo, bn.lo + u64(bn.n), transmute([]u8)n.val.text, n.base, subtree_only = true) or_return
			} else {
				emit_markup_replace(cx, n.handle, n) or_return
			}
		}
	}
	return true, nil
}

@(private = "file")
markup_struct_emit :: proc(user: rawptr, ov: ^edit.Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> edit.Error {
	_ = doc
	cx := (^Markup_Cx)(user)
	cx.allocator, cx.splices, cx.eol = scratch, splices, eol
	if ov.root != edit.NO_HANDLE {
		compose_markup_walk(cx, ov.root) or_return
	}
	dropped^ = cx.dropped
	return nil
}

@(private = "file")
@(require_results)
is_simple_markup_text :: proc "contextless" (frag: []u8) -> bool {
	for b in frag {
		if b >= 0x80 || b == '<' || b == '&' || b == ']' || b == '>' || (b < 0x20 && b != '\t' && b != '\n' && b != '\r') {
			return false
		}
	}
	return true
}

@(private = "file")
markup_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, edit.Error) {
	_ = user
	_ = scratch
	for rec in recs {
		if !rec.subtree_only || rec.full_rewalk || !is_simple_markup_text(out[rec.dst_lo:rec.dst_hi]) {
			return true, nil
		}
	}
	return false, nil
}

@(private = "file")
@(require_results)
default_markup_comment_valid :: proc "contextless" (body: string) -> bool {
	if len(body) > 0 && body[len(body) - 1] == '-' {
		return false
	}
	b := transmute([]u8)body
	for i := 0; i < len(b); i += 1 {
		c := b[i]
		if c < 0x20 && c != '\t' && c != '\n' && c != '\r' {
			return false
		}
		if c == '-' && i + 1 < len(b) && b[i + 1] == '-' {
			return false
		}
	}
	return true
}

@(private = "file")
@(require_results)
markup_name_eq :: proc "contextless" (a, b: string, case_fold: bool) -> bool {
	if !case_fold {
		return a == b
	}
	if len(a) != len(b) {
		return false
	}
	ab, bb := transmute([]u8)a, transmute([]u8)b
	for i in 0 ..< len(ab) {
		ca, cb := ab[i], bb[i]
		if ca >= 'A' && ca <= 'Z' { ca |= 0x20 }
		if cb >= 'A' && cb <= 'Z' { cb |= 0x20 }
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file")
@(require_results)
markup_contains_name :: proc "contextless" (names: []string, want: string, case_fold: bool) -> bool {
	for s in names {
		if markup_name_eq(s, want, case_fold) {
			return true
		}
	}
	return false
}

@(private = "file")
@(require_results)
markup_delta_status :: proc "contextless" (d: ^edit.Container_Delta, name: string, case_fold: bool) -> (deleted: bool, renamed_to: string, renamed: bool) {
	if d == nil {
		return false, "", false
	}
	if !case_fold {
		return edit.base_delta_status(d, name, 0, true)
	}
	for dk in d.deleted_keys {
		if markup_name_eq(dk, name, true) {
			return true, "", false
		}
	}
	for r in d.renamed_members {
		if markup_name_eq(r.old_key, name, true) {
			return false, r.new_key, true
		}
	}
	return false, "", false
}

@(private = "file")
@(require_results)
is_text_run :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> bool {
	return v > 0 && u64(v) < u64(len(doc.nodes)) && tape.is_text_key(doc.nodes[v - 1])
}

@(private = "file")
@(require_results)
markup_extent :: proc(cx: ^Markup_Cx, v: tape.Node_Index) -> (lead, lo, hi: u64) {
	if is_text_run(cx.doc, v) {
		n := cx.doc.nodes[v]
		return n.lo, n.lo, n.lo + u64(n.n)
	}
	el := cx.spec.element(cx.doc, v)
	// Backtrack inter-tag whitespace only when preceded by `>` so `#text` trailing spaces are not swallowed.
	lead = el.lo
	for lead > 0 && kernel.is_markup_ws(cx.src[lead - 1]) {
		lead -= 1
	}
	if lead == 0 || cx.src[lead - 1] != '>' {
		lead = el.lo
	}
	return lead, el.lo, el.hi
}

@(private = "file")
append_markup_close_tag :: proc(out: ^[dynamic]u8, name: string) -> runtime.Allocator_Error {
	append(out, "</") or_return
	append(out, name) or_return
	append(out, '>') or_return
	return nil
}

@(private = "file")
append_markup_attr :: proc(cx: ^Markup_Cx, name, val: string, out: ^[dynamic]u8, v := tape.NO_NODE, at := tape.NO_BYTE) -> edit.Error {
	if len(name) == 0 || !cx.spec.is_name(transmute([]u8)name) {
		return edit.refuse(.Bad_Name, "invalid markup attribute name", v, at)
	}
	append(out, ' ') or_return
	append(out, name) or_return
	append(out, `="`) or_return
	cx.spec.spell_attr_val(cx.spec.data, val, '"', out) or_return
	append(out, '"') or_return
	return nil
}

@(private = "file")
compose_markup_walk :: proc(cx: ^Markup_Cx, root: edit.Handle) -> edit.Error {
	stack := make([dynamic]edit.Handle, 0, 32, cx.allocator) or_return
	append(&stack, root) or_return
	for len(stack) > 0 {
		h := pop(&stack)
		n, ok := edit.get_node(cx.ov, h)
		if !ok || !n.has_edits {
			continue
		}
		if n.state == .Replaced || (n.base != tape.NO_NODE && n.base_ref != tape.NO_NODE) {
			emit_markup_replace(cx, h, n) or_return
			continue
		}
		if len(n.facts) > 0 {
			emit_markup_facts(cx, n) or_return
		}
		if n.state == .Container_Delta {
			emit_markup_container_delta(cx, h, n, &stack) or_return
			continue
		}
		if n.base != tape.NO_NODE && cx.doc.nodes[n.base].kind == .Object {
			c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, n.base, cx.allocator)
			if cerr != nil {
				return cerr
			}
			if p == .Found {
				groups := make([dynamic]Markup_Array_Group, 0, 2, cx.allocator) or_return
				for {
					kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c, .Group)
					if np != .Found {
						break
					}
					is_txt := is_text_run(cx.doc, vn)
					ename := tape.TEXT_KEY if is_txt else string(tape.span_bytes(cx.doc, cx.doc.nodes[kn].lo, cx.doc.nodes[kn].n))
					if !is_txt {
						if markup_array_group_append(groups[:], ename, vn, cx.spec.case_fold) or_return {
							continue
						}
					}
					if ch, cn, ed := edit.find_edited_child(cx.ov, vn); ed {
						if cn.state == .Replaced && cn.val.kind == .Array && !is_txt {
							markup_array_group_add(&groups, ename, vn, ch, cn, cx.allocator) or_return
							continue
						}
						append(&stack, ch) or_return
					}
				}
				for g in groups {
					emit_markup_array_group(cx, n.base, g.occ[:], g.first_h, g.first_n, &stack) or_return
				}
			}
		}
	}
	return nil
}

@(private = "file")
emit_markup_replace :: proc(cx: ^Markup_Cx, h: edit.Handle, n: ^edit.Edit_Node) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	v := n.base
	if v == tape.ROOT {
		if edit.node_kind(cx.ov, h) != .Object {
			return edit.refuse(.Root_Shape, "markup document root must have exactly one root element", v)
		}
		ms, _ := edit.effective_members(cx.ov, h, cx.allocator) or_return
		if !cx.spec.multi_root {
			if len(ms) != 1 {
				return edit.refuse(.Root_Shape, "markup document root must have exactly one root element", v)
			}
			first_k := edit.node_kind(cx.ov, ms[0].handle) if ms[0].handle != edit.NO_HANDLE else (cx.doc.nodes[ms[0].base_val].kind if ms[0].base_val != tape.NO_NODE else .Null)
			if first_k == .Array {
				return edit.refuse(.Root_Shape, "markup document root must have exactly one root element", v)
			}
		}
		el := cx.spec.element(cx.doc, v)
		buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
		for m in ms {
			if m.key == tape.TEXT_KEY {
				if !cx.spec.multi_root {
					return edit.refuse(.Bad_Name, "invalid markup root element name", v)
				}
				mk := edit.node_kind(cx.ov, m.handle) if m.handle != edit.NO_HANDLE else (cx.doc.nodes[m.base_val].kind if m.base_val != tape.NO_NODE else .Null)
				if mk == .Array || mk == .Object {
					return edit.refuse(.Text_Markup, "cannot insert element or array as #text", v)
				}
				cx.spec.spell_content(cx.spec.data, cx.ov, m.handle, m.base_val, &buf) or_return
			} else {
				if !cx.spec.is_name(transmute([]u8)m.key) {
					return edit.refuse(.Bad_Name, "invalid markup root element name", v)
				}
				if m.handle != edit.NO_HANDLE {
					spell_markup_element(cx, m.key, m.handle, &buf) or_return
				} else {
					spell_markup_element_one(cx, m.key, edit.NO_HANDLE, m.base_val, &buf) or_return
				}
			}
		}
		edit.push_splice(cx.splices, el.lo, el.hi, buf[:], v, full_rewalk = true) or_return
		if len(n.facts) > 0 {
			emit_markup_facts(cx, n) or_return
		}
		return nil
	}
	if is_text_run(cx.doc, v) {
		if k := edit.node_kind(cx.ov, h); k == .Array || k == .Object {
			return edit.refuse(.Text_Markup, "cannot replace #text run with element or array", v)
		}
		node := cx.doc.nodes[v]
		buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
		cx.spec.spell_content(cx.spec.data, cx.ov, h, tape.NO_NODE, &buf) or_return
		edit.push_splice(cx.splices, node.lo, node.lo + u64(node.n), buf[:], v, subtree_only = true) or_return
		return nil
	}

	el := cx.spec.element(cx.doc, v)
	if el.name <= el.lo + 1 || el.name > u64(len(cx.src)) {
		return edit.refuse(.Bad_Handle, "cannot locate markup element tag name", v, el.lo)
	}
	tag_name := string(cx.src[el.lo + 1:el.name])
	expanded := false
	if n.state == .Replaced && n.val.kind == .Array {
		if len(n.elems) == 0 {
			return edit.refuse(.Empty_Markup_Array, "markup element cannot be replaced by an empty array", v)
		}
		for eh in n.elems {
			if edit.node_kind(cx.ov, eh) == .Array {
				return edit.refuse(.Nested_Markup_Array, "markup does not support nested arrays", v)
			}
		}
		e0_node, _ := edit.get_node(cx.ov, n.elems[0])
		foot_owner := e0_node if (e0_node != nil && has_fact_override_kind(e0_node, .Comment_Foot)) else n
		expanded = emit_element_content_splice(cx, v, el, tag_name, n.elems[0], foot_owner) or_return
		if e0_node != nil && len(e0_node.facts) > 0 {
			emit_markup_facts_for(cx, v, el, e0_node, skip_foot = expanded) or_return
		}
		if len(n.elems) > 1 {
			lead, lo, hi := markup_extent(cx, v)
			sep := string(cx.src[lead:lo])
			more := make([dynamic]u8, 0, 64, cx.allocator) or_return
			for eh in n.elems[1:] {
				append(&more, sep) or_return
				spell_markup_element(cx, tag_name, eh, &more) or_return
			}
			edit.push_splice(cx.splices, hi, hi, more[:], v, full_rewalk = true) or_return
		}
	} else if cx.spec.is_void == nil && n.state == .Replaced && n.val.kind == .Object && cx.doc.nodes[v].kind == .Object && !el.empty && (emit_object_inplace_replace(cx, v, n) or_return) {
		expanded = false
	} else {
		expanded = emit_element_content_splice(cx, v, el, tag_name, h, n) or_return
	}
	if len(n.facts) > 0 {
		emit_markup_facts_for(cx, v, el, n, skip_foot = expanded) or_return
	}
	return nil
}

@(private = "file")
emit_object_inplace_replace :: proc(cx: ^Markup_Cx, v: tape.Node_Index, n: ^edit.Edit_Node) -> (handled: bool, err: edit.Error) {
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, v, cx.allocator)
	if cerr != nil {
		return false, cerr
	}
	if p != .Found {
		return false, nil
	}
	Base_Child :: struct {
		name:    string,
		vn:      tape.Node_Index,
		is_text: bool,
	}
	base_kids := make([dynamic]Base_Child, 0, len(n.members), cx.allocator) or_return
	for {
		kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c, .Group)
		if np != .Found {
			break
		}
		is_txt := is_text_run(cx.doc, vn)
		name := tape.TEXT_KEY if is_txt else string(tape.span_bytes(cx.doc, cx.doc.nodes[kn].lo, cx.doc.nodes[kn].n))
		append(&base_kids, Base_Child{name = name, vn = vn, is_text = is_txt}) or_return
	}
	if len(base_kids) != len(n.members) || len(base_kids) == 0 {
		return false, nil
	}
	for m, i in n.members {
		bc := base_kids[i]
		if !markup_name_eq(bc.name, m.key, cx.spec.case_fold) {
			return false, nil
		}
		if bc.is_text {
			mk := edit.node_kind(cx.ov, m.value)
			if mk == .Array || mk == .Object {
				return false, nil
			}
		} else if edit.node_kind(cx.ov, m.value) == .Array {
			return false, nil
		}
	}
	for m, i in n.members {
		bc := base_kids[i]
		mn, ok := edit.get_node(cx.ov, m.value)
		if !ok {
			continue
		}
		if bc.is_text {
			if mn.state == .Replaced && mn.val.kind == .Base_Ref && mn.val.base_ref == bc.vn {
				continue
			}
			bn := cx.doc.nodes[bc.vn]
			buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
			cx.spec.spell_content(cx.spec.data, cx.ov, m.value, tape.NO_NODE, &buf) or_return
			edit.push_splice(cx.splices, bn.lo, bn.lo + u64(bn.n), buf[:], bc.vn, subtree_only = true) or_return
			continue
		}
		cel := cx.spec.element(cx.doc, bc.vn)
		if cel.name <= cel.lo + 1 || cel.name > u64(len(cx.src)) {
			return false, edit.refuse(.Bad_Handle, "cannot locate markup element tag name", bc.vn, cel.lo)
		}
		if mn.state == .Replaced && mn.val.kind == .Base_Ref && mn.val.base_ref == bc.vn {
			if len(mn.facts) > 0 {
				emit_markup_facts_for(cx, bc.vn, cel, mn, skip_foot = false) or_return
			}
			continue
		}
		ctag := string(cx.src[cel.lo + 1 : cel.name])
		cexp := false
		if mn.state == .Replaced && mn.val.kind == .Object && cx.doc.nodes[bc.vn].kind == .Object && !cel.empty && (emit_object_inplace_replace(cx, bc.vn, mn) or_return) {
			cexp = false
		} else {
			cexp = emit_element_content_splice(cx, bc.vn, cel, ctag, m.value, mn) or_return
		}
		if len(mn.facts) > 0 {
			emit_markup_facts_for(cx, bc.vn, cel, mn, skip_foot = cexp) or_return
		}
	}
	return true, nil
}

@(private = "file")
spell_markup_content :: proc(cx: ^Markup_Cx, val_h: edit.Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	if cx.spec.is_void == nil {
		if val_h != edit.NO_HANDLE {
			if vn, ok := edit.get_node(cx.ov, val_h); ok {
				if vn.state == .Replaced && vn.val.kind == .Raw {
					return cx.spec.spell_content(cx.spec.data, cx.ov, val_h, base_node, out)
				}
				if vn.state == .Replaced && vn.val.kind == .Base_Ref {
					bv := vn.val.base_ref
					if bv != tape.NO_NODE && uint(bv) < uint(len(cx.doc.nodes)) && !edit.base_subtree_has_edits(cx.ov, bv) {
						if is_text_run(cx.doc, bv) {
							bn := cx.doc.nodes[bv]
							append(out, ..cx.src[bn.lo:bn.lo + u64(bn.n)]) or_return
							return nil
						}
						bel := cx.spec.element(cx.doc, bv)
						if bel.empty {
							return nil
						}
						has_foot := false
						for bf in tape.facts_of(cx.doc, bv) {
							if bf.kind == .Comment_Foot {
								has_foot = true
								break
							}
						}
						if !has_foot && bel.open <= bel.close && bel.close <= u64(len(cx.src)) {
							append(out, ..cx.src[bel.open:bel.close]) or_return
							return nil
						}
					}
				}
				if edit.node_kind(cx.ov, val_h) == .Object {
					ms, _ := edit.effective_members(cx.ov, val_h, cx.allocator) or_return
					for m in ms {
						if m.key == tape.TEXT_KEY {
							mk := edit.node_kind(cx.ov, m.handle) if m.handle != edit.NO_HANDLE else (cx.doc.nodes[m.base_val].kind if m.base_val != tape.NO_NODE else .Null)
							if mk == .Array || mk == .Object {
								return edit.refuse(.Text_Markup, "cannot insert element or array as #text", base_node)
							}
							if m.handle == edit.NO_HANDLE && m.base_val != tape.NO_NODE && is_text_run(cx.doc, m.base_val) {
								bn := cx.doc.nodes[m.base_val]
								append(out, ..cx.src[bn.lo:bn.lo + u64(bn.n)]) or_return
							} else {
								spell_markup_content(cx, m.handle, m.base_val, out) or_return
							}
						} else if m.handle != edit.NO_HANDLE {
							spell_markup_element(cx, m.key, m.handle, out) or_return
						} else {
							if !cx.spec.is_name(transmute([]u8)m.key) {
								return edit.refuse(.Bad_Name, "invalid markup element name")
							}
							spell_markup_element_one(cx, m.key, edit.NO_HANDLE, m.base_val, out) or_return
						}
					}
					return nil
				}
			}
		} else if base_node != tape.NO_NODE && uint(base_node) < uint(len(cx.doc.nodes)) && !edit.base_subtree_has_edits(cx.ov, base_node) {
			if is_text_run(cx.doc, base_node) {
				bn := cx.doc.nodes[base_node]
				append(out, ..cx.src[bn.lo:bn.lo + u64(bn.n)]) or_return
				return nil
			}
			bel := cx.spec.element(cx.doc, base_node)
			if bel.empty {
				return nil
			}
			has_foot := false
			for bf in tape.facts_of(cx.doc, base_node) {
				if bf.kind == .Comment_Foot {
					has_foot = true
					break
				}
			}
			if !has_foot && bel.open <= bel.close && bel.close <= u64(len(cx.src)) {
				append(out, ..cx.src[bel.open:bel.close]) or_return
				return nil
			}
		}
	}
	return cx.spec.spell_content(cx.spec.data, cx.ov, val_h, base_node, out)
}

@(private = "file")
has_fact_override_kind :: proc "contextless" (n: ^edit.Edit_Node, kind: tape.Fact_Kind) -> bool {
	if n == nil {
		return false
	}
	for f in n.facts {
		if !f.deleted && f.kind == kind && len(f.values) > 0 {
			return true
		}
	}
	return false
}

@(private = "file")
emit_element_content_splice :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, tag_name: string, val_h: edit.Handle, foot_owner: ^edit.Edit_Node) -> (expanded: bool, err: edit.Error) {
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_markup_content(cx, val_h, tape.NO_NODE, &buf) or_return
	if len(buf) > 0 && cx.spec.is_void != nil && cx.spec.is_void(tag_name) {
		return false, edit.refuse(.Void_Content, "void element cannot hold content", v, el.lo)
	}
	if !el.empty {
		edit.push_splice(cx.splices, el.open, el.close, buf[:], v, subtree_only = true) or_return
		return false, nil
	}
	if len(buf) > 0 {
		exp := make([dynamic]u8, 0, len(buf) + len(tag_name) + 5, cx.allocator) or_return
		append(&exp, '>') or_return
		append(&exp, ..buf[:]) or_return
		if foot_owner != nil {
			spell_node_markup_comments(cx, foot_owner, .Comment_Foot, &exp) or_return
		}
		append_markup_close_tag(&exp, tag_name) or_return
		// Expanding `<a/>` into `>content</a>` crosses the element tag boundary and requires a full rebuild.
		edit.push_splice(cx.splices, el.open, el.hi, exp[:], v, subtree_only = false, full_rewalk = true) or_return
		return true, nil
	}
	return false, nil
}

@(private = "file")
spell_markup_comment_runs :: proc(cx: ^Markup_Cx, f: edit.Fact_Override, out: ^[dynamic]u8, v := tape.NO_NODE, at := tape.NO_BYTE) -> edit.Error {
	for body, i in f.values {
		valid := cx.spec.comment_valid(body, f.padded) if cx.spec.comment_valid != nil else default_markup_comment_valid(body)
		if !valid {
			return edit.refuse(.Bad_Xml_Comment, "invalid markup comment body", v, at)
		}
		if i > 0 {
			append(out, cx.eol) or_return
		}
		append(out, "<!--") or_return
		if f.padded {
			append(out, ' ') or_return
		}
		append(out, body) or_return
		if f.padded {
			append(out, ' ') or_return
		}
		append(out, "-->") or_return
	}
	return nil
}

@(private = "file")
spell_node_markup_comments :: proc(cx: ^Markup_Cx, vn: ^edit.Edit_Node, kind: tape.Fact_Kind, out: ^[dynamic]u8) -> edit.Error {
	if vn == nil {
		return nil
	}
	for f in vn.facts {
		if !f.deleted && f.kind == kind && len(f.values) > 0 {
			spell_markup_comment_runs(cx, f, out) or_return
		}
	}
	return nil
}

@(private = "file")
emit_markup_array_group :: proc(
	cx: ^Markup_Cx,
	base_c: tape.Node_Index,
	occ: []tape.Node_Index,
	first_h: edit.Handle,
	cn: ^edit.Edit_Node,
	stack: ^[dynamic]edit.Handle,
) -> edit.Error {
	if len(cn.elems) == 0 {
		return edit.refuse(.Empty_Markup_Array, "markup element cannot be replaced by an empty array", occ[0])
	}
	for eh in cn.elems {
		if edit.node_kind(cx.ov, eh) == .Array {
			return edit.refuse(.Nested_Markup_Array, "markup does not support nested arrays", occ[0])
		}
	}

	elem_occ := make([]int, len(cn.elems), cx.allocator) or_return
	for eh, j in cn.elems {
		elem_occ[j] = -1
		en, ok := edit.get_node(cx.ov, eh)
		if !ok {
			continue
		}
		bn := tape.NO_NODE
		if en.state == .Replaced {
			if en.val.kind == .Base_Ref {
				bn = en.val.base_ref
			}
		} else {
			bn = edit.node_base_container(en)
		}
		if bn == tape.NO_NODE {
			continue
		}
		for ovn, oi in occ {
			if ovn == bn {
				elem_occ[j] = oi
				break
			}
		}
	}

	// Longest strictly increasing subsequence of `(ej, occ_idx)` keeps surviving base occurrences in place.
	Match_Pair :: struct {
		ej, oi: int,
	}
	tails_val := make([dynamic]int, 0, min(len(cn.elems), len(occ)), cx.allocator) or_return
	tails_j := make([dynamic]int, 0, min(len(cn.elems), len(occ)), cx.allocator) or_return
	prev_j := make([]int, len(cn.elems), cx.allocator) or_return
	for &p in prev_j {
		p = -1
	}
	for oi, j in elem_occ {
		if oi < 0 {
			continue
		}
		lo, hi := 0, len(tails_val)
		for lo < hi {
			mid := lo + (hi - lo) >> 1
			if tails_val[mid] < oi {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo > 0 {
			prev_j[j] = tails_j[lo - 1]
		}
		if lo == len(tails_val) {
			append(&tails_val, oi) or_return
			append(&tails_j, j) or_return
		} else if oi < tails_val[lo] {
			tails_val[lo] = oi
			tails_j[lo] = j
		}
	}

	if len(tails_j) == 0 {
		emit_markup_replace(cx, first_h, cn) or_return
		for vn in occ[1:] {
			lead, _, hi := markup_extent(cx, vn)
			edit.push_splice(cx.splices, lead, hi, base_node = base_c, full_rewalk = true) or_return
		}
		return nil
	}

	matched := make([]Match_Pair, len(tails_j), cx.allocator) or_return
	for cur, k := tails_j[len(tails_j) - 1], len(tails_j) - 1; k >= 0; k -= 1 {
		matched[k] = {ej = cur, oi = elem_occ[cur]}
		cur = prev_j[cur]
	}

	el0 := cx.spec.element(cx.doc, occ[0])
	if el0.name <= el0.lo + 1 || el0.name > u64(len(cx.src)) {
		return edit.refuse(.Bad_Handle, "cannot locate markup element tag name", occ[0], el0.lo)
	}
	tag_name := string(cx.src[el0.lo + 1 : el0.name])

	for mp in matched {
		eh := cn.elems[mp.ej]
		vn := occ[mp.oi]
		if en, ok := edit.get_node(cx.ov, eh); ok {
			if en.state == .Replaced && en.val.kind == .Base_Ref {
				if len(en.facts) > 0 {
					el := cx.spec.element(cx.doc, vn)
					emit_markup_facts_for(cx, vn, el, en, skip_foot = false) or_return
				}
			} else if en.has_edits {
				if en.base != tape.NO_NODE {
					append(stack, eh) or_return
				} else {
					el := cx.spec.element(cx.doc, vn)
					exp := false
					if en.state == .Container_Delta {
						exp = emit_element_content_splice(cx, vn, el, tag_name, eh, en) or_return
					}
					if len(en.facts) > 0 {
						emit_markup_facts_for(cx, vn, el, en, skip_foot = exp) or_return
					}
				}
			}
		}
		if mp.oi == 0 && len(cn.facts) > 0 {
			emit_markup_facts_for(cx, occ[0], el0, cn, skip_foot = false) or_return
		}
	}

	for g in 0 ..= len(matched) {
		ej_lo := 0 if g == 0 else matched[g - 1].ej + 1
		ej_hi := matched[g].ej if g < len(matched) else len(cn.elems)
		oi_lo := 0 if g == 0 else matched[g - 1].oi + 1
		oi_hi := matched[g].oi if g < len(matched) else len(occ)

		ins_n := ej_hi - ej_lo
		del_n := oi_hi - oi_lo
		paired := min(ins_n, del_n)

		for k in 0 ..< paired {
			vn := occ[oi_lo + k]
			el := cx.spec.element(cx.doc, vn)
			buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
			spell_markup_element(cx, tag_name, cn.elems[ej_lo + k], &buf) or_return
			edit.push_splice(cx.splices, el.lo, el.hi, buf[:], base_c, full_rewalk = true) or_return
		}
		for k in paired ..< del_n {
			lead, _, hi := markup_extent(cx, occ[oi_lo + k])
			edit.push_splice(cx.splices, lead, hi, base_node = base_c, full_rewalk = true) or_return
		}
		if ins_n > paired {
			more := make([dynamic]u8, 0, 64, cx.allocator) or_return
			if paired > 0 || g > 0 {
				anchor := occ[oi_lo + paired - 1] if paired > 0 else occ[matched[g - 1].oi]
				lead, lo, hi := markup_extent(cx, anchor)
				sep := string(cx.src[lead:lo])
				for eh in cn.elems[ej_lo + paired : ej_hi] {
					append(&more, sep) or_return
					spell_markup_element(cx, tag_name, eh, &more) or_return
				}
				edit.push_splice(cx.splices, hi, hi, more[:], base_c, full_rewalk = true) or_return
			} else {
				anchor := occ[matched[0].oi]
				lead, lo, _ := markup_extent(cx, anchor)
				sep := string(cx.src[lead:lo])
				for eh in cn.elems[ej_lo + paired : ej_hi] {
					spell_markup_element(cx, tag_name, eh, &more) or_return
					append(&more, sep) or_return
				}
				edit.push_splice(cx.splices, lo, lo, more[:], base_c, full_rewalk = true) or_return
			}
		}
	}
	return nil
}

@(private = "file")
spell_markup_element_one :: proc(cx: ^Markup_Cx, name: string, val_h: edit.Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	vn, _ := edit.get_node(cx.ov, val_h)
	bv := edit.node_base_container(vn) if vn != nil else base_node
	// Untouched base element with matching tag name copies verbatim to preserve attributes, quotes, and bytes.
	if bv != tape.NO_NODE && uint(bv) < uint(len(cx.doc.nodes)) && !is_text_run(cx.doc, bv) && !edit.base_subtree_has_edits(cx.ov, bv) {
		verbatim := vn == nil || (len(vn.facts) == 0 && ((vn.state == .Replaced && vn.val.kind == .Base_Ref) || (vn.state == .Ancestor && !vn.has_edits)))
		if verbatim {
			el := cx.spec.element(cx.doc, bv)
			if el.lo < el.name && el.name <= u64(len(cx.src)) && el.hi <= u64(len(cx.src)) && markup_name_eq(string(cx.src[el.lo + 1 : el.name]), name, cx.spec.case_fold) {
				append(out, ..cx.src[el.lo:el.hi]) or_return
				return nil
			}
		}
	}

	content := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_markup_content(cx, val_h, base_node, &content) or_return
	void_el := cx.spec.is_void != nil && cx.spec.is_void(name)
	if len(content) > 0 && void_el {
		return edit.refuse(.Void_Content, "void element cannot hold content")
	}
	has_foot_override := false
	has_foot := false
	if vn != nil {
		for f in vn.facts {
			if f.kind == .Comment_Foot {
				has_foot_override = true
				if !f.deleted && len(f.values) > 0 {
					if void_el {
						return edit.refuse(.Fact_No_Place, "void element cannot hold a foot comment")
					}
					has_foot = true
				}
			}
		}
	}
	has_base_foot := false
	if !has_foot_override && bv != tape.NO_NODE && uint(bv) < uint(len(cx.doc.nodes)) && !void_el {
		for bf in tape.facts_of(cx.doc, bv) {
			if bf.kind == .Comment_Foot {
				has_base_foot = true
				has_foot = true
				break
			}
		}
	}
	spell_node_markup_comments(cx, vn, .Comment, out) or_return
	append(out, '<') or_return
	append(out, name) or_return
	// Preserve non-overridden base attributes from `bv` before emitting added/overridden attributes on `vn`.
	if bv != tape.NO_NODE && uint(bv) < uint(len(cx.doc.nodes)) {
		for bf in tape.facts_of(cx.doc, bv) {
			if bf.kind != .Attribute {
				continue
			}
			kt, vt := tape.attribute(cx.doc, bf)
			an_tmp := edit.decode_token_text_tmp(cx.doc, kt, cx.allocator) or_return
			overridden := false
			if vn != nil {
				for f in vn.facts {
					if f.kind == .Attribute && markup_name_eq(f.attr, an_tmp.text, cx.spec.case_fold) {
						overridden = true
						break
					}
				}
			}
			if overridden {
				continue
			}
			if .Decodes not_in bf.marks && .Name_Decodes not_in bf.marks {
				append(out, ' ') or_return
				append(out, ..tape.span_bytes(cx.doc, bf.lo, bf.n)) or_return
				continue
			}
			av_tmp := edit.decode_token_text_tmp(cx.doc, vt, cx.allocator) or_return
			append_markup_attr(cx, an_tmp.text, av_tmp.text, out) or_return
		}
	}
	if vn != nil {
		for f in vn.facts {
			if f.kind == .Attribute && !f.deleted && len(f.values) > 0 {
				attr_name := f.attr
				if cx.spec.case_fold && bv != tape.NO_NODE {
					for bf in tape.facts_of(cx.doc, bv) {
						if bf.kind != .Attribute {
							continue
						}
						kt, _ := tape.attribute(cx.doc, bf)
						raw_attr := string(tape.span_bytes(cx.doc, kt.lo, kt.n))
						if markup_name_eq(raw_attr, f.attr, true) {
							attr_name = raw_attr
							break
						}
					}
				}
				append_markup_attr(cx, attr_name, f.values[0], out) or_return
			}
		}
	}
	if len(content) == 0 && !has_foot && (void_el || cx.spec.self_closing) {
		append(out, "/>" if cx.spec.self_closing else ">") or_return
	} else {
		append(out, '>') or_return
		append(out, ..content[:]) or_return
		if has_foot_override {
			spell_node_markup_comments(cx, vn, .Comment_Foot, out) or_return
		} else if has_base_foot {
			for bf in tape.facts_of(cx.doc, bv) {
				if bf.kind == .Comment_Foot {
					append(out, ..tape.span_bytes(cx.doc, bf.lo, bf.n)) or_return
				}
			}
		}
		append_markup_close_tag(out, name) or_return
	}
	return spell_node_markup_comments(cx, vn, .Comment_Inline, out)
}

@(private = "file")
spell_markup_element :: proc(cx: ^Markup_Cx, name: string, val_h: edit.Handle, out: ^[dynamic]u8) -> edit.Error {
	if !cx.spec.is_name(transmute([]u8)name) {
		return edit.refuse(.Bad_Name, "invalid markup element name")
	}
	if edit.node_kind(cx.ov, val_h) == .Array {
		elems := edit.effective_elements(cx.ov, val_h, cx.allocator) or_return
		if len(elems) == 0 {
			return edit.refuse(.Empty_Markup_Array, "markup element cannot be replaced by an empty array")
		}
		for e in elems {
			k := edit.node_kind(cx.ov, e.handle) if e.handle != edit.NO_HANDLE else (cx.doc.nodes[e.base].kind if e.base != tape.NO_NODE && u64(e.base) < u64(len(cx.doc.nodes)) else .Null)
			if k == .Array {
				return edit.refuse(.Nested_Markup_Array, "markup does not support nested arrays")
			}
			spell_markup_element_one(cx, name, e.handle, e.base, out) or_return
		}
		return nil
	}
	return spell_markup_element_one(cx, name, val_h, tape.NO_NODE, out)
}

@(private = "file")
emit_markup_facts :: proc(cx: ^Markup_Cx, n: ^edit.Edit_Node) -> edit.Error {
	if n.base == tape.NO_NODE {
		return nil
	}
	v := n.base
	if is_text_run(cx.doc, v) {
		for f in n.facts {
			if !f.deleted {
				return edit.refuse(.Fact_No_Place, "cannot attach fact to #text run", v)
			}
		}
		return nil
	}
	el := cx.spec.element(cx.doc, v)
	return emit_markup_facts_for(cx, v, el, n, skip_foot = false)
}

@(private = "file")
emit_markup_facts_for :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, n: ^edit.Edit_Node, skip_foot: bool) -> edit.Error {
	for f in n.facts {
		#partial switch f.kind {
		case .Attribute:
			if v == tape.ROOT {
				return edit.refuse(.Fact_No_Place, "document root has no attributes (target the root element instead)", v)
			}
			emit_markup_attribute_fact(cx, v, el, f) or_return
		case .Comment, .Comment_Inline:
			emit_markup_comment_fact(cx, v, el, f) or_return
		case .Comment_Foot:
			if !skip_foot {
				emit_markup_comment_fact(cx, v, el, f) or_return
			}
		case:
			if !f.deleted {
				cx.dropped += {f.kind}
			}
		}
	}
	return nil
}

@(private = "file")
unquoted_attr_needs_quotes :: proc "contextless" (val: string) -> bool {
	if len(val) == 0 {
		return true
	}
	for c in transmute([]u8)val {
		switch c {
		case ' ', '\t', '\n', '\r', '\f', '"', '\'', '=', '<', '>', '`':
			return true
		}
	}
	return false
}

@(private = "file")
emit_markup_attribute_fact :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, f: edit.Fact_Override) -> edit.Error {
	if len(f.attr) == 0 || !cx.spec.is_name(transmute([]u8)f.attr) {
		return edit.refuse(.Bad_Name, "invalid markup attribute name", v, el.lo)
	}
	found_fact: tape.Fact
	has_existing := false
	for bf in tape.facts_of(cx.doc, v) {
		if bf.kind != .Attribute || bf.lo < el.lo || bf.lo >= el.open {
			continue
		}
		kt, _ := tape.attribute(cx.doc, bf)
		if markup_name_eq(string(tape.span_bytes(cx.doc, kt.lo, kt.n)), f.attr, cx.spec.case_fold) {
			found_fact, has_existing = bf, true
			break
		}
	}
	if f.deleted || len(f.values) == 0 {
		if !has_existing {
			return nil
		}
		lo := found_fact.lo
		for lo > el.name && kernel.is_markup_ws(cx.src[lo - 1]) {
			lo -= 1
		}
		edit.push_splice(cx.splices, lo, found_fact.lo + u64(found_fact.n), base_node = v, full_rewalk = true) or_return
		return nil
	}
	if has_existing {
		_, vt := tape.attribute(cx.doc, found_fact)
		fact_end := found_fact.lo + u64(found_fact.n)
		has_quotes := vt.lo > found_fact.lo &&
			vt.lo + u64(vt.n) < fact_end &&
			(cx.src[vt.lo - 1] == '"' || cx.src[vt.lo - 1] == '\'') &&
			cx.src[vt.lo + u64(vt.n)] == cx.src[vt.lo - 1]
		buf := make([dynamic]u8, 0, len(f.values[0]) + 6, cx.allocator) or_return
		if has_quotes {
			quote := cx.src[vt.lo - 1]
			cx.spec.spell_attr_val(cx.spec.data, f.values[0], quote, &buf) or_return
			edit.push_splice(cx.splices, vt.lo, vt.lo + u64(vt.n), buf[:], v, full_rewalk = true) or_return
			return nil
		}
		has_eq := kernel.index_byte(cx.src[found_fact.lo + u64(found_fact.spelling):vt.lo], '=') >= 0
		if !has_eq {
			if len(f.values[0]) == 0 {
				return nil
			}
			append(&buf, `="`) or_return
			cx.spec.spell_attr_val(cx.spec.data, f.values[0], '"', &buf) or_return
			append(&buf, '"') or_return
			edit.push_splice(cx.splices, vt.lo, vt.lo, buf[:], v, full_rewalk = true) or_return
			return nil
		}
		if unquoted_attr_needs_quotes(f.values[0]) {
			append(&buf, '"') or_return
			cx.spec.spell_attr_val(cx.spec.data, f.values[0], '"', &buf) or_return
			append(&buf, '"') or_return
		} else {
			cx.spec.spell_attr_val(cx.spec.data, f.values[0], '"', &buf) or_return
		}
		edit.push_splice(cx.splices, vt.lo, vt.lo + u64(vt.n), buf[:], v, full_rewalk = true) or_return
		return nil
	}
	ins_at: u64
	if el.empty {
		ins_at = el.open
	} else if el.open > 0 {
		ins_at = el.open - 1
		if ins_at > el.name && cx.src[ins_at - 1] == '/' {
			ins_at -= 1
		}
	} else {
		return edit.refuse(.Bad_Handle, "cannot insert attribute on degenerate markup element", v, el.lo)
	}
	buf := make([dynamic]u8, 0, len(f.attr) + len(f.values[0]) + 6, cx.allocator) or_return
	append_markup_attr(cx, f.attr, f.values[0], &buf, v, el.lo) or_return
	edit.push_splice(cx.splices, ins_at, ins_at, buf[:], v, full_rewalk = true) or_return
	return nil
}

@(private = "file")
emit_markup_comment_fact :: proc(cx: ^Markup_Cx, v: tape.Node_Index, el: Element, f: edit.Fact_Override) -> edit.Error {
	existing := edit.collect_base_facts(cx.doc, v, f.kind, cx.allocator) or_return
	if f.deleted || len(f.values) == 0 {
		for bf in existing {
			edit.push_splice(cx.splices, bf.lo, bf.lo + u64(bf.n), base_node = v, full_rewalk = true) or_return
		}
		return nil
	}
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_markup_comment_runs(cx, f, &buf, v, el.lo) or_return
	if len(existing) > 0 {
		// Replace the first comment and delete the remaining ones individually so intervening PIs/DOCTYPE stay intact.
		edit.push_splice(cx.splices, existing[0].lo, existing[0].lo + u64(existing[0].n), buf[:], v, full_rewalk = true) or_return
		for bf in existing[1:] {
			edit.push_splice(cx.splices, bf.lo, bf.lo + u64(bf.n), base_node = v, full_rewalk = true) or_return
		}
		return nil
	}
	ins_at: u64
	#partial switch f.kind {
	case .Comment:
		ins_at = el.lo
	case .Comment_Inline:
		ins_at = el.hi
	case .Comment_Foot:
		if v == tape.ROOT {
			ins_at = el.hi
		} else {
			if el.empty {
				return edit.refuse(.Fact_No_Place, "self-closing markup element cannot hold a foot comment", v, el.lo)
			}
			ins_at = el.close
		}
	}
	edit.push_splice(cx.splices, ins_at, ins_at, buf[:], v, full_rewalk = true) or_return
	return nil
}

@(private = "file")
spell_markup_slot_inserts :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, slot_ins: []int, sep: string, sep_before: bool) -> (out: []u8, err: edit.Error) {
	b := make([dynamic]u8, 0, 64, cx.allocator) or_return
	for ins_i in slot_ins {
		ins := d.inserted_members[ins_i]
		use_sep := ins.key != tape.TEXT_KEY && len(sep) > 0
		if use_sep && sep_before {
			append(&b, sep) or_return
		}
		spell_markup_insert(cx, base_c, ins, &b) or_return
		if use_sep && !sep_before {
			append(&b, sep) or_return
		}
	}
	return b[:], nil
}

@(private = "file")
emit_markup_container_delta :: proc(cx: ^Markup_Cx, h: edit.Handle, n: ^edit.Edit_Node, stack: ^[dynamic]edit.Handle) -> edit.Error {
	d := n.delta
	if d == nil || n.base == tape.NO_NODE {
		return nil
	}
	if n.base_ref != tape.NO_NODE {
		return emit_markup_replace(cx, h, n)
	}
	base_c := n.base
	items := make([dynamic]Child_Item, 0, 8, cx.allocator) or_return
	c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, base_c, cx.allocator)
	if cerr != nil {
		return cerr
	}
	has_text := false
	if p == .Found {
		for {
			kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c, .Group)
			if np != .Found {
				break
			}
			is_txt := is_text_run(cx.doc, vn)
			if is_txt {
				has_text = true
			}
			name := tape.TEXT_KEY if is_txt else string(tape.span_bytes(cx.doc, cx.doc.nodes[kn].lo, cx.doc.nodes[kn].n))
			lead, lo, hi := markup_extent(cx, vn)
			head_lo, inline_hi := edit.base_item_comment_bounds(cx.doc, vn, lo, hi)
			is_del, ren_to, is_ren := markup_delta_status(d, name, cx.spec.case_fold)
			append(&items, Child_Item{
				kn        = kn,
				vn        = vn,
				name      = name,
				ren_to    = ren_to,
				lead      = lead,
				lo        = lo,
				hi        = hi,
				head_lo   = head_lo,
				inline_hi = inline_hi,
				deleted   = is_del,
				renamed   = is_ren,
				is_text   = is_txt,
			}) or_return
		}
	}

	// Mark duplicate elements collapsed by array replacement before validating reorders or emitting renames.
	array_groups := make([dynamic]Markup_Array_Group, 0, 2, cx.allocator) or_return
	array_replaced := make([dynamic]string, 0, 2, cx.allocator) or_return
	pending_children := make([dynamic]edit.Handle, 0, 4, cx.allocator) or_return
	for &it in items {
		if it.deleted {
			continue
		}
		if !it.is_text && len(d.order) == 0 && !it.renamed {
			if markup_array_group_append(array_groups[:], it.name, it.vn, cx.spec.case_fold) or_return {
				continue
			}
		}
		if !it.is_text && markup_contains_name(array_replaced[:], it.name, cx.spec.case_fold) {
			it.deleted = true
			continue
		}
		if ch, cn, ed := edit.find_edited_child(cx.ov, it.vn); ed {
			if cn.state == .Replaced && cn.val.kind == .Array && !it.is_text {
				if len(d.order) == 0 && !it.renamed {
					markup_array_group_add(&array_groups, it.name, it.vn, ch, cn, cx.allocator) or_return
					continue
				}
				append(&array_replaced, it.name) or_return
			}
			append(&pending_children, ch) or_return
		}
	}

	if len(d.order) > 0 {
		deleted_flags := edit.make_deleted_flags(items[:], cx.allocator) or_return
		edit.validate_order(d.order[:], deleted_flags, len(d.inserted_members), cx.allocator) or_return
		if has_text {
			if !cx.opts.reflow {
				return edit.refuse(.Layout_Reflow_Needed, "cannot reorder markup element containing #text runs", base_c, cx.spec.element(cx.doc, base_c).lo)
			}
			return emit_markup_reflow(cx, h, n, base_c)
		}
	}

	for &it in items {
		if !it.deleted && it.renamed {
			if it.is_text || !cx.spec.is_name(transmute([]u8)it.ren_to) {
				return edit.refuse(.Bad_Name, "cannot rename #text or use invalid markup name", it.kn)
			}
			el := cx.spec.element(cx.doc, it.vn)
			ren_bytes := transmute([]u8)it.ren_to
			edit.push_splice(cx.splices, el.lo + 1, el.name, ren_bytes, base_c, full_rewalk = true) or_return
			if el.end_tag {
				edit.push_splice(cx.splices, el.close + 2, el.close + 1 + el.name - el.lo, ren_bytes, base_c, full_rewalk = true) or_return
			}
		}
	}
	for g in array_groups {
		emit_markup_array_group(cx, base_c, g.occ[:], g.first_h, g.first_n, stack) or_return
	}
	for ch in pending_children {
		append(stack, ch) or_return
	}

	if len(d.order) > 0 {
		if emitted := emit_markup_reorder(cx, base_c, d, items[:]) or_return; emitted {
			return nil
		}
	}
	return emit_markup_slot_edits(cx, base_c, d, items[:])
}

@(private = "file")
emit_markup_reorder :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, items: []Child_Item) -> (emitted: bool, err: edit.Error) {
	places := make([dynamic]int, 0, len(items), cx.allocator) or_return
	for it, i in items {
		if !it.deleted {
			append(&places, i) or_return
		}
	}
	if len(places) == 0 {
		return false, nil
	}
	last := items[places[len(places) - 1]]
	sep := string(cx.src[last.lead:last.lo])
	moves := make([dynamic]edit.Move, 0, len(d.order) * 2, cx.allocator) or_return
	for raw, pos in d.order {
		k := int(raw)
		if pos > 0 {
			if pos < len(places) {
				append(&moves, edit.Move{lo = items[places[pos - 1]].inline_hi, hi = items[places[pos]].head_lo}) or_return
			} else if len(sep) > 0 {
				edit.push_move_str(&moves, sep, cx.allocator) or_return
			}
		}
		if k < len(items) {
			append(&moves, edit.Move{lo = items[k].head_lo, hi = items[k].inline_hi}) or_return
		} else {
			ins := d.inserted_members[k - len(items)]
			b := make([dynamic]u8, 0, 64, cx.allocator) or_return
			spell_markup_element(cx, ins.key, ins.value, &b) or_return
			append(&moves, edit.Move{text = b[:], written = true}) or_return
		}
	}
	edit.push_splice(cx.splices, items[places[0]].head_lo, last.inline_hi, base_node = base_c, full_rewalk = true, moves = moves[:]) or_return
	return true, nil
}

@(private = "file")
emit_markup_slot_edits :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, d: ^edit.Container_Delta, items: []Child_Item) -> edit.Error {
	parent_el := cx.spec.element(cx.doc, base_c)
	slots := make([][dynamic]int, len(items) + 1, cx.allocator) or_return
	for ins, i in d.inserted_members {
		slot := ins.at if (ins.at >= 0 && ins.at < len(items)) else len(items)
		if slots[slot].allocator.procedure == nil {
			slots[slot] = make([dynamic]int, 0, 2, cx.allocator) or_return
		}
		append(&slots[slot], i) or_return
	}

	sep := string(cx.src[items[len(items) - 1].lead:items[len(items) - 1].lo]) if len(items) > 0 else ""
	surviving := 0
	for it, k in items {
		slot_ins := slots[k]
		if it.deleted {
			txt: []u8
			if len(slot_ins) > 0 {
				txt = spell_markup_slot_inserts(cx, base_c, d, slot_ins[:], string(cx.src[it.lead:it.lo]), true) or_return
			}
			edit.push_splice(cx.splices, it.lead, it.hi, txt, base_c, full_rewalk = true) or_return
		} else {
			surviving += 1
			if len(slot_ins) > 0 {
				txt := spell_markup_slot_inserts(cx, base_c, d, slot_ins[:], sep, false) or_return
				edit.push_splice(cx.splices, it.lo, it.lo, txt, base_c, full_rewalk = true) or_return
			}
		}
	}

	if surviving == 0 && len(d.inserted_members) == 0 && base_c != tape.ROOT && len(items) > 0 {
		last_hi := items[len(items) - 1].hi
		if last_hi < parent_el.close {
			all_ws := true
			for q := last_hi; q < parent_el.close; q += 1 {
				if !kernel.is_markup_ws(cx.src[q]) {
					all_ws = false
					break
				}
			}
			if all_ws {
				edit.push_splice(cx.splices, last_hi, parent_el.close, base_node = base_c, full_rewalk = true) or_return
			}
		}
	}

	if tail_ins := slots[len(items)]; len(tail_ins) > 0 {
		pos := items[len(items) - 1].hi if len(items) > 0 else parent_el.close
		txt := spell_markup_slot_inserts(cx, base_c, d, tail_ins[:], sep if len(items) > 0 else "", true) or_return
		edit.push_splice(cx.splices, pos, pos, txt, base_c, full_rewalk = true) or_return
	}
	return nil
}

@(private = "file")
spell_markup_insert :: proc(cx: ^Markup_Cx, base_c: tape.Node_Index, ins: edit.Member_Insert, out: ^[dynamic]u8) -> edit.Error {
	if ins.key == tape.TEXT_KEY {
		if edit.node_kind(cx.ov, ins.value) == .Array || edit.node_kind(cx.ov, ins.value) == .Object {
			return edit.refuse(.Text_Markup, "cannot insert element or array as #text", base_c)
		}
		return cx.spec.spell_content(cx.spec.data, cx.ov, ins.value, tape.NO_NODE, out)
	}
	return spell_markup_element(cx, ins.key, ins.value, out)
}

@(private = "file")
emit_markup_reflow :: proc(cx: ^Markup_Cx, h: edit.Handle, n: ^edit.Edit_Node, base_c: tape.Node_Index) -> edit.Error {
	el := cx.spec.element(cx.doc, base_c)
	edit.drop_splices_in_range(cx.splices, el.open, el.close)
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_markup_content(cx, h, tape.NO_NODE, &buf) or_return
	if has_fact_override_kind(n, .Comment_Foot) {
		spell_node_markup_comments(cx, n, .Comment_Foot, &buf) or_return
	} else {
		has_foot_del := false
		for f in n.facts {
			if f.kind == .Comment_Foot && f.deleted {
				has_foot_del = true
				break
			}
		}
		if !has_foot_del {
			for bf in tape.facts_of(cx.doc, base_c) {
				if bf.kind == .Comment_Foot {
					append(&buf, ..tape.span_bytes(cx.doc, bf.lo, bf.n)) or_return
				}
			}
		}
	}
	edit.push_splice(cx.splices, el.open, el.close, buf[:], base_c, full_rewalk = true, rewritten = true) or_return
	return nil
}
