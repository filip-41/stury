package html

import "base:runtime"
import "core:container/handle_map"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/codec/markup"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving HTML5 editing over `edit.Overlay` and `markup.commit`.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Value :: edit.Edit_Value
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

@(private = "file")
Edit_Build_Ctx :: struct { spec: Spec, opts: Options }

@(private = "file")
edit_build_opts :: proc "contextless" (base: ^tape.Document, ov: ^Overlay = nil, min_extra := 0) -> Options {
	opts: Options
	need := u64(min_extra) + 64
	if base != nil {
		if doc_inferred(base) { opts.format = Xml_Options{infer = true} }
		need += u64(len(base.nodes))
	}
	if ov != nil { need += u64(edit.overlay_node_count(ov)) }
	if need > tape.DEFAULT_DEPTH { opts.budget.depth = u32(min(need, u64(max(u32)))) }
	return opts
}

commit :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (res: Commit_Result, err: Edit_Error) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	if ov == nil || ov.base == nil { return {}, edit.refuse(.No_Document, "commit requires an initialized overlay") }
	eff_opts := opts
	eff_opts.target = as(resolved)

	pre_check_overlay(ov) or_return
	eb := Edit_Build_Ctx{spec = resolved, opts = edit_build_opts(ov.base, ov)}

	if ov.root != edit.NO_HANDLE {
		if rn, ok := edit.get_node(ov, ov.root); ok && rn.state == .Replaced && rn.val.kind == .Raw {
			return commit_raw_root(ov, rn, resolved, eb.opts, allocator)
		}
	}

	mspec := markup.Compose_Spec {
		target         = as(resolved),
		self_closing   = false,
		case_fold      = true,
		multi_root     = resolved == .Fragment,
		element        = html_element_of,
		is_name        = html_is_markup_name_bytes,
		is_void        = is_void_ci,
		comment_valid  = html_comment_valid_cb,
		spell_content  = html_spell_content,
		spell_attr_val = html_spell_attr_val,
		data           = &eb,
	}

	read_ons := collect_read_ons(ov, ov.allocator) or_return
	defer destroy_read_ons(&read_ons, ov.allocator)

	if len(read_ons) == 0 {
		res = markup.commit(ov, &mspec, eff_opts, allocator) or_return
		if rerr := reread_verify(ov, resolved, eb.opts, res.bytes, allocator, false); rerr != nil {
			edit.destroy_commit_result(&res)
			return {}, rerr
		}
		return res, nil
	}

	for keep in ([?]bool{true, false}) {
		if keep && !apply_keep_trim(read_ons[:]) { continue }
		res, err = markup.commit(ov, &mspec, eff_opts, allocator)
		if keep { restore_keep_trim(read_ons[:]) }
		if err != nil { return {}, err }
		if !keep {
			if cerr := apply_read_on_cuts(&res, read_ons[:], allocator); cerr != nil {
				edit.destroy_commit_result(&res)
				return {}, cerr
			}
		}
		if rerr := reread_verify(ov, resolved, eb.opts, res.bytes, allocator, true); rerr != nil {
			edit.destroy_commit_result(&res)
			if keep { continue }
			return {}, rerr
		}
		return res, nil
	}
	return {}, err
}

commit_document :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := resolve_edit_spec(ov, spec, opts) or_return
	res = commit(ov, resolved, opts, allocator) or_return
	defer if err != nil { edit.destroy_commit_result(&res) }
	eff_opts := opts
	eff_opts.target = as(resolved)
	eb := Edit_Build_Ctx{spec = resolved, opts = edit_build_opts(ov.base, ov, len(res.bytes))}
	doc = edit.splice_document(ov.base, &res, eff_opts, html_walk_fragment_cb, &eb, html_full_build_cb, &eb, allocator) or_return
	return doc, res, nil
}

@(private = "file")
walk_fragment_with_opts :: proc(src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, spec: Spec, opts: Options, allocator: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	if ctx.base != nil && ctx.base.ext != nil {
		full := build(src, spec, opts, allocator) or_return
		return edit.Fragment_Tape{full_doc = full, allocator = allocator}, nil
	}
	el_name, el_ns, el_owned := "div", Namespace.Html, false
	if ctx.base != nil && ctx.base_node != tape.ROOT && int(ctx.base_node) > 0 && int(ctx.base_node) < len(ctx.base.nodes) {
		el_name = scalar_name_of(ctx.base, ctx.base_node - 1, allocator)
		el_ns = key_namespace(ctx.base.nodes[ctx.base_node - 1])
		el_owned = true
	}
	defer if el_owned { delete(el_name, allocator) }
	d := build_fragment(src[range.lo:range.hi], {context_name = el_name, context_namespace = el_ns}, opts, allocator) or_return
	out_ft, merr := edit.shift_fragment_tape(&d, range.lo, 1, 0, allocator)
	if merr != nil { return {}, merr }
	return out_ft, nil
}

@(private = "file")
html_spec_of :: #force_inline proc "contextless" (f: ^tape.Format) -> (Spec, bool) {
	if f == as(.Html) { return .Html, true }
	if f == as(.Fragment) { return .Fragment, true }
	return .Html, false
}

