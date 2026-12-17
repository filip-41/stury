package build

import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Tail-splice primitives for streaming walks (e.g. HTML5 foster parenting) that emit a speculative
// body into a `Builder` and later rotate a prefix emitted after it into position ahead of the body.

// Snapshot of a `Builder`'s output position before emitting a speculative body.
Builder_Checkpoint :: struct {
	node:        tape.Node_Index,
	facts:       int,
	counts:      int,
	closed:      tape.Node_Index,
	inline_node: tape.Node_Index,
}

// Boundary between the speculative body and the prefix emitted after it.
@(private)
Builder_Mid :: struct {
	node:   tape.Node_Index,
	facts:  int,
	closed: tape.Node_Index,
}

// Node-index range rotated by `builder_splice_commit`, for callers maintaining external node-index tables.
Builder_Shift :: struct {
	lo, mid, hi:          tape.Node_Index,
	prefix_len, body_len: tape.Node_Index,
}

// Captures `h`'s output cursors and inline-comment target before emitting a speculative body.
builder_checkpoint :: proc "contextless" (h: ^Builder, s: hook.Regs) -> Builder_Checkpoint {
	at := builder_cursor(h, s)
	return {
		node        = at,
		facts       = len(h.doc.facts),
		counts      = len(h.counts),
		closed      = h.closed,
		inline_node = builder_inline_target(h, at),
	}
}

// Marks the end of the speculative body and restores `h.closed` to `cp.closed` so facts emitted
// during the following prefix attach to what preceded `cp`.
builder_splice_prefix :: proc "contextless" (h: ^Builder, s: hook.Regs, cp: Builder_Checkpoint) -> Builder_Mid {
	mid := Builder_Mid {
		node   = builder_cursor(h, s),
		facts  = len(h.doc.facts),
		closed = h.closed,
	}
	h.closed = cp.closed
	return mid
}

// Rotates the prefix emitted in `[mid.node ..< to)` ahead of the speculative body in `[cp.node ..< mid.node)`,
// updating `doc.nodes`, `doc.facts`, `counts`, and `closed` in place.
builder_splice_commit :: proc(h: ^Builder, s: hook.Regs, cp: Builder_Checkpoint, mid: Builder_Mid) -> Builder_Shift {
	nodes_to := builder_cursor(h, s)
	facts_to := len(h.doc.facts)
	prefix_len := nodes_to - mid.node
	body_len := mid.node - cp.node

	restore_closed :: #force_inline proc "contextless" (mid: Builder_Mid, cp: Builder_Checkpoint, prefix_len, nodes_to: tape.Node_Index) -> tape.Node_Index {
		if mid.closed != tape.NO_NODE && mid.closed >= cp.node && mid.closed < mid.node {
			shifted := mid.closed + prefix_len
			if shifted < nodes_to {
				return shifted
			}
		}
		return tape.NO_NODE
	}

	if prefix_len == 0 && facts_to == mid.facts {
		h.closed = restore_closed(mid, cp, 0, nodes_to)
		return {lo = cp.node, mid = mid.node, hi = nodes_to, prefix_len = 0, body_len = body_len}
	}

	if prefix_len > 0 && body_len > 0 {
		slice.rotate_left(h.doc.nodes[cp.node:nodes_to], int(body_len))
	}

	if facts_to > cp.facts {
		for &f in h.doc.facts[cp.facts:mid.facts] {
			if f.node >= cp.node && f.node < mid.node {
				f.node += prefix_len
			}
		}
		for &f in h.doc.facts[mid.facts:facts_to] {
			if f.kind == .Comment_Inline && f.node < mid.node {
				f.node = cp.inline_node
			} else if f.node == nodes_to {
				f.node = cp.node + prefix_len
			} else if f.node >= mid.node && f.node < nodes_to {
				f.node -= body_len
			}
		}
		if facts_to > mid.facts && mid.facts > cp.facts {
			slice.rotate_left(h.doc.facts[cp.facts:facts_to], mid.facts - cp.facts)
		}
	}

	if prefix_len > 0 && body_len > 0 {
		for &c in h.counts[cp.counts:] {
			if c.node >= cp.node && c.node < mid.node {
				c.node += prefix_len
			} else if c.node >= mid.node && c.node < nodes_to {
				c.node -= body_len
			}
		}
	}

	h.closed = restore_closed(mid, cp, prefix_len, nodes_to)
	return {lo = cp.node, mid = mid.node, hi = nodes_to, prefix_len = prefix_len, body_len = body_len}
}

// Returns the byte offset `lo` of the `nth` (1-based) `.Object` node in `h.doc.nodes[from:to]`.
builder_nth_object_lo :: proc "contextless" (h: ^Builder, from, to: tape.Node_Index, nth: u64) -> (lo: u64, ok: bool) {
	if nth == 0 {
		return 0, false
	}
	rem := nth
	for n in h.doc.nodes[from:to] {
		if n.kind == .Object {
			rem -= 1
			if rem == 0 {
				return n.lo, true
			}
		}
	}
	return 0, false
}
