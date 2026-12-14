package wasm_sheet_probe

import "stury:formats/sheet"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
Row :: struct {
	id:   i64    `sheet:"id"`,
	name: string `sheet:"name"`,
	ok:   bool   `sheet:"ok"`,
}

// Freestanding WebAssembly runtime probe exercising `sheet` (XLSX and ODS) across
// `marshal`, `detect`, `validate`, `build`, `find`, `scan`, `records_scan`, `unmarshal`,
// and surgical `commit`.
// Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	if rc := check_spec_roundtrip(.Xlsx, 10); rc != 0 { return rc }
	wu.reset()
	if rc := check_spec_roundtrip(.Ods, 20); rc != 0 { return rc }
	wu.reset()
	if rc := check_sheet_scan_and_records(); rc != 0 { return rc }
	wu.reset()
	if rc := check_spec_surgical_commit(.Xlsx, 50); rc != 0 { return rc }
	wu.reset()
	return check_spec_surgical_commit(.Ods, 60)
}

@(private = "file")
check_spec_roundtrip :: proc(spec: sheet.Spec, base_rc: i32) -> i32 {
	rows := [2]Row{{id = 100, name = "prague", ok = true}, {id = 200, name = "oslo", ok = false}}
	s := rows[:]
	bin, merr := sheet.marshal(&s, spec)
	if merr != nil { return base_rc + 0 }
	defer delete(bin)

	if det, dok := sheet.detect(bin); !dok || det != spec { return base_rc + 1 }
	if sheet.validate(bin, spec) != nil { return base_rc + 2 }
	if rc := wu.check_build(sheet.build, bin, spec, base_rc + 3, {tape.Index(1), tape.Name("id")}, want_int = 200); rc != 0 { return rc }
	if rc := wu.check_find(sheet.find, {{src = bin, path = {tape.Index(0), tape.Name("ok")}, spec = spec, want = .Kind, want_kind = .True}}, base_rc + 5); rc != 0 { return rc }

	back: []Row
	if sheet.unmarshal(bin, &back, spec) != nil { return base_rc + 6 }
	defer {
		for r in back { delete(r.name) }
		delete(back)
	}
	if len(back) != 2 || back[0].id != 100 || back[0].name != "prague" || !back[0].ok || back[1].id != 200 || back[1].ok { return base_rc + 7 }
	return 0
}

@(private = "file")
check_sheet_scan_and_records :: proc() -> i32 {
	rows := [3]Row{{id = 1, name = "a", ok = true}, {id = 2, name = "b", ok = false}, {id = 3, name = "c", ok = true}}
	s := rows[:]

	for spec, idx in ([2]sheet.Spec{.Xlsx, .Ods}) {
		base := i32(30 + idx * 10)
		bin, merr := sheet.marshal(&s, spec)
		if merr != nil { return base + 0 }
		defer delete(bin)
		if rc := wu.check_scan(sheet.scan, bin, spec, {tape.All{}, tape.Name("id")}, base + 1, hit = 2, want_int = 3); rc != 0 { return rc }
		if rc := wu.check_records_scan_batches(sheet.records_open, sheet.records_scan, bin, .Elements, spec, "id", 2, 3, base + 4); rc != 0 { return rc }
	}
	return 0
}

@(private = "file")
check_spec_surgical_commit :: proc(spec: sheet.Spec, base: i32) -> i32 {
	rows := [2]Row{{id = 7, name = "z", ok = true}, {id = 8, name = "y", ok = false}}
	s := rows[:]
	bin, merr := sheet.marshal(&s, spec)
	if merr != nil { return base + 0 }
	defer delete(bin)

	doc, berr := sheet.build(bin, spec)
	if berr != nil { return base + 1 }
	defer tape.destroy(&doc)

	ov: edit.Overlay
	if edit.init(&ov, &doc) != nil { return base + 2 }
	defer edit.destroy(&ov)

	r0_n, p0 := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
	if p0 != .Found { return base + 3 }
	id_n, p1 := tape.member(tape.Reader{doc = &doc}, r0_n, "id", .Last)
	if p1 != .Found { return base + 4 }
	id_h, herr := edit.handle_for_base(&ov, id_n)
	if herr != nil { return base + 5 }
	if edit.set(&ov, id_h, edit.val_int(77)) != nil { return base + 6 }

	doc2, cres, cerr := sheet.commit_document(&ov, spec)
	if cerr != nil { return base + 7 }
	defer edit.destroy_commit_result(&cres)
	defer tape.destroy(&doc2)

	if !wu.path_int_eq(&doc2, 77, tape.Index(0), tape.Name("id")) { return base + 8 }
	if !wu.path_int_eq(&doc2, 8, tape.Index(1), tape.Name("id")) { return base + 9 }
	return 0
}
