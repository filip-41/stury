package properties

import "base:runtime"
import "core:container/handle_map"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving Java `.properties` editing over `edit.Overlay` and `edit.splice_commit`.
// Preserves delimiters (`=`/`:`/space), line continuations, `#`/`!` comments, blank lines, and key order.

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
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Properties) or_return
	return commit_flat(ov, resolved, opts, allocator)
}

@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Properties) or_return
	res = commit_flat(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "K=", strip_nodes = 2) or_return
	return doc, res, nil
}

@(private = "file")
Edit_Cx :: struct {
	spec: Spec,
	opts: edit.Options,
}

@(private = "file")
PROP_COMMENT_SPEC :: edit.Line_Comment_Spec{
	prefix      = "#",
	alt_marker  = '!',
	indent_head = false,
}

@(private = "file")
prop_sep_has_delim :: proc "contextless" (sep: []u8) -> bool #no_bounds_check {
	for b in sep {
		if b == '=' || b == ':' {
			return true
		}
	}
	return false
}

// Extra `eol` count (beyond the 1 emitted for non-EOL endings / 0 for EOL endings) required after `tail`
// so a trailing line continuation (`\`, `\<LF>`, `\<CRLF>`, `\<CR>`) cannot swallow the next line.
@(private = "file")
prop_continuation_extra_eols :: proc "contextless" (tail: []u8, eol: string) -> int #no_bounds_check {
	n := len(tail)
	if n == 0 {
		return 0
	}
	before := n
	bare_cr := false
	if tail[n - 1] == '\n' {
		before = n - 2 if (n >= 2 && tail[n - 2] == '\r') else n - 1
	} else if tail[n - 1] == '\r' {
		before = n - 1
		bare_cr = true
	}
	bs := 0
	for p := before; p > 0 && tail[p - 1] == '\\'; p -= 1 {
		bs += 1
	}
	if bs % 2 == 0 {
		return 0
	}
	if bare_cr && len(eol) > 0 && eol[0] == '\n' {
		return 2
	}
	return 1
}

@(private = "file")
adjust_bare_key_value_splice :: proc(
	doc: ^tape.Document,
	kn, vn: tape.Node_Index,
	vbuf: ^[dynamic]u8,
	renamed: bool,
) -> (val_lo: u64, subtree_only: bool, err: edit.Error) {
	val_lo, _, _ = tape.node_raw_span(doc, vn)
	subtree_only = true
	if kn == tape.NO_NODE || doc.nodes[kn].role != .Key {
		return val_lo, subtree_only, nil
	}
	k_lo, k_hi, _ := tape.node_raw_span(doc, kn)
	if k_hi == val_lo && len(vbuf^) > 0 {
		if !renamed {
			bs := 0
			for p := k_hi; p > k_lo && doc.src[p - 1] == '\\'; p -= 1 {
				bs += 1
			}
			if bs % 2 == 1 {
				val_lo = k_hi - 1
			}
		}
		if _, ierr := inject_at(vbuf, 0, u8('=')); ierr != nil {
			return 0, false, ierr
		}
		subtree_only = false
	} else if k_hi < val_lo && val_lo <= u64(len(doc.src)) && len(vbuf^) > 0 && (vbuf^[0] == '=' || vbuf^[0] == ':') {
		// Whitespace-only separator: escape leading `=` / `:` so re-parsing does not consume it as delimiter.
		if !prop_sep_has_delim(doc.src[k_hi:val_lo]) {
			if _, ierr := inject_at(vbuf, 0, u8('\\')); ierr != nil {
				return 0, false, ierr
			}
			subtree_only = false
		}
	}
	return val_lo, subtree_only, nil
}

@(private = "file")
probe_prop_separator :: proc "contextless" (doc: ^tape.Document, base_list: []edit.Base_Member) -> string #no_bounds_check {
	if len(base_list) == 0 {
		return "="
	}
	// Candidates in deterministic tie-break order.
	seps := [5]string{"=", " = ", ": ", ":", " "}
	counts: [5]int
	limit := min(len(base_list), 16)
	for i in 0 ..< limit {
		bm := base_list[i]
		_, k_hi, _ := tape.node_raw_span(doc, bm.kn)
		v_lo, _, _ := tape.node_raw_span(doc, bm.vn)
		if v_lo <= k_hi || v_lo > u64(len(doc.src)) {
			continue
		}
		raw := string(doc.src[k_hi:v_lo])
		for s, si in seps {
			if raw == s {
				counts[si] += 1
				break
			}
		}
	}
	best := 0
	best_n := 0
	for c, si in counts {
		if c > best_n {
			best_n = c
			best = si
		}
	}
	return seps[best] if best_n > 0 else "="
}

