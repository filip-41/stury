package sheet_tests

import "base:intrinsics"
import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:strings"
import "core:testing"
import "stury:formats/sheet"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:testkit"

@(private = "package")
Zip_Entry :: struct {
	name:            string,
	data:            []u8,
	deflate_entry:   bool,
	data_desc:       bool,
	mod_time:        u16,
	mod_date:        u16,
	ext_attrs:       u32,
	extra_tag:       u16,
	extra_val:       []u8,
	comment:         string,
	corrupt_crc:     bool,
	override_uncomp: u32,
	override_method: u16,
	truncate_comp:   int,
	lfh_flags:       u16,
	cd_flags:        u16,
}

@(private = "package")
Raw_Zip_Entry :: Zip_Entry

@(private = "package")
zip_put16 :: proc(buf: ^[dynamic]u8, v: u16) {
	b: [2]u8
	intrinsics.unaligned_store((^u16le)(&b[0]), u16le(v))
	append(buf, ..b[:])
}

@(private = "package")
zip_put32 :: proc(buf: ^[dynamic]u8, v: u32) {
	b: [4]u8
	intrinsics.unaligned_store((^u32le)(&b[0]), u32le(v))
	append(buf, ..b[:])
}

@(private = "package")
zip_put64 :: proc(buf: ^[dynamic]u8, v: u64) {
	b: [8]u8
	intrinsics.unaligned_store((^u64le)(&b[0]), u64le(v))
	append(buf, ..b[:])
}

@(private = "package")
zip_rd16 :: proc(b: []u8, off: int) -> u16 {
	return u16(intrinsics.unaligned_load((^u16le)(raw_data(b)[off:])))
}

@(private = "package")
zip_rd32 :: proc(b: []u8, off: int) -> u32 {
	return u32(intrinsics.unaligned_load((^u32le)(raw_data(b)[off:])))
}

