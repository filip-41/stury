package fuzz_sheet

import "base:runtime"
import "core:c"
import "core:hash"
import "core:mem"
import "core:sync"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:formats/json"
import "stury:formats/sheet"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/ops/write"

// Engine-free harness: XLSX and ODS workbooks — raw ZIP bytes, container-aware valid-ZIP
// OOXML/ODF XML fuzzer, tabular JSON -> workbook write round-trip + value-diff,
// streaming `sheet.records_open` (`xlsx_stream.odin`), and surgical `sheet.commit` (`xlsx_patch`/`ods_patch`).

@(export)
stury_fuzz_sheet :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "sheet", run_sheet)
}

@(private = "file")
Zip_LFH :: struct #packed {
	sig:      u32le,
	ver:      u16le,
	flags:    u16le,
	method:   u16le,
	mtime:    u16le,
	mdate:    u16le,
	crc:      u32le,
	csize:    u32le,
	usize:    u32le,
	nlen:     u16le,
	elen:     u16le,
}

@(private = "file")
Zip_CDH :: struct #packed {
	sig:      u32le,
	ver_made: u16le,
	ver_need: u16le,
	flags:    u16le,
	method:   u16le,
	mtime:    u16le,
	mdate:    u16le,
	crc:      u32le,
	csize:    u32le,
	usize:    u32le,
	nlen:     u16le,
	elen:     u16le,
	clen:     u16le,
	disk:     u16le,
	iattr:    u16le,
	eattr:    u32le,
	off:      u32le,
}

@(private = "file")
Zip_EOCD :: struct #packed {
	sig:       u32le,
	disk:      u16le,
	cd_disk:   u16le,
	disk_ents: u16le,
	tot_ents:  u16le,
	cd_size:   u32le,
	cd_off:    u32le,
	clen:      u16le,
}

@(private = "file")
Zip_Seed_Entry :: struct {
	name:      string,
	data:      []u8,
	known_crc: u32,
	has_crc:   bool,
}

@(private = "file")
CT_XML :: `<?xml version="1.0" encoding="UTF-8"?>` +
	`<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">` +
	`<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>` +
	`<Default Extension="xml" ContentType="application/xml"/>` +
	`<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>` +
	`<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>` +
	`<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>` +
	`<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>` +
	`</Types>`

@(private = "file")
ROOT_RELS :: `<?xml version="1.0" encoding="UTF-8"?>` +
	`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
	`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>` +
	`</Relationships>`

@(private = "file")
WB_XML :: `<?xml version="1.0" encoding="UTF-8"?>` +
	`<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" ` +
	`xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">` +
	`<sheets><sheet name="S1" sheetId="1" r:id="rId1"/></sheets></workbook>`

