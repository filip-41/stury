package msgpack_tests

import "core:testing"
import "stury:host"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import ops_build "stury:lib/ops/build"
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
	testkit.binary_expect_records_refuse_bad_opts(t, {msgpack.reads(.Msgpack), msgpack.as(.Msgpack)}, testkit.hex("01"))
}

@(test)
records_answer_as_their_bytes_alone :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	items := make([dynamic]u8, context.temp_allocator)
	elements := make([dynamic]u8, context.temp_allocator)
	members := make([dynamic]u8, context.temp_allocator)
	append(&elements, 0x95)
	append(&members, 0x85)
	for h, k in PIECE_HEX[:5] {
		b := testkit.hex(h)
		append(&items, ..b)
		append(&elements, ..b)
		append(&members, 0xa1, 'a' + u8(k))
		append(&members, ..b)
	}
	specs := msgpack_specs()
	testkit.binary_expect_records_alone(t, specs[:], items[:], elements[:], members[:])
}

@(test)
records_open_through_the_reads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.binary_expect_records_open_reads(t, {msgpack.reads(.Msgpack), msgpack.as(.Msgpack)}, testkit.hex("01 02 03"), 3)
}

@(test)
members_report_the_tolerance_their_key_takes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.binary_expect_members_key_tolerance(t, {msgpack.reads(.Msgpack), msgpack.as(.Msgpack)}, testkit.hex("82 a2 c328 01 a1 62 02"))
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
	testkit.binary_expect_long_path_records(t, {msgpack.reads(.Msgpack), msgpack.as(.Msgpack)}, src[:], path[:])
}

@(test)
records_members_step_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// `{"a": [1], "b": [2]}` has 3 containers total: root `{`, `"a"` `[1]`, `"b"` `[2]`.
	src := testkit.hex("82 a1 61 91 01 a1 62 91 02")
	out: [2]tape.Record

	for steps in u64(1) ..= 3 {
		r := msgpack.records_open(src, .Members, .Msgpack, {budget = {steps = steps}})
		defer tape.destroy_records(&r)
		testing.expect_value(t, msgpack.records_validate(&r, out[:]), 0)
		if steps < 3 {
			ex, is_ex := r.err.(tape.Exceeded)
			testing.expectf(t, is_ex && ex.kind == .Steps, "steps=%d: %v", steps, r.err)
		} else {
			testing.expectf(t, r.err == nil && r.index == 2, "steps=3: err=%v idx=%d", r.err, r.index)
		}
	}
}

@(test)
scan_rewalk_with_ext_and_timestamps :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// Array of 12 elements: mix of objects, timestamps (ext -1), non-empty ext, and 0-length ext.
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
		defer tape.destroy(&doc)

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
			ps := [1][]tape.Step{path}
			dem, derr := tape.demand_of(ps[:], allocator = context.temp_allocator)
			testing.expectf(t, derr == nil, "demand_of: %v", derr)
			sdoc, serr := msgpack.scan(src, &dem, spec, allocator = context.temp_allocator)
			testing.expectf(t, serr == nil, "scan spec=%v path=%v: %v", spec, path, serr)
			snode, spres, _ := tape.answer(tape.Reader{doc = &sdoc}, 0, 0)
			qdoc, qerr := ops_build.query(tape.Reader{doc = &doc}, &dem, allocator = context.temp_allocator)
			testing.expectf(t, qerr == nil, "query: %v", qerr)
			qnode, qpres, _ := tape.answer(tape.Reader{doc = &qdoc}, 0, 0)
			testing.expectf(t, spres == qpres, "outcome mismatch spec=%v path=%v: got %v vs %v", spec, path, spres, qpres)
			if qpres == .Found || qpres == .Wrong_Kind {
				testing.expectf(t, sdoc.nodes[snode].kind == qdoc.nodes[qnode].kind, "kind mismatch spec=%v path=%v", spec, path)
			}
		}
	}
}

@(test)
parallel_concatenated_records_agree_with_serial :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Build a ~206 KiB (3200 * 66 B >= PARALLEL_RECORDS_FROM) concatenated sequence of maps with sub-maps and timestamps.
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

	// 1. Validate parity (valid sequence + mid-stream fault).
	idx, verr := testkit.records_parallel_validate_agree(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), src, .Concatenated, runner, batch_size = 16, label = "valid")
	testing.expectf(t, verr == nil && idx == N_RECS, "validate valid: idx=%d err=%v", idx, verr)
	{
		bad := make([]u8, len(src), context.temp_allocator)
		copy(bad, src)
		// Corrupt a string byte in the second half with invalid UTF-8 (`0xff`).
		bad[len(bad) - 5] = 0xff
		_, ferr := testkit.records_parallel_validate_agree(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), bad, .Concatenated, runner, batch_size = 16, label = "fault")
		testing.expect(t, ferr != nil)
	}

	// 2. Records next parity across batches.
	p_id := [1]tape.Step{tape.Name("id")}
	testing.expect_value(t, testkit.records_parallel_next_agree(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), src, .Concatenated, runner, 512, "mp"), N_RECS)

	// 3. Scan parity across batches (with `ts` timestamp fact so `mark_dates` is verified too!).
	p_ts := [1]tape.Step{tape.Name("ts")}
	dem, derr := tape.demand_of([][]tape.Step{p_id[:], p_ts[:]}, facts = true)
	testing.expect_value(t, derr, nil)
	defer tape.destroy(&dem)
	testing.expect_value(t, testkit.records_parallel_scan_agree(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), src, .Concatenated, &dem, runner, 512, "mp"), N_RECS)

	// B188-3: alternating 64-record map/string runs > SYNC_SEARCH_MAX must match serial cleanly.
	mixed := make([dynamic]u8, context.temp_allocator)
	for run_idx in 0 ..< 25 {
		for _ in 0 ..< 64 {
			if run_idx % 2 == 0 {
				append(&mixed, 0x81, 0xa1, 'k', 0x01)
			} else {
				append(&mixed, 0xd9, 0x90)
				for _ in 0 ..< 0x90 { append(&mixed, 'x') }
			}
		}
	}
	testing.expect_value(t, testkit.records_parallel_next_agree(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), mixed[:], .Concatenated, runner, 64, "mixed"), 25 * 64)

	// B188-12: >64-deep concatenated records must probe and run in parallel without falling back to serial.
	deep := make([dynamic]u8, context.temp_allocator)
	for _ in 0 ..< 1700 {
		append(&deep, 0x81, 0xa1, 'k')
		for _ in 0 ..< 80 { append(&deep, 0x91) }
		append(&deep, 0x00)
	}
	d_calls := 0
	d_runner := testkit.counting_runner(4, &d_calls)
	testing.expect_value(t, testkit.records_parallel_next_agree(t, msgpack.reads(.Msgpack), msgpack.as(.Msgpack), deep[:], .Concatenated, &d_runner, 1024, "deep"), 1700)
	testing.expectf(t, d_calls >= 2, "expected parallel >64-deep concat, calls=%d", d_calls)
}
