package dsv

import "base:runtime"
import "core:slice"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving DSV (CSV, TSV, Plain) editing over `edit.Overlay`, reusing `dsv.write`
// for cell and table spelling and `walk_fragment` for incremental cell splicing.

Overlay :: edit.Overlay
Edit_Error :: edit.Error

edit_init :: edit.init
edit_destroy :: edit.destroy

// Commits edits in `ov` into fresh bytes in `allocator`, preserving untargeted rows, cells, and line endings.
@(require_results)
commit :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := edit.Options{}, allocator := context.allocator) -> (res: edit.Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, FIRST_ID) or_return
	return commit_dsv(ov, resolved, opts, allocator)
}

// Commits edits in `ov` and returns both the spliced `tape.Document` and the `edit.Commit_Result`.
@(require_results)
commit_document :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := edit.Options{}, allocator := context.allocator) -> (doc: tape.Document, res: edit.Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, FIRST_ID) or_return
	res = commit_dsv(ov, resolved, opts, allocator) or_return
	dopts := dsv_options_of(ov.base, resolved)
	ddups := dsv_dups_of(ov.base)
	ctx := Dsv_Edit_Ctx{spec = resolved, dopts = dopts}
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {format = dopts, dups = ddups, tolerate = opts.tolerate}, custom_walker = dsv_walk_fragment_cb, custom_walker_data = &ctx) or_return
	return doc, res, nil
}

@(private = "file")
Dsv_Edit_Ctx :: struct {
	spec:  Spec,
	dopts: tape.Dsv_Options,
}

@(private, require_results)
tabular_ext_of :: proc "contextless" (doc: ^tape.Document) -> (tape.Tabular_Ext, bool) {
	if doc == nil || doc.ext == nil {
		return {}, false
	}
	return doc.ext.format.(tape.Tabular_Ext)
}

@(private, require_results)
dsv_options_of :: proc "contextless" (doc: ^tape.Document, spec: Spec) -> (d: tape.Dsv_Options) {
	d, _ = inherit_dsv_options(doc, spec)
	d.delimiter = spec_delimiter(spec, d.delimiter)
	return
}

@(private, require_results)
dsv_dups_of :: proc "contextless" (doc: ^tape.Document) -> tape.Duplicates {
	if tex, ok := tabular_ext_of(doc); ok {
		return tex.dups
	}
	return .Default
}

// Walks `src[range.lo:range.hi]` as a single DSV cell (including an empty cell) for incremental tape splicing.
@(private = "file")
dsv_walk_fragment_cb :: proc(data: rawptr, src: []u8, range: edit.Byte_Range, ctx: edit.Fragment_Context, allocator: runtime.Allocator) -> (ft: edit.Fragment_Tape, err: tape.Error) {
	_ = ctx
	dc := (^Dsv_Edit_Ctx)(data)
	sub := src[range.lo:range.hi]
	if len(sub) == 0 {
		out_nodes, aerr := make([]tape.Node, 1, allocator)
		if aerr = hook.took(aerr, raw_data(out_nodes), 1); aerr != nil {
			return {}, aerr
		}
		out_nodes[0] = tape.Node{lo = range.lo, kind = empty_cell_kind(dc.spec, dc.dopts.infer), role = .Value}
		return {nodes = out_nodes, allocator = allocator}, nil
	}
	cell_opts := dc.dopts
	cell_opts.no_header = true
	cell_opts.comment = 0
	d := build(sub, dc.spec, {format = cell_opts}, allocator) or_return
	ft = edit.shift_fragment_tape(&d, range.lo, 2, 0, allocator) or_return
	return ft, nil
}

