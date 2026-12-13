package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// XLSX (Office Open XML) archive and worksheet XML emission.

@(private, require_results)
write_xlsx_zip :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	sheets: []Write_Sheet,
	no_header: bool,
	dropped_date_tag: ^bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	check_write_sheet_caps(sheets, no_header) or_return

	scratch, scerr := make([dynamic]u8, 0, 256, allocator)
	if scerr != nil { return scerr }
	defer delete(scratch)

	// Native date cells spell as Excel serials under three fixed styles (date `s=1`, time `s=2`,
	// datetime `s=3`); emit `xl/styles.xml` whenever the document carries dates at all.
	emit_styles := .Dates in doc.flags

	// For multi-sheet workbooks, validate any tabular sheets upfront so `write_to` emits 0 bytes on error.
	// Single-sheet workbooks encode `sheet1.xml` first into `sheet1_buf` so validation + encoding happen in one pass.
	sheet1_buf: [dynamic]u8
	defer delete(sheet1_buf)
	has_preencoded_sheet1 := false
	if len(sheets) == 1 {
		ws0 := &sheets[0]
		est_cells := (ws0.nrows + 1) * ws0.ncols if ws0.kind == .Tabular else (len(ws0.rows) + 1) * max(len(ws0.headers), 4)
		init_cap := max(min(est_cells * 44 + 512, 4 << 20), 4096)
		b, berr := make([dynamic]u8, 0, init_cap, allocator)
		if berr != nil { return berr }
		sheet1_buf = b
		xlsx_encode_worksheet(&sheet1_buf, doc, ws0, no_header, &scratch, dropped_date_tag, allocator) or_return
		has_preencoded_sheet1 = true
	} else {
		for &ws in sheets {
			if ws.kind == .Tabular {
				validate_tabular_sheet(doc, &ws, &scratch) or_return
			}
		}
	}

	zw: Zip_Writer
	zip_writer_init(&zw, out, allocator)
	defer zip_writer_destroy(&zw)

	xml_buf, xerr := make([dynamic]u8, 0, 4096, allocator)
	if xerr != nil { return xerr }
	defer delete(xml_buf)
	name_buf, nerr := make([dynamic]u8, 0, 64, allocator)
	if nerr != nil { return nerr }
	defer delete(name_buf)

	// 1. `[Content_Types].xml`
	clear(&xml_buf)
	append_str(&xml_buf, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
		`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
		`<Default Extension="xml" ContentType="application/xml"/>` +
		`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>`) or_return
	if emit_styles {
		append_str(&xml_buf, `<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>`) or_return
	}
	for i in 0 ..< len(sheets) {
		append_str(&xml_buf, `<Override PartName="/xl/worksheets/sheet`) or_return
		append_int(&xml_buf, i + 1) or_return
		append_str(&xml_buf, `.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`) or_return
	}
	append_str(&xml_buf, `</Types>`) or_return
	zip_writer_add(&zw, "[Content_Types].xml", xml_buf[:], true) or_return

	// 2. `_rels/.rels`
	RELS_ROOT :: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
		`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>` +
		`</Relationships>`
	zip_writer_add(&zw, "_rels/.rels", transmute([]u8)string(RELS_ROOT), true) or_return

	// 3. `xl/workbook.xml`
	clear(&xml_buf)
	append_str(&xml_buf, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" ` +
		`xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>`) or_return
	for &ws, i in sheets {
		append_str(&xml_buf, `<sheet name="`) or_return
		xml_append_escaped(&xml_buf, ws.name) or_return
		append_str(&xml_buf, `" sheetId="`) or_return
		append_int(&xml_buf, i + 1) or_return
		append_str(&xml_buf, `" r:id="rId`) or_return
		append_int(&xml_buf, i + 1) or_return
		append_str(&xml_buf, `"/>`) or_return
	}
	append_str(&xml_buf, `</sheets></workbook>`) or_return
	zip_writer_add(&zw, "xl/workbook.xml", xml_buf[:], true) or_return

	// 4. `xl/_rels/workbook.xml.rels`
	clear(&xml_buf)
	append_str(&xml_buf, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`) or_return
	for i in 0 ..< len(sheets) {
		append_str(&xml_buf, `<Relationship Id="rId`) or_return
		append_int(&xml_buf, i + 1) or_return
		append_str(&xml_buf, `" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet`) or_return
		append_int(&xml_buf, i + 1) or_return
		append_str(&xml_buf, `.xml"/>`) or_return
	}
	if emit_styles {
		append_str(&xml_buf, `<Relationship Id="rId`) or_return
		append_int(&xml_buf, len(sheets) + 1) or_return
		append_str(&xml_buf, `" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>`) or_return
	}
	append_str(&xml_buf, `</Relationships>`) or_return
	zip_writer_add(&zw, "xl/_rels/workbook.xml.rels", xml_buf[:], true) or_return

	// 4b. `xl/styles.xml` (only when a dated document needs date number formats).
	if emit_styles {
		XLSX_STYLES :: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
			`<fonts count="1"><font/></fonts>` +
			`<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>` +
			`<borders count="1"><border/></borders>` +
			`<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>` +
			`<cellXfs count="4">` +
			`<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>` +
			`<xf numFmtId="14" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>` +
			`<xf numFmtId="21" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>` +
			`<xf numFmtId="22" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>` +
			`</cellXfs></styleSheet>`
		zip_writer_add(&zw, "xl/styles.xml", transmute([]u8)string(XLSX_STYLES), true) or_return
	}

	// 5. `xl/worksheets/sheetN.xml` (entry names stay alive until `zip_writer_finish` writes central directory).
	if has_preencoded_sheet1 {
		zip_writer_add(&zw, "xl/worksheets/sheet1.xml", sheet1_buf[:], true) or_return
		return zip_writer_finish(&zw)
	}

	sheet_paths, sperr := make([dynamic]string, 0, len(sheets), allocator)
	if sperr != nil { return sperr }
	defer {
		for sp in sheet_paths { delete(sp, allocator) }
		delete(sheet_paths)
	}

	for &ws, si in sheets {
		clear(&xml_buf)
		xlsx_encode_worksheet(&xml_buf, doc, &ws, no_header, &scratch, dropped_date_tag, allocator) or_return

		clear(&name_buf)
		append_str(&name_buf, "xl/worksheets/sheet") or_return
		append_int(&name_buf, si + 1) or_return
		append_str(&name_buf, ".xml") or_return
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
	dropped_date_tag: ^bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	append_str(dst, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>`) or_return

	r := tape.Reader{doc = doc}
	row_num := 1

	switch ws.kind {
	case .Empty:
	case .Tabular:
		if !no_header && len(ws.headers) > 0 {
			xlsx_append_row_open(dst, row_num) or_return
			for h, ci in ws.headers {
				xlsx_append_str_cell(dst, ci, row_num, h) or_return
			}
			append_str(dst, `</row>`) or_return
			row_num += 1
		}
		stride := ws.ncols + 1
		for ri in 0 ..< ws.nrows {
			row_at := ws.first_row + tape.Node_Index(ri * stride)
			if doc.nodes[row_at].kind != .Object {
				return ops_write.Refused{row_at, .Not_A_Table}
			}
			if doc.nodes[row_at].spelling & tape.CONTAINER_PARTIAL != 0 {
				return ops_write.Refused{row_at, .Partial}
			}
			xlsx_append_row_open(dst, row_num) or_return
			for ci in 0 ..< ws.ncols {
				vn := row_at + 1 + tape.Node_Index(ci)
				if doc.nodes[vn].kind == .Null {
					continue
				}
				xlsx_append_node_cell(dst, doc, ci, row_num, vn, scratch, dropped_date_tag) or_return
			}
			append_str(dst, `</row>`) or_return
			row_num += 1
		}

	case .Objects:
		if !no_header && len(ws.headers) > 0 {
			xlsx_append_row_open(dst, row_num) or_return
			for h, ci in ws.headers {
				xlsx_append_str_cell(dst, ci, row_num, h) or_return
			}
			append_str(dst, `</row>`) or_return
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

			xlsx_append_row_open(dst, row_num) or_return
			for ci in 0 ..< len(row_vals) {
				vn := row_vals[ci]
				if vn == tape.NO_NODE || doc.nodes[vn].kind == .Null {
					continue
				}
				xlsx_append_node_cell(dst, doc, ci, row_num, vn, scratch, dropped_date_tag) or_return
			}
			append_str(dst, `</row>`) or_return
			row_num += 1
		}

	case .Arrays:
		for row_at in ws.rows {
			xlsx_append_row_open(dst, row_num) or_return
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
					xlsx_append_node_cell(dst, doc, ci, row_num, val_n, scratch, dropped_date_tag) or_return
				}
				ci += 1
			}
			append_str(dst, `</row>`) or_return
			row_num += 1
		}
	}

	append_str(dst, `</sheetData></worksheet>`) or_return
	return nil
}

@(private = "file", require_results)
xlsx_append_row_open :: #force_inline proc(dst: ^[dynamic]u8, row: int) -> runtime.Allocator_Error {
	buf: [32]u8
	copy(buf[:], `<row r="`)
	k := 8 + spell.put_i64(raw_data(buf[8:]), i64(row))
	buf[k] = '"'
	buf[k + 1] = '>'
	_, err := append(dst, ..buf[:k + 2])
	return err
}

@(private = "file")
xlsx_fmt_cell_prefix :: #force_inline proc "contextless" (buf: ^[32]u8, col, row: int) -> int {
	copy(buf[:], `<c r="`)
	letters := col_index_to_letters(col, buf[6:14])
	k := 6 + len(letters)
	k += spell.put_i64(raw_data(buf[k:]), i64(row))
	return k
}

