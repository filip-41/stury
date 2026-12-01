package dsv

import "base:runtime"
import "core:container/handle_map"
import "core:slice"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Byte-preserving DSV (CSV, TSV, Plain) edit composer.
// Preserves untargeted rows, cells, delimiters, CRLF/LF line endings, and cell quoting verbatim.

@(private)
Dsv_Compose_Cx :: struct {
	ov:              ^Overlay,
	doc:             ^tape.Document,
	src:             []u8,
	opts:            Edit_Options,
	eol:             string,
	splices:         ^[dynamic]edit.Splice,
	allocator:       runtime.Allocator,
	hdr_keys:        []string,
	hdr_slots:       []u32, // open-addressing hash index over unique `hdr_keys` when `len(hdr_keys) > HEADER_HASH_MIN`
	row_cols:        []int, // reusable column->member index map for wide object rows
	dopts:           tape.Dsv_Options,
	tables:          Cell_Tables,
	dropped:         tape.Facts,
	spec:            Spec,
	cells:           Cells,
	hdr_keys_loaded: bool,
}

@(private = "file")
Row_Item :: struct {
	node:            tape.Node_Index,
	head_lo, lo, hi: u64,
	deleted:         bool,
}

@(private, require_results)
commit_dsv :: proc(ov: ^Overlay, spec: Spec, opts: Edit_Options, allocator: runtime.Allocator) -> (Commit_Result, Edit_Error) {
	table_cells := [Spec]Cells{.Csv = .Quoted, .Tsv = .Escaped, .Plain = .Bare}
	cx := Dsv_Compose_Cx {
		ov    = ov,
		doc   = ov.base if ov != nil else nil,
		src   = ov.base.src if ov != nil && ov.base != nil else nil,
		spec  = spec,
		cells = table_cells[spec],
		opts  = opts,
	}
	if ov != nil && ov.base != nil {
		cx.dopts = dsv_options_of(ov.base, spec)
	} else {
		cx.dopts.delimiter = spec_delimiter(spec, 0)
	}
	init_cell_tables(&cx.tables, cx.cells, cx.dopts)
	tc := edit.Text_Composer {
		target        = as(spec),
		extra_clean   = true,
		req_root      = .Array,
		root_msg      = "delimited document root must be an array of rows",
		validate      = dsv_compose_validate,
		validate_data = &cx,
		fast_emit     = dsv_fast_emit,
		struct_emit   = dsv_struct_emit,
		frag_check    = dsv_frag_check,
		user          = &cx,
	}
	return edit.run_text_commit(ov, &tc, opts, allocator)
}

@(private = "file")
dsv_compose_validate :: proc(data: rawptr, src: []u8, allocator: runtime.Allocator) -> tape.Error {
	cx := (^Dsv_Compose_Cx)(data)
	return validate(src, cx.spec, {format = cx.dopts}, allocator)
}

@(private = "file")
dsv_fast_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, splices: ^[dynamic]edit.Splice, scratch: runtime.Allocator) -> (ok: bool, err: Edit_Error) {
	cx := (^Dsv_Compose_Cx)(user)
	cx.allocator, cx.splices = scratch, splices
	it := handle_map.dynamic_iterator_make(&ov.nodes)
	for n in edit.dynamic_iter_next(&it) {
		if n.state == .Replaced && n.has_edits && n.base != tape.NO_NODE && doc.nodes[n.base].role == .Value {
			emit_cell_replace(cx, n.base, n.handle, n) or_return
		}
	}
	return true, nil
}

@(private = "file")
dsv_struct_emit :: proc(user: rawptr, ov: ^Overlay, doc: ^tape.Document, eol: string, splices: ^[dynamic]edit.Splice, dropped: ^tape.Facts, scratch: runtime.Allocator) -> Edit_Error {
	_ = doc
	cx := (^Dsv_Compose_Cx)(user)
	cx.allocator, cx.splices, cx.eol = scratch, splices, eol
	if ov.root != edit.NO_HANDLE {
		compose_tabular_root(cx, ov.root) or_return
	}
	dropped^ = cx.dropped
	return nil
}

