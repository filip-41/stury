package wasm_cbor_probe

import "stury:formats/cbor"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import wu "stury:testkit/wasmutil"

@(private = "file")
TOLERANT :: cbor.Options{
	tolerate = {.Invalid_Utf8},
	budget   = {steps = 1 << 20},
}

@(private = "file")
Sample :: struct {
	name: string `cbor:"name"`,
	n:    int    `cbor:"n"`,
	flag: bool   `cbor:"flag"`,
	vals: []int  `cbor:"vals"`,
}

// Freestanding WebAssembly runtime probe exercising `cbor` across `.Cbor`, `.Preferred`, `.Deterministic`,
// `.Length_First`, and tolerant mode. Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	// {"n": 42, "flag": true, "name": "stury", "vals": [1, 2, 3]} — length-first deterministic key order
	src_det := [?]u8{
		0xA4,
		0x61, 'n', 0x18, 42,
		0x64, 'f', 'l', 'a', 'g', 0xF5,
		0x64, 'n', 'a', 'm', 'e', 0x65, 's', 't', 'u', 'r', 'y',
		0x64, 'v', 'a', 'l', 's', 0x83, 0x01, 0x02, 0x03,
	}
	src_non_pref := [?]u8{0xA2, 0x61, 'b', 0x18, 0x01, 0x61, 'a', 0x01}
	src_pref := [?]u8{0xA2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x02}
	src_bad_utf8 := [?]u8{0x63, 'h', 'i', 0xFF}
	src_trunc := [?]u8{0x83, 0x01, 0x02}
	if rc := wu.check_validate(cbor.validate, {
		{src = src_det[:], spec = .Cbor, ok = true},
		{src = src_det[:], spec = .Preferred, ok = true},
		{src = src_det[:], spec = .Deterministic, ok = true},
		{src = src_det[:], spec = .Length_First, ok = true},
		{src = src_non_pref[:], spec = .Cbor, ok = true},
		{src = src_non_pref[:], spec = .Preferred},
		{src = src_pref[:], spec = .Preferred, ok = true},
		{src = src_pref[:], spec = .Deterministic},
		{src = src_bad_utf8[:], spec = .Cbor},
		{src = src_bad_utf8[:], spec = .Cbor, ok = true, opts = TOLERANT},
		{src = src_trunc[:], spec = .Cbor},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(); rc != 0 { return rc }
	wu.reset()

	// {"name": "stury", "vals": [10, 20, 30]}
	src_find := [?]u8{
		0xA2,
		0x64, 'n', 'a', 'm', 'e', 0x65, 's', 't', 'u', 'r', 'y',
		0x64, 'v', 'a', 'l', 's', 0x83, 0x0A, 0x14, 0x18, 30,
	}
	if rc := wu.check_find(cbor.find, {
		{src = src_find[:], path = {tape.Name("vals"), tape.Index(1)}, spec = .Preferred, want = .Int, want_int = 20, fmt = cbor.as(.Preferred), code = 30},
		{src = src_find[:], path = {tape.Name("absent")}, spec = .Preferred, want = .Missing, code = 32},
	}); rc != 0 { return rc }
	wu.reset()

	// {"skip": {"deep": [1, 2, 3]}, "vals": [10, 20, 30]}
	src_scan := [?]u8{
		0xA2,
		0x64, 's', 'k', 'i', 'p', 0xA1, 0x64, 'd', 'e', 'e', 'p', 0x83, 0x01, 0x02, 0x03,
		0x64, 'v', 'a', 'l', 's', 0x83, 0x0A, 0x14, 0x18, 30,
	}
	if rc := wu.check_scan(cbor.scan, src_scan[:], .Cbor, {tape.Name("vals"), tape.Index(2)}, 40, want_int = 30); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(src_det[:]); rc != 0 { return rc }
	wu.reset()

	// {"bb": 1, "a": [true, "hi"]}
	src_w := [?]u8{0xA2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x82, 0xF5, 0x62, 'h', 'i'}
	want_det := [?]u8{0xA2, 0x61, 'a', 0x82, 0xF5, 0x62, 'h', 'i', 0x62, 'b', 'b', 0x01}
	if rc := wu.check_write(cbor.build, cbor.write, src_w[:], .Cbor, .Cbor, 60, no_drop = false); rc != 0 { return rc }
	if rc := wu.check_write(cbor.build, cbor.write, src_w[:], .Cbor, .Deterministic, 62, want_eq = want_det[:], no_drop = false, validate_fn = cbor.validate); rc != 0 { return rc }
	wu.reset()

	// {"bb": 1, "a": 2}
	src_e := [?]u8{0xA2, 0x62, 'b', 'b', 0x01, 0x61, 'a', 0x02}
	want_e := [?]u8{0xA2, 0x61, 'a', 0x14, 0x62, 'b', 'b', 0x01}
	if rc := wu.check_edit_splice(
		cbor.build, cbor.commit_document,
		src_e[:], .Cbor, .Deterministic,
		{{path = {tape.Name("a")}, val = edit.val_int(20)}},
		{want_bytes = want_e[:], check_path = {tape.Name("a")}, want_int = 20},
		90,
	); rc != 0 { return rc }
	wu.reset()

	return check_model()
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
	if err != nil { return 21 }
	defer tape.destroy(&doc)
	if !wu.path_int_eq(&doc, 42, tape.Name("n")) { return 22 }
	if len(doc.facts) != 1 || doc.facts[0].kind != .Tag_Number { return 24 }
	tn, tnok := tape.fact_number(&doc, doc.facts[0])
	if !tnok || tn.bits != 0 { return 25 }
	return 0
}

@(private = "file")
check_typed :: proc(src_det: []u8) -> i32 {
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic, .Length_First}) {
		s: Sample
		if cbor.unmarshal(src_det, &s, spec) != nil { return 50 + i32(spec) }
		if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 { return 54 + i32(spec) }
	}
	vals := [3]int{7, 8, 9}
	m := Sample{name = "wasm", n = 99, flag = true, vals = vals[:]}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic, .Length_First}) {
		out, err := cbor.marshal(&m, spec)
		if err != nil { return 70 + i32(spec) }
		if cbor.validate(out, spec) != nil { return 74 + i32(spec) }
		back: Sample
		if cbor.unmarshal(out, &back, spec) != nil { return 78 + i32(spec) }
		if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 { return 82 + i32(spec) }
	}
	return 0
}

@(private = "file")
check_model :: proc() -> i32 {
	m, cerr := model.compile(nil, Sample)
	if cerr != nil { return 100 }
	defer model.destroy(&m)

	vals := [3]int{4, 5, 6}
	s := Sample{name = "mdl", n = 77, flag = true, vals = vals[:]}
	for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic}) {
		enc, derr := cbor.dump(&m, &s, spec)
		if derr != nil || cbor.validate(enc, spec) != nil { return 101 + i32(spec) }
		back: Sample
		if cbor.load(&m, enc, &back, spec) != nil { return 104 + i32(spec) }
		if back.name != "mdl" || back.n != 77 || !back.flag || len(back.vals) != 3 || back.vals[2] != 6 { return 107 + i32(spec) }
	}
	return 0
}
