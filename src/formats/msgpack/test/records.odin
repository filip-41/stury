package msgpack_tests

import "core:fmt"
import "core:testing"
import "stury:host"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// MessagePack records across `.Concatenated`, `.Elements`, and `.Members` framings.

@(test)
sequences_read_as_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	reads, f := msgpack.reads(.Msgpack), msgpack.as(.Msgpack)
	got := testkit.read_binary_records(t, reads, f, testkit.hex("01 92 02 03 a1 61"), .Concatenated)
	testing.expect_value(t, len(got.spans), 3)
	testing.expect(t, got.spans[1] == {1, 4} && got.spans[2] == {4, 6} && got.err == nil)

	empty := testkit.read_binary_records(t, reads, f, nil, .Concatenated)
	testing.expect(t, len(empty.spans) == 0 && empty.err == nil)

	bad := testkit.read_binary_records(t, reads, f, testkit.hex("01 92 02 a1 ff"), .Concatenated)
	testing.expect_value(t, len(bad.spans), 1)
	fault, _ := bad.err.(tape.Fault)
	testing.expect(t, fault.at == 4 && testkit.code_of(bad.err) == "invalid_utf8")
}

@(test)
elements_are_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	reads, f := msgpack.reads(.Msgpack), msgpack.as(.Msgpack)
	got := testkit.read_binary_records(t, reads, f, testkit.hex("93 01 81 a1 61 02 a3 616263"), .Elements)
	testing.expectf(t, len(got.spans) == 3 && got.spans[0] == {1, 2} && got.spans[1] == {2, 6} && got.err == nil, "%v", got)

	empty := testkit.read_binary_records(t, reads, f, testkit.hex("90"), .Elements)
	testing.expect(t, len(empty.spans) == 0 && empty.err == nil)

	trailing := testkit.read_binary_records(t, reads, f, testkit.hex("91 01 00"), .Elements)
	testing.expect(t, len(trailing.spans) == 1 && testkit.code_of(trailing.err) == "trailing")

	not_array := testkit.read_binary_records(t, reads, f, testkit.hex("80"), .Elements)
	testing.expect(t, len(not_array.spans) == 0 && not_array.err == tape.Error(tape.Bad_Option{"framing"}))

	compact := testkit.read_binary_records(t, msgpack.reads(.Compact), msgpack.as(.Compact), testkit.hex("dc 00 01 01"), .Elements)
	testing.expect(t, len(compact.spans) == 0 && testkit.code_of(compact.err) == "not_preferred")
}

@(test)
members_are_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	reads, f := msgpack.reads(.Msgpack), msgpack.as(.Msgpack)
	got := testkit.read_binary_records(t, reads, f, testkit.hex("83 a1 61 01 0a 92 02 03 c4 01 ff c0"), .Members)
	testing.expect_value(t, len(got.keys), 3)
	testing.expectf(t, got.keys[0] == "a" && got.keys[1] == "10" && got.keys[2] == "/w==", "%v", got.keys)
	testing.expect(t, got.spans[1] == {5, 8} && got.err == nil)

	bad_key := testkit.read_binary_records(t, reads, f, testkit.hex("81 90 01"), .Members)
	testing.expect(t, len(bad_key.spans) == 0 && testkit.code_of(bad_key.err) == "bad_key")
}

@(test)
records_refuse_options_they_cannot_take :: proc(t: ^testing.T) {
	testkit.deadline(t)
	lines := msgpack.records_open(testkit.hex("01"), .Lines)
	defer tape.destroy_records(&lines)
	out: [1]tape.Record
	testing.expect(t, msgpack.records_validate(&lines, out[:]) == 0 && lines.err == tape.Error(tape.Bad_Option{"framing"}))

	dups := msgpack.records_open(testkit.hex("01"), opts = {dups = .Refuse})
	defer tape.destroy_records(&dups)
	answers: [1]tape.Span_Answer
	testing.expect(t, msgpack.records_find(&dups, {}, out[:], answers[:]) == 0 && dups.err == tape.Error(tape.Bad_Option{"dups"}))
}

