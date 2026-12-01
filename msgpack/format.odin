package msgpack

import "stury:lib/core/tape"

// MessagePack format helpers beyond node readers: `reads`, token `bounds`, and container `close_end`.

// Returns the `tape.Reads` dispatch table for `spec`, or nil when out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, find, scan, Records, records_open, records_validate, records_find, records_scan) if spec <= max(Spec) else nil
}

// Returns `(head, tail)` authored bytes around scalar token `t`'s payload.
// Never reads `src` (`hold.odin` calls `bounds(nil, t)`). General `ext` (`STR_EXT` has bits 11..13 = 0) and
// Timestamp (`is_timestamp`) return `(0, 0)` because their `ext` head is already held as a `.Tag_Number` fact.
@(private)
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	_ = src
	if (t.kind != .String && t.kind != .Bytes) || is_timestamp(t) {
		return 0, 0
	}
	return head_of_spelling(t.spelling), 0
}

// Returns the byte offset just past container node `at` of `doc`, or false when `at` is non-root in a `.Held` document.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	last := at + tape.Node_Index(doc.nodes[at].n) - 1
	t := doc.nodes[last]
	if t.kind > .Plain {
		return t.lo + u64(container_head_len(doc.src[t.lo])), true
	}
	return t.lo + u64(t.n), true
}
