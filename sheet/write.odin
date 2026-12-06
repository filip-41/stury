package sheet

import "base:runtime"
import "core:io"
import "core:math"
import "core:slice"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Freestanding XLSX and ODS writer from any tabular `tape.Document`:
// accepts arrays of objects, arrays of arrays, single row objects, empty arrays,
// or multi-sheet objects mapping `{sheet_name: [rows...]}`.

Write_Options :: ops_write.Options
Write_Error :: ops_write.Error

@(private)
Write_Sheet_Kind :: enum u8 {
	Empty,
	Objects,
	Arrays,
}

@(private)
Write_Sheet :: struct {
	name:     string,
	kind:     Write_Sheet_Kind,
	headers:  [dynamic]string,
	rows:     [dynamic]tape.Node_Index,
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
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, {}, 4096); serr != nil {
		return nil, {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, spec, opts, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return nil, {}, err
	}
	text, err = ops_write.out_finish(&out)
	if err != nil { dropped = {} }
	return text, dropped, err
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
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, sink, 0); serr != nil {
		return {}, serr
	}
	dropped, err = write_doc_to_out(&out, doc, spec, opts, allocator)
	if err != nil {
		ops_write.out_drop(&out)
		return {}, err
	}
	_, err = ops_write.out_finish(&out)
	if err != nil { dropped = {} }
	return dropped, err
}

@(private, require_results)
write_doc_to_out :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	spec: Spec,
	opts: Write_Options,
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

	switch spec {
	case .Xlsx:
		write_xlsx_zip(out, doc, sheets[:], sopts.no_header, allocator) or_return
	case .Ods:
		write_ods_zip(out, doc, sheets[:], sopts.no_header, allocator) or_return
	}
	if out.err != nil {
		return {}, out.err
	}
	return doc.present, nil
}

