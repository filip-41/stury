// Explicit-stack document checking (`check_document`, `walk_document_node`), subchecks, and quiet verdict memo.
package check

import "base:runtime"
import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// ============================================================================
// Subcheck helpers & explicit-stack `walk_document_node`
// ============================================================================

@(private)
sub_checker_begin :: proc(
	h, sub: ^Checker,
	src: []u8,
	format: ^tape.Format,
	xml_ext: ^tape.Doc_Ext,
	sink: ^Sink,
	memo: ^hook.Expected_Memo,
	ctx: ^runtime.Context,
	quiet, no_factor: bool,
	owner, inst_owner: ^Record,
	extra_path: []tape.Step,
	nest_depth: int,
	at_bias: u64,
) {
	_ = checker_start(sub, h.plan, src, format, {dups = h.dups, arm_errors = h.arm_errors, budget = h.budget, scratch = h.scratch}, sink, memo, h.allocator, h.scratch, h.mem_budget, ctx)
	sub.xml_ext, sub.judge_dups, sub.in_doc_group = xml_ext, h.judge_dups, h.in_doc_group
	sub.steps_used, sub.nodes_seen = h.steps_used, h.nodes_seen
	sub.quiet, sub.no_factor = quiet, no_factor
	sub.buffering_choice, sub.choice_sink_fo = h.buffering_choice, -1
	sub.parent, sub.parent_owner, sub.parent_inst_owner, sub.parent_extra = h, owner, inst_owner, extra_path
	sub.nest_depth, sub.sub_level, sub.at_bias, sub.subwalk_fn, sub.verdicts, sub.repeat_probe = nest_depth, h.sub_level + 1, at_bias, h.subwalk_fn, h.verdicts, nil
}

@(private)
sub_checker_end :: proc(h, sub: ^Checker, copy_first: bool, propagate_reread: bool) {
	h.steps_used, h.nodes_seen = sub.steps_used, sub.nodes_seen
	if sub.fatal != .None && h.fatal == .None { h.fatal = sub.fatal }
	if propagate_reread {
		h.need_reread ||= sub.need_reread
		h.reread_runs ||= sub.reread_runs
	}
	if copy_first && sub.first_recorded && !h.first_recorded { copy_first_error(h, sub) }
	checker_cleanup(sub)
}

@(private)
subcheck_node :: proc(h: ^Checker, doc: ^tape.Document, node: tape.Node_Index, rec_idx: i32, extra_path: []tape.Step, owner: ^Record, quiet: bool) -> bool #no_bounds_check {
	tok := doc.nodes[node]
	if tok.kind <= .Plain && h.budget.nodes == 0 && doc.format == h.format {
		rec := &h.plan.records[rec_idx]
		if .Held in rec.flags && (quiet || h.quiet || h.sink == nil) {
			rec, _ = redirect_held(h.plan, rec, tok.kind, false)
		}
		if .Held not_in rec.flags && (.Has_Attrs not_in rec.fast_flags || !h.xml_active) {
			if rec.rule_set == 0 { return true }
			is_bin := doc.format != nil && .Binary in doc.format.caps
			if fast_scalar_ok(rec, tok, is_bin) { return true }
			same_src := doc.src == nil || (raw_data(doc.src) == raw_data(h.src) && len(doc.src) == len(h.src))
			if quiet || h.quiet {
				#partial switch tok.kind {
				case .String:
					if .String not_in rec.leaf_kinds {
						if !h.is_xml || rec.leaf_kinds & {.Integer, .Number, .Bool} == {} { return false }
					}
				case .Number:      if .Number not_in rec.leaf_kinds && .Integer not_in rec.leaf_kinds { return false }
				case .True, .False: if .Bool not_in rec.leaf_kinds { return false }
				case .Null:        if .Null not_in rec.leaf_kinds { return false }
				}
				if same_src { return scalar_passes_leaf(h, &h.plan.leaves[rec.rule_set - 1], tok) }
			} else if same_src {
				if scalar_passes_leaf(h, &h.plan.leaves[rec.rule_set - 1], tok) { return true }
				if h.fatal != .None { return false }
			}
		}
	}
	return subcheck_node_slow(h, doc, node, rec_idx, extra_path, owner, quiet)
}

