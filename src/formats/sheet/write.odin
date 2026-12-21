package sheet

import "base:runtime"
import "core:bytes"
import "core:io"
import "core:math"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// XLSX and ODS writer entry points (`write`, `write_to`) and cell formatting helpers.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error

@(private)
Write_Sheet_Kind :: enum u8 {
	Empty,
	Objects,
	Arrays,
	Tabular, // Fast path: fixed-width `Tabular_Ext` with unique keys in column order.
}

@(private)
Write_Sheet :: struct {
	name:            string,
	kind:            Write_Sheet_Kind,
	has_dup_headers: bool,
	headers:         [dynamic]string,
	rows:            [dynamic]tape.Node_Index,
	first_row:       tape.Node_Index,
	nrows:           int,
	ncols:           int,
}

@(private)
Dup_Col_Key :: struct {
	name: string,
	occ:  int,
}

@(private)
write_sheet_destroy :: proc(ws: ^Write_Sheet, allocator: runtime.Allocator) {
	delete(ws.name, allocator)
	for h in ws.headers {
		delete(h, allocator)
	}
	delete(ws.headers)
	delete(ws.rows)
}

@(require_results)
write :: proc(
	doc: ^tape.Document,
	spec := Spec.Xlsx,
	opts := Write_Options{},
	allocator := context.allocator,
) -> (text: []u8, dropped: tape.Facts, err: Write_Error) {
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Sheet_Format, .Node}); cerr != nil {
		return nil, {}, cerr
	}
	return ops_write.run_encode_out({}, false, doc, spec, opts, struct{}{}, allocator, write_doc_to_out)
}

@(require_results)
write_to :: proc(
	sink: io.Writer,
	doc: ^tape.Document,
	spec := Spec.Xlsx,
	opts := Write_Options{},
	allocator := context.allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if sink.procedure == nil {
		return {}, tape.Bad_Option{"sink"}
	}
	if cerr := ops_write.check_options(u8(spec), u8(max(Spec)), opts, {.Sort_Keys, .Sheet_Format, .Node}); cerr != nil {
		return {}, cerr
	}
	_, dropped, err = ops_write.run_encode_out(sink, true, doc, spec, opts, struct{}{}, allocator, write_doc_to_out)
	return dropped, err
}