// Unified raw ZIP builder supporting STORE/DEFLATE, ZIP64, data descriptors,
// custom timestamps/attrs/extra/comments, and adversarial/malformed overrides.
@(private = "package")
build_zip :: proc(
	entries: []Zip_Entry,
	force_zip64 := false,
	comment := "",
	allocator := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, allocator)
	Rec :: struct {
		name:      string,
		method:    u16,
		cd_flags:  u16,
		mod_time:  u16,
		mod_date:  u16,
		ext_attrs: u32,
		extra_tag: u16,
		extra_val: []u8,
		comment:   string,
		crc:       u32,
		comp_sz:   u64,
		uncomp_sz: u64,
		loc_off:   u64,
	}
	recs := make([dynamic]Rec, allocator)
	defer delete(recs)
	comp_tmp := make([dynamic]u8, allocator)
	defer delete(comp_tmp)
	extra_buf := make([dynamic]u8, allocator)
	defer delete(extra_buf)

	for e in entries {
		method := u16(0)
		body := e.data
		if e.deflate_entry {
			clear(&comp_tmp)
			_ = deflate.compress_raw_to_dynamic(&comp_tmp, e.data, allocator = allocator)
			method = 8
			body = comp_tmp[:]
		}
		if e.truncate_comp > 0 && e.truncate_comp < len(body) {
			body = body[:len(body) - e.truncate_comp]
		}
		if e.override_method != 0 {
			method = e.override_method
		}
		crc := hash.crc32(e.data)
		if e.corrupt_crc {
			crc ~= 0x0000_0001
		}
		uncomp := u64(e.override_uncomp) if e.override_uncomp != 0 else u64(len(e.data))
		comp_sz := u64(len(body))
		loc_off := u64(len(out))
		dd_flag := u16(0x0008) if e.data_desc else u16(0)
		lfh_flags := e.lfh_flags | dd_flag
		cd_flags := e.cd_flags | dd_flag

		clear(&extra_buf)
		if e.extra_tag != 0 {
			zip_put16(&extra_buf, e.extra_tag)
			zip_put16(&extra_buf, u16(len(e.extra_val)))
			append(&extra_buf, ..e.extra_val)
		}
		if force_zip64 && !e.data_desc {
			zip_put16(&extra_buf, 0x0001)
			zip_put16(&extra_buf, 16)
			zip_put64(&extra_buf, uncomp)
			zip_put64(&extra_buf, comp_sz)
		}

		zip_put32(&out, 0x04034b50)
		zip_put16(&out, 45 if force_zip64 else 20)
		zip_put16(&out, lfh_flags)
		zip_put16(&out, method)
		zip_put16(&out, e.mod_time)
		zip_put16(&out, e.mod_date)
		zip_put32(&out, 0 if e.data_desc else crc)
		if e.data_desc {
			zip_put32(&out, 0)
			zip_put32(&out, 0)
		} else if force_zip64 {
			zip_put32(&out, 0xFFFFFFFF)
			zip_put32(&out, 0xFFFFFFFF)
		} else {
			zip_put32(&out, u32(comp_sz))
			zip_put32(&out, u32(uncomp))
		}
		zip_put16(&out, u16(len(e.name)))
		zip_put16(&out, u16(len(extra_buf)))
		append(&out, ..transmute([]u8)e.name)
		append(&out, ..extra_buf[:])
		append(&out, ..body)

		if e.data_desc {
			zip_put32(&out, 0x08074b50)
			zip_put32(&out, crc)
			if force_zip64 {
				zip_put64(&out, comp_sz)
				zip_put64(&out, uncomp)
			} else {
				zip_put32(&out, u32(comp_sz))
				zip_put32(&out, u32(uncomp))
			}
		}

		append(&recs, Rec{
			name      = e.name,
			method    = method,
			cd_flags  = cd_flags,
			mod_time  = e.mod_time,
			mod_date  = e.mod_date,
			ext_attrs = e.ext_attrs,
			extra_tag = e.extra_tag,
			extra_val = e.extra_val,
			comment   = e.comment,
			crc       = crc,
			comp_sz   = comp_sz,
			uncomp_sz = uncomp,
			loc_off   = loc_off,
		})
	}

	cd_start := u64(len(out))
	for r in recs {
		clear(&extra_buf)
		if r.extra_tag != 0 {
			zip_put16(&extra_buf, r.extra_tag)
			zip_put16(&extra_buf, u16(len(r.extra_val)))
			append(&extra_buf, ..r.extra_val)
		}
		if force_zip64 {
			zip_put16(&extra_buf, 0x0001)
			zip_put16(&extra_buf, 24)
			zip_put64(&extra_buf, r.uncomp_sz)
			zip_put64(&extra_buf, r.comp_sz)
			zip_put64(&extra_buf, r.loc_off)
		}
		zip_put32(&out, 0x02014b50)
		zip_put16(&out, 45 if force_zip64 else 20)
		zip_put16(&out, 45 if force_zip64 else 20)
		zip_put16(&out, r.cd_flags)
		zip_put16(&out, r.method)
		zip_put16(&out, r.mod_time)
		zip_put16(&out, r.mod_date)
		zip_put32(&out, r.crc)
		zip_put32(&out, 0xFFFFFFFF if force_zip64 else u32(r.comp_sz))
		zip_put32(&out, 0xFFFFFFFF if force_zip64 else u32(r.uncomp_sz))
		zip_put16(&out, u16(len(r.name)))
		zip_put16(&out, u16(len(extra_buf)))
		zip_put16(&out, u16(len(r.comment)))
		zip_put16(&out, 0)
		zip_put16(&out, 0)
		zip_put32(&out, r.ext_attrs)
		zip_put32(&out, 0xFFFFFFFF if force_zip64 else u32(r.loc_off))
		append(&out, ..transmute([]u8)r.name)
		append(&out, ..extra_buf[:])
		append(&out, ..transmute([]u8)r.comment)
	}
	cd_size := u64(len(out)) - cd_start

	if force_zip64 {
		eocd64_off := u64(len(out))
		zip_put32(&out, 0x06064b50)
		zip_put64(&out, 44)
		zip_put16(&out, 45)
		zip_put16(&out, 45)
		zip_put32(&out, 0)
		zip_put32(&out, 0)
		zip_put64(&out, u64(len(recs)))
		zip_put64(&out, u64(len(recs)))
		zip_put64(&out, cd_size)
		zip_put64(&out, cd_start)

		zip_put32(&out, 0x07064b50)
		zip_put32(&out, 0)
		zip_put64(&out, eocd64_off)
		zip_put32(&out, 1)
	}

	zip_put32(&out, 0x06054b50)
	zip_put16(&out, 0)
	zip_put16(&out, 0)
	zip_put16(&out, 0xFFFF if force_zip64 else u16(len(recs)))
	zip_put16(&out, 0xFFFF if force_zip64 else u16(len(recs)))
	zip_put32(&out, 0xFFFFFFFF if force_zip64 else u32(cd_size))
	zip_put32(&out, 0xFFFFFFFF if force_zip64 else u32(cd_start))
	zip_put16(&out, u16(len(comment)))
	if len(comment) > 0 {
		append(&out, ..transmute([]u8)comment)
	}
	return out[:]
}