// ASCII cells free of delimiter, quote, escape, line break, or leading comment byte splice in place without full rewalk.
@(private = "file", require_results)
is_simple_dsv_cell :: proc "contextless" (frag: []u8, delim, comment: u8) -> bool {
	if comment != 0 && len(frag) > 0 && frag[0] == comment {
		return false
	}
	for b in frag {
		if b >= 0x80 || b == delim || b == '\n' || b == '\r' || b == '"' || b == '\\' {
			return false
		}
	}
	return true
}

@(private = "file")
dsv_frag_check :: proc(user: rawptr, out: []u8, recs: []edit.Splice_Record, scratch: runtime.Allocator) -> (bool, Edit_Error) {
	_ = scratch
	cx := (^Dsv_Compose_Cx)(user)
	for rec in recs {
		if !rec.subtree_only || rec.full_rewalk || !is_simple_dsv_cell(out[rec.dst_lo:rec.dst_hi], cx.dopts.delimiter, cx.dopts.comment) {
			return true, nil
		}
	}
	return false, nil
}

@(private = "file")
record_dropped_facts :: proc "contextless" (cx: ^Dsv_Compose_Cx, n: ^edit.Edit_Node) {
	for f in n.facts {
		if !f.deleted {
			cx.dropped += {f.kind}
		}
	}
}

@(private = "file")
emit_cell_replace :: proc(cx: ^Dsv_Compose_Cx, cell_node: tape.Node_Index, h: Handle, n: ^edit.Edit_Node) -> Edit_Error {
	clo, chi, clok := edit.node_byte_span(cx.doc, cell_node)
	if !clok {
		return edit.refuse(.Bad_Handle, "cannot locate cell span", cell_node)
	}
	text: []u8
	if n.val.kind == .Raw {
		text = transmute([]u8)n.val.text
	} else {
		buf := make([dynamic]u8, 0, 32, cx.allocator) or_return
		dsv_spell_cell(cx, h, &buf) or_return
		text = buf[:]
	}
	edit.push_splice(cx.splices, clo, chi, text, cell_node, subtree_only = true) or_return
	return nil
}

@(private = "file", require_results)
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

@(private = "file", require_results)
row_item_at :: proc(cx: ^Dsv_Compose_Cx, vn: tape.Node_Index, bom: u64, has_comments, deleted: bool) -> (Row_Item, Edit_Error) {
	rlo, rhi, rok := edit.node_byte_span(cx.doc, vn)
	if !rok {
		return {}, edit.refuse(.Bad_Handle, "cannot locate row span", vn)
	}
	head_lo := rlo
	if has_comments {
		for bf in tape.facts_of(cx.doc, vn) {
			if bf.kind == .Comment {
				ls := max(bom, edit.line_start(cx.src, bf.lo))
				if ls < head_lo {
					head_lo = ls
				}
			}
		}
	}
	return Row_Item{node = vn, head_lo = head_lo, lo = rlo, hi = rhi, deleted = deleted}, nil
}

@(private = "file")
compose_tabular_root :: proc(cx: ^Dsv_Compose_Cx, root_h: Handle) -> Edit_Error {
	rn, ok := edit.get_node(cx.ov, root_h)
	if !ok || !rn.has_edits {
		return nil
	}
	bom := u64(spell.bom_length(cx.src))
	if rn.state == .Replaced {
		return emit_tabular_root_replace(cx, root_h, bom)
	}

	// Uniform-width tables without reorder resolve touched/deleted/inserted rows in O(edits) via table stride.
	if d := rn.delta; (d == nil || (len(d.order) == 0 && len(d.deleted_indices) <= 64)) && cx.doc.ext != nil {
		if ext, is_tab := cx.doc.ext.format.(tape.Tabular_Ext); is_tab && len(ext.tables) == 1 {
			t := ext.tables[0]
			n_rows := tape.child_count(cx.doc, tape.ROOT, cx.doc.nodes[tape.ROOT])
			if t.width != 0 && n_rows > 0 {
				return compose_tabular_root_uniform(cx, rn, t, n_rows, bom)
			}
		}
	}

	rows := collect_tabular_rows(cx, rn.delta, bom) or_return
	defer delete(rows)

	if len(rn.facts) > 0 {
		emit_tabular_facts(cx, tape.ROOT, rn, bom, bom, foot_only = false, eof_ends_nl = true) or_return
	}

	for &row in rows {
		if !row.deleted {
			if rh, rown, ed := edit.find_edited_child(cx.ov, row.node); ed {
				compose_tabular_row_node(cx, row, rh, rown, bom) or_return
			}
		}
	}

	eof_pos := trailing_foot_pos(cx, rows[:], bom)
	eof_ends_nl: bool
	if rn.delta != nil {
		eof_ends_nl = compose_tabular_root_delta(cx, rn.delta, rows[:], bom, eof_pos) or_return
	} else {
		eof_ends_nl = tail_ends_with_nl(cx, rows[:], bom, eof_pos)
	}

	if len(rn.facts) > 0 {
		emit_tabular_facts(cx, tape.ROOT, rn, bom, bom, foot_only = true, eof_ends_nl = eof_ends_nl) or_return
	}
	return nil
}