@(test)
records_answer_as_their_bytes_alone :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	items := make([dynamic]u8, context.temp_allocator)
	for h in PIECE_HEX[:5] {
		append(&items, ..testkit.hex(h))
	}
	elements := make([dynamic]u8, context.temp_allocator)
	members := make([dynamic]u8, context.temp_allocator)
	append(&elements, 0x95)
	append(&members, 0x85)
	for h, k in PIECE_HEX[:5] {
		append(&elements, ..testkit.hex(h))
		append(&members, 0xa1, 'a' + u8(k))
		append(&members, ..testkit.hex(h))
	}
	paths := [][]tape.Step{{}, {msgpack.Index(0)}, {msgpack.Index(-1)}, {msgpack.All{}}, {msgpack.Name("a")}, {msgpack.Name("b"), msgpack.Name("d")}}
	texts := [?]struct {
		src:     []u8,
		framing: tape.Framing,
	}{{items[:], .Concatenated}, {elements[:], .Elements}, {members[:], .Members}}
	for text in texts {
		for spec in msgpack.Spec {
			for opts in ([]msgpack.Options{{}, {tolerate = {.Invalid_Utf8}}, {dups = .First}}) {
				for cuts in ([][]int{nil, {len(text.src) / 2}, {1, 2, 3}, testkit.cuts_by(len(text.src), 3), testkit.cuts_by(len(text.src), 17)}) {
					run := testkit.Piece_Run{text.src, msgpack.reads(spec), msgpack.as(spec), opts, cuts}
					name := fmt.tprintf("%v %v", text.framing, spec)
					if !testkit.records_alone_agree(t, run, {framing = text.framing}, paths, name) {
						return
					}
				}
			}
		}
	}
}

@(test)
records_open_through_the_reads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("01 02 03")
	r, err := msgpack.reads(.Msgpack).records(msgpack.as(.Msgpack), src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, err, nil)
	defer tape.destroy_records(r)
	out: [4]tape.Record
	testing.expect_value(t, tape.records_validate(r, out[:]), 0)
	testing.expect_value(t, r.index, 3)
}

@(test)
members_report_the_tolerance_their_key_takes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("82 a2 c328 01 a1 62 02")
	r := msgpack.records_open(src, .Members, opts = {tolerate = {.Invalid_Utf8}})
	defer tape.destroy_records(&r)
	out: [2]tape.Record
	answers: [2]tape.Span_Answer
	testing.expect_value(t, msgpack.records_find(&r, {}, out[:], answers[:]), 2)
	testing.expect_value(t, r.err, nil)
	testing.expect(t, answers[0].tolerated && !answers[1].tolerated)
}

@(test)
records_at_a_long_path_read_through_every_step :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	DEPTH :: 100
	src := make([dynamic]u8, context.temp_allocator)
	path := make([dynamic]tape.Step, context.temp_allocator)
	for k in 0 ..< DEPTH {
		if k % 2 == 0 {
			append(&src, 0x82, 0xa1, 'z', 0x01, 0xa1, 'k')
			append(&path, tape.Name("k"))
		} else {
			append(&src, 0x92, 0x00)
			append(&path, tape.Index(1))
		}
	}
	append(&src, 0x93, 0x01, 0x02, 0x03)
	got := testkit.read_binary_records(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), src[:], .Elements, at = path[:])
	testing.expectf(t, len(got.spans) == 3 && got.spans[0] == {u64(len(src)) - 3, u64(len(src)) - 2} && got.err == nil, "%v", got)
	singles := make([]int, len(src) - 1, context.temp_allocator)
	cuts_list := make([][]int, len(src) - 1, context.temp_allocator)
	for cut in 1 ..< len(src) {
		singles[cut - 1] = cut
		cuts_list[cut - 1] = singles[cut - 1:cut]
	}
	run := testkit.Piece_Run{src[:], msgpack.reads(.Msgpack), msgpack.as(.Msgpack), {}, nil}
	testkit.records_pieces_agree_cuts(t, run, cuts_list, .Elements, nil, nil, "long path", path[:])
}

@(test)
records_members_step_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// `{"a": [1], "b": [2]}` has 3 containers total: root `{`, `"a"` `[1]`, `"b"` `[2]`.
	src := testkit.hex("82 a1 61 91 01 a1 62 91 02")
	out: [2]tape.Record

	r1 := msgpack.records_open(src, .Members, .Msgpack, {budget = {steps = 1}})
	defer tape.destroy_records(&r1)
	testing.expect_value(t, msgpack.records_validate(&r1, out[:]), 0)
	ex1, is_ex1 := r1.err.(tape.Exceeded)
	testing.expectf(t, is_ex1 && ex1.kind == .Steps, "steps=1: %v", r1.err)

	r2 := msgpack.records_open(src, .Members, .Msgpack, {budget = {steps = 2}})
	defer tape.destroy_records(&r2)
	testing.expect_value(t, msgpack.records_validate(&r2, out[:]), 0)
	ex2, is_ex2 := r2.err.(tape.Exceeded)
	testing.expectf(t, is_ex2 && ex2.kind == .Steps, "steps=2: %v", r2.err)

	r3 := msgpack.records_open(src, .Members, .Msgpack, {budget = {steps = 3}})
	defer tape.destroy_records(&r3)
	testing.expect_value(t, msgpack.records_validate(&r3, out[:]), 0)
	testing.expect_value(t, r3.err, nil)
	testing.expect_value(t, r3.index, u64(2))
}