@(private = "file")
check_prop_facts :: proc "contextless" (facts: []edit.Fact_Override) -> edit.Error {
	for f in facts {
		if f.kind == .Comment_Inline {
			return edit.refuse(.Fact_No_Place, "properties does not support inline comments")
		}
	}
	return nil
}

@(private = "file")
commit_flat :: proc(ov: ^Overlay, spec: Spec, opts: edit.Options, allocator: runtime.Allocator) -> (res: edit.Commit_Result, err: edit.Error) {
	cx := Edit_Cx{spec = spec, opts = opts}
	tc := edit.Text_Composer{
		target        = as(spec),
		extra_clean   = !opts.reflow,
		req_root      = .End,
		validate      = prop_edit_validate,
		validate_data = &cx,
		fast_emit     = prop_fast_emit,
		struct_emit   = prop_struct_emit,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file", require_results)
prop_base_key :: proc(doc: ^tape.Document, kn: tape.Node_Index, buf: ^[dynamic]u8) -> (out: string, err: runtime.Allocator_Error) {
	t := doc.nodes[kn]
	if t.spelling & (tape.SPELLING_DECODE | tape.SPELLING_LAX) == 0 {
		return string(tape.span_bytes(doc, t.lo, t.n)), nil
	}
	clear(buf)
	resize(buf, int(t.n) * 3 + 4) or_return
	if s, ok := text_decoded(doc.src, t, buf^[:], nil); ok {
		return s, nil
	}
	return string(tape.span_bytes(doc, t.lo, t.n)), nil
}

@(private = "file")
prop_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Edit_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
prop_spell_doc :: proc(user: rawptr, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	cx := (^Edit_Cx)(user)
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {
		target_format             = as(cx.spec),
		flags                     = {.Include_Root_Comments},
		keep_renamed_key_spelling = true,
	}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, wdrop, werr := write(&tmp_doc, cx.spec, {}, scratch)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "cannot spell document as properties", "properties write failed")
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return wdrop, nil
}

@(private = "file", require_results)
prop_spell_value :: proc(
	cx: ^Edit_Cx,
	ov: ^Overlay,
	h: edit.Handle,
	out: ^[dynamic]u8,
	scratch: runtime.Allocator,
) -> edit.Error {
	n, ok := edit.get_node(ov, h)
	if !ok {
		return edit.refuse(.Bad_Handle, "invalid handle in prop_spell_value")
	}
	ref_base := n.base
	if n.state == .Replaced && n.val.kind == .Raw {
		edit.validate_wrapped_raw_scalar(n.val.text, "K=", cx.spec, cx.opts.budget, build, "invalid properties raw value", ref_base, scratch) or_return
		append(out, n.val.text) or_return
		return nil
	}
	kind := edit.node_kind(ov, h)
	if kind == .Array || kind == .Object || kind == .Bytes {
		return edit.refuse(.Unspellable_Value, "properties supports flat scalar values only")
	}
	if n.state == .Replaced {
		if edit.append_replaced_primitive(n.val, out, ref_base, "properties cannot spell non-finite float") or_return {
			return nil
		}
		#partial switch n.val.kind {
		case .Null:
			return nil
		case .String:
			emit_escaped(out, n.val.text, is_key = false, ascii = false) or_return
			return nil
		}
	}
	tmp_doc := edit.materialize_subtree(ov, h, ref_base, {wrap_key = "K"}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, _, werr := write(&tmp_doc, cx.spec, {}, scratch)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "cannot spell value as properties", "properties write failed")
	}
	defer delete(encoded, scratch)
	val_bytes := encoded
	if len(val_bytes) >= 2 && val_bytes[0] == 'K' && val_bytes[1] == '=' {
		val_bytes = val_bytes[2:]
	}
	if len(val_bytes) > 0 && val_bytes[len(val_bytes) - 1] == '\n' {
		val_bytes = val_bytes[:len(val_bytes) - 1]
	}
	append(out, ..val_bytes) or_return
	return nil
}

