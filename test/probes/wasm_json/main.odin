package wasm_json_probe

import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import wu "stury:testkit/wasmutil"

@(private = "file")
TOLERANT :: json.Options{
	tolerate = {.Invalid_Utf8, .Non_Finite, .Lone_Surrogate},
	budget   = {steps = 1 << 20},
}

@(private = "file")
Sample :: struct {
	name: string `json:"name"`,
	n:    int    `json:"n"`,
	flag: bool   `json:"flag"`,
	vals: []int  `json:"vals"`,
}

@(private = "file")
Tolerant_Sample :: struct {
	text: string `json:"text"`,
	x:    f64    `json:"x"`,
}

// Freestanding WebAssembly runtime probe exercising `json` across `.Json`, `.Jsonc`, `.Json5`, and tolerant mode
// under both `tail-call` and `tail-call,simd128`. Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
make_tolerant_src :: proc(dst: []u8) -> []u8 {
	// `{"text":"hi\xFF\uD800","x":NaN}`
	return wu.bytes_with_byte(dst, `{"text":"hi`, 0xFF, `\uD800","x":NaN}`)
}

@(private = "file")
run_all :: proc() -> i32 {
	tol_buf: [64]u8
	src_tol := make_tolerant_src(tol_buf[:])

	src_json := wu.bytes(`{"name":"stury","n":42,"flag":true,"vals":[1,2,3]}`)
	src_jsonc := wu.bytes("{\n// comment\n\"name\": \"stury\", /* block */ \"n\": 42, \"flag\": true, \"vals\": [1, 2, 3,],\n}")
	src_json5 := wu.bytes("{/* j5 */ name: 'stury', n: 0x2A, flag: true, vals: [+1, 2, 3,],}")
	if rc := wu.check_validate(json.validate, {
		{src = src_json, spec = .Json, ok = true},
		{src = src_jsonc, spec = .Json},
		{src = src_jsonc, spec = .Jsonc, ok = true},
		{src = src_json5, spec = .Jsonc},
		{src = src_json5, spec = .Json5, ok = true},
		{src = src_tol, spec = .Json},
		{src = src_tol, spec = .Json, ok = true, opts = TOLERANT},
		{src = src_tol, spec = .Jsonc, ok = true, opts = TOLERANT},
		{src = src_tol, spec = .Json5, ok = true, opts = TOLERANT},
		{src = wu.bytes(`{"unclosed": [1, 2`), spec = .Json},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(src_tol); rc != 0 { return rc }
	wu.reset()

	path := [?]tape.Step{tape.Name("vals"), tape.Index(1)}
	src_find := wu.bytes(`{"name":"stury","vals":[10,20,30]}`)
	if rc := wu.check_find(json.find, {
		{src = src_find, path = path[:], spec = .Json, want_str = "20"},
		{src = src_find, path = {tape.Name("absent")}, spec = .Json, want = .Missing},
		{src = wu.bytes(`{/* c */ "vals": [10, /* mid */ 20, 30,]}`), path = path[:], spec = .Jsonc, want_str = "20"},
		{src = wu.bytes(`{vals: [10, 0x14, 30,],}`), path = path[:], spec = .Json5, want_str = "0x14"},
		{src = src_tol, path = {tape.Name("x")}, spec = .Json, opts = TOLERANT, want_str = "NaN"},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_scan_ints(json.scan, {tape.Name("vals"), tape.Index(2)}, {
		{src = wu.bytes(`{"skip":{"deep":[1,2,3]},"vals":[10,20,30]}`), spec = .Json, want = 30},
		{src = wu.bytes(`{/* skip */ "vals": [10, 20, 30,],}`), spec = .Jsonc, want = 30},
		{src = wu.bytes(`{skip: 'ignored', vals: [10, 20, 30,],}`), spec = .Json5, want = 30},
	}, 40); rc != 0 { return rc }
	if rc := wu.check_scan(json.scan, src_tol, .Json, {tape.Name("x")}, 47, opts = TOLERANT); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(src_tol); rc != 0 { return rc }
	wu.reset()

	src_w := wu.bytes(`{"a":1,"b":[true,"hi"]}`)
	if rc := wu.check_write(json.build, json.write, src_w, .Json, .Json, 60, no_drop = false); rc != 0 { return rc }
	if rc := wu.check_write(json.build, json.write, src_w, .Json, .Json, 61, wopts = {indent = 2}, no_drop = false, validate_fn = json.validate); rc != 0 { return rc }
	if rc := wu.check_write(json.build, json.write, wu.bytes("{\n  // keep\n  \"a\": 1\n}\n"), .Jsonc, .Jsonc, 63, needles = {"// keep"}, wopts = {indent = 2}, no_drop = false, validate_fn = json.validate); rc != 0 { return rc }
	if rc := wu.check_write(json.build, json.write, wu.bytes("{\n  /* j5 */\n  a: 'hi'\n}\n"), .Json5, .Json5, 65, needles = {"/* j5 */"}, wopts = {indent = 2}, no_drop = false, validate_fn = json.validate); rc != 0 { return rc }
	wu.reset()

	return check_edit()
}

@(private = "file")
check_build :: proc(src_tol: []u8) -> i32 {
	if rc := wu.check_build(json.build, wu.bytes(`{"name":"stury","n":42,"flag":true,"vals":[1,2,3]}`), .Json, 20, {tape.Name("n")}, want_int = 42); rc != 0 { return rc }
	docc, cerr := json.build(wu.bytes("{\n// keep\n\"name\": \"stury\",\n\"n\": 42,\n}"), .Jsonc)
	if cerr != nil { return 23 }
	defer tape.destroy(&docc)
	if len(docc.facts) == 0 { return 24 }

	doc5, err5 := json.build(wu.bytes("{// j5\nname: 'stury', n: 0x2A,}"), .Json5)
	if err5 != nil { return 25 }
	defer tape.destroy(&doc5)
	if !wu.path_text_eq(&doc5, "stury", tape.Name("name")) { return 26 }
	if !wu.path_int_eq(&doc5, 42, tape.Name("n")) { return 28 }
	return wu.check_build(json.build, src_tol, .Json, 29, opts = TOLERANT)
}

@(private = "file")
check_typed :: proc(src_tol: []u8) -> i32 {
	specs := [3]json.Spec{.Json, .Jsonc, .Json5}
	srcs := [3][]u8{
		wu.bytes(`{"name":"stury","n":42,"flag":true,"vals":[1,2,3]}`),
		wu.bytes(`{/* hdr */ "name": "stury", "n": 42, "flag": true, "vals": [1, 2, 3,],}`),
		wu.bytes(`{name: 'stury', n: 0x2A, flag: true, vals: [+1, 2, 3,],}`),
	}
	for i in 0 ..< 3 {
		s: Sample
		if json.unmarshal(srcs[i], &s, specs[i]) != nil { return i32(50 + i) }
		if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 { return i32(53 + i) }
	}
	ts: Tolerant_Sample
	if json.unmarshal(src_tol, &ts, .Json, opts = TOLERANT) != nil { return 56 }
	if len(ts.text) == 0 || ts.x == ts.x { return 57 }

	vals := [3]int{7, 8, 9}
	s := Sample{name = "wasm", n = 99, flag = true, vals = vals[:]}
	out, err := json.marshal(&s)
	if err != nil { return 70 }
	if !wu.eq(out, `{"name":"wasm","n":99,"flag":true,"vals":[7,8,9]}`) { return 71 }
	pretty, perr := json.marshal(&s, {indent = 2})
	if perr != nil { return 72 }
	back: Sample
	if json.unmarshal(pretty, &back, .Json) != nil { return 73 }
	if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 { return 74 }
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	// .Json: commit + commit_document on the same overlay
	{
		doc, err := json.build(wu.bytes(`{"a": 1, "b": 2}`), .Json)
		if err != nil { return 80 }
		defer tape.destroy(&doc)
		ov: json.Overlay
		if json.edit_init(&ov, &doc) != nil { return 81 }
		defer json.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(20)); e != nil { return 82 }
		if _, e := edit.set_path(&ov, {tape.Name("c")}, edit.val_string("ok")); e != nil { return 83 }
		res, cerr := json.commit(&ov, .Json)
		if cerr != nil { return 84 }
		defer edit.destroy_commit_result(&res)
		if !wu.eq(res.bytes, `{"a": 1, "b": 20, "c": "ok"}`) { return 85 }
		spliced, res2, derr := json.commit_document(&ov, .Json)
		if derr != nil { return 86 }
		defer tape.destroy(&spliced)
		defer edit.destroy_commit_result(&res2)
		if !wu.path_int_eq(&spliced, 20, tape.Name("b")) { return 87 }
	}
	if rc := wu.check_edit_commit(
		json.build, json.commit,
		wu.bytes("{\n  // stay\n  \"a\": 1,\n  \"b\": 2\n}\n"), .Jsonc, .Jsonc,
		{{path = {tape.Name("a")}, val = edit.val_int(9)}},
		{want_contains = {"// stay", `"a": 9`}},
		89, validate_fn = json.validate,
	); rc != 0 { return rc }

	return wu.check_edit_splice(
		json.build, json.commit_document,
		wu.bytes(`{a: 'one', b: 2}`), .Json5, .Json5,
		{{path = {tape.Name("b")}, val = edit.val_int(22)}},
		{want_bytes = wu.bytes(`{a: 'one', b: 22}`), check_path = {tape.Name("b")}, want_int = 22},
		95,
	)
}