@(private = "file", require_results)
write_doc_to_out :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	spec: Spec,
	opts: Write_Options,
	_: struct{},
	allocator: runtime.Allocator,
) -> (dropped: tape.Facts, err: Write_Error) {
	if doc == nil || len(doc.nodes) == 0 || u64(opts.node) >= u64(len(doc.nodes)) {
		return {}, ops_write.Refused{opts.node, .Not_A_Table}
	}
	root := opts.node
	rn := doc.nodes[root]
	if rn.role != .Value {
		return {}, tape.Bad_Option{"node"}
	}
	if rn.kind >= .Array && rn.spelling & tape.CONTAINER_PARTIAL != 0 {
		return {}, ops_write.Refused{root, .Partial}
	}

	sopts: Sheet_Options
	if so, ok := opts.format.(Sheet_Options); ok {
		sopts = so
	}
	if sopts.all_sheets {
		// `all_sheets` selects sheets on reads; a write spells the workbook it is given as-is.
		return {}, tape.Bad_Option{"all_sheets"}
	}
	if sopts.selector != .Sheet {
		return {}, tape.Bad_Option{"sheet"}
	}
	// Lossless archive restore: when writing an unmodified workbook document (e.g. restored from
	// `.bstury`) back to its original spreadsheet format without subsetting/sorting/re-heading,
	// emit the preserved workbook archive directly so all sheets, formulas, merges, styles, and
	// hidden sheets survive intact.
	if root == tape.ROOT && !sopts.no_header && sopts.sheet == "" && !opts.sort_keys &&
	   doc.ext != nil && len(doc.ext.sheet.archive) >= 4 && len(doc.ext.sheet.meta) > 0 &&
	   doc.format != nil && doc.format.name == "bstury" {
		if sm, mok := tape.sheet_map_view(&doc.ext.sheet); mok {
			unfiltered := sm.selector == .Sheet && sm.header_row == 0 &&
				(.Skip_Hidden_Sheets not_in sm.flags) && (.Skip_Hidden_Rows not_in sm.flags) &&
				(.Skip_Hidden_Cols not_in sm.flags) && (.No_Header not_in sm.flags) &&
				(.Fill_Merged not_in sm.flags)
			if unfiltered {
				arch := doc.ext.sheet.archive
				is_ods_arch := bytes.index(arch, transmute([]u8)string(ODS_MIMETYPE)) >= 0
				if (spec == .Ods && is_ods_arch) || (spec == .Xlsx && !is_ods_arch) {
					ops_write.put(out, arch)
					if out.err != nil { return {}, out.err }
					return {}, nil
				}
			}
		}
	}
	default_name := sopts.sheet if sopts.sheet != "" else "Sheet1"
	if xml_has_illegal_ctrl(default_name) {
		return {}, ops_write.Refused{root, .No_Spelling}
	}

	sheets := make([dynamic]Write_Sheet, allocator)
	defer {
		for &ws in sheets {
			write_sheet_destroy(&ws, allocator)
		}
		delete(sheets)
	}

	collect_write_sheets(doc, root, default_name, opts.sort_keys, &sheets, allocator) or_return
	if sopts.sheet != "" && len(sheets) > 1 {
		// An explicit sheet name can only name a single-sheet output; multi-sheet documents keep
		// their member names (select one sheet by writing its subtree instead).
		return {}, tape.Bad_Option{"sheet"}
	}

	dropped_date_tag := false
	switch spec {
	case .Xlsx:
		write_xlsx_zip(out, doc, sheets[:], sopts.no_header, sopts.flags, &dropped_date_tag, allocator) or_return
	case .Ods:
		write_ods_zip(out, doc, sheets[:], sopts.no_header, &dropped_date_tag, allocator) or_return
	}
	if out.err != nil {
		return {}, out.err
	}
	// Report what the value-only spreadsheet spelling dropped: every fact kind present on the
	// document except native dates that were spelled (serials / ODF date values), plus the
	// workbook extras a spreadsheet read recorded in the document flags (formulas, merges, styles, hidden).
	drop := doc.present
	if .Dates in doc.flags && !dropped_date_tag {
		has_explicit_tag := false
		for f in doc.facts {
			if f.kind == .Tag {
				has_explicit_tag = true
				break
			}
		}
		if !has_explicit_tag {
			drop -= {.Tag}
		}
	}
	// A generic `.Style` present bit (e.g. a text format's quoting style) is not workbook styling;
	// only spreadsheet cell styles recorded in `Styled_Cells` count as styles this write drops.
	// Formulas and cell comments attached as facts are spelled natively by both XLSX and ODS;
	// if a value-only query pipeline stripped `.Formula` facts while preserving `.Formulas` in
	// `doc.flags`, report `.Formula` dropped.
	drop -= {.Style, .Formula, .Comment, .Link}
	if .Formulas in doc.flags && .Formula not_in doc.present {
		drop += {.Formula}
	}
	if .Merged_Cells in doc.flags {
		drop += {.Merge}
	}
	if .Styled_Cells in doc.flags {
		drop += {.Style}
	}
	if .Hidden_Content in doc.flags {
		drop += {.Hidden}
	}
	if .Tables in doc.flags {
		drop += {.Table}
	}
	if .Defined_Names in doc.flags {
		drop += {.Defined_Name}
	}
	if .Auto_Filter in doc.flags {
		drop += {.Auto_Filter}
	}
	return drop, nil
}

