package wasm_parquet_probe

import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:formats/parquet"
import wu "stury:testkit/wasmutil"

@(private = "file")
Row :: struct {
	id:   i64 `parquet:"id"`,
	name: string `parquet:"name"`,
	ok:   bool `parquet:"ok"`,
}

// Freestanding WebAssembly runtime probe exercising `parquet` across `marshal`, `validate`,
// `build`, `find`, `scan`, `records_scan`, `unmarshal`, and rewrite-only `commit` refusal.
// Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_checks(
		check_parquet_roundtrip,
		check_parquet_scan_and_records,
		check_parquet_commit_refusal,
	)
}

@(private = "file")
check_parquet_roundtrip :: proc() -> i32 {
	rows := [2]Row{
		{id = 100, name = "prague", ok = true},
		{id = 200, name = "oslo", ok = false},
	}
	s := rows[:]
	pq, merr := parquet.marshal(&s, .Parquet, {}, {codec = .Uncompressed, use_dictionary = false})
	if merr != nil {
		return 10
	}
	defer delete(pq)

	if parquet.validate(pq) != nil {
		return 11
	}
	doc, berr := parquet.build(pq)
	if berr != nil {
		return 12
	}
	defer tape.destroy(&doc)

	if !wu.path_int_eq(&doc, 200, tape.Index(1), tape.Name("id")) {
		return 13
	}

	path := [?]tape.Step{tape.Index(0), tape.Name("id")}
	ans, ferr := parquet.find(pq, path[:])
	if ferr != nil || !wu.span_int_eq(parquet.as(), pq, ans, 100) {
		return 14
	}

	back: []Row
	if parquet.unmarshal(pq, &back) != nil {
		return 15
	}
	defer {
		for r in back { delete(r.name) }
		delete(back)
	}
	if len(back) != 2 || back[0].id != 100 || back[0].name != "prague" || !back[0].ok || back[1].id != 200 || back[1].ok {
		return 16
	}
	return 0
}

@(private = "file")
check_parquet_scan_and_records :: proc() -> i32 {
	rows := [3]Row{
		{id = 1, name = "a", ok = true},
		{id = 2, name = "b", ok = false},
		{id = 3, name = "a", ok = true},
	}
	s := rows[:]
	pq, merr := parquet.marshal(&s, .Parquet, {}, {row_group_rows = 2, codec = .Gzip, use_dictionary = true})
	if merr != nil {
		return 20
	}
	defer delete(pq)

	dem, derr := wu.demand_for(tape.All{}, tape.Name("id"))
	if derr != nil {
		return 21
	}
	defer tape.destroy(&dem)
	sdoc, serr := parquet.scan(pq, &dem)
	if serr != nil {
		return 22
	}
	defer tape.destroy(&sdoc)
	if !wu.answer_int_eq(&sdoc, 0, 2, 3) {
		return 23
	}

	rec := parquet.records_open(pq, .Elements)
	defer tape.destroy_records(&rec)
	out_r: [2]tape.Record
	out_d: [2]tape.Document
	n1 := parquet.records_scan(&rec, nil, out_r[:], out_d[:])
	if n1 != 2 || !wu.path_int_eq(&out_d[1], 2, tape.Name("id")) {
		return 24
	}
	n2 := parquet.records_scan(&rec, nil, out_r[:], out_d[:])
	if n2 != 1 || !wu.path_int_eq(&out_d[0], 3, tape.Name("id")) {
		return 25
	}
	return 0
}

@(private = "file")
check_parquet_commit_refusal :: proc() -> i32 {
	rows := [1]Row{{id = 7, name = "z", ok = true}}
	s := rows[:]
	pq, merr := parquet.marshal(&s)
	if merr != nil {
		return 30
	}
	defer delete(pq)
	doc, berr := parquet.build(pq)
	if berr != nil {
		return 31
	}
	defer tape.destroy(&doc)

	ov: edit.Overlay
	if edit.init(&ov, &doc) != nil {
		return 32
	}
	defer edit.destroy(&ov)
	_, cerr := parquet.commit(&ov)
	ref, ok := cerr.(edit.Refusal)
	if !ok || ref.kind != .Unsupported {
		return 33
	}
	return 0
}
