package build

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// A part of a text's build, made by a builder of its own from a seam: a position past a comma inside containers opened
// before it. The builds of a text's segments run concurrently into a shared room for nodes and one for facts, each
// from the node and fact index where a single build would store its first node and fact, and are joined into the
// document a single build would make.
//
// A segment that starts inside containers has a scratch node for each, outermost first, placed past every segment's
// nodes. The builder writes into it the subtree size and child count of each container that closes in the segment. A
// further node represents the value completed before the seam, which an inline comment at the segment's start belongs
// to.
Segment :: struct {
	b:          Builder,
	regs:       hook.Regs, // the builder's registers at the end of its walk
	depth:      int, // number of containers open at its seam
	first:      int, // index of the first node its walk stores
	scratch:    int, // index of the scratch node of the outermost container open at its seam
	containers: int, // containers opened in the segment itself, counted for `Budget.steps`
	// Set by the join: the segment's first node and first fact in the document, the node of the value before its seam,
	// the fact kinds present in the segment, and the nodes of the containers open at its seam, outermost first.
	at, fact:   int,
	before:     tape.Node_Index,
	present:    tape.Facts,
	seam:       []tape.Node_Index,
}

// The index in a segment's room of the node representing the value completed before its seam.
@(private = "file")
segment_before :: #force_inline proc "contextless" (s: ^Segment) -> int {
	return s.scratch + s.depth
}

// Returns a segment that stores up to `nodes` nodes in `room` from index `first`, its facts in `facts` and its open
// stack in `frames`. It starts at a seam inside containers of `kinds`, outermost first, whose scratch nodes it keeps
// from index `scratch` on, and the join writes the containers' document nodes into `seam`. With no kinds it starts at
// the text's start, as a builder does. Caller guarantees `u64(len(room)) <= u64(tape.NO_NODE)` and
// `first + nodes <= len(room)` (violation sets `b.err`). Its builder is refused any more memory, so that its walk,
// which may run on another thread, calls no allocator; `allocator` backs only `b.counts`, and a refusal leaves `b.err`
// set.
@(private)
segment_start :: proc(src: []u8, format: ^tape.Format, room: []tape.Node, first, nodes, scratch: int, kinds: []tape.Kind, facts: []tape.Fact, frames: []u64, seam: []tape.Node_Index, allocator: runtime.Allocator) -> (s: Segment) {
	s.depth, s.first, s.scratch, s.seam = len(kinds), first, scratch, seam
	b := &s.b
	b.doc = {src = src, format = format, nodes = room, facts = facts[:0], allocator = {refuse_blocks, nil}}
	b.stack, b.facts, b.flags, b.closed, b.ctx, b.most = frames, facts, {.Borrowed}, tape.NO_NODE, context, max(u32)
	if u64(len(room)) > u64(tape.NO_NODE) || first < 0 || nodes < 0 || first > len(room) - nodes || s.depth > 0 && (scratch < 0 || scratch + s.depth >= len(room)) {
		b.err = .Out_Of_Memory
		return
	}
	b.first = tape.Node_Index(first)
	b.end = u64(uintptr(raw_data(room))) + u64((first + nodes) * size_of(tape.Node))
	// At most `nodes / MAX_CHILDREN` containers have `MAX_CHILDREN` children in the segment, and each gets one entry.
	b.counts.allocator = allocator
	if wide := nodes / int(tape.MAX_CHILDREN); wide > 0 {
		if b.err = try_reserve(&b.counts, wide); b.err != nil {
			return
		}
	}
	s.regs = {a = u64(uintptr(raw_data(room))) + u64(first * size_of(tape.Node)), b = u64(tape.NO_NODE) << 32}
	if s.depth == 0 {
		return
	}
	for k, i in kinds {
		room[scratch + i] = {kind = k}
	}
	before := segment_before(&s)
	// An inline comment before the segment's first node belongs to the value before the seam. `n` and `b.closed` make
	// `builder_fact` find that value closed just before node `first`.
	room[before] = {n = u32(first) - u32(before)}
	b.closed = tape.Node_Index(before)
	b.stack[0] = u64(tape.NO_NODE) << 32
	for i in 1 ..< s.depth {
		b.stack[i] = u64(scratch + i - 1) << 32
	}
	s.regs.b, s.regs.c = u64(before - 1) << 32, u64(s.depth)
	return
}