@(private = "file", require_results)
decode_token_text_temp :: proc(doc: ^tape.Document, tok: tape.Node, ref_node: tape.Node_Index, scratch: ^[dynamic]u8) -> (s: string, err: Write_Error) {
	room := max(tape.text_room(doc, tok), 64)
	if len(scratch) < room {
		if rerr := resize(scratch, room); rerr != nil { return "", rerr }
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

@(private = "file", require_results)
decode_key_text_owned :: proc(doc: ^tape.Document, r: tape.Reader, c: tape.Children, key_n: tape.Node_Index, ref_node: tape.Node_Index, scratch: ^[dynamic]u8, allocator: runtime.Allocator) -> (s: string, err: Write_Error) {
	tok := tape.cell_key(r, c) if key_n == tape.NO_NODE else doc.nodes[key_n]
	decoded := decode_token_text_temp(doc, tok, ref_node, scratch) or_return
	cloned, cerr := strings.clone(decoded, allocator)
	if cerr != nil { return "", cerr }
	return cloned, nil
}

@(private = "file", require_results)
decode_key_text_temp :: proc(doc: ^tape.Document, r: tape.Reader, c: tape.Children, key_n: tape.Node_Index, ref_node: tape.Node_Index, scratch: ^[dynamic]u8) -> (s: string, err: Write_Error) {
	tok := tape.cell_key(r, c) if key_n == tape.NO_NODE else doc.nodes[key_n]
	return decode_token_text_temp(doc, tok, ref_node, scratch)
}

@(private = "file", require_results)
decode_node_text_temp :: proc(doc: ^tape.Document, node: tape.Node_Index, scratch: ^[dynamic]u8) -> (s: string, err: Write_Error) {
	return decode_token_text_temp(doc, doc.nodes[node], node, scratch)
}

@(private = "file", require_results)
collect_write_sheets :: proc(
	doc: ^tape.Document,
	root: tape.Node_Index,
	default_name: string,
	sort_keys: bool,
	sheets: ^[dynamic]Write_Sheet,
	allocator: runtime.Allocator,
) -> Write_Error {
	rn := doc.nodes[root]
	r := tape.Reader{doc = doc}
	scratch, scerr := make([dynamic]u8, 0, 256, allocator)
	if scerr != nil { return scerr }
	defer delete(scratch)

	if rn.kind == .Array {
		ws := Write_Sheet{
			name    = strings.clone(default_name, allocator) or_return,
			headers = make([dynamic]string, allocator),
			rows    = make([dynamic]tape.Node_Index, allocator),
		}
		if err := collect_table_array(doc, root, sort_keys, &ws, &scratch, allocator); err != nil {
			write_sheet_destroy(&ws, allocator)
			return err
		}
		if _, aerr := append(sheets, ws); aerr != nil {
			write_sheet_destroy(&ws, allocator)
			return aerr
		}
		return nil
	}

	if rn.kind == .Object {
		// Check whether every member is an `.Array` (multi-sheet workbook) vs a single object row.
		c, p, cerr := tape.children(r, root, allocator)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{root, .Partial} }
		defer tape.destroy_children(&c)

		member_count := 0
		all_arrays := true
		for {
			_, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return ops_write.Refused{root, .Partial} }
			member_count += 1
			if doc.nodes[val].kind != .Array {
				all_arrays = false
				break
			}
		}

		if member_count > 0 && all_arrays {
			// Multi-sheet workbook: `{ sheet_name: [rows...], ... }`.
			c2, p2, cerr2 := tape.children(r, root, allocator)
			if cerr2 != nil { return cerr2 }
			if p2 != .Found { return ops_write.Refused{root, .Partial} }
			defer tape.destroy_children(&c2)

			for {
				key_n, val, cp := tape.next_child(r, &c2)
				if cp == .Missing { break }
				if cp != .Found { return ops_write.Refused{root, .Partial} }
				sname := decode_key_text_owned(doc, r, c2, key_n, val, &scratch, allocator) or_return
				if len(sname) == 0 {
					delete(sname, allocator)
					return ops_write.Refused{key_n, .No_Spelling}
				}
				ws := Write_Sheet{
					name    = sname,
					headers = make([dynamic]string, allocator),
					rows    = make([dynamic]tape.Node_Index, allocator),
				}
				if err := collect_table_array(doc, val, sort_keys, &ws, &scratch, allocator); err != nil {
					write_sheet_destroy(&ws, allocator)
					return err
				}
				if _, aerr := append(sheets, ws); aerr != nil {
					write_sheet_destroy(&ws, allocator)
					return aerr
				}
			}
			return nil
		}

		// Single object row (e.g. `Columnar_Writer` with 1 emitted object).
		ws := Write_Sheet{
			name    = strings.clone(default_name, allocator) or_return,
			kind    = .Objects,
			headers = make([dynamic]string, allocator),
			rows    = make([dynamic]tape.Node_Index, allocator),
		}
		if _, aerr := append(&ws.rows, root); aerr != nil {
			write_sheet_destroy(&ws, allocator)
			return aerr
		}
		if err := collect_object_headers(doc, ws.rows[:], sort_keys, &ws.headers, &scratch, allocator); err != nil {
			write_sheet_destroy(&ws, allocator)
			return err
		}
		if _, aerr := append(sheets, ws); aerr != nil {
			write_sheet_destroy(&ws, allocator)
			return aerr
		}
		return nil
	}

	return ops_write.Refused{root, .Not_A_Table}
}