@(private = "file", require_results)
resolve_edit_spec :: proc "contextless" (ov: ^Overlay, spec: Maybe(Spec), opts: Edit_Options) -> (Spec, Edit_Error) {
	if s, ok := spec.?; ok && s > max(Spec) {
		return .Html, tape.Bad_Option{"spec"}
	}
	if opts.target != nil {
		s, ok := html_spec_of(opts.target)
		if !ok {
			return .Html, tape.Bad_Option{"target"}
		}
		return s, nil
	}
	if s, ok := spec.?; ok {
		return s, nil
	}
	if ov != nil && ov.base != nil {
		if s, ok := html_spec_of(ov.base.format); ok {
			return s, nil
		}
	}
	return .Html, nil
}

@(private = "file")
html_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
	eb := (^Edit_Build_Ctx)(data)
	return walk_fragment_with_opts(src, range, ctx, eb.spec, eb.opts, allocator)
}

@(private = "file")
html_full_build_cb :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> (tape.Document, tape.Error) {
	eb := (^Edit_Build_Ctx)(data)
	return build(src, eb.spec, eb.opts, allocator)
}

@(private = "file")
commit_raw_root :: proc(ov: ^Overlay, rn: ^edit.Edit_Node, spec: Spec, build_opts: Options, allocator: runtime.Allocator) -> (Commit_Result, Edit_Error) {
	el := html_element_of(ov.base, tape.ROOT)
	out_len := len(ov.base.src) - int(el.hi - el.lo) + len(rn.val.text)
	bytes, err := runtime.mem_alloc_non_zeroed(out_len, 1, allocator)
	if err != nil { return {}, err }
	w := copy(bytes, ov.base.src[:el.lo])
	w += copy(bytes[w:], rn.val.text)
	copy(bytes[w:], ov.base.src[el.hi:])
	splices, serr := make([]edit.Splice_Record, 1, allocator)
	if serr != nil { delete(bytes, allocator); return {}, serr }
	splices[0] = {base_node = tape.ROOT, src_lo = el.lo, src_hi = el.hi, dst_lo = el.lo, dst_hi = el.lo + u64(len(rn.val.text)), subtree_only = true, full_rewalk = true}
	if rerr := reread_verify(ov, spec, build_opts, bytes, allocator, true); rerr != nil {
		delete(bytes, allocator); delete(splices, allocator)
		return {}, rerr
	}
	return Commit_Result{bytes = bytes, splices = splices, allocator = allocator}, nil
}

@(private = "file")
pre_check_overlay :: proc(ov: ^Overlay) -> Edit_Error {
	doc := ov.base
	if ov.has_structural && ov.unlinked_parents { edit.ensure_linked(ov) or_return }
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if !n.has_edits { continue }
		v, bv := n.base, edit.node_base_container(n)
		if v != tape.NO_NODE && (n.state == .Replaced || len(n.facts) > 0) {
			if is_constructed_node(doc, v) { return edit.refuse(.Invalid_Result, "cannot edit node implied, moved or copied by tree construction", v) }
			if is_split_text(doc, v) { return edit.refuse(.Invalid_Result, "cannot edit text split across tags", v) }
		}
		if bv != tape.NO_NODE && n.delta != nil { check_delta_edits(doc, bv, n.delta) or_return }
		void_base := false
		if bv != tape.NO_NODE && bv != tape.ROOT && int(bv) < len(doc.nodes) && key_namespace(doc.nodes[bv - 1]) == .Html {
			vbuf: [64]u8 = ---
			vname, v_owned := key_name_temp(doc, bv - 1, vbuf[:], ov.allocator)
			void_base = is_void_ci(vname)
			if v_owned { delete(vname, ov.allocator) }
		}
		for f in n.facts {
			if f.deleted { continue }
			err_node := bv if bv != tape.NO_NODE else v
			#partial switch f.kind {
			case .Comment, .Comment_Inline, .Comment_Foot:
				if f.kind == .Comment_Foot && void_base { return edit.refuse(.Fact_No_Place, "void HTML element cannot hold foot comment", err_node) }
				for b in f.values { if !holds_comment(b) { return edit.refuse(.Fact_No_Place, "invalid HTML comment body", err_node) } }
			case .Attribute:
				if !html_attr_name_ok(doc, bv, f.attr) { return edit.refuse(.Bad_Name, "invalid HTML attribute name", err_node) }
			}
		}
		if n.state == .Replaced { check_replaced_subtree(ov, n) or_return }
	}
	return nil
}

@(private)
Child_Pair :: struct { k, v: tape.Node_Index }

