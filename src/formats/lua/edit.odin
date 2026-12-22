package lua

import "base:runtime"
import "core:bytes"
import "core:container/handle_map"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving data-only Lua 5.4 editing over `edit.Overlay` and `edit.splice_commit`.
// Supports in-place scalar/value edits, key renames, deletions, insertions, and line reorders
// across bare top-level assignments AND nested `{ ... }` tables/arrays without `--reflow`,
// while placing `.@comment_inline` safely after trailing `,`/`;`.

Overlay :: edit.Overlay

edit_init :: edit.init
edit_destroy :: edit.destroy

@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Lua) or_return
	return commit_lua(ov, resolved, opts, allocator)
}

@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Lua) or_return
	res = commit_lua(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "return ", strip_nodes = 1) or_return
	return doc, res, nil
}

@(private = "file")
Edit_Cx :: struct {
	spec:        Spec,
	opts:        edit.Options,
	eol:         string,
	bom_len:     u64,
	same_format: bool,
	dropped:     ^tape.Facts,
}

@(private = "file")
LUA_COMMENT_SPEC :: edit.Line_Comment_Spec{
	prefix            = "--",
	indent_head       = true,
	check_inline_tail = true,
}

@(private = "file")
LUA_STYLE_SPEC :: edit.Style_Spec{
	syntax          = {.Dash_Comments, .Quote_Styles, .Align_Eq, .Trim_Sel_Comma},
	trail_comma_all = true,
}

@(private = "file")
commit_lua :: proc(ov: ^Overlay, spec: Spec, opts: edit.Options, allocator: runtime.Allocator) -> (res: edit.Commit_Result, err: edit.Error) {
	cx := Edit_Cx{spec = spec, opts = opts}
	tc := edit.Text_Composer{
		target        = as(spec),
		extra_clean   = !opts.reflow,
		req_root      = .End,
		validate      = lua_edit_validate,
		validate_data = &cx,
		fast_emit     = lua_fast_emit,
		struct_emit   = lua_struct_emit,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
lua_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Edit_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
lua_spell_doc :: proc(user: rawptr, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	cx := (^Edit_Cx)(user)
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {
		target_format             = as(cx.spec),
		flags                     = {.Include_Root_Comments},
		keep_renamed_key_spelling = true,
	}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, wdrop, werr := write(&tmp_doc, cx.spec, {indent = cx.opts.indent}, scratch)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "cannot spell document as Lua", "Lua write failed")
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return wdrop, nil
}

@(private = "file")
lua_spell_key :: proc(key: string, out: ^[dynamic]u8) -> edit.Error {
	if is_valid_ident(key) {
		append(out, key) or_return
		return nil
	}
	append(out, '[') or_return
	emit_lua_string(out, key, .Double, false) or_return
	append(out, ']') or_return
	return nil
}

@(private = "file", require_results)
lua_spell_value :: proc(
	cx: ^Edit_Cx,
	ov: ^Overlay,
	h: edit.Handle,
	out: ^[dynamic]u8,
	scratch: runtime.Allocator,
	indent: u8 = 0,
	tab := false,
) -> edit.Error {
	n, ok := edit.get_node(ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid handle in lua_spell_value")
	}
	ref_base := n.base
	if n.state == .Replaced && n.val.kind == .Raw {
		edit.validate_wrapped_raw_scalar(n.val.text, "return ", cx.spec, cx.opts.budget, build, "raw Lua fragment must be a single value", ref_base, scratch, allow_containers = true) or_return
		append(out, n.val.text) or_return
		return nil
	}
	if n.state == .Replaced {
		if edit.append_replaced_primitive(n.val, out, ref_base, "non-finite float cannot be represented in Lua") or_return {
			return nil
		}
		#partial switch n.val.kind {
		case .Null:
			append(out, "nil") or_return
			return nil
		case .String:
			st := tape.Style.Double
			if exp_st, has_exp := edit.explicit_style(n); has_exp {
				st = exp_st
			} else if ref_base != tape.NO_NODE && ov.base != nil {
				bs := tape.style(ov.base, ref_base)
				if bs == .Single || bs == .Double || bs == .Literal {
					st = bs
				}
			}
			emit_lua_string(out, n.val.text, st, false) or_return
			return nil
		case .Bytes:
			return edit.refuse(.Unspellable_Value, "bytes cannot be represented in Lua")
		}
	}
	tmp_doc := edit.materialize_subtree(ov, h, ref_base, {}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, _, werr := write(&tmp_doc, cx.spec, {indent = indent, tab = tab}, scratch)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "cannot spell value as Lua", "Lua write failed")
	}
	defer delete(encoded, scratch)
	val_bytes := encoded
	if len(val_bytes) >= 7 && string(val_bytes[:7]) == "return " {
		val_bytes = val_bytes[7:]
	}
	if len(val_bytes) > 0 && val_bytes[len(val_bytes) - 1] == '\n' {
		val_bytes = val_bytes[:len(val_bytes) - 1]
	}
	append(out, ..val_bytes) or_return
	return nil
}