@(private = "file", require_results)
collect_table_array :: proc(
	doc: ^tape.Document,
	arr_node: tape.Node_Index,
	sort_keys: bool,
	ws: ^Write_Sheet,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	if doc.nodes[arr_node].spelling & tape.CONTAINER_PARTIAL != 0 {
		return ops_write.Refused{arr_node, .Partial}
	}
	r := tape.Reader{doc = doc}
	c, p, cerr := tape.children(r, arr_node, allocator)
	if cerr != nil { return cerr }
	if p != .Found { return ops_write.Refused{arr_node, .Partial} }
	defer tape.destroy_children(&c)

	ws.kind = .Empty
	for {
		_, val, cp := tape.next_child(r, &c)
		if cp == .Missing { break }
		if cp != .Found { return ops_write.Refused{arr_node, .Partial} }
		vk := doc.nodes[val].kind
		if vk >= .Array && doc.nodes[val].spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{val, .Partial}
		}
		if ws.kind == .Empty {
			if vk == .Object {
				ws.kind = .Objects
			} else if vk == .Array {
				ws.kind = .Arrays
			} else {
				return ops_write.Refused{val, .Not_A_Table}
			}
		} else if (ws.kind == .Objects && vk != .Object) || (ws.kind == .Arrays && vk != .Array) {
			return ops_write.Refused{val, .Not_A_Table}
		}
		append(&ws.rows, val) or_return
	}

	if ws.kind == .Objects {
		collect_object_headers(doc, ws.rows[:], sort_keys, &ws.headers, scratch, allocator) or_return
	} else if ws.kind == .Arrays {
		if len(ws.rows) > MAX_SHEET_ROWS {
			return ops_write.Refused{arr_node, .No_Spelling}
		}
		// Validate every cell in every array row is a spellable scalar and within column caps.
		for row_at in ws.rows {
			rc, rp, rcerr := tape.children(r, row_at, allocator)
			if rcerr != nil { return rcerr }
			if rp != .Found { return ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&rc)
			col_count := 0
			for {
				_, cell_n, rcp := tape.next_child(r, &rc)
				if rcp == .Missing { break }
				if rcp != .Found { return ops_write.Refused{row_at, .Partial} }
				if col_count >= MAX_SHEET_COLS {
					return ops_write.Refused{row_at, .No_Spelling}
				}
				validate_scalar_cell(doc, cell_n, scratch) or_return
				col_count += 1
			}
		}
	}
	return nil
}

@(private = "file", require_results)
collect_object_headers :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	sort_keys: bool,
	headers: ^[dynamic]string,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	r := tape.Reader{doc = doc}
	seen, serr := make(map[string]int, 16, allocator)
	if serr != nil { return serr }
	defer delete(seen)

	for row_at in rows {
		c, p, cerr := tape.children(r, row_at, allocator)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{row_at, .Partial} }
		defer tape.destroy_children(&c)
		for {
			key_n, val_n, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found { return ops_write.Refused{row_at, .Partial} }
			kstr := decode_key_text_temp(doc, r, c, key_n, row_at, scratch) or_return
			validate_scalar_cell(doc, val_n, scratch) or_return
			if _, exists := seen[kstr]; !exists {
				if len(headers) >= MAX_SHEET_COLS {
					return ops_write.Refused{row_at, .No_Spelling}
				}
				if rerr := reserve(&seen, len(headers) + 1); rerr != nil {
					return rerr
				}
				cloned, clerr := strings.clone(kstr, allocator)
				if clerr != nil { return clerr }
				idx := len(headers)
				if _, aerr := append(headers, cloned); aerr != nil {
					delete(cloned, allocator)
					return aerr
				}
				seen[cloned] = idx
			}
		}
	}
	if sort_keys && len(headers) > 1 {
		slice.sort(headers[:])
	}
	return nil
}

@(private = "file", require_results)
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
			// Verify decimal text is available.
			_ = decode_node_text_temp(doc, node, scratch) or_return
			return nil
		}
		return ops_write.Refused{node, .No_Spelling}
	case .Array, .Object:
		return ops_write.Refused{node, .No_Spelling}
	}
	return ops_write.Refused{node, .No_Spelling}
}

@(private = "file", require_results)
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
		case .Arrays:
			if len(ws.rows) > MAX_SHEET_ROWS {
				return ops_write.Refused{0, .No_Spelling}
			}
		}
	}
	return nil
}

