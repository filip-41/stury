package wasm_cbor_probe

import "base:runtime"
import "core:mem"
import "stury:cbor"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"

@(private = "file")
heap_buf: [2 * 1024 * 1024]u8

@(private = "file")
temp_buf: [512 * 1024]u8

@(private = "file")
TOLERANT :: cbor.Options{
	tolerate = {.Invalid_Utf8},
	budget   = {steps = 1 << 20},
}

@(private = "file")
Sample :: struct {
	name: string `cbor:"name"`,
	n:    int `cbor:"n"`,
	flag: bool `cbor:"flag"`,
	vals: []int `cbor:"vals"`,
}

// Freestanding WebAssembly runtime probe exercising `cbor` across `.Cbor`, `.Preferred`, `.Deterministic`,
// `.Length_First`, and tolerant mode. Returns 0 on pass or a non-zero code identifying the first failure.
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

	if rc := check_model(); rc != 0 {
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
check_validate :: proc() -> i32 {
	// {"n": 42, "flag": true, "name": "stury", "vals": [1, 2, 3]} — length-first deterministic key order ("n" < "flag" < "name" < "vals")
	src_det := [?]u8{
		0xA4,
		0x61, 'n', 0x18, 42,
		0x64, 'f', 'l', 'a', 'g', 0xF5,
		0x64, 'n', 'a', 'm', 'e', 0x65, 's', 't', 'u', 'r', 'y',
		0x64, 'v', 'a', 'l', 's', 0x83, 0x01, 0x02, 0x03,
	}
	// Non-preferred 2-byte encoding of 1: {"b": 1, "a": 1}
	src_non_pref := [?]u8{0xA2, 0x61, 'b', 0x18, 0x01, 0x61, 'a', 0x01}
	// Preferred but unsorted keys: {"bb": 1, "a": 2}
	src_pref := [?]u8{0xA2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x02}
	// Invalid UTF-8 in text string
	src_bad_utf8 := [?]u8{0x63, 'h', 'i', 0xFF}
	// Truncated array
	src_trunc := [?]u8{0x83, 0x01, 0x02}

	if cbor.validate(src_det[:], .Cbor) != nil {
		return 10
	}
	if cbor.validate(src_det[:], .Preferred) != nil {
		return 11
	}
	if cbor.validate(src_det[:], .Deterministic) != nil {
		return 12
	}
	if cbor.validate(src_det[:], .Length_First) != nil {
		return 13
	}
	if cbor.validate(src_non_pref[:], .Cbor) != nil {
		return 14
	}
	if cbor.validate(src_non_pref[:], .Preferred) == nil {
		return 15
	}
	if cbor.validate(src_pref[:], .Preferred) != nil {
		return 16
	}
	if cbor.validate(src_pref[:], .Deterministic) == nil {
		return 17
	}
	if cbor.validate(src_bad_utf8[:], .Cbor) == nil {
		return 18
	}
	if cbor.validate(src_bad_utf8[:], .Cbor, TOLERANT) != nil {
		return 19
	}
	if cbor.validate(src_trunc[:], .Cbor) == nil {
		return 20
	}
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	// {"name": "stury", "n": 42, "when": tag(0)("2013-03-21T20:04:00Z")}
	src := [?]u8{
		0xA3,
		0x64, 'n', 'a', 'm', 'e', 0x65, 's', 't', 'u', 'r', 'y',
		0x61, 'n', 0x18, 42,
		0x64, 'w', 'h', 'e', 'n', 0xC0, 0x74,
		'2', '0', '1', '3', '-', '0', '3', '-', '2', '1', 'T', '2', '0', ':', '0', '4', ':', '0', '0', 'Z',
	}
	doc, err := cbor.build(src[:], .Preferred)
	if err != nil {
		return 21
	}
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	n_idx, pres := tape.member(r, tape.ROOT, "n")
	if pres != .Found {
		return 22
	}
	num, nok := tape.node_number(&doc, n_idx)
	if !nok || num.kind != .Int || num.bits != 42 {
		return 23
	}
	if len(doc.facts) != 1 || doc.facts[0].kind != .Tag_Number {
		return 24
	}
	tn, tnok := tape.fact_number(&doc, doc.facts[0])
	if !tnok || tn.bits != 0 {
		return 25
	}
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	// {"name": "stury", "vals": [10, 20, 30]}
	src := [?]u8{
		0xA2,
		0x64, 'n', 'a', 'm', 'e', 0x65, 's', 't', 'u', 'r', 'y',
		0x64, 'v', 'a', 'l', 's', 0x83, 0x0A, 0x14, 0x18, 30,
	}
	path := [?]tape.Step{tape.Name("vals"), tape.Index(1)}
	missing := [?]tape.Step{tape.Name("absent")}

	a1, e1 := cbor.find(src[:], path[:], .Preferred)
	if e1 != nil || a1.outcome != .Found {
		return 30
	}
	num, nok := tape.node_number(cbor.as(.Preferred), src[:], tape.answer_node(a1))
	if !nok || num.kind != .Int || num.bits != 20 {
		return 31
	}
	am, em := cbor.find(src[:], missing[:], .Preferred)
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

	// {"skip": {"deep": [1, 2, 3]}, "vals": [10, 20, 30]}
	src := [?]u8{
		0xA2,
		0x64, 's', 'k', 'i', 'p', 0xA1, 0x64, 'd', 'e', 'e', 'p', 0x83, 0x01, 0x02, 0x03,
		0x64, 'v', 'a', 'l', 's', 0x83, 0x0A, 0x14, 0x18, 30,
	}
	doc, err := cbor.scan(src[:], &demand, .Cbor)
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
	src := [?]u8{
		0xA4,
		0x61, 'n', 0x18, 42,
		0x64, 'f', 'l', 'a', 'g', 0xF5,
		0x64, 'n', 'a', 'm', 'e', 0x65, 's', 't', 'u', 'r', 'y',
		0x64, 'v', 'a', 'l', 's', 0x83, 0x01, 0x02, 0x03,
	}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic, .Length_First}) {
		s: Sample
		if cbor.unmarshal(src[:], &s, spec) != nil {
			return 50 + i32(spec)
		}
		if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 {
			return 54 + i32(spec)
		}
	}
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	// {"bb": 1, "a": [true, "hi"]}
	src := [?]u8{0xA2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x82, 0xF5, 0x62, 'h', 'i'}
	doc, err := cbor.build(src[:], .Cbor)
	if err != nil {
		return 60
	}
	defer tape.destroy(&doc)

	out_c, _, werr := cbor.write(&doc, .Cbor)
	if werr != nil || !bytes_eq(out_c, src[:]) {
		return 61
	}
	out_d, _, derr := cbor.write(&doc, .Deterministic)
	if derr != nil || cbor.validate(out_d, .Deterministic) != nil {
		return 62
	}
	want_det := [?]u8{0xA2, 0x61, 'a', 0x82, 0xF5, 0x62, 'h', 'i', 0x62, 'b', 'b', 0x01}
	if !bytes_eq(out_d, want_det[:]) {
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
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic, .Length_First}) {
		out, err := cbor.marshal(&s, spec)
		if err != nil {
			return 70 + i32(spec)
		}
		if cbor.validate(out, spec) != nil {
			return 74 + i32(spec)
		}
		back: Sample
		if cbor.unmarshal(out, &back, spec) != nil {
			return 78 + i32(spec)
		}
		if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 {
			return 82 + i32(spec)
		}
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	// {"bb": 1, "a": 2}
	src := [?]u8{0xA2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x02}
	doc, err := cbor.build(src[:], .Cbor)
	if err != nil {
		return 90
	}
	defer tape.destroy(&doc)

	ov: cbor.Overlay
	if cbor.edit_init(&ov, &doc) != nil {
		return 91
	}
	defer cbor.edit_destroy(&ov)
	if _, e := edit.set_path(&ov, {tape.Name("a")}, edit.val_int(20)); e != nil {
		return 92
	}

	spliced, res, cerr := cbor.commit_document(&ov, .Deterministic)
	if cerr != nil {
		return 93
	}
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)

	want := [?]u8{0xA2, 0x61, 'a', 0x14, 0x62, 'b', 'b', 0x01}
	if !bytes_eq(res.bytes, want[:]) {
		return 94
	}
	an, apres := tape.member(tape.Reader{doc = &spliced}, tape.ROOT, "a")
	if apres != .Found {
		return 95
	}
	anum, anok := tape.node_number(&spliced, an)
	if !anok || anum.kind != .Int || anum.bits != 20 {
		return 96
	}
	return 0
}

@(private = "file")
check_model :: proc() -> i32 {
	m, cerr := model.compile(nil, Sample)
	if cerr != nil {
		return 100
	}
	defer model.destroy(&m)

	vals := [3]int{4, 5, 6}
	s := Sample{name = "mdl", n = 77, flag = true, vals = vals[:]}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic}) {
		enc, derr := cbor.dump(&m, &s, spec)
		if derr != nil || cbor.validate(enc, spec) != nil {
			return 101 + i32(spec)
		}
		back: Sample
		if cbor.load(&m, enc, &back, spec) != nil {
			return 104 + i32(spec)
		}
		if back.name != "mdl" || back.n != 77 || !back.flag || len(back.vals) != 3 || back.vals[2] != 6 {
			return 107 + i32(spec)
		}
	}
	return 0
}
