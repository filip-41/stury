package cbor

import "stury:lib/core/tape"

// The services of the CBOR specs beyond the node readers: the reads and records that `cbor.reads` returns to a caller
// picking the format at run time, the bytes around a token's span, and where a container closes.

// The reads of `spec`, for a caller that picks the format at run time, to use with the handle `as` returns. Nil for a
// `spec` out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// The bytes of a string's head before its span, and an indefinite string's break after it. Any other scalar's span is
// its whole item.
@(private)
bounds :: proc "contextless" (src: []u8, t: tape.Token) -> (head, tail: u8) {
	if t.kind != .String && t.kind != .Bytes {
		return 0, 0
	}
	return head_of_spelling(t.spelling), u8(t.spelling & STR_INDEF != 0)
}

@(private)
cbor_head_len :: proc "contextless" (src: []u8, at: u64) -> u64 {
	return max(u64(HEAD_LEN[src[at] & 31]), 1) if at < u64(len(src)) else 0
}

// The offset just past the close of container node `at` of `doc`: past its last descendant, and the break of each
// indefinite container that ends with it. False for a container other than the root of a `.Held` document, which
// holds no byte between its nodes.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		if len(doc.nodes) > 0 && doc.root_close > doc.nodes[at].lo && doc.root_close <= u64(len(doc.src)) {
			return doc.root_close, true
		}
		return 0, false
	}
	if .Held in doc.flags {
		return 0, false
	}
	if doc.nodes[at].spelling & tape.CONTAINER_PARTIAL != 0 {
		return partial_close_end(doc.src, doc.nodes[at].lo)
	}
	last := at + tape.Node_Index(doc.nodes[at].n) - 1
	t := doc.nodes[last]
	end := t.lo + u64(t.n)
	if t.kind > .Plain {
		end = t.lo + cbor_head_len(doc.src, t.lo)
	} else {
		_, tail := bounds(doc.src, t)
		end += u64(tail)
	}
	// Non-.Cbor specs forbid indefinite containers, and any open indefinite container ending at `last`
	// must be closed by a break byte (`0xFF`) immediately at `doc.src[end]`.
	if doc.format.id != ID || end >= u64(len(doc.src)) || doc.src[end] != 0xFF {
		return end, true
	}
	// Nested indefinite `.Cbor` containers walk down child chains (O(depth × width)) because the 16-byte `Node`
	// holds no break count; definite containers and non-`.Cbor` specs exit O(1) above.
	breaks: u64
	x := at
	for {
		node := doc.nodes[x]
		if node.kind < .Array {
			break
		}
		breaks += u64(node.spelling & STYLE_INDEFINITE != 0)
		if x == last {
			break
		}
		x = tape.last_child(doc, x)
	}
	return end + breaks, true
}

@(private = "file", cold)
partial_close_end :: #force_no_inline proc "contextless" (src: []u8, lo: u64) -> (u64, bool) {
	if lo >= u64(len(src)) {
		return 0, false
	}
	context = {}
	st: Pass(.Cbor, false, false)
	pass_start(&st, lo)
	res := pass_run(src, .Cbor, false, false, &st, u64(len(src)), STOP_AT_ITEM = false)
	if res == .Ended && st.d == 0 && st.i > lo {
		return st.i, true
	}
	return 0, false
}

// CBOR's detail of a fault's kind, in `tape.Fault.detail`.
@(private)
Detail :: enum u8 {
	None,
	Reserved_Info, // `Bad_Char`: additional information 28 to 30, or 31 on an item that cannot be indefinite
	Bad_Simple, // `Bad_Char`: the two-byte simple value `f8` with a value below 32
	Bad_Break, // `Bad_Char`: a break outside an indefinite item, or where a map's value is due
	Bad_Chunk, // `Bad_Char`: a chunk of an indefinite string that is not a definite string of its major type
	Invalid_Utf8, // `Bad_Char`: a text string that is not UTF-8
	Bad_Key, // `Bad_Char`: a map key that is not an integer, a text string or a byte string
	Bad_Tag_Content, // `Bad_Char`: the content of a tag whose meaning the content does not fit
	Count_Too_Large, // `Truncated`: a count that the bytes left cannot hold, at its head
	Trailing, // `Bad_Char`: bytes after the item
	No_Item, // `Truncated`: no item
	Not_Preferred, // `Bad_Char`: an item not in preferred serialization
	Key_Order, // `Bad_Char`: a key that does not follow the one before it
	Bad_Nan, // `Bad_Char`: a NaN other than `f97e00`
}

// CBOR's `tape.Rules`, one rule per `Detail` in its order.
@(private, rodata)
RULES := tape.Rules{"cbor", {
	{},
	{"reserved_info", "Reserved additional information"},
	{"bad_simple", "Two-byte simple value below 32"},
	{"bad_break", "Break outside an indefinite item"},
	{"bad_chunk", "Chunk of an indefinite string is no definite string of its type"},
	{"invalid_utf8", "Text string is not UTF-8"},
	{"bad_key", "Map key is no integer, text string or byte string"},
	{"bad_tag_content", "Tag content does not fit the tag"},
	{"count_too_large", "Count larger than the bytes left"},
	{"trailing", "Bytes after the item"},
	{"no_item", "No data item"},
	{"not_preferred", "Item is not in preferred serialization"},
	{"key_order", "Map key out of order"},
	{"bad_nan", "NaN other than f97e00"},
}}
