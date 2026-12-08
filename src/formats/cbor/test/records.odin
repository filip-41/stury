package cbor_tests

import "core:fmt"
import "core:testing"
import "stury:formats/cbor"
import "stury:host"
import "stury:lib/core/tape"
import "stury:testkit"

// The records of a CBOR text: the items of a sequence, the elements of the root array and the members of the root map.

// A sequence (RFC 8742) reads as its items, one record each, and a binary text has no byte order mark to skip.
@(test)
sequences_read_as_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	reads, f := cbor.reads(.Cbor), cbor.as(.Cbor)
	got := testkit.read_binary_records(t, reads, f, testkit.hex("01 82 02 03 61 61"), .Concatenated)
	testing.expect_value(t, len(got.spans), 3)
	testing.expect(t, got.spans[1] == {1, 4} && got.spans[2] == {4, 6} && got.err == nil)
	// A byte order mark reads as simple value 15, then a map head cut short.
	bom := testkit.read_binary_records(t, reads, f, testkit.hex("ef bb bf 01"), .Concatenated)
	testing.expect_value(t, testkit.code_of(bom.err), "truncated")
	testing.expect(t, len(bom.spans) == 1 && bom.spans[0] == {0, 1})
	empty := testkit.read_binary_records(t, reads, f, nil, .Concatenated)
	testing.expect(t, len(empty.spans) == 0 && empty.err == nil)
	// A fault ends the records after those before it, as no item past it can be found.
	bad := testkit.read_binary_records(t, reads, f, testkit.hex("01 82 02 61 ff"), .Concatenated)
	testing.expect_value(t, len(bad.spans), 1)
	fault, _ := bad.err.(tape.Fault)
	testing.expect(t, fault.at == 4 && testkit.code_of(bad.err) == "invalid_utf8")
}

// The elements of the root array, definite or indefinite, are its records, and what follows the root is judged.
@(test)
elements_are_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	reads, f := cbor.reads(.Cbor), cbor.as(.Cbor)
	for text in ([?]string{"83 01 a1 61 61 02 63 616263", "9f 01 a1 61 61 02 63 616263 ff"}) {
		got := testkit.read_binary_records(t, reads, f, testkit.hex(text), .Elements)
		testing.expectf(t, len(got.spans) == 3 && got.spans[0] == {1, 2} && got.spans[1] == {2, 6} && got.err == nil, "%s: %v", text, got)
	}
	empty := testkit.read_binary_records(t, reads, f, testkit.hex("80"), .Elements)
	testing.expect(t, len(empty.spans) == 0 && empty.err == nil)
	trailing := testkit.read_binary_records(t, reads, f, testkit.hex("81 01 00"), .Elements)
	testing.expect(t, len(trailing.spans) == 1 && testkit.code_of(trailing.err) == "trailing")
	not_array := testkit.read_binary_records(t, reads, f, testkit.hex("a0"), .Elements)
	testing.expect(t, len(not_array.spans) == 0 && not_array.err == tape.Error(tape.Bad_Option{"framing"}))
	inner := testkit.read_binary_records(t, reads, f, testkit.hex("82 01 61 80"), .Elements)
	testing.expect(t, len(inner.spans) == 1 && testkit.code_of(inner.err) == "invalid_utf8")
	preferred := testkit.read_binary_records(t, cbor.reads(.Preferred), cbor.as(.Preferred), testkit.hex("9f 01 ff"), .Elements)
	testing.expect(t, len(preferred.spans) == 0 && testkit.code_of(preferred.err) == "not_preferred")
}

