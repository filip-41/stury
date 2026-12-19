package sheet

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// XLSX (Office Open XML) archive and worksheet XML emission.

@(private)
Xlsx_Write_Comment :: struct {
	col:  int,
	row:  int,
	text: string,
}

@(private = "file")
Xlsx_Write_Link :: struct {
	col: int,
	row: int,
	url: string,
}

@(private = "file")
Xlsx_Shared_Writer :: struct {
	active:     bool,
	items:      [dynamic]string,
	index:      map[string]int,
	total_refs: int,
	allocator:  runtime.Allocator,
}

@(private = "file")
xlsx_shared_writer_destroy :: proc(sw: ^Xlsx_Shared_Writer) {
	if sw == nil { return }
	for s in sw.items { delete(s, sw.allocator) }
	delete(sw.items)
	delete(sw.index)
	sw^ = {}
}

@(private = "file", require_results)
xlsx_shared_intern :: proc(sw: ^Xlsx_Shared_Writer, s: string) -> (idx: int, err: runtime.Allocator_Error) {
	sw.total_refs += 1
	if existing, ok := sw.index[s]; ok {
		return existing, nil
	}
	cp := strings.clone(s, sw.allocator) or_return
	idx = len(sw.items)
	if _, aerr := append(&sw.items, cp); aerr != nil {
		delete(cp, sw.allocator)
		return 0, aerr
	}
	reserve(&sw.index, len(sw.items)) or_return
	sw.index[cp] = idx
	return idx, nil
}