// Validates a `.Raw` cell fragment against DSV framing invariants (empty lone row, leading comment byte, line ends,
// and unquoted delimiter bytes).
@(private)
check_raw_cell :: proc "contextless" (cx: ^Dsv_Compose_Cx, raw: string, col: int, single_col: bool) -> Edit_Error {
	if (single_col && len(raw) == 0) || (col == 0 && cx.dopts.comment != 0 && len(raw) > 0 && raw[0] == cx.dopts.comment) {
		return edit.refuse(.Unspellable_Value, "raw cell breaks DSV framing")
	}
	delim := cx.dopts.delimiter
	in_q := false
	esc := false
	for i := 0; i < len(raw); i += 1 {
		b := raw[i]
		if b == '\r' || b == '\n' {
			return edit.refuse(.Unspellable_Value, "raw cell contains line break")
		}
		switch cx.spec {
		case .Csv:
			if i == 0 && b == '"' {
				in_q = true
			} else if in_q && b == '"' {
				if i + 1 < len(raw) && raw[i + 1] == '"' {
					i += 1
				} else {
					in_q = false
				}
			} else if !in_q && b == delim {
				return edit.refuse(.Unspellable_Value, "raw cell contains unquoted delimiter")
			}
		case .Tsv:
			if esc {
				esc = false
			} else if b == '\\' {
				esc = true
			} else if b == delim {
				return edit.refuse(.Unspellable_Value, "raw cell contains unescaped delimiter")
			}
		case .Plain:
			if b == delim {
				return edit.refuse(.Unspellable_Value, "raw cell contains delimiter")
			}
		}
	}
	return nil
}

// Appends scalar cell bytes `b` directly into `out` under `(cx.cells, cx.dopts, cx.tables)` at column `col`,
// matching `dsv.write` without materializing a temporary `tape.Document`.
@(private = "file")
append_dsv_cell_bytes :: proc(cx: ^Dsv_Compose_Cx, b: []u8, col: int, typed, started: bool, out: ^[dynamic]u8) -> Edit_Error {
	known_special := len(b) > 0 && has_special_tables(&cx.tables, cx.cells, b)
	if len(b) > 0 && ((!typed && !cx.tables.lead[b[0]]) || (typed && cx.tables.typed_plain)) && !known_special {
		append(out, ..b) or_return
		return nil
	}
	if len(b) <= 1024 {
		// Worst-case escaped/quoted expansion of <= 1024 B fits in ROOM_MAX (4096 B) without heap allocation.
		stack_buf: [ops_write.ROOM_MAX]u8 = ---
		wout := ops_write.Out{buf = &stack_buf[0], size = ops_write.ROOM_MAX}
		if !write_cell_spelled_out(&wout, cx.cells, cx.dopts, b, col, started, 0, typed, known_special) {
			return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
		}
		append(out, ..stack_buf[:wout.cursor]) or_return
		return nil
	}
	wout: ops_write.Out
	ops_write.out_start(&wout, cx.allocator, {}, 0) or_return
	defer ops_write.out_drop(&wout)
	if !write_cell_spelled_out(&wout, cx.cells, cx.dopts, b, col, started, 0, typed, known_special) {
		return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
	}
	if wout.err != nil {
		if aerr, ok := wout.err.(runtime.Allocator_Error); ok {
			return aerr
		}
		return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
	}
	append(out, ..wout.buf[:wout.cursor]) or_return
	return nil
}