// Extracts optional `.Formula`, `.Comment`, and `.Link` facts attached to `node`.
// Joins multiple `.Comment` facts on the same cell with `\n` (allocating `c_scratch` lazily).
// Fast-paths to zero work when the document carries no facts.
@(private, require_results)
node_cell_facts :: proc(
	doc: ^tape.Document,
	node: tape.Node_Index,
	c_scratch: ^[dynamic]u8,
) -> (formula, comment, link: string, has_f, has_c, has_l: bool, err: Write_Error) {
	if len(doc.facts) == 0 {
		return "", "", "", false, false, false, nil
	}
	facts := tape.facts_of(doc, node)
	if len(facts) == 0 {
		return "", "", "", false, false, false, nil
	}
	if c_scratch != nil { clear(c_scratch) }
	for f in facts {
		if (f.kind == .Formula && !has_f) || f.kind == .Comment || (f.kind == .Link && !has_l) {
			raw := tape.span_bytes(doc, f.lo, f.n)
			lead := tape.fact_lead(f.spelling)
			tail := tape.fact_tail(f.spelling)
			if lead + tail > u64(len(raw)) {
				continue
			}
			s := string(raw[lead:u64(len(raw)) - tail])
			if len(s) == 0 {
				continue
			}
			if xml_has_illegal_ctrl(s) {
				return "", "", "", false, false, false, ops_write.Refused{node, .No_Spelling}
			}
			switch f.kind {
			case .Formula: formula, has_f = s, true
			case .Comment:
				if !has_c {
					comment, has_c = s, true
				} else if c_scratch != nil {
					if len(c_scratch^) == 0 {
						append(c_scratch, ..transmute([]u8)comment) or_return
					}
					append(c_scratch, '\n') or_return
					append(c_scratch, ..transmute([]u8)s) or_return
					comment = string(c_scratch[:])
				}
			case .Link:    link, has_l = s, true
			case .Comment_Inline, .Comment_Foot, .Tag, .Tag_Number, .Anchor, .Alias,
			     .Instruction, .Instruction_Foot, .Doctype, .Directive, .Attribute,
			     .Namespace, .Style, .Name, .Content, .Merge, .Hidden, .Absent, .Template_Syntax,
			     .Table, .Defined_Name, .Auto_Filter:
			}
		}
	}
	return formula, comment, link, has_f, has_c, has_l, nil
}

@(private, require_results)
decode_token_text_temp :: proc(doc: ^tape.Document, tok: tape.Node, ref_node: tape.Node_Index, scratch: ^[dynamic]u8) -> (s: string, err: Write_Error) {
	room := max(tape.text_room(doc, tok), 64)
	if len(scratch) < room {
		if rerr := non_zero_resize(scratch, room); rerr != nil { return "", rerr }
	}
	decoded, ok := tape.node_text(doc, tok, scratch[:])
	if !ok {
		return "", ops_write.Refused{ref_node, .No_Spelling}
	}
	if xml_has_illegal_ctrl(decoded) {
		return "", ops_write.Refused{ref_node, .No_Spelling}
	}
	return decoded, nil
}

@(private, require_results)
decode_key_text_temp :: proc(doc: ^tape.Document, r: tape.Reader, c: tape.Children, key_n: tape.Node_Index, ref_node: tape.Node_Index, scratch: ^[dynamic]u8) -> (s: string, err: Write_Error) {
	tok := tape.cell_key(r, c) if key_n == tape.NO_NODE else doc.nodes[key_n]
	return decode_token_text_temp(doc, tok, ref_node, scratch)
}

@(private, require_results)
decode_node_text_temp :: proc(doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8) -> (s: string, err: Write_Error) {
	return decode_token_text_temp(doc, doc.nodes[node], node, scratch)
}

@(private, require_results)
validate_tabular_sheet :: proc(doc: ^tape.Document, ws: ^Write_Sheet, scratch: ^[dynamic]u8) -> Write_Error {
	stride := ws.ncols + 1
	for ri in 0 ..< ws.nrows {
		row_at := ws.first_row + tape.Node_Index(ri * stride)
		if doc.nodes[row_at].kind != .Object {
			return ops_write.Refused{row_at, .Not_A_Table}
		}
		if doc.nodes[row_at].spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{row_at, .Partial}
		}
		for ci in 0 ..< ws.ncols {
			validate_scalar_cell(doc, row_at + 1 + tape.Node_Index(ci), scratch) or_return
		}
	}
	return nil
}

