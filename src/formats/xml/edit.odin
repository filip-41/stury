package xml

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving XML editing over `edit.Overlay`, reusing `xml.write` (exact `\r`/`\t`/`\n` escaping,
// XML 1.0 nonchar validation, iterative child + attribute spelling) and `walk_fragment` incremental splicing.

Overlay :: edit.Overlay
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, ID) or_return
	mspec := markup.Compose_Spec {
		target         = as(resolved),
		self_closing   = true,
		hoist_xmlns    = true,
		element        = xml_element_of,
		is_name        = xml_is_name_bytes,
		is_void        = nil,
		comment_valid  = xml_comment_valid_cb,
		spell_content  = xml_spell_content,
		spell_attr_val = xml_spell_attr_val,
		validate       = nil,
		data           = nil,
	}
	sync_state: edit.Base_Ref_Attr_Sync
	edit.sync_base_ref_attrs(&sync_state, ov, false, allocator) or_return
	cerr: Edit_Error
	res, cerr = markup.commit(ov, &mspec, opts, allocator)
	edit.restore_base_ref_attrs(ov, &sync_state)
	if cerr != nil {
		if opts.reflow {
			if ref, is_ref := cerr.(edit.Refusal); is_ref && ref.kind == .Layout_Reflow_Needed {
				return xml_commit_reflow(ov, resolved, opts, allocator)
			}
		}
		return {}, cerr
	}
	tree_mismatch, rerr := xml_reread_verify(ov, resolved, res.bytes, opts, allocator)
	if rerr != nil {
		edit.destroy_commit_result(&res)
		if opts.reflow && tree_mismatch {
			return xml_commit_reflow(ov, resolved, opts, allocator)
		}
		return {}, rerr
	}
	return res, nil
}

// Full-document XML reflow fallback when `opts.reflow == true` and surgical splicing cannot preserve
// structural equivalence (e.g. complex mixed-content or repeated-element reorders).
@(private = "file")
xml_commit_reflow :: proc(ov: ^Overlay, spec: Spec, opts: Edit_Options, allocator: runtime.Allocator) -> (res: Commit_Result, err: Edit_Error) {
	if ov == nil || ov.base == nil {
		return {}, edit.refuse(.No_Document, "overlay has no document")
	}
	root_h := edit.ensure_root(ov) or_return
	if edit.node_kind(ov, root_h) != .Object {
		return {}, edit.refuse(.Root_Shape, "markup document root must have exactly one root element", tape.ROOT)
	}
	tmp_doc := edit.materialize_subtree(ov, root_h, tape.ROOT, {
		flags         = {.Attributes, .Include_Root_Comments, .Include_Root_Foot},
		target_format = as(spec),
	}, allocator) or_return
	defer tape.destroy_document(&tmp_doc)

	for nd in tmp_doc.nodes {
		if nd.role == .Key {
			kname := tape.span_bytes(&tmp_doc, nd.lo, nd.n)
			if string(kname) != tape.TEXT_KEY && !xml_is_name_bytes(kname) {
				return {}, edit.refuse(.Bad_Name, "invalid XML element name")
			}
		}
	}
	for f in tmp_doc.facts {
		if f.kind == .Attribute {
			kt, _ := tape.attribute(&tmp_doc, f)
			if !xml_is_name_bytes(tape.span_bytes(&tmp_doc, kt.lo, kt.n)) {
				return {}, edit.refuse(.Bad_Name, "invalid XML attribute name")
			}
		}
	}
	encoded, dropped, werr := write_materialized(&tmp_doc, allocator)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in XML", "XML write failed")
	}
	if _, rerr := xml_reread_verify(ov, spec, encoded, opts, allocator); rerr != nil {
		delete(encoded, allocator)
		return {}, rerr
	}
	splices, serr := make([]edit.Splice_Record, 1, allocator)
	if serr != nil {
		delete(encoded, allocator)
		return {}, serr
	}
	rewritten, rarr_err := make([]edit.Byte_Range, 1, allocator)
	if rarr_err != nil {
		delete(encoded, allocator)
		delete(splices, allocator)
		return {}, rarr_err
	}
	splices[0] = {
		base_node   = tape.ROOT,
		src_lo      = 0,
		src_hi      = u64(len(ov.base.src)),
		dst_lo      = 0,
		dst_hi      = u64(len(encoded)),
		full_rewalk = true,
	}
	rewritten[0] = {lo = 0, hi = u64(len(encoded))}
	return Commit_Result{
		bytes     = encoded,
		dropped   = dropped,
		rewritten = rewritten,
		splices   = splices,
		allocator = allocator,
	}, nil
}

commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (
	doc: tape.Document,
	res: Commit_Result,
	err: Edit_Error,
) {
	resolved := edit.resolve_spec(ov, spec, opts, ID) or_return
	res = commit(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, custom_walker = xml_walk_fragment_cb) or_return
	return doc, res, nil
}

// Walks `src[range.lo:range.hi]` (element content) inside a `<_>...</_>` wrapper, rebases
// node, fact, and count offsets via `shift_fragment_tape`, and preserves the enclosing element's `Node.lo`
// when replacing an `.Object` container's children.
@(private = "file")
walk_fragment :: proc(
	src: []u8,
	range: edit.Byte_Range,
	ctx: edit.Fragment_Context,
	allocator := context.allocator,
) -> (
	ft: edit.Fragment_Tape,
	err: tape.Error,
) {
	b := edit.fragment_budget(ctx, range.lo, 2) or_return
	// If the edited bytes declare a namespace (`xmlns`), fall back so `Markup_Ext.scopes` updates.
	sub := src[range.lo:range.hi]
	if len(sub) >= 5 {
		for i := 0; i + 5 <= len(sub); i += 1 {
			if sub[i] == 'x' && string(sub[i : i + 5]) == "xmlns" {
				full := build(src, .Xml, {budget = ctx.budget}, allocator) or_return
				return edit.Fragment_Tape{full_doc = full, allocator = allocator}, nil
			}
		}
	}
	// Wrap `sub` in `<_>...</_>` (3-byte prefix `<_>`, 4-byte suffix `</_>`).
	buf, aerr := make([]u8, 3 + len(sub) + 4, allocator)
	if aerr != nil {
		return {}, aerr
	}
	defer delete(buf, allocator)
	copy(buf[:3], "<_>")
	copy(buf[3 : 3 + len(sub)], sub)
	copy(buf[3 + len(sub):], "</_>")

	d := build(buf, .Xml, {budget = b}, allocator) or_return
	// `d.nodes`: `[0]=doc Object, [1]=Key("_"), [2..]=value of <_>`.
	ft, aerr = edit.shift_fragment_tape(&d, range.lo, 2, 3, allocator)
	if aerr != nil {
		return {}, aerr
	}
	// When `<_>` parsed as an `.Object` (element with child elements), its `nodes[0].lo` points to the wrapper `<_>`
	// at offset 0; restore the original element's start tag `lo` from `ctx.base`.
	if len(ft.nodes) > 0 && ft.nodes[0].kind == .Object && ctx.base != nil && int(ctx.base_node) < len(ctx.base.nodes) {
		el := xml_element_of(ctx.base, ctx.base_node)
		ft.nodes[0].lo = el.lo
	}
	return ft, nil
}

@(private = "file")
xml_walk_fragment_cb :: proc(_: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
	return walk_fragment(src, range, ctx, allocator)
}

// Allows full XML 1.0 Names including QNames with `:` (`xmlns:ns`, `xml:lang`, `ns:tag`) via `xml.name_end`.
@(private = "file")
xml_is_name_bytes :: proc "contextless" (name: []u8) -> bool {
	if len(name) == 0 {
		return false
	}
	p := raw_data(name)
	end := intrinsics.ptr_offset(p, len(name))
	q, fault := name_end(p, end)
	return fault == .None && q == end
}

// Locates element tag offsets `(lo, name, open, close, hi, empty, end_tag)` for XML node `v`.
@(private = "file")
xml_element_of :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> (e: markup.Element) {
	v := v
	if v == tape.ROOT {
		if len(doc.nodes) > 2 {
			v = 2
		} else {
			return {}
		}
	}
	src := doc.src
	n := doc.nodes[v]
	if n.kind == .Object {
		e.lo = n.lo
		e.hi, _ = close_end(doc, v)
		quote: u8
		for e.open = e.lo + 1; e.open < u64(len(src)) && (quote != 0 || src[e.open] != '>'); e.open += 1 {
			if quote == 0 && (src[e.open] == '"' || src[e.open] == '\'') {
				quote = src[e.open]
			} else if src[e.open] == quote {
				quote = 0
			}
		}
		if e.open < u64(len(src)) {
			e.open += 1
		}
		e.close = e.hi
		for e.close > e.open {
			e.close -= 1
			if src[e.close] == '<' {
				break
			}
		}
	} else {
		e.lo = n.lo
		for e.lo > 0 {
			e.lo -= 1
			if src[e.lo] == '<' {
				break
			}
		}
		e.empty = n.n == 0 && n.lo < u64(len(src)) && src[n.lo] == '/'
		e.open = n.lo
		e.close = n.lo + u64(n.n)
		e.hi = n.lo + 2 if e.empty else end_tag_end(src, e.close)
	}
	e.end_tag = !e.empty
	e.name = e.lo + 1
	for e.name < u64(len(src)) && !kernel.is_markup_ws(src[e.name]) && src[e.name] != '>' && src[e.name] != '/' {
		e.name += 1
	}
	return e
}

