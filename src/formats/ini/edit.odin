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
// - Section delete/reorder, positional insert, fact edits, cross-format, or `--reflow` ->
//   surgical byte splices where uniform/clean, else full-document spell via `edit.materialize_subtree` + `ini.write`.

Overlay :: edit.Overlay

edit_init :: edit.init
edit_destroy :: edit.destroy

// Commits `ov` to INI bytes, preserving untouched regions verbatim whenever possible.
@(require_results)
commit :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	resolved := edit.resolve_spec(ov, spec, opts, tape.FORMAT_ID_INI, Spec.Ini) or_return
	return commit_ini(ov, resolved, opts, allocator)
}

// Commits `ov` and returns both the new `tape.Document` and the `edit.Commit_Result`.
@(require_results)
commit_document :: proc(
	ov: ^Overlay,
	spec: Maybe(Spec) = nil,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	resolved := edit.resolve_spec(ov, spec, opts, tape.FORMAT_ID_INI, Spec.Ini) or_return
	res = commit_ini(ov, resolved, opts, allocator) or_return
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {budget = opts.budget}, wrap_prefix = "v = ", strip_nodes = 2) or_return
	return doc, res, nil
}

@(private = "file")
Ini_Edit_Cx :: struct {
	spec:         Spec,
	opts:         edit.Options,
	nonmonotonic: bool,
	eof_raw_bs:   bool,
}

@(private = "file")
Ini_Tail_Fix :: struct {
	need_space: bool,
	need_eol:   bool,
	extra_eols: int,
}

// Computes trailing-line fixes needed before emitting a new line after source offset `pos`
// (given all in-place non-move splices already in `splices`), handling:
// - unquoted values ending in literal `\` at `pos` (need `' '` before EOL so `\` stays literal),
// - unquoted open `\<eol>` continuations at `pos` (need 1 extra EOL, or 2 for bare `\r` with `\n` EOL),
// - value replacements/deletions that stripped a trailing EOL at `pos` (need `eol` even though `src[pos-1]` is EOL).
@(private = "file")
ini_tail_fix :: proc "contextless" (
	doc: ^tape.Document,
	splices: []edit.Splice,
	pos, bom_len: u64,
	eol: string,
	raw_bs_at_pos: bool,
) -> (fix: Ini_Tail_Fix) #no_bounds_check {
	src := doc.src
	if pos <= bom_len || pos > u64(len(src)) {
		return {}
	}
	eff := pos
	for _ in 0 ..< len(splices) {
		found_del := false
		for sp in splices {
			if len(sp.moves) > 0 || sp.lo >= sp.hi || sp.hi != eff {
				continue
			}
			if len(sp.text) > 0 {
				last_b := sp.text[len(sp.text) - 1]
				if last_b != '\n' && last_b != '\r' {
					if src[pos - 1] == '\n' || src[pos - 1] == '\r' {
						fix.need_eol = true
					}
					if last_b == '\\' && raw_bs_at_pos {
						fix.need_space = true
					}
				}
				return fix
			}
			eff = sp.lo
			found_del = true
			break
		}
		if !found_del || eff <= bom_len {
			break
		}
	}
	if eff <= bom_len {
		return {}
	}
	if eff < pos && (src[pos - 1] == '\n' || src[pos - 1] == '\r') && src[eff - 1] != '\n' && src[eff - 1] != '\r' {
		fix.need_eol = true
	}
	#reverse for nd in doc.nodes {
		if nd.kind == .String && nd.role == .Value && (nd.spelling & tape.SPELLING_QUOTED) == 0 && nd.n > 0 && nd.lo + u64(nd.n) == eff {
			raw := src[nd.lo:eff]
			rn := len(raw)
			if raw[rn - 1] == '\\' {
				fix.need_space = true
			} else if rn >= 2 && raw[rn - 1] == '\n' {
				if raw[rn - 2] == '\\' || (rn >= 3 && raw[rn - 2] == '\r' && raw[rn - 3] == '\\') {
					fix.extra_eols = 1
				}
			} else if rn >= 2 && raw[rn - 1] == '\r' && raw[rn - 2] == '\\' {
				fix.extra_eols = 2 if (len(eol) > 0 && eol[0] == '\n') else 1
			}
			break
		}
	}
	return fix
}

