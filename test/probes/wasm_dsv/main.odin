package wasm_dsv_probe

import "stury:formats/dsv"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
TOLERANT :: dsv.Options{
	tolerate = {.Ragged, .Invalid_Utf8},
	budget   = {steps = 1 << 20},
}

@(private = "file")
Row :: struct {
	name: string `csv:"name"`,
	n:    int    `csv:"n"`,
	flag: bool   `csv:"flag"`,
}

// Freestanding WebAssembly runtime probe exercising `dsv` across `.Csv`, `.Tsv`, `.Plain`, and tolerant mode
// under both `tail-call` and `tail-call,simd128`. Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_checks(
		check_validate,
		check_build,
		check_find,
		check_scan,
		check_unmarshal,
		check_write,
		check_marshal,
		check_token_writer,
		check_records,
		check_edit,
	)
}

@(private = "file")
make_tolerant_src :: proc(dst: []u8) -> []u8 {
	// `a,b\nhi\xFF,1\nonlyone\n`
	p1 := "a,b\nhi"
	p2 := ",1\nonlyone\n"
	n := 0
	for i in 0 ..< len(p1) {
		dst[n] = p1[i]
		n += 1
	}
	dst[n] = 0xFF
	n += 1
	for i in 0 ..< len(p2) {
		dst[n] = p2[i]
		n += 1
	}
	return dst[:n]
}

