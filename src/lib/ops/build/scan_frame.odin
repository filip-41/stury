package build

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// General value evaluation, frame open/close, missing-step answers, deep-mark stack, and path settling for `Scanner`.

// Evaluates value token `t` against the open frame's live demand nodes (`scalar` folds scalar vs container branches).
// `#no_bounds_check` invariants: `d == 0` or `d <= u64(h.frames.len)`; `h.picks.data[i]` are valid demand node
// indices within `h.demand.nodes`; `h.picks.cap >= len(h.demand.edges) + 1`.
@(private)
scanner_value :: proc "contextless" (h: ^Scanner, s: hook.Regs, t: tape.Token, $scalar: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	d := s.c
	index: u64
	whole := false
	if .Forced in h.flags {
		h.flags -= {.Forced}
		index = h.forced_at
	} else if d == 0 {
		h.picks.len = 0
		h.flags -= {.By_Place}
		if len(h.demand.paths) > 0 {
			scan_put(&h.picks, 0)
		} else if .Stop in h.flags {
			h.flags += {.Stopped}
			return s, .Stop
		}
	} else {
		f := &h.frames.data[d - 1]
		index = f.count
		f.count += 1
		whole = .Whole in f.flags
		if .Object not_in f.flags {
			ok: bool
			if s, ok = scan_element(h, s, f, index, t, d); !ok {
				return s, scan_halt(h, t)
			}
		} else if .Keys in f.flags && h.picks.len == 0 {
			return scan_stub(h, s, t)
		}
	}
	if h.picks.len == 0 && !whole {
		return scan_pass(h, s, t)
	}
	owner := tape.Node_Index(s.b >> 32)
	if h.has_key {
		s, _ = builder_step(&h.b, s, h.key, false, true)
		h.has_key = false
	}
	at := builder_cursor(&h.b, s)
	by_place := .By_Place in h.flags
	if by_place {
		h.flags -= {.By_Place}
		scan_push(h, &h.kept, Scan_Kept{at, u32(index)})
	}
	dm := h.demand
	live := h.live.len
	answered := h.answers.len
	ends, stubs := false, false
	// A `Descend` takes the value itself: the node it leads to takes what its node takes, so the list grows as it is read.
	for i := u32(0); i < h.picks.len; i += 1 {
		n := h.picks.data[i]
		node := dm.nodes[n]
		if node.descend != 0 {
			scan_descend(h, node.descend)
		}
		for p in dm.ends[node.ends:][:node.n_ends] {
			scan_answer(h, at, p, .Found, 2 * u64(at), n)
		}
		ends ||= .Whole in node.flags
		stubs ||= .Keys in node.flags
		when scalar {
			// No step enters a scalar.
			for edge in dm.edges[node.edges:][:node.n_edges] {
				paths_fail(h, dm, edge.to, tape.step_refused(t.kind), d, at, owner, 2 * u64(at), scan_answer)
			}
		} else {
			enters := false
			for edge in dm.edges[node.edges:][:node.n_edges] {
				if step_enters(edge.step, t.kind) {
					enters = true
				} else {
					paths_fail(h, dm, edge.to, .Wrong_Kind, d, at, owner, 2 * u64(at), scan_answer)
				}
			}
			// An array a `.Keys` grain keeps has a frame that counts its elements.
			if enters || .Keys in node.flags && t.kind == .Array {
				scan_push(h, &h.live, n)
			}
		}
	}
	when scalar {
		s, _ = builder_step(&h.b, s, t, false, true)
		return scan_past(h, s, list_slice(h.picks), d)
	}
	if h.live.len > live {
		s, _ = builder_step(&h.b, s, t, false, true)
		scan_open(h, t, live, whole || ends)
		if d > 0 && h.b.err == nil {
			scan_keep_element(h, d, t.kind, h.answers.len == answered && !by_place)
		}
		return s, .Stop if h.b.err != nil else .Next
	}
	if h.b.err != nil {
		return s, .Stop
	}
	// Kept whole: a value a path ends at, and a child of a container kept whole. An object a `.Keys` grain keeps is
	// kept as its members, with each container value as one node. A container no step could enter is stored as one
	// node. The hook is called next at its `End`, so `picks` holds until then.
	h.end_of = .Picked
	if whole || ends {
		return s, .Keep
	}
	if stubs && t.kind == .Object {
		h.b.stubs = u32(d + 1)
		return s, .Keep_Stubs
	}
	ok: bool
	if s, ok = builder_unread(&h.b, s, t, true); !ok {
		return s, .Stop
	}
	return s, .Skip
}