@(private = "file")
append_indented :: proc(out: ^[dynamic]u8, text, indent: []u8, eol: string) -> runtime.Allocator_Error {
	i := 0
	line_idx := 0
	for i < len(text) {
		nl := bytes.index_byte(text[i:], '\n')
		le := (i + nl) if nl >= 0 else len(text)
		ce := le - 1 if (le > i && text[le - 1] == '\r') else le
		if line_idx > 0 && ce > i && len(indent) > 0 {
			append(out, ..indent) or_return
		}
		append(out, ..text[i:ce]) or_return
		if nl < 0 {
			break
		}
		append(out, eol) or_return
		i = le + 1
		line_idx += 1
	}
	return nil
}

// Advances past horizontal whitespace and an optional trailing `,` or `;` entry separator
// so added `.@comment_inline` comments never comment out the table delimiter.
@(private = "file")
lua_inline_anchor :: proc "contextless" (src: []u8, val_hi: u64) -> u64 #no_bounds_check {
	p := edit.skip_hws(src, val_hi, u64(len(src)))
	if p < u64(len(src)) && (src[p] == ',' || src[p] == ';') {
		return p + 1
	}
	return val_hi
}

@(private = "file")
lua_emit_node_comments :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	facts: []edit.Fact_Override,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
) -> edit.Error {
	if len(facts) == 0 {
		return nil
	}
	val_lo, val_hi, _ := edit.node_byte_span(doc, node)
	head_anchor := val_lo
	if node > 0 && doc.nodes[node - 1].role == .Key {
		head_anchor, _, _ = edit.node_byte_span(doc, node - 1)
	}
	inline_anchor := lua_inline_anchor(doc.src, val_hi)
	return edit.emit_line_comment_splices(doc, node, facts, head_anchor, inline_anchor, false, eol, LUA_COMMENT_SPEC, splices, scratch)
}

@(private = "file")
lua_is_bare_top_root :: proc "contextless" (doc: ^tape.Document) -> bool #no_bounds_check {
	return len(doc.nodes) > 0 && doc.nodes[tape.ROOT].kind == .Object &&
		doc.nodes[tape.ROOT].lo == 0 && (len(doc.src) == 0 || doc.src[0] != '{')
}

@(private = "file")
lua_has_pos_and_keyed :: proc "contextless" (doc: ^tape.Document, container: tape.Node_Index) -> (has_pos, has_keyed: bool) {
	if doc.nodes[container].kind != .Object {
		return true, false
	}
	end := tape.node_after(doc, container)
	for k := container + 1; k < end; {
		kn := doc.nodes[k]
		if kn.role == .Key && (kn.spelling & tape.SPELLING_PLACED) != 0 && kn.n == 0 {
			has_pos = true
		} else {
			has_keyed = true
		}
		vn := tape.node_after(doc, k)
		k = tape.node_after(doc, vn)
	}
	return has_pos, has_keyed
}

@(private = "file")
lua_child_indent :: proc(doc: ^tape.Document, container: tape.Node_Index, st: edit.Sibling_Style, scratch: runtime.Allocator) -> (child_ind, close_ind: []u8, err: runtime.Allocator_Error) {
	if container == tape.ROOT && lua_is_bare_top_root(doc) {
		return nil, nil, nil
	}
	c_lo, _, _ := edit.node_byte_span(doc, container)
	parent_ind := transmute([]u8)edit.line_indent(doc.src, c_lo)
	step_buf: [16]u8 = ---
	step_n := int(st.indent_width) if st.indent_width > 0 else (1 if st.indent_char == '\t' else 2)
	step_n = min(step_n, len(step_buf))
	ch := st.indent_char if st.indent_char != 0 else ' '
	for i in 0 ..< step_n {
		step_buf[i] = ch
	}
	buf := make([]u8, len(parent_ind) + step_n, scratch) or_return
	copy(buf[:len(parent_ind)], parent_ind)
	copy(buf[len(parent_ind):], step_buf[:step_n])
	return buf, parent_ind, nil
}