// Extracts root head-comment point splices at `at` into `out` so a move block starting at `at`
// does not absorb root leading comments into its first moved item.
@(private = "file")
extract_root_head_splices :: proc(splices: ^[dynamic]edit.Splice, at: u64, out: ^[dynamic]u8) -> runtime.Allocator_Error {
	w := 0
	for sp in splices^ {
		if sp.lo == at && sp.hi == at && sp.base_node == tape.ROOT && len(sp.moves) == 0 && .End_Insert not_in sp.flags {
			append(out, ..sp.text) or_return
			continue
		}
		splices^[w] = sp
		w += 1
	}
	resize(splices, w)
	return nil
}

@(private = "file")
ini_write_opts :: proc "contextless" (opts: edit.Options) -> Write_Options {
	return {indent = opts.indent if opts.indent <= 8 else 2, tab = opts.tab}
}

@(private = "file")
ini_materialize_and_write :: proc(
	ov: ^Overlay,
	h: edit.Handle,
	base: tape.Node_Index,
	mopts: edit.Materialize_Options,
	spec: Spec,
	wopts: Write_Options,
	scratch: runtime.Allocator,
) -> (encoded: []u8, dropped: tape.Facts, err: edit.Error) {
	tmp_doc := edit.materialize_subtree(ov, h, base, mopts, scratch) or_return
	defer tape.destroy_document(&tmp_doc)
	werr: Write_Error
	encoded, dropped, werr = write(&tmp_doc, spec, wopts, scratch)
	if werr != nil {
		return nil, {}, edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled in INI", "INI write failed")
	}
	return encoded, dropped, nil
}

@(private = "file")
ini_edit_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Ini_Edit_Cx)(data)
	return validate(src, cx.spec, {budget = cx.opts.budget}, allocator)
}

@(private = "file")
ini_value_span :: proc "contextless" (src: []u8, tok: tape.Token) -> (lo, hi: u64) {
	return edit.token_raw_span(src, tok, tape.bounds_string_quoted)
}

@(private = "file")
ini_spell_name :: proc(name: string, is_section: bool, out: ^[dynamic]u8) -> edit.Error {
	if !is_valid_ini_name(name, is_section) {
		return edit.refuse(.Bad_Name, "invalid INI section name" if is_section else "invalid INI key name")
	}
	append(out, name) or_return
	return nil
}

// Spells a newly inserted `[section]` block from overlay handle `h` into `out`, leaving every existing byte untouched.
@(private = "file")
ini_spell_section :: proc(
	ov: ^Overlay,
	h: edit.Handle,
	key: string,
	spec: Spec,
	eol: string,
	opts: edit.Options,
	scratch: runtime.Allocator,
	out: ^[dynamic]u8,
) -> edit.Error {
	if !is_valid_ini_name(key, true) {
		return edit.refuse(.Bad_Name, "invalid INI section name")
	}
	encoded, _ := ini_materialize_and_write(ov, h, tape.NO_NODE, {wrap_key = key}, spec, ini_write_opts(opts), scratch) or_return
	defer delete(encoded, scratch)
	edit.append_reflow_lines(out, encoded, eol, nil) or_return
	return nil
}

// Spells a scalar value from overlay handle `h` into `out` using INI minimal quoting rules.
// Returns `is_scalar = false` when the value is a container or null (caller falls back or refuses).
@(private = "file")
ini_spell_scalar :: proc(
	ov: ^Overlay,
	h: edit.Handle,
	spec: Spec,
	budget: tape.Budget,
	out: ^[dynamic]u8,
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
		return false, edit.refuse(.Unspellable_Value, "INI has no null value")
	}

	if n.state == .Replaced {
		if edit.append_replaced_primitive(n.val, out, ref_base, "INI has no non-finite float spelling", normalize_neg_zero = true, allow_number_text = true, bad_num_msg = "invalid INI number text") or_return {
			return true, nil
		}
		#partial switch n.val.kind {
		case .String:
			if !utf8.valid_string(n.val.text) {
				return false, edit.refuse(.Unspellable_Value, "INI string must be valid UTF-8")
			}
			eff_style := edit.inherited_style(ov, n)
			append_ini_string(out, n.val.text, eff_style) or_return
			return true, nil
		case .Bytes, .Base_Ref:
			// Fall through to `materialize_subtree` (without root comments) + `ini.write`.
		case .Raw:
			edit.validate_wrapped_raw_scalar(n.val.text, "v = ", spec, budget, build, "raw INI fragment must be a single value", ref_base, scratch) or_return
			append(out, n.val.text) or_return
			return true, nil
		case:
			return false, edit.refuse(.Unspellable_Value, "value cannot be spelled in INI")
		}
	}

	// Untouched base scalar or `.Bytes`/`.Base_Ref`: materialize without root comments via `ini.write`.
	encoded, _ := ini_materialize_and_write(ov, h, ref_base, {wrap_key = "v"}, spec, {}, scratch) or_return
	defer delete(encoded, scratch)
	val_bytes, vok := edit.strip_wrapped_kv(encoded, allow_no_space = true)
	if !vok {
		return false, edit.refuse(.Unspellable_Value, "value cannot be spelled in INI")
	}
	append(out, ..val_bytes) or_return
	return true, nil
}

