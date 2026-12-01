package wasm_yaml_probe

import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:yaml"

@(private = "file")
heap_buf: [2 * 1024 * 1024]u8

@(private = "file")
temp_buf: [512 * 1024]u8

@(private = "file")
Sample :: struct {
	name: string `yaml:"name"`,
	n:    int    `yaml:"n"`,
	flag: bool   `yaml:"flag"`,
	vals: []int  `yaml:"vals"`,
}

// Freestanding WebAssembly runtime probe exercising `yaml` across `.Yaml_1_2` and `.Yaml_Merge`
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
	src := transmute([]u8)string("name: stury\nn: 42\nflag: true\nvals:\n  - 1\n  - 2\n  - 3\n")
	merge := transmute([]u8)string("base: &b\n  k: 1\nchild:\n  <<: *b\n  m: 2\n")
	bad_tab := transmute([]u8)string("a:\n\tb: 1\n")
	bad_open := transmute([]u8)string("vals: [1, 2\n")

	if yaml.validate(src, .Yaml_1_2) != nil {
		return 10
	}
	if yaml.validate(merge, .Yaml_Merge) != nil {
		return 11
	}
	if yaml.validate(bad_tab, .Yaml_1_2) == nil {
		return 12
	}
	if yaml.validate(bad_open, .Yaml_1_2) == nil {
		return 13
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := transmute([]u8)string("# head\n\nname: 'stury'\nn: 0x2A\nlit: |2\n  hello\nflow: [1, 2]\n")
	doc, err := yaml.build(src, .Yaml_1_2)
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
	if !nok || num.kind != .Int || num.bits != 42 || yaml.style(&doc, n_idx) != .Hex {
		return 22
	}

	name_idx, npres := tape.member(r, tape.ROOT, "name")
	if npres != .Found || yaml.style(&doc, name_idx) != .Single {
		return 23
	}
	buf: [32]u8
	s, sok := tape.node_text(&doc, name_idx, buf[:])
	if !sok || s != "stury" {
		return 24
	}

	lit_idx, lpres := tape.member(r, tape.ROOT, "lit")
	if lpres != .Found || yaml.style(&doc, lit_idx) != .Literal {
		return 25
	}
	ls, lsok := tape.node_text(&doc, lit_idx, buf[:])
	if !lsok || ls != "hello\n" {
		return 26
	}

	flow_idx, fpres := tape.member(r, tape.ROOT, "flow")
	if fpres != .Found || yaml.style(&doc, flow_idx) != .Flow {
		return 27
	}
	if .Styles not_in doc.flags || .Style not_in doc.present || len(doc.facts) == 0 {
		return 28
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := transmute([]u8)string("items:\n  - name: a\n    vals: [10, 20, 30]\n  - name: b\n    vals: [40, 50]\n")
	path := [?]tape.Step{tape.Name("items"), tape.Index(0), tape.Name("vals"), tape.Index(1)}
	missing := [?]tape.Step{tape.Name("absent")}

	a1, e1 := yaml.find(src, path[:], .Yaml_1_2)
	if e1 != nil || a1.outcome != .Found || !bytes_eq(src[a1.lo:a1.hi], transmute([]u8)string("20")) {
		return 30
	}
	a2, e2 := yaml.find(src, path[:], .Yaml_1_2, {stop_early = true}, {dups = .First})
	if e2 != nil || a2.outcome != .Found || !bytes_eq(src[a2.lo:a2.hi], transmute([]u8)string("20")) {
		return 31
	}
	am, em := yaml.find(src, missing[:], .Yaml_1_2)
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

	src := transmute([]u8)string("skip:\n  deep: [1, 2, 3]\nvals:\n  - 10\n  - 20\n  - 30\n")
	doc, err := yaml.scan(src, &demand, .Yaml_1_2)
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
	src := transmute([]u8)string("name: stury\nn: 42\nflag: true\nvals: [1, 2, 3]\n")
	s: Sample
	if yaml.unmarshal(src, &s, .Yaml_1_2) != nil {
		return 50
	}
	if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 {
		return 51
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := transmute([]u8)string("# keep\n\na: 1\ntbl:\n  b:\n    - true\n    - hi\n")
	doc, err := yaml.build(src, .Yaml_1_2)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out, dropped, werr := yaml.write(&doc, .Yaml_1_2, {indent = 2})
	if werr != nil || dropped != {} || !bytes_contains(out, transmute([]u8)string("# keep")) || !bytes_contains(out, transmute([]u8)string("a: 1")) {
		return 61
	}

	flow_out, _, ferr := yaml.write(&doc, .Yaml_1_2)
	if ferr != nil || !bytes_contains(flow_out, transmute([]u8)string("{a: 1")) {
		return 62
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
	out, err := yaml.marshal(&s, .Yaml_1_2, {indent = 2})
	if err != nil {
		return 70
	}
	back: Sample
	if yaml.unmarshal(out, &back, .Yaml_1_2) != nil {
		return 71
	}
	if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 {
		return 72
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	src := transmute([]u8)string("# keep\nname: 'lit'\nserver:\n  port: 8080\n")
	doc, err := yaml.build(src, .Yaml_1_2)
	if err != nil {
		return 80
	}
	defer tape.destroy(&doc)

	ov: yaml.Overlay
	if yaml.edit_init(&ov, &doc) != nil {
		return 81
	}
	defer yaml.edit_destroy(&ov)
	if _, e := edit.set_path(&ov, {tape.Name("server"), tape.Name("port")}, edit.val_int(9090)); e != nil {
		return 82
	}
	spliced, res, derr := yaml.commit_document(&ov, .Yaml_1_2)
	if derr != nil {
		return 83
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	if !bytes_contains(res.bytes, transmute([]u8)string("# keep")) || !bytes_contains(res.bytes, transmute([]u8)string("port: 9090")) {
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
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	src := transmute([]u8)string("---\nid: 1\n---\nid: 2\n---\nid: 3\n")
	r := yaml.records_open(src, .Concatenated, .Yaml_1_2)
	defer tape.destroy(&r)

	recs: [4]tape.Record
	n := yaml.records_validate(&r, recs[:])
	if n != 0 || r.index != 3 || r.err != nil {
		return 95
	}
	return 0
}
