package toml

import "stury:lib/core/tape"

// The services of the TOML specs beyond the node readers: the reads and records that `toml.reads` returns to a caller
// picking the format at run time, where a container closes, and the spelled-fact presence flags for scans.

// The reads of `spec`, for a caller that picks the format at run time, to use with the handle `as` returns. Nil for a
// `spec` out of range.
reads :: proc "contextless" (spec: Spec) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, find, scan, Records, records_open, records_validate, records_find, records_scan) if spec <= max(Spec) else nil
}

// The offset just past the close of container node `at` of `doc`: past its closing bracket for one written in brackets
// or braces, and where its last member's value ends for a table no bracket closes, its own offset for an empty one.
// False for a container other than the root of a `.Held` document, which holds no byte between its nodes.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) #no_bounds_check {
	if at == tape.ROOT {
		return doc.root_close, true
	}
	if .Held in doc.flags {
		return 0, false
	}
	// The container ends where its chain of last children ends, past one closing bracket for each container of the
	// chain written in brackets or braces.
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
		inline := node.spelling & tape.CONTAINER_STYLE == STYLE_INLINE
		brackets += int(inline)
		if node.n <= 1 {
			end = node.lo + u64(inline)
			break
		}
		// The last child is the one whose subtree reaches the container's last node.
		last := k + tape.Node_Index(node.n) - 1
		k += 1
		for after := tape.node_after(doc, k); after <= last; after = tape.node_after(doc, k) {
			k = after
		}
	}
	for _ in 0 ..< brackets {
		end = bracket_after(doc.src, end)
	}
	return end, true
}

// One past the first `]` or `}` from `p` of `src` outside a comment, the close of an array or inline table whose last
// value ends at `p`.
@(private = "file")
bracket_after :: proc "contextless" (src: []u8, p: u64) -> u64 #no_bounds_check {
	p := p
	for p < u64(len(src)) {
		switch src[p] {
		case ']', '}':
			return p + 1
		case '#':
			for p < u64(len(src)) && src[p] != '\n' {
				p += 1
			}
		case:
			p += 1
		}
	}
	return u64(len(src))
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