// A tag on the root does not hide its container: the elements of a tagged array and the members of a tagged map are
// records, a tag that folds a number leaves none, and a tag whose content may not be a container ends them with the
// fault `validate` gives, at the root and under a path.
@(test)
tagged_roots_hold_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	reads, f := cbor.reads(.Cbor), cbor.as(.Cbor)
	got := testkit.read_binary_records(t, reads, f, testkit.hex("d9d9f7 83 01 02 03"), .Elements)
	testing.expectf(t, len(got.spans) == 3 && got.spans[0] == {4, 5} && got.err == nil, "%v", got)
	nested := testkit.read_binary_records(t, reads, f, testkit.hex("d8 64 d9d9f7 82 01 02"), .Elements)
	testing.expectf(t, len(nested.spans) == 2 && nested.err == nil, "%v", nested)
	for text in ([]string{"c1 82 01 02", "c0 82 01 02", "d8 18 82 01 02", "d8 64 c1 82 01 02"}) {
		want := cbor.validate(testkit.hex(text))
		root := testkit.read_binary_records(t, reads, f, testkit.hex(text), .Elements)
		testing.expectf(t, len(root.spans) == 0 && root.err == want && want != nil, "%s: %v, validate %v", text, root, want)
		under := testkit.hex(fmt.tprintf("a1 61 61 %s", text))
		at := testkit.read_binary_records(t, reads, f, under, .Elements, at = {tape.Name("a")})
		testing.expectf(t, len(at.spans) == 0 && at.err == cbor.validate(under), "a: %s: %v", text, at)
	}
	members := testkit.read_binary_records(t, reads, f, testkit.hex("d9d9f7 a2 61 61 01 61 62 02"), .Members)
	testing.expectf(t, len(members.spans) == 2 && members.err == nil, "%v", members)
	number := testkit.read_binary_records(t, reads, f, testkit.hex("c4 82 20 01"), .Elements)
	testing.expectf(t, len(number.spans) == 0 && number.err == tape.Error(tape.Bad_Option{"framing"}), "%v", number)
	strict := testkit.read_binary_records(t, cbor.reads(.Preferred), cbor.as(.Preferred), testkit.hex("d8 02 83 01 02 03"), .Elements)
	testing.expect(t, len(strict.spans) == 0)
	for text in ([]string{"dc", "dd", "de", "df", "df 83 01 02 03", "d8"}) {
		for framing in ([]tape.Framing{.Elements, .Members}) {
			reserved := testkit.read_binary_records(t, reads, f, testkit.hex(text), framing)
			testing.expectf(t, len(reserved.spans) == 0, "%s: %v", text, reserved)
		}
	}
}

// The members of the root map are records, each with its key, of any kind a key has.
@(test)
members_are_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	reads, f := cbor.reads(.Cbor), cbor.as(.Cbor)
	got := testkit.read_binary_records(t, reads, f, testkit.hex("a3 61 61 01 0a 82 02 03 41 ff f6"), .Members)
	testing.expect_value(t, len(got.keys), 3)
	testing.expectf(t, got.keys[0] == "a" && got.keys[1] == "10" && got.keys[2] == "/w==", "%v", got.keys)
	testing.expect(t, got.spans[1] == {5, 8} && got.err == nil)
	indefinite := testkit.read_binary_records(t, reads, f, testkit.hex("bf 61 61 01 ff"), .Members)
	testing.expect(t, len(indefinite.keys) == 1 && indefinite.err == nil)
	bad_key := testkit.read_binary_records(t, reads, f, testkit.hex("a1 80 01"), .Members)
	testing.expect(t, len(bad_key.spans) == 0 && testkit.code_of(bad_key.err) == "bad_key")
	ordered := testkit.read_binary_records(t, cbor.reads(.Deterministic), cbor.as(.Deterministic), testkit.hex("a2 61 62 01 61 61 02"), .Members)
	testing.expect(t, len(ordered.spans) == 1 && testkit.code_of(ordered.err) == "key_order")
}

// The records refuse options they cannot take before any is read.
@(test)
records_refuse_options_they_cannot_take :: proc(t: ^testing.T) {
	testkit.deadline(t)
	lines := cbor.records_open(testkit.hex("01"), .Lines)
	out: [1]tape.Record
	testing.expect(t, cbor.records_validate(&lines, out[:]) == 0 && lines.err == tape.Error(tape.Bad_Option{"framing"}))
	dups := cbor.records_open(testkit.hex("01"), opts = {dups = .Refuse})
	answers: [1]tape.Span_Answer
	testing.expect(t, cbor.records_find(&dups, {}, out[:], answers[:]) == 0 && dups.err == tape.Error(tape.Bad_Option{"dups"}))
}