@(private = "file")
check_delta_edits :: proc(doc: ^tape.Document, container: tape.Node_Index, d: ^edit.Container_Delta) -> Edit_Error {
	children := collect_children_pairs(doc, container, doc.allocator) or_return
	defer delete(children, doc.allocator)
	if len(d.order) > 0 {
		for ch in children {
			if is_constructed_node(doc, ch.v) { return edit.refuse(.Invalid_Result, "cannot reorder container with constructed element", container) }
			if tape.is_text_key(doc.nodes[ch.k]) { return edit.refuse(.Layout_Reflow_Needed, "cannot reorder container holding #text", container) }
		}
	}
	for ins in d.inserted_members {
		if ins.key != tape.TEXT_KEY && !is_html_name(ins.key) { return edit.refuse(.Bad_Name, "invalid HTML element name", container) }
		target := container if len(children) == 0 else children[ins.at if ins.at >= 0 && ins.at < len(children) else len(children) - 1].v
		if is_constructed_node(doc, target) { return edit.refuse(.Invalid_Result, "cannot insert beside constructed element", container) }
	}
	buf: [256]u8 = ---
	check_match :: proc(doc: ^tape.Document, children: []Child_Pair, want: string, buf: []u8, msg: string) -> Edit_Error {
		for ch in children {
			ck, owned := key_name_temp(doc, ch.k, buf, doc.allocator)
			matched := ck == want
			if owned { delete(ck, doc.allocator) }
			if matched && is_constructed_node(doc, ch.v) { return edit.refuse(.Invalid_Result, msg, ch.v) }
		}
		return nil
	}
	for dk in d.deleted_keys { check_match(doc, children, dk, buf[:], "cannot delete constructed element") or_return }
	for r in d.renamed_members {
		if r.new_key != tape.TEXT_KEY && !is_html_name(r.new_key) { return edit.refuse(.Bad_Name, "invalid HTML element name", container) }
		check_match(doc, children, r.old_key, buf[:], "cannot rename constructed element") or_return
	}
	return nil
}

@(private = "file")
check_replaced_subtree :: proc(ov: ^Overlay, root_n: ^edit.Edit_Node) -> Edit_Error {
	stack := make([dynamic]Handle, 0, 8, ov.allocator) or_return
	defer delete(stack)
	append(&stack, root_n.handle) or_return
	for len(stack) > 0 {
		n, ok := edit.get_node(ov, pop(&stack))
		if !ok || n.state != .Replaced { continue }
		if n.val.kind == .Object {
			for m in n.members {
				if m.key != tape.TEXT_KEY && !is_html_name(m.key) { return edit.refuse(.Bad_Name, "invalid HTML element name", n.base) }
				append(&stack, m.value) or_return
			}
		} else if n.val.kind == .Array {
			append(&stack, ..n.elems[:]) or_return
		}
	}
	return nil
}

@(private = "file")
is_constructed_node :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> bool {
	if v == tape.ROOT || v == tape.NO_NODE || int(v) >= len(doc.nodes) { return false }
	k, n := doc.nodes[v - 1], doc.nodes[v]
	return (k.role == .Key && key_is_frozen(k)) || (n.kind == .Plain && n.spelling & TEXT_FROZEN != 0)
}

@(private = "file")
is_split_text :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> bool {
	if v == tape.NO_NODE || int(v) >= len(doc.nodes) { return false }
	n := doc.nodes[v]
	if n.kind != .Plain || n.spelling & TEXT_PIECES == 0 || doc.ext == nil { return false }
	he, entry, ok := find_text_entry(&doc.ext.format, n.lo)
	if !ok { return false }
	for i in 1 ..< entry.count {
		prev := he.pieces[entry.first + i - 1]
		cur := he.pieces[entry.first + i]
		end := prev.lo + u64(prev.n)
		hi := max(cur.lo, end)
		if hi > end && hi <= u64(len(doc.src)) {
			gap := doc.src[end:hi]
			for c, k in gap {
				if c == '<' && k + 1 < len(gap) && ((gap[k + 1] | 0x20) - 'a' < 26) { return true }
			}
		}
	}
	return false
}

@(private)
is_void_ci :: proc "contextless" (name: string) -> bool {
	if len(name) < 2 || len(name) > 8 { return false }
	lower: [8]u8 = ---
	for i in 0 ..< len(name) { c := name[i]; lower[i] = c | 0x20 if c - 'A' < 26 else c }
	return is_void_name(string(lower[:len(name)]))
}

@(private = "file")
html_is_markup_name_bytes :: proc "contextless" (name: []u8) -> bool {
	if len(name) == 0 { return false }
	for c in name {
		if is_space(c) || c == '/' || c == '>' || c == '=' || c == '"' || c == '\'' || c == '<' || c == 0 || c < 0x20 { return false }
	}
	return true
}

@(private = "file")
html_attr_name_ok :: proc(doc: ^tape.Document, v: tape.Node_Index, attr: string) -> bool {
	if len(attr) == 0 || !html_is_markup_name_bytes(transmute([]u8)attr) { return false }
	if v != tape.NO_NODE && int(v) < len(doc.nodes) {
		for bf in tape.facts_of(doc, v) {
			if bf.kind == .Attribute {
				kt, _ := tape.attribute(doc, bf)
				if string(tape.span_bytes(doc, kt.lo, kt.n)) == attr { return true }
			}
		}
		if v != tape.ROOT && doc.nodes[v - 1].role == .Key {
			if ns := key_namespace(doc.nodes[v - 1]); ns != .Html {
				fi := foreign_of(raw_data(attr), u32(len(attr)))
				if fi > 0 && FOREIGN_NAMES[fi].name == attr {
					kinds := FOREIGN_NAMES[fi].kinds
					if .Foreign_Attribute in kinds || (.Svg_Attribute in kinds && ns == .Svg) || (.Math_Attribute in kinds && ns == .Math) { return true }
				}
			}
		}
	}
	for c in transmute([]u8)attr { if 'A' <= c && c <= 'Z' { return false } }
	return true
}