// Spells a single scalar cell directly into `out` at column `col` when `h` holds a replaced scalar `Edit_Value`,
// falling back to `materialize_subtree` + `dsv.write` for `.Bytes`, `.Base_Ref`, or non-replaced handles (invalid
// `.Number_Text` is refused directly by `edit.append_replaced_primitive`).
@(private)
dsv_spell_cell :: proc(cx: ^Dsv_Compose_Cx, h: edit.Handle, col: int, single_col, started: bool, out: ^[dynamic]u8) -> Edit_Error {
	bad_msg :: "value cannot be spelled as a DSV cell"
	if h == edit.NO_HANDLE {
		return nil
	}
	if edit.node_kind(cx.ov, h) >= .Array {
		return edit.refuse(.Unspellable_Value, "DSV cell must be a scalar value")
	}
	if n, ok := edit.get_node(cx.ov, h); ok && n.state == .Replaced {
		start := len(out)
		if spelled := edit.append_replaced_primitive(n.val, out, tape.NO_NODE, bad_msg, allow_number_text = true, bad_num_msg = bad_msg) or_return; spelled {
			if cx.tables.typed_plain {
				return nil
			}
			num_buf: [72]u8 = ---
			b: []u8
			if n.val.kind == .Number_Text {
				b = transmute([]u8)n.val.text
			} else {
				copy(num_buf[:], out[start:])
				b = num_buf[:len(out) - start]
			}
			resize(out, start)
			return append_dsv_cell_bytes(cx, b, col, true, started, out)
		}
		#partial switch n.val.kind {
		case .Raw:
			check_raw_cell(cx, n.val.text, col, single_col) or_return
			append(out, n.val.text) or_return
			return nil
		case .Null:
			if single_col {
				return edit.refuse(.Unspellable_Value, bad_msg)
			}
			return nil
		case .String:
			if cx.spec == .Csv && !cx.dopts.infer && len(n.val.text) == 0 && !single_col {
				return nil
			}
			b := transmute([]u8)n.val.text
			if !kernel.utf8_valid(b) {
				return edit.refuse(.Unspellable_Value, bad_msg)
			}
			return append_dsv_cell_bytes(cx, b, col, false, started, out)
		}
	}
	tmp_doc := edit.materialize_subtree(cx.ov, h, tape.NO_NODE, {}, cx.allocator) or_return
	defer tape.destroy_document(&tmp_doc)
	cell_opts := cx.dopts
	cell_opts.no_header, cell_opts.crlf = true, false
	text, _, werr := write(&tmp_doc, cx.spec, {format = cell_opts}, cx.allocator)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, bad_msg)
	}
	defer delete(text, cx.allocator)
	cell := text
	if len(cell) > 0 && cell[len(cell) - 1] == '\n' {
		cell = cell[:len(cell) - 1]
		if len(cell) > 0 && cell[len(cell) - 1] == '\r' {
			cell = cell[:len(cell) - 1]
		}
	}
	append(out, ..cell) or_return
	return nil
}

@(private)
record_dropped_facts :: proc "contextless" (cx: ^Dsv_Compose_Cx, n: ^edit.Edit_Node) {
	for f in n.facts {
		if !f.deleted {
			cx.dropped += {f.kind}
		}
	}
}

@(private, require_results)
get_header_keys :: proc(cx: ^Dsv_Compose_Cx) -> (keys: []string, err: runtime.Allocator_Error) {
	if !cx.hdr_keys_loaded {
		cx.hdr_keys = tabular_header_keys(cx, cx.allocator) or_return
		if len(cx.hdr_keys) > tape.SMALL_OBJECT {
			n, sok := tape.tabular_slots_len(len(cx.hdr_keys))
			if !sok {
				return nil, .Out_Of_Memory
			}
			slots := make([]u32, n, cx.allocator) or_return
			if slots_insert_unique(slots, cx.hdr_keys) {
				delete(slots, cx.allocator)
			} else {
				cx.hdr_slots = slots
				cx.row_cols = make([]int, len(cx.hdr_keys), cx.allocator) or_return
			}
		}
		cx.hdr_keys_loaded = true
	}
	return cx.hdr_keys, nil
}

@(private = "file", require_results)
tabular_header_keys :: proc(cx: ^Dsv_Compose_Cx, allocator: runtime.Allocator) -> (out: []string, err: runtime.Allocator_Error) {
	if cx.dopts.no_header {
		return nil, nil
	}
	ext, ok := tabular_ext_of(cx.doc)
	if !ok || len(ext.tables) == 0 || ext.tables[0].keys_n == 0 {
		return nil, nil
	}
	t := ext.tables[0]
	kslice := ext.keys[t.keys_lo:][:t.keys_n]
	out = make([]string, len(kslice), allocator) or_return
	for kt, i in kslice {
		tk := edit.decode_token_text_tmp(cx.doc, kt, allocator) or_return
		out[i] = tk.text
	}
	return out, nil
}

