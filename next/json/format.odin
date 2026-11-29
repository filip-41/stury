package json

import "stury:lib/core/tape"

// The services of the JSON formats beyond the node readers: the reads and records that `json.reads` returns to a caller
// picking the format at run time, and where a container closes.

// The reads of `spec`, for a caller that picks the format at run time, to use with the handle `as` returns. Nil for a
// `spec` out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, tape.FORMAT_ID_JSON, validate, build, find, scan, Records, records_open, records_validate, records_find, records_scan) if spec <= max(Spec) else nil
}

// The offset just past the close of container node `at` of `doc`, counting the closes of the containers its last
// descendant ends inside, with the white space, commas and comments before each, none of which holds a node. False for
// a container other than the root of a `.Held` document, which holds no byte between its nodes.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	closes := 1
	last := at
	for {
		node := doc.nodes[last]
		end := last + tape.Node_Index(node.n)
		if node.kind < .Array || node.n == 1 {
			break
		}
		k := last + 1
		for {
			after := tape.node_after(doc, k)
			if after == end {
				break
			}
			k = after
		}
		last = k
		if doc.nodes[last].kind > .Plain {
			closes += 1
		}
	}
	t := doc.nodes[last]
	p := t.lo + 1
	if t.kind <= .Plain {
		_, tail := quotes(doc.src, t)
		p = t.lo + u64(t.n) + u64(tail)
	}
	src := doc.src
	for p < u64(len(src)) {
		switch src[p] {
		case ']', '}':
			p += 1
			if closes -= 1; closes == 0 {
				return p, true
			}
		case '/':
			if p + 1 < u64(len(src)) && src[p + 1] == '*' {
				p += 2
				for p + 1 < u64(len(src)) && !(src[p] == '*' && src[p + 1] == '/') {
					p += 1
				}
				p += 2
			} else {
				p = line_comment_end(src, p, doc.format == &FORMATS[.Json5])
			}
		case:
			p += 1
		}
	}
	return u64(len(src)), true
}

// The line end that closes the `//` comment at `p` of `src`: LF or CR, and in JSON5 U+2028 or U+2029 too.
@(private)
line_comment_end :: proc "contextless" (src: []u8, p: u64, json5: bool) -> u64 #no_bounds_check {
	end := raw_data(src)[len(src):]
	for q := p; q < u64(len(src)); q += 1 {
		if src[q] == '\n' || src[q] == '\r' || json5 && line_sep5(raw_data(src)[q:], end) {
			return q
		}
	}
	return u64(len(src))
}

// The size in bytes of a buffer that holds the decoded text of node `t`: its span, since an escape decodes to no more
// bytes than it spells, or three times the span for a `SPELLING_LAX` node, since a tolerated byte reads as U+FFFD.
@(private)
decode_room :: proc "contextless" (src: []u8, t: tape.Node, _: ^tape.Format_Ext) -> int {
	if t.kind == .Number {
		return number5_room(src, t)
	}
	return int(t.n) * (3 if t.spelling & tape.SPELLING_LAX != 0 else 1)
}