@(private = "file")
spell_html_escaped :: proc(s: string, quote: u8, out: ^[dynamic]u8) -> edit.Error {
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)s); !ok {
		return edit.refuse(.Unspellable_Value, "HTML text must be valid UTF-8")
	}
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch {
		case c == '&':                                          append(out, "&amp;") or_return
		case c == 0xC2 && i + 1 < len(s) && s[i + 1] == 0xA0:  append(out, "&nbsp;") or_return; i += 1
		case quote == 0 && c == '<':                            append(out, "&lt;") or_return
		case quote == 0 && c == '>':                            append(out, "&gt;") or_return
		case quote == '"' && c == '"':                          append(out, "&quot;") or_return
		case quote == '\'' && c == '\'':                        append(out, "&#39;") or_return
		case:                                                   append(out, c) or_return
		}
	}
	return nil
}

@(private = "file")
html_spell_attr_val :: proc(_: rawptr, val: string, quote: u8, out: ^[dynamic]u8) -> edit.Error {
	return spell_html_escaped(val, quote, out)
}

@(private = "file")
spell_scalar_text_into :: proc(txt, ename: string, enclosing_raw, enclosing_keeps: bool, out: ^[dynamic]u8) -> edit.Error {
	if !enclosing_raw || ename == "title" || ename == "textarea" {
		if enclosing_keeps && strings.has_prefix(txt, "\n") { append(out, '\n') or_return }
		return spell_html_escaped(txt, 0, out)
	}
	if _, ok := kernel.utf8_valid_fast(transmute([]u8)txt); !ok {
		return edit.refuse(.Unspellable_Value, "HTML text must be valid UTF-8")
	}
	if enclosing_keeps && strings.has_prefix(txt, "\n") { append(out, '\n') or_return }
	append(out, txt) or_return
	return nil
}

@(private = "file")
html_comment_valid_cb :: proc(body: string, _: bool) -> bool {
	return holds_comment(body)
}

@(private = "file")
html_spell_content :: proc(data: rawptr, ov: ^Overlay, h: Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> edit.Error {
	eb := (^Edit_Build_Ctx)(data)
	build_opts := eb.opts if eb != nil else Options{}
	if h == edit.NO_HANDLE && base_node == tape.NO_NODE { return nil }
	n, has_n := edit.get_node(ov, h)
	if h != edit.NO_HANDLE {
		if !has_n || edit.node_kind(ov, h) == .Null { return nil }
	} else if u64(base_node) >= u64(len(ov.base.nodes)) || ov.base.nodes[base_node].kind == .Null {
		return nil
	}

	ename, ename_owned, enclosing_ns := "", false, Namespace.Html
	enclosing_raw, enclosing_keeps := false, false
	ebuf: [128]u8 = ---
	bn_for_ctx := n.base if has_n else base_node
	if bn_for_ctx != tape.NO_NODE && bn_for_ctx != tape.ROOT && int(bn_for_ctx) < len(ov.base.nodes) {
		ename, ename_owned = key_name_temp(ov.base, bn_for_ctx - 1, ebuf[:], ov.allocator)
		enclosing_ns = key_namespace(ov.base.nodes[bn_for_ctx - 1])
		enclosing_raw = enclosing_ns == .Html && (is_raw_name(ename) || ename == "title" || ename == "textarea")
		enclosing_keeps = enclosing_ns == .Html && keeps_space_name(ename)
	}
	defer if ename_owned { delete(ename, ov.allocator) }

	if has_n && n.state == .Replaced {
		if n.val.kind == .Raw {
			if enclosing_raw && strings.contains_any(n.val.text, "<&" if is_raw_name(ename) else "<") {
				return edit.refuse(.Text_Markup, "rawtext element cannot contain markup", n.base)
			}
			append(out, n.val.text) or_return
			return nil
		}
		if n.val.kind < .Array {
			buf: [64]u8 = ---
			return spell_scalar_text_into(scalar_edit_val_str(&n.val, buf[:]), ename, enclosing_raw, enclosing_keeps, out)
		}
		if n.val.kind == .Base_Ref {
			bn := n.val.base_ref
			if bn != tape.NO_NODE && int(bn) < len(ov.base.nodes) && ov.base.nodes[bn].kind < .Array {
				sc := make([dynamic]u8, 0, 64, ov.allocator) or_return
				defer delete(sc)
				return spell_scalar_text_into(scalar_string(ov.base, bn, &sc), ename, enclosing_raw, enclosing_keeps, out)
			}
		}
	} else if !has_n && base_node != tape.NO_NODE && ov.base.nodes[base_node].kind < .Array {
		sc := make([dynamic]u8, 0, 64, ov.allocator) or_return
		defer delete(sc)
		return spell_scalar_text_into(scalar_string(ov.base, base_node, &sc), ename, enclosing_raw, enclosing_keeps, out)
	}

	tmp_doc := edit.materialize_subtree(ov, h, base_node, {wrap_key = "_", flags = {.Attributes, .Skip_Root_Attributes}, target_format = as(.Html)}, ov.allocator) or_return
	defer tape.destroy(&tmp_doc)
	for nd, ni in tmp_doc.nodes {
		if ni <= 1 || nd.role != .Key { continue }
		kname := tape.span_bytes(&tmp_doc, nd.lo, nd.n)
		if string(kname) != tape.TEXT_KEY && !is_html_name(string(kname)) {
			fi := foreign_of(raw_data(kname), u32(len(kname)))
			if !(fi > 0 && FOREIGN_NAMES[fi].name == string(kname)) { return edit.refuse(.Bad_Name, "invalid HTML element name", n.base) }
		}
	}

	encoded, werr := write_unverified(&tmp_doc, {}, ov.allocator)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be serialized as HTML")
	}
	defer delete(encoded, ov.allocator)

	s := string(encoded)
	if strings.has_prefix(s, "<_>") && strings.has_suffix(s, "</_>") { s = s[3 : len(s) - 4] }
	if ename != "" && len(s) > 0 {
		frag, ferr := build_fragment(transmute([]u8)s, {context_name = ename, context_namespace = enclosing_ns}, build_opts, ov.allocator)
		if ferr != nil { return edit.refuse(.Unspellable_Value, "value cannot read back in target HTML element", n.base) }
		defer tape.destroy(&frag)
		again, aerr := write_unverified(&frag, {}, ov.allocator)
		if aerr != nil { return edit.refuse(.Unspellable_Value, "value does not round-trip in target HTML element", n.base) }
		defer delete(again, ov.allocator)
		if string(again) != s { return edit.refuse(.Unspellable_Value, "value reads back as different HTML elements in target context", n.base) }
	}
	append(out, s) or_return
	return nil
}