@(private = "file")
append_ini_string :: proc(out: ^[dynamic]u8, s: string, style: tape.Style) -> runtime.Allocator_Error {
	switch ini_string_form(s, style, false) {
	case .Single:
		append(out, '\'') or_return
		append(out, s) or_return
		append(out, '\'') or_return
	case .Double:
		return config.append_double_quoted(out, s, false)
	case .Empty:
	case .Plain:
		append(out, s) or_return
	}
	return nil
}

@(private = "file")
ini_spell_document :: proc(spec: Spec, ov: ^Overlay, out: ^[dynamic]u8, opts: edit.Options, scratch: runtime.Allocator) -> (dropped: tape.Facts, err: edit.Error) {
	encoded, w_dropped := ini_materialize_and_write(ov, ov.root, tape.ROOT, {flags = {.Include_Root_Comments}}, spec, ini_write_opts(opts), scratch) or_return
	defer delete(encoded, scratch)
	append(out, ..encoded) or_return
	return w_dropped, nil
}

@(private = "file")
ini_nonmonotonic :: proc "contextless" (doc: ^tape.Document) -> bool {
	return edit.doc_has_nonmonotonic_lo(doc, skip_obj_keys = true, check_obj_facts = true)
}

// Returns the earliest line start among `kind` comment facts on `node`, clamped by `cur`.
// Stops at blank-line fences unless `cross_blank` is true (used when computing upper deletion
// bounds so comments attached to a following section or root footer are never deleted).
@(private = "file")
earliest_comment_line :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index, kind: tape.Fact_Kind, cur: u64, cross_blank := false) -> u64 #no_bounds_check {
	if kind not_in doc.present || node == tape.NO_NODE {
		return cur
	}
	if cross_blank {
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
	if kind == .Comment {
		return edit.leading_comment_line_lo(doc, node, cur, 0)
	}
	lo := cur
	found_any := false
	#reverse for f in tape.facts_of(doc, node) {
		if f.kind != kind {
			continue
		}
		f_end := f.lo + u64(f.n)
		if f_end > lo {
			continue
		}
		if found_any {
			breaks := 0
			non_ws := false
			for p := f_end; p < lo; p += 1 {
				b := doc.src[p]
				if b == '\n' || (b == '\r' && (p + 1 >= lo || doc.src[p + 1] != '\n')) {
					breaks += 1
					if breaks > 1 {
						break
					}
				} else if b != ' ' && b != '\t' && b != '\r' {
					non_ws = true
					break
				}
			}
			if breaks > 1 || non_ws {
				break
			}
		} else if !edit.range_only_ws(doc.src, f_end, lo) {
			break
		}
		cl := edit.line_start(doc.src, f.lo)
		if cl < lo {
			lo = cl
			found_any = true
		}
	}
	return lo
}

// Reports whether offset `pos` falls strictly inside any `.String` token span in `doc` (handles `\`-continuation lines).
@(private = "file")
in_string_token :: proc "contextless" (doc: ^tape.Document, pos: u64) -> bool #no_bounds_check {
	for nd in doc.nodes {
		if nd.kind == .String && nd.role == .Value && pos > nd.lo && pos < nd.lo + u64(nd.n) {
			return true
		}
	}
	return false
}

// Reports whether `doc.src` contains reopened `[section]` blocks (interleaved `[a]..[b]..[a]` or consecutive `[a]..[a]`).
@(private = "file")
doc_has_reopened_sections :: proc(doc: ^tape.Document, base_list: []edit.Base_Member, bom_len: u64, nonmonotonic: bool) -> bool #no_bounds_check {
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
		if q < n && src[q] == '[' && !in_string_token(doc, q) {
			hdr_count += 1
		}
		p = edit.next_line(src, q)
	}
	return hdr_count != sec_count || nonmonotonic
}

