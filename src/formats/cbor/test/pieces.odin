package cbor_tests

import "core:slice"
import "core:testing"
import "stury:formats/cbor"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:testkit"

// Reads of a CBOR text in pieces, each window starting at the read's `keep`, against reads of the whole text.

@(test)
pieces_of_an_empty_text_end :: proc(t: ^testing.T) {
	testkit.deadline(t)
	specs := cbor_specs()
	testkit.binary_expect_pieces_empty(t, specs[:])
}

@(test)
pieces_agree_with_whole_reads :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := cbor_specs()
	testkit.binary_expect_pieces_agree_hex(t, specs[:], PIECE_HEX[:])
}

@(test)
pieces_agree_on_generated_items :: proc(t: ^testing.T) {
	testkit.deadline(t)
	testkit.binary_expect_pieces_agree_generated(t, {cbor.reads(.Cbor), cbor.as(.Cbor)}, 0xcb2, random_item)
}

// A window that cuts an element keeps the element's first byte, and the open path names the key of its array.
@(test)
pieces_keep_the_cut_item :: proc(t: ^testing.T) {
	testkit.deadline(t)
	src := testkit.hex("a2 61 61 01 61 62 82 01 63 636363")
	testkit.binary_expect_pieces_keep_cut_item(t, {cbor.reads(.Cbor), cbor.as(.Cbor)}, src, 10, 8, "b")
	// G264-F01: no duplicate container entries in `Pieces.open` across `.Skip`/`.Rest`/`.Keep`/`.Keep_Stubs` cuts.
	keep_hex :: "a3 61 6b 82 01 a1 64 6e657374 81 a1 64 6c656166 65 68656c6c6f 65 7374756273 82 a1 61 61 01 a1 61 62 a1 64 6c656166 65 68656c6c6f 61 7a 09"
	wcases := [?]struct { name, hex: string, cut: int, path: []tape.Step, grains: []tape.Grain, open: []tape.Step }{
		{"skip", "82 81 a1 64 64656570 81 a1 64 6c656166 65 68656c6c6f a1 66 746172676574 18 2a", 19, {tape.Index(1), tape.Name("target")}, {}, {tape.Index(0), tape.Index(0), tape.Name("deep"), tape.Index(0), tape.Name("leaf")}},
		{"rest", "82 a1 66 746172676574 18 2a a1 64 7461696c a1 63 737562 82 09 a1 64 6c656166 65 68656c6c6f", -1, {tape.Index(0), tape.Name("target")}, {}, {tape.Index(1), tape.Name("tail"), tape.Name("sub"), tape.Index(1), tape.Name("leaf")}},
		{"keep", keep_hex, 21, {tape.Name("k")}, {}, {tape.Name("k"), tape.Index(1), tape.Name("nest"), tape.Index(0), tape.Name("leaf")}},
		{"keep_stubs", keep_hex, -4, {tape.Name("stubs")}, {tape.Grain.Keys}, {tape.Name("stubs"), tape.Index(1), tape.Name("b"), tape.Name("leaf")}},
	}
	for c in wcases {
		ws := testkit.hex(c.hex); cut := c.cut if c.cut > 0 else len(ws) + c.cut
		wp := tape.Pieces{allocator = context.allocator}; defer tape.destroy(&wp)
		wd, _ := tape.demand_of({c.path}, grains = c.grains, allocator = context.temp_allocator)
		d1, e1 := cbor.scan(ws[:cut], &wd, .Cbor, {}, {pieces = &wp}); tape.destroy(&d1)
		testing.expectf(t, e1 == nil && wp.more && slice.equal(wp.open, c.open), "%s open=%v want=%v err=%v", c.name, wp.open, c.open, e1)
		wp.from, wp.last = wp.keep, true
		d2, e2 := cbor.scan(ws[wp.keep:], &wd, .Cbor, {}, {pieces = &wp}); tape.destroy(&d2)
		testing.expectf(t, e2 == nil && !wp.more && len(wp.open) == 0, "%s finish err=%v more=%v open=%v", c.name, e2, wp.more, wp.open)
	}
	// R1 C.1: `.Expects` hook under `.Windows` still tracks matched short keys in `Pieces.open`.
	EH :: struct { protocol: hook.Protocol({.Expects}, hook.Unused, hook.Unused, hook.Unused), expected: ^hook.Expected_Memo }
	ek := [2]hook.Expected_Key{hook.expected_key("a"), hook.expected_key("b")}
	eh: EH; ep := tape.Pieces{allocator = context.allocator}; defer tape.destroy(&ep)
	er := hook.Regs{b = u64(uintptr(&ek[0]))}
	on_e :: proc "contextless" (_: ^EH, s: hook.Regs, _: tape.Token) -> (hook.Regs, hook.Action) { return s, .Next }
	esrc := testkit.hex("a1 61 61 81 01")
	_, eerr, _ := cbor.walk(esrc[:4], .Cbor, {pieces = &ep}, &eh, &er, on_e)
	testing.expectf(t, eerr == nil && ep.more && slice.equal(ep.open, []tape.Step{tape.Name("a")}), "expects open=%v err=%v", ep.open, eerr)
}