@(test)
find_rewalk_with_ext_and_timestamps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// Array of 12 elements (> FIND_WALK_IN=8): mix of objects, timestamps (ext -1), non-empty ext, and 0-length ext.
	buf := make([dynamic]u8, context.temp_allocator)
	append(&buf, 0x9c) // fixarray(12)
	for i in 0 ..< 8 {
		append(&buf, 0x81, 0xa1, 'k', u8(i)) // {"k": i}
	}
	append(&buf, 0xc7, 0x00, 0x05)                               // [8]: 0-length ext type 5
	append(&buf, 0xd6, 0xff, 0x65, 0x53, 0xf1, 0x00)             // [9]: timestamp 32
	append(&buf, 0xd5, 0x07, 0xde, 0xad)                         // [10]: fixext 2 type 7
	append(&buf, 0x81, 0xa1, 'k', 0x2a)                          // [11]: {"k": 42}

	src := buf[:]
	for spec in msgpack.Spec {
		doc, berr := msgpack.build(src, spec)
		testing.expect_value(t, berr, nil)
		defer msgpack.destroy(&doc)

		paths := [?][]tape.Step{
			{tape.Index(-1), tape.Name("k")},
			{tape.Index(-2), tape.Name("k")},
			{tape.Index(-3), tape.Name("k")},
			{tape.Index(-4), tape.Name("k")},
			{tape.Slice{lo = -4, hi = nil}, tape.Name("k")},
			{tape.Slice{lo = -3, hi = nil}, tape.Name("k")},
			{tape.Slice{lo = -1, hi = nil}, tape.Name("k")},
		}
		for path in paths {
			got, ferr := msgpack.find(src, path, spec)
			testing.expectf(t, ferr == nil, "find spec=%v path=%v: %v", spec, path, ferr)
			ps := [1][]tape.Step{path}
			dem, derr := msgpack.demand_of(ps[:], allocator = context.temp_allocator)
			testing.expectf(t, derr == nil, "demand_of: %v", derr)
			qdoc, qerr := msgpack.query(msgpack.Reader{doc = &doc}, &dem, allocator = context.temp_allocator)
			testing.expectf(t, qerr == nil, "query: %v", qerr)
			qnode, qpres, _ := msgpack.answer(msgpack.Reader{doc = &qdoc}, 0, 0)
			testing.expectf(t, got.outcome == qpres, "outcome mismatch spec=%v path=%v: got %v vs %v", spec, path, got.outcome, qpres)
			if qpres == .Found || qpres == .Wrong_Kind {
				testing.expectf(t, got.kind == qdoc.nodes[qnode].kind, "kind mismatch spec=%v path=%v", spec, path)
			}
		}
	}
}

