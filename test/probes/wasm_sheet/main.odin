package wasm_sheet_probe

import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:formats/sheet"
import wu "stury:testkit/wasmutil"

@(private = "file")
Row :: struct {
	id:   i64    `sheet:"id"`,
	name: string `sheet:"name"`,
	ok:   bool   `sheet:"ok"`,
}

// Freestanding WebAssembly runtime probe exercising `sheet` (XLSX and ODS) across
// `marshal`, `detect`, `validate`, `build`, `find`, `scan`, `records_scan`, `unmarshal`,
// and rewrite-only `commit` refusal.
// Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_checks(
		check_xlsx_roundtrip,
		check_ods_roundtrip,
		check_sheet_scan_and_records,
		check_sheet_commit_refusal,
	)
}

@(private = "file")
check_spec_roundtrip :: proc(spec: sheet.Spec, base_rc: i32) -> i32 {
	rows := [2]Row{
		{id = 100, name = "prague", ok = true},
		{id = 200, name = "oslo", ok = false},
	}
	s := rows[:]
	bin, merr := sheet.marshal(&s, spec)
	if merr != nil {
		return base_rc + 0
	}
	defer delete(bin)

	det, dok := sheet.detect(bin)
	if !dok || det != spec {
		return base_rc + 1
	}

	if sheet.validate(bin, spec) != nil {
		return base_rc + 2
	}

	doc, berr := sheet.build(bin, spec)
	if berr != nil {
		return base_rc + 3
	}
	defer tape.destroy(&doc)

	if !wu.path_int_eq(&doc, 200, tape.Index(1), tape.Name("id")) {
		return base_rc + 4
	}

	p_bool := [?]tape.Step{tape.Index(0), tape.Name("ok")}
	ans, ferr := sheet.find(bin, p_bool[:], spec)
	if ferr != nil || ans.outcome != .Found || ans.kind != .True {
		return base_rc + 5
	}

	back: []Row
	if sheet.unmarshal(bin, &back, spec) != nil {
		return base_rc + 6
	}
	defer {
		for r in back { delete(r.name) }
		delete(back)
	}
	if len(back) != 2 || back[0].id != 100 || back[0].name != "prague" || !back[0].ok || back[1].id != 200 || back[1].ok {
		return base_rc + 7
	}
	return 0
}

@(private = "file")
check_xlsx_roundtrip :: proc() -> i32 {
	return check_spec_roundtrip(.Xlsx, 10)
}

@(private = "file")
check_ods_roundtrip :: proc() -> i32 {
	return check_spec_roundtrip(.Ods, 20)
}

@(private = "file")
check_sheet_scan_and_records :: proc() -> i32 {
	rows := [3]Row{
		{id = 1, name = "a", ok = true},
		{id = 2, name = "b", ok = false},
		{id = 3, name = "c", ok = true},
	}
	s := rows[:]

	for spec, idx in ([2]sheet.Spec{.Xlsx, .Ods}) {
		base := i32(30 + idx * 10)
		bin, merr := sheet.marshal(&s, spec)
		if merr != nil {
			return base + 0
		}
		defer delete(bin)

		dem, derr := wu.demand_for(tape.All{}, tape.Name("id"))
		if derr != nil {
			return base + 1
		}
		defer tape.destroy(&dem)

		sdoc, serr := sheet.scan(bin, &dem, spec)
		if serr != nil {
			return base + 2
		}
		defer tape.destroy(&sdoc)
		if !wu.answer_int_eq(&sdoc, 0, 2, 3) {
			return base + 3
		}

		rec := sheet.records_open(bin, .Elements, spec)
		defer tape.destroy_records(&rec)
		out_r: [2]tape.Record
		out_d: [2]tape.Document
		n1 := sheet.records_scan(&rec, nil, out_r[:], out_d[:])
		if n1 != 2 || !wu.path_int_eq(&out_d[1], 2, tape.Name("id")) {
			return base + 4
		}
		n2 := sheet.records_scan(&rec, nil, out_r[:], out_d[:])
		if n2 != 1 || !wu.path_int_eq(&out_d[0], 3, tape.Name("id")) {
			return base + 5
		}
	}
	return 0
}

@(private = "file")
check_sheet_commit_refusal :: proc() -> i32 {
	rows := [1]Row{{id = 7, name = "z", ok = true}}
	s := rows[:]
	bin, merr := sheet.marshal(&s, .Xlsx)
	if merr != nil {
		return 50
	}
	defer delete(bin)

	doc, berr := sheet.build(bin, .Xlsx)
	if berr != nil {
		return 51
	}
	defer tape.destroy(&doc)

	ov: edit.Overlay
	if edit.init(&ov, &doc) != nil {
		return 52
	}
	defer edit.destroy(&ov)
	_, cerr := sheet.commit(&ov, .Xlsx)
	ref, ok := cerr.(edit.Refusal)
	if !ok || ref.kind != .Unsupported {
		return 53
	}
	return 0
}
