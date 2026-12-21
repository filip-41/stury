package json

import "stury:lib/core/tape"

// The services of the JSON formats beyond the node readers: the reads and records that `json.reads` returns to a caller
// picking the format at run time, and where a container closes.

// The reads of `spec`, for a caller that picks the format at run time, to use with the handle `as` returns. Nil for a
// `spec` out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, tape.FORMAT_ID_JSON, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// The offset just past the close of container node `at` of `doc`, counting the closes of the containers its last
// descendant ends inside, with the white space, commas and comments before each, none of which holds a node. False for
// a container other than the root of a `.Held` document, which holds no byte between its nodes.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		if len(doc.nodes) > 0 && doc.root_close > doc.nodes[at].lo && doc.root_close <= u64(len(doc.src)) {
			return doc.root_close, true
		}
		return 0, false
	}
	if .Held in doc.flags || doc.flags & {.Cut, .Stopped} != {} {
		return 0, false
	}
	closes := 1
	last := at
	for {
		node := doc.nodes[last]
		if node.kind < .Array || node.n == 1 {
			break
		}
		last = tape.last_child(doc, last)
		if doc.nodes[last].kind > .Plain {
			closes += 1
		}
	}
	t := doc.nodes[last]
	p := t.lo + 1
	if t.kind <= .Plain {
		_, tail := tape.bounds_string_quoted(doc.src, t)
		p = t.lo + u64(t.n) + u64(tail)
	}
	src := doc.src
	json5 := doc.format == &FORMATS[.Json5]
	extra := 0
	for p < u64(len(src)) {
		switch src[p] {
		case ']', '}':
			p += 1
			if extra > 0 {
				extra -= 1
			} else if closes -= 1; closes == 0 {
				return p, true
			}
		case '[', '{':
			extra += 1
			p += 1
		case '"', '\'':
			q := src[p]
			p += 1
			if q == '"' || json5 {
				for p < u64(len(src)) && src[p] != q {
					p += 2 if src[p] == '\\' else 1
				}
				if p < u64(len(src)) {
					p += 1
				}
			}
		case '/':
			end, ok := skip_json_comment(src, p, u64(len(src)), json5)
			p = end if ok else p + 1
		case:
			p += 1
		}
	}
	return 0, false
}

// The size in bytes of a buffer that holds the decoded text of node `t`: its span, since an escape decodes to no more
// bytes than it spells, or three times the span for a `SPELLING_LAX` node, since a tolerated byte reads as U+FFFD.
@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.kind == .Number {
		return number5_room(src, t)
	}
	return tape.room_lax(src, t, nil)
}