@(private = "file")
subcheck_node_slow :: #force_no_inline proc(h: ^Checker, doc: ^tape.Document, node: tape.Node_Index, rec_idx: i32, extra_path: []tape.Step, owner: ^Record, quiet: bool) -> bool #no_bounds_check {
	if depth_exceeded(h, h.sub_level >= MAX_SUB_LEVEL) { return false }

	sub_quiet := quiet || h.quiet
	table, key := verdict_key(h, doc, node, rec_idx, sub_quiet)
	idx := (key[0] ~ key[1] * 0x9E37_79B9_7F4A_7C15) * 0x9E37_79B9_7F4A_7C15 >> (64 - VERDICT_SLOT_BITS)
	slot := &table.slots[idx] if table != nil else nil
	if slot != nil && table.held[idx >> 6] & (1 << (idx & 63)) != 0 && slot[0] == key[0] && slot[1] &~ VERDICT_PASSED == key[1] {
		return slot[1] & VERDICT_PASSED != 0
	}
	sub: Checker = ---
	ctx := context
	sub_checker_begin(h, &sub, doc.src, doc.format, doc.ext, h.sink if (h.sink != nil && !sub_quiet) else nil, h.expected, &ctx, sub_quiet, h.no_factor, owner, nil, extra_path, h.sp + h.nest_depth + 1, h.at_bias)
	defer sub_checker_end(h, &sub, !sub_quiet, true)
	ok := walk_document_node(&sub, doc, node, &h.plan.records[rec_idx])
	if slot != nil && sub.fatal == .None && !sub.need_reread && !sub.reread_runs {
		slot^ = {key[0], key[1] | (VERDICT_PASSED if ok else 0)}
		table.held[idx >> 6] |= 1 << (idx & 63)
	}
	return ok
}

// The last quiet verdicts of records judged on values of the checked input, for one check, one per slot. A held value
// inside an arm is judged again under every arm that reaches it, in a document captured or replayed again for each, and
// a quiet verdict depends on neither the arm nor the path. A value is known by the address of its first input byte, its
// kind and its node count: two values that start at the same byte differ in node count, as one holds the other. The
// table is taken from scratch at its first use, and only `held`, which marks the slots in use, is zeroed. Only without
// a budget, as a remembered verdict charges no steps or nodes and the table takes memory.
@(private)
Verdict_Memo :: struct {
	input: []u8,
	table: ^Verdict_Table,
}

@(private)
Verdict_Table :: struct {
	held:  [(1 << VERDICT_SLOT_BITS) / 64]u64,
	slots: [1 << VERDICT_SLOT_BITS][2]u64,
}

@(private)
VERDICT_SLOT_BITS :: 10

// Set in a slot's second word, above the record index.
@(private)
VERDICT_PASSED :: u64(1) << 63

@(private = "file")
verdict_key :: proc(h: ^Checker, doc: ^tape.Document, node: tape.Node_Index, rec_idx: i32, quiet: bool) -> (table: ^Verdict_Table, key: [2]u64) {
	memo := h.verdicts
	if memo == nil || !quiet || doc.ext != nil || h.judge_dups || h.in_doc_group || h.dups == .Group { return nil, {} }
	n := doc.nodes[node]
	at := uintptr(raw_data(doc.src)) + uintptr(n.lo)
	if at < uintptr(raw_data(memo.input)) || at >= uintptr(raw_data(memo.input)) + uintptr(len(memo.input)) { return nil, {} }
	if memo.table == nil {
		context = h.ctx^
		raw, err := runtime.mem_alloc_non_zeroed(size_of(Verdict_Table), align_of(Verdict_Table), h.scratch)
		if err != nil {
			memo.input = nil
			return nil, {}
		}
		memo.table = (^Verdict_Table)(raw_data(raw))
		memo.table.held = {}
	}
	return memo.table, {u64(at) << 8 | u64(n.kind), u64(u32(rec_idx)) << 32 | u64(n.n)}
}

@(private)
verdict_memo_start :: proc(h: ^Checker, memo: ^Verdict_Memo, budget: tape.Budget) {
	if !h.xml_active && budget.steps == 0 && budget.nodes == 0 && budget.memory == 0 && budget.depth == 0 { h.verdicts = memo }
}

@(private)
verdict_memo_end :: proc(memo: ^Verdict_Memo, scratch: runtime.Allocator) {
	if memo.table != nil { free(memo.table, scratch) }
}

@(private)
subcheck_key_string :: proc(h: ^Checker, key_str: string, doc: ^tape.Document, rec_idx: i32, owner: ^Record, quiet: bool) -> bool {
	key_bytes := transmute([]u8)key_str
	nodes := [1]tape.Node{{lo = 0, n = u32(len(key_bytes)), kind = .String, role = .Value}}
	synth := tape.Document{src = key_bytes, nodes = nodes[:], format = doc.format}
	return subcheck_node(h, &synth, 0, rec_idx, nil, owner, quiet)
}