@(private = "file")
compose_tabular_root_uniform :: proc(cx: ^Dsv_Compose_Cx, rn: ^edit.Edit_Node, t: tape.Table, n_rows: int, bom: u64) -> Edit_Error {
	stride := tape.Node_Index(t.width + 1)
	has_comments := .Comment in cx.doc.present
	d := rn.delta
	has_dels := d != nil && len(d.deleted_indices) > 0

	if len(rn.facts) > 0 {
		emit_tabular_facts(cx, tape.ROOT, rn, bom, bom, foot_only = false, eof_ends_nl = true) or_return
	}

	for bn, h in cx.ov.by_base {
		if bn == tape.ROOT || bn < t.first_row || uint(bn) >= uint(len(cx.doc.nodes)) {
			continue
		}
		if cx.doc.nodes[bn].kind < .Array {
			continue
		}
		row_idx := u32((bn - t.first_row) / stride)
		if has_dels && slice.contains(d.deleted_indices[:], row_idx) {
			continue
		}
		rown, rok := edit.get_node(cx.ov, h)
		if !rok || !rown.has_edits {
			continue
		}
		row := row_item_at(cx, bn, bom, has_comments, false) or_return
		compose_tabular_row_node(cx, row, h, rown, bom) or_return
	}

	last_vn := t.first_row + tape.Node_Index(n_rows - 1) * stride
	_, last_hi, lok := edit.node_byte_span(cx.doc, last_vn)
	if !lok {
		return edit.refuse(.Bad_Handle, "cannot locate row span", last_vn)
	}
	eof_pos := trailing_foot_pos_from(cx, last_hi, bom)

	tail_pos := eof_pos
	if has_dels {
		for i := n_rows - 1; i >= 0; i -= 1 {
			if !slice.contains(d.deleted_indices[:], u32(i)) {
				break
			}
			r := row_item_at(cx, t.first_row + tape.Node_Index(i) * stride, bom, has_comments, true) or_return
			if r.hi != tail_pos {
				break
			}
			tail_pos = r.head_lo
		}
	}
	tail_nl := tail_pos <= bom || cx.src[tail_pos - 1] == '\n'
	eof_ends_nl := tail_nl

	if d != nil {
		for di, idx in d.deleted_indices {
			if u64(di) >= u64(n_rows) || slice.contains(d.deleted_indices[:idx], di) {
				continue
			}
			r := row_item_at(cx, t.first_row + tape.Node_Index(di) * stride, bom, has_comments, true) or_return
			edit.push_splice(cx.splices, r.head_lo, r.hi, base_node = tape.ROOT, full_rewalk = true) or_return
		}
		eof_buf: [dynamic]u8
		for ins in d.inserted_elems {
			if ins.at >= 0 && ins.at < n_rows {
				r := row_item_at(cx, t.first_row + tape.Node_Index(ins.at) * stride, bom, has_comments, false) or_return
				b := make([dynamic]u8, 0, 64, cx.allocator) or_return
				spell_tabular_row(cx, ins.value, &b) or_return
				append(&b, cx.eol) or_return
				edit.push_splice(cx.splices, r.head_lo, r.head_lo, b[:], tape.ROOT, full_rewalk = true) or_return
			} else {
				if eof_buf.allocator.procedure == nil {
					eof_buf = make([dynamic]u8, 0, 64, cx.allocator) or_return
					if !tail_nl {
						append(&eof_buf, cx.eol) or_return
					}
				}
				spell_tabular_row(cx, ins.value, &eof_buf) or_return
				append(&eof_buf, cx.eol) or_return
			}
		}
		if len(eof_buf) > 0 {
			edit.push_splice(cx.splices, eof_pos, eof_pos, eof_buf[:], tape.ROOT, full_rewalk = true) or_return
			eof_ends_nl = true
		}
	}

	if len(rn.facts) > 0 {
		emit_tabular_facts(cx, tape.ROOT, rn, bom, bom, foot_only = true, eof_ends_nl = eof_ends_nl) or_return
	}
	return nil
}