@(private = "file")
prop_fast_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
) -> (ok: bool, err: edit.Error) {
	cx := (^Edit_Cx)(user)
	if cx.opts.reflow || doc.format != as(cx.spec) || .Held in doc.flags || .Dropped in doc.flags ||
	   len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return false, nil
	}
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n, _ in handle_map.dynamic_iterate(&it) {
		if len(n.facts) > 0 {
			clear(splices)
			return false, nil
		}
		if n.base == tape.ROOT {
			if n.state == .Replaced {
				clear(splices)
				return false, nil
			}
			continue
		}
		if n.state == .Replaced && n.has_edits {
			if n.base == tape.NO_NODE || doc.nodes[n.base].role != .Value {
				clear(splices)
				return false, nil
			}
			vbuf := make([dynamic]u8, scratch)
			prop_spell_value(cx, ov, n.handle, &vbuf, scratch) or_return
			_, val_hi, _ := tape.node_raw_span(doc, n.base)
			kn := (n.base - 1) if n.base > 0 else tape.NO_NODE
			val_lo, subtree_only := adjust_bare_key_value_splice(doc, kn, n.base, &vbuf, false) or_return
			if n.val.kind == .Raw {
				subtree_only = false
			}
			edit.push_splice(splices, val_lo, val_hi, vbuf[:], n.base, subtree_only = subtree_only) or_return
		}
	}
	return len(splices^) > 0, nil
}

