package wasm_json_probe

import "base:runtime"
import "core:mem"
import "stury:json"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

@(private = "file")
heap_buf: [2 * 1024 * 1024]u8

@(private = "file")
temp_buf: [512 * 1024]u8

@(private = "file")
TOLERANT :: json.Options{
	tolerate = {.Invalid_Utf8, .Non_Finite, .Lone_Surrogate},
	budget   = {steps = 1 << 20},
}

@(private = "file")
Sample :: struct {
	name: string `json:"name"`,
	n:    int `json:"n"`,
	flag: bool `json:"flag"`,
	vals: []int `json:"vals"`,
}

@(private = "file")
Tolerant_Sample :: struct {
	text: string `json:"text"`,
	x:    f64 `json:"x"`,
}

// Freestanding WebAssembly runtime probe exercising `json` across `.Json`, `.Jsonc`, `.Json5`, and tolerant mode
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
	// `{"text":"hi\xFF\uD800","x":NaN}`
	prefix := `{"text":"hi`
	suffix := `\uD800","x":NaN}`
	n := 0
	for i in 0 ..< len(prefix) {
		dst[n] = prefix[i]
		n += 1
	}
	dst[n] = 0xFF
	n += 1
	for i in 0 ..< len(suffix) {
		dst[n] = suffix[i]
		n += 1
	}
	return dst[:n]
}

