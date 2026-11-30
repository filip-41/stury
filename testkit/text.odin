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