@(private)
emit_tabular_facts :: proc(cx: ^Dsv_Compose_Cx, node: tape.Node_Index, n: ^edit.Edit_Node, row_lo, bom: u64, foot_only, eof_ends_nl: bool) -> Edit_Error {
	for f in n.facts {
		if foot_only {
			if f.kind != .Comment_Foot {
				continue
			}
		} else if f.kind == .Comment_Foot && node == tape.ROOT {
			continue
		}
		#partial switch f.kind {
		case .Comment, .Comment_Foot:
			if f.kind == .Comment_Foot && node != tape.ROOT {
				if !f.deleted {
					cx.dropped += {f.kind}
				}
				continue
			}
			if cx.dopts.comment == 0 {
				if !f.deleted {
					cx.dropped += {f.kind}
				}
				continue
			}
			existing := edit.collect_base_facts(cx.doc, node, f.kind, cx.allocator) or_return
			defer delete(existing)
			if f.deleted || len(f.values) == 0 {
				for bf in existing {
					clo := max(bom, edit.line_start(cx.src, bf.lo))
					chi := edit.next_line(cx.src, bf.lo + u64(bf.n))
					edit.push_splice(cx.splices, clo, chi, base_node = node, full_rewalk = true) or_return
				}
				continue
			}
			sub_lines := make([dynamic]string, 0, len(f.values), cx.allocator) or_return
			defer delete(sub_lines)
			for line in f.values {
				rem := transmute([]u8)line
				for {
					seg, rest, more := ops_write.next_comment_line(rem)
					append(&sub_lines, string(seg)) or_return
					if !more {
						break
					}
					rem = rest
				}
			}
			pos := row_lo if f.kind == .Comment else u64(len(cx.src))
			edit.validate_comment_lines(sub_lines[:], false, node, pos) or_return
			buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
			if len(existing) == 0 && f.kind == .Comment_Foot && !eof_ends_nl {
				append(&buf, cx.eol) or_return
			}
			prefix := [1]u8{cx.dopts.comment}
			edit.append_comment_lines(&buf, sub_lines[:], f.padded, string(prefix[:]), nil, cx.eol) or_return
			lo, hi := pos, pos
			if len(existing) > 0 {
				last := existing[len(existing) - 1]
				lo = max(bom, edit.line_start(cx.src, existing[0].lo))
				hi = edit.next_line(cx.src, last.lo + u64(last.n))
			}
			edit.push_splice(cx.splices, lo, hi, buf[:], node, full_rewalk = true) or_return
		case:
			if !f.deleted {
				cx.dropped += {f.kind}
			}
		}
	}
	return nil
}

@(private = "file")
append_base_cell :: proc(cx: ^Dsv_Compose_Cx, base_node: tape.Node_Index, col: int, started: bool, out: ^[dynamic]u8) -> Edit_Error {
	if clo, chi, ok := edit.node_byte_span(cx.doc, base_node); ok {
		b := cx.src[clo:chi]
		if col == 0 && len(b) > 0 && ((cx.dopts.comment != 0 && b[0] == cx.dopts.comment) || (!started && spell.bom_length(b) > 0)) {
			bk := cx.doc.nodes[base_node].kind
			is_typed := cx.dopts.infer && bk != .String && bk != .Plain && bk != .Null
			return append_dsv_cell_bytes(cx, b, col, is_typed, started, out)
		}
		append(out, ..b) or_return
	}
	return nil
}