@(private = "file")
lua_format_entry :: proc(
	cx: ^Edit_Cx,
	ov: ^Overlay,
	is_obj: bool,
	key: string,
	h: edit.Handle,
	child_ind: []u8,
	st: edit.Sibling_Style,
	trailing_sep: bool,
	out: ^[dynamic]u8,
	scratch: runtime.Allocator,
) -> edit.Error {
	n, has_n := edit.get_node(ov, h)
	if has_n && len(n.facts) > 0 {
		for f in n.facts {
			if f.deleted { continue }
			if f.kind == .Comment {
				edit.validate_comment_lines(f.values, false) or_return
				edit.append_comment_lines(out, f.values, f.padded, "--", child_ind, cx.eol) or_return
			} else if f.kind != .Comment_Inline && f.kind != .Style {
				return edit.refuse(.Fact_No_Place, "Lua inserted fact requires --reflow")
			}
		}
	}
	if len(child_ind) > 0 {
		append(out, ..child_ind) or_return
	}
	if is_obj {
		lua_spell_key(key, out) or_return
		append(out, " = ") or_return
	}
	vbuf := make([dynamic]u8, scratch)
	ind := st.indent_width if st.indent_width > 0 else 2
	lua_spell_value(cx, ov, h, &vbuf, scratch, indent = ind, tab = st.indent_char == '\t') or_return
	append_indented(out, vbuf[:], child_ind, cx.eol) or_return
	if trailing_sep {
		append(out, ',') or_return
	}
	if has_n && len(n.facts) > 0 {
		emitted := false
		for f in n.facts {
			if f.deleted || f.kind != .Comment_Inline || len(f.values) == 0 {
				continue
			}
			edit.validate_comment_lines(f.values, true) or_return
			if emitted {
				cx.dropped^ += {.Comment_Inline}
				break
			}
			append(out, " --") or_return
			if f.padded && len(f.values[0]) > 0 {
				append(out, ' ') or_return
			}
			append(out, f.values[0]) or_return
			emitted = true
		}
	}
	append(out, cx.eol) or_return
	return nil
}

@(private = "file")
lua_item_range :: proc(doc: ^tape.Document, kn, vn: tape.Node_Index, min_bound: u64, is_bare_root: bool) -> (item_lo, line_lo, item_hi, sep_pos: u64, ok: bool) #no_bounds_check {
	src := doc.src
	slen := u64(len(src))
	k_lo := u64(0)
	if kn != tape.NO_NODE {
		k_lo, _, ok = edit.node_byte_span(doc, kn)
		if !ok { return }
		if k_lo > min_bound && src[k_lo - 1] == '[' {
			k_lo -= 1
		}
	}
	v_lo, v_hi, vok := edit.node_byte_span(doc, vn)
	if !vok { return }
	anchor_lo := k_lo if kn != tape.NO_NODE else v_lo
	line_lo = max(edit.line_start(src, anchor_lo), min_bound)
	head_lo := edit.leading_comment_line_lo(doc, vn, line_lo, min_bound)

	p := edit.skip_hws(src, v_hi, slen)
	sep_pos = 0
	if p < slen && (src[p] == ',' || src[p] == ';') {
		sep_pos = p + 1
		p = edit.skip_hws(src, p + 1, slen)
	}
	// Include same-line `-- ...` inline comment.
	end_p := p
	if p + 1 < slen && src[p] == '-' && src[p + 1] == '-' {
		ce := p + 2
		for ce < slen && src[ce] != '\n' && src[ce] != '\r' {
			ce += 1
		}
		end_p = ce
	}
	if !is_bare_root && end_p < slen && src[end_p] != '\n' && src[end_p] != '\r' {
		return head_lo, line_lo, end_p, sep_pos, false
	}
	item_hi = edit.next_line(src, end_p)
	return head_lo, line_lo, item_hi, sep_pos, true
}

