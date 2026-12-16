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
Handle :: edit.Handle
Edit_Value :: edit.Edit_Value
Edit_Options :: edit.Options
Edit_Error :: edit.Error
Commit_Result :: edit.Commit_Result

edit_init :: edit.init
edit_destroy :: edit.destroy

// Commits edits in `ov` into fresh bytes in `allocator`, preserving untargeted rows, cells, and line endings.
@(require_results)
commit :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, FIRST_ID) or_return
	return commit_dsv(ov, resolved, opts, allocator)
}

// Commits edits in `ov` and returns both the spliced `tape.Document` and the `Commit_Result`.
@(require_results)
commit_document :: proc(ov: ^Overlay, spec: Maybe(Spec) = nil, opts := Edit_Options{}, allocator := context.allocator) -> (doc: tape.Document, res: Commit_Result, err: Edit_Error) {
	resolved := edit.resolve_spec(ov, spec, opts, FIRST_ID) or_return
	res = commit_dsv(ov, resolved, opts, allocator) or_return
	dopts := dsv_options_of(ov.base, resolved)
	ddups := dsv_dups_of(ov.base)
	ctx := Dsv_Edit_Ctx{spec = resolved, dopts = dopts}
	doc = edit.splice_commit(ov.base, &res, as(resolved), opts, resolved, build, allocator, {format = dopts, dups = ddups}, custom_walker = dsv_walk_fragment_cb, custom_walker_data = &ctx) or_return
	return doc, res, nil
}

@(private = "file")
Dsv_Edit_Ctx :: struct {
	spec:  Spec,
	dopts: tape.Dsv_Options,
}

@(private, require_results)
dsv_options_of :: proc "contextless" (doc: ^tape.Document, spec: Spec) -> (d: tape.Dsv_Options) {
	if doc != nil && doc.ext != nil {
		if tex, ok := doc.ext.format.(tape.Tabular_Ext); ok {
			d = tex.options
			if doc.format != as(spec) {
				d.delimiter = 0
			}
		}
	}
	d.delimiter = spec_delimiter(spec, d.delimiter)
	return
}

@(private, require_results)
dsv_dups_of :: proc "contextless" (doc: ^tape.Document) -> tape.Duplicates {
	if doc != nil && doc.ext != nil {
		if tex, ok := doc.ext.format.(tape.Tabular_Ext); ok {
			return tex.dups
		}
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
		out_nodes[0] = tape.Node{lo = range.lo, kind = .Null if (dc.spec != .Csv || dc.dopts.infer) else .String, role = .Value}
		return {nodes = out_nodes, allocator = allocator}, nil
	}
	cell_opts := dc.dopts
	cell_opts.no_header = true
	d := build(sub, dc.spec, {format = cell_opts}, allocator) or_return
	ft = edit.shift_fragment_tape(&d, range.lo, 2, 0, allocator) or_return
	return ft, nil
}