@(private, require_results)
validate_scalar_cell :: proc(doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8) -> Write_Error {
	t := doc.nodes[node]
	#partial switch t.kind {
	case .Null, .True, .False:
		return nil
	case .String:
		_ = decode_node_text_temp(doc, node, scratch) or_return
		return nil
	case .Number:
		num, nok := tape.node_number(doc, node)
		if !nok {
			return ops_write.Refused{node, .No_Spelling}
		}
		switch num.kind {
		case .Int, .Uint:
			return nil
		case .Float:
			fv := transmute(f64)num.bits
			if math.is_nan(fv) || math.is_inf(fv, 0) {
				return ops_write.Refused{node, .No_Spelling}
			}
			return nil
		case .Wide:
			s := decode_node_text_temp(doc, node, scratch) or_return
			if _, pok := parse_sheet_number(s); !pok {
				return ops_write.Refused{node, .No_Spelling}
			}
			return nil
		}
		return ops_write.Refused{node, .No_Spelling}
	case .Array, .Object:
		return ops_write.Refused{node, .No_Spelling}
	}
	return ops_write.Refused{node, .No_Spelling}
}

@(private, require_results)
check_write_sheet_caps :: proc(sheets: []Write_Sheet, no_header: bool) -> Write_Error {
	for &ws in sheets {
		switch ws.kind {
		case .Empty:
		case .Objects:
			if len(ws.headers) > MAX_SHEET_COLS {
				return ops_write.Refused{0, .No_Spelling}
			}
			emitted_rows := len(ws.rows) + (1 if (!no_header && len(ws.headers) > 0) else 0)
			if emitted_rows > MAX_SHEET_ROWS {
				return ops_write.Refused{0, .No_Spelling}
			}
		case .Tabular:
			if ws.ncols > MAX_SHEET_COLS {
				return ops_write.Refused{0, .No_Spelling}
			}
			emitted_rows := ws.nrows + (1 if (!no_header && ws.ncols > 0) else 0)
			if emitted_rows > MAX_SHEET_ROWS {
				return ops_write.Refused{0, .No_Spelling}
			}
		case .Arrays:
			if len(ws.rows) > MAX_SHEET_ROWS {
				return ops_write.Refused{0, .No_Spelling}
			}
		}
	}
	return nil
}

@(private, require_results)
make_col_map :: proc(headers: []string, allocator: runtime.Allocator) -> (col_map: map[string]int, err: runtime.Allocator_Error) {
	col_map = make(map[string]int, max(len(headers), 1), allocator) or_return
	for h, ci in headers {
		if !(h in col_map) {
			col_map[h] = ci
		}
	}
	return col_map, nil
}

@(private, require_results)
make_dup_col_map :: proc(headers: []string, col_map: map[string]int, allocator: runtime.Allocator) -> (dup_map: map[Dup_Col_Key]int, err: runtime.Allocator_Error) {
	seen_cnt := make(map[string]int, max(len(headers), 1), allocator) or_return
	defer delete(seen_cnt)
	dup_map = make(map[Dup_Col_Key]int, max(len(headers), 1), allocator) or_return
	for h, ci in headers {
		occ := seen_cnt[h]
		seen_cnt[h] = occ + 1
		if occ > 0 {
			key_ref := h
			if first_ci, ok := col_map[h]; ok {
				key_ref = headers[first_ci]
			}
			dup_map[Dup_Col_Key{name = key_ref, occ = occ}] = ci
		}
	}
	return dup_map, nil
}