@(private = "file")
check_validate :: proc() -> i32 {
	src_json := transmute([]u8)string(`{"name":"stury","n":42,"flag":true,"vals":[1,2,3]}`)
	src_jsonc := transmute([]u8)string("{\n// comment\n\"name\": \"stury\", /* block */ \"n\": 42, \"flag\": true, \"vals\": [1, 2, 3,],\n}")
	src_json5 := transmute([]u8)string("{/* j5 */ name: 'stury', n: 0x2A, flag: true, vals: [+1, 2, 3,],}")
	tol_buf: [64]u8
	src_tol := make_tolerant_src(tol_buf[:])

	if json.validate(src_json, .Json) != nil {
		return 10
	}
	if json.validate(src_jsonc, .Json) == nil {
		return 11
	}
	if json.validate(src_jsonc, .Jsonc) != nil {
		return 12
	}
	if json.validate(src_json5, .Jsonc) == nil {
		return 13
	}
	if json.validate(src_json5, .Json5) != nil {
		return 14
	}
	if json.validate(src_tol, .Json) == nil {
		return 15
	}
	if json.validate(src_tol, .Json, TOLERANT) != nil {
		return 16
	}
	if json.validate(src_tol, .Jsonc, TOLERANT) != nil {
		return 17
	}
	if json.validate(src_tol, .Json5, TOLERANT) != nil {
		return 18
	}
	if json.validate(transmute([]u8)string(`{"unclosed": [1, 2`), .Json) == nil {
		return 19
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src_json := transmute([]u8)string(`{"name":"stury","n":42,"flag":true,"vals":[1,2,3]}`)
	src_jsonc := transmute([]u8)string("{\n// keep\n\"name\": \"stury\",\n\"n\": 42,\n}")
	src_json5 := transmute([]u8)string("{// j5\nname: 'stury', n: 0x2A,}")
	tol_buf: [64]u8
	src_tol := make_tolerant_src(tol_buf[:])

	// .Json
	doc, err := json.build(src_json, .Json)
	if err != nil {
		return 20
	}
	defer tape.destroy(&doc)
	n_idx, pres := tape.member(tape.Reader{doc = &doc}, tape.ROOT, "n")
	if pres != .Found {
		return 21
	}
	num, nok := tape.node_number(&doc, n_idx)
	if !nok || num.kind != .Int || num.bits != 42 {
		return 22
	}

	// .Jsonc with comment fact
	docc, cerr := json.build(src_jsonc, .Jsonc)
	if cerr != nil {
		return 23
	}
	defer tape.destroy(&docc)
	if len(docc.facts) == 0 {
		return 24
	}

	// .Json5 with unquoted key, single-quoted string, hex number
	doc5, err5 := json.build(src_json5, .Json5)
	if err5 != nil {
		return 25
	}
	defer tape.destroy(&doc5)
	r5 := tape.Reader{doc = &doc5}
	name5, pres5 := tape.member(r5, tape.ROOT, "name")
	if pres5 != .Found {
		return 26
	}
	buf: [32]u8
	s5, sok5 := tape.node_text(&doc5, name5, buf[:])
	if !sok5 || s5 != "stury" {
		return 27
	}
	n5, npres5 := tape.member(r5, tape.ROOT, "n")
	if npres5 != .Found {
		return 28
	}
	num5, n5ok := tape.node_number(&doc5, n5)
	if !n5ok || num5.kind != .Int || num5.bits != 42 {
		return 29
	}

	// Tolerant build
	doct, terr := json.build(src_tol, .Json, TOLERANT)
	if terr != nil {
		return 29
	}
	defer tape.destroy(&doct)
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	path := [?]tape.Step{tape.Name("vals"), tape.Index(1)}
	missing := [?]tape.Step{tape.Name("absent")}

	src_json := transmute([]u8)string(`{"name":"stury","vals":[10,20,30]}`)
	src_jsonc := transmute([]u8)string(`{/* c */ "vals": [10, /* mid */ 20, 30,]}`)
	src_json5 := transmute([]u8)string(`{vals: [10, 0x14, 30,],}`)
	tol_buf: [64]u8
	src_tol := make_tolerant_src(tol_buf[:])

	a1, e1 := json.find(src_json, path[:], .Json)
	if e1 != nil || a1.outcome != .Found || !bytes_eq(src_json[a1.lo:a1.hi], transmute([]u8)string("20")) {
		return 30
	}
	am, em := json.find(src_json, missing[:], .Json)
	if em != nil || am.outcome != .Missing {
		return 31
	}

	a2, e2 := json.find(src_jsonc, path[:], .Jsonc)
	if e2 != nil || a2.outcome != .Found || !bytes_eq(src_jsonc[a2.lo:a2.hi], transmute([]u8)string("20")) {
		return 32
	}

	a3, e3 := json.find(src_json5, path[:], .Json5)
	if e3 != nil || a3.outcome != .Found || !bytes_eq(src_json5[a3.lo:a3.hi], transmute([]u8)string("0x14")) {
		return 33
	}

	tol_path := [?]tape.Step{tape.Name("x")}
	a4, e4 := json.find(src_tol, tol_path[:], .Json, opts = TOLERANT)
	if e4 != nil || a4.outcome != .Found || !bytes_eq(src_tol[a4.lo:a4.hi], transmute([]u8)string("NaN")) {
		return 34
	}
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	path := [?]tape.Step{tape.Name("vals"), tape.Index(2)}
	paths := [1][]tape.Step{path[:]}
	demand, derr := tape.demand_of(paths[:])
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src_json := transmute([]u8)string(`{"skip":{"deep":[1,2,3]},"vals":[10,20,30]}`)
	src_jsonc := transmute([]u8)string(`{/* skip */ "vals": [10, 20, 30,],}`)
	src_json5 := transmute([]u8)string(`{skip: 'ignored', vals: [10, 20, 30,],}`)

	specs := [3]json.Spec{.Json, .Jsonc, .Json5}
	srcs := [3][]u8{src_json, src_jsonc, src_json5}
	for i in 0 ..< 3 {
		doc, err := json.scan(srcs[i], &demand, specs[i])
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

	// Tolerant scan
	tol_buf: [64]u8
	src_tol := make_tolerant_src(tol_buf[:])
	tol_path := [?]tape.Step{tape.Name("x")}
	tol_paths := [1][]tape.Step{tol_path[:]}
	td, tderr := tape.demand_of(tol_paths[:])
	if tderr != nil {
		return 49
	}
	defer tape.destroy(&td)
	tdoc, terr := json.scan(src_tol, &td, .Json, opts = TOLERANT)
	if terr != nil {
		return 49
	}
	defer tape.destroy(&tdoc)
	_, tpres, _ := tape.answer(tape.Reader{doc = &tdoc}, 0, 0)
	if tpres != .Found {
		return 49
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src_json := transmute([]u8)string(`{"name":"stury","n":42,"flag":true,"vals":[1,2,3]}`)
	src_jsonc := transmute([]u8)string(`{/* hdr */ "name": "stury", "n": 42, "flag": true, "vals": [1, 2, 3,],}`)
	src_json5 := transmute([]u8)string(`{name: 'stury', n: 0x2A, flag: true, vals: [+1, 2, 3,],}`)

	specs := [3]json.Spec{.Json, .Jsonc, .Json5}
	srcs := [3][]u8{src_json, src_jsonc, src_json5}
	for i in 0 ..< 3 {
		s: Sample
		if json.unmarshal(srcs[i], &s, specs[i]) != nil {
			return i32(50 + i)
		}
		if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 {
			return i32(53 + i)
		}
	}

	tol_buf: [64]u8
	src_tol := make_tolerant_src(tol_buf[:])
	ts: Tolerant_Sample
	if json.unmarshal(src_tol, &ts, .Json, opts = TOLERANT) != nil {
		return 56
	}
	if len(ts.text) == 0 || ts.x == ts.x {
		return 57
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	// .Json compact + pretty
	src_json := transmute([]u8)string(`{"a":1,"b":[true,"hi"]}`)
	doc, err := json.build(src_json, .Json)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out_j, _, werr := json.write(&doc, .Json)
	if werr != nil || !bytes_eq(out_j, src_json) {
		return 61
	}
	out_p, _, perr := json.write(&doc, .Json, {indent = 2})
	if perr != nil || json.validate(out_p, .Json) != nil {
		return 62
	}

	// .Jsonc preserves comment
	src_jsonc := transmute([]u8)string("{\n  // keep\n  \"a\": 1\n}\n")
	docc, cerr := json.build(src_jsonc, .Jsonc)
	if cerr != nil {
		return 63
	}
	defer tape.destroy(&docc)
	out_c, _, wcerr := json.write(&docc, .Jsonc, {indent = 2})
	if wcerr != nil || !bytes_contains(out_c, transmute([]u8)string("// keep")) || json.validate(out_c, .Jsonc) != nil {
		return 64
	}

	// .Json5 preserves comment and validates as JSON5
	src_json5 := transmute([]u8)string("{\n  /* j5 */\n  a: 'hi'\n}\n")
	doc5, err5 := json.build(src_json5, .Json5)
	if err5 != nil {
		return 65
	}
	defer tape.destroy(&doc5)
	out_5, _, w5err := json.write(&doc5, .Json5, {indent = 2})
	if w5err != nil || !bytes_contains(out_5, transmute([]u8)string("/* j5 */")) || json.validate(out_5, .Json5) != nil {
		return 66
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
	out, err := json.marshal(&s)
	if err != nil {
		return 70
	}
	expected := transmute([]u8)string(`{"name":"wasm","n":99,"flag":true,"vals":[7,8,9]}`)
	if !bytes_eq(out, expected) {
		return 71
	}

	pretty, perr := json.marshal(&s, {indent = 2})
	if perr != nil {
		return 72
	}
	back: Sample
	if json.unmarshal(pretty, &back, .Json) != nil {
		return 73
	}
	if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 {
		return 74
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	// .Json: commit + commit_document
	{
		src := transmute([]u8)string(`{"a": 1, "b": 2}`)
		doc, err := json.build(src, .Json)
		if err != nil {
			return 80
		}
		defer tape.destroy(&doc)

		ov: json.Overlay
		if json.edit_init(&ov, &doc) != nil {
			return 81
		}
		defer json.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(20)); e != nil {
			return 82
		}
		if _, e := edit.set_path(&ov, {tape.Name("c")}, edit.val_string("ok")); e != nil {
			return 83
		}

		res, cerr := json.commit(&ov, .Json)
		if cerr != nil {
			return 84
		}
		defer edit.destroy_commit_result(&res)
		if !bytes_eq(res.bytes, transmute([]u8)string(`{"a": 1, "b": 20, "c": "ok"}`)) {
			return 85
		}

		spliced, res2, derr := json.commit_document(&ov, .Json)
		if derr != nil {
			return 86
		}
		defer tape.destroy(&spliced)
		defer edit.destroy_commit_result(&res2)
		bn, bpres := tape.member(tape.Reader{doc = &spliced}, tape.ROOT, "b")
		if bpres != .Found {
			return 87
		}
		bnum, bnok := tape.node_number(&spliced, bn)
		if !bnok || bnum.kind != .Int || bnum.bits != 20 {
			return 88
		}
	}

	// .Jsonc: comment preserved through commit
	{
		src := transmute([]u8)string("{\n  // stay\n  \"a\": 1,\n  \"b\": 2\n}\n")
		doc, err := json.build(src, .Jsonc)
		if err != nil {
			return 89
		}
		defer tape.destroy(&doc)

		ov: json.Overlay
		if json.edit_init(&ov, &doc) != nil {
			return 90
		}
		defer json.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(9)); e != nil {
			return 91
		}

		res, cerr := json.commit(&ov, .Jsonc)
		if cerr != nil {
			return 92
		}
		defer edit.destroy_commit_result(&res)
		if !bytes_contains(res.bytes, transmute([]u8)string("// stay")) || !bytes_contains(res.bytes, transmute([]u8)string(`"a": 9`)) {
			return 93
		}
		if json.validate(res.bytes, .Jsonc) != nil {
			return 94
		}
	}

	// .Json5: unquoted keys / single quotes preserved through commit_document
	{
		src := transmute([]u8)string(`{a: 'one', b: 2}`)
		doc, err := json.build(src, .Json5)
		if err != nil {
			return 95
		}
		defer tape.destroy(&doc)

		ov: json.Overlay
		if json.edit_init(&ov, &doc) != nil {
			return 96
		}
		defer json.edit_destroy(&ov)
		if _, e := edit.set_path(&ov, {tape.Name("b")}, edit.val_int(22)); e != nil {
			return 97
		}

		spliced, res, derr := json.commit_document(&ov, .Json5)
		if derr != nil {
			return 98
		}
		defer tape.destroy(&spliced)
		defer edit.destroy_commit_result(&res)
		if !bytes_eq(res.bytes, transmute([]u8)string(`{a: 'one', b: 22}`)) {
			return 99
		}
		bn, bpres := tape.member(tape.Reader{doc = &spliced}, tape.ROOT, "b")
		if bpres != .Found {
			return 100
		}
		bnum, bnok := tape.node_number(&spliced, bn)
		if !bnok || bnum.kind != .Int || bnum.bits != 22 {
			return 101
		}
	}
	return 0
}