@(test)
parallel_concatenated_records_agree_with_serial :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Build a >= 256 KiB concatenated sequence of maps (including nested sub-maps and timestamps).
	buf := make([dynamic]u8, context.temp_allocator)
	N_RECS :: 3200
	for i in 0 ..< N_RECS {
		// {"id": i, "meta": {"ok": true, "n": i%16}, "ts": ext(-1, 1700000000+i), "msg": "entry-payload-0123456789abcdef"}
		append(&buf, 0x84)
		append(&buf, 0xa2, 'i', 'd')
		append(&buf, 0xcd, u8(i >> 8), u8(i & 0xff))
		append(&buf, 0xa4, 'm', 'e', 't', 'a', 0x82, 0xa2, 'o', 'k', 0xc3, 0xa1, 'n', u8(i & 15))
		append(&buf, 0xa2, 't', 's', 0xd6, 0xff)
		ts := u32(1_700_000_000 + i)
		append(&buf, u8(ts >> 24), u8(ts >> 16), u8(ts >> 8), u8(ts))
		append(&buf, 0xa3, 'm', 's', 'g', 0xbe)
		for b in transmute([]u8)string("entry-payload-0123456789abcdef") {
			append(&buf, b)
		}
	}
	src := buf[:]
	testing.expect(t, len(src) >= tape.PARALLEL_RECORDS_FROM)

	pool: host.Pool
	host.pool_init(&pool, 4)
	defer host.pool_destroy(&pool)
	runner := &pool.runner

	// 1. Validate parity (valid sequence + mid-stream fault + truncated tail).
	{
		rs := msgpack.records_open(src, .Concatenated, .Msgpack)
		defer tape.destroy_records(&rs)
		rp := msgpack.records_open(src, .Concatenated, .Msgpack, {runner = runner})
		defer tape.destroy_records(&rp)
		out_s, out_p: [16]tape.Record
		ns := msgpack.records_validate(&rs, out_s[:])
		np := msgpack.records_validate(&rp, out_p[:])
		testing.expectf(t, ns == 0 && np == 0 && rs.err == nil && rp.err == nil && rs.index == N_RECS && rp.index == N_RECS, "validate valid: s=(%d,%v,%d) p=(%d,%v,%d)", ns, rs.err, rs.index, np, rp.err, rp.index)
	}
	{
		bad := make([]u8, len(src), context.temp_allocator)
		copy(bad, src)
		// Corrupt a string byte in the second half with invalid UTF-8 (`0xff`).
		bad[len(bad) - 5] = 0xff
		rs := msgpack.records_open(bad, .Concatenated, .Msgpack)
		defer tape.destroy_records(&rs)
		rp := msgpack.records_open(bad, .Concatenated, .Msgpack, {runner = runner})
		defer tape.destroy_records(&rp)
		out_s, out_p: [16]tape.Record
		_ = msgpack.records_validate(&rs, out_s[:])
		_ = msgpack.records_validate(&rp, out_p[:])
		testing.expectf(t, rs.err != nil && rp.err == rs.err && rs.index == rp.index && rs.pos == rp.pos, "validate fault: s=(%v,%d,%d) p=(%v,%d,%d)", rs.err, rs.index, rs.pos, rp.err, rp.index, rp.pos)
	}

	// 2. Find parity across batches.
	{
		path := [?]tape.Step{tape.Name("id")}
		rs := msgpack.records_open(src, .Concatenated, .Msgpack)
		defer tape.destroy_records(&rs)
		rp := msgpack.records_open(src, .Concatenated, .Msgpack, {runner = runner})
		defer tape.destroy_records(&rp)
		os, op: [512]tape.Record
		as, ap: [512]tape.Span_Answer
		total := 0
		for {
			ns := msgpack.records_find(&rs, path[:], os[:], as[:])
			np := msgpack.records_find(&rp, path[:], op[:], ap[:])
			testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err, "find batch: ns=%d np=%d", ns, np)
			for i in 0 ..< ns {
				testing.expect(t, os[i] == op[i] && as[i] == ap[i])
			}
			total += ns
			if ns == 0 {
				break
			}
		}
		testing.expect_value(t, total, N_RECS)
	}

	// 3. Scan parity across batches (with `ts` timestamp fact so `mark_dates` is verified too!).
	{
		p_id := [1]tape.Step{tape.Name("id")}
		p_ts := [1]tape.Step{tape.Name("ts")}
		dem, derr := msgpack.demand_of([][]tape.Step{p_id[:], p_ts[:]}, facts = true)
		testing.expect_value(t, derr, nil)
		defer msgpack.destroy(&dem)

		rs := msgpack.records_open(src, .Concatenated, .Msgpack)
		defer tape.destroy_records(&rs)
		rp := msgpack.records_open(src, .Concatenated, .Msgpack, {runner = runner})
		defer tape.destroy_records(&rp)
		os, op: [512]tape.Record
		ds, dp: [512]tape.Document
		total := 0
		for {
			ns := msgpack.records_scan(&rs, &dem, os[:], ds[:])
			np := msgpack.records_scan(&rp, &dem, op[:], dp[:])
			testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err, "scan batch: ns=%d np=%d", ns, np)
			for i in 0 ..< ns {
				testing.expect(t, os[i] == op[i] && len(ds[i].nodes) == len(dp[i].nodes) && ds[i].present == dp[i].present && ds[i].flags == dp[i].flags)
			}
			total += ns
			if ns == 0 {
				break
			}
		}
		testing.expect_value(t, total, N_RECS)
	}
}