@(private)
scalar_edit_val_str :: proc(v: ^Edit_Value, buf: []u8) -> string {
	#partial switch v.kind {
	case .String, .Number_Text, .Raw: return v.text
	case .True:                       return "true"
	case .False:                      return "false"
	case .Int:                        return strconv.write_int(buf, v.i, 10)
	case .Uint:                       return strconv.write_uint(buf, v.u, 10)
	case .Float:                      return strconv.write_float(buf, v.f, 'g', -1, 64, {})
	}
	return ""
}

@(private = "file")
leaf_element_of :: proc "contextless" (doc: ^tape.Document, v: tape.Node_Index) -> (e: markup.Element) {
	src := doc.src
	k, n := doc.nodes[v - 1], doc.nodes[v]
	if k.n == 0 {
		e.lo, e.name, e.open = k.lo, k.lo, k.lo
	} else {
		e.lo, e.name = k.lo - 1, k.lo + u64(k.n)
		e.open = html_tag_end(src, e.lo)
	}
	c := max(e.open, n.lo + u64(n.n))
	if n.kind == .Plain && n.spelling & TEXT_PIECES != 0 { c = max(e.open, min(c, text_before_read_on(doc, n.lo))) }
	for f in tape.facts_of(doc, v) {
		if (f.kind == .Comment || f.kind == .Instruction) && f.lo >= e.open { c = max(c, f.lo + u64(f.n)) }
	}
	e.close, e.hi = c, c
	if k.n > 0 && end_tag_matches_key(doc, k, c) {
		e.hi, e.end_tag = html_tag_end(src, c), true
	} else if k.n > 0 && key_namespace(k) != .Html && c == e.open && e.open >= 2 && src[e.open - 2] == '/' {
		e.open, e.close, e.empty = e.open - 2, e.open - 2, true
	}
	return
}