@(private = "file")
prop_struct_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> edit.Error {
	cx := (^Edit_Cx)(user)
	same_format, need_reflow := edit.struct_root_needs_reflow(ov, doc, as(cx.spec), cx.opts.reflow)
	if need_reflow {
		return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties edit requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
	}
	root_node, _ := edit.get_node(ov, ov.root)

	order_err: edit.Error
	members, owned_keys := edit.effective_members(ov, ov.root, scratch, &order_err) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)
	if order_err != nil {
		return order_err
	}

	base_list, _ := edit.collect_base_members(doc, tape.ROOT, scratch, dups = .Group) or_return
	survived := make([]bool, len(base_list), scratch) or_return
	val_to_idx := make(map[tape.Node_Index]int, len(base_list), scratch) or_return
	surviving_keys := make(map[string]struct{}, max(len(members), 1), scratch) or_return
	kdec_buf := make([dynamic]u8, scratch)
	for bm, idx in base_list {
		val_to_idx[bm.vn] = idx
	}
	for m in members {
		if m.is_inserted {
			continue
		}
		if m.renamed {
			if idx, ok := val_to_idx[m.base_val]; ok {
				survived[idx] = true
			}
		} else {
			surviving_keys[m.key] = {}
		}
	}
	// Keep every occurrence of a key that is still present (matching `dotenv/edit.odin` for `.Last` formats).
	// A deleted key removes all its occurrences; a rename keeps only the targeted occurrence; a value edit
	// splices the targeted occurrence and leaves earlier duplicates untouched.
	for bm, idx in base_list {
		bk := prop_base_key(doc, bm.kn, &kdec_buf) or_return
		if bk in surviving_keys {
			survived[idx] = true
		}
	}

	bom_len := u64(spell.bom_length(doc.src))
	if len(root_node.facts) > 0 {
		check_prop_facts(root_node.facts[:]) or_return
		edit.emit_line_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, PROP_COMMENT_SPEC, splices, scratch) or_return
	}

	insert_buf := make([dynamic]u8, scratch)
	slots := make([dynamic]edit.Move_Slot, 0, len(members), scratch)
	ins_texts := make([dynamic][]u8, 0, 4, scratch)
	ins_sep := probe_prop_separator(doc, base_list[:])

	prev_base_idx := -1
	saw_insert := false
	need_move := false
	any_renamed := false
	resolved_bm := make([]int, len(members), scratch)
	for m, mi in members {
		resolved_bm[mi] = -1
		if m.is_inserted {
			if m.base_idx >= 0 {
				return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties structural edit requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
			}
			mn, has_ins := edit.get_node(ov, m.handle)
			has_ins_head := false
			if has_ins && len(mn.facts) > 0 {
				check_prop_facts(mn.facts[:]) or_return
				for f in mn.facts {
					if f.deleted { continue }
					if f.kind == .Comment {
						edit.validate_comment_lines(f.values, false) or_return
						has_ins_head = true
						continue
					}
					return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties inserted fact edit requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
				}
			}
			saw_insert = true
			line := make([dynamic]u8, scratch)
			if has_ins_head {
				edit.append_line_comments(&line, mn.facts[:], "#", nil, eol) or_return
			}
			emit_escaped(&line, m.key, is_key = true, ascii = false) or_return
			sep := "=" if (len(m.key) == 0 && !prop_sep_has_delim(transmute([]u8)ins_sep)) else ins_sep
			append(&line, sep) or_return
			val_start := len(line)
			prop_spell_value(cx, ov, m.handle, &line, scratch) or_return
			if !prop_sep_has_delim(transmute([]u8)sep) && len(line) > val_start && (line[val_start] == '=' || line[val_start] == ':') {
				inject_at(&line, val_start, u8('\\')) or_return
			}
			append(&line, eol) or_return
			ins_i := len(ins_texts)
			append(&ins_texts, line[:]) or_return
			append(&slots, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return
			append(&insert_buf, ..line[:]) or_return
			continue
		}

		bm_idx := m.base_idx
		if m.base_val != tape.NO_NODE {
			if idx, ok := val_to_idx[m.base_val]; ok {
				bm_idx = idx
			}
		}
		if bm_idx < 0 || bm_idx >= len(base_list) {
			return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties structural edit requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
		}
		if saw_insert || m.base_idx < prev_base_idx {
			need_move = true
		}
		if m.renamed {
			any_renamed = true
		}
		prev_base_idx = m.base_idx
		resolved_bm[mi] = bm_idx
		survived[bm_idx] = true
		append(&slots, edit.Move_Slot{base_idx = bm_idx}) or_return

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok && len(child.facts) > 0 {
				check_prop_facts(child.facts[:]) or_return
				if !edit.facts_only_comments(child.facts[:], false) {
					return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties fact edit requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
				}
			}
		}
	}

	if !need_move && any_renamed {
		// Under `.Last`, a rename onto a colliding key can invert logical vs physical last-occurrence order
		// when duplicate base keys moved a surviving key's physical winner after an earlier-seen key.
		Key_Span :: struct {
			last_phys, max_phys: int,
		}
		key_spans := make(map[string]Key_Span, max(len(members), 1), scratch) or_return
		ins_ord := 0
		for m, mi in members {
			phys := len(base_list) + ins_ord if m.is_inserted else resolved_bm[mi]
			if m.is_inserted {
				ins_ord += 1
			}
			ks := key_spans[m.key] or_else Key_Span{last_phys = -1, max_phys = -1}
			ks.last_phys = phys
			if phys > ks.max_phys {
				ks.max_phys = phys
			}
			key_spans[m.key] = ks
		}
		for _, ks in key_spans {
			if ks.last_phys < ks.max_phys {
				return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties duplicate-key rename collision requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
			}
		}
	}

	items := make([dynamic]edit.Byte_Range, 0, len(base_list) if need_move else 0, scratch)
	Del_Comment :: struct {
		base_idx: int,
		ins_idx:  int,
	}
	del_comments := make([dynamic]Del_Comment, 0, 0, scratch)
	if need_move {
		r := tape.Reader{doc = doc}
		c_chk, _, cerr := tape.children(r, tape.ROOT, scratch)
		if cerr != nil {
			return cerr
		}
		has_dups := !c_chk.once
		tape.destroy_children(&c_chk)
		if has_dups {
			return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties duplicate-key reorder requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
		}
		min_bound := bom_len
		for bm, idx in base_list {
			k_lo, _, _ := tape.node_raw_span(doc, bm.kn)
			_, val_hi, _ := tape.node_raw_span(doc, bm.vn)
			line_lo := max(edit.line_start(doc.src, k_lo), bom_len)
			head_lo := edit.leading_comment_line_lo(doc, bm.vn, line_lo, min_bound)
			item_hi := edit.next_line(doc.src, val_hi)
			if len(items) > 0 {
				prev_hi := items[len(items) - 1].hi
				if head_lo < prev_hi || !edit.range_only_ws(doc.src, prev_hi, head_lo) {
					return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, "properties reorder across floating comments requires --reflow", splices, dropped, scratch, cx, prop_spell_doc)
				}
			}
			if !survived[idx] && head_lo < line_lo {
				ins_i := len(ins_texts)
				append(&ins_texts, doc.src[head_lo:line_lo]) or_return
				append(&del_comments, Del_Comment{base_idx = idx, ins_idx = ins_i}) or_return
			}
			append(&items, edit.Byte_Range{lo = head_lo, hi = item_hi}) or_return
			min_bound = item_hi
		}
	}

	eof := u64(len(doc.src))
	last_bm_idx := len(base_list) - 1
	last_tail: []u8
	last_k_lo: u64
	if last_bm_idx >= 0 && survived[last_bm_idx] {
		last_bm := base_list[last_bm_idx]
		last_k_lo, _, _ = tape.node_raw_span(doc, last_bm.kn)
		_, lv_hi, _ := tape.node_raw_span(doc, last_bm.vn)
		if lv_hi == eof {
			last_tail = doc.src[last_k_lo:lv_hi]
		}
	}

	// Emit in-place comment edits, renames, and value edits (comments before renames so equal-offset
	// empty-key splices at line start order head comments before the renamed key).
	last_point_eof := false
	for m, mi in members {
		if m.is_inserted {
			continue
		}
		bm_idx := resolved_bm[mi]
		mn, has_n := edit.get_node(ov, m.handle)
		vbuf: [dynamic]u8
		has_val_edit := has_n && mn.state == .Replaced && mn.has_edits
		if has_val_edit {
			vbuf = make([dynamic]u8, scratch)
			prop_spell_value(cx, ov, m.handle, &vbuf, scratch) or_return
		}
		kbuf: [dynamic]u8
		k_lo, k_hi, _ := tape.node_raw_span(doc, base_list[bm_idx].kn)
		v_lo, v_hi, _ := tape.node_raw_span(doc, base_list[bm_idx].vn)
		if has_n && len(mn.facts) > 0 {
			edit.emit_line_comment_splices(doc, base_list[bm_idx].vn, mn.facts[:], k_lo, v_hi, false, eol, PROP_COMMENT_SPEC, splices, scratch) or_return
		}
		if m.renamed {
			kbuf = make([dynamic]u8, scratch)
			emit_escaped(&kbuf, m.key, is_key = true, ascii = false) or_return
			if len(kbuf) == 0 && (k_hi < v_lo && !prop_sep_has_delim(doc.src[k_hi:v_lo]) || k_hi == v_lo && len(vbuf) == 0) {
				append(&kbuf, u8('=')) or_return
			}
			rename_base := base_list[bm_idx].vn if k_lo == k_hi else base_list[bm_idx].kn
			edit.push_splice(splices, k_lo, k_hi, kbuf[:], rename_base, full_rewalk = true) or_return
		}
		if has_n && has_val_edit {
			_, mv_hi, _ := tape.node_raw_span(doc, m.base_val)
			mv_lo, subtree_only := adjust_bare_key_value_splice(doc, base_list[bm_idx].kn, m.base_val, &vbuf, m.renamed) or_return
			if mn.val.kind == .Raw {
				subtree_only = false
			}
			if bm_idx == last_bm_idx && mv_lo == eof && mv_hi == eof && len(vbuf) > 0 {
				last_point_eof = true
			}
			edit.push_splice(splices, mv_lo, mv_hi, vbuf[:], m.base_val, subtree_only = subtree_only) or_return
		}
		if bm_idx == last_bm_idx && len(last_tail) > 0 {
			if has_val_edit && len(vbuf) > 0 {
				last_tail = vbuf[:]
			} else if m.renamed && k_hi == v_lo && (has_val_edit || k_hi == v_hi) {
				last_tail = kbuf[:]
			} else if has_val_edit {
				last_tail = doc.src[last_k_lo:v_lo]
			}
		}
	}

	last_extra_eols := prop_continuation_extra_eols(last_tail, eol)
	orig_eol_stripped := len(last_tail) > 0 && eof > bom_len &&
		(doc.src[eof - 1] == '\n' || doc.src[eof - 1] == '\r') &&
		last_tail[len(last_tail) - 1] != '\n' && last_tail[len(last_tail) - 1] != '\r'

	if need_move && len(items) > 0 {
		for dc in del_comments {
			pos := len(slots)
			for s, si in slots {
				if !s.is_ins && s.base_idx > dc.base_idx {
					pos = si
					break
				}
			}
			inject_at(&slots, pos, edit.Move_Slot{is_ins = true, ins_idx = dc.ins_idx}) or_return
		}
		move_eols := last_extra_eols + (1 if (orig_eol_stripped && !last_point_eof) else 0)
		if move_eols > 0 {
			last_slot := -1
			for s, si in slots {
				if !s.is_ins && s.base_idx == last_bm_idx {
					last_slot = si
					break
				}
			}
			if last_slot >= 0 && last_slot + 1 < len(slots) {
				eol_buf := make([dynamic]u8, 0, move_eols * len(eol), scratch) or_return
				for _ in 0 ..< move_eols {
					append(&eol_buf, eol) or_return
				}
				ins_i := len(ins_texts)
				append(&ins_texts, eol_buf[:]) or_return
				inject_at(&slots, last_slot + 1, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return
				last_extra_eols = 0
				orig_eol_stripped = false
			} else if last_slot < 0 {
				last_extra_eols = 0
				orig_eol_stripped = false
			}
		}
		lead_buf := make([dynamic]u8, scratch)
		first_lo := items[0].lo
		w := 0
		for sp in splices^ {
			if sp.lo == first_lo && sp.hi == first_lo && sp.base_node == tape.ROOT && len(sp.moves) == 0 && .End_Insert not_in sp.flags {
				append(&lead_buf, ..sp.text) or_return
				continue
			}
			splices^[w] = sp
			w += 1
		}
		resize(splices, w)
		edit.emit_line_reorder_moves(doc.src, items[:], slots[:], ins_texts[:], eol, tape.ROOT, survived[len(items) - 1], splices, scratch, leading_text = lead_buf[:]) or_return
		clear(&insert_buf)
	} else {
		for bm, idx in base_list {
			if survived[idx] {
				continue
			}
			k_lo, _, _ := tape.node_raw_span(doc, bm.kn)
			_, v_hi, _ := tape.node_raw_span(doc, bm.vn)
			ls := max(edit.line_start(doc.src, k_lo), bom_len)
			le := edit.next_line(doc.src, v_hi)
			edit.push_splice(splices, ls, le, nil, bm.vn, full_rewalk = true) or_return
		}
	}

	head_buf := make([dynamic]u8, scratch)
	foot_buf := make([dynamic]u8, scratch)
	if len(splices^) > 0 {
		w := 0
		for sp in splices^ {
			if sp.lo == eof && sp.hi == eof && sp.base_node == tape.ROOT && len(sp.moves) == 0 {
				if .End_Insert in sp.flags {
					txt := sp.text
					if len(eol) > 0 && len(txt) >= len(eol) && string(txt[:len(eol)]) == eol {
						txt = txt[len(eol):]
					}
					append(&foot_buf, ..txt) or_return
					continue
				}
				append(&head_buf, ..sp.text) or_return
				continue
			}
			splices^[w] = sp
			w += 1
		}
		resize(splices, w)
	}
	if len(insert_buf) > 0 || len(foot_buf) > 0 {
		point_buf := make([dynamic]u8, scratch)
		_ = edit.extract_point_splices_suffix(splices, eof, &point_buf) or_return
		full_eof := make([dynamic]u8, scratch)
		append(&full_eof, ..point_buf[:]) or_return
		append(&full_eof, ..head_buf[:]) or_return
		if (edit.need_leading_eol(doc.src, splices^[:], eof, bom_len) || orig_eol_stripped) && (len(point_buf) > 0 || len(full_eof) == 0) {
			append(&full_eof, eol) or_return
		}
		for _ in 0 ..< last_extra_eols {
			append(&full_eof, eol) or_return
		}
		append(&full_eof, ..insert_buf[:]) or_return
		append(&full_eof, ..foot_buf[:]) or_return
		edit.push_splice(splices, eof, eof, full_eof[:], tape.ROOT, full_rewalk = true, end_insert = true) or_return
	} else if len(head_buf) > 0 {
		edit.push_splice(splices, eof, eof, head_buf[:], tape.ROOT) or_return
	}
	return nil
}
