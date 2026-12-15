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
	// When true, moving a `Base_Ref` element hoists inherited `xmlns` / `xmlns:prefix` bindings (XML).
	hoist_xmlns:    bool,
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

@(private)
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

@(require_results)
commit :: proc(ov: ^edit.Overlay, spec: ^Compose_Spec, opts := edit.Options{}, allocator := context.allocator) -> (edit.Commit_Result, edit.Error) {
	if spec == nil { return {}, edit.refuse(.Bad_Handle, "commit requires a spec") }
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
		struct_emit   = edit.make_struct_emit(Markup_Cx, compose_markup_walk),
		frag_check    = markup_frag_check,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

// Fast path invoked by `edit.run_text_commit` only when `!ov.has_structural`, which guarantees every
// replaced node is a non-root scalar `.Value` leaf with no fact overrides or container deltas.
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

@(private = "file", require_results)
is_simple_markup_text :: proc "contextless" (frag: []u8) -> bool {
	for b in frag {
		if b >= 0x80 || b == '<' || b == '&' || b == ']' || b == '>' || (b < 0x20 && b != '\t' && b != '\n' && b != '\r') {
			return false
		}
	}
	return true
}

@(private = "file")
markup_frag_check :: proc(_: rawptr, out: []u8, recs: []edit.Splice_Record, _: runtime.Allocator) -> (bool, edit.Error) {
	for rec in recs {
		if !is_simple_markup_text(out[rec.dst_lo:rec.dst_hi]) { return true, nil }
	}
	return false, nil
}

@(private = "file")
compose_markup_walk :: proc(cx: ^Markup_Cx, root: edit.Handle) -> edit.Error {
	stack := make([dynamic]edit.Handle, 0, 32, cx.allocator) or_return
	append(&stack, root) or_return
	for len(stack) > 0 {
		h := pop(&stack)
		n, ok := edit.get_node(cx.ov, h)
		if !ok || !n.has_edits { continue }
		if n.state == .Replaced || (n.base != tape.NO_NODE && n.base_ref != tape.NO_NODE) {
			emit_markup_replace(cx, h, n) or_return
			continue
		}
		if len(n.facts) > 0 { emit_markup_facts(cx, n) or_return }
		if n.state == .Container_Delta {
			emit_markup_container_delta(cx, h, n, &stack) or_return
			continue
		}
		if n.base != tape.NO_NODE && cx.doc.nodes[n.base].kind == .Object {
			c, p, cerr := tape.children(tape.Reader{doc = cx.doc}, n.base, cx.allocator)
			if cerr != nil { return cerr }
			if p == .Found {
				groups := make([dynamic]Markup_Array_Group, 0, 2, cx.allocator) or_return
				for {
					kn, vn, np := tape.next_child(tape.Reader{doc = cx.doc}, &c, .Group)
					if np != .Found { break }
					is_txt := is_text_run(cx.doc, vn)
					ename := tape.TEXT_KEY if is_txt else string(tape.span_bytes(cx.doc, cx.doc.nodes[kn].lo, cx.doc.nodes[kn].n))
					if !is_txt && (markup_array_group_append(groups[:], ename, vn, cx.spec.case_fold) or_return) {
						continue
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

@(private, require_results)
markup_name_eq :: proc "contextless" (a, b: string, case_fold: bool) -> bool {
	if !case_fold { return a == b }
	if len(a) != len(b) { return false }
	ab, bb := transmute([]u8)a, transmute([]u8)b
	for i in 0 ..< len(ab) {
		ca, cb := ab[i], bb[i]
		if ca >= 'A' && ca <= 'Z' { ca |= 0x20 }
		if cb >= 'A' && cb <= 'Z' { cb |= 0x20 }
		if ca != cb { return false }
	}
	return true
}

@(private, require_results)
markup_contains_name :: proc "contextless" (names: []string, want: string, case_fold: bool) -> bool {
	for s in names {
		if markup_name_eq(s, want, case_fold) { return true }
	}
	return false
}

@(private, require_results)
markup_delta_status :: proc "contextless" (d: ^edit.Container_Delta, name: string, case_fold: bool) -> (deleted: bool, renamed_to: string, renamed: bool) {
	if d == nil { return false, "", false }
	if !case_fold { return edit.base_delta_status(d, name, 0, true) }
	for dk in d.deleted_keys {
		if markup_name_eq(dk, name, true) { return true, "", false }
	}
	for r in d.renamed_members {
		if markup_name_eq(r.old_key, name, true) { return false, r.new_key, true }
	}
	return false, "", false
}

@(private, require_results)
is_text_run :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> bool {
	return v > 0 && u64(v) < u64(len(doc.nodes)) && tape.is_text_key(doc.nodes[v - 1])
}

@(private, require_results)
element_tag_name :: proc "contextless" (cx: ^Markup_Cx, v: tape.Node_Index, el: Element) -> (string, edit.Error) {
	if el.name <= el.lo + 1 || el.name > u64(len(cx.src)) {
		return "", edit.refuse(.Bad_Handle, "cannot locate markup element tag name", v, el.lo)
	}
	return string(cx.src[el.lo + 1 : el.name]), nil
}

@(private, require_results)
effective_kind :: proc "contextless" (cx: ^Markup_Cx, h: edit.Handle, bv: tape.Node_Index) -> tape.Kind {
	if h != edit.NO_HANDLE { return edit.node_kind(cx.ov, h) }
	if bv != tape.NO_NODE && u64(bv) < u64(len(cx.doc.nodes)) { return cx.doc.nodes[bv].kind }
	return .Null
}

@(private, require_results)
fact_override_state :: proc "contextless" (n: ^edit.Edit_Node, kind: tape.Fact_Kind) -> (present, active: bool) {
	if n == nil { return false, false }
	for f in n.facts {
		if f.kind == kind {
			present = true
			if !f.deleted && len(f.values) > 0 { active = true }
		}
	}
	return present, active
}

@(private, require_results)
has_base_fact :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index, kind: tape.Fact_Kind) -> bool {
	for bf in tape.facts_of(doc, v) {
		if bf.kind == kind { return true }
	}
	return false
}

@(private)
append_base_facts :: proc(doc: ^tape.Document, v: tape.Node_Index, kind: tape.Fact_Kind, out: ^[dynamic]u8) -> runtime.Allocator_Error {
	for bf in tape.facts_of(doc, v) {
		if bf.kind == kind { append(out, ..tape.span_bytes(doc, bf.lo, bf.n)) or_return }
	}
	return nil
}

@(private, require_results)
markup_extent :: proc(cx: ^Markup_Cx, v: tape.Node_Index) -> (lead, lo, hi: u64) {
	if is_text_run(cx.doc, v) {
		n := cx.doc.nodes[v]
		return n.lo, n.lo, n.lo + u64(n.n)
	}
	el := cx.spec.element(cx.doc, v)
	// Backtrack inter-tag whitespace only when preceded by `>` so `#text` trailing spaces are not swallowed.
	lead = el.lo
	for lead > 0 && kernel.is_markup_ws(cx.src[lead - 1]) { lead -= 1 }
	if lead == 0 || cx.src[lead - 1] != '>' { lead = el.lo }
	return lead, el.lo, el.hi
}

@(private)
append_markup_close_tag :: proc(out: ^[dynamic]u8, name: string) -> runtime.Allocator_Error {
	append(out, "</") or_return
	append(out, name) or_return
	append(out, '>') or_return
	return nil
}

@(private)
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
