package sheet

import "base:runtime"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// ODS (OpenDocument Spreadsheet) archive and `content.xml` emission.

@(private, require_results)
write_ods_zip :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	sheets: []Write_Sheet,
	no_header: bool,
	dropped_date_tag: ^bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	check_write_sheet_caps(sheets, no_header) or_return

	// Encode `content.xml` first so all cells are validated in a single pass before any byte hits `out`.
	est_cells := 0
	for &ws in sheets {
		est_cells += (ws.nrows + 1) * ws.ncols if ws.kind == .Tabular else (len(ws.rows) + 1) * max(len(ws.headers), 4)
	}
	init_cap := max(min(est_cells * 112 + 512, 4 << 20), 4096)
	xml_buf, xerr := make([dynamic]u8, 0, init_cap, allocator)
	if xerr != nil { return xerr }
	defer delete(xml_buf)
	scratch, scerr := make([dynamic]u8, 0, 256, allocator)
	if scerr != nil { return scerr }
	defer delete(scratch)

	append_str(&xml_buf, `<?xml version="1.0" encoding="UTF-8"?>` +
		`<office:document-content ` +
		`xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" ` +
		`xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" ` +
		`xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" ` +
		`office:version="1.2"><office:body><office:spreadsheet>`) or_return

	for &ws in sheets {
		ods_encode_table(&xml_buf, doc, &ws, no_header, &scratch, dropped_date_tag, allocator) or_return
	}
	append_str(&xml_buf, `</office:spreadsheet></office:body></office:document-content>`) or_return

	zw: Zip_Writer
	zip_writer_init(&zw, out, allocator)
	defer zip_writer_destroy(&zw)

	// 1. `mimetype` must be the first entry, stored uncompressed (ODF 1.2 §3.3).
	zip_writer_add(&zw, "mimetype", transmute([]u8)string(ODS_MIMETYPE), false) or_return

	// 2. `META-INF/manifest.xml`
	MANIFEST :: `<?xml version="1.0" encoding="UTF-8"?>` +
		`<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2">` +
		`<manifest:file-entry manifest:full-path="/" manifest:version="1.2" manifest:media-type="application/vnd.oasis.opendocument.spreadsheet"/>` +
		`<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>` +
		`</manifest:manifest>`
	zip_writer_add(&zw, "META-INF/manifest.xml", transmute([]u8)string(MANIFEST), true) or_return

	// 3. `content.xml`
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
	dropped_date_tag: ^bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	append_str(dst, `<table:table table:name="`) or_return
	xml_append_escaped(dst, ws.name) or_return
	append_str(dst, `">`) or_return

	r := tape.Reader{doc = doc}
	switch ws.kind {
	case .Empty:
	case .Tabular:
		if !no_header && len(ws.headers) > 0 {
			append_str(dst, `<table:table-row>`) or_return
			for h in ws.headers {
				ods_append_str_cell(dst, h) or_return
			}
			append_str(dst, `</table:table-row>`) or_return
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
			append_str(dst, `<table:table-row>`) or_return
			for ci in 0 ..< ws.ncols {
				vn := row_at + 1 + tape.Node_Index(ci)
				if doc.nodes[vn].kind == .Null {
					append_str(dst, `<table:table-cell/>`) or_return
				} else {
					ods_append_node_cell(dst, doc, vn, scratch, dropped_date_tag) or_return
				}
			}
			append_str(dst, `</table:table-row>`) or_return
		}

	case .Objects:
		if !no_header && len(ws.headers) > 0 {
			append_str(dst, `<table:table-row>`) or_return
			for h in ws.headers {
				ods_append_str_cell(dst, h) or_return
			}
			append_str(dst, `</table:table-row>`) or_return
		}
		col_map, cmerr := make_col_map(ws.headers[:], allocator)
		if cmerr != nil { return cmerr }
		defer delete(col_map)
		row_vals, rverr := make([]tape.Node_Index, len(ws.headers), allocator)
		if rverr != nil { return rverr }
		defer delete(row_vals, allocator)

		for row_at in ws.rows {
			fill_object_row_vals(doc, row_at, col_map, row_vals, scratch, allocator) or_return

			append_str(dst, `<table:table-row>`) or_return
			for vn in row_vals {
				if vn == tape.NO_NODE || doc.nodes[vn].kind == .Null {
					append_str(dst, `<table:table-cell/>`) or_return
				} else {
					ods_append_node_cell(dst, doc, vn, scratch, dropped_date_tag) or_return
				}
			}
			append_str(dst, `</table:table-row>`) or_return
		}

	case .Arrays:
		for row_at in ws.rows {
			append_str(dst, `<table:table-row>`) or_return
			c, p, cerr := tape.children(r, row_at, allocator)
			if cerr != nil { return cerr }
			if p != .Found { return ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&c)
			for {
				_, val_n, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return ops_write.Refused{row_at, .Partial} }
				if doc.nodes[val_n].kind == .Null {
					append_str(dst, `<table:table-cell/>`) or_return
				} else {
					ods_append_node_cell(dst, doc, val_n, scratch, dropped_date_tag) or_return
				}
			}
			append_str(dst, `</table:table-row>`) or_return
		}
	}

	append_str(dst, `</table:table>`) or_return
	return nil
}