// Sequences of the texts read in pieces: valid items one after another, each other text after a valid item, items
// nesting past the levels a framing across windows holds, a break out of place, a count past the text's end, and a
// map cut short.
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
	deep := make([dynamic]u8, context.temp_allocator)
	append(&deep, 0x01)
	for _ in 0 ..< 70 {
		append(&deep, 0x81)
	}
	append(&deep, 0x9f, 0x7f, 0x61, 0x61, 0xff, 0xff, 0x02)
	append(&texts, deep[:], testkit.hex("01 82 01 ff 02"), testkit.hex("01 9b 0000000000000100 01 02 03"), testkit.hex("01 bf 61 61 01 ff a1 61"))
	return texts[:]
}

@(test)
records_in_pieces_agree_with_whole_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := cbor_specs()
	testkit.binary_expect_records_pieces_cuts(t, specs[:], sequence_texts())
}

@(test)
container_records_in_pieces_agree_with_whole_records :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	specs := cbor_specs()
	texts := []string {
		"83 01 82 02 03 a1 61 61 04",
		"a3 61 61 82 01 02 61 62 a1 61 62 05 61 63 06",
		"a2 61 62 01 61 61 02",
		"a2 61 61 01 61 61 02",
		"a1 61 61 a2 61 62 01 61 62 02",
		"d9 d9f7 9f 01 a1 61 61 9f 02 03 ff ff",
		"bf 61 61 82 01 02 61 62 bf 61 63 01 ff ff",
		"83 01 02",
		"82 01 02 03",
		"a1 61 61 83 01 02 03 00",
		"82 01 1c",
		"c2 41 01",
		"a1 61 61 c2 41 01",
		"82 81 81 81 01 a1 61 62 81 02",
		PIECE_HEX[5],
		"a2 61 61 9f 01 7f 61 78 ff ff 61 62 82 63 e282ac 63 ff6162",
		"84 38 a7 c2 49 00 00 00 00 00 00 00 34 f1 d8 18 40",
		"a3 61 61 01 61 62 02",
	}
	ats := [][]tape.Step{nil, {tape.Name("a")}, {tape.Index(0)}, {tape.Name("a"), tape.Index(1)}, {tape.Index(1), tape.Name("b")}}
	testkit.binary_expect_container_records_pieces(t, specs[:], texts, ats)
}