// Appends scalar cell bytes `b` directly into `out` under `(cx.cells, cx.dopts, cx.tables)` at column `col`,
// matching `dsv.write` without materializing a temporary `tape.Document`.
@(private = "file")
append_dsv_cell_bytes :: proc(cx: ^Dsv_Compose_Cx, b: []u8, col: int, typed: bool, out: ^[dynamic]u8) -> Edit_Error {
	known_special := len(b) > 0 && has_special_tables(&cx.tables, cx.cells, b)
	if len(b) > 0 && ((!typed && !cx.tables.lead[b[0]]) || (typed && cx.tables.typed_plain)) && !known_special {
		append(out, ..b) or_return
		return nil
	}
	if len(b) <= 1024 {
		// Worst-case escaped/quoted expansion of <= 1024 B fits in ROOM_MAX (4096 B) without heap allocation.
		stack_buf: [ops_write.ROOM_MAX]u8 = ---
		wout := ops_write.Out{buf = &stack_buf[0], size = ops_write.ROOM_MAX}
		if !write_cell_spelled_out(&wout, cx.cells, cx.dopts, b, col, false, 0, typed, known_special) {
			return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
		}
		append(out, ..stack_buf[:wout.cursor]) or_return
		return nil
	}
	wout: ops_write.Out
	ops_write.out_start(&wout, cx.allocator, {}, 0) or_return
	defer ops_write.out_drop(&wout)
	if !write_cell_spelled_out(&wout, cx.cells, cx.dopts, b, col, false, 0, typed, known_special) {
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
// falling back to `materialize_subtree` + `dsv.write` only for `.Bytes`, `.Base_Ref`, or non-replaced handles.
@(private)
dsv_spell_cell :: proc(cx: ^Dsv_Compose_Cx, h: Handle, col: int, out: ^[dynamic]u8) -> Edit_Error {
	if h == edit.NO_HANDLE {
		return nil
	}
	if edit.node_kind(cx.ov, h) >= .Array {
		return edit.refuse(.Unspellable_Value, "DSV cell must be a scalar value")
	}
	if n, ok := edit.get_node(cx.ov, h); ok && n.state == .Replaced {
		num_buf: [32]u8 = ---
		typed_bytes: []u8
		is_typed := false
		#partial switch n.val.kind {
		case .Raw:
			append(out, n.val.text) or_return
			return nil
		case .Null:
			return nil
		case .True:
			typed_bytes, is_typed = transmute([]u8)string("true"), true
		case .False:
			typed_bytes, is_typed = transmute([]u8)string("false"), true
		case .Int:
			nn := spell.put_i64(&num_buf[0], n.val.i)
			typed_bytes, is_typed = num_buf[:nn], true
		case .Uint:
			nn := spell.put_u64(&num_buf[0], n.val.u)
			typed_bytes, is_typed = num_buf[:nn], true
		case .Float:
			nn, fok := spell.put_f64(&num_buf[0], n.val.f)
			if !fok {
				return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
			}
			typed_bytes, is_typed = num_buf[:nn], true
		case .Number_Text:
			b := transmute([]u8)n.val.text
			if tape.is_json_number(b) {
				typed_bytes, is_typed = b, true
			}
		case .String:
			if cx.spec == .Csv && !cx.dopts.infer && len(n.val.text) == 0 {
				return nil
			}
			b := transmute([]u8)n.val.text
			if !kernel.utf8_valid(b) {
				return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV cell")
			}
			return append_dsv_cell_bytes(cx, b, col, false, out)
		}
		if is_typed {
			if cx.tables.typed_plain {
				append(out, ..typed_bytes) or_return
				return nil
			}
			return append_dsv_cell_bytes(cx, typed_bytes, col, true, out)
		}
	}
	tmp_doc := edit.materialize_subtree(cx.ov, h, tape.NO_NODE, {}, cx.allocator) or_return
	defer tape.destroy_document(&tmp_doc)
	cell_opts := cx.dopts
	cell_opts.no_header, cell_opts.crlf = true, false
	text, _, werr := write(&tmp_doc, cx.spec, {format = cell_opts}, cx.allocator)
	if werr != nil {
		return edit.convert_write_error(werr, ops_write.Refused, "value cannot be spelled as a DSV cell")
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
		if len(cx.hdr_keys) > HEADER_HASH_MIN {
			n := 32
			for n < 2 * len(cx.hdr_keys) {
				n *= 2
			}
			slots := make([]u32, n, cx.allocator) or_return
			mask := u32(n - 1)
			has_dups := false
			for k, idx in cx.hdr_keys {
				i := tape.text_hash(transmute([]u8)k) & mask
				for slots[i] != 0 {
					if cx.hdr_keys[int(slots[i]) - 1] == k {
						has_dups = true
						break
					}
					i = (i + 1) & mask
				}
				if has_dups {
					break
				}
				slots[i] = u32(idx + 1)
			}
			if !has_dups {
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
	if cx.dopts.no_header || cx.doc.ext == nil {
		return nil, nil
	}
	ext, ok := cx.doc.ext.format.(tape.Tabular_Ext)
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

@(private = "file")
append_comment_lines :: proc(buf: ^[dynamic]u8, comment: u8, eol: string, padded: bool, text: string) -> runtime.Allocator_Error {
	rem := transmute([]u8)text
	for {
		end := 0
		for end < len(rem) && rem[end] != '\n' && rem[end] != '\r' {
			end += 1
		}
		sub := rem[:end]
		append(buf, comment) or_return
		if padded && len(sub) > 0 {
			append(buf, ' ') or_return
		}
		if len(sub) > 0 {
			append(buf, ..sub) or_return
		}
		append(buf, eol) or_return
		if end >= len(rem) {
			break
		}
		skip := 2 if rem[end] == '\r' && end + 1 < len(rem) && rem[end + 1] == '\n' else 1
		rem = rem[end + skip:]
	}
	return nil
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
			buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
			if len(existing) == 0 && f.kind == .Comment_Foot && !eof_ends_nl {
				append(&buf, cx.eol) or_return
			}
			for line in f.values {
				append_comment_lines(&buf, cx.dopts.comment, cx.eol, f.padded, line) or_return
			}
			pos := row_lo if f.kind == .Comment else u64(len(cx.src))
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
append_tabular_cell :: proc(cx: ^Dsv_Compose_Cx, h: Handle, base_node: tape.Node_Index, col: int, out: ^[dynamic]u8) -> Edit_Error {
	if h != edit.NO_HANDLE {
		if n, ok := edit.get_node(cx.ov, h); ok {
			if len(n.facts) > 0 {
				record_dropped_facts(cx, n)
			}
			if n.state != .Replaced && base_node != tape.NO_NODE {
				if clo, chi, sok := edit.node_byte_span(cx.doc, base_node); sok {
					append(out, ..cx.src[clo:chi]) or_return
				}
				return nil
			}
		}
		return dsv_spell_cell(cx, h, col, out)
	}
	if clo, chi, ok := edit.node_byte_span(cx.doc, base_node); ok {
		append(out, ..cx.src[clo:chi]) or_return
	}
	return nil
}

@(private)
spell_tabular_row :: proc(cx: ^Dsv_Compose_Cx, row_h: Handle, out: ^[dynamic]u8) -> Edit_Error {
	rk := edit.node_kind(cx.ov, row_h)
	if rk == .Array {
		eff := edit.effective_elements(cx.ov, row_h, cx.allocator) or_return
		defer delete(eff, cx.allocator)
		for e, i in eff {
			if i > 0 {
				append(out, cx.dopts.delimiter) or_return
			}
			append_tabular_cell(cx, e.handle, e.base, i, out) or_return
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
		if len(cx.hdr_slots) != 0 {
			cols := cx.row_cols
			slice.fill(cols, -1)
			for m, j in members {
				col := find_in_strings(hdr_keys, cx.hdr_slots, m.key)
				if col < 0 {
					return edit.refuse(.Bad_Name, "object row contains column key absent from DSV header")
				}
				if cols[col] >= 0 {
					return edit.refuse(.Bad_Name, "object row contains duplicate key absent from DSV header")
				}
				cols[col] = j
			}
			for j, i in cols {
				if i > 0 {
					append(out, cx.dopts.delimiter) or_return
				}
				if j >= 0 {
					m := members[j]
					append_tabular_cell(cx, m.handle, m.base_val, i, out) or_return
				}
			}
			return nil
		}
		for m in members {
			if !slice.contains(hdr_keys, m.key) {
				return edit.refuse(.Bad_Name, "object row contains column key absent from DSV header")
			}
		}
		used := make([]bool, len(members), cx.allocator) or_return
		defer delete(used, cx.allocator)
		for k, i in hdr_keys {
			if i > 0 {
				append(out, cx.dopts.delimiter) or_return
			}
			for m, j in members {
				if !used[j] && m.key == k {
					used[j] = true
					append_tabular_cell(cx, m.handle, m.base_val, i, out) or_return
					break
				}
			}
		}
		for u in used {
			if !u {
				return edit.refuse(.Bad_Name, "object row contains duplicate key absent from DSV header")
			}
		}
		return nil
	}
	for m, i in members {
		if i > 0 {
			append(out, cx.dopts.delimiter) or_return
		}
		append_tabular_cell(cx, m.handle, m.base_val, i, out) or_return
	}
	return nil
}