// Makes an answer of `path` at `node`, through demand node `leaf`. `pos` orders the answers: twice a node index, or one
// less for a miss a close found. A refused growth is held in the builder's error, so the result is nil.
@(private = "file")
scan_answer :: #force_inline proc "contextless" (h: ^Scanner, node: tape.Node_Index, path: u32, outcome: tape.Presence, pos: u64, leaf: u32) -> runtime.Allocator_Error {
	if h.made == nil || scan_limit(h, path) {
		scan_push(h, &h.answers, Scan_Answer{node, path, pos, leaf, outcome, false, {}})
	}
	return nil
}

// Whether a limited demand keeps an answer of `path` as it is made. It keeps one past the path's limit only while a
// step may still take back an earlier one. A path whose answers no step takes back is settled at its limit.
@(private = "file", cold)
scan_limit :: #force_no_inline proc "contextless" (h: ^Scanner, path: u32) -> bool #no_bounds_check {
	x := h.demand.paths[path]
	if x.limit == 0 {
		return true
	}
	final := tape.path_final(x, h.dups) >= x.length
	if final && h.made[path] >= x.limit {
		return false
	}
	h.made[path] += 1
	if final && h.made[path] == x.limit && !h.done[path] {
		h.done[path] = true
		h.pending -= 1
	}
	return true
}

// Takes back the answers from `lo` to `hi` that came through demand node `to`. `tail_pop` may only be set when
// no live mark or ring entry can point inside `(lo, hi)` (e.g. a single-edge frame's own `.Last` replacement).
@(private, cold)
scan_kill :: #force_no_inline proc "contextless" (h: ^Scanner, lo, hi: int, to: u32, tail_pop := false) #no_bounds_check {
	last := h.demand.nodes[to].last
	for &a in h.answers.data[lo:hi] {
		if a.leaf >= to && a.leaf <= last && !a.dead {
			a.dead = true
			h.has_dead = true
			if h.made != nil && h.demand.paths[a.path].limit > 0 {
				h.made[a.path] -= 1
			}
		}
	}
	if tail_pop && hi == int(h.answers.len) {
		for int(h.answers.len) > lo && h.answers.data[h.answers.len - 1].dead {
			h.answers.len -= 1
		}
	}
}

// Answers the paths whose `Name` or `Index` steps at the closing container `f` at depth `d`, node `open`, met no child,
// and records each missing name once, though several demand nodes may look for it.
@(private = "file", cold)
scan_close_misses :: #force_no_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame, d: u64, open: tape.Node_Index, pos: u64) #no_bounds_check {
	h.unordered = true
	dm := h.demand
	missed := int(h.missing.len)
	is_obj := .Object in f.flags
	for n in h.live.data[f.live:][:f.n_live] {
		node := dm.nodes[n]
		for e in node.edges ..< node.edges + node.n_edges {
			edge := dm.edges[e]
			#partial switch step in edge.step {
			case tape.Name:
				if is_obj && u32(h.marks[e] >> 32) != f.gen {
					if !scan_missed(h, missed, string(step)) {
						scan_push(h, &h.missing, Scan_Missing{open, string(step)})
					}
					paths_fail(h, dm, edge.to, .Missing, d, open, open, pos, scan_answer)
				}
			case tape.Index:
				if _, in_array := tape.index_in(i64(step), f.count); !is_obj && !in_array {
					paths_fail(h, dm, edge.to, .Missing, d, open, open, pos, scan_answer)
				}
			}
		}
	}
}

// Whether the close that records missing names from `from` in `Scanner.missing` has recorded `name`.
// `#no_bounds_check` invariant: `from <= int(h.missing.len)` (captured at entry to `scan_close_misses`).
@(private = "file", require_results)
scan_missed :: proc "contextless" (h: ^Scanner, from: int, name: string) -> bool #no_bounds_check {
	for m in h.missing.data[from:h.missing.len] {
		if m.name == name {
			return true
		}
	}
	return false
}