@(private)
walk_document_node :: proc(h: ^Checker, doc: ^tape.Document, root_node: tape.Node_Index, root_rec: ^Record) -> bool {
	if h.xml_active {
		return walk_document_node_xml(h, doc, root_node, root_rec)
	}
	return walk_document_node_impl(false, h, doc, root_node, root_rec)
}

@(private = "file", cold)
walk_document_node_xml :: #force_no_inline proc(h: ^Checker, doc: ^tape.Document, root_node: tape.Node_Index, root_rec: ^Record) -> bool {
	return walk_document_node_impl(true, h, doc, root_node, root_rec)
}

@(private = "file")
walk_document_node_impl :: #force_inline proc($XML: bool, h: ^Checker, doc: ^tape.Document, root_node: tape.Node_Index, root_rec: ^Record) -> bool {
	Group_Bucket :: struct {
		kt:   tape.Token,
		vals: []tape.Node_Index,
	}
	Doc_Frame :: struct {
		doc:                ^tape.Document,
		owns_doc:           bool,
		node:               tape.Node_Index,
		is_object:          bool,
		iter:               tape.Children,
		open_factored:      bool,
		factored_is_choice: bool,
		factored_rec:       ^Record,
		grouped:            []Group_Bucket,
		grouped_pos:        int,
	}

	free_grouped :: proc(h: ^Checker, buckets: []Group_Bucket) {
		for gb in buckets {
			delete(gb.vals, h.scratch)
		}
		delete(buckets, h.scratch)
	}
	free_synthetic_doc :: proc(h: ^Checker, sdoc: ^tape.Document) {
		if sdoc == nil { return }
		delete(sdoc.nodes, h.scratch)
		delete(sdoc.facts, h.scratch)
		delete(sdoc.counts, h.scratch)
		free(sdoc, h.scratch)
	}
	build_synthetic_array_doc :: proc(h: ^Checker, src_doc: ^tape.Document, vals: []tape.Node_Index) -> (res: ^tape.Document, ok: bool) {
		total := 1
		for v in vals {
			vn := src_doc.nodes[v]
			total += int(vn.n) if (vn.kind == .Object || vn.kind == .Array) else 1
		}
		nodes, nerr := make([]tape.Node, total, h.scratch)
		sdoc, derr := new(tape.Document, h.scratch)
		counts := make([dynamic]tape.Child_Count, h.scratch)
		facts := make([dynamic]tape.Fact, h.scratch)
		defer if !ok {
			delete(facts)
			delete(counts)
			delete(nodes, h.scratch)
			free(sdoc, h.scratch)
		}
		if nerr != nil || derr != nil {
			h.fatal = .No_Memory
			return nil, false
		}
		sp := u16(len(vals))
		if len(vals) >= int(tape.MAX_CHILDREN) {
			sp = tape.MAX_CHILDREN
			if _, cerr := append(&counts, tape.Child_Count{node = 0, count = u32(len(vals))}); cerr != nil {
				h.fatal = .No_Memory
				return nil, false
			}
		}
		nodes[0] = {lo = src_doc.nodes[vals[0]].lo if len(vals) > 0 else 0, n = u32(total), kind = .Array, role = .Value, spelling = sp}
		present: tape.Facts
		pos := 1
		for v in vals {
			vn := src_doc.nodes[v]
			sz := int(vn.n) if (vn.kind == .Object || vn.kind == .Array) else 1
			copy(nodes[pos:][:sz], src_doc.nodes[v:][:sz])
			v_end := v + tape.Node_Index(sz)
			if len(src_doc.facts) > 0 {
				lo, hi := 0, len(src_doc.facts)
				for lo < hi {
					mid := (lo + hi) / 2
					if src_doc.facts[mid].node < v { lo = mid + 1 } else { hi = mid }
				}
				for fi := lo; fi < len(src_doc.facts) && src_doc.facts[fi].node < v_end; fi += 1 {
					f := src_doc.facts[fi]
					f.node = tape.Node_Index(pos) + (f.node - v)
					present += {f.kind}
					if _, ferr := append(&facts, f); ferr != nil {
						h.fatal = .No_Memory
						return nil, false
					}
				}
			}
			for cc in src_doc.counts {
				if cc.node >= v && cc.node < v_end {
					if _, cerr := append(&counts, tape.Child_Count{node = tape.Node_Index(pos) + (cc.node - v), count = cc.count}); cerr != nil {
						h.fatal = .No_Memory
						return nil, false
					}
				}
			}
			pos += sz
		}
		sdoc^ = {src = src_doc.src, nodes = nodes, facts = facts[:], counts = counts[:], format = src_doc.format, ext = src_doc.ext, present = present}
		return sdoc, true
	}

	build_group_buckets :: proc(h: ^Checker, r: tape.Reader, cur_doc: ^tape.Document, it: ^tape.Children) -> (out: []Group_Bucket, ok: bool) {
		Slot :: struct {
			kt:   tape.Token,
			vals: [dynamic]tape.Node_Index,
		}
		slots := make([dynamic]Slot, h.scratch)
		owned_names := make([dynamic]string, h.scratch)
		index := make(map[string]int, 8, h.scratch)
		defer {
			if !ok {
				for &sl in slots {
					delete(sl.vals)
				}
			}
			for nm in owned_names {
				delete(nm, h.scratch)
			}
			delete(owned_names)
			delete(index)
			delete(slots)
		}
		for {
			kn, vn, cp := tape.next_child(r, it, .Group)
			if cp != .Found { break }
			kt := tape.cell_key(r, it^) if (kn == tape.NO_NODE && it.keys_n != 0) else cur_doc.nodes[kn]
			ks, kown, kok := doc_token_text(cur_doc, kt, h.scratch)
			if !kok {
				h.fatal = .No_Memory
				return nil, false
			}
			if kown {
				if _, aerr := append(&owned_names, ks); aerr != nil {
					delete(ks, h.scratch)
					h.fatal = .No_Memory
					return nil, false
				}
			}
			group_key := ks
			when XML {
				if h.is_xml && len(h.plan.target_ns) > 0 {
					if colon := strings.index_byte(ks, ':'); colon > 0 {
						if uri, p := tape.namespace(cur_doc, vn); p == .Found && uri == h.plan.target_ns {
							group_key = ks[colon + 1:]
						}
					}
				}
				if xml_cm_has_at(h, h.sp) {
					rep := xml_cm_doc_array_count(cur_doc, vn) if cur_doc.nodes[vn].kind == .Array else 1
					if rep > 0 && xml_cm_step(h, h.sp, group_key, kt.lo, is_doc_raw = true, repeats = rep) {
						return nil, false
					}
				}
			}
			if si, exists := index[group_key]; exists {
				if _, aerr := append(&slots[si].vals, vn); aerr != nil {
					h.fatal = .No_Memory
					return nil, false
				}
			} else {
				vl, verr := make([dynamic]tape.Node_Index, 0, 1, h.scratch)
				_, a1 := append(&vl, vn)
				a2: runtime.Allocator_Error
				if verr == nil && a1 == nil { _, a2 = append(&slots, Slot{kt = kt, vals = vl}) }
				if verr != nil || a1 != nil || a2 != nil {
					delete(vl)
					h.fatal = .No_Memory
					return nil, false
				}
				if _, merr := map_insert(&index, group_key, len(slots) - 1); merr != nil {
					h.fatal = .No_Memory
					return nil, false
				}
			}
		}
		when XML {
			xml_cm_mark_doc_checked(h, h.sp)
		}
		oerr: runtime.Allocator_Error
		out, oerr = make([]Group_Bucket, len(slots), h.scratch)
		if oerr != nil {
			h.fatal = .No_Memory
			return nil, false
		}
		for sl, i in slots {
			out[i] = {kt = sl.kt, vals = sl.vals[:]}
		}
		return out, true
	}

	saved_in_doc_group, saved_on_doc := h.in_doc_group, h.on_doc
	if h.dups == .Group { h.in_doc_group = true }
	h.on_doc = true
	defer h.in_doc_group, h.on_doc = saved_in_doc_group, saved_on_doc

	stack_buf: [16]Doc_Frame = ---
	stack_slice := stack_buf[:]
	stack_heap := false
	stack_n := 0
	defer {
		for i in 0 ..< stack_n {
			if len(stack_slice[i].grouped) > 0 { free_grouped(h, stack_slice[i].grouped) }
			tape.destroy_children(&stack_slice[i].iter)
			if stack_slice[i].owns_doc { free_synthetic_doc(h, stack_slice[i].doc) }
		}
		if stack_heap { delete(stack_slice, h.scratch) }
	}

	open_doc_container :: proc(h: ^Checker, r: tape.Reader, cur_doc: ^tape.Document, node: tape.Node_Index, is_object: bool, pre_nf, pre_sp: int, sl: ^[]Doc_Frame, is_heap: ^bool, sn: ^int, owns_doc: bool) -> (stopped: bool, adopted: bool) {
		it, p, cerr := tape.children(r, node, h.scratch, h.dups)
		if cerr != nil {
			h.fatal = .No_Memory
			return true, false
		}
		if p != .Found {
			tape.destroy_children(&it)
			h.fatal = .Unsupported
			return true, false
		}
		opened_fac := h.nf > pre_nf && h.sp > pre_sp && .Is_Factored in h.frames[h.sp - 1].flags
		fac_rec: ^Record
		fac_is_choice := false
		if opened_fac {
			opened_fr := &h.frames[h.sp - 1]
			fac_rec, fac_is_choice = opened_fr.owner, .Is_Choice in opened_fr.flags
			opened_fo := factored_at(h, h.nf - 1)
			opened_fo.doc, opened_fo.doc_node = cur_doc, node
		}
		grouped: []Group_Bucket
		if is_object && h.dups == .Group {
			gok: bool
			grouped, gok = build_group_buckets(h, r, cur_doc, &it)
			if !gok {
				tape.destroy_children(&it)
				return true, false
			}
		}
		if sn^ == len(sl^) {
			grown, err := make([]Doc_Frame, max(32, len(sl^) * 2), h.scratch)
			if err != nil {
				if len(grouped) > 0 { free_grouped(h, grouped) }
				tape.destroy_children(&it)
				h.fatal = .No_Memory
				return true, false
			}
			copy(grown, sl^[:sn^])
			if is_heap^ { delete(sl^, h.scratch) }
			sl^, is_heap^ = grown, true
		}
		sl^[sn^] = {doc = cur_doc, owns_doc = owns_doc, node = node, is_object = is_object, iter = it, open_factored = opened_fac, factored_is_choice = fac_is_choice, factored_rec = fac_rec, grouped = grouped}
		sn^ += 1
		return false, owns_doc
	}

	r := tape.Reader{doc = doc}
	regs := hook.Regs{b = u64(uintptr(&h.plan.solo[2 * int(root_rec.meta) + 1]))}

	start_node :: proc(h: ^Checker, r: tape.Reader, cur_doc: ^tape.Document, node: tape.Node_Index, regs: ^hook.Regs, sl: ^[]Doc_Frame, is_heap: ^bool, sn: ^int, owns_doc := false) -> (stopped: bool, adopted: bool) #no_bounds_check {
		n := cur_doc.nodes[node]
		tok := tape.Token{lo = n.lo, n = n.n, kind = n.kind, role = .Value, spelling = n.spelling}
		when XML {
			if !xml_load_doc_node_facts(h, cur_doc, node) { return true, false }
		}
		if n.kind == .Object || n.kind == .Array {
			tok.n = 0
			if h.capture_depth == 0 {
				if h.sp > 0 && .Is_Factored in h.frames[h.sp - 1].flags {
					fo_idx := h.nf - 1
					fo := factored_at(h, fo_idx)
					when XML {
						if !xml_check_pending_ns(h, n.lo) {
							xml_clear_pending_attrs(h)
							xml_pop_ns(h)
							fo.failed = fo.factor.all_parts
							fail_doomed_factored(h, fo)
							return true, false
						}
					}
					choice_rec: ^Record
					use_fork, for_elem, skip, doomed: bool
					if fo.factor.arr != nil {
						h.frames[h.sp - 1].count += 1
						choice_rec, use_fork, for_elem, skip, doomed = factored_arr_container(h, fo, tok)
					} else {
						choice_rec, use_fork, skip, doomed = factored_container(h, fo, tok)
					}
					if h.fatal != .None {
						when XML { xml_clear_pending_attrs(h); xml_pop_ns(h) }
						return true, false
					}
					if doomed {
						when XML { xml_clear_pending_attrs(h); xml_pop_ns(h) }
						fail_doomed_factored(h, fo)
						return true, false
					}
					if skip {
						when XML { xml_clear_pending_attrs(h); xml_pop_ns(h) }
						return false, false
					}
					if for_elem {
						when XML { xml_clear_pending_attrs(h) }
						ok_el, _ := factored_arr_eval_elem_node(h, {}, cur_doc, node, fo_idx, fo.active_member, fo.seen_count - 1)
						when XML { xml_pop_ns(h) }
						if h.fatal != .None { return true, false }
						if !ok_el {
							fail_doomed_factored(h, factored_at(h, fo_idx))
							return true, false
						}
						return false, false
					}
					if use_fork {
						when XML { xml_clear_pending_attrs(h) }
						doomed_fork := eval_factored_fork_node(h, cur_doc, node, fo_idx, fo.active_member)
						when XML { xml_pop_ns(h) }
						if doomed_fork {
							if h.fatal == .None { fail_doomed_factored(h, factored_at(h, fo_idx)) }
							return true, false
						}
						return false, false
					}
					cr := choice_rec
					if .Held in cr.flags && !fo.collect_errors {
						cr, _ = redirect_held(h.plan, cr, n.kind, false)
					}
					if .Held in cr.flags && !(factor_for_token(&h.plan.uses[cr.meta], n.kind) != nil && !h.no_factor && !h.judge_dups) {
						when XML { xml_clear_pending_attrs(h) }
						guard := Choice_Sink_Guard{h.sink, h.quiet, h.buffering_choice, h.choice_sink_fo}
						if fo.collect_errors || need_closing_choice_sink(h, fo) {
							choice_sink_enter_open(h, fo, fo_idx)
						} else {
							h.quiet = true
						}
						passed := eval_held_node(h, cur_doc, node, cr, n.lo)
						choice_sink_leave(h, guard)
						when XML { xml_pop_ns(h) }
						if h.fatal != .None { return true, false }
						fo = factored_at(h, fo_idx)
						if fo.active_member != nil && len(fo.active_member.leaves) > 0 {
							cnt_i, _, lerr := tape.length(r, node, h.scratch)
							if lerr != nil {
								h.fatal = .No_Memory
								return true, false
							}
							finish_choice_leaf_counts(h, fo, n.kind == .Object, u64(max(cnt_i, 0)), n.lo)
							if h.fatal != .None { return true, false }
						}
						return settle_choice(h, fo, !passed), false
					}
					count_keys := fm_has_count_leaves(h.plan, fo.active_member, n.kind == .Object)
					if fo.collect_errors || need_closing_choice_sink(h, fo) { choice_sink_enter_open(h, fo, fo_idx) }
					pre_nf, pre_sp := h.nf, h.sp
					act: hook.Action
					when XML {
						regs^, act = open_container_xml(h, regs^, tok, cr, is_choice = true, count_keys = count_keys)
					} else {
						regs^, act = open_container(h, regs^, tok, cr, is_choice = true, count_keys = count_keys)
					}
					if act == .Stop || h.fatal != .None { return true, false }
					if act == .Skip || act == .Rest {
						if act == .Skip { h.skip_end = false }
						return false, false
					}
					return open_doc_container(h, r, cur_doc, node, n.kind == .Object, pre_nf, pre_sp, sl, is_heap, sn, owns_doc)
				}

				rec := (^Record)(uintptr(regs.b) - size_of(Record))
				eff := rec
				if .Held in eff.flags && (h.sink == nil || h.quiet) {
					eff, _ = redirect_held(h.plan, eff, n.kind, true)
				}
				if .Held in eff.flags && !(factor_for_token(&h.plan.uses[eff.meta], n.kind) != nil && !h.no_factor && !h.judge_dups) {
					when XML {
						if !xml_check_pending_ns(h, n.lo) {
							h.failed = true
							xml_clear_pending_attrs(h)
							xml_pop_ns(h)
							if h.fatal != .None || can_stop_early(h) { return true, false }
						}
						xml_clear_pending_attrs(h)
					}
					if h.budget.nodes > 0 {
						h.nodes_seen += 1
						if h.nodes_seen > u64(h.budget.nodes) {
							when XML { xml_pop_ns(h) }
							h.fatal = .Exceeded
							return true, false
						}
					}
					if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
					when XML {
						held_ok := eval_held_node(h, cur_doc, node, rec, n.lo)
						xml_pop_ns(h)
						if !held_ok {
							h.failed = true
							if can_stop_early(h) { return true, false }
						}
					} else {
						if !eval_held_node(h, cur_doc, node, rec, n.lo) {
							h.failed = true
							if can_stop_early(h) { return true, false }
						}
					}
					if h.fatal != .None { return true, false }
					regs^ = after_value(h, regs^)
					return false, false
				}
			}
		} else if h.direct && h.nf == 0 {
			rec := (^Record)(uintptr(regs.b) - size_of(Record))
			if .Held not_in rec.flags && fast_scalar_ok(rec, tok, h.is_binary) {
				if h.sp > 0 && .Is_Object not_in h.frames[h.sp - 1].flags { h.frames[h.sp - 1].count += 1 }
				regs^ = after_value(h, regs^)
				return false, false
			}
		}
		pre_nf, pre_sp := h.nf, h.sp
		act: hook.Action
		when XML {
			regs^, act = checker_step_xml(h, regs^, tok)
		} else {
			regs^, act = checker_step_plain(h, regs^, tok)
		}
		if act == .Stop || h.fatal != .None { return true, false }
		if act == .Skip || act == .Rest {
			if act == .Skip && (n.kind == .Object || n.kind == .Array) {
				when XML {
					regs^, _ = checker_step_xml(h, regs^, {lo = n.lo, kind = .End, role = .Value})
				} else {
					regs^, _ = checker_step_plain(h, regs^, {lo = n.lo, kind = .End, role = .Value})
				}
			}
			return false, false
		}
		if n.kind == .Object || n.kind == .Array {
			return open_doc_container(h, r, cur_doc, node, n.kind == .Object, pre_nf, pre_sp, sl, is_heap, sn, owns_doc)
		}
		return false, false
	}

	if stopped, _ := start_node(h, r, doc, root_node, &regs, &stack_slice, &stack_heap, &stack_n); stopped {
		return !h.failed && h.fatal == .None && !h.need_reread
	}

	for stack_n > 0 {
		top := &stack_slice[stack_n - 1]
		cur_doc := top.doc
		cur_r := tape.Reader{doc = cur_doc}
		if top.is_object {
			if len(top.grouped) > 0 || h.dups == .Group {
				if top.grouped_pos < len(top.grouped) {
					gb := top.grouped[top.grouped_pos]
					top.grouped_pos += 1
					act: hook.Action
					when XML {
						regs, act = checker_step_xml(h, regs, {lo = gb.kt.lo, n = gb.kt.n, kind = gb.kt.kind, role = .Key, spelling = gb.kt.spelling})
					} else {
						regs, act = checker_step_plain(h, regs, {lo = gb.kt.lo, n = gb.kt.n, kind = gb.kt.kind, role = .Key, spelling = gb.kt.spelling})
					}
					if act == .Stop || h.fatal != .None { return false }
					if act == .Skip { continue }
					as_array := len(gb.vals) >= 2
					if !as_array && len(gb.vals) == 1 {
						if h.sp > 0 && .Is_Factored in h.frames[h.sp - 1].flags {
							as_array = fm_collects_markup(h, factored_at(h, h.nf - 1).active_member)
						} else if regs.b != 0 && regs.b != u64(uintptr(&DEAD_RECORD)) {
							as_array = collects_markup_any(h, (^Record)(uintptr(regs.b) - size_of(Record)))
						}
					}
					if as_array {
						when XML {
							if !xml_check_doc_group_ns(h, cur_doc, gb.vals, gb.kt.lo) {
								h.failed = true
								if h.fatal != .None || can_stop_early(h) { return false }
							}
						}
						synth, sok := build_synthetic_array_doc(h, cur_doc, gb.vals)
						if !sok { return false }
						stopped, adopted := start_node(h, tape.Reader{doc = synth}, synth, 0, &regs, &stack_slice, &stack_heap, &stack_n, owns_doc = true)
						if !adopted { free_synthetic_doc(h, synth) }
						if stopped { return false }
					} else if len(gb.vals) == 1 {
						if stopped, _ := start_node(h, cur_r, cur_doc, gb.vals[0], &regs, &stack_slice, &stack_heap, &stack_n); stopped {
							return false
						}
					}
					continue
				}
			} else if kn, vn, cp := tape.next_child(cur_r, &top.iter, h.dups); cp == .Found {
				kt := tape.cell_key(cur_r, top.iter) if (kn == tape.NO_NODE && top.iter.keys_n != 0) else cur_doc.nodes[kn]
				act: hook.Action
				when XML {
					regs, act = checker_step_xml(h, regs, {lo = kt.lo, n = kt.n, kind = kt.kind, role = .Key, spelling = kt.spelling})
				} else {
					regs, act = checker_step_plain(h, regs, {lo = kt.lo, n = kt.n, kind = kt.kind, role = .Key, spelling = kt.spelling})
				}
				if act == .Stop || h.fatal != .None { return false }
				when XML {
					if cur_doc.nodes[vn].kind == .Array && xml_cm_has_at(h, h.sp) {
						if xml_cm_step_doc_array_rest(h, cur_doc, kt, vn) { return false }
					}
				}
				if act == .Skip { continue }
				if stopped, _ := start_node(h, cur_r, cur_doc, vn, &regs, &stack_slice, &stack_heap, &stack_n); stopped {
					return false
				}
				continue
			}
		} else if _, ch, cp := tape.next_child(cur_r, &top.iter); cp == .Found {
			if stopped, _ := start_node(h, cur_r, cur_doc, ch, &regs, &stack_slice, &stack_heap, &stack_n); stopped {
				return false
			}
			continue
		}
		stack_n -= 1
		closed := stack_slice[stack_n]
		if len(closed.grouped) > 0 { free_grouped(h, closed.grouped) }
		tape.destroy_children(&closed.iter)
		saved_parent_b := h.frames[h.sp - 1].parent_b if h.sp > 0 else regs.b
		act: hook.Action
		when XML {
			regs, act = checker_step_xml(h, regs, {lo = closed.doc.nodes[closed.node].lo, kind = .End, role = .Value})
		} else {
			regs, act = checker_step_plain(h, regs, {lo = closed.doc.nodes[closed.node].lo, kind = .End, role = .Value})
		}
		if h.reread_runs && closed.open_factored && closed.factored_rec != nil {
			h.reread_runs, h.need_reread = false, false
			saved_nf := h.no_factor
			h.no_factor = true
			err_rec, _ := resolve_err_owner(h, closed.factored_rec, saved_parent_b, closed.factored_is_choice)
			ok := eval_held_node(h, closed.doc, closed.node, err_rec, closed.doc.nodes[closed.node].lo)
			h.no_factor = saved_nf
			if closed.owns_doc { free_synthetic_doc(h, closed.doc) }
			if h.fatal != .None { return false }
			if !ok { h.failed = true }
			regs = after_value(h, {regs.a, saved_parent_b, regs.c})
			continue
		}
		if closed.owns_doc { free_synthetic_doc(h, closed.doc) }
		if act == .Stop || h.fatal != .None { return false }
	}
	return !h.failed && h.fatal == .None && !h.need_reread
}

