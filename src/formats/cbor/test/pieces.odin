package cbor_tests

import "core:slice"
import "core:testing"
import "stury:formats/cbor"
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
	hexes := PIECE_HEX
	testkit.binary_expect_pieces_agree_hex(t, specs[:], hexes[:])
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
		"9b 0000000000000100 01 02 03",
		"a2 61 61 9f 01 7f 61 78 ff ff 61 62 82 63 e282ac 63 ff6162",
		"84 38 a7 c2 49 00 00 00 00 00 00 00 34 f1 d8 18 40",
		"a3 61 61 01 61 62 02",
	}
	ats := [][]tape.Step{nil, {tape.Name("a")}, {tape.Index(0)}, {tape.Name("a"), tape.Index(1)}, {tape.Index(1), tape.Name("b")}}
	testkit.binary_expect_container_records_pieces(t, specs[:], texts, ats)
}

// The chunks of an indefinite string a window held whole are read once: a read of the text in windows that start at the
// first byte, with the payload of every chunk the last window held whole overwritten by a byte no text holds, is the
// whole read's. The chunk the window cut is read again from its head.
@(test)
indefinite_chunks_are_read_once_across_windows :: proc(t: ^testing.T) {
	testkit.deadline(t)
	CHUNK :: 60
	src := make([dynamic]u8, context.temp_allocator)
	defer free_all(context.temp_allocator)
	for major in ([]u8{0x7f, 0x5f}) {
		clear(&src)
		append(&src, 0x9f, major)
		for _ in 0 ..< 40 {
			append(&src, major & 0xe0 | 0x18, CHUNK)
			for _ in 0 ..< CHUNK {
				append(&src, 'a')
			}
		}
		append(&src, 0xff, 0xff)
		for size in ([]int{7, 64, 100, 250}) {
			for opts in ([]cbor.Options{{}, {tolerate = {.Invalid_Utf8}}}) {
				text := slice.clone(src[:], context.temp_allocator)
				p := tape.Pieces {
					allocator = context.allocator,
				}
				defer cbor.destroy(&p)
				run := opts
				run.pieces = &p
				err: cbor.Error
				for to := size; ; to += size {
					to = min(to, len(text))
					p.last = to == len(text)
					err = cbor.validate(text[:to], .Cbor, run)
					if !p.more || err != nil {
						break
					}
					// Every chunk this window held whole, as the next window's read of its payload is not to be.
					for at := 2; at + 2 <= to; {
						n := int(text[at + 1])
						if at + 2 + n > to {
							break
						}
						slice.fill(text[at + 2:][:n], 0xff)
						at += 2 + n
					}
				}
				testing.expectf(t, err == nil, "window %d, %v, major %x: %v", size, opts.tolerate, major, err)
			}
		}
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
		defer cbor.destroy(&p)
		doc, err := cbor.build(src[:c.cut], .Cbor, {pieces = &p})
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil, "%s cut %d: %v", c.full, c.cut, err)
		testing.expect_value(t, len(doc.facts), 0)
		testing.expect(t, .Tag_Number not_in doc.present)
		for f in doc.facts {
			testing.expectf(t, int(f.node) < len(doc.nodes), "%s: OOB fact node %d >= %d", c.full, f.node, len(doc.nodes))
		}
	}
}