@(private = "file")
WB_RELS :: `<?xml version="1.0" encoding="UTF-8"?>` +
	`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
	`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>` +
	`<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>` +
	`<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>` +
	`</Relationships>`

@(private = "file")
ODS_MIME :: "application/vnd.oasis.opendocument.spreadsheet"

@(private = "file")
g_crc_once: sync.Once
@(private = "file")
g_static_crcs: [5]u32

@(private = "file")
init_static_crcs :: proc() {
	g_static_crcs[0] = hash.crc32(transmute([]u8)string(CT_XML))
	g_static_crcs[1] = hash.crc32(transmute([]u8)string(ROOT_RELS))
	g_static_crcs[2] = hash.crc32(transmute([]u8)string(WB_XML))
	g_static_crcs[3] = hash.crc32(transmute([]u8)string(WB_RELS))
	g_static_crcs[4] = hash.crc32(transmute([]u8)string(ODS_MIME))
}

@(private = "file")
pack_store_zip :: proc(entries: []Zip_Seed_Entry, alloc: runtime.Allocator) -> (archive: []u8, ok: bool) {
	if len(entries) > 8 {
		return nil, false
	}
	out, oerr := make([dynamic]u8, 0, 4096, alloc)
	if oerr != nil {
		return nil, false
	}
	defer if !ok {
		delete(out)
	}
	offsets: [8]u32
	crcs: [8]u32

	for e, i in entries {
		offsets[i] = u32(len(out))
		crcs[i] = e.known_crc if e.has_crc else hash.crc32(e.data)
		lfh := Zip_LFH{
			sig   = 0x04034b50,
			ver   = 20,
			crc   = u32le(crcs[i]),
			csize = u32le(len(e.data)),
			usize = u32le(len(e.data)),
			nlen  = u16le(len(e.name)),
		}
		if _, err := append(&out, ..mem.any_to_bytes(lfh)); err != nil { return nil, false }
		if _, err := append(&out, ..transmute([]u8)e.name); err != nil { return nil, false }
		if _, err := append(&out, ..e.data); err != nil { return nil, false }
	}

	cd_off := u32(len(out))
	for e, i in entries {
		cdh := Zip_CDH{
			sig      = 0x02014b50,
			ver_made = 20,
			ver_need = 20,
			crc      = u32le(crcs[i]),
			csize    = u32le(len(e.data)),
			usize    = u32le(len(e.data)),
			nlen     = u16le(len(e.name)),
			off      = u32le(offsets[i]),
		}
		if _, err := append(&out, ..mem.any_to_bytes(cdh)); err != nil { return nil, false }
		if _, err := append(&out, ..transmute([]u8)e.name); err != nil { return nil, false }
	}
	eocd := Zip_EOCD{
		sig       = 0x06054b50,
		disk_ents = u16le(len(entries)),
		tot_ents  = u16le(len(entries)),
		cd_size   = u32le(u32(len(out)) - cd_off),
		cd_off    = u32le(cd_off),
	}
	if _, err := append(&out, ..mem.any_to_bytes(eocd)); err != nil { return nil, false }
	return out[:], true
}

// Exercises surgical XLSX/ODS patching (`xlsx_patch.odin` / `ods_patch.odin`) and `sheet.records_open` (`xlsx_stream.odin`).
@(private = "file")
exercise_sheet_patch_and_stream :: proc(
	src: []u8,
	doc: ^tape.Document,
	spec: sheet.Spec,
	opts: tape.Options,
	flags: u8,
	sopts: tape.Sheet_Options,
	alloc: runtime.Allocator,
) {
	// 1. Streaming records (`xlsx_stream.odin` / ODS streaming).
	if !sopts.all_sheets && (flags & 0x20) == 0 {
		rec := sheet.records_open(src, .Elements, spec, opts)
		defer tape.destroy_records(&rec)
		out_r: [8]tape.Record
		out_d: [8]tape.Document
		for batches := 0; batches < 8; batches += 1 {
			if sheet.records_scan(&rec, nil, out_r[:], out_d[:], {}, alloc) == 0 {
				break
			}
		}
	}

	// 2. Surgical workbook overlay patch (`sheet.commit` for both `.Xlsx` and `.Ods`).
	paths := make([dynamic]chk.Harvested_Path, 0, 8, alloc)
	defer delete(paths)
	keys_buf := make([dynamic]string, 0, 8, alloc)
	defer {
		for k in keys_buf { delete(k, alloc) }
		delete(keys_buf)
	}
	chk.harvest_paths(doc, &paths, &keys_buf, alloc, include_root = false, max_keys = 6)
	if len(paths) == 0 {
		return
	}
	ov: edit.Overlay
	if edit.init(&ov, doc, alloc) != nil {
		return
	}
	defer edit.destroy(&ov)

	p := paths[int(flags) % len(paths)]
	steps := p.steps[:p.len]
	switch (flags >> 3) & 0x03 {
	case 0: _, _ = edit.set_path(&ov, steps, edit.val_int(i64(i8(flags))))
	case 1: _, _ = edit.set_path(&ov, steps, edit.val_string("patched<&>"))
	case 2: _, _ = edit.set_path(&ov, steps, edit.val_bool((flags & 1) != 0))
	case 3: _ = edit.del_path(&ov, steps)
	}

	eopts := edit.Options{overwrite_formulas = (flags & 0x40) != 0}
	res, cerr := sheet.commit(&ov, spec, eopts, alloc)
	if cerr != nil {
		return
	}
	defer edit.destroy_commit_result(&res)
	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, format = sopts, scratch = alloc}
	if rv := sheet.validate(res.bytes, spec, reopts, alloc); fc.is_syntax_err(rv) {
		fc.fuzz_abort("sheet.commit(%v): patched workbook failed validate: %v", spec, rv)
	}
	if pdoc, perr := sheet.build(res.bytes, spec, reopts, alloc); perr == nil {
		tape.destroy(&pdoc)
	} else if fc.is_syntax_err(perr) {
		fc.fuzz_abort("sheet.commit(%v): patched workbook failed build: %v", spec, perr)
	}
}

@(private = "file")
check_sheet_archive :: proc(src: []u8, spec: sheet.Spec, opts: tape.Options, flags: u8, sopts: tape.Sheet_Options, alloc: runtime.Allocator) {
	verr := sheet.validate(src, spec, opts, alloc)
	if verr == nil || (flags & 0x10) != 0 {
		if info, ierr := sheet.inspect(src, spec, opts, alloc); ierr == nil {
			sheet.workbook_info_destroy(&info)
		}
	}
	doc, berr := sheet.build(src, spec, opts, alloc)
	defer if berr == nil {
		tape.destroy(&doc)
	}
	if fc.syntax_mismatch(verr, berr) {
		fc.fuzz_abort("sheet(%v): validate=%v vs build=%v parity mismatch", spec, verr, berr)
	}
	if berr != nil {
		return
	}

	exercise_sheet_patch_and_stream(src, &doc, spec, opts, flags, sopts, alloc)

	wopts := write.Options{
		format = tape.Sheet_Options{
			no_header = sopts.no_header,
			flags     = {.Shared_Strings, .Freeze_Header, .Auto_Filter, .Auto_Width} if (flags & 0x08) != 0 else {},
		},
	}
	if out, _, werr := sheet.write(&doc, spec, wopts, alloc); werr == nil {
		defer delete(out, alloc)
		reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, format = tape.Sheet_Options{no_header = sopts.no_header}, scratch = alloc}
		if rv := sheet.validate(out, spec, reopts, alloc); fc.is_syntax_err(rv) {
			fc.fuzz_abort("sheet(%v): written workbook failed validate: %v", spec, rv)
		}
	}
}

@(private = "file")
run_sheet :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	sync.once_do(&g_crc_once, init_static_crcs)
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	sflags_raw, _ := fc.cursor_u8(cur)
	spec := sheet.Spec.Ods if (flags & 0x04) != 0 else sheet.Spec.Xlsx
	mode := flags & 0x03

	sflags := tape.Sheet_Flags{}
	if (sflags_raw & 0x01) != 0 { sflags += {.Skip_Hidden_Sheets} }
	if (sflags_raw & 0x02) != 0 { sflags += {.Skip_Hidden_Rows} }
	if (sflags_raw & 0x04) != 0 { sflags += {.Skip_Hidden_Cols} }
	if (sflags_raw & 0x08) != 0 { sflags += {.Fill_Merged} }

	sopts := tape.Sheet_Options{
		header_row = u16((sflags_raw >> 4) & 0x03),
		no_header  = (sflags_raw & 0x40) != 0,
		all_sheets = (sflags_raw & 0x80) != 0,
		flags      = sflags,
	}
	opts := tape.Options{budget = fc.fuzz_budget(flags), format = sopts, scratch = alloc}

	switch mode {
	case 0:
		src := fc.cursor_rest(cur)
		if len(src) > 65536 {
			return
		}
		check_sheet_archive(src, spec, opts, flags, sopts, alloc)

	case 1:
		xml1, xml2, xml3 := fc.cursor_split_3(cur)
		if len(xml1) > 16384 || len(xml2) > 16384 || len(xml3) > 16384 {
			return
		}
		archive: []u8
		ok: bool
		if spec == .Xlsx {
			entries := [7]Zip_Seed_Entry{
				{"[Content_Types].xml", transmute([]u8)string(CT_XML), g_static_crcs[0], true},
				{"_rels/.rels", transmute([]u8)string(ROOT_RELS), g_static_crcs[1], true},
				{"xl/workbook.xml", transmute([]u8)string(WB_XML), g_static_crcs[2], true},
				{"xl/_rels/workbook.xml.rels", transmute([]u8)string(WB_RELS), g_static_crcs[3], true},
				{"xl/worksheets/sheet1.xml", xml1, 0, false},
				{"xl/styles.xml", xml2, 0, false},
				{"xl/sharedStrings.xml", xml3, 0, false},
			}
			archive, ok = pack_store_zip(entries[:], alloc)
		} else {
			entries := [4]Zip_Seed_Entry{
				{"mimetype", transmute([]u8)string(ODS_MIME), g_static_crcs[4], true},
				{"content.xml", xml1, 0, false},
				{"styles.xml", xml2, 0, false},
				{"meta.xml", xml3, 0, false},
			}
			archive, ok = pack_store_zip(entries[:], alloc)
		}
		if !ok {
			return
		}
		defer delete(archive, alloc)
		check_sheet_archive(archive, spec, opts, flags, sopts, alloc)

	case 2, 3:
		src := fc.cursor_rest(cur)
		if len(src) > 32768 {
			return
		}
		jopts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
		jdoc, jerr := json.build(src, .Json, jopts, alloc)
		if jerr != nil {
			return
		}
		defer tape.destroy(&jdoc)

		wflags := tape.Sheet_Flags{}
		if (flags & 0x08) != 0 { wflags += {.Shared_Strings} }
		if (flags & 0x10) != 0 { wflags += {.Freeze_Header, .Auto_Filter, .Auto_Width} }
		wopts := write.Options{
			format = tape.Sheet_Options{
				no_header = sopts.no_header,
				flags     = wflags,
			},
		}
		out, _, werr := sheet.write(&jdoc, spec, wopts, alloc)
		if werr != nil {
			return
		}
		defer delete(out, alloc)

		re_sopts := tape.Sheet_Options{no_header = sopts.no_header}
		reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, format = re_sopts, scratch = alloc}
		if rv := sheet.validate(out, spec, reopts, alloc); fc.is_syntax_err(rv) {
			fc.fuzz_abort("sheet(%v): encoded workbook failed validate: %v", spec, rv)
		}
		sdoc, serr := sheet.build(out, spec, reopts, alloc)
		if serr != nil {
			if fc.is_syntax_err(serr) {
				fc.fuzz_abort("sheet(%v): encoded workbook failed build: %v", spec, serr)
			}
			return
		}
		defer tape.destroy(&sdoc)

		// Exercise streaming records + surgical patcher directly on the generated valid workbook!
		exercise_sheet_patch_and_stream(out, &sdoc, spec, reopts, flags, re_sopts, alloc)

		// Round-trip write -> build semantic value-diff oracle (catches silent cell corruption).
		if out2, _, werr2 := sheet.write(&sdoc, spec, wopts, alloc); werr2 == nil {
			defer delete(out2, alloc)
			if sdoc2, serr2 := sheet.build(out2, spec, reopts, alloc); serr2 == nil {
				defer tape.destroy(&sdoc2)
				chk.check_roundtrip_diff(&sdoc, &sdoc2, "sheet roundtrip", alloc)
			} else if fc.is_syntax_err(serr2) {
				fc.fuzz_abort("sheet(%v): re-written workbook failed build: %v", spec, serr2)
			}
		}
	}
}
