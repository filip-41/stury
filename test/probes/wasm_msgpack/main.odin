package wasm_msgpack_probe

import "core:time"
import "stury:formats/msgpack"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import wu "stury:testkit/wasmutil"

@(private = "file")
TOLERANT :: msgpack.Options{
	tolerate = {.Invalid_Utf8},
	budget   = {steps = 1 << 20},
}

@(private = "file")
Sample :: struct {
	name:    string    `msgpack:"name"`,
	n:       i64       `msgpack:"n"`,
	flag:    bool      `msgpack:"flag"`,
	vals:    []i64     `msgpack:"vals"`,
	when_at: time.Time `msgpack:"when"`,
}

@(private = "file")
Tolerant_Sample :: struct {
	text: string `msgpack:"text"`,
}

// {"name":"stury","n":42,"flag":true,"vals":[1,2,3],"when":ts(1363896240),"raw":ext(42,0xdeadbeef)}
@(private = "file")
COMPACT_SRC := [?]u8{
	0x86,
	0xa4, 'n', 'a', 'm', 'e', 0xa5, 's', 't', 'u', 'r', 'y',
	0xa1, 'n', 0x2a,
	0xa4, 'f', 'l', 'a', 'g', 0xc3,
	0xa4, 'v', 'a', 'l', 's', 0x93, 0x01, 0x02, 0x03,
	0xa4, 'w', 'h', 'e', 'n', 0xd6, 0xff, 0x51, 0x4b, 0x67, 0xb0,
	0xa3, 'r', 'a', 'w', 0xd6, 42, 0xde, 0xad, 0xbe, 0xef,
}

// Non-compact MessagePack: {"n": uint8(42), "vals": [uint8(1), 2, 3]}
@(private = "file")
NON_COMPACT_SRC := [?]u8{
	0x82,
	0xa1, 'n', 0xcc, 0x2a,
	0xa4, 'v', 'a', 'l', 's', 0x93, 0xcc, 0x01, 0x02, 0x03,
}

// {"text":"hi\xFF"}
@(private = "file")
TOLERANT_SRC := [?]u8{
	0x81,
	0xa4, 't', 'e', 'x', 't', 0xa3, 'h', 'i', 0xff,
}

// Freestanding WebAssembly runtime probe exercising `msgpack` across `.Msgpack`, `.Compact`, and tolerant mode.
// Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_probe(run_all)
}