// Each record's answers are those of its own bytes read alone, whole and in windows: the items of a sequence, the
// elements of a root array and the members' values of a root map, under every spec, with no limit a root's records
// share.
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
	append(&elements, 0x85)
	append(&members, 0xa5)
	for h, k in PIECE_HEX[:5] {
		append(&elements, ..testkit.hex(h))
		append(&members, 0x61, 'a' + u8(k))
		append(&members, ..testkit.hex(h))
	}
	paths := [][]tape.Step{{}, {cbor.Index(0)}, {cbor.Index(-1)}, {cbor.All{}}, {cbor.Name("a")}, {cbor.Name("b"), cbor.Name("d")}}
	texts := [?]struct {
		src:     []u8,
		framing: tape.Framing,
	}{{items[:], .Concatenated}, {elements[:], .Elements}, {members[:], .Members}}
	for text in texts {
		for spec in cbor.Spec {
			for opts in ([]cbor.Options{{}, {tolerate = {.Invalid_Utf8}}, {dups = .First}}) {
				for cuts in ([][]int{nil, {len(text.src) / 2}, {1, 2, 3}, testkit.cuts_by(len(text.src), 3), testkit.cuts_by(len(text.src), 17)}) {
					run := testkit.Piece_Run{text.src, cbor.reads(spec), cbor.as(spec), opts, cuts}
					name := fmt.tprintf("%v %v", text.framing, spec)
					if !testkit.records_alone_agree(t, run, {framing = text.framing}, paths, name) {
						return
					}
				}
			}
		}
	}
}

// The records a format picked at run time opens read as the package's.
@(test)
records_open_through_the_reads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("01 02 03")
	r, err := cbor.reads(.Cbor).records(cbor.as(.Cbor), src, .Concatenated, {}, nil, context.allocator)
	testing.expect_value(t, err, nil)
	defer tape.destroy_records(r)
	out: [4]tape.Record
	testing.expect_value(t, tape.records_validate(r, out[:]), 0)
	testing.expect_value(t, r.index, 3)
}

// A tolerance a member's key takes is the record's: its answer reports it, as the value's own bytes would.
@(test)
members_report_the_tolerance_their_key_takes :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("a2 62 c328 01 61 62 02")
	r := cbor.records_open(src, .Members, opts = {tolerate = {.Invalid_Utf8}})
	out: [2]tape.Record
	answers: [2]tape.Span_Answer
	testing.expect_value(t, cbor.records_find(&r, {}, out[:], answers[:]), 2)
	testing.expect_value(t, r.err, nil)
	testing.expect(t, answers[0].tolerated && !answers[1].tolerated)
}

// A path takes as many steps as the text nests, each container of the framing held in memory past its first few, in
// a whole text and in one cut at every byte.
@(test)
records_at_a_long_path_read_through_every_step :: proc(t: ^testing.T) {
	testkit.deadline(t)
	DEPTH :: 100
	src := make([dynamic]u8, context.temp_allocator)
	path := make([dynamic]tape.Step, context.temp_allocator)
	for k in 0 ..< DEPTH {
		if k % 2 == 0 {
			append(&src, 0xa2, 0x61, 'z', 0x01, 0x61, 'k')
			append(&path, tape.Name("k"))
		} else {
			append(&src, 0x82, 0x00)
			append(&path, tape.Index(1))
		}
	}
	append(&src, 0x83, 0x01, 0x02, 0x03)
	got := testkit.read_binary_records(t, cbor.reads(.Cbor), cbor.as(.Cbor), src[:], .Elements, at = path[:])
	testing.expectf(t, len(got.spans) == 3 && got.spans[0] == {u64(len(src)) - 3, u64(len(src)) - 2} && got.err == nil, "%v", got)
	singles := make([]int, len(src) - 1, context.temp_allocator)
	cuts_list := make([][]int, len(src) - 1, context.temp_allocator)
	for cut in 1 ..< len(src) {
		singles[cut - 1] = cut
		cuts_list[cut - 1] = singles[cut - 1:cut]
	}
	run := testkit.Piece_Run{src[:], cbor.reads(.Cbor), cbor.as(.Cbor), {}, nil}
	testkit.records_pieces_agree_cuts(t, run, cuts_list, .Elements, nil, nil, "long path", path[:])
}