// The nodes a segment's walk stored.
@(private)
segment_nodes :: proc "contextless" (s: ^Segment) -> []tape.Node {
	return s.b.doc.nodes[s.first:builder_cursor(&s.b, s.regs)]
}

// Frees everything a segment holds except its rooms.
@(private)
segment_free :: proc(s: ^Segment) {
	delete(s.b.counts)
	s.b = {}
}

@(private = "file")
refuse_blocks :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	return nil, .Out_Of_Memory if mode != .Free && mode != .Free_All else nil
}

// A container open across a seam: its node in the document and its children counted so far.
@(private = "file")
Open_Across :: struct {
	node:  tape.Node_Index,
	count: u64,
}

// Joins the segments `segs`, in text order, into a document. Each was walked from its seam to the next into `room` and
// `facts`, the last to the root value's end at `root_close`. A segment that stored fewer nodes or facts than planned
// moves down to follow the one before it. A pass over the containers open at each seam then gives those that cross it
// their sizes and counts, and the threads of `runner` give each fact its node. `joined` is false when a segment does
// not start inside the containers the one before it leaves open, which a read of the text in one walk would have
// found. When joined the document holds the rooms, else the rooms and the segments are left to the caller. `scratch`
// backs transient join state (`open`).
@(private, require_results)
segments_join :: proc(segs: []Segment, room: []tape.Node, facts: []tape.Fact, root_close: u64, runner: ^tape.Runner, allocator, scratch: runtime.Allocator) -> (doc: tape.Document, joined: bool, err: runtime.Allocator_Error) {
	if len(segs) == 0 {
		return {}, false, nil
	}
	if allocator.procedure == nil || scratch.procedure == nil {
		return {}, false, .Out_Of_Memory
	}
	// Each segment wrote at most its planned nodes, so `at <= sum(planned) < s.scratch` and compaction never clobbers
	// any segment's scratch nodes in `room[s.scratch:]`.
	at, fact := 0, 0
	for &s in segs {
		own := segment_nodes(&s)
		if len(own) > 0 && at != s.first {
			intrinsics.mem_copy(raw_data(room[at:]), raw_data(own), len(own) * size_of(tape.Node))
		}
		if len(s.b.doc.facts) > 0 && raw_data(facts[fact:]) != raw_data(s.b.doc.facts) {
			intrinsics.mem_copy(raw_data(facts[fact:]), raw_data(s.b.doc.facts), len(s.b.doc.facts) * size_of(tape.Fact))
		}
		s.at, s.fact = at, fact
		at += len(own)
		fact += len(s.b.doc.facts)
	}
	total := at
	nodes := room
	doc = {src = segs[0].b.doc.src, format = segs[0].b.doc.format, allocator = allocator, root_close = root_close}
	open: [dynamic]Open_Across
	open.allocator = scratch
	defer delete(open)
	counts: [dynamic]tape.Child_Count
	counts.allocator = allocator
	defer if err != nil || !joined {
		delete(counts)
	}
	closed := tape.NO_NODE
	for &s in segs {
		if len(open) != s.depth {
			return {}, false, nil
		}
		if s.depth > 0 {
			for o, i in open[:s.depth] {
				if nodes[o.node].kind != nodes[s.scratch + i].kind {
					return {}, false, nil
				}
				s.seam[i] = o.node
			}
			s.before = tape.Node_Index(s.at - 1)
			if closed != tape.NO_NODE && int(closed) + int(nodes[closed].n) == s.at {
				s.before = closed
			}
		}
		for n in s.b.counts {
			if s.depth == 0 || int(n.node) < s.scratch {
				if err = try_append(&counts, tape.Child_Count{segment_place(&s, n.node), n.count}); err != nil {
					return {}, false, err
				}
			}
		}
		if s.b.closed != tape.NO_NODE && (s.depth == 0 || int(s.b.closed) != segment_before(&s)) {
			closed = segment_place(&s, s.b.closed)
		}
		// The containers the segment closes, innermost first. The scratch node of each holds in `n` where it closed, as
		// an offset from that scratch node.
		for i := s.depth - 1; i >= 0 && nodes[s.scratch + i].n != 0; i -= 1 {
			sn := nodes[s.scratch + i]
			count := u64(sn.spelling & tape.MAX_CHILDREN)
			if count == u64(tape.MAX_CHILDREN) {
				for n in s.b.counts {
					if int(n.node) == s.scratch + i {
						count = u64(n.count)
						break
					}
				}
			}
			o := open[i]
			children := o.count + count
			node := &nodes[o.node]
			// Wrapping `u32` arithmetic matches `builder_step`'s `u32(a - open)` where `open = s.scratch + i > a`.
			node.n = u32(s.at + int(u32(s.scratch + i) + sn.n - u32(s.first)) - int(o.node))
			node.spelling = node.spelling & tape.CONTAINER_STYLE | u16(min(children, u64(tape.MAX_CHILDREN)))
			if children >= u64(tape.MAX_CHILDREN) {
				if err = try_append(&counts, tape.Child_Count{o.node, u32(children)}); err != nil {
					return {}, false, err
				}
			}
			pop(&open)
		}
		// The levels open at the segment's end: the outer ones it left open, which gained its children, then its own.
		levels := int(s.regs.c)
		if levels < len(open) {
			return {}, false, nil
		}
		end := int(builder_cursor(&s.b, s.regs))
		for level in 0 ..< levels {
			frame := s.regs.b if level == levels - 1 else s.b.stack[level + 1]
			node := int(frame >> 32)
			if level < len(open) {
				if node != s.scratch + level {
					return {}, false, nil
				}
				open[level].count += u64(u32(frame))
			} else {
				if node < s.first || node >= end {
					return {}, false, nil
				}
				if err = try_append(&open, Open_Across{segment_place(&s, tape.Node_Index(node)), u64(u32(frame))}); err != nil {
					return {}, false, err
				}
			}
		}
	}
	if len(open) != 0 {
		return {}, false, nil
	}
	if len(counts) > 0 {
		slice.sort_by(counts[:], proc(a, b: tape.Child_Count) -> bool { return a.node < b.node })
		shrink(&counts)
		doc.counts = counts[:]
	} else {
		delete(counts)
	}
	// Heap rooms stay whole unless unused space exceeds a quarter of what is kept, in which case resizing moves them
	// to an exact block (a failed resize leaves the room whole).
	doc.nodes = trim_resize(room, total, allocator) if len(room) - total > total / 4 else room[:total]
	if fact == 0 {
		if len(facts) > 0 {
			delete(facts, allocator)
		}
		doc.facts = nil
	} else {
		doc.facts = trim_resize(facts, fact, allocator) if len(facts) - fact > fact / 4 else facts[:fact]
		c := Segment_Facts{segs = segs, doc = &doc}
		fan_job(runner, len(c.segs), &c, segment_facts)
		for s in segs {
			doc.present += s.present
		}
		builder_sort_facts(doc.facts)
	}
	joined = true
	return
}

