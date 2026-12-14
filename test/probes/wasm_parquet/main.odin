package wasm_parquet_probe

import "stury:formats/parquet"
import "stury:lib/core/tape"
import wu "stury:testkit/wasmutil"

@(private = "file")
Row :: struct {
	id:   i64    `parquet:"id"`,
	name: string `parquet:"name"`,
	ok:   bool   `parquet:"ok"`,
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
	rows := [2]Row{{id = 100, name = "prague", ok = true}, {id = 200, name = "oslo", ok = false}}
	s := rows[:]
	pq, merr := parquet.marshal(&s, .Parquet, {}, {codec = .Uncompressed, use_dictionary = false})
	if merr != nil { return 10 }
	defer delete(pq)

	if parquet.validate(pq) != nil { return 11 }
	if rc := wu.check_build(parquet.build, pq, .Parquet, 12, {tape.Index(1), tape.Name("id")}, want_int = 200); rc != 0 { return rc }
	if rc := wu.check_find(parquet.find, {{src = pq, path = {tape.Index(0), tape.Name("id")}, want = .Int, want_int = 100, fmt = parquet.as()}}, 14); rc != 0 { return rc }

	back: []Row
	if parquet.unmarshal(pq, &back) != nil { return 15 }
	defer {
		for r in back { delete(r.name) }
		delete(back)
	}
	if len(back) != 2 || back[0].id != 100 || back[0].name != "prague" || !back[0].ok || back[1].id != 200 || back[1].ok { return 16 }
	return 0
}

@(private = "file")
check_parquet_scan_and_records :: proc() -> i32 {
	rows := [3]Row{{id = 1, name = "a", ok = true}, {id = 2, name = "b", ok = false}, {id = 3, name = "a", ok = true}}
	s := rows[:]
	pq, merr := parquet.marshal(&s, .Parquet, {}, {row_group_rows = 2, codec = .Gzip, use_dictionary = true})
	if merr != nil { return 20 }
	defer delete(pq)

	if rc := wu.check_scan(parquet.scan, pq, .Parquet, {tape.All{}, tape.Name("id")}, 21, hit = 2, want_int = 3); rc != 0 { return rc }
	return wu.check_records_scan_batches(parquet.records_open, parquet.records_scan, pq, .Elements, .Parquet, "id", 2, 3, 24)
}

@(private = "file")
check_parquet_commit_refusal :: proc() -> i32 {
	rows := [1]Row{{id = 7, name = "z", ok = true}}
	s := rows[:]
	pq, merr := parquet.marshal(&s)
	if merr != nil { return 30 }
	defer delete(pq)
	return wu.check_commit_refusal(parquet.build, parquet.commit, pq, .Parquet, 31)
}