@(private, require_results)
ods_append_text_line :: proc(dst: ^[dynamic]u8, line: string) -> runtime.Allocator_Error {
	n := len(line)
	i := 0
	for i < n {
		if line[i] == '\t' {
			append_str(dst, `<text:tab/>`) or_return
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
					append_str(dst, `<text:s/>`) or_return
				} else {
					append_str(dst, `<text:s text:c="`) or_return
					append_int(dst, chunk) or_return
					append_str(dst, `"/>`) or_return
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
	append_str(dst, `<table:table-cell office:value-type="string">`) or_return
	ods_append_p_lines(dst, text) or_return
	return append_str(dst, `</table:table-cell>`)
}

// Emits one typed date/time cell: `office:value-type="date"|"time"` with the machine
// `office:date-value`/`office:time-value` attribute and the ISO text as display content.
@(private = "file", require_results)
ods_append_typed_date_cell :: proc(dst: ^[dynamic]u8, vtype: string, value_attr: string, text: string) -> runtime.Allocator_Error {
	value_name := "office:date-value" if vtype == "date" else "office:time-value"
	append_str(dst, `<table:table-cell office:value-type="`) or_return
	append_str(dst, vtype) or_return
	append_str(dst, `" `) or_return
	append_str(dst, value_name) or_return
	append_str(dst, `="`) or_return
	xml_append_escaped(dst, value_attr) or_return
	append_str(dst, `"><text:p>`) or_return
	ods_append_text_line(dst, text) or_return
	return append_str(dst, `</text:p></table:table-cell>`)
}

@(private = "file", require_results)
ods_append_node_cell :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	node: tape.Node_Index,
	scratch: ^[dynamic]u8,
	dropped_date_tag: ^bool,
) -> Write_Error {
	t := doc.nodes[node]
	#partial switch t.kind {
	case .String:
		s := decode_node_text_temp(doc, node, scratch) or_return
		// Native dates spell as typed ODF date/time cells; an invalid tagged text falls back to string.
		if dk := tape.date_kind(doc, node); dk != .None {
			#partial switch dk {
			case .Local_Date:
				if _, _, _, dok := parse_iso_date_parts(s); dok && len(s) == 10 {
					ods_append_typed_date_cell(dst, "date", s, s) or_return
					return nil
				}
			case .Local_Datetime, .Datetime:
				dbuf: [64]u8
				if dv, dok := ods_date_value_from_iso(s, dk, &dbuf); dok {
					ods_append_typed_date_cell(dst, "date", dv, s) or_return
					return nil
				}
			case .Local_Time:
				tbuf: [32]u8
				if tv, tok := ods_time_value_from_iso(s, &tbuf); tok {
					ods_append_typed_date_cell(dst, "time", tv, s) or_return
					return nil
				}
			}
			dropped_date_tag^ = true
		}
		ods_append_str_cell(dst, s) or_return
		return nil
	case .True:
		append_str(dst, `<table:table-cell office:value-type="boolean" office:boolean-value="true"><text:p>TRUE</text:p></table:table-cell>`) or_return
		return nil
	case .False:
		append_str(dst, `<table:table-cell office:value-type="boolean" office:boolean-value="false"><text:p>FALSE</text:p></table:table-cell>`) or_return
		return nil
	case .Number:
		nbuf: [48]u8
		ntext := format_number_for_xml(doc, node, nbuf[:], scratch) or_return
		P1 :: `<table:table-cell office:value-type="float" office:value="`
		P2 :: `"><text:p>`
		P3 :: `</text:p></table:table-cell>`
		buf: [192]u8
		if len(P1) + len(ntext) + len(P2) + len(ntext) + len(P3) <= len(buf) {
			k := 0
			copy(buf[k:], P1); k += len(P1)
			copy(buf[k:], ntext); k += len(ntext)
			copy(buf[k:], P2); k += len(P2)
			copy(buf[k:], ntext); k += len(ntext)
			copy(buf[k:], P3); k += len(P3)
			append(dst, ..buf[:k]) or_return
			return nil
		}
		append_str(dst, P1) or_return
		append_str(dst, ntext) or_return
		append_str(dst, P2) or_return
		append_str(dst, ntext) or_return
		append_str(dst, P3) or_return
		return nil
	case .Null:
		append_str(dst, `<table:table-cell/>`) or_return
		return nil
	case .Array, .Object:
		return ops_write.Refused{node, .No_Spelling}
	}
	return ops_write.Refused{node, .No_Spelling}
}