@(private = "file")
emit_tabular_root_replace :: proc(cx: ^Dsv_Compose_Cx, root_h: Handle, bom: u64) -> Edit_Error {
	mat_opts := edit.Materialize_Options{flags = {.Include_Root_Comments, .Include_Root_Foot}}
	tmp_doc := edit.materialize_subtree(cx.ov, root_h, tape.NO_NODE, mat_opts, cx.allocator) or_return
	defer tape.destroy_document(&tmp_doc)
	wopts := cx.dopts
	wopts.crlf = (cx.eol == "\r\n")
	text, dropped, werr := write(&tmp_doc, cx.spec, {format = wopts}, cx.allocator)
	if werr != nil {
		#partial switch e in werr {
		case runtime.Allocator_Error:
			return e
		case ops_write.Refused:
			return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV document", e.node)
		}
		return edit.refuse(.Unspellable_Value, "value cannot be spelled as a DSV document", tape.ROOT)
	}
	cx.dropped += dropped
	edit.push_splice(cx.splices, bom, u64(len(cx.src)), text, tape.ROOT, full_rewalk = true, rewritten = true) or_return
	return nil
}

@(private = "file", require_results)
collect_tabular_rows :: proc(cx: ^Dsv_Compose_Cx, d: ^edit.Container_Delta, bom: u64) -> (rows: [dynamic]Row_Item, err: Edit_Error) {
	n_est := max(16, tape.child_count(cx.doc, tape.ROOT, cx.doc.nodes[tape.ROOT]))
	rows = make([dynamic]Row_Item, 0, n_est, cx.allocator) or_return
	defer if err != nil {
		delete(rows)
	}
	c, p, cerr := tape.children(edit.base_reader(cx.ov), tape.ROOT, cx.allocator)
	if cerr != nil {
		return nil, cerr
	}
	defer tape.destroy_children(&c)
	if p != .Found {
		return rows, nil
	}
	has_comments := .Comment in cx.doc.present
	has_dels := d != nil && len(d.deleted_indices) > 0
	for idx := u32(0); ; idx += 1 {
		_, vn, np := tape.next_child(edit.base_reader(cx.ov), &c)
		if np != .Found {
			break
		}
		is_del := has_dels && slice.contains(d.deleted_indices[:], idx)
		item := row_item_at(cx, vn, bom, has_comments, is_del) or_return
		append(&rows, item) or_return
	}
	return rows, nil
}

@(private = "file")
compose_tabular_row_node :: proc(cx: ^Dsv_Compose_Cx, row: Row_Item, rh: Handle, rown: ^edit.Edit_Node, bom: u64) -> Edit_Error {
	if len(rown.facts) > 0 {
		emit_tabular_facts(cx, row.node, rown, row.lo, bom, foot_only = false, eof_ends_nl = true) or_return
	}
	if rown.state == .Replaced || rown.state == .Container_Delta {
		if rown.state == .Container_Delta && rown.delta != nil && len(rown.delta.order) > 0 && cx.doc.nodes[row.node].kind == .Array {
			validate_row_array_order(cx, row.node, rown.delta) or_return
		}
		return emit_row_rewrite(cx, row, rh)
	}
	rc, rp, rcerr := tape.children(edit.base_reader(cx.ov), row.node, cx.allocator)
	if rcerr != nil {
		return rcerr
	}
	defer tape.destroy_children(&rc)
	if rp == .Found {
		for {
			_, cell_node, np := tape.next_child(edit.base_reader(cx.ov), &rc)
			if np != .Found {
				break
			}
			if ch, cn, ced := edit.find_edited_child(cx.ov, cell_node); ced {
				if len(cn.facts) > 0 {
					record_dropped_facts(cx, cn)
				}
				if cn.state == .Replaced {
					emit_cell_replace(cx, cell_node, ch, cn) or_return
				}
			}
		}
	}
	return nil
}