@(private = "file")
INI_COMMENT_SPEC :: edit.Line_Comment_Spec{
	prefix      = "#",
	alt_marker  = ';',
	indent_head = true,
}

@(private = "file")
section_has_header_between :: proc "contextless" (doc: ^tape.Document, lo, hi: u64) -> bool #no_bounds_check {
	src := doc.src
	a := min(lo, u64(len(src)))
	b := min(hi, u64(len(src)))
	p := a
	for p < b {
		q := p
		for q < b && config.is_hws(src[q]) {
			q += 1
		}
		if q < b && src[q] == '[' && !in_string_token(doc, q) {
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
has_non_root_foot :: proc "contextless" (facts: []edit.Fact_Override) -> bool {
	for f in facts {
		if f.kind == .Comment_Foot && !f.deleted {
			return true
		}
	}
	return false
}

@(private = "file")
section_header_end :: proc "contextless" (src: []u8, open_lo: u64) -> u64 #no_bounds_check {
	n := u64(len(src))
	p := min(open_lo, n)
	for p < n && src[p] != '\n' && src[p] != '\r' && src[p] != '#' && src[p] != ';' {
		if src[p] == ']' {
			return p + 1
		}
		p += 1
	}
	return edit.trim_left_hws(src, p)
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
	cx: ^Ini_Edit_Cx,
	ov: ^Overlay,
	doc: ^tape.Document,
	container_handle: edit.Handle,
	base_container: tape.Node_Index,
	is_root: bool,
	eol: string,
	splices: ^[dynamic]edit.Splice,
	scratch: runtime.Allocator,
	out_tail_append: ^[dynamic]u8 = nil,
) -> (need_full: bool, err: edit.Error) {
	spec := cx.spec
	budget := cx.opts.budget
	order_err: edit.Error
	members, owned_keys := edit.effective_members(ov, container_handle, scratch, &order_err) or_return
	defer edit.destroy_effective_members(members, owned_keys, scratch)
	if order_err != nil {
		return false, order_err
	}

	base_list, has_dups := edit.collect_base_members(doc, base_container, scratch, bail_on_dups = true) or_return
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
	ins_scalar_texts := make([dynamic][]u8, scratch)
	ins_sec_texts := make([dynamic][]u8, scratch)

	reopened_checked, reopened := false, false
	prev_scalar_idx := -1
	prev_sec_idx := -1
	saw_scalar_insert := false
	saw_section_insert := false
	scalar_need_move := false
	sec_need_move := false

	for m in members {
		if m.is_inserted {
			mkind := edit.node_kind(ov, m.handle)
			if cn, cok := edit.get_node(ov, m.handle); cok && len(cn.facts) > 0 {
				if mkind >= .Array || len(cn.facts) != 1 || cn.facts[0].kind != .Style {
					return true, nil
				}
			}
			if mkind >= .Array {
				if !is_root || mkind != .Object {
					return true, nil
				}
				saw_section_insert = true
				sline := make([dynamic]u8, scratch)
				ini_spell_section(ov, m.handle, m.key, spec, eol, cx.opts, scratch, &sline) or_return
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
			is_sc := ini_spell_scalar(ov, m.handle, spec, budget, &vbuf, scratch) or_return
			if !is_sc {
				return true, nil
			}
			line := make([dynamic]u8, scratch)
			if len(ins_indent) > 0 {
				append(&line, ins_indent) or_return
			}
			ini_spell_name(m.key, false, &line) or_return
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

	if is_root && len(sec_slots) > 1 {
		sec_seen := make(map[string]struct{}, len(sec_slots), scratch) or_return
		for m in members {
			is_sec := (edit.node_kind(ov, m.handle) == .Object) if m.is_inserted else (m.base_idx >= 0 && m.base_idx < len(base_list) && base_list[m.base_idx].is_obj)
			if !is_sec {
				continue
			}
			if m.key in sec_seen {
				return false, edit.refuse(.Unspellable_Value, "duplicate INI section name")
			}
			sec_seen[m.key] = {}
		}
	}

	if is_root && (sec_need_move || len(sec_slots) > 0) {
		for bm, idx in base_list {
			if bm.is_obj && (!survived[idx] || sec_need_move) {
				if !reopened_checked {
					reopened = doc_has_reopened_sections(doc, base_list[:], bom_len, cx.nonmonotonic)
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
	base_to_scalar: []int
	last_scalar_bm := -1
	if scalar_need_move {
		if !is_root && cx.nonmonotonic {
			return true, nil
		}
		base_to_scalar = make([]int, len(base_list), scratch)
		for i in 0 ..< len(base_to_scalar) {
			base_to_scalar[i] = -1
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
			if !survived[idx] && head_lo < line_lo {
				return true, nil
			}
			if len(scalar_items) > 0 {
				prev_it := scalar_items[len(scalar_items) - 1]
				if prev_it.hi < head_lo || head_lo < prev_it.hi {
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
			if section_has_header_between(doc, scalar_items[0].lo, scalar_items[len(scalar_items) - 1].hi) {
				return true, nil
			}
		}
	}

	// Build physical section table when section reordering is needed.
	sec_items := make([dynamic]Ini_Sec_Item, scratch)
	base_to_sec: []int
	last_sec_bm := -1
	if is_root && sec_need_move {
		if cx.nonmonotonic {
			return true, nil
		}
		base_to_sec = make([]int, len(base_list), scratch)
		for i in 0 ..< len(base_to_sec) {
			base_to_sec[i] = -1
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
		if len(sec_items) > 1 {
			first_gap := sec_items[0].gap
			for si in sec_items[1 : len(sec_items) - 1] {
				if string(si.gap) != string(first_gap) {
					return true, nil
				}
			}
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
					reopened = doc_has_reopened_sections(doc, base_list[:], bom_len, cx.nonmonotonic)
					reopened_checked = true
				}
				if reopened {
					return true, nil
				}
				kbuf := make([dynamic]u8, scratch)
				ini_spell_name(m.key, true, &kbuf) or_return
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
				if has_non_root_foot(child.facts[:]) {
					return false, edit.refuse(.Fact_No_Place, "INI only supports foot comments on the root")
				}
				if !edit.facts_only_comments(child.facts[:], true) {
					return true, nil
				}
				sec_lo := doc.nodes[bm.kn].lo
				hdr_hi := section_header_end(doc.src, doc.nodes[bm.vn].lo)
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
			sub_full := emit_container_splices(cx, ov, doc, m.handle, bm.vn, false, eol, splices, scratch, sec_tail) or_return
			if sub_full {
				return true, nil
			}
			continue
		}

		// Surviving scalar member (global or inside a section).
		if m.renamed {
			kbuf := make([dynamic]u8, scratch)
			ini_spell_name(m.key, false, &kbuf) or_return
			kt := doc.nodes[bm.kn]
			edit.push_splice(splices, kt.lo, kt.lo + u64(kt.n), kbuf[:], bm.kn) or_return
		}

		if m.handle != edit.NO_HANDLE {
			if child, cok := edit.get_node(ov, m.handle); cok {
				if len(child.facts) > 0 {
					if has_non_root_foot(child.facts[:]) {
						return false, edit.refuse(.Fact_No_Place, "INI only supports foot comments on the root")
					}
					if !edit.facts_only_comments(child.facts[:], true) {
						return true, nil
					}
				}
				// Emit value replacement before inline comment splices so equal-offset empty-value EOF splices order value first.
				has_val_edit := child.state == .Replaced || (child.has_edits && len(child.facts) == 0)
				if has_val_edit {
					vbuf := make([dynamic]u8, scratch)
					is_sc := ini_spell_scalar(ov, m.handle, spec, budget, &vbuf, scratch) or_return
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
					if !is_quoted && len(vbuf) > 0 && vbuf[len(vbuf) - 1] == '\\' {
						if val_hi < u64(len(doc.src)) && (doc.src[val_hi] == '\n' || doc.src[val_hi] == '\r') {
							append(&vbuf, ' ') or_return
							subtree_only = false
						} else if val_hi == u64(len(doc.src)) {
							cx.eof_raw_bs = true
						}
					}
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
					val_lo, val_hi := ini_value_span(doc.src, vt)
					pre_n := len(splices^)
					edit.emit_line_comment_splices(doc, bm.vn, child.facts[:], kt.lo, val_hi, false, eol, INI_COMMENT_SPEC, splices, scratch) or_return
					// Keep one space when deleting an inline comment after an unquoted value ending in `\` so `\` cannot turn into a line continuation.
					if !has_val_edit && vt.kind == .String && (vt.spelling & tape.SPELLING_QUOTED) == 0 && val_hi > val_lo && doc.src[val_hi - 1] == '\\' {
						for &sp in splices^[pre_n:] {
							if len(sp.moves) == 0 && len(sp.text) == 0 && sp.lo == val_hi && sp.hi > val_hi + 1 && config.is_hws(doc.src[val_hi]) {
								sp.lo = val_hi + 1
							}
						}
					}
					if val_hi == u64(len(doc.src)) {
						for f in child.facts {
							if f.kind == .Comment_Inline && !f.deleted && len(f.values) > 0 {
								cx.eof_raw_bs = false
							}
						}
					}
				}
			}
		}
	}

	// Emit scalar deletions / move-reorder, and section deletions / move-reorder.
	if scalar_need_move && len(scalar_items) > 0 {
		move_hi := scalar_items[len(scalar_items) - 1].hi
		if last_scalar_bm >= 0 && survived[last_scalar_bm] && move_hi == u64(len(doc.src)) {
			last_slot := -1
			for sr, si in scalar_slots {
				if !sr.is_ins && sr.base_idx == last_scalar_bm {
					last_slot = si
					break
				}
			}
			if last_slot >= 0 && last_slot + 1 < len(scalar_slots) {
				has_point_eof := false
				for sp in splices^ {
					if sp.lo == move_hi && sp.hi == move_hi && len(sp.moves) == 0 && len(sp.text) > 0 && .End_Insert not_in sp.flags {
						has_point_eof = true
						break
					}
				}
				if has_point_eof {
					if cx.eof_raw_bs {
						edit.push_splice(splices, move_hi, move_hi, transmute([]u8)string(" "), base_list[last_scalar_bm].vn) or_return
					}
				} else {
					tfix := ini_tail_fix(doc, splices^[:], move_hi, bom_len, eol, cx.eof_raw_bs)
					if tfix.need_space {
						edit.push_splice(splices, move_hi, move_hi, transmute([]u8)string(" "), base_list[last_scalar_bm].vn) or_return
					}
					move_eols := tfix.extra_eols + (1 if tfix.need_eol else 0)
					if move_eols > 0 {
						eol_buf := make([dynamic]u8, 0, move_eols * len(eol), scratch) or_return
						for _ in 0 ..< move_eols {
							append(&eol_buf, eol) or_return
						}
						ins_i := len(ins_scalar_texts)
						append(&ins_scalar_texts, eol_buf[:]) or_return
						inject_at(&scalar_slots, last_slot + 1, edit.Move_Slot{is_ins = true, ins_idx = ins_i}) or_return
					}
				}
			}
		}
		lead_buf := make([dynamic]u8, scratch)
		if is_root {
			extract_root_head_splices(splices, scalar_items[0].lo, &lead_buf) or_return
		}
		edit.emit_line_reorder_moves(doc.src, scalar_items[:], scalar_slots[:], ins_scalar_texts[:], eol, base_container, last_scalar_bm >= 0 && survived[last_scalar_bm], splices, scratch, base_to_scalar, leading_text = lead_buf[:]) or_return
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
		sep := sec_items[0].gap if len(sec_items) > 1 && len(sec_items[0].gap) > 0 else transmute([]u8)eol
		move_hi := sec_items[len(sec_items) - 1].body_hi
		eof_buf := make([dynamic]u8, scratch)
		has_eof := false
		if last_sec_bm >= 0 && survived[last_sec_bm] {
			has_eof = edit.extract_point_splices_suffix(splices, move_hi, &eof_buf) or_return
		}
		last_sec_fix: Ini_Tail_Fix
		if last_sec_bm >= 0 && survived[last_sec_bm] && move_hi == u64(len(doc.src)) && !has_eof {
			last_sec_fix = ini_tail_fix(doc, splices^[:], move_hi, bom_len, eol, cx.eof_raw_bs)
		}

		moves := make([dynamic]edit.Move, 0, len(sec_slots) * 3 + 4, scratch)
		lead_buf := make([dynamic]u8, scratch)
		extract_root_head_splices(splices, sec_items[0].head_lo, &lead_buf) or_return
		if len(lead_buf) > 0 {
			append(&moves, edit.Move{text = lead_buf[:], written = true}) or_return
		}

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
				if len(sec_items) > 1 && len(sec_items[0].gap) == 0 && !sr.is_ins && !sec_slots[pos - 1].is_ins {
					// Uniform tight layout between existing sections.
				} else {
					append(&moves, edit.Move{text = sep, written = true}) or_return
				}
			}
			if sr.is_ins {
				append(&moves, edit.Move{text = ins_sec_texts[sr.ins_idx], written = true}) or_return
			} else {
				si_idx := base_to_sec[sr.base_idx]
				it := &sec_items[si_idx]
				append(&moves, edit.Move{lo = it.head_lo, hi = it.body_hi}) or_return
				is_last_sec := si_idx == len(sec_items) - 1
				sec_eof := is_last_sec && has_eof
				if sec_eof {
					append(&moves, edit.Move{text = eof_buf[:], written = true}) or_return
				}
				end_b := eof_buf[len(eof_buf) - 1] if sec_eof else (doc.src[it.body_hi - 1] if it.body_hi > it.head_lo else u8('\n'))
				ended_nl := end_b == '\n' || end_b == '\r'
				followed := len(it.tail_append) > 0 || pos + 1 < len(sec_slots)
				if is_last_sec && followed {
					if sec_eof {
						if !ended_nl && end_b == '\\' && cx.eof_raw_bs {
							append(&moves, edit.Move{text = transmute([]u8)string(" "), written = true}) or_return
						}
					} else {
						if last_sec_fix.need_space {
							append(&moves, edit.Move{text = transmute([]u8)string(" "), written = true}) or_return
							ended_nl = false
						}
						if last_sec_fix.need_eol {
							ended_nl = false
						}
						for _ in 0 ..< last_sec_fix.extra_eols {
							append(&moves, edit.Move{text = transmute([]u8)eol, written = true}) or_return
						}
					}
				}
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
				sec_hi = earliest_comment_line(doc, next_sec_node, .Comment, sec_hi, cross_blank = true)
			} else {
				sec_hi = earliest_comment_line(doc, tape.ROOT, .Comment_Foot, sec_hi, cross_blank = true)
			}
			if sec_hi < sec_lo {
				return true, nil
			}
			edit.push_splice(splices, sec_lo, sec_hi, base_node = bm.vn) or_return
		}
	}

	eof := u64(len(doc.src))
	if len(insert_buf) > 0 {
		if out_tail_append != nil {
			append(out_tail_append, ..insert_buf[:]) or_return
		} else if ins_pos == eof && !(is_root && ins_before_section) {
			// Defer leading EOL / continuation termination to `ini_struct_emit`'s EOF consolidation.
			edit.push_splice(splices, eof, eof, insert_buf[:], end_insert = true) or_return
		} else {
			full_ins := make([dynamic]u8, scratch)
			if edit.need_leading_eol(doc.src, splices^[:], ins_pos, bom_len) {
				append(&full_ins, eol) or_return
			}
			append(&full_ins, ..insert_buf[:]) or_return
			if is_root && ins_before_section {
				append(&full_ins, eol) or_return
			}
			edit.push_splice(splices, ins_pos, ins_pos, full_ins[:], end_insert = ins_pos == eof) or_return
		}
	}
	if len(section_buf) > 0 {
		sec_ins_pos := max(earliest_comment_line(doc, tape.ROOT, .Comment_Foot, eof), bom_len)
		if sec_ins_pos == eof {
			// Defer leading EOL / continuation termination to `ini_struct_emit`'s EOF consolidation.
			edit.push_splice(splices, eof, eof, section_buf[:], end_insert = true) or_return
		} else {
			full_sec := make([dynamic]u8, scratch)
			if edit.need_leading_eol(doc.src, splices^[:], sec_ins_pos, bom_len) {
				if section_buf[0] != '\n' && section_buf[0] != '\r' {
					append(&full_sec, eol) or_return
				}
			}
			append(&full_sec, ..section_buf[:]) or_return
			append(&full_sec, eol) or_return
			edit.push_splice(splices, sec_ins_pos, sec_ins_pos, full_sec[:]) or_return
		}
	}

	return false, nil
}

@(private = "file")
ini_spell_cb :: proc(user: rawptr, ov: ^Overlay, out: ^[dynamic]u8, scratch: runtime.Allocator) -> (tape.Facts, edit.Error) {
	cx := (^Ini_Edit_Cx)(user)
	return ini_spell_document(cx.spec, ov, out, cx.opts, scratch)
}

@(private = "file", require_results)
ini_reflow_or_refuse :: #force_inline proc(
	cx: ^Ini_Edit_Cx,
	ov: ^Overlay,
	doc: ^tape.Document,
	same_format: bool,
	msg: string,
	splices: ^[dynamic]edit.Splice,
	dropped: ^tape.Facts,
	scratch: runtime.Allocator,
) -> edit.Error {
	return edit.reflow_or_refuse(cx.opts.reflow, ov, doc, same_format, msg, splices, dropped, scratch, cx, ini_spell_cb)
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
) -> edit.Error {
	cx := (^Ini_Edit_Cx)(user)
	cx.nonmonotonic = ini_nonmonotonic(doc)
	same_format, need_reflow := edit.struct_root_needs_reflow(ov, doc, as(cx.spec), cx.opts.reflow)
	if need_reflow {
		return ini_reflow_or_refuse(cx, ov, doc, same_format, "INI edit requires --reflow", splices, dropped, scratch)
	}

	root_node, _ := edit.get_node(ov, ov.root)
	if len(root_node.facts) > 0 {
		edit.emit_line_comment_splices(doc, tape.ROOT, root_node.facts[:], 0, u64(len(doc.src)), true, eol, INI_COMMENT_SPEC, splices, scratch) or_return
	}
	need_full := emit_container_splices(cx, ov, doc, ov.root, tape.ROOT, true, eol, splices, scratch) or_return
	if need_full {
		return ini_reflow_or_refuse(cx, ov, doc, same_format, "INI structural edit requires --reflow", splices, dropped, scratch)
	}

	// Consolidate all EOF appends (child/root scalar inserts, new sections, root foot comments) after any
	// non-End_Insert EOF point splices (empty-value edits, inline comments), terminating trailing `\` / `\<eol>`.
	eof := u64(len(doc.src))
	bom_len := u64(spell.bom_length(doc.src))
	head_buf := make([dynamic]u8, scratch)
	append_buf := make([dynamic]u8, scratch)
	foot_buf := make([dynamic]u8, scratch)
	if len(splices^) > 0 {
		w := 0
		for sp in splices^ {
			if sp.lo == eof && sp.hi == eof && len(sp.moves) == 0 {
				if .End_Insert in sp.flags {
					if sp.base_node == tape.ROOT {
						txt := sp.text
						if len(eol) > 0 && len(txt) >= len(eol) && string(txt[:len(eol)]) == eol {
							txt = txt[len(eol):]
						}
						append(&foot_buf, ..txt) or_return
						continue
					}
					append(&append_buf, ..sp.text) or_return
					continue
				}
				if sp.base_node == tape.ROOT {
					append(&head_buf, ..sp.text) or_return
					continue
				}
			}
			splices^[w] = sp
			w += 1
		}
		resize(splices, w)
	}
	if len(append_buf) > 0 || len(foot_buf) > 0 {
		point_buf := make([dynamic]u8, scratch)
		_ = edit.extract_point_splices_suffix(splices, eof, &point_buf) or_return
		full_eof := make([dynamic]u8, scratch)
		append(&full_eof, ..head_buf[:]) or_return
		append(&full_eof, ..point_buf[:]) or_return
		if len(point_buf) > 0 {
			last_b := point_buf[len(point_buf) - 1]
			if last_b != '\n' && last_b != '\r' {
				if last_b == '\\' && cx.eof_raw_bs {
					append(&full_eof, ' ') or_return
				}
				append(&full_eof, eol) or_return
			}
		} else if len(head_buf) == 0 {
			tfix := ini_tail_fix(doc, splices^[:], eof, bom_len, eol, cx.eof_raw_bs)
			if tfix.need_space {
				append(&full_eof, ' ') or_return
			}
			if tfix.need_eol || edit.need_leading_eol(doc.src, splices^[:], eof, bom_len) {
				append(&full_eof, eol) or_return
			}
			for _ in 0 ..< tfix.extra_eols {
				append(&full_eof, eol) or_return
			}
		}
		append(&full_eof, ..append_buf[:]) or_return
		append(&full_eof, ..foot_buf[:]) or_return
		edit.push_splice(splices, eof, eof, full_eof[:], tape.ROOT, full_rewalk = true, end_insert = true) or_return
	} else if len(head_buf) > 0 {
		edit.push_splice(splices, eof, eof, head_buf[:], tape.ROOT) or_return
	}

	has_subtree_only := false
	for sp in splices^ {
		if .Subtree_Only in sp.flags {
			has_subtree_only = true
			break
		}
	}
	if has_subtree_only && cx.nonmonotonic {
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
	opts: edit.Options,
	allocator: runtime.Allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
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
