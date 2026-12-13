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
Validate_Cx :: struct {
	spec:   Spec,
	budget: tape.Budget,
}

@(private = "file")
ini_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Validate_Cx)(data)
	return validate(src, cx.spec, {budget = cx.budget}, allocator)
}

// Line start / next line handling `\n`, `\r\n`, and bare `\r`.
@(private = "file")
ini_line_start :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := min(p, u64(len(src)))
	for i > 0 && src[i - 1] != '\n' && src[i - 1] != '\r' {
		i -= 1
	}
	return i
}

@(private = "file")
ini_next_line :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	i := min(p, u64(len(src)))
	n := u64(len(src))
	for i < n && src[i] != '\n' && src[i] != '\r' {
		i += 1
	}
	if i < n {
		if src[i] == '\r' && i + 1 < n && src[i + 1] == '\n' {
			return i + 2
		}
		return i + 1
	}
	return n
}

@(private = "file")
ini_line_indent :: proc "contextless" (src: []u8, p: u64) -> string #no_bounds_check {
	ls := ini_line_start(src, p)
	q := ls
	n := u64(len(src))
	for q < n && config.is_hws(src[q]) {
		q += 1
	}
	return string(src[ls:q])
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

@(private = "file")
ends_with_blank_line :: proc "contextless" (src: []u8, bom_len: u64) -> bool #no_bounds_check {
	n := len(src)
	lo := int(bom_len)
	if n <= lo {
		return false
	}
	i := n
	if src[i - 1] == '\n' {
		i -= 1
		if i > lo && src[i - 1] == '\r' {
			i -= 1
		}
	} else if src[i - 1] == '\r' {
		i -= 1
	} else {
		return false
	}
	return i > lo && (src[i - 1] == '\n' || src[i - 1] == '\r')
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
		nbuf: [72]u8 = ---
		#partial switch n.val.kind {
		case .True:
			append(out, "true") or_return
			return true, nil
		case .False:
			append(out, "false") or_return
			return true, nil
		case .Int:
			ln := spell.put_i64(&nbuf[0], n.val.i)
			append(out, ..nbuf[:ln]) or_return
			return true, nil
		case .Uint:
			ln := spell.put_u64(&nbuf[0], n.val.u)
			append(out, ..nbuf[:ln]) or_return
			return true, nil
		case .Float:
			fn, fok := spell.put_f64(&nbuf[0], n.val.f)
			if !fok {
				return false, edit.refuse(.Unspellable_Value, "INI has no non-finite float spelling", ref_base)
			}
			ftxt := string(nbuf[:fn])
			append(out, "0" if ftxt == "-0" else ftxt) or_return
			return true, nil
		case .String:
			if !utf8.valid_string(n.val.text) {
				return false, edit.refuse(.Unspellable_Value, "INI string must be valid UTF-8", ref_base)
			}
			eff_style := edit.inherited_style(ov, n)
			append_ini_string(out, n.val.text, eff_style, ascii) or_return
			return true, nil
		case .Number_Text:
			if !tape.is_json_number(transmute([]u8)n.val.text) {
				return false, edit.refuse(.Unspellable_Value, "invalid INI number text", ref_base)
			}
			append(out, "0" if n.val.text == "-0" else n.val.text) or_return
			return true, nil
		case .Bytes, .Base_Ref:
			// Fall through to `materialize_subtree` (without root comments) + `ini.write`.
		case .Raw:
			validate_raw_value(n.val.text, spec, budget, scratch, ref_base) or_return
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
validate_raw_value :: proc(raw: string, spec: Spec, budget: tape.Budget, scratch: runtime.Allocator, base_node: tape.Node_Index) -> edit.Error {
	wrapped, aerr := make([]u8, 4 + len(raw), scratch)
	if aerr != nil {
		return aerr
	}
	defer delete(wrapped, scratch)
	wrapped[0], wrapped[1], wrapped[2], wrapped[3] = 'v', ' ', '=', ' '
	copy(wrapped[4:], raw)
	doc, berr := build(wrapped, spec, {budget = budget}, scratch)
	if berr != nil {
		return edit.convert_tape_error(berr)
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) != 3 || doc.nodes[0].kind != .Object || len(doc.facts) > 0 {
		return edit.refuse(.Unspellable_Value, "raw INI fragment must be a single value", base_node)
	}
	_, hi := ini_value_span(wrapped, doc.nodes[2])
	if hi != u64(len(wrapped)) {
		return edit.refuse(.Unspellable_Value, "raw INI fragment must be a single value", base_node)
	}
	return nil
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
fallback_full_spell :: proc(spec: Spec, ov: ^Overlay, opts: Edit_Options, scratch, allocator: runtime.Allocator) -> (res: Commit_Result, err: Edit_Error) {
	buf := make([dynamic]u8, scratch)
	defer delete(buf)
	dropped := ini_spell_document(spec, ov, &buf, opts, scratch) or_return
	if opts.budget != {} {
		if verr := validate(buf[:], spec, {budget = opts.budget}, scratch); verr != nil {
			return {}, edit.convert_tape_error(verr)
		}
	}
	full_splice := [1]edit.Splice{{
		lo        = 0,
		hi        = u64(len(ov.base.src)),
		text      = buf[:],
		base_node = tape.ROOT,
		flags     = {.Full_Rewalk, .Rewritten},
	}}
	out, recs, rewr := edit.apply_splices(ov.base.src, full_splice[:], allocator) or_return
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, dropped = dropped, allocator = allocator}, nil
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
		if _, aerr := append(&list, Base_Member{kn = kn, vn = vn, is_obj = doc.nodes[vn].kind == .Object}); aerr != nil {
			delete(list)
			return nil, false, aerr
		}
	}
	return list, false, nil
}