@(private = "package")
build_raw_zip :: proc(entries: []Zip_Entry, comment := "", allocator := context.allocator) -> []u8 {
	return build_zip(entries, false, comment, allocator)
}

@(private = "package")
Xlsx_Test_Sheet :: struct {
	name:   string,
	xml:    string,
	state:  string, // "", "hidden", "veryHidden"
	target: string, // optional rel Target override (default: `worksheets/sheetN.xml`)
}

@(private = "package")
make_xlsx_book :: proc(
	sheets: []Xlsx_Test_Sheet,
	styles_xml := "",
	ss_xml := "",
	date_1904 := false,
	comment := "",
	deflate_entries := true,
	wb_extra := "",
	extra_ct := "",
	extra_rels := "",
	extra_entries: []Zip_Entry = nil,
	allocator := context.allocator,
) -> []u8 {
	ct := strings.builder_make(allocator)
	defer strings.builder_destroy(&ct)
	strings.write_string(&ct, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>`)
	wb := strings.builder_make(allocator)
	defer strings.builder_destroy(&wb)
	strings.write_string(&wb, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">`)
	if date_1904 {
		strings.write_string(&wb, `<workbookPr date1904="1"/>`)
	}
	strings.write_string(&wb, `<sheets>`)
	rels := strings.builder_make(allocator)
	defer strings.builder_destroy(&rels)
	strings.write_string(&rels, `<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">`)

	entries := make([dynamic]Zip_Entry, allocator)
	defer delete(entries)
	ws_names := make([dynamic]string, allocator)
	defer {
		for n in ws_names { delete(n, allocator) }
		delete(ws_names)
	}
	for sh, i in sheets {
		idx := i + 1
		nm := sh.name if len(sh.name) > 0 else "S"
		if len(sh.state) > 0 {
			fmt.sbprintf(&wb, `<sheet name="%s" sheetId="%d" state="%s" r:id="rId%d"/>`, nm, idx, sh.state, idx)
		} else {
			fmt.sbprintf(&wb, `<sheet name="%s" sheetId="%d" r:id="rId%d"/>`, nm, idx, idx)
		}
		if len(sh.target) > 0 {
			fmt.sbprintf(&rels, `<Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="%s"/>`, idx, sh.target)
		} else {
			fmt.sbprintf(&rels, `<Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet%d.xml"/>`, idx, idx)
		}
		fmt.sbprintf(&ct, `<Override PartName="/xl/worksheets/sheet%d.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`, idx)
		append(&ws_names, fmt.aprintf("xl/worksheets/sheet%d.xml", idx, allocator = allocator))
	}
	strings.write_string(&wb, `</sheets>`)
	if len(wb_extra) > 0 {
		strings.write_string(&wb, wb_extra)
	}
	strings.write_string(&wb, `</workbook>`)

	next_rel := len(sheets) + 1
	if len(styles_xml) > 0 {
		fmt.sbprintf(&rels, `<Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>`, next_rel)
		strings.write_string(&ct, `<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>`)
		next_rel += 1
	}
	if len(ss_xml) > 0 {
		fmt.sbprintf(&rels, `<Relationship Id="rId%d" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>`, next_rel)
		strings.write_string(&ct, `<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>`)
	}
	if len(extra_rels) > 0 {
		strings.write_string(&rels, extra_rels)
	}
	strings.write_string(&rels, `</Relationships>`)
	if len(extra_ct) > 0 {
		strings.write_string(&ct, extra_ct)
	}
	strings.write_string(&ct, `</Types>`)

	append(&entries, Zip_Entry{name = "[Content_Types].xml", data = transmute([]u8)strings.to_string(ct), deflate_entry = deflate_entries})
	append(&entries, Zip_Entry{name = "xl/workbook.xml", data = transmute([]u8)strings.to_string(wb), deflate_entry = deflate_entries})
	append(&entries, Zip_Entry{name = "xl/_rels/workbook.xml.rels", data = transmute([]u8)strings.to_string(rels), deflate_entry = deflate_entries})
	if len(styles_xml) > 0 {
		append(&entries, Zip_Entry{name = "xl/styles.xml", data = transmute([]u8)styles_xml, deflate_entry = deflate_entries})
	}
	if len(ss_xml) > 0 {
		append(&entries, Zip_Entry{name = "xl/sharedStrings.xml", data = transmute([]u8)ss_xml, deflate_entry = deflate_entries})
	}
	for sh, i in sheets {
		append(&entries, Zip_Entry{name = ws_names[i], data = transmute([]u8)sh.xml, deflate_entry = deflate_entries})
	}
	for ex in extra_entries {
		append(&entries, ex)
	}
	return build_zip(entries[:], false, comment, allocator)
}