@(private)
html_element_of :: proc "contextless" (doc: ^tape.Document, v_in: tape.Node_Index) -> (e: markup.Element) {
	src, v := doc.src, v_in
	if v == tape.ROOT {
		if doc.format == as(.Fragment) { e.close, e.hi = u64(len(src)), u64(len(src)); return }
		if len(doc.nodes) <= 2 { return {} }
		v = tape.ROOT + 2
	}
	k, n := doc.nodes[v - 1], doc.nodes[v]
	if n.kind != .Object { return leaf_element_of(doc, v) }
	if k.n == 0 {
		e.lo, e.name, e.open = k.lo, k.lo, k.lo
	} else {
		e.lo, e.name = k.lo - 1, k.lo + u64(k.n)
		e.open = html_tag_end(src, e.lo)
	}
	e.hi, _ = close_end(doc, v)
	e.close = e.hi
	last := tape.NO_NODE
	for ck, end := v + 1, tape.node_after(doc, v); ck < end; {
		cv := tape.node_after(doc, ck)
		last, ck = cv, tape.node_after(doc, cv)
	}
	after := e.open
	if last != tape.NO_NODE {
		if doc.nodes[last].kind == .Object {
			after, _ = close_end(doc, last)
		} else if tape.is_text_key(doc.nodes[last - 1]) {
			ln := doc.nodes[last]
			after = ln.lo + u64(ln.n)
			if ln.kind == .Plain && ln.spelling & TEXT_PIECES != 0 { after = min(after, text_before_read_on(doc, ln.lo)) }
		} else {
			after = leaf_element_of(doc, last).hi
		}
	}
	for lt := e.hi; lt > after; lt -= 1 {
		if src[lt - 1] == '<' {
			if end_tag_matches_key(doc, k, lt - 1) && html_tag_end(src, lt - 1) == e.hi { e.close, e.end_tag = lt - 1, true }
			break
		}
	}
	return
}

@(private = "file")
text_before_read_on :: proc "contextless" (doc: ^tape.Document, lo: u64) -> u64 {
	if doc.ext == nil { return lo }
	he, entry, ok := find_text_entry(&doc.ext.format, lo)
	if !ok || entry.count == 0 { return lo }
	k := entry.count - 1
	for k > 0 {
		cur, prev := he.pieces[entry.first + k], he.pieces[entry.first + k - 1]
		if cur.lo <= prev.lo + u64(prev.n) { break }
		all_ws := true
		if cur.lo + u64(cur.n) <= u64(len(doc.src)) {
			for c in doc.src[cur.lo:][:cur.n] { if !is_space(c) { all_ws = false; break } }
		}
		if !all_ws { return cur.lo + u64(cur.n) }
		k -= 1
	}
	last := he.pieces[entry.first + k]
	return last.lo + u64(last.n)
}

@(private = "file")
html_tag_end :: proc "contextless" (src: []u8, lo: u64) -> u64 {
	quote: u8
	for i := lo + 1; i < u64(len(src)); i += 1 {
		c := src[i]
		if quote != 0 { if c == quote { quote = 0 }; continue }
		if c == '"' || c == '\'' { quote = c } else if c == '>' { return i + 1 }
	}
	return u64(len(src))
}

@(private = "file")
end_tag_at :: proc "contextless" (src: []u8, at: u64, name: string) -> bool {
	lo, hi := at + 2, at + 2 + u64(len(name))
	if hi >= u64(len(src)) || src[at] != '<' || src[at + 1] != '/' || !fold_name_equal(src[lo:hi], name) { return false }
	return is_space(src[hi]) || src[hi] == '/' || src[hi] == '>'
}

@(private = "file")
end_tag_matches_key :: proc "contextless" (doc: ^tape.Document, k: tape.Token, at: u64) -> bool {
	src := doc.src
	if at + 2 >= u64(len(src)) || src[at] != '<' || src[at + 1] != '/' { return false }
	if fx := table_key_text(src, k); len(fx) > 0 { return end_tag_at(src, at, fx) }
	if k.n == 0 { return false }
	if k.spelling & tape.SPELLING_DECODE == 0 && .Held not_in doc.flags { return end_tag_at(src, at, string(src[k.lo:][:k.n])) }
	buf: [256]u8 = ---
	if s, ok := tape.node_text(doc, k, buf[:]); ok { return end_tag_at(src, at, s) }
	if .Held not_in doc.flags && k.lo + u64(k.n) <= u64(len(src)) {
		sp, lax, pos := src[k.lo:][:k.n], k.spelling & tape.SPELLING_LAX != 0, at + 2
		for c in sp {
			if lax && c == 0 {
				if pos + 3 > u64(len(src)) || src[pos] != 0xEF || src[pos + 1] != 0xBF || src[pos + 2] != 0xBD { return false }
				pos += 3
				continue
			}
			if pos >= u64(len(src)) { return false }
			sc := src[pos]
			if (c | 0x20 if c - 'A' < 26 else c) != (sc | 0x20 if sc - 'A' < 26 else sc) { return false }
			pos += 1
		}
		return pos < u64(len(src)) && (is_space(src[pos]) || src[pos] == '/' || src[pos] == '>')
	}
	return false
}

// ---------- Read-on detection and two-pass trimming / excision ----------

@(private = "file")
Read_On_Edit :: struct {
	node:       ^edit.Edit_Node,
	tail:       []edit.Byte_Range,
	joined:     int,
	trimmed:    string,
	can_trim:   bool,
	old_val:    edit.Edit_Value,
	old_inline: bool,
	old_buf:    [16]u8,
}

