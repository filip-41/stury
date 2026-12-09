// Runtime `Pool`, `Held_Capture` streaming capture via `build.Builder`, and multi-choice factored fork evaluation.
package check

import "base:runtime"
import "core:slice"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/schema/rules"

@(private)
Pool :: struct {
	allocator: runtime.Allocator,
	factored:  [dynamic]Factored_Open,
	seen_wide: [dynamic][]u64,
	captures:  [MAX_HELD_CAPTURES]^Held_Capture,
}

@(private)
pool_destroy :: proc(p: ^Pool) {
	if p == nil { return }
	for c in p.captures {
		if c != nil { free(c, p.allocator) }
	}
	for sw in p.seen_wide {
		delete(sw, p.allocator)
	}
	delete(p.seen_wide)
	delete(p.factored)
	p^ = {}
}

@(private)
pool_seen_wide :: proc(h: ^Checker, p: ^Pool, depth, words: int) -> []u64 {
	if depth >= len(p.seen_wide) && resize(&p.seen_wide, depth + 1) != nil {
		h.fatal = .No_Memory
		return nil
	}
	slot := &p.seen_wide[depth]
	if len(slot^) < words {
		delete(slot^, p.allocator)
		buf, err := make([]u64, words, p.allocator)
		if err != nil {
			slot^ = nil
			h.fatal = .No_Memory
			return nil
		}
		slot^ = buf
	} else {
		slice.zero(slot^[:words])
	}
	return slot^[:words]
}

@(private = "file")
pool_capture_slot :: proc(h: ^Checker, idx: int) -> ^Held_Capture {
	pool := pool_ensure(h)
	if pool == nil { return nil }
	if pool.captures[idx] == nil {
		c, err := new(Held_Capture, pool.allocator)
		if err != nil {
			h.fatal = .No_Memory
			return nil
		}
		pool.captures[idx] = c
	}
	return pool.captures[idx]
}

@(private)
pool_ensure :: proc(h: ^Checker) -> ^Pool {
	if h.pool != nil { return h.pool }
	p, err := new(Pool, h.scratch)
	if err != nil {
		h.fatal = .No_Memory
		return nil
	}
	p^ = {allocator = h.scratch}
	p.factored.allocator = h.scratch
	p.seen_wide.allocator = h.scratch
	h.pool, h.owns_pool = p, true
	return p
}

@(private = "file")
Held_Capture :: struct {
	builder:       build.Builder,
	regs:          hook.Regs,
	stack_buf:     [16]u64,
	counts_buf:    [8]tape.Child_Count,
	owner:         ^Record,
	open_at:       u64,
	saved_b:       u64,
	depth:         int,
	for_factor:    bool,
	for_arr_elem:  bool,
	factor_member: ^Factor_Member,
	active:        bool,
}

@(private)
capture_start :: proc(h: ^Checker, owner: ^Record, at: u64, saved_b: u64, for_factor := false, fm: ^Factor_Member = nil, for_arr_elem := false) -> bool {
	if h.capture_depth >= MAX_HELD_CAPTURES {
		h.fatal = .Exceeded
		return false
	}
	cap_slot := pool_capture_slot(h, h.capture_depth)
	if cap_slot == nil { return false }
	cap_slot^ = {owner = owner, open_at = at, saved_b = saved_b, for_factor = for_factor, for_arr_elem = for_arr_elem, factor_member = fm, active = true}
	most := int(max(u32) / 4)
	if h.budget.nodes > 0 {
		if h.nodes_seen >= u64(h.budget.nodes) {
			h.fatal = .Exceeded
			return false
		}
		most = max(1, int(u64(h.budget.nodes) - h.nodes_seen))
	}
	build.builder_start(&cap_slot.builder, h.src, h.format, nodes = 16, most = most, frames = cap_slot.stack_buf[:], allocator = h.scratch, budget = h.mem_budget, counts_buf = cap_slot.counts_buf[:], scratch = h.scratch)
	if cap_slot.builder.err != nil {
		h.fatal = .No_Memory
		return false
	}
	if h.xml_active { cap_slot.builder.flags += {.Keep_Facts} }
	cap_slot.regs = build.builder_regs(&cap_slot.builder)
	h.capture_depth += 1
	h.direct = false
	if h.xml_active && h.xml_state != nil && len(h.xml_state.pending_attrs) > 0 {
		for at_tok in h.xml_state.pending_attrs {
			if _, ok := capture_feed(h, at_tok); !ok { return false }
		}
		clear(&h.xml_state.pending_attrs)
	}
	return true
}

