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
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	tol_buf: [64]u8
	// `a,b\nhi\xFF,1\nonlyone\n`
	src_tol := wu.bytes_with_byte(tol_buf[:], "a,b\nhi", 0xFF, ",1\nonlyone\n")
	if rc := wu.check_validate(dsv.validate, {
		{src = wu.bytes("name,n,flag\n\"stury, csv\",42,true\nbob,7,false\n"), spec = .Csv, ok = true},
		{src = wu.bytes("name\tn\tflag\nstury\\ttsv\t42\ttrue\nbob\t7\tfalse\n"), spec = .Tsv, ok = true},
		{src = wu.bytes("name,n,flag\nstury,42,true\nbob,7,false\n"), spec = .Plain, ok = true},
		{src = src_tol, spec = .Csv},
		{src = src_tol, spec = .Csv, ok = true, opts = TOLERANT},
		{src = src_tol, spec = .Tsv, ok = true, opts = TOLERANT},
		{src = src_tol, spec = .Plain, ok = true, opts = TOLERANT},
		{src = wu.bytes("a,b\n\"unclosed,2\n"), spec = .Csv},
		{src = wu.bytes("a,b\n1,2,3\n"), spec = .Csv},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	path := [?]tape.Step{tape.Index(1), tape.Name("n")}
	src_csv := wu.bytes("name,n\nalpha,10\nbeta,20\n")
	if rc := wu.check_find(dsv.find, {
		{src = src_csv, path = path[:], spec = .Csv, want_str = "20"},
		{src = src_csv, path = {tape.Index(0), tape.Name("absent")}, spec = .Csv, want = .Missing},
		{src = wu.bytes("name\tn\nalpha\t10\nbeta\t20\n"), path = path[:], spec = .Tsv, want_str = "20"},
		{src = src_csv, path = path[:], spec = .Plain, want_str = "20"},
	}); rc != 0 { return rc }
	wu.reset()

	infer := dsv.Options{format = dsv.Dsv_Options{infer = true}}
	if rc := wu.check_scan_ints(dsv.scan, {tape.Index(1), tape.Name("n")}, {
		{src = wu.bytes("name,n\nalpha,10\nbeta,30\n"), spec = .Csv, want = 30, opts = infer},
		{src = wu.bytes("name\tn\nalpha\t10\nbeta\t30\n"), spec = .Tsv, want = 30, opts = infer},
		{src = wu.bytes("name,n\nalpha,10\nbeta,30\n"), spec = .Plain, want = 30, opts = infer},
	}, 40); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	src_w := wu.bytes("# keep\nname,n\nalpha,1\n\"b,c\",2\n")
	copts := dsv.Options{format = dsv.Dsv_Options{comment = '#'}}
	if rc := wu.check_write(dsv.build, dsv.write, src_w, .Csv, .Csv, 60, in_opts = copts, no_drop = false); rc != 0 { return rc }
	if rc := wu.check_write(dsv.build, dsv.write, src_w, .Csv, .Tsv, 61, needles = {"# keep", "b,c\t2"}, in_opts = copts, wopts = {format = dsv.Dsv_Options{comment = '#'}}, no_drop = false, validate_fn = dsv.validate, val_opts = copts); rc != 0 { return rc }
	wu.reset()

	if rc := check_token_writer_and_records(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		dsv.build, dsv.commit_document,
		wu.bytes("name,n\nalpha,1\nbeta,2\n"), .Csv, .Csv,
		{{path = {tape.Index(1), tape.Name("n")}, val = edit.val_int(20)}},
		{want_bytes = wu.bytes("name,n\nalpha,1\nbeta,20\n"), check_path = {tape.Index(1), tape.Name("n")}, want_int = 20},
		90, in_opts = infer,
	); rc != 0 { return rc }
	return wu.check_edit_commit(
		dsv.build, dsv.commit,
		wu.bytes("name\tn\nalpha\t1\nbeta\t2\n"), .Tsv, .Tsv,
		{{path = {tape.Index(0), tape.Name("name")}, val = edit.val_string("a\tb")}},
		{want_bytes = wu.bytes("name\tn\na\\tb\t1\nbeta\t2\n")},
		98,
	)
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := dsv.build(wu.bytes("# hdr\nname,n,flag\n\"stury, csv\",42,true\n"), .Csv, {format = dsv.Dsv_Options{infer = true, comment = '#'}})
	if err != nil { return 20 }
	defer tape.destroy(&doc)
	if len(doc.facts) == 0 { return 21 }
	if !wu.path_int_eq(&doc, 42, tape.Index(0), tape.Name("n")) { return 22 }
	if rc := wu.check_build(dsv.build, wu.bytes("name\tn\tflag\nstury\\ttsv\t42\ttrue\n"), .Tsv, 25, {tape.Index(0), tape.Name("name")}, want_text = "stury\ttsv", opts = {format = dsv.Dsv_Options{infer = true}}); rc != 0 { return rc }
	return wu.check_build(dsv.build, wu.bytes("name,n,flag\nstury,42,true\n"), .Plain, 29)
}

@(private = "file")
check_typed :: proc() -> i32 {
	specs := [3]dsv.Spec{.Csv, .Tsv, .Plain}
	srcs := [3][]u8{
		wu.bytes("name,n,flag\nstury,42,true\nbob,7,false\n"),
		wu.bytes("name\tn\tflag\nstury\t42\ttrue\nbob\t7\tfalse\n"),
		wu.bytes("name,n,flag\nstury,42,true\nbob,7,false\n"),
	}
	for i in 0 ..< 3 {
		rows: []Row
		if dsv.unmarshal(srcs[i], &rows, specs[i]) != nil { return i32(50 + i) }
		if len(rows) != 2 || rows[0].name != "stury" || rows[0].n != 42 || !rows[0].flag || rows[1].name != "bob" || rows[1].n != 7 || rows[1].flag { return i32(53 + i) }
	}
	rows := [2]Row{{name = "wasm,csv", n = 99, flag = true}, {name = "ok", n = 12, flag = false}}
	slice_rows := rows[:]
	out_csv, err := dsv.marshal(&slice_rows, .Csv)
	if err != nil { return 70 }
	if !wu.eq(out_csv, "name,n,flag\n\"wasm,csv\",99,true\nok,12,false\n") { return 71 }
	out_tsv, terr := dsv.marshal(&slice_rows, .Tsv)
	if terr != nil { return 72 }
	back: []Row
	if dsv.unmarshal(out_tsv, &back, .Tsv) != nil { return 73 }
	if len(back) != 2 || back[0].name != "wasm,csv" || back[0].n != 99 || !back[0].flag || back[1].n != 12 { return 74 }
	return 0
}

@(private = "file")
check_token_writer_and_records :: proc() -> i32 {
	w: dsv.Writer
	if dsv.writer_start(&w, .Csv) != nil { return 75 }
	if dsv.token(&w, .Array) != nil || dsv.token(&w, .Object) != nil ||
		dsv.token(&w, .Key, "a") != nil || dsv.token(&w, .Number, "1") != nil ||
		dsv.token(&w, .Key, "b") != nil || dsv.token(&w, .String, "x,y") != nil ||
		dsv.token(&w, .Close) != nil || dsv.token(&w, .Close) != nil {
		dsv.writer_drop(&w)
		return 76
	}
	out, err := dsv.writer_end(&w)
	if err != nil { return 77 }
	if !wu.eq(out, "a,b\n1,\"x,y\"\n") { return 78 }

	src := wu.bytes("a,b\n1,hello\n2,world\n")
	if rc := wu.check_records_count(dsv.records_open, dsv.records_validate, src, .Lines, .Csv, 2, 80); rc != 0 { return rc }

	rf := dsv.records_open(src, .Lines, .Csv)
	defer tape.destroy_records(&rf)
	path := [1]tape.Step{tape.Name("b")}
	recs: [4]tape.Record
	ans: [4]tape.Span_Answer
	if dsv.records_find(&rf, path[:], recs[:], ans[:]) != 2 || rf.err != nil || !wu.span_eq(src, ans[1], "world") { return 81 }

	rs := dsv.records_open(src, .Lines, .Csv)
	defer tape.destroy_records(&rs)
	dem, derr := wu.demand_for(tape.Name("b"))
	if derr != nil { return 82 }
	defer tape.destroy(&dem)
	docs: [4]tape.Document
	if dsv.records_scan(&rs, &dem, recs[:], docs[:]) != 2 || rs.err != nil { return 83 }
	return 0
}