@(private = "file")
is_ascii_xml_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r'
}

@(private = "file", require_results)
xlsx_append_str_cell :: proc(dst: ^[dynamic]u8, col, row: int, text: string) -> runtime.Allocator_Error {
	hdr: [32]u8
	k := xlsx_fmt_cell_prefix(&hdr, col, row)
	append(dst, ..hdr[:k]) or_return
	if len(text) > 0 && (is_ascii_xml_ws(text[0]) || is_ascii_xml_ws(text[len(text) - 1])) {
		append_str(dst, `" t="inlineStr"><is><t xml:space="preserve">`) or_return
	} else {
		append_str(dst, `" t="inlineStr"><is><t>`) or_return
	}
	xml_append_escaped(dst, text) or_return
	return append_str(dst, `</t></is></c>`)
}

@(private = "file", require_results)
xlsx_append_node_cell :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	col, row: int,
	node: tape.Node_Index,
	scratch: ^[dynamic]u8,
	dropped_date_tag: ^bool,
) -> Write_Error {
	t := doc.nodes[node]
	#partial switch t.kind {
	case .String:
		s := decode_node_text_temp(doc, node, scratch) or_return
		// Native dates spell as styled serials (styles `s=1` date, `s=2` time, `s=3` datetime);
		// a tagged text that is not a valid in-range ISO date/time falls back to a plain string cell.
		if dk := tape.date_kind(doc, node); dk != .None {
			if serial, ok := excel_serial_from_iso(s, dk); ok {
				in_range := (serial >= 0 && serial < 1.0) if dk == .Local_Time else (serial >= 1.0 && serial < 2958466.0)
				if in_range {
					style_idx := 3
					if dk == .Local_Date {
						style_idx = 1
					} else if dk == .Local_Time {
						style_idx = 2
					}
					nbuf: [48]u8
					ntext := ""
					if serial == f64(i64(serial)) {
						k := spell.put_i64(raw_data(nbuf[:]), i64(serial))
						ntext = string(nbuf[:k])
					} else if fs, fok := spell.float64_text(serial, nbuf[:]); fok {
						ntext = fs
					}
					if len(ntext) > 0 {
						hdr: [32]u8
						hk := xlsx_fmt_cell_prefix(&hdr, col, row)
						append(dst, ..hdr[:hk]) or_return
						append_str(dst, `" s="`) or_return
						append_int(dst, style_idx) or_return
						append_str(dst, `"><v>`) or_return
						append_str(dst, ntext) or_return
						append_str(dst, `</v></c>`) or_return
						return nil
					}
				}
			}
			dropped_date_tag^ = true
		}
		xlsx_append_str_cell(dst, col, row, s) or_return
		return nil
	case .True, .False:
		buf: [64]u8
		k := xlsx_fmt_cell_prefix((^[32]u8)(&buf[0]), col, row)
		tail := `" t="b"><v>1</v></c>` if t.kind == .True else `" t="b"><v>0</v></c>`
		copy(buf[k:], tail)
		append(dst, ..buf[:k + len(tail)]) or_return
		return nil
	case .Number:
		nbuf: [48]u8
		ntext := format_number_for_xml(doc, node, nbuf[:], scratch) or_return
		buf: [96]u8
		k := xlsx_fmt_cell_prefix((^[32]u8)(&buf[0]), col, row)
		if k + 5 + len(ntext) + 8 <= len(buf) {
			copy(buf[k:], `"><v>`)
			k += 5
			copy(buf[k:], ntext)
			k += len(ntext)
			copy(buf[k:], `</v></c>`)
			k += 8
			append(dst, ..buf[:k]) or_return
			return nil
		}
		append(dst, ..buf[:k]) or_return
		append_str(dst, `"><v>`) or_return
		append_str(dst, ntext) or_return
		append_str(dst, `</v></c>`) or_return
		return nil
	case .Null:
		return nil
	case .Array, .Object:
		return ops_write.Refused{node, .No_Spelling}
	}
	return ops_write.Refused{node, .No_Spelling}
}
