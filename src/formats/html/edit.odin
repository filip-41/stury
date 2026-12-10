package html

import "base:runtime"
import "core:container/handle_map"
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
	resolved := edit.resolve_spec(ov, spec, opts, ID) or_return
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

	sync_state: edit.Base_Ref_Attr_Sync
	edit.sync_base_ref_attrs(&sync_state, ov, true, allocator) or_return
	defer edit.restore_base_ref_attrs(ov, &sync_state)

	if len(read_ons) == 0 {
		res = markup.commit(ov, &mspec, eff_opts, allocator) or_return
		edit.restore_base_ref_attrs(ov, &sync_state)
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
		edit.restore_base_ref_attrs(ov, &sync_state)
		if rerr := reread_verify(ov, resolved, eb.opts, res.bytes, allocator, true); rerr != nil {
			edit.destroy_commit_result(&res)
			if keep {
				edit.sync_base_ref_attrs(&sync_state, ov, true, allocator) or_return
				continue
			}
			return {}, rerr
		}
		return res, nil
	}
	return {}, err
}

commit_document :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID) or_return
	res = commit(ov, resolved, opts, allocator) or_return
	eb := Edit_Build_Ctx{spec = resolved, opts = edit_build_opts(ov.base, ov, len(res.bytes))}
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, full_opts = eb.opts, custom_walker = html_walk_fragment_cb, custom_walker_data = &eb) or_return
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
html_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (edit.Fragment_Tape, tape.Error) {
	eb := (^Edit_Build_Ctx)(data)
	return walk_fragment_with_opts(src, range, ctx, eb.spec, eb.opts, allocator)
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
		if bv != tape.NO_NODE && n.delta != nil { check_delta_edits(doc, bv, n.delta, ov.allocator) or_return }
		for f in n.facts {
			if f.deleted { continue }
			err_node := bv if bv != tape.NO_NODE else v
			#partial switch f.kind {
			case .Comment, .Comment_Inline, .Comment_Foot:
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
check_delta_edits :: proc(doc: ^tape.Document, container: tape.Node_Index, d: ^edit.Container_Delta, allocator: runtime.Allocator) -> Edit_Error {
	children := collect_children_pairs(doc, container, allocator) or_return
	defer delete(children, allocator)
	if len(d.order) > 0 {
		for ch in children {
			if is_constructed_node(doc, ch.v) { return edit.refuse(.Invalid_Result, "cannot reorder container with constructed element", container) }
			if tape.is_text_key(doc.nodes[ch.k]) { return edit.refuse(.Layout_Reflow_Needed, "cannot reorder container holding #text", container) }
		}
	}
	has_ins_text := false
	for ins in d.inserted_members {
		if ins.key == tape.TEXT_KEY {
			has_ins_text = true
		} else if !is_html_name(ins.key) {
			return edit.refuse(.Bad_Name, "invalid HTML element name", container)
		}
		target := container if len(children) == 0 else children[ins.at if ins.at >= 0 && ins.at < len(children) else len(children) - 1].v
		if is_constructed_node(doc, target) { return edit.refuse(.Invalid_Result, "cannot insert beside constructed element", container) }
	}
	has_del_text := false
	for dk in d.deleted_keys {
		if dk == tape.TEXT_KEY {
			has_del_text = true
			break
		}
	}
	if has_del_text && has_ins_text {
		text_runs := 0
		for ch in children {
			if tape.is_text_key(doc.nodes[ch.k]) {
				text_runs += 1
				if text_runs > 1 {
					return edit.refuse(.Text_Markup, "cannot replace multiple #text runs with a single #text member", container)
				}
			}
		}
	}
	buf: [256]u8 = ---
	check_match :: proc(doc: ^tape.Document, children: []Child_Pair, want: string, buf: []u8, msg: string, allocator: runtime.Allocator) -> Edit_Error {
		for ch in children {
			ck, owned := key_name_temp(doc, ch.k, buf, allocator)
			matched := ck == want
			if owned { delete(ck, allocator) }
			if matched && is_constructed_node(doc, ch.v) { return edit.refuse(.Invalid_Result, msg, ch.v) }
		}
		return nil
	}
	for dk in d.deleted_keys { check_match(doc, children, dk, buf[:], "cannot delete constructed element", allocator) or_return }
	for r in d.renamed_members {
		if r.new_key != tape.TEXT_KEY && !is_html_name(r.new_key) { return edit.refuse(.Bad_Name, "invalid HTML element name", container) }
		check_match(doc, children, r.old_key, buf[:], "cannot rename constructed element", allocator) or_return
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
	if !kernel.utf8_valid(transmute([]u8)s) {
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
	if !kernel.utf8_valid(transmute([]u8)txt) {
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

	sc_alloc := out.allocator if out.allocator.procedure != nil else ov.allocator
	ename, ename_owned, enclosing_ns := "", false, Namespace.Html
	enclosing_raw, enclosing_keeps := false, false
	ebuf: [128]u8 = ---
	bn_for_ctx := n.base if has_n else base_node
	if bn_for_ctx != tape.NO_NODE && bn_for_ctx != tape.ROOT && int(bn_for_ctx) < len(ov.base.nodes) {
		ename, ename_owned = key_name_temp(ov.base, bn_for_ctx - 1, ebuf[:], sc_alloc)
		enclosing_ns = key_namespace(ov.base.nodes[bn_for_ctx - 1])
		enclosing_raw = enclosing_ns == .Html && (is_raw_name(ename) || ename == "title" || ename == "textarea")
		enclosing_keeps = enclosing_ns == .Html && keeps_space_name(ename)
	}
	defer if ename_owned { delete(ename, sc_alloc) }

	if has_n && n.state == .Replaced {
		if n.val.kind == .Raw {
			if enclosing_raw && strings.contains_any(n.val.text, "<&" if is_raw_name(ename) else "<") {
				return edit.refuse(.Text_Markup, "rawtext element cannot contain markup", bn_for_ctx)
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
				sc := make([dynamic]u8, 0, 64, sc_alloc) or_return
				defer delete(sc)
				return spell_scalar_text_into(scalar_string(ov.base, bn, &sc), ename, enclosing_raw, enclosing_keeps, out)
			}
		}
	} else if !has_n && base_node != tape.NO_NODE && ov.base.nodes[base_node].kind < .Array {
		sc := make([dynamic]u8, 0, 64, sc_alloc) or_return
		defer delete(sc)
		return spell_scalar_text_into(scalar_string(ov.base, base_node, &sc), ename, enclosing_raw, enclosing_keeps, out)
	}

	tmp_doc := edit.materialize_subtree(ov, h, base_node, {wrap_key = "_", flags = {.Attributes, .Skip_Root_Attributes}, target_format = as(.Html)}, sc_alloc) or_return
	defer tape.destroy(&tmp_doc)
	for nd, ni in tmp_doc.nodes {
		if ni <= 1 || nd.role != .Key { continue }
		kname := tape.span_bytes(&tmp_doc, nd.lo, nd.n)
		if string(kname) != tape.TEXT_KEY && !is_html_name(string(kname)) {
			fi := foreign_of(raw_data(kname), u32(len(kname)))
			if !(fi > 0 && FOREIGN_NAMES[fi].name == string(kname)) { return edit.refuse(.Bad_Name, "invalid HTML element name", bn_for_ctx) }
		}
	}

	encoded, werr := write_unverified(&tmp_doc, {}, sc_alloc, escape_attrs = true, start_ns = enclosing_ns)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be serialized as HTML")
	}
	defer delete(encoded, sc_alloc)

	s := string(encoded)
	if strings.has_prefix(s, "<_>") && strings.has_suffix(s, "</_>") { s = s[3 : len(s) - 4] }
	if ename != "" && len(s) > 0 {
		frag, ferr := build_fragment(transmute([]u8)s, {context_name = ename, context_namespace = enclosing_ns}, build_opts, sc_alloc)
		if ferr != nil { return edit.refuse(.Unspellable_Value, "value cannot read back in target HTML element", bn_for_ctx) }
		defer tape.destroy(&frag)
		again, aerr := write_unverified(&frag, {}, sc_alloc)
		if aerr != nil { return edit.refuse(.Unspellable_Value, "value does not round-trip in target HTML element", bn_for_ctx) }
		defer delete(again, sc_alloc)
		if string(again) != s { return edit.refuse(.Unspellable_Value, "value reads back as different HTML elements in target context", bn_for_ctx) }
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