@(private = "package")
make_xlsx_raw :: proc(ws_xml: []u8, ss_xml: []u8 = nil, comment := "", allocator := context.allocator) -> []u8 {
	return make_xlsx_book({{xml = string(ws_xml)}}, ss_xml = string(ss_xml), comment = comment, deflate_entries = false, allocator = allocator)
}

@(private = "package")
make_minimal_xlsx :: proc(
	ws: string,
	styles := "",
	sst := "",
	wb_extra := "",
	extra_entries: []Zip_Entry = nil,
	name := "Sheet1",
	allocator := context.allocator,
) -> []u8 {
	return make_xlsx_book(
		{{name = name, xml = ws}},
		styles_xml = styles,
		ss_xml = sst,
		wb_extra = wb_extra,
		extra_entries = extra_entries,
		allocator = allocator,
	)
}

@(private = "package")
ODS_MIMETYPE :: `application/vnd.oasis.opendocument.spreadsheet`

@(private = "package")
ODS_MANIFEST :: `<?xml version="1.0" encoding="UTF-8"?>` +
	`<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2">` +
	`<manifest:file-entry manifest:full-path="/" manifest:media-type="application/vnd.oasis.opendocument.spreadsheet"/>` +
	`<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>` +
	`</manifest:manifest>`

@(private = "package")
make_ods_raw :: proc(
	content_xml: []u8,
	comment := "",
	with_manifest := false,
	extra_entries: []Zip_Entry = nil,
	allocator := context.allocator,
) -> []u8 {
	mt := ODS_MIMETYPE
	mf := ODS_MANIFEST
	entries := make([dynamic]Zip_Entry, allocator)
	defer delete(entries)
	append(&entries, Zip_Entry{name = "mimetype", data = transmute([]u8)mt})
	append(&entries, Zip_Entry{name = "content.xml", data = content_xml, deflate_entry = true})
	if with_manifest {
		append(&entries, Zip_Entry{name = "META-INF/manifest.xml", data = transmute([]u8)mf, deflate_entry = true})
	}
	for ex in extra_entries {
		append(&entries, ex)
	}
	return build_zip(entries[:], false, comment, allocator)
}