@(private = "file")
check_validate :: proc() -> i32 {
	src_csv := wu.bytes("name,n,flag\n\"stury, csv\",42,true\nbob,7,false\n")
	src_tsv := wu.bytes("name\tn\tflag\nstury\\ttsv\t42\ttrue\nbob\t7\tfalse\n")
	src_plain := wu.bytes("name,n,flag\nstury,42,true\nbob,7,false\n")
	tol_buf: [64]u8
	src_tol := make_tolerant_src(tol_buf[:])

	if dsv.validate(src_csv, .Csv) != nil {
		return 10
	}
	if dsv.validate(src_tsv, .Tsv) != nil {
		return 11
	}
	if dsv.validate(src_plain, .Plain) != nil {
		return 12
	}
	if dsv.validate(src_tol, .Csv) == nil {
		return 13
	}
	if dsv.validate(src_tol, .Csv, TOLERANT) != nil {
		return 14
	}
	if dsv.validate(src_tol, .Tsv, TOLERANT) != nil {
		return 15
	}
	if dsv.validate(src_tol, .Plain, TOLERANT) != nil {
		return 16
	}
	if dsv.validate(wu.bytes("a,b\n\"unclosed,2\n"), .Csv) == nil {
		return 17
	}
	if dsv.validate(wu.bytes("a,b\n1,2,3\n"), .Csv) == nil {
		return 18
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src_csv := wu.bytes("# hdr\nname,n,flag\n\"stury, csv\",42,true\n")
	src_tsv := wu.bytes("name\tn\tflag\nstury\\ttsv\t42\ttrue\n")
	src_plain := wu.bytes("name,n,flag\nstury,42,true\n")
	infer_opts := dsv.Options{format = dsv.Dsv_Options{infer = true, comment = '#'}}

	// .Csv with comment fact + infer
	doc, err := dsv.build(src_csv, .Csv, infer_opts)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)
	if len(doc.facts) == 0 {
		return 21
	}
	if !wu.path_int_eq(&doc, 42, tape.Index(0), tape.Name("n")) {
		return 22
	}

	// .Tsv with escape decoding
	doct, terr := dsv.build(src_tsv, .Tsv, {format = dsv.Dsv_Options{infer = true}})
	if terr != nil {
		return 25
	}
	defer tape.destroy(&doct)
	if !wu.path_text_eq(&doct, "stury\ttsv", tape.Index(0), tape.Name("name")) {
		return 26
	}

	// .Plain
	docp, perr := dsv.build(src_plain, .Plain)
	if perr != nil {
		return 29
	}
	defer tape.destroy(&docp)
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	path := [?]tape.Step{tape.Index(1), tape.Name("n")}
	missing := [?]tape.Step{tape.Index(0), tape.Name("absent")}

	src_csv := wu.bytes("name,n\nalpha,10\nbeta,20\n")
	src_tsv := wu.bytes("name\tn\nalpha\t10\nbeta\t20\n")
	src_plain := wu.bytes("name,n\nalpha,10\nbeta,20\n")

	a1, e1 := dsv.find(src_csv, path[:], .Csv)
	if e1 != nil || !wu.span_eq(src_csv, a1, "20") {
		return 30
	}
	am, em := dsv.find(src_csv, missing[:], .Csv)
	if em != nil || am.outcome != .Missing {
		return 31
	}
	a2, e2 := dsv.find(src_tsv, path[:], .Tsv)
	if e2 != nil || !wu.span_eq(src_tsv, a2, "20") {
		return 32
	}
	a3, e3 := dsv.find(src_plain, path[:], .Plain)
	if e3 != nil || !wu.span_eq(src_plain, a3, "20") {
		return 33
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	demand, derr := wu.demand_for(tape.Index(1), tape.Name("n"))
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	specs := [3]dsv.Spec{.Csv, .Tsv, .Plain}
	srcs := [3][]u8{
		wu.bytes("name,n\nalpha,10\nbeta,30\n"),
		wu.bytes("name\tn\nalpha\t10\nbeta\t30\n"),
		wu.bytes("name,n\nalpha,10\nbeta,30\n"),
	}
	for i in 0 ..< 3 {
		doc, err := dsv.scan(srcs[i], &demand, specs[i], opts = {format = dsv.Dsv_Options{infer = true}})
		if err != nil {
			return i32(41 + i)
		}
		defer tape.destroy(&doc)
		if !wu.answer_int_eq(&doc, 0, 0, 30) {
			return i32(44 + i)
		}
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	specs := [3]dsv.Spec{.Csv, .Tsv, .Plain}
	srcs := [3][]u8{
		wu.bytes("name,n,flag\nstury,42,true\nbob,7,false\n"),
		wu.bytes("name\tn\tflag\nstury\t42\ttrue\nbob\t7\tfalse\n"),
		wu.bytes("name,n,flag\nstury,42,true\nbob,7,false\n"),
	}
	for i in 0 ..< 3 {
		rows: []Row
		if dsv.unmarshal(srcs[i], &rows, specs[i]) != nil {
			return i32(50 + i)
		}
		if len(rows) != 2 || rows[0].name != "stury" || rows[0].n != 42 || !rows[0].flag || rows[1].name != "bob" || rows[1].n != 7 || rows[1].flag {
			return i32(53 + i)
		}
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src_csv := wu.bytes("# keep\nname,n\nalpha,1\n\"b,c\",2\n")
	doc, err := dsv.build(src_csv, .Csv, {format = dsv.Dsv_Options{comment = '#'}})
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out_csv, _, werr := dsv.write(&doc, .Csv)
	if werr != nil || !wu.eq(out_csv, src_csv) {
		return 61
	}
	out_tsv, _, terr := dsv.write(&doc, .Tsv, {format = dsv.Dsv_Options{comment = '#'}})
	if terr != nil || !wu.contains(out_tsv, "# keep") || !wu.contains(out_tsv, "b,c\t2") {
		return 62
	}
	if dsv.validate(out_tsv, .Tsv, {format = dsv.Dsv_Options{comment = '#'}}) != nil {
		return 63
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	rows := [2]Row{
		{name = "wasm,csv", n = 99, flag = true},
		{name = "ok", n = 12, flag = false},
	}
	slice_rows := rows[:]
	out_csv, err := dsv.marshal(&slice_rows, .Csv)
	if err != nil {
		return 70
	}
	if !wu.eq(out_csv, "name,n,flag\n\"wasm,csv\",99,true\nok,12,false\n") {
		return 71
	}
	out_tsv, terr := dsv.marshal(&slice_rows, .Tsv)
	if terr != nil {
		return 72
	}
	back: []Row
	if dsv.unmarshal(out_tsv, &back, .Tsv) != nil {
		return 73
	}
	if len(back) != 2 || back[0].name != "wasm,csv" || back[0].n != 99 || !back[0].flag || back[1].n != 12 {
		return 74
	}
	return 0
}

@(private = "file")
check_token_writer :: proc() -> i32 {
	w: dsv.Writer
	if dsv.writer_start(&w, .Csv) != nil {
		return 75
	}
	if dsv.token(&w, .Array) != nil ||
		dsv.token(&w, .Object) != nil ||
		dsv.token(&w, .Key, "a") != nil || dsv.token(&w, .Number, "1") != nil ||
		dsv.token(&w, .Key, "b") != nil || dsv.token(&w, .String, "x,y") != nil ||
		dsv.token(&w, .Close) != nil ||
		dsv.token(&w, .Close) != nil {
		dsv.writer_drop(&w)
		return 76
	}
	out, err := dsv.writer_end(&w)
	if err != nil {
		return 77
	}
	if !wu.eq(out, "a,b\n1,\"x,y\"\n") {
		return 78
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := wu.bytes("a,b\n1,hello\n2,world\n")
	r := dsv.records_open(src, .Lines, .Csv)
	defer tape.destroy_records(&r)
	bad: [4]tape.Record
	nb := dsv.records_validate(&r, bad[:])
	if nb != 0 || r.err != nil || r.index != 2 {
		return 80
	}

	rf := dsv.records_open(src, .Lines, .Csv)
	defer tape.destroy_records(&rf)
	path := [1]tape.Step{tape.Name("b")}
	recs: [4]tape.Record
	ans: [4]tape.Span_Answer
	nf := dsv.records_find(&rf, path[:], recs[:], ans[:])
	if nf != 2 || rf.err != nil || !wu.span_eq(src, ans[1], "world") {
		return 81
	}

	rs := dsv.records_open(src, .Lines, .Csv)
	defer tape.destroy_records(&rs)
	dem, derr := wu.demand_for(tape.Name("b"))
	if derr != nil {
		return 82
	}
	defer tape.destroy(&dem)
	docs: [4]tape.Document
	ns := dsv.records_scan(&rs, &dem, recs[:], docs[:])
	if ns != 2 || rs.err != nil {
		return 83
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	// .Csv: cell edit + commit_document
	{
		src := wu.bytes("name,n\nalpha,1\nbeta,2\n")
		doc, err := dsv.build(src, .Csv, {format = dsv.Dsv_Options{infer = true}})
		if err != nil {
			return 90
		}
		defer tape.destroy(&doc)

		ov: dsv.Overlay
		if dsv.edit_init(&ov, &doc) != nil {
			return 91
		}
		defer dsv.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Index(1), tape.Name("n")}, edit.val_int(20)); e != nil {
			return 92
		}

		spliced, res, derr := dsv.commit_document(&ov, .Csv)
		if derr != nil {
			return 93
		}
		defer tape.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		if !wu.eq(res.bytes, "name,n\nalpha,1\nbeta,20\n") {
			return 94
		}
		if !wu.path_int_eq(&spliced, 20, tape.Index(1), tape.Name("n")) {
			return 95
		}
	}

	// .Tsv: cell edit preserving tab delimiter
	{
		src := wu.bytes("name\tn\nalpha\t1\nbeta\t2\n")
		doc, err := dsv.build(src, .Tsv)
		if err != nil {
			return 98
		}
		defer tape.destroy(&doc)

		ov: dsv.Overlay
		if dsv.edit_init(&ov, &doc) != nil {
			return 99
		}
		defer dsv.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Index(0), tape.Name("name")}, edit.val_string("a\tb")); e != nil {
			return 100
		}
		res, cerr := dsv.commit(&ov, .Tsv)
		if cerr != nil {
			return 101
		}
		defer edit.destroy_commit_result(&res)
		if !wu.eq(res.bytes, "name\tn\na\\tb\t1\nbeta\t2\n") {
			return 102
		}
	}
	return 0
}
