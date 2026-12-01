package wasm_msgpack_probe

import "base:runtime"
import "core:mem"
import "core:time"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/model"
import "stury:msgpack"

@(private = "file")
heap_buf: [2 * 1024 * 1024]u8

@(private = "file")
temp_buf: [512 * 1024]u8

@(private = "file")
TOLERANT :: msgpack.Options {
	tolerate = {.Invalid_Utf8},
	budget   = {steps = 1 << 20},
}

@(private = "file")
Sample :: struct {
	name: string `msgpack:"name"`,
	n:    i64 `msgpack:"n"`,
	flag: bool `msgpack:"flag"`,
	vals: []i64 `msgpack:"vals"`,
	when_at: time.Time `msgpack:"when"`,
}

@(private = "file")
Tolerant_Sample :: struct {
	text: string `msgpack:"text"`,
}

// {"name":"stury","n":42,"flag":true,"vals":[1,2,3],"when":ts(1363896240),"raw":ext(42,0xdeadbeef)}
@(private = "file")
COMPACT_SRC := [?]u8 {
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
NON_COMPACT_SRC := [?]u8 {
	0x82,
	0xa1, 'n', 0xcc, 0x2a,
	0xa4, 'v', 'a', 'l', 's', 0x93, 0xcc, 0x01, 0x02, 0x03,
}

// {"text":"hi\xFF"}
@(private = "file")
TOLERANT_SRC := [?]u8 {
	0x81,
	0xa4, 't', 'e', 'x', 't', 0xa3, 'h', 'i', 0xff,
}

// Freestanding WebAssembly runtime probe exercising `msgpack` across `.Msgpack`, `.Compact`, and tolerant mode.
// Returns 0 on pass or a non-zero code identifying the first failure.
@(export)
run :: proc "c" () -> i32 {
	context = runtime.default_context()
	heap_arena: mem.Arena
	temp_arena: mem.Arena
	mem.arena_init(&heap_arena, heap_buf[:])
	mem.arena_init(&temp_arena, temp_buf[:])
	context.allocator = mem.arena_allocator(&heap_arena)
	context.temp_allocator = mem.arena_allocator(&temp_arena)

	if rc := check_validate(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_build(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_find(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_scan(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_unmarshal(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_write(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_marshal(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_edit(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_records(); rc != 0 { return rc }
	mem.arena_free_all(&heap_arena)
	mem.arena_free_all(&temp_arena)

	if rc := check_model(); rc != 0 { return rc }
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
	src := COMPACT_SRC
	non := NON_COMPACT_SRC
	tol := TOLERANT_SRC
	bad_res := [1]u8{0xc1}
	bad_trunc := [2]u8{0x93, 0x01}

	if msgpack.validate(src[:], .Msgpack) != nil { return 10 }
	if msgpack.validate(src[:], .Compact) != nil { return 11 }
	if msgpack.validate(non[:], .Msgpack) != nil { return 12 }
	if msgpack.validate(non[:], .Compact) == nil { return 13 }
	if msgpack.validate(tol[:], .Msgpack) == nil { return 14 }
	if msgpack.validate(tol[:], .Msgpack, TOLERANT) != nil { return 15 }
	if msgpack.validate(tol[:], .Compact, TOLERANT) != nil { return 16 }
	if msgpack.validate(bad_res[:], .Msgpack) == nil { return 17 }
	if msgpack.validate(bad_trunc[:], .Msgpack) == nil { return 18 }
	return 0
}

@(private = "file")
check_build :: proc() -> i32 {
	src := COMPACT_SRC
	doc, err := msgpack.build(src[:], .Compact)
	if err != nil { return 20 }
	defer tape.destroy(&doc)

	r := tape.Reader{doc = &doc}
	n_idx, pres := tape.member(r, tape.ROOT, "n")
	if pres != .Found { return 21 }
	num, nok := tape.node_number(&doc, n_idx)
	if !nok || num.kind != .Int || num.bits != 42 { return 22 }

	when_idx, wpres := tape.member(r, tape.ROOT, "when")
	if wpres != .Found || .Dates not_in doc.flags || tape.date_kind(&doc, when_idx) != .Datetime { return 23 }
	buf: [48]u8
	ts_s, ts_ok := tape.node_text(&doc, when_idx, buf[:])
	if !ts_ok || ts_s != "2013-03-21T20:04:00Z" { return 24 }

	raw_idx, rpres := tape.member(r, tape.ROOT, "raw")
	if rpres != .Found || len(tape.facts_of(&doc, raw_idx)) != 1 { return 25 }
	fnum, fnok := tape.fact_number(&doc, tape.facts_of(&doc, raw_idx)[0])
	if !fnok || fnum.kind != .Int || i64(fnum.bits) != 42 { return 26 }

	tol := TOLERANT_SRC
	doct, terr := msgpack.build(tol[:], .Msgpack, TOLERANT)
	if terr != nil { return 27 }
	defer tape.destroy(&doct)
	return 0
}

@(private = "file")
check_find :: proc() -> i32 {
	src := COMPACT_SRC
	path := [?]tape.Step{tape.Name("vals"), tape.Index(1)}
	missing := [?]tape.Step{tape.Name("absent")}

	a1, e1 := msgpack.find(src[:], path[:], .Compact)
	if e1 != nil || a1.outcome != .Found { return 30 }
	n1, nok := tape.node_number(msgpack.as(.Compact), src[:], tape.answer_node(a1))
	if !nok || n1.kind != .Int || n1.bits != 2 { return 31 }

	am, em := msgpack.find(src[:], missing[:], .Compact)
	if em != nil || am.outcome != .Missing { return 32 }

	ts_path := [?]tape.Step{tape.Name("when")}
	a2, e2 := msgpack.find(src[:], ts_path[:], .Compact)
	if e2 != nil || a2.outcome != .Found { return 33 }
	buf: [48]u8
	ts_s, ts_ok := tape.node_text(msgpack.as(.Compact), src[:], tape.answer_node(a2), buf[:])
	if !ts_ok || ts_s != "2013-03-21T20:04:00Z" { return 34 }
	return 0
}

@(private = "file")
check_scan :: proc() -> i32 {
	src := COMPACT_SRC
	p1 := [?]tape.Step{tape.Name("vals"), tape.Index(2)}
	p2 := [?]tape.Step{tape.Name("when")}
	paths := [2][]tape.Step{p1[:], p2[:]}
	demand, derr := tape.demand_of(paths[:], facts = true)
	if derr != nil { return 40 }
	defer tape.destroy(&demand)

	for spec, i in ([2]msgpack.Spec{.Msgpack, .Compact}) {
		doc, err := msgpack.scan(src[:], &demand, spec)
		if err != nil { return i32(41 + i) }
		defer tape.destroy(&doc)
		ni, pres, _ := tape.answer(tape.Reader{doc = &doc}, 0, 0)
		if pres != .Found { return i32(43 + i) }
		num, nok := tape.node_number(&doc, ni)
		if !nok || num.kind != .Int || num.bits != 3 { return i32(45 + i) }
		ti, tpres, _ := tape.answer(tape.Reader{doc = &doc}, 1, 0)
		if tpres != .Found || tape.date_kind(&doc, ti) != .Datetime { return i32(47 + i) }
	}
	return 0
}

@(private = "file")
check_unmarshal :: proc() -> i32 {
	src := COMPACT_SRC
	for spec, i in ([2]msgpack.Spec{.Msgpack, .Compact}) {
		s: Sample
		if msgpack.unmarshal(src[:], &s, spec) != nil { return i32(50 + i) }
		if s.name != "stury" || s.n != 42 || !s.flag || len(s.vals) != 3 || s.vals[0] != 1 || s.vals[2] != 3 {
			return i32(52 + i)
		}
		if time.diff(s.when_at, time.unix(1363896240, 0)) != 0 { return i32(54 + i) }
	}
	tol := TOLERANT_SRC
	ts: Tolerant_Sample
	if msgpack.unmarshal(tol[:], &ts, .Msgpack, opts = TOLERANT) != nil { return 56 }
	if len(ts.text) != 5 { return 57 } // "hi" + 3-byte U+FFFD
	return 0
}

@(private = "file")
check_write :: proc() -> i32 {
	src := COMPACT_SRC
	doc, err := msgpack.build(src[:], .Compact)
	if err != nil { return 60 }
	defer tape.destroy(&doc)

	out, dropped, werr := msgpack.write(&doc, .Compact)
	if werr != nil || dropped != {} || !bytes_eq(out, src[:]) { return 61 }

	non := NON_COMPACT_SRC
	ndoc, nerr := msgpack.build(non[:], .Msgpack)
	if nerr != nil { return 62 }
	defer tape.destroy(&ndoc)
	nout, ndropped, nwerr := msgpack.write(&ndoc, .Compact, {sort_keys = true})
	if nwerr != nil || ndropped != {} || msgpack.validate(nout, .Compact) != nil { return 63 }

	// Token Writer with bytes, ext, and timestamp
	w: msgpack.Writer
	if msgpack.writer_start(&w, .Compact) != nil { return 64 }
	if msgpack.token(&w, .Object) != nil { return 65 }
	if msgpack.token(&w, .Key, "b") != nil { return 65 }
	if msgpack.bytes(&w, {0xca, 0xfe}) != nil { return 65 }
	if msgpack.token(&w, .Key, "e") != nil { return 65 }
	if msgpack.ext(&w, 7, {0x11, 0x22}) != nil { return 65 }
	if msgpack.token(&w, .Key, "t") != nil { return 65 }
	if msgpack.timestamp(&w, 1363896240, 0) != nil { return 65 }
	if msgpack.token(&w, .Close) != nil { return 65 }
	tw_out, tw_err := msgpack.writer_end(&w)
	if tw_err != nil || msgpack.validate(tw_out, .Compact) != nil { return 66 }
	return 0
}

@(private = "file")
check_marshal :: proc() -> i32 {
	vals := [3]i64{7, 8, 9}
	s := Sample {
		name    = "wasm",
		n       = 99,
		flag    = true,
		vals    = vals[:],
		when_at = time.unix(1363896240, 0),
	}
	for sort_k in ([2]bool{false, true}) {
		out, err := msgpack.marshal(&s, .Compact, {sort_keys = sort_k})
		if err != nil { return 70 }
		if msgpack.validate(out, .Compact) != nil { return 71 }
		back: Sample
		if msgpack.unmarshal(out, &back, .Compact) != nil { return 72 }
		if back.name != "wasm" || back.n != 99 || !back.flag || len(back.vals) != 3 || back.vals[1] != 8 {
			return 73
		}
		if time.diff(back.when_at, s.when_at) != 0 { return 74 }
	}
	return 0
}

@(private = "file")
check_edit :: proc() -> i32 {
	non := NON_COMPACT_SRC
	doc, err := msgpack.build(non[:], .Msgpack)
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

	r := tape.Reader{doc = &spliced}
	nn, np := tape.member(r, tape.ROOT, "n")
	if np != .Found { return 87 }
	nv, nvok := tape.node_number(&spliced, nn)
	if !nvok || nv.kind != .Int || nv.bits != 77 { return 88 }

	en, ep := tape.member(r, tape.ROOT, "ext")
	if ep != .Found || len(tape.facts_of(&spliced, en)) != 1 { return 89 }
	return 0
}

@(private = "file")
check_records :: proc() -> i32 {
	seq := [?]u8{0x01, 0x92, 0x02, 0x03, 0xa2, 'o', 'k'}
	rec := msgpack.records_open(seq[:], .Concatenated, .Compact)
	defer tape.destroy(&rec)
	out: [8]tape.Record
	bad := msgpack.records_validate(&rec, out[:])
	if bad != 0 || rec.err != nil || rec.index != 3 { return 90 }
	return 0
}

@(private = "file")
check_model :: proc() -> i32 {
	Item :: struct {
		name: string `model:"len>=2"`,
		n:    i64 `model:">=0"`,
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
	if loaded.name != "wasm" || loaded.n != 42 || !loaded.flag { return 98 }
	return 0
}