// A fault early in a window that more bytes follow ends the records there, and the window's caller keeps none of the
// text past it.
@(test)
records_in_pieces_end_at_a_fault_the_window_holds :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := make([dynamic]u8, context.temp_allocator)
	append(&src, 0x01, 0x1c)
	for _ in 0 ..< 4096 {
		append(&src, 0x02)
	}
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	r := cbor.records_open(src[:], .Concatenated, .Cbor, {pieces = &p})
	defer tape.destroy_records(&r)
	out: [4]tape.Record
	n := cbor.records_validate(&r, out[:])
	f, faulted := r.err.(tape.Fault)
	testing.expectf(t, faulted && f.at == 1 && !p.more && n == 0 && r.index == 1, "%d records of %d, %v, more %v keep %v", n, r.index, r.err, p.more, p.keep)
}

// A value off the path that the windows cut is passed a child at a time, nested values too, so each window's caller
// keeps only the child its end cuts.
@(test)
records_in_pieces_keep_only_the_child_a_window_cuts :: proc(t: ^testing.T) {
	testkit.deadline(t)
	WINDOW :: 12
	src := make([dynamic]u8, context.temp_allocator)
	append(&src, 0xa2, 0x61, 's', 0x99, 0x01, 0x2c)
	for _ in 0 ..< 300 {
		append(&src, 0x82, 0x01, 0xa1, 0x61, 'b', 0x82, 0x02, 0x03)
	}
	append(&src, 0x61, 'a', 0x83, 0x01, 0x02, 0x03)
	p := tape.Pieces{allocator = context.allocator}
	defer tape.destroy(&p)
	r := cbor.records_open(src[:WINDOW], .Elements, .Cbor, {pieces = &p}, {tape.Name("a")})
	defer tape.destroy_records(&r)
	out: [4]tape.Record
	records, kept := 0, u64(0)
	for {
		records += cbor.records_validate(&r, out[:])
		if !p.more {
			break
		}
		kept = max(kept, p.at - p.keep)
		end := min(p.at + WINDOW, u64(len(src)))
		p.from, p.last = p.keep, end == u64(len(src))
		testing.expect_value(t, tape.records_window(&r, src[p.keep:end]), nil)
	}
	testing.expectf(t, r.err == nil && r.index == 3 && records == 0 && kept < WINDOW, "%d records, %v, kept %d", r.index, r.err, kept)
	// A count the text does not reach is refused at its head, before a fault in the container, at every cut.
	for text in ([]string{"a2 61 73 99 01 2c 82 01 ff 61 61 83 01 02 03", "a2 61 73 99 01 2c 82 01 02 61 61 83 01 02 03", "a2 61 73 83 82 01 02 01 02 61 61 83 01 02 03"}) {
		bad := testkit.hex(text)
		every := make([]int, len(bad) - 1, context.temp_allocator)
		cuts_list := make([dynamic][]int, 0, len(bad), context.temp_allocator)
		for cut in 1 ..< len(bad) {
			every[cut - 1] = cut
			append(&cuts_list, every[cut - 1:cut])
		}
		append(&cuts_list, every)
		run := testkit.Piece_Run{bad, cbor.reads(.Cbor), cbor.as(.Cbor), {}, nil}
		if !testkit.records_pieces_agree_cuts(t, run, cuts_list[:], .Elements, nil, nil, text, {tape.Name("a")}) {
			return
		}
	}
}