// ============================================================================
// Public `check_document`, `check_document_node`, and `check_stream`
// ============================================================================

@(require_results)
check_document :: proc(doc: ^tape.Document, plan: ^Plan, opts := Options{}, sink: ^Sink = nil, allocator := context.allocator) -> Result {
	return check_document_node(doc, tape.ROOT, plan, opts, sink, allocator)
}

@(require_results)
check_document_node :: proc(doc: ^tape.Document, node: tape.Node_Index, plan: ^Plan, opts := Options{}, sink: ^Sink = nil, allocator := context.allocator) -> Result {
	if doc == nil || plan == nil || len(plan.records) == 0 {
		return {valid = false, err = {kind = .Bad_Option, keyword = "plan"}}
	}
	if doc.partial != nil {
		return {valid = false, err = {kind = .Unsupported, keyword = "partial"}}
	}
	if len(doc.nodes) == 0 || node == tape.NO_NODE || u64(node) >= u64(len(doc.nodes)) {
		return {valid = false, err = {kind = .Walk}}
	}

	t_opts := tape.Options{budget = opts.budget, scratch = opts.scratch}
	rb: hook.Read_Budget
	local_mb: hook.Memory_Budget
	scratch: runtime.Allocator
	mem_b: ^hook.Memory_Budget
	if opts.budget.memory > 0 {
		out_alloc := hook.read_budget(untracked_ptr(&rb), t_opts, allocator)
		scratch = hook.scratch(t_opts, out_alloc, untracked_ptr(&local_mb))
		mem_b = untracked_ptr(&rb.main)
	} else {
		scratch = opts.scratch if opts.scratch.procedure != nil else allocator
	}

	h: Checker = ---
	memo: hook.Expected_Memo = ---
	ctx := context
	_ = checker_start(&h, plan, doc.src, doc.format, opts, sink, &memo, allocator, scratch, mem_b, &ctx)
	h.xml_ext = doc.ext
	verdicts := Verdict_Memo{input = doc.src}
	defer verdict_memo_end(&verdicts, scratch)
	verdict_memo_start(&h, &verdicts, opts.budget)
	from := len(sink.entries) if sink != nil else 0
	defer checker_cleanup(&h)

	ok := walk_document_node(&h, doc, node, &plan.records[0])
	if !ok && h.need_reread && !h.reread_runs && h.fatal == .None {
		sink_restore(sink, from)
		checker_cleanup(&h)
		_ = checker_start(&h, plan, doc.src, doc.format, opts, sink, &memo, allocator, scratch, mem_b, &ctx)
		h.xml_ext, h.no_factor, h.judge_dups = doc.ext, true, true
		verdict_memo_start(&h, &verdicts, opts.budget)
		ok = walk_document_node(&h, doc, node, &plan.records[0])
	}
	if sink != nil { order_entries(sink, from) }
	return finish_result(&h, nil, is_mem_refused(opts.budget.memory, &rb), allocator)
}