// Reports whether `doc` has non-monotonic byte offsets across sections (e.g. from merged reopened `[section]` blocks),
// where incremental `.Subtree_Only` splicing would shift the wrong node ranges.
@(private = "file")
doc_has_nonmonotonic_lo :: proc(doc: ^tape.Document) -> bool #no_bounds_check {
	if len(doc.nodes) <= 1 {
		return false
	}
	root := doc.nodes[tape.ROOT]
	if root.kind != .Object {
		return false
	}
	root_end := tape.ROOT + tape.Node_Index(root.n)
	max_lo := u64(0)
	for k := tape.ROOT + 1; k < root_end; {
		v := tape.node_after(doc, k)
		if v >= root_end {
			break
		}
		vn := doc.nodes[v]
		if vn.kind == .Object {
			if vn.lo < max_lo {
				return true
			}
			if vn.lo > max_lo {
				max_lo = vn.lo
			}
			sec_end := v + tape.Node_Index(vn.n)
			for ek := v + 1; ek < sec_end; {
				ev := tape.node_after(doc, ek)
				if ev >= sec_end {
					break
				}
				ek_lo := doc.nodes[ek].lo
				ev_lo := doc.nodes[ev].lo
				if ek_lo < max_lo || ev_lo < ek_lo {
					return true
				}
				max_lo = ev_lo
				ek = tape.node_after(doc, ev)
			}
			if len(doc.facts) > 0 {
				for f in tape.facts_of(doc, v) {
					if f.lo > max_lo {
						max_lo = f.lo
					}
				}
			}
			k = sec_end
		} else {
			ek_lo := doc.nodes[k].lo
			ev_lo := vn.lo
			if ek_lo < max_lo || ev_lo < ek_lo {
				return true
			}
			max_lo = ev_lo
			k = tape.node_after(doc, v)
		}
	}
	return false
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
			cl := ini_line_start(doc.src, f.lo)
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
		p = ini_next_line(src, q)
	}
	return hdr_count != sec_count || doc_has_nonmonotonic_lo(doc)
}