@(private = "file")
xml_spell_attr_val :: proc(_: rawptr, val: string, quote: u8, out: ^[dynamic]u8) -> edit.Error {
	alloc := out.allocator if out.allocator.procedure != nil else context.allocator
	wo: ops_write.Out
	ops_write.out_start(&wo, alloc, {}, len(val)) or_return
	if !put_xml_escaped(&wo, val, true, quote, false) {
		ops_write.out_drop(&wo)
		return edit.refuse(.Unspellable_Value, "XML 1.0 cannot encode control character, invalid UTF-8, or noncharacter")
	}
	text, werr := ops_write.out_finish(&wo)
	if werr != nil {
		return edit.convert_write_error(werr, Refused, "XML 1.0 cannot encode attribute value")
	}
	defer delete(text, alloc)
	append(out, ..text) or_return
	return nil
}

@(private = "file")
xml_comment_valid_cb :: proc(body: string, _: bool) -> bool {
	return comment_holds(transmute([]u8)body)
}

// Reuses `xml.write` via `edit.materialize_subtree` wrapped in `<_>...</_>` (stripping outer wrapper tags),
// handling `\r -> &#13;`, nonchar validation, child elements, attributes, `#text`, and arrays.
@(private = "file")
xml_spell_content :: proc(data: rawptr, ov: ^Overlay, h: edit.Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	_ = data
	if h == edit.NO_HANDLE && base_node == tape.NO_NODE {
		return nil
	}
	if h != edit.NO_HANDLE {
		if n, ok := edit.get_node(ov, h); ok && n.state == .Replaced && n.val.kind == .Raw {
			append(out, n.val.text) or_return
			return nil
		}
		if edit.node_kind(ov, h) == .Null {
			return nil
		}
	} else if u64(base_node) < u64(len(ov.base.nodes)) && ov.base.nodes[base_node].kind == .Null {
		return nil
	}
	alloc := out.allocator if out.allocator.procedure != nil else ov.allocator
	tmp_doc := edit.materialize_subtree(ov, h, base_node, {
		wrap_key      = "_",
		flags         = {.Attributes, .Skip_Root_Attributes},
		target_format = as(.Xml),
	}, alloc) or_return
	defer tape.destroy_document(&tmp_doc)

	// Validate element and attribute names inside `tmp_doc` (allows full XML 1.0 Names including QNames with `:`).
	for nd in tmp_doc.nodes {
		if nd.role == .Key {
			kname := tape.span_bytes(&tmp_doc, nd.lo, nd.n)
			if string(kname) != tape.TEXT_KEY && !xml_is_name_bytes(kname) {
				return edit.refuse(.Bad_Name, "invalid XML element name")
			}
		}
	}
	for f in tmp_doc.facts {
		if f.kind == .Attribute {
			kt, _ := tape.attribute(&tmp_doc, f)
			if !xml_is_name_bytes(tape.span_bytes(&tmp_doc, kt.lo, kt.n)) {
				return edit.refuse(.Bad_Name, "invalid XML attribute name")
			}
		}
	}

	encoded, _, werr := write_materialized(&tmp_doc, alloc)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in XML", "XML write failed")
	}
	defer delete(encoded, alloc)

	// `xml.write` emits `<_ .../>` (empty) or `<_ ...>CONTENT</_>`. Strip the synthetic outer `<_>` / `</_>` wrapper.
	if len(encoded) >= 4 && encoded[0] == '<' && encoded[1] == '_' {
		if encoded[len(encoded) - 2] == '/' && encoded[len(encoded) - 1] == '>' {
			return nil
		}
		if gt := kernel.index_byte(encoded[2:], '>'); gt >= 0 && len(encoded) >= gt + 7 && string(encoded[len(encoded) - 4:]) == "</_>" {
			append(out, ..encoded[gt + 3 : len(encoded) - 4]) or_return
			return nil
		}
	}
	return edit.refuse(.Invalid_Result, "failed to spell XML element content")
}