// Parallel `.Concatenated` `records_validate`, `records_find`, and `records_scan` (whole-root and field demand)
// match serial runs across all specs, nested containers, scalar sequences, earliest faults, and `max_bytes`.
@(test)
concat_records_parallel_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	pool: host.Pool
	if perr := host.pool_init(&pool, 4); perr != nil {
		testing.expectf(t, false, "pool_init failed: %v", perr)
		return
	}
	defer host.pool_destroy(&pool)

	// Build a >= 256 KB deterministic/preferred CBOR sequence of maps with nested maps and arrays.
	seq := make([dynamic]u8, 0, 260 * 1024, context.temp_allocator)
	for i in 0 ..< 4500 {
		// Deterministic length-first key order: "id" (2), "meta" (4), "status" (6)
		append(&seq, 0xa3)
		append(&seq, 0x62, 'i', 'd', 0x68, 'r', 'e', 'q', '-', '0' + u8(i % 10), 'a', 'b', 'c')
		append(&seq, 0x64, 'm', 'e', 't', 'a', 0xa2, 0x61, 'a', u8(i % 20), 0x61, 'b', 0x82, 0x01, 0x02)
		append(&seq, 0x66, 's', 't', 'a', 't', 'u', 's', 0x19, 0x00, 0xc8)
	}

	// Build a >= 256 KB sequence of pure scalars.
	scalars := make([dynamic]u8, 0, 200 * 1024, context.temp_allocator)
	for i in 0 ..< 200_000 {
		append(&scalars, u8(i % 24))
	}

	// 1. Validate parity across all 4 specs (valid, earliest faults, and max_bytes).
	for spec in cbor.Spec {
		for src in ([][]u8{seq[:], scalars[:]}) {
			rs := cbor.records_open(src, .Concatenated, spec)
			defer tape.destroy_records(&rs)
			rp := cbor.records_open(src, .Concatenated, spec, {runner = &pool.runner})
			defer tape.destroy_records(&rp)
			out_s, out_p: [64]tape.Record
			ns := cbor.records_validate(&rs, out_s[:])
			np := cbor.records_validate(&rp, out_p[:])
			testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err && rs.at == rp.at,
				"validate %v: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
				spec, ns, rs.index, rs.pos, rs.err, np, rp.index, rp.pos, rp.err)
		}
	}

	// Earliest-fault parity at start, middle, and tail.
	for bad_pos in ([?]int{0, len(seq) / 3, (len(seq) * 2) / 3, len(seq) - 3}) {
		corrupt := make([]u8, len(seq), context.temp_allocator)
		copy(corrupt, seq[:])
		corrupt[bad_pos] = 0xff
		for spec in ([?]cbor.Spec{.Cbor, .Preferred, .Deterministic}) {
			rs := cbor.records_open(corrupt, .Concatenated, spec)
			defer tape.destroy_records(&rs)
			rp := cbor.records_open(corrupt, .Concatenated, spec, {runner = &pool.runner})
			defer tape.destroy_records(&rp)
			out_s, out_p: [64]tape.Record
			_ = cbor.records_validate(&rs, out_s[:])
			_ = cbor.records_validate(&rp, out_p[:])
			testing.expectf(t, rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err,
				"fault at %d (%v): serial=(idx=%d pos=%d err=%v) par=(idx=%d pos=%d err=%v)",
				bad_pos, spec, rs.index, rs.pos, rs.err, rp.index, rp.pos, rp.err)
		}
	}

	// `max_bytes` parity.
	{
		rs := cbor.records_open(seq[:], .Concatenated, .Cbor)
		rs.max_bytes = 20
		defer tape.destroy_records(&rs)
		rp := cbor.records_open(seq[:], .Concatenated, .Cbor, {runner = &pool.runner})
		rp.max_bytes = 20
		defer tape.destroy_records(&rp)
		out_s, out_p: [64]tape.Record
		_ = cbor.records_validate(&rs, out_s[:])
		_ = cbor.records_validate(&rp, out_p[:])
		testing.expectf(t, rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err,
			"max_bytes: serial=(idx=%d pos=%d err=%v) par=(idx=%d pos=%d err=%v)",
			rs.index, rs.pos, rs.err, rp.index, rp.pos, rp.err)
	}

	// 2. Parallel `records_find` parity across batches.
	{
		path := [1]tape.Step{tape.Name("id")}
		rs := cbor.records_open(seq[:], .Concatenated, .Cbor)
		defer tape.destroy_records(&rs)
		rp := cbor.records_open(seq[:], .Concatenated, .Cbor, {runner = &pool.runner})
		defer tape.destroy_records(&rp)
		out_s, out_p: [256]tape.Record
		ans_s, ans_p: [256]tape.Span_Answer
		for {
			ns := cbor.records_find(&rs, path[:], out_s[:], ans_s[:])
			np := cbor.records_find(&rp, path[:], out_p[:], ans_p[:])
			testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err,
				"find batch: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
				ns, rs.index, rs.pos, rs.err, np, rp.index, rp.pos, rp.err)
			if ns != np {
				break
			}
			for i in 0 ..< ns {
				testing.expectf(t, out_s[i] == out_p[i] && ans_s[i] == ans_p[i], "find[%d] mismatch", i)
			}
			if ns < len(out_s) {
				break
			}
		}
	}

	// 3. Parallel `records_scan` parity for both whole-root demand `{{}}` and field demand.
	dem_whole, derr1 := cbor.demand_of([][]tape.Step{{}})
	testing.expect_value(t, derr1, nil)
	defer cbor.destroy(&dem_whole)

	p_id := [1]tape.Step{tape.Name("id")}
	p_st := [1]tape.Step{tape.Name("status")}
	dem_fields, derr2 := cbor.demand_of([][]tape.Step{p_id[:], p_st[:]})
	testing.expect_value(t, derr2, nil)
	defer cbor.destroy(&dem_fields)

	for dem in ([2]^tape.Demand{&dem_whole, &dem_fields}) {
		rs := cbor.records_open(seq[:], .Concatenated, .Cbor)
		defer tape.destroy_records(&rs)
		rp := cbor.records_open(seq[:], .Concatenated, .Cbor, {runner = &pool.runner})
		defer tape.destroy_records(&rp)
		out_s, out_p: [256]tape.Record
		doc_s, doc_p: [256]tape.Document
		for {
			ns := cbor.records_scan(&rs, dem, out_s[:], doc_s[:])
			np := cbor.records_scan(&rp, dem, out_p[:], doc_p[:])
			testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err,
				"scan batch: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
				ns, rs.index, rs.pos, rs.err, np, rp.index, rp.pos, rp.err)
			if ns != np {
				break
			}
			for i in 0 ..< ns {
				testing.expectf(t, out_s[i] == out_p[i] && len(doc_s[i].nodes) == len(doc_p[i].nodes) && doc_s[i].root_close == doc_p[i].root_close,
					"scan[%d] mismatch: s=(%d close=%d) p=(%d close=%d)",
					i, len(doc_s[i].nodes), doc_s[i].root_close, len(doc_p[i].nodes), doc_p[i].root_close)
			}
			if ns < len(out_s) {
				break
			}
		}
	}
}