// Opens a frame for the container just stored, its live demand nodes those from `live` in `Scanner.live`.
// `#no_bounds_check` invariants: `live < h.live.len`; every entry in `h.live[live:h.live.len]` is a valid demand node
// index in `h.demand.nodes`.
@(private = "file")
scan_open :: proc "contextless" (h: ^Scanner, t: tape.Token, live: u32, whole: bool) #no_bounds_check {
	dm := h.demand
	if h.opens == max(u32) {
		scan_wrap_opens(h)
	} else {
		h.opens += 1
	}
	is_obj := t.kind == .Object
	flags: Scan_Frame_Flags
	if whole {
		flags += {.Whole, .Alls}
	}
	if is_obj {
		flags += {.Object}
	} else if !whole {
		flags += {.Indexed}
	}
	f := Scan_Frame{live = live, n_live = h.live.len - live, gen = h.opens, flags = flags, element = .End}
	k := u64(0)
	seen: type_of(dm.nodes[0].flags)
	for n in h.live.data[live:h.live.len] {
		node := &dm.nodes[n]
		f.unmet += node.names if is_obj else node.indexes
		if is_obj {
			f.u.obj.lengths |= node.lengths
			f.u.obj.heads |= node.heads
			f.u.obj.tails |= node.tails
		} else {
			k = max(k, node.neg)
			f.u.arr.fills = max(f.u.arr.fills, node.fills)
			f.u.arr.places |= node.places
		}
		seen |= node.flags
	}
	others := .Others in seen
	if !is_obj && .Sliced in seen {
		f.flags -= {.Indexed}
	}
	if .Alls in seen {
		f.flags += {.Alls}
	}
	if .Keys in seen {
		f.flags += {.Keys}
	}
	if .Deep in seen {
		f.flags += {.Deep}
	}
	if .Bounded not_in seen {
		f.flags += {.Uniform}
	}
	// An array's count is kept by every frame.
	if whole || !is_obj {
		f.flags -= {.Keys}
	}
	if .Keys in f.flags {
		f.flags += {.Alls}
	}
	if is_obj && !whole && .Keys not_in f.flags {
		f.flags += {.Passes}
	}
	if !is_obj {
		k = ring_entries(k, h.b.doc.src, h.rewalk != nil)
		k = min(k, u64(max(u32)))
		// Only one array is read again at a time, so a replay holds at most one more walk and reads each element once
		// more. A format that cannot walk an element alone keeps every element a step from the end may take, and takes
		// back what the elements it does not take answered.
		if k > 0 && !others && !whole {
			if .Replaying not_in h.flags && .Rewalks in h.flags {
				f.flags += {.Replays}
			} else if .Rewalks not_in h.flags {
				f.flags += {.Drops}
			}
		}
		f.u.arr.ring_k = u32(k)
		f.u.arr.ring = h.tokens.len if .Replays in f.flags else h.ring.len
		if k != 0 {
			h.has_dead = true
			h.unordered = true
			f.flags -= {.Indexed}
		} else if .Alls in f.flags {
			f.flags -= {.Indexed}
		}
	}
	if f.n_live == 1 && f.flags & {.Indexed, .Passes} != {} {
		if node := &dm.nodes[h.live.data[live]]; .Deep not_in node.flags {
			if node.n_edges == 1 && (.Indexed in f.flags || node.names == 1) {
				if .Passes in f.flags {
					f.u.obj.named = node.edges + 1
				}
				to := dm.edges[node.edges].to
				if dm.nodes[to].n_edges == 0 && dm.nodes[to].descend == 0 && (.Indexed not_in f.flags || f.u.arr.fills <= 64) && .Settles not_in h.flags && h.made == nil {
					f.leaf = to
				}
			} else if .Passes in f.flags && node.n_edges == 1 && .Alls in node.flags && .Bounded not_in node.flags {
				to := dm.edges[node.edges].to
				f.flags += {.All_One}
				f.u.obj.all_to = to
				if dm.nodes[to].n_edges == 0 && dm.nodes[to].descend == 0 && .Settles not_in h.flags && h.made == nil {
					f.leaf = to
				}
			} else if .Passes in f.flags && node.n_edges > 1 && node.n_edges == node.names {
				f.flags += {.Names}
				if .Settles not_in h.flags && h.made == nil {
					all_leaves := true
					for e in node.edges ..< node.edges + node.n_edges {
						to := dm.edges[e].to
						if dm.nodes[to].n_edges != 0 || dm.nodes[to].descend != 0 || dm.nodes[to].n_ends != 1 {
							all_leaves = false
							break
						}
					}
					if all_leaves {
						f.flags += {.Leaves}
					}
				}
			}
		}
	}
	if .Deep in f.flags {
		scan_save_marks(h, live)
	}
	scan_push(h, &h.frames, f)
}

