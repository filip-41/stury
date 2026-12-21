package html

import "base:runtime"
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
Foster_Hold :: struct {
	cp:          ops_build.Builder_Checkpoint,
	steps_at:    u64,
	ends_at:     int,
	table_node:  u32,
	parent_node: u32,
	prev:        bool,
}

@(private = "file")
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
stream_open_cursor :: #force_inline proc "contextless" (h: ^$H, s: hook.Regs) -> tape.Node_Index {
	when H == ops_build.Scanner {
		return ops_build.scanner_cursor(h, s)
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
		cur := ops_build.scanner_cursor(h, s)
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
	d: ^Stream_Driver($H, $LAX),
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	f: ^Stream_Frame,
	tbl: u32,
	tbl_node: ^Tree_Node,
) -> bool {
	t := d.t
	e := &d.e
	parent := f.parent
	if f.opening {
		if !stream_give_open(d, on, parent, tbl) {
			return false
		}
		f.opening = false
	}
	when H == Build_Hook {
		d.hold = Foster_Hold {
			cp          = ops_build.builder_checkpoint(e.h, e.regs),
			steps_at    = e.steps,
			ends_at     = len(e.keep_state.ends) if e.keep_state != nil else 0,
			table_node  = tbl,
			parent_node = parent,
			prev        = f.prev,
		}
	} else {
		d.hold = Foster_Hold {
			table_node  = tbl,
			parent_node = parent,
		}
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
shift_node_idx :: #force_inline proc "contextless" (idx: ^tape.Node_Index, shift: ops_build.Builder_Shift) {
	if idx^ >= shift.lo && idx^ < shift.mid {
		idx^ += shift.prefix_len
	} else if idx^ >= shift.mid && idx^ < shift.hi {
		idx^ -= shift.body_len
	}
}

@(private)
foster_splice :: proc(
	d: ^Stream_Driver(ops_build.Builder, $LAX),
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

	mid := ops_build.builder_splice_prefix(h, e.regs, hold.cp)
	when LAX {
		table_steps := hold.steps_at - e.steps
		e.steps = hold.steps_at
	}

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

	when LAX {
		if e.steps <= table_steps {
			if at, ok := builder_nth_object_lo(h, hold.cp.node, mid.node, e.steps); ok {
				e.hi = at
				e.steps = 0
				e.stopped = true
				return
			}
		}
		e.steps -= table_steps
	}

	shift := ops_build.builder_splice_commit(h, e.regs, hold.cp, mid)
	if shift.prefix_len > 0 && e.keep_state != nil {
		for &en in e.keep_state.ends[hold.ends_at:] {
			shift_node_idx(&en.node, shift)
		}
	}
}

// Captures a speculative step-budget hit inside an open `<table>` so tokenization can finish the
// table (reclaiming closed rows) and resolve the exact pre-order step offset against fostered siblings.
@(private, cold)
foster_capture_exceeded :: #force_no_inline proc "contextless" (d: ^Stream_Driver(ops_build.Builder, true)) {
	d.hold_exceeded = true
	d.hold_exceeded_at = d.e.hi
	d.hold_nodes_from = ops_build.builder_cursor(d.e.h, d.e.regs)
	d.e.stopped = false
}

// Resolves a captured step-budget hit once the held `<table>` closes (or at EOF), accounting for
// any fostered `.Has_Elem` siblings inserted ahead of `<table>`.
@(private, cold)
foster_resolve_exceeded :: #force_no_inline proc "contextless" (d: ^Stream_Driver(ops_build.Builder, true)) {
	t := d.t
	e := &d.e
	hold := d.hold
	d.has_hold = false
	d.hold_exceeded = false
	parent_node := tree_node(t, hold.parent_node)
	tbl := hold.table_node
	e.steps = 0
	e.stopped = true
	if parent_node.first == tbl {
		e.hi = d.hold_exceeded_at
		return
	}
	at, hit, f_steps := count_steps_range(t, parent_node.first, tbl, hold.steps_at)
	if hit {
		e.hi = at
		return
	}
	if f_steps == 0 {
		e.hi = d.hold_exceeded_at
		return
	}
	rem := hold.steps_at - f_steps
	if obj_lo, ok := builder_nth_object_lo(e.h, hold.cp.node, d.hold_nodes_from, rem); ok {
		e.hi = obj_lo
	} else {
		e.hi = d.hold_exceeded_at
	}
}

// Returns the byte offset `lo` of the `nth` (1-based) `.Object` node in `h.doc.nodes[from:to]`.
@(private = "file")
builder_nth_object_lo :: proc "contextless" (h: ^ops_build.Builder, from, to: tape.Node_Index, nth: u64) -> (lo: u64, ok: bool) {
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
