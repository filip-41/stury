package wasm_toml_probe

import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"
import "stury:formats/toml"

@(private = "file")
Sample :: struct {
	name: string `toml:"name"`,
	n:    int    `toml:"n"`,
	flag: bool   `toml:"flag"`,
	vals: []int  `toml:"vals"`,
}

// Freestanding WebAssembly runtime probe exercising `toml` across `.Toml_1_0` and `.Toml_1_1`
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
		check_edit,
		check_records,
	)
}

@(private = "file")
check_validate :: proc() -> i32 {
	src_10 := wu.bytes("name = \"stury\"\nn = 42\nflag = true\nvals = [1, 2, 3]\ndt = 1979-05-27T07:32:00Z\n")
	src_11 := wu.bytes("esc = \"\\e\\x41\"\nt = 07:32\ninl = {\n  a = 1,\n  b = 2,\n}\n")
	bad_dup := wu.bytes("a = 1\na = 2\n")
	bad_open := wu.bytes("vals = [1, 2\n")

	if toml.validate(src_10, .Toml_1_0) != nil {
		return 10
	}
	if toml.validate(src_10, .Toml_1_1) != nil {
		return 11
	}
	if toml.validate(src_11, .Toml_1_0) == nil {
		return 12
	}
	if toml.validate(src_11, .Toml_1_1) != nil {
		return 13
	}
	if toml.validate(bad_dup, .Toml_1_0) == nil {
		return 14
	}
	if toml.validate(bad_open, .Toml_1_1) == nil {
		return 15
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := wu.bytes("# head\n\nname = 'stury'\nn = 0x2A\ndt = 1979-05-27T07:32:00Z\nday = 1979-05-27\n[tbl]\nk = [1, 2]\n")
	doc, err := toml.build(src, .Toml_1_0)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	n_idx, pres := tape.member(r, tape.ROOT, "n")
	if pres != .Found {
		return 21
	}
	if !wu.node_int_eq(&doc, n_idx, 42) || toml.style(&doc, n_idx) != .Hex {
		return 22
	}

	name_idx, npres := tape.member(r, tape.ROOT, "name")
	if npres != .Found || toml.style(&doc, name_idx) != .Single {
		return 23
	}
	if !wu.node_text_eq(&doc, name_idx, "stury") {
		return 24
	}

	dt_idx, dpres := tape.member(r, tape.ROOT, "dt")
	if dpres != .Found || toml.date_kind(&doc, dt_idx) != .Datetime {
		return 25
	}
	day_idx, day_pres := tape.member(r, tape.ROOT, "day")
	if day_pres != .Found || toml.date_kind(&doc, day_idx) != .Local_Date {
		return 26
	}
	if .Style not_in doc.present || .Tag not_in doc.present || len(doc.facts) == 0 {
		return 27
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := wu.bytes("[[items]]\nname = \"a\"\nvals = [10, 20, 30]\n[[items]]\nname = \"b\"\nvals = [40, 50]\n")
	path := [?]tape.Step{tape.Name("items"), tape.Index(0), tape.Name("vals"), tape.Index(1)}
	missing := [?]tape.Step{tape.Name("absent")}

	a1, e1 := toml.find(src, path[:], .Toml_1_0)
	if e1 != nil || !wu.span_eq(src, a1, "20") {
		return 30
	}
	a2, e2 := toml.find(src, path[:], .Toml_1_0, {stop_early = true}, {dups = .First})
	if e2 != nil || !wu.span_eq(src, a2, "20") {
		return 31
	}
	am, em := toml.find(src, missing[:], .Toml_1_0)
	if em != nil || am.outcome != .Missing {
		return 32
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	demand, derr := wu.demand_for(tape.Name("vals"), tape.Index(2))
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := wu.bytes("skip = { deep = [1, 2, 3] }\nvals = [10, 20, 30]\n")
	doc, err := toml.scan(src, &demand, .Toml_1_0)
	if err != nil {
		return 41
	}
	defer tape.destroy(&doc)

	if !wu.answer_int_eq(&doc, 0, 0, 30) {
		return 42
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := wu.bytes("name = \"stury\"\nn = 42\nflag = true\nvals = [1, 2, 3]\n")
	s: Sample
	if toml.unmarshal(src, &s, .Toml_1_0) != nil {
		return 50
	}
	if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := wu.bytes("# keep\n\na = 1\ndt = 1979-05-27T07:32:00Z\n\n[tbl]\nb = [true, \"hi\"]\n")
	doc, err := toml.build(src, .Toml_1_0)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := toml.write(&doc, .Toml_1_0)
	if werr != nil || dropped != {} || !wu.eq(out, src) {
		return 61
	}

	// TOML 1.1 no-seconds time upgrades cleanly to TOML 1.0
	src11 := wu.bytes("t = 07:32\n")
	doc11, err11 := toml.build(src11, .Toml_1_1)
	if err11 != nil {
		return 62
	}
	defer tape.destroy(&doc11)
	out10, _, werr10 := toml.write(&doc11, .Toml_1_0)
	if werr10 != nil || !wu.eq(out10, "t = 07:32:00\n") {
		return 63
	}
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	vals := [3]int{7, 8, 9}
	s := Sample{
		name = "wasm",
		n    = 99,
		flag = true,
		vals = vals[:],
	}
	out, err := toml.marshal(&s, .Toml_1_0)
	if err != nil {
		return 70
	}
	back: Sample
	if toml.unmarshal(out, &back, .Toml_1_0) != nil {
		return 71
	}
	if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 {
		return 72
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	// Byte-preserving scalar edit + splice
	{
		src := wu.bytes("# keep\nname = 'lit'\n[server]\nport = 8080\n")
		doc, err := toml.build(src, .Toml_1_0)
		if err != nil {
			return 80
		}
		defer tape.destroy(&doc)

		ov: toml.Overlay
		if toml.edit_init(&ov, &doc) != nil {
			return 81
		}
		defer toml.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090)); e != nil {
			return 82
		}
		spliced, res, derr := toml.commit_document(&ov, .Toml_1_0)
		if derr != nil {
			return 83
		}
		defer tape.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		if !wu.contains(res.bytes, "# keep") || !wu.contains(res.bytes, "port = 9090") {
			return 84
		}
		if !wu.path_int_eq(&spliced, 9090, tape.Name("server"), tape.Name("port")) {
			return 85
		}
	}

	// Full reflow preserves datetimes
	{
		src := wu.bytes("dt = 1979-05-27T07:32:00Z\n[tbl]\nx = 1\n")
		doc, err := toml.build(src, .Toml_1_0)
		if err != nil {
			return 88
		}
		defer tape.destroy(&doc)

		ov: toml.Overlay
		if toml.edit_init(&ov, &doc) != nil {
			return 89
		}
		defer toml.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("tbl")}, edit.val_int(7)); e != nil {
			return 90
		}
		res, cerr := toml.commit(&ov, .Toml_1_0, {reflow = true})
		if cerr != nil {
			return 91
		}
		defer edit.destroy_commit_result(&res)
		if !wu.contains(res.bytes, "dt = 1979-05-27T07:32:00Z") || !wu.contains(res.bytes, "tbl = 7") {
			return 92
		}
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := wu.bytes("[[items]]\nid = 1\n[[items]]\nid = 2\n[[items]]\nid = 3\n")
	path := [1]tape.Step{tape.Name("items")}
	r := toml.records_open(src, .Elements, .Toml_1_0, {}, path[:])
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := toml.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 95
	}
	return 0
}
