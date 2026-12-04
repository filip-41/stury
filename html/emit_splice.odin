package html

import "base:runtime"
import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Builder/Scanner splice helpers for streaming HTML5 emission:
// - Outermost open-table foster-parenting splice (`Foster_Hold` + `foster_splice`)
// - Late `<html>`/`<body>` merged-attribute tracking (`Late_Attrs`) and linear two-target fact merge (`splice_late_facts`).
// All `lib/ops/build` coupling for streaming emission is isolated to this file.

@(private)
Build_Hook :: ops_build.Builder

@(private)
Scan_Hook :: ops_build.Scanner

@(private)
Find_Hook :: ops_build.Finder

@(private)
Foster_Hold :: struct {
	fact_at:     int,
	counts_at:   int,
	ends_at:     int,
	at:          tape.Node_Index,
	last_closed: tape.Node_Index,
	prev_val:    tape.Node_Index,
	table_node:  u32,
	parent_node: u32,
	prev:        bool,
}

@(private)
Late_Target :: struct {
	ns_fact:       tape.Fact,
	tree_node:     u32,
	emitted_attrs: u32,
	val_node:      tape.Node_Index,
	has_ns:        bool,
	need_ns:       bool,
}

// Tracks late merged attributes on `html` (index 0) and `body` (index 1) after those elements open.
@(private)
Late_Attrs :: struct {
	targets: [2]Late_Target,
	attrs:   [2][dynamic]tape.Fact,
}

@(private)
late_attrs_init :: proc "contextless" (l: ^Late_Attrs, allocator: runtime.Allocator) {
	l.targets[0].val_node = tape.NO_NODE
	l.targets[1].val_node = tape.NO_NODE
	l.attrs[0].allocator = allocator
	l.attrs[1].allocator = allocator
}

@(private)
late_attrs_destroy :: proc(l: ^Late_Attrs) {
	delete(l.attrs[0])
	delete(l.attrs[1])
}

@(private)
late_attrs_has :: #force_inline proc "contextless" (l: ^Late_Attrs) -> bool {
	return len(l.attrs[0]) > 0 || len(l.attrs[1]) > 0 || l.targets[0].need_ns || l.targets[1].need_ns
}

@(private)
stream_builder_cursor :: #force_inline proc "contextless" (h: ^ops_build.Builder, s: hook.Regs) -> tape.Node_Index {
	return tape.Node_Index((uintptr(s.a) - uintptr(raw_data(h.doc.nodes))) / size_of(tape.Node))
}

@(private)
stream_open_cursor :: #force_inline proc "contextless" (h: ^$H, s: hook.Regs) -> tape.Node_Index {
	when H == ops_build.Scanner {
		return stream_builder_cursor(&h.b, s)
	} else {
		return 0
	}
}

@(private)
stream_open_val :: #force_inline proc "contextless" (h: ^$H, s: hook.Regs, prev_c: u64, prev_cursor: tape.Node_Index) -> tape.Node_Index {
	if s.c > prev_c {
		return tape.Node_Index(s.b >> 32)
	}
	when H == ops_build.Scanner {
		cur := stream_builder_cursor(&h.b, s)
		if cur > prev_cursor {
			return cur - 1
		}
	} else {
		_ = prev_cursor
	}
	return tape.NO_NODE
}

@(private, cold)
late_attrs_note_head :: #force_no_inline proc "contextless" (l: ^Late_Attrs, t: ^Html_Tree, n: u32, node: ^Tree_Node, emitted_ns: bool) {
	if len(t.stack) > 0 && n == t.stack[0] && is_html(node, .Html) {
		l.targets[0].tree_node = n
		l.targets[0].emitted_attrs = node.b
		l.targets[0].has_ns = emitted_ns
	} else if len(t.stack) > 1 && n == t.stack[1] && is_html(node, .Body) {
		l.targets[1].tree_node = n
		l.targets[1].emitted_attrs = node.b
		l.targets[1].has_ns = emitted_ns
	}
}

@(private, cold)
late_attrs_note_open :: #force_no_inline proc "contextless" (l: ^Late_Attrs, parent: u32, val: tape.Node_Index) -> bool {
	for i in 0 ..< 2 {
		if parent == l.targets[i].tree_node && l.targets[i].val_node == tape.NO_NODE {
			if val != tape.NO_NODE {
				l.targets[i].val_node = val
			} else {
				l.targets[i].tree_node = 0
			}
			return true
		}
	}
	return false
}

