package ini

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/codec/config"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Lossless byte-preserving INI editing over `edit.Overlay`:
// - Clean overlay -> verbatim pass-through.
// - Modified scalar values (global or inside `[section]`) -> minimal byte splice preserving
//   indentation, `:` vs `=` separator, comments, blank lines, and all untouched sections byte-for-byte.
// - Key rename, delete, or append-insert (in root or inside `[section]`) -> minimal byte splice.
// - Section insert/delete/reorder, positional insert, fact edits, cross-format, or `--reflow` ->
//   clean full-document spell via `edit.materialize_subtree` + `ini.write`.

Overlay :: edit.Overlay
Handle :: edit.Handle
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

// Commits `ov` to INI bytes, preserving untouched regions verbatim whenever possible.
@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Ini) or_return
	return commit_ini(ov, resolved, opts, allocator)
}

// Commits `ov` and returns both the new `tape.Document` and the `Commit_Result`.
@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := Edit_Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, ID, Spec.Ini) or_return
	res = commit_ini(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "v = ", strip_nodes = 2) or_return
	return doc, res, nil
}

@(private = "file")
Ini_Edit_Cx :: struct {
	spec: Spec,
	opts: Edit_Options,
}

@(private = "file")
ini_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Ini_Edit_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
ini_value_span :: proc "contextless" (src: []u8, tok: tape.Token) -> (lo, hi: u64) {
	head, tail := bounds(src, tok)
	return tok.lo - u64(head), tok.lo + u64(tok.n) + u64(tail)
}

@(private = "file")
ini_spell_key :: proc(key: string, out: ^[dynamic]u8) -> edit.Error {
	if !is_valid_ini_key(key) {
		return edit.refuse(.Bad_Name, "invalid INI key name")
	}
	append(out, key) or_return
	return nil
}

// Spells a newly inserted `[section]` block from overlay handle `h` into `out`, leaving every existing byte untouched.
@(private = "file")
ini_spell_section :: proc(
	ov: ^Overlay,
	h: Handle,
	key: string,
	spec: Spec,
	eol: string,
	ascii: bool,
	scratch: runtime.Allocator,
	out: ^[dynamic]u8,
) -> edit.Error {
	if !is_valid_ini_key(key) {
		return edit.refuse(.Bad_Name, "invalid INI section name")
	}
	tmp_doc := edit.materialize_subtree(ov, h, tape.NO_NODE, {wrap_key = key}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, _, werr := write(&tmp_doc, spec, {ascii = ascii}, scratch)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in INI", "INI write failed")
	}
	defer delete(encoded, scratch)
	if eol == "\n" {
		append(out, ..encoded) or_return
	} else {
		start := 0
		for i in 0 ..< len(encoded) {
			if encoded[i] == '\n' {
				append(out, ..encoded[start:i]) or_return
				append(out, eol) or_return
				start = i + 1
			}
		}
		if start < len(encoded) {
			append(out, ..encoded[start:]) or_return
		}
	}
	return nil
}