@(private = "file")
validate_row_array_order :: proc(cx: ^Dsv_Compose_Cx, row_node: tape.Node_Index, d: ^edit.Container_Delta) -> Edit_Error {
	n_base := max(0, tape.child_count(cx.doc, row_node, cx.doc.nodes[row_node]))
	deleted := make([]bool, n_base, cx.allocator) or_return
	defer delete(deleted, cx.allocator)
	for di in d.deleted_indices {
		if u64(di) < u64(n_base) {
			deleted[di] = true
		}
	}
	return edit.validate_order(d.order[:], deleted, len(d.inserted_elems), cx.allocator)
}

@(private = "file")
emit_row_rewrite :: proc(cx: ^Dsv_Compose_Cx, row: Row_Item, row_h: Handle) -> Edit_Error {
	buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
	spell_tabular_row(cx, row_h, &buf) or_return
	row_end := row.hi
	if row_end > row.lo && cx.src[row_end - 1] == '\n' {
		row_end -= 1
		if row_end > row.lo && cx.src[row_end - 1] == '\r' {
			row_end -= 1
		}
	}
	edit.push_splice(cx.splices, row.lo, row_end, buf[:], row.node, subtree_only = false, full_rewalk = true) or_return
	return nil
}

@(private = "file", require_results)
trailing_foot_pos_from :: proc "contextless" (cx: ^Dsv_Compose_Cx, data_end, bom: u64) -> u64 {
	pos := u64(len(cx.src))
	if .Comment_Foot not_in cx.doc.present {
		return pos
	}
	for bf in tape.facts_of(cx.doc, tape.ROOT) {
		if bf.kind == .Comment_Foot {
			ls := max(bom, edit.line_start(cx.src, bf.lo))
			if ls >= data_end && ls < pos {
				pos = ls
			}
		}
	}
	return pos
}

// Byte offset before any trailing root `.Comment_Foot` that follows the header and all rows, or `len(cx.src)`.
@(private = "file", require_results)
trailing_foot_pos :: proc "contextless" (cx: ^Dsv_Compose_Cx, rows: []Row_Item, bom: u64) -> u64 {
	data_end := bom
	if len(rows) > 0 {
		data_end = rows[len(rows) - 1].hi
	} else if !cx.dopts.no_header && cx.doc.ext != nil {
		if ext, ok := cx.doc.ext.format.(tape.Tabular_Ext); ok && len(ext.tables) > 0 && ext.tables[0].keys_n > 0 {
			t := ext.tables[0]
			last_k := ext.keys[t.keys_lo + t.keys_n - 1]
			data_end = edit.next_line(cx.src, last_k.lo + u64(last_k.n))
		}
	}
	return trailing_foot_pos_from(cx, data_end, bom)
}

// Reports whether the surviving text immediately before `eof_pos` (after trailing row deletions) is empty or ends in `\n`.
@(private = "file", require_results)
tail_ends_with_nl :: proc "contextless" (cx: ^Dsv_Compose_Cx, rows: []Row_Item, bom, eof_pos: u64) -> bool {
	tail_pos := eof_pos
	for i := len(rows) - 1; i >= 0; i -= 1 {
		if !rows[i].deleted || rows[i].hi != tail_pos {
			break
		}
		tail_pos = rows[i].head_lo
	}
	return tail_pos <= bom || cx.src[tail_pos - 1] == '\n'
}

@(private = "file", require_results)
compose_tabular_root_delta :: proc(cx: ^Dsv_Compose_Cx, d: ^edit.Container_Delta, rows: []Row_Item, bom, eof_pos: u64) -> (eof_ends_nl: bool, err: Edit_Error) {
	if len(d.order) > 0 {
		return compose_tabular_reorder(cx, d, rows, bom, eof_pos)
	}
	for r in rows {
		if r.deleted {
			edit.push_splice(cx.splices, r.head_lo, r.hi, base_node = tape.ROOT, full_rewalk = true) or_return
		}
	}
	tail_nl := tail_ends_with_nl(cx, rows, bom, eof_pos)
	eof_buf: [dynamic]u8
	for ins in d.inserted_elems {
		if ins.at >= 0 && ins.at < len(rows) {
			pos := rows[ins.at].head_lo
			b := make([dynamic]u8, 0, 64, cx.allocator) or_return
			spell_tabular_row(cx, ins.value, &b) or_return
			append(&b, cx.eol) or_return
			edit.push_splice(cx.splices, pos, pos, b[:], tape.ROOT, full_rewalk = true) or_return
		} else {
			if eof_buf.allocator.procedure == nil {
				eof_buf = make([dynamic]u8, 0, 64, cx.allocator) or_return
				if !tail_nl {
					append(&eof_buf, cx.eol) or_return
				}
			}
			spell_tabular_row(cx, ins.value, &eof_buf) or_return
			append(&eof_buf, cx.eol) or_return
		}
	}
	if len(eof_buf) > 0 {
		edit.push_splice(cx.splices, eof_pos, eof_pos, eof_buf[:], tape.ROOT, full_rewalk = true) or_return
		return true, nil
	}
	return tail_nl, nil
}