@(private = "file")
run_all :: proc() -> i32 {
	src := COMPACT_SRC
	non := NON_COMPACT_SRC
	tol := TOLERANT_SRC
	bad_res := [1]u8{0xc1}
	bad_trunc := [2]u8{0x93, 0x01}

	if rc := wu.check_validate(msgpack.validate, {
		{src = src[:], spec = .Msgpack, ok = true},
		{src = src[:], spec = .Compact, ok = true},
		{src = non[:], spec = .Msgpack, ok = true},
		{src = non[:], spec = .Compact},
		{src = tol[:], spec = .Msgpack},
		{src = tol[:], spec = .Msgpack, ok = true, opts = TOLERANT},
		{src = tol[:], spec = .Compact, ok = true, opts = TOLERANT},
		{src = bad_res[:], spec = .Msgpack},
		{src = bad_trunc[:], spec = .Msgpack},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_build(src[:], tol[:]); rc != 0 { return rc }
	wu.reset()

	fmt := msgpack.as(.Compact)
	if rc := wu.check_find(msgpack.find, {
		{src = src[:], path = {tape.Name("vals"), tape.Index(1)}, spec = .Compact, want = .Int, want_int = 2, fmt = fmt, code = 30},
		{src = src[:], path = {tape.Name("absent")}, spec = .Compact, want = .Missing, code = 32},
		{src = src[:], path = {tape.Name("when")}, spec = .Compact, want = .Text, want_str = "2013-03-21T20:04:00Z", fmt = fmt, code = 33},
	}); rc != 0 { return rc }
	wu.reset()

	if rc := check_scan(src[:]); rc != 0 { return rc }
	wu.reset()

	if rc := check_typed(src[:], tol[:]); rc != 0 { return rc }
	wu.reset()

	if rc := wu.check_write(msgpack.build, msgpack.write, src[:], .Compact, .Compact, 60); rc != 0 { return rc }
	if rc := wu.check_write(msgpack.build, msgpack.write, non[:], .Msgpack, .Compact, 62, wopts = {sort_keys = true}, validate_fn = msgpack.validate); rc != 0 { return rc }
	if rc := check_token_writer(); rc != 0 { return rc }
	wu.reset()

	if rc := check_edit(non[:]); rc != 0 { return rc }
	wu.reset()

	seq := [?]u8{0x01, 0x92, 0x02, 0x03, 0xa2, 'o', 'k'}
	if rc := wu.check_records_count(msgpack.records_open, msgpack.records_validate, seq[:], .Concatenated, .Compact, 3, 90); rc != 0 { return rc }
	wu.reset()

	return check_model()
}

@(private = "file")
check_build :: proc(src, tol: []u8) -> i32 {
	doc, err := msgpack.build(src, .Compact)
	if err != nil { return 20 }
	defer tape.destroy(&doc)
	if !wu.path_int_eq(&doc, 42, tape.Name("n")) { return 21 }
	r := tape.Reader{doc = &doc}
	when_idx, wpres := tape.member(r, tape.ROOT, "when")
	if wpres != .Found || .Dates not_in doc.flags || tape.date_kind(&doc, when_idx) != .Datetime { return 23 }
	if !wu.node_text_eq(&doc, when_idx, "2013-03-21T20:04:00Z") { return 24 }
	raw_idx, rpres := tape.member(r, tape.ROOT, "raw")
	if rpres != .Found || len(tape.facts_of(&doc, raw_idx)) != 1 { return 25 }
	fnum, fnok := tape.fact_number(&doc, tape.facts_of(&doc, raw_idx)[0])
	if !fnok || fnum.kind != .Int || i64(fnum.bits) != 42 { return 26 }
	return wu.check_build(msgpack.build, tol, .Msgpack, 27, opts = TOLERANT)
}

@(private = "file")
check_scan :: proc(src: []u8) -> i32 {
	p1 := [?]tape.Step{tape.Name("vals"), tape.Index(2)}
	p2 := [?]tape.Step{tape.Name("when")}
	paths := [2][]tape.Step{p1[:], p2[:]}
	demand, derr := tape.demand_of(paths[:], facts = true)
	if derr != nil { return 40 }
	defer tape.destroy(&demand)

	for spec, i in ([2]msgpack.Spec{.Msgpack, .Compact}) {
		doc, err := msgpack.scan(src, &demand, spec)
		if err != nil { return i32(41 + i) }
		defer tape.destroy(&doc)
		if !wu.answer_int_eq(&doc, 0, 0, 3) { return i32(43 + i) }
		ti, tpres, _ := tape.answer(tape.Reader{doc = &doc}, 1, 0)
		if tpres != .Found || tape.date_kind(&doc, ti) != .Datetime { return i32(47 + i) }
	}
	return 0
}

@(private = "file")
check_typed :: proc(src, tol: []u8) -> i32 {
	for spec, i in ([2]msgpack.Spec{.Msgpack, .Compact}) {
		s: Sample
		if msgpack.unmarshal(src, &s, spec) != nil { return i32(50 + i) }
		if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 { return i32(52 + i) }
		if time.diff(s.when_at, time.unix(1363896240, 0)) != 0 { return i32(54 + i) }
	}
	ts: Tolerant_Sample
	if msgpack.unmarshal(tol, &ts, .Msgpack, opts = TOLERANT) != nil { return 56 }
	if len(ts.text) != 5 { return 57 } // "hi" + 3-byte U+FFFD

	vals := [3]i64{7, 8, 9}
	s := Sample{name = "wasm", n = 99, flag = true, vals = vals[:], when_at = time.unix(1363896240, 0)}
	for sort_k in ([2]bool{false, true}) {
		out, err := msgpack.marshal(&s, .Compact, {sort_keys = sort_k})
		if err != nil { return 70 }
		if msgpack.validate(out, .Compact) != nil { return 71 }
		back: Sample
		if msgpack.unmarshal(out, &back, .Compact) != nil { return 72 }
		if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 { return 73 }
		if time.diff(back.when_at, s.when_at) != 0 { return 74 }
	}
	return 0
}

@(private = "file")
check_token_writer :: proc() -> i32 {
	w: msgpack.Writer
	if msgpack.writer_start(&w, .Compact) != nil { return 64 }
	if msgpack.token(&w, .Object) != nil ||
		msgpack.token(&w, .Key, "b") != nil || msgpack.bytes(&w, {0xca, 0xfe}) != nil ||
		msgpack.token(&w, .Key, "e") != nil || msgpack.ext(&w, 7, {0x11, 0x22}) != nil ||
		msgpack.token(&w, .Key, "t") != nil || msgpack.timestamp(&w, 1363896240, 0) != nil ||
		msgpack.token(&w, .Close) != nil { return 65 }
	tw_out, tw_err := msgpack.writer_end(&w)
	if tw_err != nil || msgpack.validate(tw_out, .Compact) != nil { return 66 }
	return 0
}

@(private = "file")
check_edit :: proc(non: []u8) -> i32 {
	doc, err := msgpack.build(non, .Msgpack)
	if err != nil { return 80 }
	defer tape.destroy(&doc)

	ov: msgpack.Overlay
	if msgpack.edit_init(&ov, &doc) != nil { return 81 }
	defer msgpack.edit_destroy(&ov)
	if _, e := edit.set_path(&ov, {tape.Name("n")}, edit.val_int(77)); e != nil { return 82 }
	raw_b := [2]u8{0xde, 0xad}
	bh, be := edit.set_path(&ov, {tape.Name("ext")}, edit.val_bytes(raw_b[:]))
	if be != nil { return 83 }
	if edit.set_tag_number(&ov, bh, 5) != nil { return 84 }

	spliced, res, cerr := msgpack.commit_document(&ov, .Compact)
	if cerr != nil { return 85 }
	defer tape.destroy(&spliced)
	defer edit.destroy_commit_result(&res)
	if msgpack.validate(res.bytes, .Compact) != nil { return 86 }
	if !wu.path_int_eq(&spliced, 77, tape.Name("n")) { return 87 }
	en, ep := tape.member(tape.Reader{doc = &spliced}, tape.ROOT, "ext")
	if ep != .Found || len(tape.facts_of(&spliced, en)) != 1 { return 89 }
	return 0
}

@(private = "file")
check_model :: proc() -> i32 {
	Item :: struct {
		name: string `model:"len>=2"`,
		n:    i64    `model:">=0"`,
		flag: bool,
	}
	reg: model.Registry
	defer model.destroy(&reg)
	m, cerr := model.compile(&reg, Item)
	if cerr != nil { return 95 }
	defer model.destroy(&m)

	v := Item{name = "wasm", n = 42, flag = true}
	raw, derr := msgpack.dump(&m, &v, .Compact, {}, {sort_keys = true})
	if derr != nil || msgpack.validate(raw, .Compact) != nil { return 96 }
	loaded: Item
	if msgpack.load(&m, raw, &loaded, .Compact) != nil { return 97 }
	if loaded != v { return 98 }
	return 0
}
