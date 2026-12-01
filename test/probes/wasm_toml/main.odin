package wasm_toml_probe

import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:toml"

@(private = "file")
heap_buf: [2 * 1024 * 1024]u8

@(private = "file")
temp_buf: [512 * 1024]u8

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
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_records(); rc != 0 {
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
check_validate :: proc() -> i32 {
	src_10 := transmute([]u8)string("name = \"stury\"\nn = 42\nflag = true\nvals = [1, 2, 3]\ndt = 1979-05-27T07:32:00Z\n")
	src_11 := transmute([]u8)string("esc = \"\\e\\x41\"\nt = 07:32\ninl = {\n  a = 1,\n  b = 2,\n}\n")
	bad_dup := transmute([]u8)string("a = 1\na = 2\n")
	bad_open := transmute([]u8)string("vals = [1, 2\n")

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
	src := transmute([]u8)string("# head\n\nname = 'stury'\nn = 0x2A\ndt = 1979-05-27T07:32:00Z\nday = 1979-05-27\n[tbl]\nk = [1, 2]\n")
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
	num, nok := tape.node_number(&doc, n_idx)
	if !nok || num.kind != .Int || num.bits != 42 || toml.style(&doc, n_idx) != .Hex {
		return 22
	}

	name_idx, npres := tape.member(r, tape.ROOT, "name")
	if npres != .Found || toml.style(&doc, name_idx) != .Single {
		return 23
	}
	buf: [32]u8
	s, sok := tape.node_text(&doc, name_idx, buf[:])
	if !sok || s != "stury" {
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
	src := transmute([]u8)string("[[items]]\nname = \"a\"\nvals = [10, 20, 30]\n[[items]]\nname = \"b\"\nvals = [40, 50]\n")
	path := [?]tape.Step{tape.Name("items"), tape.Index(0), tape.Name("vals"), tape.Index(1)}
	missing := [?]tape.Step{tape.Name("absent")}

	a1, e1 := toml.find(src, path[:], .Toml_1_0)
	if e1 != nil || a1.outcome != .Found || !bytes_eq(src[a1.lo:a1.hi], transmute([]u8)string("20")) {
		return 30
	}
	a2, e2 := toml.find(src, path[:], .Toml_1_0, {stop_early = true}, {dups = .First})
	if e2 != nil || a2.outcome != .Found || !bytes_eq(src[a2.lo:a2.hi], transmute([]u8)string("20")) {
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
	path := [?]tape.Step{tape.Name("vals"), tape.Index(2)}
	paths := [1][]tape.Step{path[:]}
	demand, derr := tape.demand_of(paths[:])
	if derr != nil {
		return 40
	}
	defer tape.destroy(&demand)

	src := transmute([]u8)string("skip = { deep = [1, 2, 3] }\nvals = [10, 20, 30]\n")
	doc, err := toml.scan(src, &demand, .Toml_1_0)
	if err != nil {
		return 41
	}
	defer tape.destroy(&doc)

	ni, pres, _ := tape.answer(tape.Reader{doc = &doc}, 0, 0)
	if pres != .Found {
		return 42
	}
	num, nok := tape.node_number(&doc, ni)
	if !nok || num.kind != .Int || num.bits != 30 {
		return 43
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := transmute([]u8)string("name = \"stury\"\nn = 42\nflag = true\nvals = [1, 2, 3]\n")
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
	src := transmute([]u8)string("# keep\n\na = 1\ndt = 1979-05-27T07:32:00Z\n\n[tbl]\nb = [true, \"hi\"]\n")
	doc, err := toml.build(src, .Toml_1_0)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := toml.write(&doc, .Toml_1_0)
	if werr != nil || dropped != {} || !bytes_eq(out, src) {
		return 61
	}

	// TOML 1.1 no-seconds time upgrades cleanly to TOML 1.0
	src11 := transmute([]u8)string("t = 07:32\n")
	doc11, err11 := toml.build(src11, .Toml_1_1)
	if err11 != nil {
		return 62
	}
	defer tape.destroy(&doc11)
	out10, _, werr10 := toml.write(&doc11, .Toml_1_0)
	if werr10 != nil || !bytes_eq(out10, transmute([]u8)string("t = 07:32:00\n")) {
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
		src := transmute([]u8)string("# keep\nname = 'lit'\n[server]\nport = 8080\n")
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
		if !bytes_contains(res.bytes, transmute([]u8)string("# keep")) || !bytes_contains(res.bytes, transmute([]u8)string("port = 9090")) {
			return 84
		}
		srv, sp := tape.member(tape.Reader{doc = &spliced}, tape.ROOT, "server")
		if sp != .Found {
			return 85
		}
		pn, pp := tape.member(tape.Reader{doc = &spliced}, srv, "port")
		if pp != .Found {
			return 86
		}
		pnum, pok := tape.node_number(&spliced, pn)
		if !pok || pnum.kind != .Int || pnum.bits != 9090 {
			return 87
		}
	}

	// Full reflow preserves datetimes
	{
		src := transmute([]u8)string("dt = 1979-05-27T07:32:00Z\n[tbl]\nx = 1\n")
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
		if !bytes_contains(res.bytes, transmute([]u8)string("dt = 1979-05-27T07:32:00Z")) || !bytes_contains(res.bytes, transmute([]u8)string("tbl = 7")) {
			return 92
		}
	}
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := transmute([]u8)string("[[items]]\nid = 1\n[[items]]\nid = 2\n[[items]]\nid = 3\n")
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