// Parallel `.Concatenated` records over payloads containing decoy container headers (`0x99`/`0x9a`/`0x9f`/`0x87`/`0xbf`)
// inside float64/u32/u16 values, trailing same-lead nested maps, and heterogeneous top-level items match serial exactly.
@(test)
concat_records_parallel_decoys_and_nested_agree :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	pool: host.Pool
	if perr := host.pool_init(&pool, 6); perr != nil {
		testing.expectf(t, false, "pool_init failed: %v", perr)
		return
	}
	defer host.pool_destroy(&pool)

	// 1. Homogeneous `0xa4` maps with decoy `0x99`/`0x9a`/`0x9f`/`0x87`/`0xbf` bytes inside u16, u32, and float64 payloads.
	decoy_seq := make([dynamic]u8, 0, 280 * 1024, context.temp_allocator)
	decoy_floats := [4][8]u8{
		{0x40, 0x71, 0x99, 0xff, 0xff, 0x74, 0xbc, 0x6a}, // embedded 0x99 0xffff (huge 2-byte array)
		{0x40, 0x9a, 0x00, 0x10, 0x00, 0x00, 0x01, 0x02}, // embedded 0x9a (4-byte array)
		{0x40, 0x9f, 0xbf, 0x87, 0x8c, 0x98, 0xfe, 0x01}, // embedded 0x9f/0xbf/0x87/0x98
		{0x40, 0xb9, 0x7f, 0xff, 0x9b, 0x00, 0x00, 0x01}, // embedded 0xb9 (huge 2-byte map)
	}
	for i in 0 ..< 4200 {
		append(&decoy_seq, 0xa4)
		append(&decoy_seq, 0x62, 'i', 'd', 0x68, 'r', 'e', 'q', '-', '0' + u8(i % 10), 'x', 'y', 'z')
		append(&decoy_seq, 0x66, 's', 't', 'a', 't', 'u', 's', 0x19, 0x01, 0x87)
		append(&decoy_seq, 0x65, 'b', 'y', 't', 'e', 's', 0x1a, 0x00, 0x99, 0xff, 0x23)
		f := decoy_floats[i & 3]
		append(&decoy_seq, 0x63, 'l', 'a', 't', 0xfb, f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7])
	}

	// 2. Trailing inner map with the exact same `0xa3` lead byte as its enclosing top-level map.
	nested_same_lead := make([dynamic]u8, 0, 260 * 1024, context.temp_allocator)
	for i in 0 ..< 4500 {
		append(&nested_same_lead, 0xa3)
		append(&nested_same_lead, 0x62, 'i', 'd', 0x65, 'r', '0' + u8(i % 10), 'a', 'b', 'c')
		append(&nested_same_lead, 0x61, 'n', 0x19, 0x01, 0x99)
		append(&nested_same_lead, 0x64, 't', 'a', 'i', 'l', 0xa3, 0x61, 'x', 0x01, 0x61, 'y', 0x02, 0x61, 'z', u8(i % 24))
	}

	// 3. Heterogeneous sequence mixing varying map sizes, arrays, tags, and scalars.
	hetero := make([dynamic]u8, 0, 260 * 1024, context.temp_allocator)
	for i in 0 ..< 5500 {
		switch i % 4 {
		case 0:
			append(&hetero, 0xa2, 0x62, 'i', 'd', u8(i % 24), 0x61, 'f', 0xfb, 0x40, 0x99, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9a)
		case 1:
			append(&hetero, 0x83, 0x01, 0x64, 'a', 'b', 'c', 'd', 0x19, 0x01, 0x87)
		case 2:
			append(&hetero, 0xc1, 0x1a, 0x65, 0x99, 0xbf, 0x10)
		case 3:
			append(&hetero, 0xa5, 0x61, 'a', 0x01, 0x61, 'b', 0x02, 0x61, 'c', 0x03, 0x61, 'd', 0x04, 0x62, 'i', 'd', 0x63, 'k', 'e', 'y')
		}
	}

	dem_whole, derr1 := cbor.demand_of([][]tape.Step{{}})
	testing.expect_value(t, derr1, nil)
	defer cbor.destroy(&dem_whole)

	p_id := [1]tape.Step{tape.Name("id")}
	dem_id, derr2 := cbor.demand_of([][]tape.Step{p_id[:]})
	testing.expect_value(t, derr2, nil)
	defer cbor.destroy(&dem_id)

	for src, case_i in ([][]u8{decoy_seq[:], nested_same_lead[:], hetero[:]}) {
		// Validate parity
		rs := cbor.records_open(src, .Concatenated, .Cbor)
		defer tape.destroy_records(&rs)
		rp := cbor.records_open(src, .Concatenated, .Cbor, {runner = &pool.runner})
		defer tape.destroy_records(&rp)
		out_s, out_p: [64]tape.Record
		ns := cbor.records_validate(&rs, out_s[:])
		np := cbor.records_validate(&rp, out_p[:])
		testing.expectf(t, ns == np && rs.index == rp.index && rs.pos == rp.pos && rs.err == rp.err && rs.at == rp.at,
			"case %d validate: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
			case_i, ns, rs.index, rs.pos, rs.err, np, rp.index, rp.pos, rp.err)

		// Find parity
		{
			fs := cbor.records_open(src, .Concatenated, .Cbor)
			defer tape.destroy_records(&fs)
			fp := cbor.records_open(src, .Concatenated, .Cbor, {runner = &pool.runner})
			defer tape.destroy_records(&fp)
			ro_s, ro_p: [512]tape.Record
			an_s, an_p: [512]tape.Span_Answer
			for {
				fns := cbor.records_find(&fs, p_id[:], ro_s[:], an_s[:])
				fnp := cbor.records_find(&fp, p_id[:], ro_p[:], an_p[:])
				testing.expectf(t, fns == fnp && fs.index == fp.index && fs.pos == fp.pos && fs.err == fp.err,
					"case %d find: serial=(%d idx=%d pos=%d) par=(%d idx=%d pos=%d)",
					case_i, fns, fs.index, fs.pos, fnp, fp.index, fp.pos)
				if fns != fnp {
					break
				}
				for i in 0 ..< fns {
					testing.expectf(t, ro_s[i] == ro_p[i] && an_s[i] == an_p[i], "case %d find[%d] mismatch", case_i, i)
				}
				if fns < len(ro_s) {
					break
				}
			}
		}

		// Scan parity (whole-root & field)
		for dem in ([2]^tape.Demand{&dem_whole, &dem_id}) {
			ss := cbor.records_open(src, .Concatenated, .Cbor)
			defer tape.destroy_records(&ss)
			sp := cbor.records_open(src, .Concatenated, .Cbor, {runner = &pool.runner})
			defer tape.destroy_records(&sp)
			ro_s, ro_p: [512]tape.Record
			dc_s, dc_p: [512]tape.Document
			for {
				sns := cbor.records_scan(&ss, dem, ro_s[:], dc_s[:])
				snp := cbor.records_scan(&sp, dem, ro_p[:], dc_p[:])
				testing.expectf(t, sns == snp && ss.index == sp.index && ss.pos == sp.pos && ss.err == sp.err,
					"case %d scan: serial=(%d idx=%d pos=%d err=%v) par=(%d idx=%d pos=%d err=%v)",
					case_i, sns, ss.index, ss.pos, ss.err, snp, sp.index, sp.pos, sp.err)
				if sns != snp {
					break
				}
				for i in 0 ..< sns {
					testing.expectf(t, ro_s[i] == ro_p[i] && len(dc_s[i].nodes) == len(dc_p[i].nodes) && dc_s[i].root_close == dc_p[i].root_close,
						"case %d scan[%d] mismatch", case_i, i)
				}
				if sns < len(ro_s) {
					break
				}
			}
		}
	}
}