@(private = "file")
collect_read_ons :: proc(ov: ^Overlay, allocator: runtime.Allocator) -> (out: [dynamic]Read_On_Edit, err: Edit_Error) {
	out = make([dynamic]Read_On_Edit, 0, 2, allocator) or_return
	doc := ov.base
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	ebuf: [128]u8 = ---
	for n in edit.dynamic_iter_next(&it) {
		if !n.has_edits || n.state != .Replaced || n.base == tape.NO_NODE || n.base == tape.ROOT || tape.is_text_key(doc.nodes[n.base - 1]) { continue }
		el := html_element_of(doc, n.base)
		ename, ename_owned := key_name_temp(doc, n.base - 1, ebuf[:], allocator)
		is_void := key_namespace(doc.nodes[n.base - 1]) == .Html && is_void_ci(ename)
		skip := (el.end_tag && ename != "body") || el.empty || is_void || el.close >= u64(len(doc.src))
		if ename_owned { delete(ename, allocator) }
		if skip { continue }
		if err := edit.ensure_parents(ov); err != nil { destroy_read_ons(&out, allocator); return {}, err }
		tail, terr := text_past(doc, ov.parents, n.base, el.close, allocator)
		if terr != nil { destroy_read_ons(&out, allocator); return {}, terr }
		if len(tail) == 0 { delete(tail); continue }
		joined := 0
		for sp in tail { joined += int(sp.hi - sp.lo) }
		ro := Read_On_Edit{node = n, tail = tail[:], joined = joined}
		if n.val.kind != .Raw && n.val.kind < .Array {
			buf: [64]u8 = ---
			txt := scalar_edit_val_str(&n.val, buf[:])
			if len(txt) >= joined && ends_with_byte_ranges(txt, doc.src, tail[:]) {
				cloned, cerr := strings.clone(txt[:len(txt) - joined], allocator)
				if cerr != nil { delete(ro.tail, allocator); destroy_read_ons(&out, allocator); return {}, cerr }
				ro.can_trim = true
				ro.trimmed = cloned
			}
		}
		if _, aerr := append(&out, ro); aerr != nil {
			delete(ro.tail, allocator); delete(ro.trimmed, allocator)
			destroy_read_ons(&out, allocator)
			return {}, aerr
		}
	}
	return out, nil
}

@(private = "file")
destroy_read_ons :: proc(items: ^[dynamic]Read_On_Edit, allocator: runtime.Allocator) {
	for &ro in items { delete(ro.tail, allocator); delete(ro.trimmed, allocator) }
	delete(items^)
}

@(private = "file")
apply_keep_trim :: proc(items: []Read_On_Edit) -> (kept: bool) {
	for &ro in items {
		if !ro.can_trim { continue }
		n := ro.node
		ro.old_val, ro.old_inline, ro.old_buf = n.val, n.val_inline, n.inline_buf
		n.val, n.val_inline = edit.val_string(ro.trimmed), false
		kept = true
	}
	return
}

@(private = "file")
restore_keep_trim :: proc(items: []Read_On_Edit) {
	for &ro in items {
		if !ro.can_trim { continue }
		ro.node.val, ro.node.val_inline, ro.node.inline_buf = ro.old_val, ro.old_inline, ro.old_buf
	}
}

@(private = "file")
ends_with_byte_ranges :: proc(text: string, src: []u8, spans: []edit.Byte_Range) -> bool {
	at := len(text)
	#reverse for sp in spans {
		n := int(sp.hi - sp.lo)
		if at < n || string(src[sp.lo:sp.hi]) != text[at - n:at] { return false }
		at -= n
	}
	return true
}

@(private = "file")
text_past :: proc(doc: ^tape.Document, parents: []tape.Node_Index, v: tape.Node_Index, close: u64, allocator: runtime.Allocator) -> (res: [dynamic]edit.Byte_Range, err: runtime.Allocator_Error) {
	Past :: struct { src: []u8, name: string, closes: [dynamic]u64, texts: [dynamic]edit.Byte_Range, allocator: runtime.Allocator, ctx: runtime.Context, oom: bool }
	on :: proc "contextless" (p: ^Past, t: ^Html_Token) -> Token_Action {
		context = p.ctx
		context.allocator = p.allocator
		#partial switch t.kind {
		case .Text:
			if _, err := append(&p.texts, edit.Byte_Range{lo = t.lo, hi = t.hi}); err != nil { p.oom = true; return .Stop }
		case .Comment, .Error:
		case .End_Tag:
			name := p.src[t.name.lo:][:t.name.n]
			if fold_name_equal(name, "body") || fold_name_equal(name, "html") { return .Next }
			if fold_name_equal(name, p.name) || slice.contains(p.closes[:], t.lo) { return .Stop }
		case: return .Stop
		}
		return .Next
	}
	nbuf: [128]u8 = ---
	name, name_owned := key_name_temp(doc, v - 1, nbuf[:], allocator)
	defer if name_owned { delete(name, allocator) }
	closes := make([dynamic]u64, 0, 8, allocator) or_return
	defer delete(closes)
	texts := make([dynamic]edit.Byte_Range, 0, 4, allocator) or_return
	p := Past{src = doc.src, name = name, closes = closes, texts = texts, allocator = allocator, ctx = context}
	if parents != nil {
		for a := parents[v]; a != tape.ROOT && a != tape.NO_NODE; a = parents[a] {
			if doc.nodes[a].kind == .Object {
				if el := html_element_of(doc, a); el.end_tag {
					if _, aerr := append(&p.closes, el.close); aerr != nil {
						delete(p.texts)
						return nil, aerr
					}
				}
			}
		}
	}
	_, _, _ = tokenize(doc.src, &p, on, from = close, allocator = allocator)
	if p.oom {
		delete(p.texts)
		return nil, .Out_Of_Memory
	}
	return p.texts, nil
}