@(private = "file", require_results)
make_col_map :: proc(headers: []string, allocator: runtime.Allocator) -> (col_map: map[string]int, err: runtime.Allocator_Error) {
	col_map = make(map[string]int, max(len(headers), 1), allocator) or_return
	for h, ci in headers {
		col_map[h] = ci
	}
	return col_map, nil
}

@(private = "file", require_results)
fill_object_row_vals :: proc(
	doc: ^tape.Document,
	row_at: tape.Node_Index,
	col_map: map[string]int,
	row_vals: []tape.Node_Index,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	for i in 0 ..< len(row_vals) {
		row_vals[i] = tape.NO_NODE
	}
	r := tape.Reader{doc = doc}
	c, p, cerr := tape.children(r, row_at, allocator)
	if cerr != nil { return cerr }
	if p != .Found { return ops_write.Refused{row_at, .Partial} }
	defer tape.destroy_children(&c)
	for {
		key_n, val_n, cp := tape.next_child(r, &c)
		if cp == .Missing { break }
		if cp != .Found { return ops_write.Refused{row_at, .Partial} }
		kstr := decode_key_text_temp(doc, r, c, key_n, row_at, scratch) or_return
		if ci, ok := col_map[kstr]; ok {
			row_vals[ci] = val_n
		}
	}
	return nil
}

// ============================================================================
// XLSX Archive Emission
// ============================================================================

@(private = "file", require_results)
write_xlsx_zip :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	sheets: []Write_Sheet,
	no_header: bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	check_write_sheet_caps(sheets, no_header) or_return

	zw: Zip_Writer
	zip_writer_init(&zw, out, allocator)
	defer zip_writer_destroy(&zw)

	xml_buf, xerr := make([dynamic]u8, 0, 4096, allocator)
	if xerr != nil { return xerr }
	defer delete(xml_buf)
	scratch, scerr := make([dynamic]u8, 0, 256, allocator)
	if scerr != nil { return scerr }
	defer delete(scratch)
	name_buf, nerr := make([dynamic]u8, 0, 64, allocator)
	if nerr != nil { return nerr }
	defer delete(name_buf)

	// 1. `[Content_Types].xml`
	clear(&xml_buf)
	append(&xml_buf, ..transmute([]u8)string(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>`)) or_return
	for i in 0 ..< len(sheets) {
		append(&xml_buf, ..transmute([]u8)string(`<Override PartName="/xl/worksheets/sheet`)) or_return
		append_int(&xml_buf, i + 1) or_return
		append(&xml_buf, ..transmute([]u8)string(`.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`)) or_return
	}
	append(&xml_buf, ..transmute([]u8)string(`</Types>`)) or_return
	zip_writer_add(&zw, "[Content_Types].xml", xml_buf[:], true) or_return

	// 2. `_rels/.rels`
	RELS_ROOT :: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>` +
		`</Relationships>`
	zip_writer_add(&zw, "_rels/.rels", transmute([]u8)string(RELS_ROOT), true) or_return

	// 3. `xl/workbook.xml`
	clear(&xml_buf)
	append(&xml_buf, ..transmute([]u8)string(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" ` +
		`xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>`)) or_return
	for &ws, i in sheets {
		append(&xml_buf, ..transmute([]u8)string(`<sheet name="`)) or_return
		xml_append_escaped(&xml_buf, ws.name) or_return
		append(&xml_buf, ..transmute([]u8)string(`" sheetId="`)) or_return
		append_int(&xml_buf, i + 1) or_return
		append(&xml_buf, ..transmute([]u8)string(`" r:id="rId`)) or_return
		append_int(&xml_buf, i + 1) or_return
		append(&xml_buf, ..transmute([]u8)string(`"/>`)) or_return
	}
	append(&xml_buf, ..transmute([]u8)string(`</sheets></workbook>`)) or_return
	zip_writer_add(&zw, "xl/workbook.xml", xml_buf[:], true) or_return

	// 4. `xl/_rels/workbook.xml.rels`
	clear(&xml_buf)
	append(&xml_buf, ..transmute([]u8)string(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`)) or_return
	for i in 0 ..< len(sheets) {
		append(&xml_buf, ..transmute([]u8)string(`<Relationship Id="rId`)) or_return
		append_int(&xml_buf, i + 1) or_return
		append(&xml_buf, ..transmute([]u8)string(`" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet`)) or_return
		append_int(&xml_buf, i + 1) or_return
		append(&xml_buf, ..transmute([]u8)string(`.xml"/>`)) or_return
	}
	append(&xml_buf, ..transmute([]u8)string(`</Relationships>`)) or_return
	zip_writer_add(&zw, "xl/_rels/workbook.xml.rels", xml_buf[:], true) or_return

	// 5. `xl/worksheets/sheetN.xml`
	// Keep sheet entry names alive until `zip_writer_finish` writes central directory!
	sheet_paths, sperr := make([dynamic]string, 0, len(sheets), allocator)
	if sperr != nil { return sperr }
	defer {
		for sp in sheet_paths { delete(sp, allocator) }
		delete(sheet_paths)
	}

	for &ws, si in sheets {
		clear(&xml_buf)
		xlsx_encode_worksheet(&xml_buf, doc, &ws, no_header, &scratch, allocator) or_return

		clear(&name_buf)
		append(&name_buf, ..transmute([]u8)string("xl/worksheets/sheet")) or_return
		append_int(&name_buf, si + 1) or_return
		append(&name_buf, ..transmute([]u8)string(".xml")) or_return
		spath := strings.clone(string(name_buf[:]), allocator) or_return
		if _, aerr := append(&sheet_paths, spath); aerr != nil {
			delete(spath, allocator)
			return aerr
		}
		zip_writer_add(&zw, spath, xml_buf[:], true) or_return
	}

	return zip_writer_finish(&zw)
}

