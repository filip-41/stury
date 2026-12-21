package testkit

import "core:testing"
import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Expects the text invariant of a built `doc`: every string and key node without `SPELLING_LAX` holds valid UTF-8, as
// its bytes or once decoded. A `SPELLING_LAX` node stands for a repaired or synthesized text, which the invariant
// leaves out.
expect_valid_text :: proc(t: ^testing.T, doc: ^tape.Document, loc := #caller_location) {
	buf: []u8
	defer delete(buf)
	for i in 0 ..< len(doc.nodes) {
		n := doc.nodes[i]
		if n.kind != .String && n.kind != .Plain || n.role != .Value && n.role != .Key || n.spelling & tape.SPELLING_LAX != 0 {
			continue
		}
		at := tape.Node_Index(i)
		if need := tape.text_room(doc, at); need > len(buf) {
			delete(buf)
			buf = make([]u8, need)
		}
		if text, ok := tape.node_text(doc, at, buf); ok {
			testing.expectf(t, kernel.utf8_valid(transmute([]u8)text), "node %d holds ill-formed UTF-8 with no SPELLING_LAX: %q", i, text, loc = loc)
		}
	}
}

Utf8_Mode :: enum u8 {
	Refuse_And_Tolerate, // strict build fails; tolerant build MUST succeed and satisfy `expect_valid_text`
	Refuse_Or_Flag,      // strict build fails (+ `expect_valid_text`); tolerant build (when `tolerate != {}`) satisfies `expect_valid_text`
	Flag_Only,           // strict build succeeds and satisfies `expect_valid_text` (e.g. HTML5)
}

// Verifies every ill-formed input in `inputs` is either refused strictly or flagged `SPELLING_LAX` so no unflagged
// text node holds invalid UTF-8.
expect_utf8_refused_or_flagged :: proc(
	t: ^testing.T,
	reads: ^tape.Reads,
	f: ^tape.Format,
	inputs: []string,
	mode: Utf8_Mode = .Refuse_Or_Flag,
	tolerate: tape.Tolerances = {},
	is_hex := false,
	check_validate := true,
	loc := #caller_location,
) {
	for raw in inputs {
		src := hex(raw) if is_hex else transmute([]u8)raw
		if mode == .Flag_Only {
			doc, err := reads.build(f, src, {}, context.allocator)
			testing.expect_value(t, err, nil, loc = loc)
			expect_valid_text(t, &doc, loc)
			tape.destroy(&doc)
			continue
		}
		if check_validate {
			testing.expectf(t, reads.validate(f, src, {}, context.allocator) != nil, "%s %q: strict validate took ill-formed text", f.name, raw, loc = loc)
		}
		strict, err := reads.build(f, src, {}, context.allocator)
		testing.expectf(t, err != nil, "%s %q: strict build took ill-formed text", f.name, raw, loc = loc)
		expect_valid_text(t, &strict, loc)
		tape.destroy(&strict)
		if tolerate != {} {
			doc, lax_err := reads.build(f, src, {tolerate = tolerate}, context.allocator)
			if mode == .Refuse_And_Tolerate {
				testing.expect_value(t, lax_err, nil, loc = loc)
			}
			if lax_err == nil {
				expect_valid_text(t, &doc, loc)
			}
			tape.destroy(&doc)
		}
	}
}