@(private, require_results)
fill_object_row_vals :: proc(
	doc: ^tape.Document,
	row_at: tape.Node_Index,
	col_map: map[string]int,
	row_vals: []tape.Node_Index,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
	headers: []string = nil,
	dup_map: map[Dup_Col_Key]int = nil,
	row_occ: ^map[string]int = nil,
) -> Write_Error {
	for i in 0 ..< len(row_vals) {
		row_vals[i] = tape.NO_NODE
	}
	if row_occ != nil { clear(row_occ) }
	r := tape.Reader{doc = doc}
	c, p, cerr := tape.children(r, row_at, allocator, .Group)
	if cerr != nil { return cerr }
	if p != .Found { return ops_write.Refused{row_at, .Partial} }
	defer tape.destroy_children(&c)
	for {
		key_n, val_n, cp := tape.next_child(r, &c, .Group)
		if cp == .Missing { break }
		if cp != .Found { return ops_write.Refused{row_at, .Partial} }
		kstr := decode_key_text_temp(doc, r, c, key_n, row_at, scratch) or_return
		if ci, ok := col_map[kstr]; ok {
			if row_occ != nil && dup_map != nil {
				stable_k := headers[ci]
				occ := row_occ^[stable_k]
				row_occ^[stable_k] = occ + 1
				if occ == 0 {
					row_vals[ci] = val_n
				} else if dci, dok := dup_map[Dup_Col_Key{name = stable_k, occ = occ}]; dok {
					row_vals[dci] = val_n
				}
			} else {
				row_vals[ci] = val_n
			}
		}
	}
	return nil
}

@(private, require_results)
walk_write_sheet_rows :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	ws: ^Write_Sheet,
	no_header: bool,
	emit_empty_cell: bool,
	scratch: ^[dynamic]u8,
	ctx: ^$C,
	allocator: runtime.Allocator,
	$ON_ROW_OPEN: proc(dst: ^[dynamic]u8, row_num: int) -> runtime.Allocator_Error,
	$ON_ROW_CLOSE: proc(dst: ^[dynamic]u8) -> runtime.Allocator_Error,
	$ON_HEADER: proc(dst: ^[dynamic]u8, col, row_num: int, h: string, ctx: ^C) -> runtime.Allocator_Error,
	$ON_EMPTY: proc(dst: ^[dynamic]u8) -> runtime.Allocator_Error,
	$ON_CELL: proc(dst: ^[dynamic]u8, doc: ^tape.Document, ri, col, row_num: int, node: tape.Node_Index, ctx: ^C) -> Write_Error,
) -> (row_num: int, max_cols: int, err: Write_Error) {
	row_num = 1
	max_cols = 0
	has_facts := len(doc.facts) > 0
	r := tape.Reader{doc = doc}

	switch ws.kind {
	case .Empty:
	case .Tabular:
		max_cols = ws.ncols
		if !no_header && len(ws.headers) > 0 {
			ON_ROW_OPEN(dst, row_num) or_return
			for h, ci in ws.headers {
				ON_HEADER(dst, ci, row_num, h, ctx) or_return
			}
			ON_ROW_CLOSE(dst) or_return
			row_num += 1
		}
		stride := ws.ncols + 1
		for ri in 0 ..< ws.nrows {
			row_at := ws.first_row + tape.Node_Index(ri * stride)
			if doc.nodes[row_at].kind != .Object {
				return 0, 0, ops_write.Refused{row_at, .Not_A_Table}
			}
			if doc.nodes[row_at].spelling & tape.CONTAINER_PARTIAL != 0 {
				return 0, 0, ops_write.Refused{row_at, .Partial}
			}
			ON_ROW_OPEN(dst, row_num) or_return
			for ci in 0 ..< ws.ncols {
				vn := row_at + 1 + tape.Node_Index(ci)
				if !has_facts && doc.nodes[vn].kind == .Null {
					if emit_empty_cell { ON_EMPTY(dst) or_return }
					continue
				}
				ON_CELL(dst, doc, ri, ci, row_num, vn, ctx) or_return
			}
			ON_ROW_CLOSE(dst) or_return
			row_num += 1
		}

	case .Objects:
		max_cols = len(ws.headers)
		if !no_header && len(ws.headers) > 0 {
			ON_ROW_OPEN(dst, row_num) or_return
			for h, ci in ws.headers {
				ON_HEADER(dst, ci, row_num, h, ctx) or_return
			}
			ON_ROW_CLOSE(dst) or_return
			row_num += 1
		}
		col_map, cmerr := make_col_map(ws.headers[:], allocator)
		if cmerr != nil { return 0, 0, cmerr }
		defer delete(col_map)
		dup_map: map[Dup_Col_Key]int
		row_occ: map[string]int
		if ws.has_dup_headers {
			dup_map = make_dup_col_map(ws.headers[:], col_map, allocator) or_return
			row_occ = make(map[string]int, max(len(ws.headers), 1), allocator) or_return
		}
		defer delete(dup_map)
		defer delete(row_occ)
		row_vals, rverr := make([]tape.Node_Index, len(ws.headers), allocator)
		if rverr != nil { return 0, 0, rverr }
		defer delete(row_vals, allocator)

		for row_at, ri in ws.rows {
			fill_object_row_vals(doc, row_at, col_map, row_vals, scratch, allocator, ws.headers[:] if ws.has_dup_headers else nil, dup_map, &row_occ if ws.has_dup_headers else nil) or_return
			ON_ROW_OPEN(dst, row_num) or_return
			for vn, ci in row_vals {
				if vn == tape.NO_NODE || (!has_facts && doc.nodes[vn].kind == .Null) {
					if emit_empty_cell { ON_EMPTY(dst) or_return }
					continue
				}
				ON_CELL(dst, doc, ri, ci, row_num, vn, ctx) or_return
			}
			ON_ROW_CLOSE(dst) or_return
			row_num += 1
		}

	case .Arrays:
		for row_at, ri in ws.rows {
			ON_ROW_OPEN(dst, row_num) or_return
			c, p, cerr := tape.children(r, row_at, allocator)
			if cerr != nil { return 0, 0, cerr }
			if p != .Found { return 0, 0, ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&c)
			ci := 0
			for {
				_, val_n, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return 0, 0, ops_write.Refused{row_at, .Partial} }
				if !has_facts && doc.nodes[val_n].kind == .Null {
					if emit_empty_cell { ON_EMPTY(dst) or_return }
				} else {
					ON_CELL(dst, doc, ri, ci, row_num, val_n, ctx) or_return
				}
				ci += 1
			}
			if ci > max_cols { max_cols = ci }
			ON_ROW_CLOSE(dst) or_return
			row_num += 1
		}
	}
	return row_num, max_cols, nil
}