// Spells a scalar value from overlay handle `h` into `out` using INI minimal quoting rules.
// Returns `is_scalar = false` when the value is a container or null (caller falls back or refuses).
@(private = "file")
ini_spell_scalar :: proc(
	ov: ^Overlay,
	h: Handle,
	spec: Spec,
	budget: tape.Budget,
	out: ^[dynamic]u8,
	ascii: bool,
	scratch: runtime.Allocator,
) -> (is_scalar: bool, err: edit.Error) {
	n, ok := edit.get_node(ov, h)
	if !ok {
		return false, edit.refuse(.Bad_Handle, "invalid handle in ini_spell_scalar")
	}
	ref_base := n.base
	kind := edit.node_kind(ov, h)
	if kind == .Object || kind == .Array {
		return false, nil
	}
	if kind == .Null {
		return false, edit.refuse(.Unspellable_Value, "INI has no null value", ref_base)
	}

	if n.state == .Replaced {
		if edit.append_replaced_primitive(n.val, out, ref_base, "INI has no non-finite float spelling", normalize_neg_zero = true, allow_number_text = true, bad_num_msg = "invalid INI number text") or_return {
			return true, nil
		}
		#partial switch n.val.kind {
		case .String:
			if !utf8.valid_string(n.val.text) {
				return false, edit.refuse(.Unspellable_Value, "INI string must be valid UTF-8", ref_base)
			}
			eff_style := edit.inherited_style(ov, n)
			append_ini_string(out, n.val.text, eff_style, ascii) or_return
			return true, nil
		case .Bytes, .Base_Ref:
			// Fall through to `materialize_subtree` (without root comments) + `ini.write`.
		case .Raw:
			edit.validate_wrapped_raw_scalar(n.val.text, "v = ", spec, budget, build, "raw INI fragment must be a single value", ref_base, scratch) or_return
			append(out, n.val.text) or_return
			return true, nil
		case:
			return false, edit.refuse(.Unspellable_Value, "value cannot be spelled in INI", ref_base)
		}
	}

	// Untouched base scalar or `.Bytes`/`.Base_Ref`: materialize without root comments via `ini.write`.
	tmp_doc := edit.materialize_subtree(ov, h, ref_base, {wrap_key = "v"}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	encoded, _, werr := write(&tmp_doc, .Ini, {ascii = ascii}, scratch)
	if werr != nil {
		return false, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in INI", "INI write failed")
	}
	defer delete(encoded, scratch)
	val_bytes := encoded
	if len(val_bytes) >= 4 && string(val_bytes[:4]) == "v = " {
		val_bytes = val_bytes[4:]
	} else if len(val_bytes) >= 3 && string(val_bytes[:3]) == "v =" {
		val_bytes = val_bytes[3:]
	}
	if len(val_bytes) > 0 && val_bytes[len(val_bytes) - 1] == '\n' {
		val_bytes = val_bytes[:len(val_bytes) - 1]
	}
	append(out, ..val_bytes) or_return
	return true, nil
}

@(private = "file")
append_ini_string :: proc(out: ^[dynamic]u8, s: string, style: tape.Style, ascii: bool) -> runtime.Allocator_Error {
	if style == .Single && can_single_quote_ini(s, ascii) {
		append(out, '\'') or_return
		append(out, s) or_return
		append(out, '\'') or_return
		return nil
	}
	if style == .Double {
		return config.append_double_quoted(out, s, ascii)
	}
	if len(s) == 0 {
		return nil
	}
	if !needs_ini_quoting(s, ascii) {
		append(out, s) or_return
		return nil
	}
	return config.append_double_quoted(out, s, ascii)
}

@(private = "file")
ini_spell_document :: proc(spec: Spec, ov: ^Overlay, out: ^[dynamic]u8, opts: Edit_Options, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	tmp_doc := edit.materialize_subtree(ov, ov.root, tape.ROOT, {flags = {.Include_Root_Comments}}, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	wopts := Write_Options{
		indent = opts.indent,
		tab    = opts.tab,
	}
	encoded, w_dropped, werr := write(&tmp_doc, spec, wopts, scratch)
	if werr != nil {
		return {}, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in INI", "INI write failed")
	}
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return w_dropped, nil
}

@(private = "file")
Base_Member :: struct {
	kn, vn: tape.Node_Index,
	is_obj: bool,
}

@(private = "file")
collect_base_members :: proc(doc: ^tape.Document, container: tape.Node_Index, scratch: runtime.Allocator) -> (list: [dynamic]Base_Member, has_dups: bool, err: edit.Error) {
	list.allocator = scratch
	r := tape.Reader{doc = doc}
	c, p, cerr := tape.children(r, container, scratch)
	if cerr != nil {
		return nil, false, cerr
	}
	if p != .Found {
		return list, false, nil
	}
	defer tape.destroy_children(&c)
	if !c.once {
		return list, true, nil
	}
	for {
		kn, vn, np := tape.next_child(r, &c)
		if np != .Found {
			break
		}
		append(&list, Base_Member{kn = kn, vn = vn, is_obj = doc.nodes[vn].kind == .Object}) or_return
	}
	return list, false, nil
}

@(private = "file")
ini_nonmonotonic :: proc "contextless" (doc: ^tape.Document) -> bool {
	return edit.doc_has_nonmonotonic_lo(doc, skip_obj_keys = true, check_obj_facts = true)
}

// Returns the earliest line start among `kind` comment facts on `node`, clamped by `cur`.
@(private = "file")
earliest_comment_line :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index, kind: tape.Fact_Kind, cur: u64) -> u64 #no_bounds_check {
	if kind not_in doc.present || node == tape.NO_NODE {
		return cur
	}
	lo := cur
	for f in tape.facts_of(doc, node) {
		if f.kind == kind {
			cl := edit.line_start(doc.src, f.lo)
			if cl < lo {
				lo = cl
			}
		}
	}
	return lo
}