// Takes demand node `to`, which a `Descend` of a node that took the coming value leads to, unless it took it already.
@(private = "file", cold)
scan_descend :: #force_no_inline proc "contextless" (h: ^Scanner, to: u32) #no_bounds_check {
	for n in list_slice(h.picks) {
		if n == to {
			return
		}
	}
	scan_put(&h.picks, to)
}

// Saves the marks of the `Name` steps of the deep demand nodes from `live` in `Scanner.live`, a frame's, as it opens.
@(private = "file", cold)
scan_save_marks :: #force_no_inline proc "contextless" (h: ^Scanner, live: u32) #no_bounds_check {
	dm := h.demand
	for n in h.live.data[live:h.live.len] {
		if node := dm.nodes[n]; .Deep in node.flags {
			for e in node.edges ..< node.edges + node.n_edges {
				if _, named := dm.edges[e].step.(tape.Name); named {
					scan_push(h, &h.saved, h.marks[e])
				}
			}
		}
	}
}

// Gives back the marks `scan_save_marks` saved for the frame `f` as it closes.
@(private = "file", cold)
scan_restore_marks :: #force_no_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame) #no_bounds_check {
	dm := h.demand
	#reverse for n in h.live.data[f.live:][:f.n_live] {
		if node := dm.nodes[n]; .Deep in node.flags {
			#reverse for edge, i in dm.edges[node.edges:][:node.n_edges] {
				if _, named := edge.step.(tape.Name); named && h.saved.len > 0 {
					h.marks[node.edges + u32(i)] = h.saved.data[h.saved.len - 1]
					h.saved.len -= 1
				}
			}
		}
	}
}

// Closes the innermost open frame on `.End` with container spelling `spelling`.
// `#no_bounds_check` invariants: `1 <= s.c <= u64(h.frames.len)`; `open < len(h.b.doc.nodes)`; `s.c <= len(h.b.stack)`.
@(private)
scanner_close :: #force_no_inline proc "contextless" (h: ^Scanner, s: hook.Regs, spelling: u16, $REPLAY: bool) -> (hook.Regs, hook.Action) #no_bounds_check {
	s := s
	d := s.c
	f := &h.frames.data[d - 1]
	open := tape.Node_Index(s.b >> 32)
	when REPLAY {
		f.count += h.dropped
		h.dropped = 0
	}
	if .Object not_in f.flags && f.u.arr.ring_k > 0 {
		halted: bool
		if s, halted = scan_close_ring(h, s, d); halted {
			// The array stays open, and the end closes it partial with its full count.
			return s, .Next if h.end_of == .Settled && h.b.err == nil else .Stop
		}
		f = &h.frames.data[d - 1]
	}
	if f.unmet != 0 && (.Object in f.flags || f.count < f.u.arr.fills) {
		scan_close_misses(h, f, d, open, 2 * u64(builder_cursor(&h.b, s)) - 1)
	}
	if u64(u32(s.b)) == f.count {
		s, _ = builder_step(&h.b, s, {kind = .End, spelling = spelling}, true, false)
	} else {
		s = scan_close_partial(h, s, f.count)
	}
	if intrinsics.expect(h.facts, false) {
		h.wait_at, h.passed = tape.NO_NODE, tape.NO_NODE
	}
	learns := REPLAY && d == 2 && .Tried not_in h.record.flags
	if .Settles in h.flags && d - 1 <= h.demand.reach || learns {
		scan_closed(h, f, d, open, builder_cursor(&h.b, s), learns)
	}
	if .Deep in f.flags {
		scan_restore_marks(h, f)
	}
	h.live.len = f.live
	if .Object not_in f.flags && f.u.arr.ring_k > 0 {
		if .Replays in f.flags {
			h.tokens.len = f.u.arr.ring
		} else {
			h.ring.len = f.u.arr.ring
		}
	}
	h.frames.len -= 1
	return scan_left(h, s)
}