@(private = "file", require_results)
xlsx_encode_worksheet :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	ws: ^Write_Sheet,
	no_header: bool,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	append(dst, ..transmute([]u8)string(`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>`)) or_return

	r := tape.Reader{doc = doc}
	row_num := 1

	switch ws.kind {
	case .Empty:
	case .Objects:
		if !no_header && len(ws.headers) > 0 {
			append(dst, ..transmute([]u8)string(`<row r="`)) or_return
			append_int(dst, row_num) or_return
			append(dst, ..transmute([]u8)string(`">`)) or_return
			for h, ci in ws.headers {
				xlsx_append_str_cell(dst, ci, row_num, h) or_return
			}
			append(dst, ..transmute([]u8)string(`</row>`)) or_return
			row_num += 1
		}
		col_map, cmerr := make_col_map(ws.headers[:], allocator)
		if cmerr != nil { return cmerr }
		defer delete(col_map)
		row_vals, rverr := make([]tape.Node_Index, len(ws.headers), allocator)
		if rverr != nil { return rverr }
		defer delete(row_vals, allocator)

		for row_at in ws.rows {
			fill_object_row_vals(doc, row_at, col_map, row_vals, scratch, allocator) or_return

			append(dst, ..transmute([]u8)string(`<row r="`)) or_return
			append_int(dst, row_num) or_return
			append(dst, ..transmute([]u8)string(`">`)) or_return
			for ci in 0 ..< len(row_vals) {
				vn := row_vals[ci]
				if vn == tape.NO_NODE || doc.nodes[vn].kind == .Null {
					continue
				}
				xlsx_append_node_cell(dst, doc, ci, row_num, vn, scratch) or_return
			}
			append(dst, ..transmute([]u8)string(`</row>`)) or_return
			row_num += 1
		}

	case .Arrays:
		for row_at in ws.rows {
			append(dst, ..transmute([]u8)string(`<row r="`)) or_return
			append_int(dst, row_num) or_return
			append(dst, ..transmute([]u8)string(`">`)) or_return
			c, p, cerr := tape.children(r, row_at, allocator)
			if cerr != nil { return cerr }
			if p != .Found { return ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&c)
			ci := 0
			for {
				_, val_n, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return ops_write.Refused{row_at, .Partial} }
				if doc.nodes[val_n].kind != .Null {
					xlsx_append_node_cell(dst, doc, ci, row_num, val_n, scratch) or_return
				}
				ci += 1
			}
			append(dst, ..transmute([]u8)string(`</row>`)) or_return
			row_num += 1
		}
	}

	append(dst, ..transmute([]u8)string(`</sheetData></worksheet>`)) or_return
	return nil
}