// The chunks of an indefinite string a window held whole are read once: a read of the text in windows that start at the
// first byte, with every completed chunk (head + payload) overwritten by illegal head `0x1c`, is the
// whole read's. The chunk the window cut is read again from its head.
@(test)
indefinite_chunks_are_read_once_across_windows :: proc(t: ^testing.T) {
	testkit.deadline(t)
	CHUNK :: 60
	src := make([dynamic]u8, context.temp_allocator)
	defer free_all(context.temp_allocator)
	for pcase in ([?]struct { pre, tail: []u8, major: u8 }{
		{{0x9f, 0x7f}, {0xff, 0xff}, 0x7f},
		{{0x9f, 0x5f}, {0xff, 0xff}, 0x5f},
		{{0xc2, 0x5f}, {0xff}, 0x5f},
		{{0xc4, 0x82, 0x00, 0xc2, 0x5f}, {0xff}, 0x5f},
	}) {
		clear(&src)
		append(&src, ..pcase.pre)
		for _ in 0 ..< 40 {
			append(&src, pcase.major & 0xe0 | 0x18, CHUNK)
			for _ in 0 ..< CHUNK {
				append(&src, 'a')
			}
		}
		append(&src, ..pcase.tail)
		for size in ([]int{7, 64, 100, 250}) {
			for opts in ([]cbor.Options{{}, {tolerate = {.Invalid_Utf8}}}) {
				text := slice.clone(src[:], context.temp_allocator)
				p := tape.Pieces {
					allocator = context.allocator,
				}
				defer tape.destroy(&p)
				run := opts
				run.pieces = &p
				err: tape.Error
				done := len(pcase.pre)
				for to := size; ; to += size {
					to = min(to, len(text))
					p.last = to == len(text)
					err = cbor.validate(text[:to], .Cbor, run)
					if !p.more || err != nil {
						break
					}
					// Poison completed chunks (head + payload) with illegal head `0x1c` so any re-read faults across all matrix cells.
					for done + 2 + CHUNK <= min(to, len(text) - len(pcase.tail)) {
						slice.fill(text[done:][:2 + CHUNK], 0x1c)
						done += 2 + CHUNK
					}
				}
				testing.expectf(t, err == nil, "window %d, %v, pre %x: %v", size, opts.tolerate, pcase.pre, err)
			}
		}
	}
	// B182 C1: strict rejects `c0 7f` immediately; `.Cbor` accepts valid chunked RFC 3339 date and rejects bad chunk.
	dp := tape.Pieces{allocator = context.allocator}; defer tape.destroy(&dp)
	derr := cbor.validate(testkit.hex("c0 7f 61 32"), .Preferred, {pieces = &dp})
	testing.expect(t, testkit.code_of(derr) == "not_preferred" && !dp.more)
	for dc in ([?]struct { hex, code: string }{{"c0 7f 64 32303133 65 2d30332d32 65 315432303a 65 30343a3030 61 5a ff", ""}, {"c0 7f 61 32 01 ff", "bad_chunk"}}) {
		ds := testkit.hex(dc.hex); p2 := tape.Pieces{allocator = context.allocator}
		e2: tape.Error
		for to := 7; ; to += 7 {
			to = min(to, len(ds)); p2.last = to == len(ds)
			if e2 = cbor.validate(ds[:to], .Cbor, {pieces = &p2}); !p2.more || e2 != nil { break }
		}
		tape.destroy(&p2)
		testing.expectf(t, (dc.code == "" && e2 == nil) || testkit.code_of(e2) == dc.code, "%s: %v", dc.hex, e2)
	}
}

// `builder_so_far` drops non-comment facts (such as CBOR `.Tag`) attached to a dropped trailing key or to a cut node
// past `count`, never leaving an out-of-bounds `Fact.node`.
@(test)
so_far_drops_facts_past_cut :: proc(t: ^testing.T) {
	testkit.deadline(t)
	defer free_all(context.temp_allocator)
	// Map {"a": tag(0)("x")} cut right after key "a" and tag(0); array [tag(0)(1)] cut right after tag(0).
	cases := [?]struct {
		full: string,
		cut:  int,
	}{
		{"a1 61 61 c0 61 78", 4},
		{"81 c0 01", 2},
	}
	for c in cases {
		src := testkit.hex(c.full)
		p := tape.Pieces{so_far = true, allocator = context.allocator}
		defer tape.destroy(&p)
		doc, err := cbor.build(src[:c.cut], .Cbor, {pieces = &p})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "%s cut %d: %v", c.full, c.cut, err)
		testing.expect_value(t, len(doc.facts), 0)
		testing.expect(t, .Tag_Number not_in doc.present)
	}
}