// Reports whether `doc.src` contains reopened `[section]` blocks (interleaved `[a]..[b]..[a]` or consecutive `[a]..[a]`).
@(private = "file")
doc_has_reopened_sections :: proc(doc: ^tape.Document, base_list: []Base_Member, bom_len: u64) -> bool #no_bounds_check {
	sec_count := 0
	for bm in base_list {
		if bm.is_obj {
			sec_count += 1
		}
	}
	hdr_count := 0
	src := doc.src
	n := u64(len(src))
	for p := bom_len; p < n; {
		q := p
		for q < n && config.is_hws(src[q]) {
			q += 1
		}
		if q < n && src[q] == '[' {
			hdr_count += 1
		}
		p = edit.next_line(src, q)
	}
	return hdr_count != sec_count || ini_nonmonotonic(doc)
}

@(private = "file")
INI_COMMENT_SPEC :: edit.Line_Comment_Spec{
	prefix      = "#",
	alt_marker  = ';',
	indent_head = true,
}

@(private = "file")
section_has_header_between :: proc "contextless" (src: []u8, lo, hi: u64) -> bool #no_bounds_check {
	a := min(lo, u64(len(src)))
	b := min(hi, u64(len(src)))
	p := a
	for p < b {
		q := p
		for q < b && config.is_hws(src[q]) {
			q += 1
		}
		if q < b && src[q] == '[' {
			return true
		}
		nl := edit.next_line(src, q)
		if nl <= p {
			break
		}
		p = nl
	}
	return false
}

@(private = "file")
Ini_Sec_Item :: struct {
	head_lo:     u64,
	body_hi:     u64,
	gap:         []u8,
	tail_append: [dynamic]u8,
}