@(private = "file", require_results)
xlsx_append_ref :: proc(dst: ^[dynamic]u8, col, row: int) -> runtime.Allocator_Error {
	col_buf: [8]u8
	letters := col_index_to_letters(col, col_buf[:])
	append(dst, ..transmute([]u8)letters) or_return
	return append_int(dst, row)
}

@(private = "file")
is_ascii_xml_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

@(private = "file", require_results)
xlsx_append_str_cell :: proc(dst: ^[dynamic]u8, col, row: int, text: string) -> runtime.Allocator_Error {
	append(dst, ..transmute([]u8)string(`<c r="`)) or_return
	xlsx_append_ref(dst, col, row) or_return
	append(dst, ..transmute([]u8)string(`" t="inlineStr"><is><t`)) or_return
	if len(text) > 0 && (is_ascii_xml_ws(text[0]) || is_ascii_xml_ws(text[len(text) - 1])) {
		append(dst, ..transmute([]u8)string(` xml:space="preserve"`)) or_return
	}
	append(dst, '>') or_return
	xml_append_escaped(dst, text) or_return
	append(dst, ..transmute([]u8)string(`</t></is></c>`)) or_return
	return nil
}

@(private = "file", require_results)
xlsx_append_node_cell :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	col, row: int,
	node: tape.Node_Index,
	scratch: ^[dynamic]u8,
) -> Write_Error {
	t := doc.nodes[node]
	#partial switch t.kind {
	case .String:
		s := decode_node_text_temp(doc, node, scratch) or_return
		xlsx_append_str_cell(dst, col, row, s) or_return
		return nil
	case .True, .False:
		append(dst, ..transmute([]u8)string(`<c r="`)) or_return
		xlsx_append_ref(dst, col, row) or_return
		append(dst, ..transmute([]u8)string(`" t="b"><v>`)) or_return
		append(dst, '1' if t.kind == .True else '0') or_return
		append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		return nil
	case .Number:
		nbuf: [48]u8
		ntext := format_number_for_xml(doc, node, nbuf[:], scratch) or_return
		append(dst, ..transmute([]u8)string(`<c r="`)) or_return
		xlsx_append_ref(dst, col, row) or_return
		append(dst, ..transmute([]u8)string(`"><v>`)) or_return
		append(dst, ..transmute([]u8)ntext) or_return
		append(dst, ..transmute([]u8)string(`</v></c>`)) or_return
		return nil
	}
	return nil
}

// ============================================================================
// ODS Archive Emission
// ============================================================================