@(private = "file", require_results)
xlsx_encode_shared_strings_xml :: proc(dst: ^[dynamic]u8, sw: ^Xlsx_Shared_Writer) -> runtime.Allocator_Error {
	append_str(dst, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="`) or_return
	append_int(dst, sw.total_refs) or_return
	append_str(dst, `" uniqueCount="`) or_return
	append_int(dst, len(sw.items)) or_return
	append_str(dst, `">`) or_return
	for s in sw.items {
		if needs_xml_space_preserve(s) {
			append_str(dst, `<si><t xml:space="preserve">`) or_return
		} else {
			append_str(dst, `<si><t>`) or_return
		}
		xml_append_escaped(dst, s) or_return
		append_str(dst, `</t></si>`) or_return
	}
	return append_str(dst, `</sst>`)
}

@(private = "file")
note_col_width :: proc(widths: ^[dynamic]int, col: int, n_chars: int) {
	if widths == nil || col < 0 || col >= MAX_SHEET_COLS { return }
	if col >= len(widths) {
		if resize(widths, col + 1) != nil { return }
	}
	if n_chars > widths[col] {
		widths[col] = n_chars
	}
}

// Validates one Excel worksheet name: non-empty, <= 31 UTF-16 code units, no `: \ / ? * [ ]`
// or illegal XML control bytes, no leading/trailing `'`, and not `"History"` (case-insensitive).
@(private)
xlsx_validate_single_sheet_name :: proc "contextless" (name: string) -> bool {
	if len(name) == 0 || xml_has_illegal_ctrl(name) {
		return false
	}
	if name[0] == '\'' || name[len(name) - 1] == '\'' {
		return false
	}
	if spell.ascii_eq_fold(name, "History") {
		return false
	}
	utf16_units := 0
	for i := 0; i < len(name); {
		b := name[i]
		if b < 0x80 {
			switch b {
			case ':', '\\', '/', '?', '*', '[', ']':
				return false
			}
			utf16_units += 1
			i += 1
		} else {
			r, sz := utf8.decode_rune_in_string(name[i:])
			utf16_units += 2 if r > 0xFFFF else 1
			i += max(sz, 1)
		}
		if utf16_units > 31 {
			return false
		}
	}
	return true
}

// Validates Excel worksheet name rules so `write_xlsx_zip` never produces a workbook Excel rejects.
@(private = "file", require_results)
xlsx_validate_sheet_names :: proc(sheets: []Write_Sheet, allocator: runtime.Allocator) -> Write_Error {
	lower_seen: map[string]struct{}
	if len(sheets) > 1 {
		lower_seen = make(map[string]struct{}, len(sheets), allocator)
	}
	defer {
		for k in lower_seen { delete(k, allocator) }
		delete(lower_seen)
	}

	for &ws in sheets {
		name := ws.name
		if !xlsx_validate_single_sheet_name(name) {
			return ops_write.Refused{tape.ROOT, .No_Spelling}
		}
		if len(sheets) > 1 {
			low, lerr := strings.to_lower(name, allocator)
			if lerr != nil { return lerr }
			if low in lower_seen {
				delete(low, allocator)
				return ops_write.Refused{tape.ROOT, .No_Spelling}
			}
			lower_seen[low] = {}
		}
	}
	return nil
}

@(private, require_results)
xlsx_encode_comments_xml :: proc(dst: ^[dynamic]u8, comments: []Xlsx_Write_Comment) -> runtime.Allocator_Error {
	append_str(dst, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
		`<comments xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">` +
		`<authors><author/></authors><commentList>`) or_return
	for cm in comments {
		ref_buf: [24]u8
		letters := col_index_to_letters(cm.col, ref_buf[:8])
		k := len(letters)
		k += spell.put_i64(raw_data(ref_buf[k:]), i64(cm.row))
		append_str(dst, `<comment ref="`) or_return
		append(dst, ..ref_buf[:k]) or_return
		if needs_xml_space_preserve(cm.text) {
			append_str(dst, `" authorId="0"><text><t xml:space="preserve">`) or_return
		} else {
			append_str(dst, `" authorId="0"><text><t>`) or_return
		}
		xml_append_escaped(dst, cm.text) or_return
		append_str(dst, `</t></text></comment>`) or_return
	}
	return append_str(dst, `</commentList></comments>`)
}

@(private, require_results)
write_xlsx_zip :: proc(
	out: ^ops_write.Out,
	doc: ^tape.Document,
	sheets: []Write_Sheet,
	no_header: bool,
	flags: Sheet_Flags,
	dropped_date_tag: ^bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	check_write_sheet_caps(sheets, no_header) or_return
	xlsx_validate_sheet_names(sheets, allocator) or_return

	scratch, scerr := make([dynamic]u8, 0, 256, allocator)
	if scerr != nil { return scerr }
	defer delete(scratch)
	f_scratch, fserr := make([dynamic]u8, 0, 64 if len(doc.facts) > 0 else 0, allocator)
	if fserr != nil { return fserr }
	defer delete(f_scratch)
	c_scratch, cserr := make([dynamic]u8, 0, 64 if len(doc.facts) > 0 else 0, allocator)
	if cserr != nil { return cserr }
	defer delete(c_scratch)

	// Native date cells spell as Excel serials under three fixed styles (date `s=1`, time `s=2`,
	// datetime `s=3`); emit `xl/styles.xml` whenever the document carries dates at all.
	emit_styles := .Dates in doc.flags
	may_have_comments := len(doc.facts) > 0 && .Comment in doc.present
	may_have_links := len(doc.facts) > 0 && .Link in doc.present
	use_shared := .Shared_Strings in flags

	sw: Xlsx_Shared_Writer
	if use_shared {
		sw = {
			active    = true,
			items     = make([dynamic]string, allocator),
			index     = make(map[string]int, 64, allocator),
			allocator = allocator,
		}
	}
	defer xlsx_shared_writer_destroy(&sw)

	// Single-sheet workbooks (and multi-sheet workbooks with comments, links, or shared strings,
	// so `[Content_Types].xml` knows all parts upfront) pre-encode worksheets before emitting ZIP headers.
	preencoded: [dynamic][dynamic]u8
	per_sheet_comments: [dynamic][dynamic]Xlsx_Write_Comment
	per_sheet_links: [dynamic][dynamic]Xlsx_Write_Link
	defer {
		for &b in preencoded { delete(b) }
		delete(preencoded)
		for &cs in per_sheet_comments {
			for cm in cs { delete(cm.text, allocator) }
			delete(cs)
		}
		delete(per_sheet_comments)
		for &ls in per_sheet_links {
			for lk in ls { delete(lk.url, allocator) }
			delete(ls)
		}
		delete(per_sheet_links)
	}

	sm_view: tape.Sheet_Map_View
	sm_ptr: ^tape.Sheet_Map_View = nil
	if doc.ext != nil && len(doc.ext.sheet.meta) > 0 {
		if mv, mok := tape.sheet_map_view(&doc.ext.sheet); mok {
			sm_view = mv
			sm_ptr = &sm_view
		}
	}
	preencode_all := len(sheets) == 1 || may_have_comments || may_have_links || use_shared
	if preencode_all {
		preencoded = make([dynamic][dynamic]u8, len(sheets), allocator) or_return
		per_sheet_comments = make([dynamic][dynamic]Xlsx_Write_Comment, len(sheets), allocator) or_return
		per_sheet_links = make([dynamic][dynamic]Xlsx_Write_Link, len(sheets), allocator) or_return
		for &ws, si in sheets {
			est_cells := (ws.nrows + 1) * ws.ncols if ws.kind == .Tabular else (len(ws.rows) + 1) * max(len(ws.headers), 4)
			init_cap := max(min(est_cells * 44 + 512, 4 << 20), 4096)
			b, berr := make([dynamic]u8, 0, init_cap, allocator)
			if berr != nil { return berr }
			preencoded[si] = b
			per_sheet_comments[si].allocator = allocator
			per_sheet_links[si].allocator = allocator
			xlsx_encode_worksheet(
				&preencoded[si], doc, &ws, si, sm_ptr, no_header, flags, &sw if use_shared else nil,
				&scratch, &f_scratch, &c_scratch, &per_sheet_comments[si], &per_sheet_links[si],
				dropped_date_tag, allocator,
			) or_return
		}
	} else {
		for &ws in sheets {
			if ws.kind == .Tabular {
				validate_tabular_sheet(doc, &ws, &scratch) or_return
			}
		}
	}
	emit_shared := use_shared && len(sw.items) > 0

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
	if emit_shared {
		append_str(&xml_buf, `<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>`) or_return
	}
	for i in 0 ..< len(sheets) {
		append_str(&xml_buf, `<Override PartName="/xl/worksheets/sheet`) or_return
		append_int(&xml_buf, i + 1) or_return
		append_str(&xml_buf, `.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`) or_return
		if preencode_all && len(per_sheet_comments[i]) > 0 {
			append_str(&xml_buf, `<Override PartName="/xl/comments`) or_return
			append_int(&xml_buf, i + 1) or_return
			append_str(&xml_buf, `.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml"/>`) or_return
		}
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
		xml_append_attr_escaped(&xml_buf, ws.name) or_return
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
	next_rid := 1
	for i in 0 ..< len(sheets) {
		append_str(&xml_buf, `<Relationship Id="rId`) or_return
		append_int(&xml_buf, next_rid) or_return
		append_str(&xml_buf, `" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet`) or_return
		append_int(&xml_buf, i + 1) or_return
		append_str(&xml_buf, `.xml"/>`) or_return
		next_rid += 1
	}
	if emit_styles {
		append_str(&xml_buf, `<Relationship Id="rId`) or_return
		append_int(&xml_buf, next_rid) or_return
		append_str(&xml_buf, `" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>`) or_return
		next_rid += 1
	}
	if emit_shared {
		append_str(&xml_buf, `<Relationship Id="rId`) or_return
		append_int(&xml_buf, next_rid) or_return
		append_str(&xml_buf, `" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>`) or_return
		next_rid += 1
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

	// 4c. `xl/sharedStrings.xml` (only when `.Shared_Strings` is set and strings were emitted).
	if emit_shared {
		clear(&xml_buf)
		xlsx_encode_shared_strings_xml(&xml_buf, &sw) or_return
		zip_writer_add(&zw, "xl/sharedStrings.xml", xml_buf[:], true) or_return
	}

	// 5. `xl/worksheets/sheetN.xml` (and optional comments + hyperlink rels).
	owned_paths, operr := make([dynamic]string, 0, len(sheets) * 3, allocator)
	if operr != nil { return operr }
	defer {
		for sp in owned_paths { delete(sp, allocator) }
		delete(owned_paths)
	}

	push_path :: proc(owned: ^[dynamic]string, buf: []u8, alloc: runtime.Allocator) -> (path: string, err: runtime.Allocator_Error) {
		p := strings.clone(string(buf), alloc) or_return
		if _, aerr := append(owned, p); aerr != nil {
			delete(p, alloc)
			return "", aerr
		}
		return p, nil
	}

	for &ws, si in sheets {
		sheet_data: []u8
		if preencode_all {
			sheet_data = preencoded[si][:]
		} else {
			clear(&xml_buf)
			xlsx_encode_worksheet(&xml_buf, doc, &ws, si, sm_ptr, no_header, flags, nil, &scratch, &f_scratch, &c_scratch, nil, nil, dropped_date_tag, allocator) or_return
			sheet_data = xml_buf[:]
		}

		spath: string
		if si == 0 && len(sheets) == 1 {
			spath = "xl/worksheets/sheet1.xml"
		} else {
			clear(&name_buf)
			append_str(&name_buf, "xl/worksheets/sheet") or_return
			append_int(&name_buf, si + 1) or_return
			append_str(&name_buf, ".xml") or_return
			spath = push_path(&owned_paths, name_buf[:], allocator) or_return
		}
		zip_writer_add(&zw, spath, sheet_data, true) or_return

		has_sh_comments := preencode_all && len(per_sheet_comments[si]) > 0
		has_ext_links := false
		if preencode_all {
			for lk in per_sheet_links[si] {
				if len(lk.url) > 0 && lk.url[0] != '#' {
					has_ext_links = true
					break
				}
			}
		}
		if has_sh_comments || has_ext_links {
			clear(&xml_buf)
			append_str(&xml_buf, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
				`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`) or_return
			if has_sh_comments {
				append_str(&xml_buf, `<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../comments`) or_return
				append_int(&xml_buf, si + 1) or_return
				append_str(&xml_buf, `.xml"/>`) or_return
			}
			if has_ext_links {
				lid := 1
				for lk in per_sheet_links[si] {
					if len(lk.url) == 0 || lk.url[0] == '#' { continue }
					append_str(&xml_buf, `<Relationship Id="rIdL`) or_return
					append_int(&xml_buf, lid) or_return
					append_str(&xml_buf, `" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink" Target="`) or_return
					xml_append_attr_escaped(&xml_buf, lk.url) or_return
					append_str(&xml_buf, `" TargetMode="External"/>`) or_return
					lid += 1
				}
			}
			append_str(&xml_buf, `</Relationships>`) or_return

			clear(&name_buf)
			append_str(&name_buf, "xl/worksheets/_rels/sheet") or_return
			append_int(&name_buf, si + 1) or_return
			append_str(&name_buf, ".xml.rels") or_return
			rpath := push_path(&owned_paths, name_buf[:], allocator) or_return
			zip_writer_add(&zw, rpath, xml_buf[:], true) or_return
		}
		if has_sh_comments {
			clear(&xml_buf)
			xlsx_encode_comments_xml(&xml_buf, per_sheet_comments[si][:]) or_return
			clear(&name_buf)
			append_str(&name_buf, "xl/comments") or_return
			append_int(&name_buf, si + 1) or_return
			append_str(&name_buf, ".xml") or_return
			cpath := push_path(&owned_paths, name_buf[:], allocator) or_return
			zip_writer_add(&zw, cpath, xml_buf[:], true) or_return
		}
	}

	return zip_writer_finish(&zw)
}

@(private = "file", require_results)
xlsx_encode_worksheet :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	ws: ^Write_Sheet,
	sheet_idx: int,
	sm: ^tape.Sheet_Map_View,
	no_header: bool,
	flags: Sheet_Flags,
	sw: ^Xlsx_Shared_Writer,
	scratch, f_scratch, c_scratch: ^[dynamic]u8,
	comments: ^[dynamic]Xlsx_Write_Comment,
	links: ^[dynamic]Xlsx_Write_Link,
	dropped_date_tag: ^bool,
	allocator: runtime.Allocator,
) -> Write_Error {
	need_widths := .Auto_Width in flags
	col_widths: [dynamic]int
	if need_widths {
		col_widths = make([dynamic]int, 0, max(len(ws.headers), ws.ncols), allocator)
	}
	defer delete(col_widths)
	widths_ptr := &col_widths if need_widths else nil

	// When auto-width is enabled, encode `<sheetData>...</sheetData>` into a temporary buffer
	// so `<cols>` can be placed in valid OOXML order BEFORE `<sheetData>`.
	data_buf: [dynamic]u8
	if need_widths {
		data_buf = make([dynamic]u8, 0, 4096, allocator)
	}
	defer delete(data_buf)
	body_dst := &data_buf if need_widths else dst

	dim_cols, dim_rows := 0, 0
	#partial switch ws.kind {
	case .Tabular:
		dim_cols = ws.ncols
		dim_rows = ws.nrows + (1 if !no_header && len(ws.headers) > 0 else 0)
	case .Objects:
		dim_cols = len(ws.headers)
		dim_rows = len(ws.rows) + (1 if !no_header && len(ws.headers) > 0 else 0)
	}

	if !need_widths {
		append_str(dst, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" ` +
			`xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">`) or_return
		if dim_cols > 0 && dim_rows > 0 {
			ref_buf: [24]u8
			letters := col_index_to_letters(dim_cols - 1, ref_buf[:8])
			k := len(letters)
			k += spell.put_i64(raw_data(ref_buf[k:]), i64(dim_rows))
			append_str(dst, `<dimension ref="A1:`) or_return
			append(dst, ..ref_buf[:k]) or_return
			append_str(dst, `"/>`) or_return
		}
		if .Freeze_Header in flags && !no_header {
			append_str(dst, `<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>`) or_return
		}
		append_str(dst, `<sheetData>`) or_return
	}

	r := tape.Reader{doc = doc}
	row_num := 1
	max_cols := 0
	has_facts := len(doc.facts) > 0

	plain_cells := !has_facts && sw == nil && widths_ptr == nil
	switch ws.kind {
	case .Empty:
	case .Tabular:
		max_cols = ws.ncols
		if !no_header && len(ws.headers) > 0 {
			xlsx_append_row_open(body_dst, row_num) or_return
			for h, ci in ws.headers {
				if widths_ptr != nil { note_col_width(widths_ptr, ci, utf8.rune_count_in_string(h)) }
				xlsx_append_str_cell(body_dst, ci, row_num, h, sw) or_return
			}
			append_str(body_dst, `</row>`) or_return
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
			xlsx_append_row_open(body_dst, row_num) or_return
			if plain_cells {
				for ci in 0 ..< ws.ncols {
					vn := row_at + 1 + tape.Node_Index(ci)
					if doc.nodes[vn].kind == .Null { continue }
					xlsx_append_node_cell_plain(body_dst, doc, ci, row_num, vn, scratch, dropped_date_tag) or_return
				}
			} else {
				for ci in 0 ..< ws.ncols {
					vn := row_at + 1 + tape.Node_Index(ci)
					if !has_facts && doc.nodes[vn].kind == .Null {
						continue
					}
					dcol, drow := sheet_cell_shift(sm, sheet_idx, ri, row_num, ci)
					xlsx_append_node_cell(body_dst, doc, ci, row_num, vn, sw, widths_ptr, scratch, f_scratch, c_scratch, comments, links, dropped_date_tag, allocator, dcol, drow) or_return
				}
			}
			append_str(body_dst, `</row>`) or_return
			row_num += 1
		}

	case .Objects:
		max_cols = len(ws.headers)
		if !no_header && len(ws.headers) > 0 {
			xlsx_append_row_open(body_dst, row_num) or_return
			for h, ci in ws.headers {
				if widths_ptr != nil { note_col_width(widths_ptr, ci, utf8.rune_count_in_string(h)) }
				xlsx_append_str_cell(body_dst, ci, row_num, h, sw) or_return
			}
			append_str(body_dst, `</row>`) or_return
			row_num += 1
		}
		col_map, cmerr := make_col_map(ws.headers[:], allocator)
		if cmerr != nil { return cmerr }
		defer delete(col_map)
		row_vals, rverr := make([]tape.Node_Index, len(ws.headers), allocator)
		if rverr != nil { return rverr }
		defer delete(row_vals, allocator)

		for row_at, ri in ws.rows {
			fill_object_row_vals(doc, row_at, col_map, row_vals, scratch, allocator) or_return

			xlsx_append_row_open(body_dst, row_num) or_return
			for ci in 0 ..< len(row_vals) {
				vn := row_vals[ci]
				if vn == tape.NO_NODE || (!has_facts && doc.nodes[vn].kind == .Null) {
					continue
				}
				if plain_cells {
					xlsx_append_node_cell_plain(body_dst, doc, ci, row_num, vn, scratch, dropped_date_tag) or_return
				} else {
					dcol, drow := sheet_cell_shift(sm, sheet_idx, ri, row_num, ci)
					xlsx_append_node_cell(body_dst, doc, ci, row_num, vn, sw, widths_ptr, scratch, f_scratch, c_scratch, comments, links, dropped_date_tag, allocator, dcol, drow) or_return
				}
			}
			append_str(body_dst, `</row>`) or_return
			row_num += 1
		}

	case .Arrays:
		for row_at, ri in ws.rows {
			xlsx_append_row_open(body_dst, row_num) or_return
			c, p, cerr := tape.children(r, row_at, allocator)
			if cerr != nil { return cerr }
			if p != .Found { return ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&c)
			ci := 0
			for {
				_, val_n, cp := tape.next_child(r, &c)
				if cp == .Missing { break }
				if cp != .Found { return ops_write.Refused{row_at, .Partial} }
				if has_facts || doc.nodes[val_n].kind != .Null {
					if plain_cells {
						xlsx_append_node_cell_plain(body_dst, doc, ci, row_num, val_n, scratch, dropped_date_tag) or_return
					} else {
						dcol, drow := sheet_cell_shift(sm, sheet_idx, ri, row_num, ci)
						xlsx_append_node_cell(body_dst, doc, ci, row_num, val_n, sw, widths_ptr, scratch, f_scratch, c_scratch, comments, links, dropped_date_tag, allocator, dcol, drow) or_return
					}
				}
				ci += 1
			}
			if ci > max_cols { max_cols = ci }
			append_str(body_dst, `</row>`) or_return
			row_num += 1
		}
	}

	if need_widths {
		append_str(dst, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
			`<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" ` +
			`xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">`) or_return
		if max_cols > 0 && row_num > 1 {
			ref_buf: [24]u8
			letters := col_index_to_letters(max_cols - 1, ref_buf[:8])
			k := len(letters)
			k += spell.put_i64(raw_data(ref_buf[k:]), i64(row_num - 1))
			append_str(dst, `<dimension ref="A1:`) or_return
			append(dst, ..ref_buf[:k]) or_return
			append_str(dst, `"/>`) or_return
		}
		if .Freeze_Header in flags && !no_header {
			append_str(dst, `<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>`) or_return
		}
		if len(col_widths) > 0 {
			append_str(dst, `<cols>`) or_return
			for w, ci in col_widths {
				eff := clamp(w + 2, 8, 60)
				append_str(dst, `<col min="`) or_return
				append_int(dst, ci + 1) or_return
				append_str(dst, `" max="`) or_return
				append_int(dst, ci + 1) or_return
				append_str(dst, `" width="`) or_return
				append_int(dst, eff) or_return
				append_str(dst, `" customWidth="1"/>`) or_return
			}
			append_str(dst, `</cols>`) or_return
		}
		append_str(dst, `<sheetData>`) or_return
		append(dst, ..data_buf[:]) or_return
	}

	append_str(dst, `</sheetData>`) or_return
	if .Auto_Filter in flags && !no_header && max_cols > 0 && row_num > 1 {
		ref_buf: [24]u8
		letters := col_index_to_letters(max_cols - 1, ref_buf[:8])
		k := len(letters)
		k += spell.put_i64(raw_data(ref_buf[k:]), i64(row_num - 1))
		append_str(dst, `<autoFilter ref="A1:`) or_return
		append(dst, ..ref_buf[:k]) or_return
		append_str(dst, `"/>`) or_return
	}
	if links != nil && len(links^) > 0 {
		append_str(dst, `<hyperlinks>`) or_return
		lid := 1
		for lk in links^ {
			ref_buf: [24]u8
			letters := col_index_to_letters(lk.col, ref_buf[:8])
			k := len(letters)
			k += spell.put_i64(raw_data(ref_buf[k:]), i64(lk.row))
			append_str(dst, `<hyperlink ref="`) or_return
			append(dst, ..ref_buf[:k]) or_return
			if len(lk.url) > 0 && lk.url[0] == '#' {
				append_str(dst, `" location="`) or_return
				xml_append_attr_escaped(dst, lk.url[1:]) or_return
				append_str(dst, `"/>`) or_return
			} else {
				append_str(dst, `" r:id="rIdL`) or_return
				append_int(dst, lid) or_return
				append_str(dst, `"/>`) or_return
				lid += 1
			}
		}
		append_str(dst, `</hyperlinks>`) or_return
	}
	append_str(dst, `</worksheet>`) or_return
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

@(private = "file", require_results)
xlsx_append_str_cell_inline :: proc(dst: ^[dynamic]u8, col, row: int, text: string) -> runtime.Allocator_Error {
	hdr: [32]u8
	k := xlsx_fmt_cell_prefix(&hdr, col, row)
	append(dst, ..hdr[:k]) or_return
	edge_ws := len(text) > 0 && (
		text[0] == ' ' || text[0] == '\t' || text[0] == '\n' || text[0] == '\r' ||
		text[len(text) - 1] == ' ' || text[len(text) - 1] == '\t' || text[len(text) - 1] == '\n' || text[len(text) - 1] == '\r')
	if edge_ws {
		append_str(dst, `" t="inlineStr"><is><t xml:space="preserve">`) or_return
		xml_append_escaped(dst, text) or_return
		return append_str(dst, `</t></is></c>`)
	}
	append_str(dst, `" t="inlineStr"><is><t>`) or_return
	t_gt := len(dst) - 1
	has_ctl_ws := xml_append_escaped_ws(dst, text) or_return
	if has_ctl_ws {
		ATTR :: ` xml:space="preserve"`
		old_len := len(dst)
		resize(dst, old_len + len(ATTR)) or_return
		copy(dst[t_gt + len(ATTR):], dst[t_gt:old_len])
		copy(dst[t_gt:t_gt + len(ATTR)], ATTR)
	}
	return append_str(dst, `</t></is></c>`)
}

@(private = "file", require_results)
xlsx_append_str_cell :: proc(dst: ^[dynamic]u8, col, row: int, text: string, sw: ^Xlsx_Shared_Writer = nil) -> runtime.Allocator_Error {
	if sw != nil && sw.active {
		hdr: [32]u8
		k := xlsx_fmt_cell_prefix(&hdr, col, row)
		append(dst, ..hdr[:k]) or_return
		idx := xlsx_shared_intern(sw, text) or_return
		append_str(dst, `" t="s"><v>`) or_return
		append_int(dst, idx) or_return
		return append_str(dst, `</v></c>`)
	}
	return xlsx_append_str_cell_inline(dst, col, row, text)
}

// Fast plain-cell emitter used when the document carries no facts and neither shared strings nor auto-width is active.
// Formats an ISO-8601 date/time string into an XLSX serial number and built-in style index
// (`1` date, `2` time, `3` datetime). Returns `ok = false` when out of Excel's valid range.
@(private = "file")
xlsx_format_write_date_serial :: #force_inline proc "contextless" (
	s: string,
	dk: tape.Date_Kind,
	nbuf: ^[48]u8,
) -> (style_idx: int, ntext: string, ok: bool) {
	serial, sok := excel_serial_from_iso(s, dk)
	if !sok {
		return 0, "", false
	}
	in_range := (serial >= 0 && serial < 1.0) if dk == .Local_Time else (serial >= 1.0 && serial < 2958466.0)
	if !in_range {
		return 0, "", false
	}
	style_idx = 3
	if dk == .Local_Date {
		style_idx = 1
	} else if dk == .Local_Time {
		style_idx = 2
	}
	if serial == f64(i64(serial)) {
		k := spell.put_i64(raw_data(nbuf[:]), i64(serial))
		return style_idx, string(nbuf[:k]), k > 0
	}
	if fs, fok := spell.float64_text(serial, nbuf[:]); fok && len(fs) > 0 {
		return style_idx, fs, true
	}
	return 0, "", false
}

@(private = "file", require_results)
xlsx_append_node_cell_plain :: proc(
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
		if dk := tape.date_kind(doc, node); dk != .None {
			nbuf: [48]u8
			if style_idx, ntext, ok := xlsx_format_write_date_serial(s, dk, &nbuf); ok {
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
			dropped_date_tag^ = true
		}
		xlsx_append_str_cell_inline(dst, col, row, s) or_return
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
	}
	return ops_write.Refused{node, .Not_A_Table}
}

@(private = "file", require_results)
xlsx_append_formula_elem :: proc(dst: ^[dynamic]u8, formula: string) -> runtime.Allocator_Error {
	body := formula[1:] if (len(formula) > 0 && formula[0] == '=') else formula
	if needs_xml_space_preserve(body) {
		append_str(dst, `<f xml:space="preserve">`) or_return
	} else {
		append_str(dst, `<f>`) or_return
	}
	xml_append_escaped(dst, body) or_return
	return append_str(dst, `</f>`)
}

@(private = "file", require_results)
xlsx_append_node_cell :: proc(
	dst: ^[dynamic]u8,
	doc: ^tape.Document,
	col, row: int,
	node: tape.Node_Index,
	sw: ^Xlsx_Shared_Writer,
	widths: ^[dynamic]int,
	scratch, f_scratch, c_scratch: ^[dynamic]u8,
	comments: ^[dynamic]Xlsx_Write_Comment,
	links: ^[dynamic]Xlsx_Write_Link,
	dropped_date_tag: ^bool,
	allocator: runtime.Allocator,
	dcol := 0,
	drow := 0,
) -> Write_Error {
	formula, comment, link: string
	has_f, has_c, has_l: bool
	shifted_f: [dynamic]u8
	defer delete(shifted_f)
	if len(doc.facts) > 0 {
		formula, comment, link, has_f, has_c, has_l = node_cell_facts(doc, node, f_scratch, c_scratch) or_return
		if has_f && (dcol != 0 || drow != 0) {
			shifted_f.allocator = allocator
			translate_shared_formula(formula, dcol, drow, &shifted_f) or_return
			formula = string(shifted_f[:])
		}
		if has_c && comments != nil {
			cp := strings.clone(comment, allocator) or_return
			if _, aerr := append(comments, Xlsx_Write_Comment{col = col, row = row, text = cp}); aerr != nil {
				delete(cp, allocator)
				return aerr
			}
		}
		if has_l && links != nil {
			lp := strings.clone(link, allocator) or_return
			if _, aerr := append(links, Xlsx_Write_Link{col = col, row = row, url = lp}); aerr != nil {
				delete(lp, allocator)
				return aerr
			}
		}
	}

	t := doc.nodes[node]
	#partial switch t.kind {
	case .String:
		s := decode_node_text_temp(doc, node, scratch) or_return
		if widths != nil { note_col_width(widths, col, utf8.rune_count_in_string(s)) }
		// Native dates spell as styled serials (styles `s=1` date, `s=2` time, `s=3` datetime);
		// a tagged text that is not a valid in-range ISO date/time falls back to a plain string cell.
		if dk := tape.date_kind(doc, node); dk != .None {
			nbuf: [48]u8
			if style_idx, ntext, ok := xlsx_format_write_date_serial(s, dk, &nbuf); ok {
				hdr: [32]u8
				hk := xlsx_fmt_cell_prefix(&hdr, col, row)
				append(dst, ..hdr[:hk]) or_return
				append_str(dst, `" s="`) or_return
				append_int(dst, style_idx) or_return
				append_str(dst, `">`) or_return
				if has_f { xlsx_append_formula_elem(dst, formula) or_return }
				append_str(dst, `<v>`) or_return
				append_str(dst, ntext) or_return
				append_str(dst, `</v></c>`) or_return
				return nil
			}
			dropped_date_tag^ = true
		}
		if has_f {
			hdr: [32]u8
			hk := xlsx_fmt_cell_prefix(&hdr, col, row)
			append(dst, ..hdr[:hk]) or_return
			append_str(dst, `" t="str">`) or_return
			xlsx_append_formula_elem(dst, formula) or_return
			append_str(dst, `<v>`) or_return
			xml_append_escaped(dst, s) or_return
			append_str(dst, `</v></c>`) or_return
			return nil
		}
		xlsx_append_str_cell(dst, col, row, s, sw) or_return
		return nil
	case .True, .False:
		if widths != nil { note_col_width(widths, col, 4 if t.kind == .True else 5) }
		if has_f {
			hdr: [32]u8
			hk := xlsx_fmt_cell_prefix(&hdr, col, row)
			append(dst, ..hdr[:hk]) or_return
			append_str(dst, `" t="b">`) or_return
			xlsx_append_formula_elem(dst, formula) or_return
			append_str(dst, `<v>1</v></c>` if t.kind == .True else `<v>0</v></c>`) or_return
			return nil
		}
		buf: [64]u8
		k := xlsx_fmt_cell_prefix((^[32]u8)(&buf[0]), col, row)
		tail := `" t="b"><v>1</v></c>` if t.kind == .True else `" t="b"><v>0</v></c>`
		copy(buf[k:], tail)
		append(dst, ..buf[:k + len(tail)]) or_return
		return nil
	case .Number:
		nbuf: [48]u8
		ntext := format_number_for_xml(doc, node, nbuf[:], scratch) or_return
		if widths != nil { note_col_width(widths, col, len(ntext)) }
		if !has_f {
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
		}
		hdr: [32]u8
		hk := xlsx_fmt_cell_prefix(&hdr, col, row)
		append(dst, ..hdr[:hk]) or_return
		append_str(dst, `">`) or_return
		xlsx_append_formula_elem(dst, formula) or_return
		append_str(dst, `<v>`) or_return
		append_str(dst, ntext) or_return
		append_str(dst, `</v></c>`) or_return
		return nil
	case .Null:
		if has_f {
			hdr: [32]u8
			hk := xlsx_fmt_cell_prefix(&hdr, col, row)
			append(dst, ..hdr[:hk]) or_return
			append_str(dst, `">`) or_return
			xlsx_append_formula_elem(dst, formula) or_return
			append_str(dst, `</c>`) or_return
		} else if has_c || has_l {
			hdr: [32]u8
			hk := xlsx_fmt_cell_prefix(&hdr, col, row)
			append(dst, ..hdr[:hk]) or_return
			append_str(dst, `"/>`) or_return
		}
		return nil
	case .Array, .Object:
		return ops_write.Refused{node, .No_Spelling}
	}
	return ops_write.Refused{node, .No_Spelling}
}