@(private = "file")
lua_fast_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
) -> (ok: bool, err: edit.Error) {
	cx := (^Edit_Cx)(user)
	if cx.opts.reflow || doc.format != as(cx.spec) || .Held in doc.flags || .Dropped in doc.flags || len(doc.nodes) == 0 {
		return false, nil
	}
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if len(n.facts) > 0 {
			clear(splices)
			return false, nil
		}
		if n.state == .Replaced && n.has_edits {
			if n.base == tape.NO_NODE || n.base == tape.ROOT {
				clear(splices)
				return false, nil
			}
			bn := doc.nodes[n.base]
			if bn.role != .Value || bn.kind >= .Array {
				clear(splices)
				return false, nil
			}
			vbuf := make([dynamic]u8, scratch)
			lua_spell_value(cx, ov, n.handle, &vbuf, scratch) or_return
			val_lo, val_hi, _ := edit.node_byte_span(doc, n.base)
			edit.push_splice(splices, val_lo, val_hi, vbuf[:], n.base, subtree_only = n.val.kind != .Raw) or_return
		}
	}
	return len(splices^) > 0, nil
}

@(private = "file")
lua_emit_container :: proc(
	cx: ^Edit_Cx,
	ov: ^Overlay,
	doc: ^tape.Document,
	container_h: edit.Handle,
	container_base: tape.Node_Index,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
) -> (ok: bool, err: edit.Error) {
	is_bare_root := container_base == tape.ROOT && lua_is_bare_top_root(doc)
	is_obj := doc.nodes[container_base].kind == .Object

	if is_obj {
		hp, hk := lua_has_pos_and_keyed(doc, container_base)
		if hp && hk {
			return false, nil
		}
	}

	Slot_View :: struct {
		key:         string,
		handle:      edit.Handle,
		base_idx:    int,
		base_key:    tape.Node_Index,
		base_val:    tape.Node_Index,
		is_inserted: bool,
		renamed:     bool,
	}

	order_err: edit.Error
	slots := make([dynamic]Slot_View, 0, 8, scratch)
	owned_keys := ""
	members: []edit.Effective_Member
	elems: []edit.Effective_Element
	defer {
		if is_obj {
			edit.destroy_effective_members(members, owned_keys, scratch)
		} else {
			delete(elems, scratch)
		}
	}
	if is_obj {
		members, owned_keys = edit.effective_members(ov, container_h, scratch, &order_err) or_return
		if order_err != nil { return false, order_err }
		for m in members {
			append(&slots, Slot_View{
				key         = m.key,
				handle      = m.handle,
				base_idx    = m.base_idx,
				base_key    = m.base_key,
				base_val    = m.base_val,
				is_inserted = m.is_inserted,
				renamed     = m.renamed,
			}) or_return
		}
	} else {
		elems = edit.effective_elements(ov, container_h, scratch, &order_err) or_return
		if order_err != nil { return false, order_err }
		for el in elems {
			append(&slots, Slot_View{
				handle      = el.handle,
				base_idx    = el.base_idx,
				base_val    = el.base,
				is_inserted = el.is_inserted,
			}) or_return
		}
	}

	// Collect physical base children.
	Base_Entry :: struct { kn, vn: tape.Node_Index }
	base_list := make([dynamic]Base_Entry, 0, 8, scratch)
	end_idx := tape.node_after(doc, container_base)
	for cur := container_base + 1; cur < end_idx; {
		if is_obj {
			vn := tape.node_after(doc, cur)
			append(&base_list, Base_Entry{kn = cur, vn = vn}) or_return
			cur = tape.node_after(doc, vn)
		} else {
			append(&base_list, Base_Entry{kn = tape.NO_NODE, vn = cur}) or_return
			cur = tape.node_after(doc, cur)
		}
	}

	// Check if container is structurally unchanged (only child value/comment edits).
	has_struct_change := false
	survived := make([]bool, len(base_list), scratch) or_return
	val_to_idx := make(map[tape.Node_Index]int, max(len(base_list), 1), scratch) or_return
	for be, idx in base_list {
		val_to_idx[be.vn] = idx
	}
	prev_idx := -1
	saw_ins := false
	need_move := false
	resolved_bm := make([]int, len(slots), scratch)
	for sl, si in slots {
		resolved_bm[si] = -1
		if sl.is_inserted {
			has_struct_change = true
			saw_ins = true
			continue
		}
		bm_idx := sl.base_idx
		if sl.base_val != tape.NO_NODE {
			if idx, found := val_to_idx[sl.base_val]; found {
				bm_idx = idx
			}
		}
		if bm_idx < 0 || bm_idx >= len(base_list) {
			return false, nil
		}
		resolved_bm[si] = bm_idx
		survived[bm_idx] = true
		if sl.renamed {
			has_struct_change = true
		}
		if saw_ins || sl.base_idx < prev_idx {
			need_move = true
			has_struct_change = true
		}
		prev_idx = sl.base_idx
	}
	for s in survived {
		if !s {
			has_struct_change = true
			break
		}
	}

	if !has_struct_change {
		// Recurse into existing children cleanly.
		for sl, si in slots {
			bm_idx := resolved_bm[si]
			be := base_list[bm_idx]
			ch, has_ch := edit.get_node(ov, sl.handle)
			if !has_ch {
				continue
			}
			if ch.state == .Container_Delta && ch.base != tape.NO_NODE {
				cok := lua_emit_container(cx, ov, doc, sl.handle, ch.base, splices, scratch) or_return
				if !cok {
					return false, nil
				}
				if len(ch.facts) > 0 {
					lua_emit_node_comments(doc, be.vn, ch.facts[:], cx.eol, splices, scratch) or_return
				}
			} else if ch.state == .Replaced && ch.has_edits {
				vbuf := make([dynamic]u8, scratch)
				lua_spell_value(cx, ov, sl.handle, &vbuf, scratch) or_return
				val_lo, val_hi, _ := edit.node_byte_span(doc, be.vn)
				edit.push_splice(splices, val_lo, val_hi, vbuf[:], be.vn, subtree_only = ch.val.kind != .Raw) or_return
				if len(ch.facts) > 0 {
					lua_emit_node_comments(doc, be.vn, ch.facts[:], cx.eol, splices, scratch) or_return
				}
			} else if len(ch.facts) > 0 {
				lua_emit_node_comments(doc, be.vn, ch.facts[:], cx.eol, splices, scratch) or_return
			}
		}
		return true, nil
	}

	// Empty table structural edit or flow single-line table -> let caller reflow/refuse.
	c_lo, c_hi, _ := edit.node_byte_span(doc, container_base)
	if !is_bare_root && bytes.index_byte(doc.src[c_lo:c_hi], '\n') < 0 && len(base_list) > 0 {
		return false, nil
	}

	st := edit.probe_sibling_style(doc, LUA_STYLE_SPEC, container_base, nil, nil, c_lo, c_hi, scratch)
	if st.eol == "" {
		st.eol = cx.eol
	}
	child_ind, close_ind := lua_child_indent(doc, container_base, st, scratch) or_return
	use_trailing := !is_bare_root && (st.trailing_comma || len(base_list) == 0)
	if !is_bare_root && len(base_list) > 0 {
		if hc, vs := edit.container_has_trailing_comma(doc, LUA_STYLE_SPEC, container_base); vs {
			use_trailing = hc
		}
	}

	min_bound := cx.bom_len if is_bare_root else (c_lo + 1)
	ranges := make([dynamic]edit.Byte_Range, 0, len(base_list), scratch)
	seps := make([]u64, len(base_list), scratch)
	line_los := make([]u64, len(base_list), scratch)
	all_line_clean := true
	for be, idx in base_list {
		hlo, llo, ihi, sp, clean := lua_item_range(doc, be.kn, be.vn, min_bound, is_bare_root)
		if !clean {
			all_line_clean = false
			break
		}
		if len(ranges) > 0 && (hlo < ranges[len(ranges) - 1].hi || !edit.range_only_ws(doc.src, ranges[len(ranges) - 1].hi, hlo)) {
			all_line_clean = false
			break
		}
		append(&ranges, edit.Byte_Range{lo = hlo, hi = ihi}) or_return
		line_los[idx] = llo
		seps[idx] = sp
		min_bound = ihi
	}
	if !all_line_clean {
		return false, nil
	}

	// Refuse duplicate-key reorder surgically (matches `dotenv`).
	if need_move && is_obj {
		r := tape.Reader{doc = doc}
		c_chk, _, cerr := tape.children(r, container_base, scratch)
		if cerr != nil { return false, cerr }
		has_dups := !c_chk.once
		tape.destroy_children(&c_chk)
		if has_dups { return false, nil }
	}

	// Emit inner edits on surviving entries.
	for sl, si in slots {
		if sl.is_inserted { continue }
		bm_idx := resolved_bm[si]
		be := base_list[bm_idx]
		if sl.renamed && is_obj {
			k_lo, k_hi, _ := edit.node_byte_span(doc, be.kn)
			lp := k_lo
			for lp > 0 && (doc.src[lp - 1] == ' ' || doc.src[lp - 1] == '\t') { lp -= 1 }
			if lp > 0 && doc.src[lp - 1] == '[' {
				k_lo = lp - 1
				rp := k_hi
				for rp < u64(len(doc.src)) && (doc.src[rp] == ' ' || doc.src[rp] == '\t') { rp += 1 }
				if rp < u64(len(doc.src)) && doc.src[rp] == ']' {
					k_hi = rp + 1
				}
			}
			kbuf := make([dynamic]u8, scratch)
			lua_spell_key(sl.key, &kbuf) or_return
			edit.push_splice(splices, k_lo, k_hi, kbuf[:], be.kn, full_rewalk = true) or_return
		}
		ch, has_ch := edit.get_node(ov, sl.handle)
		if !has_ch { continue }
		if ch.state == .Container_Delta && ch.base != tape.NO_NODE {
			cok := lua_emit_container(cx, ov, doc, sl.handle, ch.base, splices, scratch) or_return
			if !cok {
				return false, nil
			}
			if len(ch.facts) > 0 {
				lua_emit_node_comments(doc, be.vn, ch.facts[:], cx.eol, splices, scratch) or_return
			}
		} else if ch.state == .Replaced && ch.has_edits {
			vbuf := make([dynamic]u8, scratch)
			lua_spell_value(cx, ov, sl.handle, &vbuf, scratch, indent = st.indent_width if st.indent_width > 0 else 2, tab = st.indent_char == '\t') or_return
			val_lo, val_hi, _ := edit.node_byte_span(doc, be.vn)
			edit.push_splice(splices, val_lo, val_hi, vbuf[:], be.vn, subtree_only = ch.val.kind != .Raw) or_return
			if len(ch.facts) > 0 {
				lua_emit_node_comments(doc, be.vn, ch.facts[:], cx.eol, splices, scratch) or_return
			}
		} else if len(ch.facts) > 0 {
			lua_emit_node_comments(doc, be.vn, ch.facts[:], cx.eol, splices, scratch) or_return
		}
	}

	if need_move && len(ranges) > 0 {
		// Ensure every surviving non-final base item has a `,` before moving inside a table constructor.
		if !is_bare_root {
			for sl, si in slots {
				if sl.is_inserted { continue }
				bm_idx := resolved_bm[si]
				want_sep := use_trailing || si < len(slots) - 1
				if want_sep && seps[bm_idx] == 0 {
					_, v_hi, _ := edit.node_byte_span(doc, base_list[bm_idx].vn)
					edit.push_splice(splices, v_hi, v_hi, transmute([]u8)string(","), base_list[bm_idx].vn, full_rewalk = true) or_return
				}
			}
		}
		move_slots := make([dynamic]edit.Move_Slot, 0, len(slots), scratch)
		ins_texts := make([dynamic][]u8, 0, 4, scratch)
		for sl, si in slots {
			if sl.is_inserted {
				ibuf := make([dynamic]u8, scratch)
				lua_format_entry(cx, ov, is_obj, sl.key, sl.handle, child_ind, st, !is_bare_root && (use_trailing || si < len(slots) - 1), &ibuf, scratch) or_return
				ins_i := len(ins_texts)
				append(&ins_texts, ibuf[:]) or_return
				append(&move_slots, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return
			} else {
				append(&move_slots, edit.Move_Slot{base_idx = resolved_bm[si]}) or_return
			}
		}
		edit.emit_line_reorder_moves(doc.src, ranges[:], move_slots[:], ins_texts[:], cx.eol, container_base, survived[len(ranges) - 1], splices, scratch) or_return
		return true, nil
	}

	// Non-move structural edits: deletions + tail insertions.
	for _, idx in base_list {
		if survived[idx] { continue }
		edit.push_splice(splices, ranges[idx].lo, ranges[idx].hi, nil, base_list[idx].vn, full_rewalk = true) or_return
	}

	insert_buf := make([dynamic]u8, scratch)
	ins_count := 0
	for sl in slots {
		if sl.is_inserted { ins_count += 1 }
	}
	if ins_count > 0 {
		// Inside a `{ ... }` table, ensure the last surviving base entry ends with `,`.
		if !is_bare_root {
			for idx := len(base_list) - 1; idx >= 0; idx -= 1 {
				if survived[idx] {
					if seps[idx] == 0 {
						_, v_hi, _ := edit.node_byte_span(doc, base_list[idx].vn)
						edit.push_splice(splices, v_hi, v_hi, transmute([]u8)string(","), base_list[idx].vn, full_rewalk = true) or_return
					}
					break
				}
			}
		}
		emitted := 0
		for sl in slots {
			if !sl.is_inserted { continue }
			emitted += 1
			trailing := !is_bare_root && (use_trailing || emitted < ins_count)
			lua_format_entry(cx, ov, is_obj, sl.key, sl.handle, child_ind, st, trailing, &insert_buf, scratch) or_return
		}
		if is_bare_root {
			eof := u64(len(doc.src))
			full_eof := make([dynamic]u8, scratch)
			if edit.need_leading_eol(doc.src, splices^[:], eof, cx.bom_len) {
				append(&full_eof, cx.eol) or_return
			}
			append(&full_eof, ..insert_buf[:]) or_return
			edit.push_splice(splices, eof, eof, full_eof[:], tape.ROOT, full_rewalk = true, end_insert = true) or_return
		} else {
			close_pos := c_hi - 1
			ls := edit.line_start(doc.src, close_pos)
			ins_pos := ls if (ls > c_lo && edit.range_only_ws(doc.src, ls, close_pos)) else close_pos
			final_buf := make([dynamic]u8, scratch)
			if ins_pos == close_pos && len(base_list) == 0 {
				append(&final_buf, cx.eol) or_return
			} else if ins_pos == close_pos && doc.src[close_pos - 1] != '\n' {
				append(&final_buf, cx.eol) or_return
			}
			append(&final_buf, ..insert_buf[:]) or_return
			if ins_pos == close_pos && len(close_ind) > 0 {
				append(&final_buf, ..close_ind) or_return
			}
			edit.push_splice(splices, ins_pos, ins_pos, final_buf[:], container_base, full_rewalk = true) or_return
		}
	}
	return true, nil
}

@(private = "file")
lua_struct_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> edit.Error {
	cx := (^Edit_Cx)(user)
	cx.eol = eol
	cx.bom_len = u64(spell.bom_length(doc.src))
	cx.dropped = dropped
	same_format, need_reflow := edit.struct_root_needs_reflow(ov, doc, as(cx.spec), cx.opts.reflow)
	cx.same_format = same_format
	if need_reflow {
		return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "Lua structural edit requires --reflow", splices, dropped, scratch, cx, lua_spell_doc)
	}
	root_node, _ := edit.get_node(ov, ov.root)
	if len(root_node.facts) > 0 {
		edit.emit_line_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, LUA_COMMENT_SPEC, splices, scratch) or_return
	}
	if doc.nodes[tape.ROOT].kind >= .Array {
		ok := lua_emit_container(cx, ov, doc, ov.root, tape.ROOT, splices, scratch) or_return
		if !ok {
			clear(splices)
			return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "Lua structural edit requires --reflow", splices, dropped, scratch, cx, lua_spell_doc)
		}
	} else if root_node.state == .Replaced && root_node.has_edits {
		vbuf := make([dynamic]u8, scratch)
		lua_spell_value(cx, ov, ov.root, &vbuf, scratch) or_return
		val_lo, val_hi, _ := edit.node_byte_span(doc, tape.ROOT)
		edit.push_splice(splices, val_lo, val_hi, vbuf[:], tape.ROOT, subtree_only = root_node.val.kind != .Raw) or_return
	}
	return nil
}
