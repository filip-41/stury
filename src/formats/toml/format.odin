package toml

import "stury:lib/core/tape"

// The services of the TOML specs beyond the node readers: the reads and records that `toml.reads` returns to a caller
// picking the format at run time, where a container closes, and the spelled-fact presence flags for scans.

// The reads of `spec`, for a caller that picks the format at run time, to use with the handle `as` returns. Nil for a
// `spec` out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// The offset just past the close of container node `at` of `doc`: past its closing bracket for one written in brackets
// or braces, and where its last member's value ends for a table no bracket closes, its own offset for an empty one.
// False for a container other than the root of a `.Held` document, which holds no byte between its nodes.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		if .Stopped in doc.flags && doc.root_close == 0 {
			return 0, false
		}
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	node := doc.nodes[at]
	if node.spelling & tape.CONTAINER_PARTIAL != 0 {
		return 0, false
	}
	limit := doc.root_close if .Cut in doc.flags && doc.root_close <= u64(len(doc.src)) else u64(len(doc.src))
	if node.spelling & tape.CONTAINER_STYLE == STYLE_INLINE {
		return inline_close_end(doc, at, limit)
	}
	// Non-inline tables may be reopened or interleaved with subtables; scan flatly for the maximum end offset.
	max_hi := node.lo
	end_idx := at + tape.Node_Index(node.n)
	for i := at + 1; i < end_idx; {
		n := doc.nodes[i]
		if n.kind <= .Plain {
			if n.role == .Value {
				_, tail := bounds(doc.src, n)
				max_hi = max(max_hi, n.lo + u64(n.n) + u64(tail))
			}
			i += 1
		} else if n.spelling & tape.CONTAINER_STYLE == STYLE_INLINE {
			ce, ok := inline_close_end(doc, i, limit)
			if !ok {
				return 0, false
			}
			max_hi = max(max_hi, ce)
			i = tape.node_after(doc, i)
		} else {
			max_hi = max(max_hi, n.lo)
			i += 1
		}
	}
	return max_hi, true
}

@(private = "file")
inline_close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, limit: u64) -> (u64, bool) #no_bounds_check {
	brackets := 0
	end: u64
	k := at
	for {
		node := doc.nodes[k]
		if node.kind <= .Plain {
			_, tail := bounds(doc.src, node)
			end = node.lo + u64(node.n) + u64(tail)
			break
		}
		if node.spelling & tape.CONTAINER_PARTIAL != 0 {
			return 0, false
		}
		inline := node.spelling & tape.CONTAINER_STYLE == STYLE_INLINE
		brackets += int(inline)
		if node.n <= 1 {
			end = node.lo + u64(inline)
			break
		}
		k = tape.last_child(doc, k)
	}
	for _ in 0 ..< brackets {
		ok: bool
		end, ok = bracket_after(doc.src, end, limit)
		if !ok {
			return 0, false
		}
	}
	return end, true
}

// One past the first `]` or `}` from `p` up to `limit` outside a comment, the close of an array or inline table whose
// last value ends at `p`.
@(private = "file")
bracket_after :: proc "contextless" (src: []u8, p, limit: u64) -> (u64, bool) #no_bounds_check {
	p := p
	for p < limit {
		switch src[p] {
		case ']', '}':
			return p + 1, true
		case '#':
			for p < limit && src[p] != '\n' {
				p += 1
			}
		case:
			p += 1
		}
	}
	return 0, false
}

// `doc`, a scan's, with `.Styles` and `.Dates` set and `.Style` and `.Tag` among `doc.present` when its nodes spell
// them.
@(private, cold)
spelled_present :: proc "contextless" (doc: tape.Document, err: tape.Error) -> (tape.Document, tape.Error) #no_bounds_check {
	doc := doc
	if err != nil || len(doc.nodes) == 0 {
		return doc, err
	}
	doc.flags += {.Styles, .Dates}
	doc.present += {.Style}
	for n in doc.nodes {
		if n.kind == .String && n.role == .Value && n.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
			doc.present += {.Tag}
			break
		}
	}
	return doc, nil
}