// The node in the document of node `i` of segment `s`'s walk.
@(private = "file")
segment_place :: #force_inline proc "contextless" (s: ^Segment, i: tape.Node_Index) -> tape.Node_Index {
	switch {
	case s.depth > 0 && i == tape.ROOT:
		// A foot past the root's close names the root, which no segment from a seam holds (`s.depth > 0` guarantees
		// segment 0 opened a container, so `s.first >= 1` and `tape.ROOT` never collides with `s.first`).
		return tape.ROOT
	case s.depth == 0 || int(i) < s.scratch:
		return tape.Node_Index(s.at + int(i) - s.first)
	case int(i) < s.scratch + s.depth:
		return s.seam[int(i) - s.scratch]
	}
	return s.before
}

@(private = "file")
Segment_Facts :: struct {
	segs: []Segment,
	doc:  ^tape.Document,
}

// Gives each segment's facts their nodes in the document and places its comments.
@(private = "file")
segment_facts :: proc(c: ^Segment_Facts, k: int) {
	s := &c.segs[k]
	if len(s.b.doc.facts) == 0 {
		s.present = {}
		return
	}
	facts := c.doc.facts[s.fact:][:len(s.b.doc.facts)]
	present: tape.Facts
	for &f in facts {
		f.node = segment_place(s, f.node)
		if f.kind != .Comment {
			present += {f.kind}
		}
	}
	s.present = present + builder_place_comments(c.doc, facts, len(c.doc.nodes))
}