@(private, cold)
late_attrs_drain :: #force_no_inline proc(t: ^Html_Tree, l: ^Late_Attrs) -> (fault_at: u64, wide, oom: bool) {
	pending := false
	for i in 0 ..< 2 {
		tgt := &l.targets[i]
		if tgt.tree_node == 0 {
			continue
		}
		if tgt.val_node == tape.NO_NODE {
			pending = true
			continue
		}
		node := tree_node(t, tgt.tree_node)
		if node.b <= tgt.emitted_attrs {
			continue
		}
		gained_xmlns := false
		for a in t.attrs[node.a + tgt.emitted_attrs:node.a + node.b] {
			if !tgt.has_ns && !gained_xmlns && a.name.n == 5 && string(t.src[a.name.lo:][:5]) == "xmlns" {
				gained_xmlns = true
			}
			tok, aok := attribute_token_of(t.src, node.ns, a)
			if !aok {
				return a.name.lo, true, false
			}
			f := tape.Fact {
				lo       = tok.lo,
				node     = tgt.val_node,
				n        = tok.n,
				kind     = .Attribute,
				marks    = tape.token_marks(tok),
				spelling = tok.spelling,
			}
			if _, err := append(&l.attrs[i], f); err != nil {
				return tok.lo, false, true
			}
		}
		tgt.emitted_attrs = node.b
		if gained_xmlns && !tgt.has_ns {
			tgt.has_ns = true
			tgt.need_ns = true
			tgt.ns_fact = tape.Fact {
				lo       = node.lo,
				node     = tgt.val_node,
				n        = 0,
				kind     = .Namespace,
				spelling = u16(node.ns),
			}
		}
	}
	t.merged_attrs = pending
	return 0, false, false
}

// Single-pass O(|cur_facts| + |late|) two-target merge inserting late `html`/`body` attributes and
// optional `.Namespace` fact into `doc.facts` in exact preorder position (after prior attributes of
// that node, before `.Namespace`, `.Comment_Inline`, `.Comment_Foot`, and `.Instruction_Foot`).
@(private, cold)
splice_late_facts :: proc(doc: ^tape.Document, l: ^Late_Attrs, allocator: runtime.Allocator) -> runtime.Allocator_Error {
	order: [2]int
	num := 0
	extra := 0
	for i in 0 ..< 2 {
		tgt := &l.targets[i]
		cnt := len(l.attrs[i]) + (1 if tgt.need_ns else 0)
		if cnt == 0 || tgt.val_node == tape.NO_NODE || int(tgt.val_node) >= len(doc.nodes) {
			continue
		}
		order[num] = i
		num += 1
		extra += cnt
	}
	if extra == 0 {
		return nil
	}
	if num == 2 && l.targets[order[0]].val_node > l.targets[order[1]].val_node {
		order[0], order[1] = order[1], order[0]
	}

	out, err := make([]tape.Fact, len(doc.facts) + extra, allocator)
	if err != nil {
		return err
	}

	emit_target :: #force_inline proc(doc: ^tape.Document, l: ^Late_Attrs, idx: int, out: []tape.Fact, w: ^int) {
		if len(l.attrs[idx]) > 0 {
			for f in l.attrs[idx] {
				out[w^] = f
				w^ += 1
			}
			doc.present += {.Attribute}
		}
		if l.targets[idx].need_ns {
			out[w^] = l.targets[idx].ns_fact
			w^ += 1
			doc.present += {.Namespace}
		}
	}

	AFTER_ATTRS :: tape.Facts{.Namespace, .Comment_Inline, .Comment_Foot, .Instruction_Foot}
	w := 0
	ti := 0
	for f in doc.facts {
		for ti < num && l.targets[order[ti]].val_node < f.node {
			emit_target(doc, l, order[ti], out, &w)
			ti += 1
		}
		if ti < num && f.node == l.targets[order[ti]].val_node && f.kind in AFTER_ATTRS {
			emit_target(doc, l, order[ti], out, &w)
			ti += 1
		}
		out[w] = f
		w += 1
	}
	for ti < num {
		emit_target(doc, l, order[ti], out, &w)
		ti += 1
	}

	if len(doc.facts) > 0 {
		delete(doc.facts, doc.allocator)
	}
	doc.facts = out[:w]
	return nil
}