@(private = "package")
make_ods_book :: proc(
	tables_xml: string,
	auto_styles := "",
	extra_ns := "",
	with_manifest := false,
	extra_entries: []Zip_Entry = nil,
	allocator := context.allocator,
) -> []u8 {
	sb := strings.builder_make(allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?><office:document-content xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:number="urn:oasis:names:tc:opendocument:xmlns:datastyle:1.0"`)
	if len(extra_ns) > 0 {
		strings.write_byte(&sb, ' ')
		strings.write_string(&sb, extra_ns)
	}
	strings.write_byte(&sb, '>')
	if len(auto_styles) > 0 {
		strings.write_string(&sb, `<office:automatic-styles>`)
		strings.write_string(&sb, auto_styles)
		strings.write_string(&sb, `</office:automatic-styles>`)
	}
	strings.write_string(&sb, `<office:body><office:spreadsheet>`)
	strings.write_string(&sb, tables_xml)
	strings.write_string(&sb, `</office:spreadsheet></office:body></office:document-content>`)
	return make_ods_raw(transmute([]u8)strings.to_string(sb), "", with_manifest, extra_entries, allocator)
}

// Raw ZIP entry inspector (compressed bytes, CRC32, flags, timestamps, attrs, extra, comment).
@(private = "package")
Raw_Parsed_Entry :: struct {
	name:           string,
	method:         u16,
	flags:          u16,
	lfh_flags:      u16,
	mod_time:       u16,
	mod_date:       u16,
	crc32:          u32,
	ext_attrs:      u32,
	raw_comp_bytes: []u8,
	uncomp_size:    u64,
	lfh_extra:      []u8,
	cd_extra:       []u8,
	comment:        string,
}

@(private = "package")
parse_zip_entries_raw :: proc(src: []u8, allocator := context.allocator) -> map[string]Raw_Parsed_Entry {
	res := make(map[string]Raw_Parsed_Entry, 16, allocator)
	eocd := -1
	for p := len(src) - 22; p >= 0; p -= 1 {
		if zip_rd32(src, p) == 0x06054b50 && int(zip_rd16(src, p + 20)) == len(src) - p - 22 {
			eocd = p
			break
		}
	}
	if eocd < 0 { return res }
	n_entries := int(zip_rd16(src, eocd + 10))
	cd_pos := int(zip_rd32(src, eocd + 16))
	for _ in 0 ..< n_entries {
		flags := zip_rd16(src, cd_pos + 8)
		method := zip_rd16(src, cd_pos + 10)
		mod_time := zip_rd16(src, cd_pos + 12)
		mod_date := zip_rd16(src, cd_pos + 14)
		crc := zip_rd32(src, cd_pos + 16)
		comp_sz := int(zip_rd32(src, cd_pos + 20))
		uncomp_sz := u64(zip_rd32(src, cd_pos + 24))
		nlen := int(zip_rd16(src, cd_pos + 28))
		elen := int(zip_rd16(src, cd_pos + 30))
		clen := int(zip_rd16(src, cd_pos + 32))
		ext_attrs := zip_rd32(src, cd_pos + 38)
		loff := int(zip_rd32(src, cd_pos + 42))

		name := string(src[cd_pos + 46:][:nlen])
		cd_extra := src[cd_pos + 46 + nlen:][:elen]
		comment := string(src[cd_pos + 46 + nlen + elen:][:clen])

		lfh_flags := zip_rd16(src, loff + 6)
		lfh_nlen := int(zip_rd16(src, loff + 26))
		lfh_elen := int(zip_rd16(src, loff + 28))
		lfh_extra := src[loff + 30 + lfh_nlen:][:lfh_elen]
		data_off := loff + 30 + lfh_nlen + lfh_elen
		raw_comp := src[data_off:][:comp_sz]

		res[name] = Raw_Parsed_Entry{
			name           = name,
			method         = method,
			flags          = flags,
			lfh_flags      = lfh_flags,
			mod_time       = mod_time,
			mod_date       = mod_date,
			crc32          = crc,
			ext_attrs      = ext_attrs,
			raw_comp_bytes = raw_comp,
			uncomp_size    = uncomp_sz,
			lfh_extra      = lfh_extra,
			cd_extra       = cd_extra,
			comment        = comment,
		}
		cd_pos += 46 + nlen + elen + clen
	}
	return res
}

@(private = "package")
inflate_raw_entry :: proc(e: Raw_Parsed_Entry, allocator := context.allocator) -> []u8 {
	if e.method == 0 {
		out := make([]u8, len(e.raw_comp_bytes), allocator)
		copy(out, e.raw_comp_bytes)
		return out
	}
	buf := make([dynamic]u8, allocator)
	inp := e.raw_comp_bytes
	zctx := compress.init_context_from_slice(&inp, output = &buf)
	_ = deflate.decompress_raw_from_context(&zctx, expected_output_size = int(e.uncomp_size), allocator = allocator)
	return buf[:]
}

@(private = "package")
zip_entry_xml :: proc(t: ^testing.T, zip_bytes: []u8, name: string, allocator := context.allocator, loc := #caller_location) -> string {
	entries := parse_zip_entries_raw(zip_bytes, allocator)
	defer delete(entries)
	e, ok := entries[name]
	if !testing.expectf(t, ok, "missing zip entry %q", name, loc = loc) {
		return ""
	}
	return string(inflate_raw_entry(e, allocator))
}

// Edit harness wiring for sheet formats (.Xlsx / .Ods) with optional build options.
@(private = "package")
Sheet_Edit_Ctx :: struct {
	spec: sheet.Spec,
	opts: sheet.Options,
}

@(private = "package")
sheet_ops :: proc(ctx: ^Sheet_Edit_Ctx) -> testkit.Edit_Ops {
	return {
		ctx = ctx,
		build = proc(c: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			sc := (^Sheet_Edit_Ctx)(c)
			return sheet.build(src, sc.spec, sc.opts, a)
		},
		commit = proc(c: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			sc := (^Sheet_Edit_Ctx)(c)
			return sheet.commit(ov, sc.spec, opts, a)
		},
		commit_document = proc(c: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			sc := (^Sheet_Edit_Ctx)(c)
			return sheet.commit_document(ov, sc.spec, opts, a)
		},
	}
}

@(private = "package")
xlsx_ops :: proc() -> testkit.Edit_Ops {
	return {
		build = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return sheet.build(src, .Xlsx, {}, a)
		},
		commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return sheet.commit(ov, .Xlsx, opts, a)
		},
		commit_document = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return sheet.commit_document(ov, .Xlsx, opts, a)
		},
	}
}

@(private = "package")
ods_ops :: proc() -> testkit.Edit_Ops {
	return {
		build = proc(_: rawptr, src: []u8, a: runtime.Allocator) -> (tape.Document, tape.Error) {
			return sheet.build(src, .Ods, {}, a)
		},
		commit = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (edit.Commit_Result, edit.Error) {
			return sheet.commit(ov, .Ods, opts, a)
		},
		commit_document = proc(_: rawptr, ov: ^edit.Overlay, opts: edit.Options, a: runtime.Allocator) -> (tape.Document, edit.Commit_Result, edit.Error) {
			return sheet.commit_document(ov, .Ods, opts, a)
		},
	}
}

@(private = "package")
sheet_row_handle :: proc(ov: ^edit.Overlay, doc: ^tape.Document, row: int) -> edit.Handle {
	n, _ := tape.element(tape.Reader{doc = doc}, tape.ROOT, row)
	h, _ := edit.handle_for_base(ov, n)
	return h
}

@(private = "package")
sheet_cell_handle :: proc(ov: ^edit.Overlay, doc: ^tape.Document, row: int, col: string) -> edit.Handle {
	r := tape.Reader{doc = doc}
	rn, _ := tape.element(r, tape.ROOT, row)
	cn, _ := tape.member(r, rn, col)
	h, _ := edit.handle_for_base(ov, cn)
	return h
}