@(private = "file")
emit_container_splices :: proc(
	ov: ^Overlay,
	doc: ^tape.Document,
	container_handle: Handle,
	base_container: tape.Node_Index,
	is_root: bool,
	spec: Spec,
	budget: tape.Budget,
	eol: string,
	ascii: bool,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
	out_tail_append: ^[dynamic]u8 = nil,
) -> (need_full: bool, err: edit.Error) {
	members, owned_keys := edit.effective_members(ov, container_handle, scratch) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)

	base_list, has_dups := collect_base_members(doc, base_container, scratch) or_return
	if has_dups {
		return true, nil
	}

	survived := make([]bool, len(base_list), scratch)

	// Root scalars splice at ins_pos; new sections splice at EOF. Keeping them in separate buffers
	// prevents a root scalar inserted together with a new section from landing inside a section.
	insert_buf := make([dynamic]u8, scratch)
	section_buf := make([dynamic]u8, scratch)
	bom_len := u64(spell.bom_length(doc.src))

	// Determine insertion offset & indent for newly appended scalar entries.
	ins_pos := u64(len(doc.src))
	ins_indent := ""
	ins_before_section := false
	if is_root {
		// Global inserts go right after the last base global scalar, or before the first `[section]` (and its leading comments).
		last_global_hi := u64(0)
		has_global := false
		first_sec_lo := u64(len(doc.src))
		first_sec_node := tape.NO_NODE
		has_sec := false
		for bm in base_list {
			if bm.is_obj {
				sec_line := edit.line_start(doc.src, doc.nodes[bm.vn].lo)
				if !has_sec || sec_line < first_sec_lo {
					first_sec_lo = sec_line
					first_sec_node = bm.vn
					has_sec = true
				}
			} else {
				_, vhi := ini_value_span(doc.src, doc.nodes[bm.vn])
				lh := edit.next_line(doc.src, vhi)
				if !has_global || lh > last_global_hi {
					last_global_hi = lh
					has_global = true
					ins_indent = edit.line_indent(doc.src, doc.nodes[bm.kn].lo)
				}
			}
		}
		if has_global {
			ins_pos = last_global_hi
		} else if has_sec {
			ins_pos = max(earliest_comment_line(doc, first_sec_node, .Comment, first_sec_lo), bom_len)
			ins_before_section = true
		}
	} else {
		// Section inserts go right after the last base entry of this section, or after its `[section]` header line.
		last_ent_hi := u64(0)
		has_ent := false
		for bm in base_list {
			_, vhi := ini_value_span(doc.src, doc.nodes[bm.vn])
			lh := edit.next_line(doc.src, vhi)
			if !has_ent || lh > last_ent_hi {
				last_ent_hi = lh
				has_ent = true
				ins_indent = edit.line_indent(doc.src, doc.nodes[bm.kn].lo)
			}
		}
		if has_ent {
			ins_pos = last_ent_hi
		} else {
			ins_pos = edit.next_line(doc.src, doc.nodes[base_container].lo)
		}
	}

	// Track logical order for scalar entries and sections separately so either or both can reorder surgically via `edit.Move`.
	scalar_slots := make([dynamic]edit.Move_Slot, scratch)
	sec_slots := make([dynamic]edit.Move_Slot, scratch)
	ins_scalar_texts := make([dynamic][]u8, 0, 4, scratch)
	ins_sec_texts := make([dynamic][]u8, 0, 4, scratch)

	reopened_checked, reopened := false, false
	prev_scalar_idx := -1
	prev_sec_idx := -1
	saw_scalar_insert := false
	saw_section_insert := false
	scalar_need_move := false
	sec_need_move := false

	for m in members {
		if m.is_inserted {
			if cn, cok := edit.get_node(ov, m.handle); cok && len(cn.facts) > 0 {
				return true, nil
			}
			if edit.node_kind(ov, m.handle) >= .Array {
				if !is_root {
					return true, nil
				}
				saw_section_insert = true
				sline := make([dynamic]u8, scratch)
				ini_spell_section(ov, m.handle, m.key, spec, eol, ascii, scratch, &sline) or_return
				ins_i := len(ins_sec_texts)
				append(&ins_sec_texts, sline[:]) or_return
				append(&sec_slots, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return

				if len(section_buf) > 0 {
					append(&section_buf, eol) or_return
				} else if len(doc.src) > int(bom_len) {
					if _, blank := edit.preceded_by_blank_line(doc.src, u64(len(doc.src)), bom_len, strict_floor = true); !blank {
						append(&section_buf, eol) or_return
					}
				}
				append(&section_buf, ..sline[:]) or_return
				continue
			}
			saw_scalar_insert = true
			vbuf := make([dynamic]u8, scratch)
			is_sc := ini_spell_scalar(ov, m.handle, spec, budget, &vbuf, ascii, scratch) or_return
			if !is_sc {
				return true, nil
			}
			line := make([dynamic]u8, scratch)
			if len(ins_indent) > 0 {
				append(&line, ins_indent) or_return
			}
			ini_spell_key(m.key, &line) or_return
			if len(vbuf) == 0 {
				append(&line, " =") or_return
			} else {
				append(&line, " = ") or_return
				append(&line, ..vbuf[:]) or_return
			}
			append(&line, eol) or_return
			ins_i := len(ins_scalar_texts)
			append(&ins_scalar_texts, line[:]) or_return
			append(&scalar_slots, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return
			append(&insert_buf, ..line[:]) or_return
			continue
		}

		if m.base_idx < 0 || m.base_idx >= len(base_list) {
			return true, nil
		}
		survived[m.base_idx] = true
		bm := base_list[m.base_idx]
		if bm.is_obj {
			if saw_section_insert || m.base_idx < prev_sec_idx {
				sec_need_move = true
			}
			prev_sec_idx = m.base_idx
			append(&sec_slots, edit.Move_Slot{base_idx = m.base_idx}) or_return
		} else {
			if saw_scalar_insert || m.base_idx < prev_scalar_idx {
				scalar_need_move = true
			}
			prev_scalar_idx = m.base_idx
			append(&scalar_slots, edit.Move_Slot{base_idx = m.base_idx}) or_return
		}
	}

	if is_root && (sec_need_move || len(sec_slots) > 0) {
		for bm, idx in base_list {
			if bm.is_obj && (!survived[idx] || sec_need_move) {
				if !reopened_checked {
					reopened = doc_has_reopened_sections(doc, base_list[:], bom_len)
					reopened_checked = true
				}
				if reopened {
					return true, nil
				}
				break
			}
		}
	}

	// Build physical scalar item table when scalar reordering is needed, verifying clean gaps before mutating `splices`.
	scalar_items := make([dynamic]edit.Byte_Range, scratch)
	base_to_scalar := make([]int, len(base_list), scratch)
	for i in 0 ..< len(base_to_scalar) {
		base_to_scalar[i] = -1
	}
	last_scalar_bm := -1
	if scalar_need_move {
		if !is_root && ini_nonmonotonic(doc) {
			return true, nil
		}
		for bm, idx in base_list {
			if bm.is_obj {
				continue
			}
			kt := doc.nodes[bm.kn]
			vt := doc.nodes[bm.vn]
			_, val_hi := ini_value_span(doc.src, vt)
			line_lo := max(edit.line_start(doc.src, kt.lo), bom_len)
			head_lo := max(earliest_comment_line(doc, bm.vn, .Comment, line_lo), bom_len)
			item_hi := edit.next_line(doc.src, val_hi)
			if len(scalar_items) > 0 {
				prev_it := scalar_items[len(scalar_items) - 1]
				if head_lo < prev_it.hi || !edit.range_only_ws(doc.src, prev_it.hi, head_lo) {
					return true, nil
				}
			} else if !is_root {
				hdr_next := edit.next_line(doc.src, doc.nodes[base_container].lo)
				if head_lo < hdr_next {
					head_lo = line_lo
				}
			}
			base_to_scalar[idx] = len(scalar_items)
			last_scalar_bm = idx
			append(&scalar_items, edit.Byte_Range{lo = head_lo, hi = item_hi}) or_return
		}
		if !is_root && len(scalar_items) > 0 {
			if section_has_header_between(doc.src, scalar_items[0].lo, scalar_items[len(scalar_items) - 1].hi) {
				return true, nil
			}
		}
	}

	// Build physical section table when section reordering is needed.
	sec_items := make([dynamic]Ini_Sec_Item, scratch)
	base_to_sec := make([]int, len(base_list), scratch)
	for i in 0 ..< len(base_to_sec) {
		base_to_sec[i] = -1
	}
	last_sec_bm := -1
	if is_root && sec_need_move {
		if ini_nonmonotonic(doc) {
			return true, nil
		}
		sec_bm_indices := make([dynamic]int, scratch)
		for bm, idx in base_list {
			if bm.is_obj {
				append(&sec_bm_indices, idx) or_return
			}
		}
		for s_pos, k in sec_bm_indices {
			bm := base_list[s_pos]
			sec_line := max(edit.line_start(doc.src, doc.nodes[bm.kn].lo), bom_len)
			head_lo := max(earliest_comment_line(doc, bm.vn, .Comment, sec_line), bom_len)
			if len(sec_items) > 0 && head_lo < sec_items[len(sec_items) - 1].body_hi {
				return true, nil
			}
			raw_hi := u64(len(doc.src))
			if k + 1 < len(sec_bm_indices) {
				nbm := base_list[sec_bm_indices[k + 1]]
				nline := max(edit.line_start(doc.src, doc.nodes[nbm.kn].lo), bom_len)
				raw_hi = max(earliest_comment_line(doc, nbm.vn, .Comment, nline), bom_len)
			} else {
				raw_hi = max(earliest_comment_line(doc, tape.ROOT, .Comment_Foot, u64(len(doc.src))), bom_len)
			}
			min_body := edit.next_line(doc.src, doc.nodes[bm.vn].lo)
			body_hi := edit.trim_trailing_blank_lines(doc.src, min_body, raw_hi)
			if body_hi < head_lo || raw_hi < body_hi {
				return true, nil
			}
			base_to_sec[s_pos] = len(sec_items)
			last_sec_bm = s_pos
			append(&sec_items, Ini_Sec_Item{
				head_lo = head_lo,
				body_hi = body_hi,
				gap     = doc.src[body_hi:raw_hi],
			}) or_return
		}
	}

	// Emit inner edits (renames, comment edits, value replacements, and recursion into sections).
	for m in members {
		if m.is_inserted {
			continue
		}
		bm := base_list[m.base_idx]
		if bm.is_obj {
			if m.renamed {
				if !reopened_checked {
					reopened = doc_has_reopened_sections(doc, base_list[:], bom_len)
					reopened_checked = true
				}
				if reopened {
					return true, nil
				}
				kbuf := make([dynamic]u8, scratch)
				ini_spell_key(m.key, &kbuf) or_return
				kt := doc.nodes[bm.kn]
				edit.push_splice(splices, kt.lo, kt.lo + u64(kt.n), kbuf[:], bm.kn) or_return
			}
			if m.handle == edit.NO_HANDLE {
				continue
			}
			child, cok := edit.get_node(ov, m.handle)
			if !cok || (!child.has_edits && child.state != .Replaced) {
				continue
			}
			if child.state == .Replaced {
				return true, nil
			}
			if len(child.facts) > 0 {
				if !edit.facts_only_comments(child.facts[:], true) {
					return true, nil
				}
				sec_lo := doc.nodes[bm.kn].lo
				hdr_hi := doc.nodes[bm.vn].lo
				edit.emit_line_comment_splices(doc, bm.vn, child.facts[:], sec_lo, hdr_hi, false, eol, INI_COMMENT_SPEC, splices, scratch) or_return
			}
			sec_tail: ^[dynamic]u8 = nil
			if is_root && sec_need_move {
				si := base_to_sec[m.base_idx]
				if si >= 0 {
					sec_items[si].tail_append.allocator = scratch
					sec_tail = &sec_items[si].tail_append
				}
			}
			sub_full := emit_container_splices(ov, doc, m.handle, bm.vn, false, spec, budget, eol, ascii, splices, scratch, sec_tail) or_return
			if sub_full {
				return true, nil
			}
			continue
		}

		// Surviving scalar member (global or inside a section).
		if m.renamed {
			kbuf := make([dynamic]u8, scratch)
			ini_spell_key(m.key, &kbuf) or_return
			kt := doc.nodes[bm.kn]
			edit.push_splice(splices, kt.lo, kt.lo + u64(kt.n), kbuf[:], bm.kn) or_return
		}

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok {
				if len(child.facts) > 0 && !edit.facts_only_comments(child.facts[:], true) {
					return true, nil
				}
				// Emit value replacement before inline comment splices so equal-offset empty-value EOF splices order value first.
				if child.state == .Replaced || (child.has_edits && len(child.facts) == 0) {
					vbuf := make([dynamic]u8, scratch)
					is_sc := ini_spell_scalar(ov, m.handle, spec, budget, &vbuf, ascii, scratch) or_return
					if !is_sc {
						return true, nil
					}
					vt := doc.nodes[bm.vn]
					val_lo, val_hi := ini_value_span(doc.src, vt)
					subtree_only := child.val.kind != .Raw
					if val_lo == val_hi && len(vbuf) > 0 && val_lo > 0 && (doc.src[val_lo - 1] == '=' || doc.src[val_lo - 1] == ':') {
						inject_at(&vbuf, 0, ' ') or_return
						subtree_only = false
					}
					is_quoted := len(vbuf) >= 2 && ((vbuf[0] == '"' && vbuf[len(vbuf) - 1] == '"') || (vbuf[0] == '\'' && vbuf[len(vbuf) - 1] == '\''))
					if !is_quoted && val_hi < u64(len(doc.src)) && (doc.src[val_hi] == '#' || doc.src[val_hi] == ';') && len(vbuf) > 0 {
						append(&vbuf, ' ') or_return
						subtree_only = false
					} else if len(vbuf) == 0 {
						q := val_hi
						for q < u64(len(doc.src)) && config.is_hws(doc.src[q]) {
							q += 1
						}
						if q < u64(len(doc.src)) && doc.src[q] == '#' {
							next_is_ws_or_eol := q + 1 >= u64(len(doc.src)) || config.is_hws(doc.src[q + 1]) || doc.src[q + 1] == '\n' || doc.src[q + 1] == '\r'
							if !next_is_ws_or_eol || (q == val_hi && val_lo > 0 && (doc.src[val_lo - 1] == '=' || doc.src[val_lo - 1] == ':')) {
								append(&vbuf, `""`) or_return
								subtree_only = false
							}
						}
					}
					edit.push_splice(splices, val_lo, val_hi, vbuf[:], bm.vn, subtree_only = subtree_only) or_return
				}
				if len(child.facts) > 0 {
					kt := doc.nodes[bm.kn]
					vt := doc.nodes[bm.vn]
					_, val_hi := ini_value_span(doc.src, vt)
					edit.emit_line_comment_splices(doc, bm.vn, child.facts[:], kt.lo, val_hi, false, eol, INI_COMMENT_SPEC, splices, scratch) or_return
				}
			}
		}
	}

	// Emit scalar deletions / move-reorder, and section deletions / move-reorder.
	if scalar_need_move && len(scalar_items) > 0 {
		edit.emit_line_reorder_moves(doc.src, scalar_items[:], scalar_slots[:], ins_scalar_texts[:], eol, base_container, last_scalar_bm >= 0 && survived[last_scalar_bm], splices, scratch, base_to_scalar) or_return
		clear(&insert_buf)
	} else {
		for bm, idx in base_list {
			if survived[idx] || bm.is_obj {
				continue
			}
			kt := doc.nodes[bm.kn]
			_, val_hi := ini_value_span(doc.src, doc.nodes[bm.vn])
			line_lo := max(edit.line_start(doc.src, kt.lo), bom_len)
			line_hi := edit.next_line(doc.src, val_hi)
			edit.push_splice(splices, line_lo, line_hi, base_node = bm.vn) or_return
		}
	}

	if is_root && sec_need_move && len(sec_items) > 0 {
		has_blank_sep := false
		for si in sec_items[:len(sec_items) - 1] {
			if len(si.gap) > 0 {
				has_blank_sep = true
				break
			}
		}
		move_hi := sec_items[len(sec_items) - 1].body_hi
		eof_buf := make([dynamic]u8, scratch)
		has_eof := false
		if last_sec_bm >= 0 && survived[last_sec_bm] {
			has_eof = edit.extract_point_splices_suffix(splices, move_hi, &eof_buf) or_return
		}

		moves := make([dynamic]edit.Move, 0, len(sec_slots) * 3 + 3, scratch)

		// Prepend root scalar insertions whenever `ins_pos` equals `sec_items[0].head_lo` so
		// `apply_move_splices` (`lo < s.hi`) does not absorb them into the first moved `[section]`.
		if len(insert_buf) > 0 && ins_pos == sec_items[0].head_lo {
			full_ins := make([dynamic]u8, scratch)
			if edit.need_leading_eol(doc.src, splices^[:], ins_pos, bom_len) {
				append(&full_ins, eol) or_return
			}
			append(&full_ins, ..insert_buf[:]) or_return
			if ins_before_section {
				append(&full_ins, eol) or_return
			}
			append(&moves, edit.Move{text = full_ins[:], written = true}) or_return
			clear(&insert_buf)
		}

		prev_no_nl := false
		for sr, pos in sec_slots {
			if pos > 0 {
				if prev_no_nl {
					append(&moves, edit.Move{text = transmute([]u8)eol, written = true}) or_return
					prev_no_nl = false
				}
				if pos - 1 < len(sec_items) && len(sec_items[pos - 1].gap) > 0 {
					append(&moves, edit.Move{text = sec_items[pos - 1].gap, written = true}) or_return
				} else if sr.is_ins || sec_slots[pos - 1].is_ins || has_blank_sep {
					append(&moves, edit.Move{text = transmute([]u8)eol, written = true}) or_return
				}
			}
			if sr.is_ins {
				append(&moves, edit.Move{text = ins_sec_texts[sr.ins_idx], written = true}) or_return
			} else {
				si_idx := base_to_sec[sr.base_idx]
				it := &sec_items[si_idx]
				append(&moves, edit.Move{lo = it.head_lo, hi = it.body_hi}) or_return
				sec_eof := si_idx == len(sec_items) - 1 && has_eof
				if sec_eof {
					append(&moves, edit.Move{text = eof_buf[:], written = true}) or_return
				}
				end_b := eof_buf[len(eof_buf) - 1] if sec_eof else (doc.src[it.body_hi - 1] if it.body_hi > it.head_lo else u8('\n'))
				ended_nl := end_b == '\n' || end_b == '\r'
				if len(it.tail_append) > 0 {
					if !ended_nl {
						append(&moves, edit.Move{text = transmute([]u8)eol, written = true}) or_return
					}
					append(&moves, edit.Move{text = it.tail_append[:], written = true}) or_return
					prev_no_nl = false
				} else {
					prev_no_nl = !ended_nl
				}
			}
		}
		edit.push_splice(splices, sec_items[0].head_lo, move_hi, base_node = base_container, full_rewalk = true, moves = moves[:]) or_return
		clear(&section_buf)
	} else if is_root {
		for bm, idx in base_list {
			if survived[idx] || !bm.is_obj {
				continue
			}
			sec_lo := max(edit.line_start(doc.src, doc.nodes[bm.kn].lo), bom_len)
			sec_hi := u64(len(doc.src))
			next_sec_node := tape.NO_NODE
			for j := idx + 1; j < len(base_list); j += 1 {
				if base_list[j].is_obj {
					sec_hi = edit.line_start(doc.src, doc.nodes[base_list[j].kn].lo)
					next_sec_node = base_list[j].vn
					break
				}
			}
			if next_sec_node != tape.NO_NODE {
				sec_hi = earliest_comment_line(doc, next_sec_node, .Comment, sec_hi)
			} else {
				sec_hi = earliest_comment_line(doc, tape.ROOT, .Comment_Foot, sec_hi)
			}
			if sec_hi < sec_lo {
				return true, nil
			}
			edit.push_splice(splices, sec_lo, sec_hi, base_node = bm.vn) or_return
		}
	}

	if len(insert_buf) > 0 {
		full_ins := make([dynamic]u8, scratch)
		if edit.need_leading_eol(doc.src, splices^[:], ins_pos, bom_len) {
			append(&full_ins, eol) or_return
		}
		append(&full_ins, ..insert_buf[:]) or_return
		if is_root && ins_before_section {
			append(&full_ins, eol) or_return
		}
		if out_tail_append != nil {
			append(out_tail_append, ..full_ins[:]) or_return
		} else {
			edit.push_splice(splices, ins_pos, ins_pos, full_ins[:], end_insert = ins_pos == u64(len(doc.src))) or_return
		}
	}
	if len(section_buf) > 0 {
		eof := u64(len(doc.src))
		full_sec := make([dynamic]u8, scratch)
		scalar_at_eof := len(insert_buf) > 0 && ins_pos == eof && !ins_before_section
		if scalar_at_eof {
			if !(len(section_buf) > 0 && (section_buf[0] == '\n' || section_buf[0] == '\r')) {
				append(&full_sec, eol) or_return
			}
		} else if edit.need_leading_eol(doc.src, splices^[:], eof, bom_len) {
			append(&full_sec, eol) or_return
		}
		append(&full_sec, ..section_buf[:]) or_return
		edit.push_splice(splices, eof, eof, full_sec[:], end_insert = true) or_return
	}

	return false, nil
}