@(private = "file")
append_tabular_cell :: proc(cx: ^Dsv_Compose_Cx, h: edit.Handle, base_node: tape.Node_Index, col: int, single_col, started: bool, out: ^[dynamic]u8) -> Edit_Error {
	if h != edit.NO_HANDLE {
		if n, ok := edit.get_node(cx.ov, h); ok {
			if len(n.facts) > 0 {
				record_dropped_facts(cx, n)
			}
			if n.state != .Replaced && base_node != tape.NO_NODE {
				return append_base_cell(cx, base_node, col, started, out)
			}
		}
		return dsv_spell_cell(cx, h, col, single_col, started, out)
	}
	return append_base_cell(cx, base_node, col, started, out)
}

@(private)
spell_tabular_row :: proc(cx: ^Dsv_Compose_Cx, row_h: edit.Handle, started: bool, out: ^[dynamic]u8) -> Edit_Error {
	rk := edit.node_kind(cx.ov, row_h)
	if rk == .Array {
		eff := edit.effective_elements(cx.ov, row_h, cx.allocator) or_return
		defer delete(eff, cx.allocator)
		if len(eff) == 0 {
			return edit.refuse(.Unspellable_Value, "DSV row must contain at least one cell")
		}
		single_col := len(eff) == 1
		for e, i in eff {
			if i > 0 {
				append(out, cx.dopts.delimiter) or_return
			}
			append_tabular_cell(cx, e.handle, e.base, i, single_col, started, out) or_return
		}
		return nil
	}
	if rk != .Object {
		return edit.refuse(.Unspellable_Value, "table row must be an object or array")
	}
	members, owned := edit.effective_members(cx.ov, row_h, cx.allocator) or_return
	defer edit.destroy_effective_members(members, owned, cx.allocator)
	hdr_keys := get_header_keys(cx) or_return
	if len(hdr_keys) > 0 {
		single_col := len(hdr_keys) == 1
		if len(cx.hdr_slots) != 0 {
			cols := cx.row_cols
			slice.fill(cols, -1)
			for m, j in members {
				col := find_in_strings(hdr_keys, cx.hdr_slots, m.key)
				if col < 0 {
					return edit.refuse(.Bad_Name, "object row contains column key absent from DSV header")
				}
				if cols[col] >= 0 {
					return edit.refuse(.Bad_Name, "object row contains duplicate column key")
				}
				cols[col] = j
			}
			for j, i in cols {
				if i > 0 {
					append(out, cx.dopts.delimiter) or_return
				}
				if j >= 0 {
					m := members[j]
					append_tabular_cell(cx, m.handle, m.base_val, i, single_col, started, out) or_return
				} else if single_col {
					return edit.refuse(.Unspellable_Value, "DSV row must contain at least one cell")
				}
			}
			return nil
		}
		for m in members {
			if !slice.contains(hdr_keys, m.key) {
				return edit.refuse(.Bad_Name, "object row contains column key absent from DSV header")
			}
		}
		used_stack: [16]bool
		used := used_stack[:len(members)] if len(members) <= len(used_stack) else (make([]bool, len(members), cx.allocator) or_return)
		defer if len(members) > len(used_stack) {
			delete(used, cx.allocator)
		}
		for k, i in hdr_keys {
			if i > 0 {
				append(out, cx.dopts.delimiter) or_return
			}
			matched := false
			for m, j in members {
				if !used[j] && m.key == k {
					used[j] = true
					matched = true
					append_tabular_cell(cx, m.handle, m.base_val, i, single_col, started, out) or_return
					break
				}
			}
			if !matched && single_col {
				return edit.refuse(.Unspellable_Value, "DSV row must contain at least one cell")
			}
		}
		for u in used {
			if !u {
				return edit.refuse(.Bad_Name, "object row contains duplicate column key")
			}
		}
		return nil
	}
	if len(members) == 0 {
		return edit.refuse(.Unspellable_Value, "DSV row must contain at least one cell")
	}
	single_col := len(members) == 1
	for m, i in members {
		if i > 0 {
			append(out, cx.dopts.delimiter) or_return
		}
		append_tabular_cell(cx, m.handle, m.base_val, i, single_col, started, out) or_return
	}
	return nil
}