@(private = "file")
apply_read_on_cuts :: proc(res: ^Commit_Result, items: []Read_On_Edit, allocator: runtime.Allocator) -> edit.Error {
	Cut_Span :: struct { src_lo, src_hi, pre_lo, pre_hi: u64, base_node: tape.Node_Index }
	cuts := make([dynamic]Cut_Span, 0, 4, allocator) or_return
	defer delete(cuts)
	for ro in items {
		for sp in ro.tail {
			covered, shift := false, i64(0)
			for sr in res.splices {
				if sp.lo >= sr.src_lo && sp.hi <= sr.src_hi { covered = true; break }
				if sr.src_hi <= sp.lo { shift += i64(sr.dst_hi - sr.dst_lo) - i64(sr.src_hi - sr.src_lo) }
			}
			if covered { continue }
			dst_lo, dst_hi := u64(i64(sp.lo) + shift), u64(i64(sp.hi) + shift)
			if dst_hi <= u64(len(res.bytes)) && dst_lo < dst_hi {
				append(&cuts, Cut_Span{sp.lo, sp.hi, dst_lo, dst_hi, ro.node.base}) or_return
			}
		}
	}
	if len(cuts) == 0 { return nil }
	slice.sort_by(cuts[:], proc(a, b: Cut_Span) -> bool { return a.pre_lo < b.pre_lo if a.pre_lo != b.pre_lo else a.src_lo < b.src_lo })
	merged := make([dynamic]Cut_Span, 0, len(cuts), allocator) or_return
	defer delete(merged)
	for c in cuts {
		if len(merged) == 0 || c.pre_lo > merged[len(merged) - 1].pre_hi {
			append(&merged, c) or_return
		} else {
			prev := &merged[len(merged) - 1]
			has_boundary_sr := false
			if c.pre_lo == prev.pre_hi && c.src_lo > prev.src_hi {
				for sr in res.splices {
					if sr.src_lo >= prev.src_hi && sr.src_hi <= c.src_lo { has_boundary_sr = true; break }
				}
			}
			if has_boundary_sr {
				append(&merged, c) or_return
			} else {
				prev.pre_hi = max(prev.pre_hi, c.pre_hi)
				prev.src_hi = max(prev.src_hi, c.src_hi)
				prev.src_lo = min(prev.src_lo, c.src_lo)
			}
		}
	}
	drop_len := 0
	for c in merged { drop_len += int(c.pre_hi - c.pre_lo) }
	new_bytes, err := runtime.mem_alloc_non_zeroed(len(res.bytes) - drop_len, 1, allocator)
	if err != nil { return err }
	new_splices, serr := make([]edit.Splice_Record, len(res.splices) + len(merged), allocator)
	if serr != nil { delete(new_bytes, allocator); return serr }

	pos, w := u64(0), 0
	for c in merged {
		if c.pre_lo > pos { w += copy(new_bytes[w:], res.bytes[pos:c.pre_lo]) }
		pos = c.pre_hi
	}
	if pos < u64(len(res.bytes)) { copy(new_bytes[w:], res.bytes[pos:]) }

	cut_before := proc "contextless" (merged: []Cut_Span, p, src_p: u64, check_src: bool) -> (acc: u64) {
		for c in merged {
			if c.pre_hi < p || (c.pre_hi == p && (!check_src || c.src_hi <= src_p)) { acc += c.pre_hi - c.pre_lo } else { break }
		}
		return
	}
	for &rw in res.rewritten { rw.lo -= cut_before(merged[:], rw.lo, 0, false); rw.hi -= cut_before(merged[:], rw.hi, 0, false) }
	si := 0
	for sr in res.splices {
		drop := cut_before(merged[:], sr.dst_lo, sr.src_lo, true)
		adj := sr
		adj.dst_lo -= drop; adj.dst_hi -= drop; adj.full_rewalk = true
		new_splices[si] = adj; si += 1
	}
	for c in merged {
		adj_pos := c.pre_lo - cut_before(merged[:], c.pre_lo, c.src_lo, true)
		new_splices[si] = {base_node = c.base_node, src_lo = c.src_lo, src_hi = c.src_hi, dst_lo = adj_pos, dst_hi = adj_pos, full_rewalk = true}
		si += 1
	}
	slice.sort_by(new_splices, proc(a, b: edit.Splice_Record) -> bool {
		if a.src_lo != b.src_lo { return a.src_lo < b.src_lo }
		return a.dst_lo < b.dst_lo if a.dst_lo != b.dst_lo else a.src_hi < b.src_hi
	})
	delete(res.bytes, allocator); delete(res.splices, allocator)
	res.bytes, res.splices = new_bytes, new_splices
	return nil
}
