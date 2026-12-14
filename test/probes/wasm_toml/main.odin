package wasm_toml_probe

import "stury:formats/toml"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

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
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	src_10 := wu.bytes("name = \"stury\"\nn = 42\nflag = true\nvals = [1, 2, 3]\ndt = 1979-05-27T07:32:00Z\n")
	src_11 := wu.bytes("esc = \"\\e\\x41\"\nt = 07:32\ninl = {\n  a = 1,\n  b = 2,\n}\n")
	if rc := wu.check_validate(toml.validate, {
		{src = src_10, spec = .Toml_1_0, ok = true},
		{src = src_10, spec = .Toml_1_1, ok = true},
		{src = src_11, spec = .Toml_1_0},
		{src = src_11, spec = .Toml_1_1, ok = true},
		{src = wu.bytes("a = 1\na = 2\n"), spec = .Toml_1_0},
		{src = wu.bytes("vals = [1, 2\n"), spec = .Toml_1_1},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	src_find := wu.bytes("[[items]]\nname = \"a\"\nvals = [10, 20, 30]\n[[items]]\nname = \"b\"\nvals = [40, 50]\n")
	path := [?]tape.Step{tape.Name("items"), tape.Index(0), tape.Name("vals"), tape.Index(1)}
	if rc := wu.check_find(toml.find, {
		{src = src_find, path = path[:], spec = .Toml_1_0, want_str = "20"},
		{src = src_find, path = path[:], spec = .Toml_1_0, read = {stop_early = true}, opts = {dups = .First}, want_str = "20"},
		{src = src_find, path = {tape.Name("absent")}, spec = .Toml_1_0, want = .Missing},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan(toml.scan, wu.bytes("skip = { deep = [1, 2, 3] }\nvals = [10, 20, 30]\n"), .Toml_1_0, {tape.Name("vals"), tape.Index(2)}, 40, want_int = 30); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(toml.build, toml.write, wu.bytes("# keep\n\na = 1\ndt = 1979-05-27T07:32:00Z\n\n[tbl]\nb = [true, \"hi\"]\n"), .Toml_1_0, .Toml_1_0, 60); rc != 0 { return rc }
	if rc := wu.check_write(toml.build, toml.write, wu.bytes("t = 07:32\n"), .Toml_1_1, .Toml_1_0, 62, want_eq = wu.bytes("t = 07:32:00\n"), no_drop = false); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_edit_splice(
		toml.build, toml.commit_document,
		wu.bytes("# keep\nname = 'lit'\n[server]\nport = 8080\n"), .Toml_1_0, .Toml_1_0,
		{{path = {tape.Name("server"), tape.Name("port")}, val = edit.val_int(9090)}},
		{want_contains = {"# keep", "port = 9090"}, check_path = {tape.Name("server"), tape.Name("port")}, want_int = 9090},
		80,
	); rc != 0 { return rc }
	if rc := wu.check_edit_commit(
		toml.build, toml.commit,
		wu.bytes("dt = 1979-05-27T07:32:00Z\n[tbl]\nx = 1\n"), .Toml_1_0, .Toml_1_0,
		{{path = {tape.Name("tbl")}, val = edit.val_int(7)}},
		{want_contains = {"dt = 1979-05-27T07:32:00Z", "tbl = 7"}},
		88, eopts = {reflow = true},
	); rc != 0 { return rc }
	wu.reset()

	return wu.check_records_count(toml.records_open, toml.records_validate, wu.bytes("[[items]]\nid = 1\n[[items]]\nid = 2\n[[items]]\nid = 3\n"), .Elements, .Toml_1_0, 3, 95, path = {tape.Name("items")})
}

@(private = "file")
check_build :: proc() -> i32 {
	doc, err := toml.build(wu.bytes("# head\n\nname = 'stury'\nn = 0x2A\ndt = 1979-05-27T07:32:00Z\nday = 1979-05-27\n[tbl]\nk = [1, 2]\n"), .Toml_1_0)
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	n_idx, pres := tape.member(r, tape.ROOT, "n")
	if pres != .Found { return 21 }
	if !wu.node_int_eq(&doc, n_idx, 42) || toml.style(&doc, n_idx) != .Hex { return 22 }
	name_idx, npres := tape.member(r, tape.ROOT, "name")
	if npres != .Found || toml.style(&doc, name_idx) != .Single { return 23 }
	if !wu.node_text_eq(&doc, name_idx, "stury") { return 24 }
	dt_idx, dpres := tape.member(r, tape.ROOT, "dt")
	if dpres != .Found || toml.date_kind(&doc, dt_idx) != .Datetime { return 25 }
	day_idx, day_pres := tape.member(r, tape.ROOT, "day")
	if day_pres != .Found || toml.date_kind(&doc, day_idx) != .Local_Date { return 26 }
	if .Style not_in doc.present || .Tag not_in doc.present || len(doc.facts) == 0 { return 27 }
	return 0
}

@(private = "file")
check_typed :: proc() -> i32 {
	s: Sample
	if toml.unmarshal(wu.bytes("name = \"stury\"\nn = 42\nflag = true\nvals = [1, 2, 3]\n"), &s, .Toml_1_0) != nil { return 50 }
	if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 { return 51 }

	vals := [3]int{7, 8, 9}
	m := Sample{name = "wasm", n = 99, flag = true, vals = vals[:]}
	out, err := toml.marshal(&m, .Toml_1_0)
	if err != nil { return 70 }
	back: Sample
	if toml.unmarshal(out, &back, .Toml_1_0) != nil { return 71 }
	if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 { return 72 }
	return 0
}