@(private = "file", require_results)
ini_reflow_or_refuse :: proc(
	cx: ^Ini_Edit_Cx,
	ov: ^Overlay,
	doc: ^tape.Document,
	same_format: bool,
	msg: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> Edit_Error {
	if !cx.opts.reflow && same_format {
		return edit.refuse(.Layout_Reflow_Needed, msg, tape.ROOT)
	}
	clear(splices)
	buf := make([dynamic]u8, scratch)
	dropped^ = ini_spell_document(cx.spec, ov, &buf, cx.opts, scratch) or_return
	edit.push_splice(splices, 0, u64(len(doc.src)), buf[:], tape.ROOT, full_rewalk = true, rewritten = true) or_return
	return nil
}

@(private = "file")
ini_struct_emit :: proc(
	user: rawptr,
	ov: ^Overlay,
	doc: ^tape.Document,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> Edit_Error {
	cx := (^Ini_Edit_Cx)(user)
	same_format := doc.format == as(cx.spec)
	root_node, has_root := edit.get_node(ov, ov.root)
	if cx.opts.reflow || !same_format || !has_root || root_node.state == .Replaced || (len(root_node.facts) > 0 && !edit.facts_only_comments(root_node.facts[:], false)) ||
	   len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object ||
	   .Held in doc.flags || .Dropped in doc.flags {
		return ini_reflow_or_refuse(cx, ov, doc, same_format, "INI edit requires --reflow", splices, dropped, scratch)
	}

	if len(root_node.facts) > 0 {
		edit.emit_line_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, INI_COMMENT_SPEC, splices, scratch) or_return
	}
	need_full := emit_container_splices(ov, doc, ov.root, tape.ROOT, true, cx.spec, cx.opts.budget, eol, false, splices, scratch) or_return
	if need_full {
		return ini_reflow_or_refuse(cx, ov, doc, same_format, "INI structural edit requires --reflow", splices, dropped, scratch)
	}

	has_subtree_only := false
	for sp in splices^ {
		if .Subtree_Only in sp.flags {
			has_subtree_only = true
			break
		}
	}
	if has_subtree_only && ini_nonmonotonic(doc) {
		for &sp in splices^ {
			sp.flags -= {.Subtree_Only}
		}
	}
	return nil
}

@(private = "file")
commit_ini :: proc(
	ov: ^Overlay,
	spec: Spec,
	opts: Edit_Options,
	allocator: runtime.Allocator,
) -> (res: Commit_Result, err: Edit_Error) {
	cx := Ini_Edit_Cx{spec = spec, opts = opts}
	tc := edit.Text_Composer{
		target        = as(spec),
		extra_clean   = !opts.reflow,
		req_root      = .End,
		validate      = ini_edit_validate,
		validate_data = &cx,
		struct_emit   = ini_struct_emit,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}