@(private = "file", require_results)
write_ods_zip :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	sheets: []Write_Sheet,
	no_header: bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	check_write_sheet_caps(sheets, no_header) or_return

	zw: Zip_Writer
	zip_writer_init(&zw, out, allocator)
	defer zip_writer_destroy(&zw)

	// 1. `mimetype` MUST be the first entry, STORED uncompressed (ODF 1.2 §3.3).
	zip_writer_add(&zw, "mimetype", transmute([]u8)string(ODS_MIMETYPE), false) or_return

	// 2. `META-INF/manifest.xml`
	MANIFEST :: `<?xml version="1.0" encoding="UTF-8"?>` +
		`<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2">` +
		`<manifest:file-entry manifest:full-path="/" manifest:version="1.2" manifest:media-type="application/vnd.oasis.opendocument.spreadsheet"/>` +
		`<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>` +
		`</manifest:manifest>`
	zip_writer_add(&zw, "META-INF/manifest.xml", transmute([]u8)string(MANIFEST), true) or_return

	// 3. `content.xml`
	xml_buf, xerr := make([dynamic]u8, 0, 4096, allocator)
	if xerr != nil { return xerr }
	defer delete(xml_buf)
	scratch, scerr := make([dynamic]u8, 0, 256, allocator)
	if scerr != nil { return scerr }
	defer delete(scratch)

	append(&xml_buf, ..transmute([]u8)string(`<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content ` +
		`xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" ` +
		`xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" ` +
		`xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" ` +
		`office:version="1.2"><office:body><office:spreadsheet>`)) or_return

	for &ws in sheets {
		ods_encode_table(&xml_buf, doc, &ws, no_header, &scratch, allocator) or_return
	}
	append(&xml_buf, ..transmute([]u8)string(`</office:spreadsheet></office:body></office:document-content>`)) or_return

	zip_writer_add(&zw, "content.xml", xml_buf[:], true) or_return
	return zip_writer_finish(&zw)
}

@(private = "file", require_results)
ods_encode_table :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	ws: ^Write_Sheet,
	no_header: bool,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	append(dst, ..transmute([]u8)string(`<table:table table:name="`)) or_return
	xml_append_escaped(dst, ws.name) or_return
	append(dst, ..transmute([]u8)string(`">`)) or_return

	r := tape.Reader{doc = doc}
	switch ws.kind {
	case .Empty:
	case .Objects:
		if !no_header && len(ws.headers) > 0 {
			append(dst, ..transmute([]u8)string(`<table:table-row>`)) or_return
			for h in ws.headers {
				ods_append_str_cell(dst, h) or_return
			}
			append(dst, ..transmute([]u8)string(`</table:table-row>`)) or_return
		}
		col_map, cmerr := make_col_map(ws.headers[:], allocator)
		if cmerr != nil { return cmerr }
		defer delete(col_map)
		row_vals, rverr := make([]tape.Node_Index, len(ws.headers), allocator)
		if rverr != nil { return rverr }
		defer delete(row_vals, allocator)

		for row_at in ws.rows {
			fill_object_row_vals(doc, row_at, col_map, row_vals, scratch, allocator) or_return

			append(dst, ..transmute([]u8)string(`<table:table-row>`)) or_return
			for vn in row_vals {
				if vn == tape.NO_NODE || doc.nodes[vn].kind == .Null {
					append(dst, ..transmute([]u8)string(`<table:table-cell/>`)) or_return
				} else {
					ods_append_node_cell(dst, doc, vn, scratch) or_return
				}
			}
			append(dst, ..transmute([]u8)string(`</table:table-row>`)) or_return
		}

	case .Arrays:
		for row_at in ws.rows {
			append(dst, ..transmute([]u8)string(`<table:table-row>`)) or_return
			c, p, cerr := tape.children(r, row_at, allocator)
			if cerr != nil { return cerr }
			if p != .Found { return ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&c)
			for {
				_, val_n, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return ops_write.Refused{row_at, .Partial} }
				if doc.nodes[val_n].kind == .Null {
					append(dst, ..transmute([]u8)string(`<table:table-cell/>`)) or_return
				} else {
					ods_append_node_cell(dst, doc, val_n, scratch) or_return
				}
			}
			append(dst, ..transmute([]u8)string(`</table:table-row>`)) or_return
		}
	}

	append(dst, ..transmute([]u8)string(`</table:table>`)) or_return
	return nil
}