@(private)
capture_feed :: proc(h: ^Checker, t: tape.Token) -> (done: bool, ok: bool) {
	c := h.pool.captures[h.capture_depth - 1]
	if t.role == .Value {
		if t.kind == .Object || t.kind == .Array {
			c.depth += 1
		} else if t.kind == .End {
			c.depth -= 1
		}
	}
	if t.role <= .Key && t.kind != .End {
		if uintptr(c.regs.a) == hook.rooms_end(&c.builder) && !hook.rooms_grow(&c.builder, &c.regs, t.lo) {
			h.fatal = .Exceeded if c.builder.full != 0 else .No_Memory
			capture_abort(h)
			return true, false
		}
		if t.kind > .Plain && int(c.regs.c) >= hook.levels_held(&c.builder) && !hook.levels_grow(&c.builder, int(c.regs.c) + 1, &c.regs, t.lo) {
			h.fatal = .No_Memory
			capture_abort(h)
			return true, false
		}
	}
	act: hook.Action
	c.regs, act = build.builder_hook_kept(&c.builder, c.regs, t)
	if act == .Stop || c.builder.err != nil {
		h.fatal = .Exceeded if c.builder.full != 0 else .No_Memory
		capture_abort(h)
		return true, false
	}
	return c.depth == 0, true
}

@(private)
capture_abort :: proc(h: ^Checker) {
	if h.capture_depth <= 0 { return }
	h.capture_depth -= 1
	h.direct = can_direct(h)
	c := h.pool.captures[h.capture_depth]
	doc, _ := build.builder_end(&c.builder, c.regs, 0, nil)
	tape.destroy(&doc)
	c.active = false
}