@(private, require_results)
format_number_for_xml :: proc(doc: ^tape.Document, node: tape.Node_Index, buf: []u8, scratch: ^[dynamic]u8) -> (string, Write_Error) {
	num, nok := tape.node_number(doc, node)
	if !nok {
		return "", ops_write.Refused{node, .No_Spelling}
	}
	switch num.kind {
	case .Int:
		k := spell.put_i64(raw_data(buf), i64(num.bits))
		return string(buf[:k]), nil
	case .Uint:
		k := spell.put_u64(raw_data(buf), num.bits)
		return string(buf[:k]), nil
	case .Float:
		fv := transmute(f64)num.bits
		s, ok := spell.float64_text(fv, buf)
		if !ok {
			return "", ops_write.Refused{node, .No_Spelling}
		}
		return s, nil
	case .Wide:
		s, err := decode_node_text_temp(doc, node, scratch)
		if err != nil {
			return "", err
		}
		if _, pok := parse_sheet_number(s); !pok {
			return "", ops_write.Refused{node, .No_Spelling}
		}
		return s, nil
	}
	return "", ops_write.Refused{node, .No_Spelling}
}

@(private, require_results)
append_str :: #force_inline proc(dst: ^[dynamic]u8, s: string) -> runtime.Allocator_Error {
	_, err := append(dst, ..transmute([]u8)s)
	return err
}

@(private, require_results)
append_int :: #force_inline proc(dst: ^[dynamic]u8, v: int) -> runtime.Allocator_Error {
	buf: [24]u8
	k := spell.put_i64(raw_data(buf[:]), i64(v))
	_, err := append(dst, ..buf[:k])
	return err
}