@(private = "file", require_results)
ods_append_text_line :: proc(dst: ^[dynamic]u8, line: string) -> runtime.Allocator_Error {
	n := len(line)
	i := 0
	for i < n {
		if line[i] == '\t' {
			append(dst, ..transmute([]u8)string(`<text:tab/>`)) or_return
			i += 1
			continue
		}
		if line[i] == ' ' {
			start := i
			for i < n && line[i] == ' ' {
				i += 1
			}
			run := i - start
			if start > 0 && i < n && line[start - 1] != '\t' && line[i] != '\t' {
				append(dst, ' ') or_return
				run -= 1
			}
			for run > 0 {
				chunk := min(run, int(MAX_SPACE_REPEAT))
				if chunk == 1 {
					append(dst, ..transmute([]u8)string(`<text:s/>`)) or_return
				} else {
					append(dst, ..transmute([]u8)string(`<text:s text:c="`)) or_return
					append_int(dst, chunk) or_return
					append(dst, ..transmute([]u8)string(`"/>`)) or_return
				}
				run -= chunk
			}
			continue
		}
		start := i
		for i < n && line[i] != '\t' && line[i] != ' ' {
			i += 1
		}
		xml_append_escaped(dst, line[start:i]) or_return
	}
	return nil
}

@(private = "file", require_results)
ods_append_str_cell :: proc(dst: ^[dynamic]u8, text: string) -> runtime.Allocator_Error {
	append(dst, ..transmute([]u8)string(`<table:table-cell office:value-type="string">`)) or_return
	// Split on `\n` into multiple `<text:p>` paragraphs so multiline strings round-trip faithfully.
	rem := text
	for {
		nl := strings.index_byte(rem, '\n')
		line := rem[:nl] if nl >= 0 else rem
		append(dst, ..transmute([]u8)string(`<text:p>`)) or_return
		ods_append_text_line(dst, line) or_return
		append(dst, ..transmute([]u8)string(`</text:p>`)) or_return
		if nl < 0 {
			break
		}
		rem = rem[nl + 1:]
	}
	append(dst, ..transmute([]u8)string(`</table:table-cell>`)) or_return
	return nil
}

@(private = "file", require_results)
ods_append_node_cell :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	node: tape.Node_Index,
	scratch: ^[dynamic]u8,
) -> Write_Error {
	t := doc.nodes[node]
	#partial switch t.kind {
	case .String:
		s := decode_node_text_temp(doc, node, scratch) or_return
		ods_append_str_cell(dst, s) or_return
		return nil
	case .True:
		append(dst, ..transmute([]u8)string(`<table:table-cell office:value-type="boolean" office:boolean-value="true"><text:p>TRUE</text:p></table:table-cell>`)) or_return
		return nil
	case .False:
		append(dst, ..transmute([]u8)string(`<table:table-cell office:value-type="boolean" office:boolean-value="false"><text:p>FALSE</text:p></table:table-cell>`)) or_return
		return nil
	case .Number:
		nbuf: [48]u8
		ntext := format_number_for_xml(doc, node, nbuf[:], scratch) or_return
		append(dst, ..transmute([]u8)string(`<table:table-cell office:value-type="float" office:value="`)) or_return
		append(dst, ..transmute([]u8)ntext) or_return
		append(dst, ..transmute([]u8)string(`"><text:p>`)) or_return
		append(dst, ..transmute([]u8)ntext) or_return
		append(dst, ..transmute([]u8)string(`</text:p></table:table-cell>`)) or_return
		return nil
	}
	return nil
}

@(private = "file", require_results)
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
		if math.is_nan(fv) || math.is_inf(fv, 0) {
			return "", ops_write.Refused{node, .No_Spelling}
		}
		s, ok := spell.float64_text(fv, buf)
		if !ok {
			return "", ops_write.Refused{node, .No_Spelling}
		}
		return s, nil
	case .Wide:
		return decode_node_text_temp(doc, node, scratch)
	}
	return "", ops_write.Refused{node, .No_Spelling}
}

@(private = "file", require_results)
append_int :: proc(dst: ^[dynamic]u8, v: int) -> runtime.Allocator_Error {
	buf: [24]u8
	k := spell.put_i64(raw_data(buf[:]), i64(v))
	_, err := append(dst, ..buf[:k])
	return err
}