@(test)
cbor_records_frame_key_honors_step_budget :: proc(t: ^testing.T) {
	testkit.deadline(t)
	// Map {"a": [1], "b": [2]} under `.Members`: root map takes 1 step, `"a": [1]` takes 1 step, `"b": [2]` exceeds `steps = 2`.
	src := []u8{0xa2, 0x61, 'a', 0x81, 0x01, 0x61, 'b', 0x81, 0x02}
	r := cbor.records_open(src, .Members, .Cbor, {budget = {steps = 2}})
	defer tape.destroy_records(&r)
	out: [4]tape.Record
	n := cbor.records_validate(&r, out[:])
	testing.expect_value(t, n, 0)
	testing.expect_value(t, r.index, u64(1))
	ex, is_ex := r.err.(tape.Exceeded)
	testing.expectf(t, is_ex && ex.kind == .Steps, "expected Steps exceeded, got %v", r.err)

	// And once inside the map, if `r.steps == 0` before `frame_key`, `frame_key` refuses with `Steps` exceeded (matching `msgpack`).
	r2 := cbor.records_open(src, .Members, .Cbor, {budget = {steps = 2}})
	defer tape.destroy_records(&r2)
	ans: [1]tape.Span_Answer
	testing.expect_value(t, cbor.records_find(&r2, nil, out[:1], ans[:]), 1)
	r2.steps = 0
	n2 := cbor.records_validate(&r2, out[:])
	testing.expect_value(t, n2, 0)
	ex2, is_ex2 := r2.err.(tape.Exceeded)
	testing.expectf(t, is_ex2 && ex2.kind == .Steps, "expected Steps exceeded in frame_key on r.steps == 0, got %v", r2.err)
}
