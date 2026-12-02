package wasm_dsv_probe

import "base:runtime"
import "core:mem"
import "stury:dsv"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

@(private = "file")
heap_buf: [2 * 1024 * 1024]u8

@(private = "file")
temp_buf: [512 * 1024]u8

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
	context = runtime.default_context()
	heap_arena: mem.Arena
	temp_arena: mem.Arena
	mem.arena_init(&heap_arena, heap_buf[:])
	mem.arena_init(&temp_arena, temp_buf[:])
	context.allocator = mem.arena_allocator(&heap_arena)
	context.temp_allocator = mem.arena_allocator(&temp_arena)

	if rc := check_validate(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_build(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_find(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_scan(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_unmarshal(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_write(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_marshal(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_token_writer(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_records(); rc != 0 {
		return rc
	}
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_edit(); rc != 0 {
		return rc
	}
	return 0
}

@(private = "file")
bytes_eq :: proc "contextless" (a, b: []u8) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
bytes_contains :: proc "contextless" (hay, needle: []u8) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(hay) {
		return false
	}
	for i in 0 ..= len(hay) - len(needle) {
		if bytes_eq(hay[i:i + len(needle)], needle) {
			return true
		}
	}
	return false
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
	src_csv := transmute([]u8)string("name,n,flag\n\"stury, csv\",42,true\nbob,7,false\n")
	src_tsv := transmute([]u8)string("name\tn\tflag\nstury\\ttsv\t42\ttrue\nbob\t7\tfalse\n")
	src_plain := transmute([]u8)string("name,n,flag\nstury,42,true\nbob,7,false\n")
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
	if dsv.validate(transmute([]u8)string("a,b\n\"unclosed,2\n"), .Csv) == nil {
		return 17
	}
	if dsv.validate(transmute([]u8)string("a,b\n1,2,3\n"), .Csv) == nil {
		return 18
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src_csv := transmute([]u8)string("# hdr\nname,n,flag\n\"stury, csv\",42,true\n")
	src_tsv := transmute([]u8)string("name\tn\tflag\nstury\\ttsv\t42\ttrue\n")
	src_plain := transmute([]u8)string("name,n,flag\nstury,42,true\n")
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
	row0, rp := tape.element(tape.Reader{doc = &doc}, tape.ROOT, 0)
	if rp != .Found {
		return 22
	}
	n_idx, np := tape.member(tape.Reader{doc = &doc}, row0, "n")
	if np != .Found {
		return 23
	}
	num, nok := tape.node_number(&doc, n_idx)
	if !nok || num.kind != .Int || num.bits != 42 {
		return 24
	}

	// .Tsv with escape decoding
	doct, terr := dsv.build(src_tsv, .Tsv, {format = dsv.Dsv_Options{infer = true}})
	if terr != nil {
		return 25
	}
	defer tape.destroy(&doct)
	rt0, rtp := tape.element(tape.Reader{doc = &doct}, tape.ROOT, 0)
	if rtp != .Found {
		return 26
	}
	nm, nmp := tape.member(tape.Reader{doc = &doct}, rt0, "name")
	if nmp != .Found {
		return 27
	}
	buf: [32]u8
	s, sok := tape.node_text(&doct, nm, buf[:])
	if !sok || s != "stury\ttsv" {
		return 28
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

	src_csv := transmute([]u8)string("name,n\nalpha,10\nbeta,20\n")
	src_tsv := transmute([]u8)string("name\tn\nalpha\t10\nbeta\t20\n")
	src_plain := transmute([]u8)string("name,n\nalpha,10\nbeta,20\n")

	a1, e1 := dsv.find(src_csv, path[:], .Csv)
	if e1 != nil || a1.outcome != .Found || !bytes_eq(src_csv[a1.lo:a1.hi], transmute([]u8)string("20")) {
		return 30
	}
	am, em := dsv.find(src_csv, missing[:], .Csv)
	if em != nil || am.outcome != .Missing {
		return 31
	}
	a2, e2 := dsv.find(src_tsv, path[:], .Tsv)
	if e2 != nil || a2.outcome != .Found || !bytes_eq(src_tsv[a2.lo:a2.hi], transmute([]u8)string("20")) {
		return 32
	}
	a3, e3 := dsv.find(src_plain, path[:], .Plain)
	if e3 != nil || a3.outcome != .Found || !bytes_eq(src_plain[a3.lo:a3.hi], transmute([]u8)string("20")) {
		return 33
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	path := [?]tape.Step{tape.Index(1), tape.Name("n")}
	paths := [1][]tape.Step{path[:]}
	demand, derr := tape.demand_of(paths[:])
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src_csv := transmute([]u8)string("name,n\nalpha,10\nbeta,30\n")
	src_tsv := transmute([]u8)string("name\tn\nalpha\t10\nbeta\t30\n")
	src_plain := transmute([]u8)string("name,n\nalpha,10\nbeta,30\n")

	specs := [3]dsv.Spec{.Csv, .Tsv, .Plain}
	srcs := [3][]u8{src_csv, src_tsv, src_plain}
	for i in 0 ..< 3 {
		doc, err := dsv.scan(srcs[i], &demand, specs[i], opts = {format = dsv.Dsv_Options{infer = true}})
		if err != nil {
			return i32(41 + i)
		}
		defer tape.destroy(&doc)
		ni, pres, _ := tape.answer(tape.Reader{doc = &doc}, 0, 0)
		if pres != .Found {
			return i32(44 + i)
		}
		num, nok := tape.node_number(&doc, ni)
		if !nok || num.kind != .Int || num.bits != 30 {
			return i32(47 + i)
		}
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src_csv := transmute([]u8)string("name,n,flag\nstury,42,true\nbob,7,false\n")
	src_tsv := transmute([]u8)string("name\tn\tflag\nstury\t42\ttrue\nbob\t7\tfalse\n")
	src_plain := transmute([]u8)string("name,n,flag\nstury,42,true\nbob,7,false\n")

	specs := [3]dsv.Spec{.Csv, .Tsv, .Plain}
	srcs := [3][]u8{src_csv, src_tsv, src_plain}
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
	src_csv := transmute([]u8)string("# keep\nname,n\nalpha,1\n\"b,c\",2\n")
	doc, err := dsv.build(src_csv, .Csv, {format = dsv.Dsv_Options{comment = '#'}})
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out_csv, _, werr := dsv.write(&doc, .Csv)
	if werr != nil || !bytes_eq(out_csv, src_csv) {
		return 61
	}
	out_tsv, _, terr := dsv.write(&doc, .Tsv, {format = dsv.Dsv_Options{comment = '#'}})
	if terr != nil || !bytes_contains(out_tsv, transmute([]u8)string("# keep")) || !bytes_contains(out_tsv, transmute([]u8)string("b,c\t2")) {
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
	expected := transmute([]u8)string("name,n,flag\n\"wasm,csv\",99,true\nok,12,false\n")
	if !bytes_eq(out_csv, expected) {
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
	if !bytes_eq(out, transmute([]u8)string("a,b\n1,\"x,y\"\n")) {
		return 78
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := transmute([]u8)string("a,b\n1,hello\n2,world\n")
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
	if nf != 2 || rf.err != nil || ans[1].outcome != .Found || !bytes_eq(src[ans[1].lo:ans[1].hi], transmute([]u8)string("world")) {
		return 81
	}

	rs := dsv.records_open(src, .Lines, .Csv)
	defer tape.destroy_records(&rs)
	paths := [1][]tape.Step{path[:]}
	dem, derr := tape.demand_of(paths[:])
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
		src := transmute([]u8)string("name,n\nalpha,1\nbeta,2\n")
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
		if !bytes_eq(res.bytes, transmute([]u8)string("name,n\nalpha,1\nbeta,20\n")) {
			return 94
		}
		r1, rp := tape.element(tape.Reader{doc = &spliced}, tape.ROOT, 1)
		if rp != .Found {
			return 95
		}
		n1, np := tape.member(tape.Reader{doc = &spliced}, r1, "n")
		if np != .Found {
			return 96
		}
		num, nok := tape.node_number(&spliced, n1)
		if !nok || num.kind != .Int || num.bits != 20 {
			return 97
		}
	}

	// .Tsv: cell edit preserving tab delimiter
	{
		src := transmute([]u8)string("name\tn\nalpha\t1\nbeta\t2\n")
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
		if !bytes_eq(res.bytes, transmute([]u8)string("name\tn\na\\tb\t1\nbeta\t2\n")) {
			return 102
		}
	}
	return 0
}