@(private = "file")
INI_COMMENT_SPEC :: edit.Line_Comment_Spec{
	prefix      = "#",
	alt_marker  = ';',
	indent_head = true,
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
	owned_bufs: ^[dynamic][dynamic]u8,
	scratch: runtime.Allocator,
) -> (need_full: bool, err: edit.Error) {
	members, owned_keys := edit.effective_members(ov, container_handle, scratch) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)

	base_list, has_dups := collect_base_members(doc, base_container, scratch) or_return
	defer delete(base_list)
	if has_dups {
		return true, nil
	}

	survived := make([]bool, len(base_list), scratch)
	defer delete(survived, scratch)

	// Root scalars splice at ins_pos; new sections splice at EOF. Keeping them in separate buffers
	// prevents a root scalar inserted together with a new section from landing inside a section.
	insert_buf := make([dynamic]u8, scratch)
	defer delete(insert_buf)
	section_buf := make([dynamic]u8, scratch)
	defer delete(section_buf)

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
				sec_line := ini_line_start(doc.src, doc.nodes[bm.vn].lo)
				if !has_sec || sec_line < first_sec_lo {
					first_sec_lo = sec_line
					first_sec_node = bm.vn
					has_sec = true
				}
			} else {
				_, vhi := ini_value_span(doc.src, doc.nodes[bm.vn])
				lh := ini_next_line(doc.src, vhi)
				if !has_global || lh > last_global_hi {
					last_global_hi = lh
					has_global = true
					ins_indent = ini_line_indent(doc.src, doc.nodes[bm.kn].lo)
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
			lh := ini_next_line(doc.src, vhi)
			if !has_ent || lh > last_ent_hi {
				last_ent_hi = lh
				has_ent = true
				ins_indent = ini_line_indent(doc.src, doc.nodes[bm.kn].lo)
			}
		}
		if has_ent {
			ins_pos = last_ent_hi
		} else {
			ins_pos = ini_next_line(doc.src, doc.nodes[base_container].lo)
		}
	}

	reopened_checked, reopened := false, false
	prev_base_idx := -1
	saw_scalar_insert := false
	saw_section_insert := false
	for m in members {
		if m.is_inserted {
			// Check for fact edits on inserted node.
			if cn, cok := edit.get_node(ov, m.handle); cok && len(cn.facts) > 0 {
				return true, nil
			}
			// A new section is spliced at EOF; existing sections and their bytes stay untouched.
			if edit.node_kind(ov, m.handle) >= .Array {
				if !is_root {
					return true, nil
				}
				saw_section_insert = true
				if len(section_buf) > 0 {
					append(&section_buf, eol) or_return
				} else if len(doc.src) > int(bom_len) && !ends_with_blank_line(doc.src, bom_len) {
					append(&section_buf, eol) or_return
				}
				ini_spell_section(ov, m.handle, m.key, spec, eol, ascii, scratch, &section_buf) or_return
				continue
			}
			saw_scalar_insert = true
			vbuf := make([dynamic]u8, scratch)
			defer delete(vbuf)
			is_sc := ini_spell_scalar(ov, m.handle, spec, budget, &vbuf, ascii, scratch) or_return
			if !is_sc {
				return true, nil
			}
			if len(ins_indent) > 0 {
				append(&insert_buf, ins_indent) or_return
			}
			ini_spell_key(m.key, &insert_buf) or_return
			if len(vbuf) == 0 {
				append(&insert_buf, " =") or_return
			} else {
				append(&insert_buf, " = ") or_return
				append(&insert_buf, ..vbuf[:]) or_return
			}
			append(&insert_buf, eol) or_return
			continue
		}

		if m.base_idx < prev_base_idx || m.base_idx >= len(base_list) {
			return true, nil
		}
		prev_base_idx = m.base_idx
		survived[m.base_idx] = true
		bm := base_list[m.base_idx]
		if bm.is_obj {
			if saw_section_insert {
				return true, nil
			}
		} else if saw_scalar_insert || saw_section_insert {
			return true, nil
		}

		if bm.is_obj {
			// Section member under root: rename splices the header key; replace/fact edits (or reopened sections) fall back to full spell.
			if m.renamed {
				if !reopened_checked {
					reopened = doc_has_reopened_sections(doc, base_list[:], bom_len)
					reopened_checked = true
				}
				if reopened {
					return true, nil
				}
				kbuf := make([dynamic]u8, scratch)
				pushed := false
				defer if !pushed { delete(kbuf) }
				ini_spell_key(m.key, &kbuf) or_return
				kt := doc.nodes[bm.kn]
				append(splices, edit.Splice{
					lo        = kt.lo,
					hi        = kt.lo + u64(kt.n),
					text      = kbuf[:],
					seq       = len(splices),
					base_node = bm.kn,
				}) or_return
				append(owned_bufs, kbuf) or_return
				pushed = true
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
				edit.emit_line_comment_splices(doc, bm.vn, child.facts[:], sec_lo, hdr_hi, false, eol, INI_COMMENT_SPEC, splices, owned_bufs, scratch) or_return
			}
			sub_full := emit_container_splices(ov, doc, m.handle, bm.vn, false, spec, budget, eol, ascii, splices, owned_bufs, scratch) or_return
			if sub_full {
				return true, nil
			}
			continue
		}

		// Surviving scalar member (global or inside a section).
		if m.renamed {
			kbuf := make([dynamic]u8, scratch)
			pushed := false
			defer if !pushed { delete(kbuf) }
			ini_spell_key(m.key, &kbuf) or_return
			kt := doc.nodes[bm.kn]
			append(splices, edit.Splice{
				lo        = kt.lo,
				hi        = kt.lo + u64(kt.n),
				text      = kbuf[:],
				seq       = len(splices),
				base_node = bm.kn,
			}) or_return
			append(owned_bufs, kbuf) or_return
			pushed = true
		}

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok {
				if len(child.facts) > 0 {
					if !edit.facts_only_comments(child.facts[:], true) {
						return true, nil
					}
					kt := doc.nodes[bm.kn]
					vt := doc.nodes[bm.vn]
					_, val_hi := ini_value_span(doc.src, vt)
					edit.emit_line_comment_splices(doc, bm.vn, child.facts[:], kt.lo, val_hi, false, eol, INI_COMMENT_SPEC, splices, owned_bufs, scratch) or_return
				}
				if child.state == .Replaced || (child.has_edits && len(child.facts) == 0) {
					vbuf := make([dynamic]u8, scratch)
					pushed := false
					defer if !pushed { delete(vbuf) }
					is_sc := ini_spell_scalar(ov, m.handle, spec, budget, &vbuf, ascii, scratch) or_return
					if !is_sc {
						return true, nil
					}
					vt := doc.nodes[bm.vn]
					val_lo, val_hi := ini_value_span(doc.src, vt)
					flags := edit.Splice_Flags{.Subtree_Only} if child.val.kind != .Raw else edit.Splice_Flags{}
					// If replacing an empty value directly after `=`/`:` with a non-empty value, prepend a space.
					if val_lo == val_hi && len(vbuf) > 0 && val_lo > 0 && (doc.src[val_lo - 1] == '=' || doc.src[val_lo - 1] == ':') {
						inject_at(&vbuf, 0, ' ') or_return
						flags = {}
					}
					// Keep inline `#` / `;` comments intact when splicing an unquoted value directly before them.
					is_quoted := len(vbuf) >= 2 && ((vbuf[0] == '"' && vbuf[len(vbuf) - 1] == '"') || (vbuf[0] == '\'' && vbuf[len(vbuf) - 1] == '\''))
					if !is_quoted && val_hi < u64(len(doc.src)) && (doc.src[val_hi] == '#' || doc.src[val_hi] == ';') && len(vbuf) > 0 {
						append(&vbuf, ' ') or_return
						flags = {}
					} else if len(vbuf) == 0 {
						// Empty value before `#nonws`, or directly after `=`/`:` before `#`, would be re-parsed as a `#...` string unless quoted as `""`.
						q := val_hi
						for q < u64(len(doc.src)) && config.is_hws(doc.src[q]) {
							q += 1
						}
						if q < u64(len(doc.src)) && doc.src[q] == '#' {
							next_is_ws_or_eol := q + 1 >= u64(len(doc.src)) || config.is_hws(doc.src[q + 1]) || doc.src[q + 1] == '\n' || doc.src[q + 1] == '\r'
							if !next_is_ws_or_eol || (q == val_hi && val_lo > 0 && (doc.src[val_lo - 1] == '=' || doc.src[val_lo - 1] == ':')) {
								append(&vbuf, `""`) or_return
								flags = {}
							}
						}
					}
					append(splices, edit.Splice{
						lo        = val_lo,
						hi        = val_hi,
						text      = vbuf[:],
						seq       = len(splices),
						base_node = bm.vn,
						flags     = flags,
					}) or_return
					append(owned_bufs, vbuf) or_return
					pushed = true
				}
			}
		}
	}

	// Emit line deletions for removed base scalar members and whole-section splices for removed sections.
	for bm, idx in base_list {
		if survived[idx] {
			continue
		}
		if bm.is_obj {
			if !reopened_checked {
				reopened = doc_has_reopened_sections(doc, base_list[:], bom_len)
				reopened_checked = true
			}
			if reopened {
				return true, nil
			}
			sec_lo := max(ini_line_start(doc.src, doc.nodes[bm.kn].lo), bom_len)
			sec_hi := u64(len(doc.src))
			next_sec_node := tape.NO_NODE
			// Non-reopened sections are monotonic in `base_list`, so the first later section is the immediate successor.
			for j := idx + 1; j < len(base_list); j += 1 {
				if base_list[j].is_obj {
					sec_hi = ini_line_start(doc.src, doc.nodes[base_list[j].kn].lo)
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
			append(splices, edit.Splice{
				lo        = sec_lo,
				hi        = sec_hi,
				seq       = len(splices),
				base_node = bm.vn,
			}) or_return
			continue
		}
		kt := doc.nodes[bm.kn]
		_, val_hi := ini_value_span(doc.src, doc.nodes[bm.vn])
		line_lo := max(ini_line_start(doc.src, kt.lo), bom_len)
		line_hi := ini_next_line(doc.src, val_hi)
		append(splices, edit.Splice{
			lo        = line_lo,
			hi        = line_hi,
			seq       = len(splices),
			base_node = bm.vn,
		}) or_return
	}

	// Scalars splice at ins_pos; sections splice at EOF. When both are present and ins_pos is EOF the two
	// zero-length splices share EOF: apply_splices orders equal-lo inserts by seq, so scalars (appended first)
	// land before the new section header.
	if len(insert_buf) > 0 {
		full_ins := make([dynamic]u8, scratch)
		pushed := false
		defer if !pushed { delete(full_ins) }
		if ins_pos > bom_len && doc.src[ins_pos - 1] != '\n' && doc.src[ins_pos - 1] != '\r' {
			covered_by_del := false
			for sp in splices {
				if sp.hi == ins_pos && len(sp.text) == 0 && sp.lo < sp.hi {
					if sp.lo <= bom_len || doc.src[sp.lo - 1] == '\n' || doc.src[sp.lo - 1] == '\r' {
						covered_by_del = true
					}
					break
				}
			}
			if !covered_by_del {
				append(&full_ins, eol) or_return
			}
		}
		append(&full_ins, ..insert_buf[:]) or_return
		if is_root && ins_before_section {
			append(&full_ins, eol) or_return
		}
		flags := edit.Splice_Flags{.End_Insert} if ins_pos == u64(len(doc.src)) else {}
		append(splices, edit.Splice{
			lo    = ins_pos,
			hi    = ins_pos,
			text  = full_ins[:],
			seq   = len(splices),
			flags = flags,
		}) or_return
		append(owned_bufs, full_ins) or_return
		pushed = true
	}
	if len(section_buf) > 0 {
		eof := u64(len(doc.src))
		full_sec := make([dynamic]u8, scratch)
		pushed := false
		defer if !pushed { delete(full_sec) }
		scalar_at_eof := len(insert_buf) > 0 && ins_pos == eof && !ins_before_section
		if scalar_at_eof {
			// Scalar text ends with eol; add a blank separator unless section_buf already starts with one.
			if !(len(section_buf) > 0 && (section_buf[0] == '\n' || section_buf[0] == '\r')) {
				append(&full_sec, eol) or_return
			}
		} else if eof > bom_len && doc.src[eof - 1] != '\n' && doc.src[eof - 1] != '\r' {
			covered_by_del := false
			for sp in splices {
				if sp.hi == eof && len(sp.text) == 0 && sp.lo < sp.hi {
					if sp.lo <= bom_len || doc.src[sp.lo - 1] == '\n' || doc.src[sp.lo - 1] == '\r' {
						covered_by_del = true
					}
					break
				}
			}
			if !covered_by_del {
				append(&full_sec, eol) or_return
			}
		}
		append(&full_sec, ..section_buf[:]) or_return
		append(splices, edit.Splice{
			lo    = eof,
			hi    = eof,
			text  = full_sec[:],
			seq   = len(splices),
			flags = {.End_Insert},
		}) or_return
		append(owned_bufs, full_sec) or_return
		pushed = true
	}

	return false, nil
}

@(private = "file")
commit_ini :: proc(
	ov: ^Overlay,
	spec: Spec,
	opts: Edit_Options,
	allocator: runtime.Allocator,
) -> (res: Commit_Result, err: Edit_Error) {
	vcx := Validate_Cx{spec = spec, budget = opts.budget}
	done, _, guard_res := edit.commit_guard(ov, as(spec), opts, !opts.reflow, ini_edit_validate, &vcx, allocator) or_return
	if done {
		return guard_res, nil
	}
	doc := ov.base
	scratch := context.allocator if context.allocator.procedure != nil else allocator
	edit.ensure_linked(ov) or_return

	root_node, has_root := edit.get_node(ov, ov.root)
	if opts.reflow || !has_root || root_node.state == .Replaced || (len(root_node.facts) > 0 && !edit.facts_only_comments(root_node.facts[:], false)) ||
	   doc.format != as(spec) || len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object ||
	   .Held in doc.flags || .Dropped in doc.flags {
		return fallback_full_spell(spec, ov, opts, scratch, allocator)
	}

	splices := make([dynamic]edit.Splice, scratch)
	owned_bufs := make([dynamic][dynamic]u8, scratch)
	defer {
		for b in owned_bufs {
			delete(b)
		}
		delete(owned_bufs)
		delete(splices)
	}

	eol := edit.detect_eol(doc.src)
	if len(root_node.facts) > 0 {
		edit.emit_line_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, INI_COMMENT_SPEC, &splices, &owned_bufs, scratch) or_return
	}
	need_full := emit_container_splices(ov, doc, ov.root, tape.ROOT, true, spec, opts.budget, eol, false, &splices, &owned_bufs, scratch) or_return
	if need_full {
		return fallback_full_spell(spec, ov, opts, scratch, allocator)
	}

	if len(splices) == 0 {
		cloned := config.clone_exact_bytes(doc.src, allocator) or_return
		return Commit_Result{bytes = cloned, allocator = allocator}, nil
	}

	has_subtree_only := false
	for sp in splices {
		if .Subtree_Only in sp.flags {
			has_subtree_only = true
			break
		}
	}
	if has_subtree_only && doc_has_nonmonotonic_lo(doc) {
		for &sp in splices {
			sp.flags -= {.Subtree_Only}
		}
	}

	out, recs, rewr := edit.apply_splices(doc.src, splices[:], allocator) or_return
	if verr := validate(out, spec, {budget = opts.budget}, scratch); verr != nil {
		delete(out, allocator)
		delete(recs, allocator)
		delete(rewr, allocator)
		return {}, edit.convert_tape_error(verr)
	}
	return Commit_Result{bytes = out, splices = recs, rewritten = rewr, allocator = allocator}, nil
}