// Evaluates a multi-choice factored container member (`fm.table` + `fm.leaves` + `fm.choices`) on `doc` at `node`.
@(private)
eval_factored_fork_node :: proc(h: ^Checker, doc: ^tape.Document, node: tape.Node_Index, fo_idx: int, fm: ^Factor_Member, check_container_leaves := false) -> (doomed: bool) {
	fo := factored_at(h, fo_idx)
	fo.active_member, fo.active_choice, fo.active_closing = nil, -1, -1
	root_k := doc.nodes[node].kind
	collect := fo.collect_errors
	at := doc.nodes[node].lo
	cur_key, cur_owned, elem_idx := value_place(h, fo)
	if fm != nil {
		cnt, counted := u64(0), false
		rec_first := !collect && factored_can_record_first(h, fo)

		if check_container_leaves && (root_k == .Object || root_k == .Array) {
			if tbl := fm.table; tbl != nil {
				if !charge_step_one(h) { return true }
				fo.failed |= tbl.all
				if (tbl.all & ~fo.factor.no_emit_mask) != 0 && (collect || rec_first) {
					want_kind := rules.Kind.Object if root_k == .Object else rules.Kind.Array
					for tfl in fm.table_leaves {
						if (tfl.parts & ~fo.factor.no_emit_mask) == 0 { continue }
						l := &h.plan.leaves[tfl.leaf - 1]
						if fails := rules.judge_container(l, want_kind); fails != {} {
							factored_note_leaf_fails(h, fo, l, fails, at, root_k == .Object, tfl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
							if h.fatal != .None { return true }
							fo = factored_at(h, fo_idx)
							if !collect { break }
						}
					}
				}
			}
		}

		for fl in fm.leaves {
			if !charge_step_one(h) { return true }
			l := &h.plan.leaves[fl.leaf - 1]
			fails: rules.Failures
			if root_k == .Object || root_k == .Array {
				if check_container_leaves {
					fails += rules.judge_container(l, .Object if root_k == .Object else .Array)
				}
				lo, hi := l.min_items, l.max_items
				if root_k == .Object { lo, hi = l.min_members, l.max_members }
				if !counted && (lo > 0 || hi < max(u64)) {
					cnt_i, _, lerr := tape.length(tape.Reader{doc = doc}, node, h.scratch)
					if lerr != nil {
						h.fatal = .No_Memory
						return true
					}
					cnt, counted = u64(max(cnt_i, 0)), true
				}
				fails += rules.judge_count(cnt, lo, hi)
			}
			if fails != {} {
				fo.failed |= fl.parts
				if (fl.parts & ~fo.factor.no_emit_mask) != 0 {
					factored_note_leaf_fails(h, fo, l, fails, at, root_k == .Object, fl.sites, 0, cur_key, cur_owned, elem_idx, true, &rec_first)
					if h.fatal != .None { return true }
					fo = factored_at(h, fo_idx)
				}
			}
		}

		if check_container_leaves && can_doom_factored(h, fo.factor, fo.failed) { return true }

		for ch in fm.choices {
			if !charge_step_one(h) { return true }
			fo = factored_at(h, fo_idx)
			if judged(fo, ch.parts) { continue }
			loud := collect && (ch.parts & ~fo.factor.no_emit_mask) != 0
			guard: Choice_Sink_Guard
			mark, outer_kw_len: int
			if loud { guard, mark, outer_kw_len = choice_sink_enter(h, fo, fo_idx) }
			passed := subcheck_node(h, doc, node, ch.record, nil, fo.owner if loud else nil, quiet = !loud)
			if loud { choice_sink_leave(h, guard) }
			fo = factored_at(h, fo_idx)
			if !passed {
				fo.failed |= ch.parts
				if loud {
					if end := len(fo.choice_sink.entries); end > mark {
						factored_buf_err(h, fo, Factored_Err{
							kind = .Choice_Span,
							no_emit_mask = fo.factor.no_emit_mask,
							choice_from = mark,
							choice_to = end,
							base_kw_len = outer_kw_len,
							sites = ch.sites,
						})
					}
				}
			}
			if h.fatal != .None { return true }
		}
	}
	fo = factored_at(h, fo_idx)
	if fo.factor.has_schema_closings {
		if !eval_fork_closings(h, doc, node, fo_idx, fm, check_container_leaves, root_k, collect, at, cur_key, cur_owned, elem_idx) { return true }
		fo = factored_at(h, fo_idx)
	}
	return can_doom_factored(h, fo.factor, fo.failed)
}

@(private = "file", cold)
eval_fork_closings :: #force_no_inline proc(
	h: ^Checker,
	doc: ^tape.Document,
	node: tape.Node_Index,
	fo_idx: int,
	fm: ^Factor_Member,
	check_closing_leaves: bool,
	root_k: tape.Kind,
	collect: bool,
	at: u64,
	cur_key: string,
	cur_owned: bool,
	elem_idx: u64,
) -> bool {
	fo := factored_at(h, fo_idx)
	f := fo.factor
	fm_evals := fm.evals if fm != nil else u64(0)
	want_rec_err := collect || (h.sink == nil && !fo.saved_quiet && !h.first_recorded && h.choice_depth == 0 && h.subwalk_fn == nil && fo.doc == nil)
	for cl, ci in f.closings {
		if cl.is_false || (fm_evals & cl.always_eval) != 0 { continue }
		if !charge_step_one(h) { return false }
		fo = factored_at(h, fo_idx)
		if cl.leaf > 0 {
			if !check_closing_leaves { continue }
			l := &h.plan.leaves[cl.leaf - 1]
			if root_k == .Object || root_k == .Array {
				if fails := rules.judge_container(l, .Object if root_k == .Object else .Array); fails != {} {
					append_uneval_fail(h, fo, Uneval_Fail{
						closing_idx = u16(ci), evals = fm_evals, elem_idx = elem_idx, at = at,
						member_name = cur_key, leaf = cl.leaf, fails = fails,
					}, cur_owned)
					if h.fatal != .None { return false }
				}
			}
		} else if cl.record >= 0 {
			loud := cl.can_emit && want_rec_err
			guard: Choice_Sink_Guard
			mark, outer_kw_len: int
			if loud { guard, mark, outer_kw_len = choice_sink_enter(h, fo, fo_idx) }
			passed := subcheck_node(h, doc, node, cl.record, nil, fo.owner if loud else nil, quiet = !loud)
			if loud { choice_sink_leave(h, guard) }
			fo = factored_at(h, fo_idx)
			if !passed {
				end := len(fo.choice_sink.entries) if loud else 0
				record_uneval_choice_fail(h, fo, ci, fm_evals, elem_idx, cur_key, cur_owned, mark, end, outer_kw_len)
			}
			if h.fatal != .None { return false }
		}
	}
	return true
}

@(private)
capture_finish :: proc(h: ^Checker) -> bool {
	h.capture_depth -= 1
	h.direct = can_direct(h)
	defer if h.xml_active { xml_pop_ns(h) }
	c := h.pool.captures[h.capture_depth]
	doc, berr := build.builder_end(&c.builder, c.regs, 0, nil)
	saved_ext := doc.ext
	if h.xml_ext != nil && saved_ext == nil { doc.ext = h.xml_ext }
	adopted := false
	defer if !adopted {
		if saved_ext == nil && doc.ext == h.xml_ext { doc.ext = nil }
		tape.destroy(&doc)
	}
	c.active = false
	if berr != nil {
		_, is_ex := berr.(tape.Exceeded)
		h.fatal = .Exceeded if is_ex else .No_Memory
		return false
	}
	if c.for_arr_elem {
		ok: bool
		ok, adopted = factored_arr_finish_elem_capture(h, doc, h.nf - 1, c.factor_member)
		return ok
	}
	if c.for_factor { return !eval_factored_fork_node(h, &doc, 0, h.nf - 1, c.factor_member) }
	return eval_held_node(h, &doc, 0, c.owner, c.open_at)
}