@(private = "file", require_results)
compose_tabular_reorder :: proc(cx: ^Dsv_Compose_Cx, d: ^edit.Container_Delta, rows: []Row_Item, bom, eof_pos: u64) -> (eof_ends_nl: bool, err: Edit_Error) {
	deleted_flags := edit.make_deleted_flags(rows, cx.allocator) or_return
	defer delete(deleted_flags, cx.allocator)
	edit.validate_order(d.order[:], deleted_flags, len(d.inserted_elems), cx.allocator) or_return

	if len(rows) == 0 {
		eof_buf := make([dynamic]u8, 0, 64, cx.allocator) or_return
		if !tail_ends_with_nl(cx, rows, bom, eof_pos) {
			append(&eof_buf, cx.eol) or_return
		}
		for raw in d.order {
			ins := d.inserted_elems[int(raw)]
			spell_tabular_row(cx, ins.value, &eof_buf) or_return
			append(&eof_buf, cx.eol) or_return
		}
		edit.push_splice(cx.splices, eof_pos, eof_pos, eof_buf[:], tape.ROOT, full_rewalk = true) or_return
		return true, nil
	}

	moves := make([dynamic]edit.Move, 0, len(d.order) * 2, cx.allocator) or_return
	for raw in d.order {
		k := int(raw)
		if k < len(rows) {
			r := rows[k]
			append(&moves, edit.Move{lo = r.head_lo, hi = r.hi}) or_return
			if r.hi > r.head_lo && cx.src[r.hi - 1] != '\n' {
				edit.push_move_str(&moves, cx.eol, cx.allocator) or_return
			}
		} else {
			ins := d.inserted_elems[k - len(rows)]
			b := make([dynamic]u8, 0, 64, cx.allocator) or_return
			spell_tabular_row(cx, ins.value, &b) or_return
			append(&b, cx.eol) or_return
			append(&moves, edit.Move{text = b[:], written = true}) or_return
		}
	}
	block_hi := rows[len(rows) - 1].hi
	edit.push_splice(cx.splices, rows[0].head_lo, block_hi, base_node = tape.ROOT, full_rewalk = true, moves = moves[:]) or_return
	if block_hi == eof_pos {
		return true, nil
	}
	return eof_pos <= bom || cx.src[eof_pos - 1] == '\n', nil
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

@(private = "file")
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
append_tabular_cell :: proc(cx: ^Dsv_Compose_Cx, h: Handle, base_node: tape.Node_Index, out: ^[dynamic]u8) -> Edit_Error {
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
		return dsv_spell_cell(cx, h, out)
	}
	if clo, chi, ok := edit.node_byte_span(cx.doc, base_node); ok {
		append(out, ..cx.src[clo:chi]) or_return
	}
	return nil
}

@(private = "file")
spell_tabular_row :: proc(cx: ^Dsv_Compose_Cx, row_h: Handle, out: ^[dynamic]u8) -> Edit_Error {
	rk := edit.node_kind(cx.ov, row_h)
	if rk == .Array {
		eff := edit.effective_elements(cx.ov, row_h, cx.allocator) or_return
		defer delete(eff, cx.allocator)
		for e, i in eff {
			if i > 0 {
				append(out, cx.dopts.delimiter) or_return
			}
			append_tabular_cell(cx, e.handle, e.base, out) or_return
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
					append_tabular_cell(cx, m.handle, m.base_val, out) or_return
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
					append_tabular_cell(cx, m.handle, m.base_val, out) or_return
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
		append_tabular_cell(cx, m.handle, m.base_val, out) or_return
	}
	return nil
}