// After the close of the container `f` at depth `d`, node `open`, whose nodes end at `end`: settles the paths its
// demand nodes settle there, and learns the first record when `learns`.
@(private = "file", cold)
scan_closed :: #force_no_inline proc "contextless" (h: ^Scanner, f: ^Scan_Frame, d: u64, open, end: tape.Node_Index, learns: bool) #no_bounds_check {
	if .Settles in h.flags && d - 1 <= h.demand.reach {
		for n in h.live.data[f.live:][:f.n_live] {
			scan_settle(h, n, d - 1)
		}
	}
	if learns {
		scan_learn_record(h, f, open, end)
	}
}

// Closes the open container of `s`, of `count` children, as partial.
// `#no_bounds_check` invariants: `open < len(h.b.doc.nodes)` and `1 <= s.c <= len(h.b.stack)`.
@(private, require_results)
scan_close_partial :: proc "contextless" (h: ^Scanner, s: hook.Regs, count: u64) -> hook.Regs #no_bounds_check {
	s := s
	open := tape.Node_Index(s.b >> 32)
	node := &h.b.doc.nodes[open]
	node.n = u32(builder_cursor(&h.b, s) - open)
	node.spelling = node.spelling & tape.CONTAINER_STYLE | tape.CONTAINER_PARTIAL | u16(min(count, u64(tape.MAX_CHILDREN)))
	if count >= u64(tape.MAX_CHILDREN) {
		builder_partial_count(&h.b, open, u32(min(count, u64(max(u32)))))
	}
	h.b.closed = open
	s.c -= 1
	s.b = h.b.stack[s.c]
	return s
}

// Goes on past a value the demand nodes `picks` took at depth `d`.
@(private)
scan_past :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs, picks: []u32, d: u64) -> (hook.Regs, hook.Action) {
	if .Settles in h.flags && d <= h.demand.reach {
		scan_settle_picks(h, picks, d)
	}
	return scan_left(h, s)
}

@(private = "file", cold)
scan_settle_picks :: #force_no_inline proc "contextless" (h: ^Scanner, picks: []u32, d: u64) {
	for n in picks {
		scan_settle(h, n, d)
	}
}

@(private = "file")
scan_left :: #force_inline proc "contextless" (h: ^Scanner, s: hook.Regs) -> (hook.Regs, hook.Action) {
	if h.b.err != nil {
		return s, .Stop
	}
	if .Settles in h.flags && h.pending == 0 {
		scan_settled(h)
		return s, .Stop if .Stop in h.flags else .Next
	}
	return s, .Next
}

// Ends the scan's keeping once every path is settled: `stop_early` stops the walk, and otherwise the hook takes no
// more tokens while the walk judges the rest of the text.
@(private, cold)
scan_settled :: #force_no_inline proc "contextless" (h: ^Scanner) {
	if .Stop in h.flags {
		h.flags += {.Stopped}
	} else {
		h.end_of = .Settled
	}
}

// The answer to token `t` of a scan that took its last token, by a stop, a refused growth or every path settled.
@(private = "file", require_results)
scan_halt :: #force_inline proc "contextless" (h: ^Scanner, t: tape.Token) -> hook.Action {
	if h.end_of != .Settled || h.b.err != nil {
		return .Stop
	}
	return read_rest(t)
}

// Marks done each path under demand node `n` whose answers are all made once the walk is back at depth `d`.
// `#no_bounds_check` invariant: `n <= dm.nodes[n].last < len(dm.nodes)`; `h.done`/`h.made` match `len(dm.paths)`.
@(private)
scan_settle :: proc "contextless" (h: ^Scanner, n: u32, d: u64) #no_bounds_check {
	dm := h.demand
	for m in n ..= dm.nodes[n].last {
		node := dm.nodes[m]
		for p in dm.ends[node.ends:][:node.n_ends] {
			x := dm.paths[p]
			settled := d <= u64(tape.path_settles(x, h.dups))
			// A path holding its limit of answers is settled once no step can take one back.
			settled ||= x.limit > 0 && h.made[p] >= x.limit && d <= u64(tape.path_final(x, h.dups))
			if !h.done[p] && settled {
				h.done[p] = true
				h.pending -= 1
			}
		}
	}
}