@(private)
foster_hold_begin :: proc(
	d: ^Stream_Driver(ops_build.Builder, false),
	$on: proc "contextless" (h: ^ops_build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	f: ^Stream_Frame,
	tbl: u32,
	tbl_node: ^Tree_Node,
) -> bool {
	t := d.t
	e := &d.e
	h := e.h
	parent := f.parent
	if f.opening {
		if !stream_give_open(d, on, parent, tbl) {
			return false
		}
		f.opening = false
	}
	at := stream_builder_cursor(h, e.regs)
	prev_val := at - 1 if at > 0 else tape.ROOT
	if h.closed != tape.NO_NODE && h.closed + tape.Node_Index(h.doc.nodes[h.closed].n) == at {
		prev_val = h.closed
	}
	d.hold = Foster_Hold {
		fact_at     = len(h.doc.facts),
		counts_at   = len(h.counts),
		ends_at     = len(e.keep_state.ends) if e.keep_state != nil else 0,
		at          = at,
		last_closed = h.closed,
		prev_val    = prev_val,
		table_node  = tbl,
		parent_node = parent,
		prev        = f.prev,
	}
	d.has_hold = true
	if !stream_emit_element_head(d, on, tbl, tbl_node, parent == d.top, tree_node(t, parent).ns, false) {
		return false
	}
	if !stream_frame_push(&d.sf, Stream_Frame{parent = tbl, opening = true, foster_hold = true}, t.ctx.allocator) {
		e.no_memory = true
		e.hi = tbl_node.lo
		e.stopped = true
		return false
	}
	return true
}

@(private = "file")
shift_node_idx :: #force_inline proc "contextless" (idx: ^tape.Node_Index, lo, mid, hi, run_len, table_len: tape.Node_Index) {
	if idx^ >= lo && idx^ < mid {
		idx^ += run_len
	} else if idx^ >= mid && idx^ < hi {
		idx^ -= table_len
	}
}

@(private)
foster_splice :: proc(
	d: ^Stream_Driver(ops_build.Builder, false),
	$on: proc "contextless" (h: ^ops_build.Builder, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	hold: Foster_Hold,
) {
	t := d.t
	e := &d.e
	h := e.h
	parent := hold.parent_node
	tbl := hold.table_node
	parent_node := tree_node(t, parent)
	first := parent_node.first
	if first == tbl {
		return
	}

	nodes_from := stream_builder_cursor(h, e.regs)
	facts_from := len(h.doc.facts)
	h.closed = hold.last_closed

	stop_depth := d.sf.frame_len
	pf := &d.sf.frames[stop_depth - 1]
	prev := hold.prev
	cur := first
	for cur != tbl && !e.stopped {
		next_el := cur
		for next_el != tbl && tree_node(t, next_el).kind != .Element {
			next_el = tree_node(t, next_el).next
		}
		if cur != next_el {
			_ = stream_emit_content(d, on, parent, cur, next_el, prev, false)
			if e.stopped {
				return
			}
			reclaim_range(t, cur, next_el)
		}
		if next_el == tbl {
			break
		}
		el_node := tree_node(t, next_el)
		after := el_node.next
		descended, ok := stream_emit_element(d, on, pf, parent_node, next_el, el_node, true)
		if !ok {
			return
		}
		if descended {
			stream_flush(d, on, true, stop_depth)
			if e.stopped {
				return
			}
			pf = &d.sf.frames[stop_depth - 1]
		}
		reclaim_children(t, next_el, el_node)
		reclaim_elem_slot(t, next_el, el_node)
		prev = true
		cur = after
	}
	parent_node.first = tbl
	tree_node(t, tbl).prev = 0

	nodes_to := stream_builder_cursor(h, e.regs)
	facts_to := len(h.doc.facts)
	run_len := nodes_to - nodes_from
	table_len := nodes_from - hold.at

	new_tbl_val := hold.at + run_len + 1
	if run_len == 0 && facts_to == facts_from {
		h.closed = new_tbl_val if (new_tbl_val < nodes_to && h.doc.nodes[new_tbl_val].kind == .Object) else tape.NO_NODE
		return
	}

	if run_len > 0 {
		slice.rotate_left(h.doc.nodes[hold.at:nodes_to], int(table_len))
	}

	if facts_to > hold.fact_at {
		for &f in h.doc.facts[hold.fact_at:facts_from] {
			if f.node >= hold.at && f.node < nodes_from {
				f.node += run_len
			}
		}
		for &f in h.doc.facts[facts_from:facts_to] {
			if f.kind == .Comment_Inline && f.node < nodes_from {
				f.node = hold.prev_val
			} else if f.node == nodes_to {
				f.node = hold.at + run_len
			} else if f.node >= nodes_from && f.node < nodes_to {
				f.node -= table_len
			}
		}
		if facts_to > facts_from && facts_from > hold.fact_at {
			slice.rotate_left(h.doc.facts[hold.fact_at:facts_to], facts_from - hold.fact_at)
		}
	}

	if run_len > 0 {
		for &c in h.counts[hold.counts_at:] {
			shift_node_idx(&c.node, hold.at, nodes_from, nodes_to, run_len, table_len)
		}
		if e.keep_state != nil {
			for &en in e.keep_state.ends[hold.ends_at:] {
				shift_node_idx(&en.node, hold.at, nodes_from, nodes_to, run_len, table_len)
			}
		}
	}

	h.closed = new_tbl_val if (new_tbl_val < nodes_to && h.doc.nodes[new_tbl_val].kind == .Object) else tape.NO_NODE
}
