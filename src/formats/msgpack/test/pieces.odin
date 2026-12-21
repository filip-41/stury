package msgpack_tests

import "core:slice"
import "core:testing"
import "stury:lib/core/tape"
import "stury:formats/msgpack"
import "stury:testkit"

// Piece-by-piece streaming MessagePack reads across arbitrary cuts and window sizes.

@(test)
pieces_of_an_empty_text_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	specs := msgpack_specs()
	testkit.binary_expect_pieces_empty(t, specs[:])
}

@(test)
pieces_agree_with_whole_reads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := msgpack_specs()
	hexes := PIECE_HEX
	testkit.binary_expect_pieces_agree_hex(t, specs[:], hexes[:])
}

@(test)
pieces_agree_on_generated_items :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.binary_expect_pieces_agree_generated(t, {msgpack.reads(.Msgpack), msgpack.as(.Msgpack)}, 0x99a2, random_item)
}

@(test)
pieces_keep_the_cut_item :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("82 a1 61 01 a1 62 92 01 a3 636363")
	testkit.binary_expect_pieces_keep_cut_item(t, {msgpack.reads(.Msgpack), msgpack.as(.Msgpack)}, src, 10, 8, "b")
}

@(private = "file")
sequence_texts :: proc() -> [][]u8 {
	texts := make([dynamic][]u8, context.temp_allocator)
	valid := make([dynamic]u8, context.temp_allocator)
	for h in PIECE_HEX[:5] {
		append(&valid, ..testkit.hex(h))
	}
	append(&texts, valid[:])
	for h in PIECE_HEX[5:] {
		text := make([dynamic]u8, context.temp_allocator)
		append(&text, ..testkit.hex(PIECE_HEX[0]))
		append(&text, ..testkit.hex(h))
		append(&texts, text[:])
	}
	return texts[:]
}

@(test)
records_in_pieces_agree_with_whole_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := msgpack_specs()
	testkit.binary_expect_records_pieces_cuts(t, specs[:], sequence_texts())
}

@(test)
container_records_in_pieces_agree_with_whole_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := msgpack_specs()
	texts := []string {
		"93 01 92 02 03 81 a1 61 04",
		"83 a1 61 92 01 02 a1 62 81 a1 62 05 a1 63 06",
		"82 a1 62 01 a1 61 02",
		"82 a1 61 01 a1 61 02",
		"81 a1 61 82 a1 62 01 a1 62 02",
		"93 01 02",
		"92 01 02 03",
		"92 01 c1",
		"dd 00 00 01 00 01 02 03",
		"83 a1 61 01 a1 62 02",
	}
	ats := [][]tape.Step{nil, {tape.Name("a")}, {tape.Index(0)}, {tape.Name("a"), tape.Index(1)}}
	testkit.binary_expect_container_records_pieces(t, specs[:], texts, ats)
}

@(test)
so_far_drops_facts_past_cut :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// Map {"a": ts(0)} cut inside timestamp payload; array [ext(1, 0xaa)] cut after header.
	cases := [?]struct {
		full: string,
		cut:  int,
	}{
		{"81 a1 61 d6 ff 00000001", 6},
		{"91 d4 01 aa", 2},
	}
	for c in cases {
		src := testkit.hex(c.full)
		p := tape.Pieces{so_far = true, allocator = context.allocator}
		defer tape.destroy(&p)
		doc, err := msgpack.build(src[:c.cut], .Msgpack, {pieces = &p})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "%s cut %d: %v", c.full, c.cut, err)
		for f in doc.facts {
			testing.expectf(t, int(f.node) < len(doc.nodes), "%s: OOB fact node %d >= %d", c.full, f.node, len(doc.nodes))
		}
	}
}

@(test)
pieces_open_inside_skipped_and_kept_containers :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)

	// Exercises `.Skip`, `.Rest`, `.Keep`, and `.Keep_Stubs` cuts inside nested `"hello"` values.
	keep_src :: "83 a1 6b 92 01 81 a4 6e657374 91 81 a4 6c656166 a5 68656c6c6f a5 7374756273 82 a1 61 01 a1 62 81 a4 6c656166 a5 68656c6c6f a1 7a 09"
	cases := [?]struct {
		name:    string,
		hex:     string,
		cut_end: int, // if > 0, slice `src[:cut_end]`; if < 0, slice `src[:len(src) + cut_end]`
		path:    []tape.Step,
		grains:  []tape.Grain,
		open:    []tape.Step,
		ans_lo:  int, // >= 0 checks `answer.lo`; -1 checks `len(doc2.nodes) == len(whole.nodes)`
	}{
		{"skip", "92 91 81 a4 64656570 91 81 a4 6c656166 a5 68656c6c6f 81 a6 746172676574 2a", 19, {tape.Index(1), tape.Name("target")}, {}, {tape.Index(0), tape.Index(0), tape.Name("deep"), tape.Index(0), tape.Name("leaf")}, -2},
		{"rest", "92 81 a6 746172676574 2a 81 a4 7461696c 81 a3 737562 92 09 81 a4 6c656166 a5 68656c6c6f", -1, {tape.Index(0), tape.Name("target")}, {}, {tape.Index(1), tape.Name("tail"), tape.Name("sub"), tape.Index(1), tape.Name("leaf")}, 9},
		{"keep", keep_src, 21, {tape.Name("k")}, {}, {tape.Name("k"), tape.Index(1), tape.Name("nest"), tape.Index(0), tape.Name("leaf")}, -1},
		{"keep_stubs", keep_src, -4, {tape.Name("stubs")}, {tape.Grain.Keys}, {tape.Name("stubs"), tape.Name("b"), tape.Name("leaf")}, -3},
	}
	for c in cases {
		src := testkit.hex(c.hex)
		cut := c.cut_end if c.cut_end > 0 else len(src) + c.cut_end
		p := tape.Pieces{allocator = context.allocator}
		defer tape.destroy(&p)
		d, _ := tape.demand_of({c.path}, grains = c.grains, allocator = context.temp_allocator)
		doc1, serr1 := msgpack.scan(src[:cut], &d, .Msgpack, {}, {pieces = &p})
		tape.destroy(&doc1)
		testing.expectf(t, serr1 == nil && p.more && slice.equal(p.open, c.open), "%s open=%v, want %v (err=%v)", c.name, p.open, c.open, serr1)

		p.from, p.last = p.keep, true
		doc2, serr2 := msgpack.scan(src[p.keep:], &d, .Msgpack, {}, {pieces = &p})
		defer tape.destroy(&doc2)
		testing.expectf(t, serr2 == nil && !p.more && len(p.open) == 0, "%s finish: err=%v more=%v open=%v", c.name, serr2, p.more, p.open)
		if c.ans_lo >= 0 {
			ans, pres, _ := tape.answer({doc = &doc2}, 0, 0)
			testing.expectf(t, pres == .Found && doc2.nodes[ans].lo == u64(c.ans_lo), "%s ans", c.name)
		} else if c.ans_lo == -2 {
			ans, pres, _ := tape.answer({doc = &doc2}, 0, 0)
			testing.expectf(t, pres == .Found && doc2.nodes[ans].lo == u64(len(src) - 1), "%s ans", c.name)
		} else if c.ans_lo == -1 {
			whole, _ := msgpack.scan(src, &d, .Msgpack, {}, {}, context.temp_allocator)
			testing.expect_value(t, len(doc2.nodes), len(whole.nodes))
		}
	}
}
