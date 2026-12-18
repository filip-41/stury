package engine

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// `.Conditional_Whole`: scans only predicate demand first, building and emitting the whole
// record or document only when the predicate matches.
@(private)
exec_conditional_whole :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options) -> Exec_Result {
	cw := &plan.hints.conditional if plan != nil else nil
	can_dsv_num := cw != nil && cw.num_pred.active && .Tabular_Header in dec.entry.caps && dec.framing == .Lines && opts.coalesce_emit && (opts.direct_tabular_cond || opts.fast_json != .None)
	if cw == nil || !cw.active || (!query.conditional_has_fast_pred(cw) && opts.pred_eval == nil && !can_dsv_num) || dec.keep_origins || dups_needs_build(dec.entry, opts.read.dups) {
		fb := opts^
		fb.fast_json = .None
		return exec_whole(dec, src, &fb) if dec.framing == .Single else exec_records(plan, dec, src, &fb, dec.parallel)
	}
	dem, dem_owned, derr := prepare_demand(&cw.pred_demand, keep_facts = false, alloc = opts.allocator)
	if derr != nil {
		return {err = .No_Memory, read_err = derr}
	}
	defer if dem_owned {
		tape.destroy_demand(&dem)
	}

	pred_heap: query.Heap
	pred_heap_ready := false
	defer if pred_heap_ready {
		query.heap_destroy(&pred_heap)
	}

	tf, framed := to_tape_framing(dec.framing)
	track_stats := opts.stats != nil
	if !framed {
		t_parse := stats_tick_now() if track_stats else {}
		pdoc, serr := scan(src, &dem, dec.spec, {}, build_tape_opts(opts, allow_parallel = false), opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if serr != nil {
			return {err = tape_err_kind(serr), read_err = serr}
		}
		if track_stats {
			stats_add_nodes(opts.stats, u64(len(pdoc.nodes)))
		}
		meta := Record_Meta{file_index = opts.file_index, file_path = opts.file_path, lo = 0, hi = u64(len(src)), raw_bytes = src}
		t_eval := stats_tick_now() if track_stats else {}
		saw_str_num := false
		matched, wrong, perr := eval_predicate_doc(&pdoc, cw, meta, opts, &pred_heap, &pred_heap_ready, &saw_str_num)
		if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval)
		}
		tape.destroy(&pdoc)
		if wrong || perr == .Tainted {
			if perr == .Tainted && !opts.rerun_whole_on_taint && !dec.rerun_safe {
				return {err = .Tainted, tainted = true, saw_str_num_cmp = saw_str_num}
			}
			if opts.eval == nil {
				return {err = .Failed, saw_str_num_cmp = saw_str_num}
			}
			stats_set_fallback(opts.stats, "partial_scan_tainted" if perr == .Tainted else "predicate_type_mismatch")
			notify_worker_fallback(opts, opts.file_index, 0)
			fb := opts^
			fb.fast_json = .None
			wres := exec_whole(dec, src, &fb)
			wres.reran_whole ||= perr == .Tainted
			wres.saw_str_num_cmp ||= saw_str_num
			return wres
		}
		if perr != .None {
			return {err = perr, saw_str_num_cmp = saw_str_num}
		}
		if !matched {
			stats_add_records(opts.stats, 1, 0, 1)
			return {saw_str_num_cmp = saw_str_num}
		}
		wres := exec_whole(dec, src, opts)
		wres.saw_str_num_cmp ||= saw_str_num
		return wres
	}

	ro := build_tape_opts(opts, allow_parallel = opts.runner != nil && opts.runner.threads > 0)
	res: Exec_Result
	cur_start := u64(0)
	if .Tabular_Header in dec.entry.caps && tf == .Lines && ro.pieces == nil {
		if cres, tail_pos, handled := exec_dsv_conditional_parallel(dec, src, ro, cw, opts); handled {
			if opts.stats != nil {
				matched := min(cres.emitted, cres.records)
				stats_add_records(opts.stats, cres.records, matched, cres.records - matched)
			}
			if tail_pos == 0 {
				return cres
			}
			stats_set_fallback(opts.stats, "dsv_quote_tail_fallback")
			res = cres
			cur_start = tail_pos
		}
	}
	if cur_start == 0 && dec.parallel && ro.runner != nil && ro.runner.threads > 0 && ro.pieces == nil && (tf == .Lines || tf == .Seq) {
		if cres, handled := exec_json_conditional_parallel(plan, dec, src, tf, ro, &dem, cw, opts); handled {
			if opts.stats != nil {
				matched := min(cres.emitted, cres.records)
				stats_add_records(opts.stats, cres.records, matched, cres.records - matched)
			}
			return cres
		}
	}
	// The fallback loop below evaluates 256-record batches serially; keep `ro.runner` off so bounded
	// record scans do not pay thread-pool barriers per batch.
	ro.runner = nil
	recs, open_err_res, open_ok := open_framed_records(src, dec.spec, tf, ro, nil, opts)
	if !open_ok {
		merge_result(&res, open_err_res)
		return res
	}
	defer tape.destroy_records(recs)

	dsv_header_end := dsv_header_end_of(dec, ro, recs)
	if cur_start > recs.pos {
		recs.pos, recs.at = cur_start, .Open
	}
	dsv_reb: Dsv_Row_Rebuilder
	defer dsv_row_rebuilder_destroy(&dsv_reb)

	out_recs: [RECORD_BATCH_SIZE]tape.Record
	docs: [RECORD_BATCH_SIZE]tape.Document
	tot_nodes, tot_scanned, tot_matched, tot_pruned: u64
	defer if track_stats {
		stats_flush(opts.stats, tot_nodes, tot_scanned, tot_matched, tot_pruned)
	}
	for {
		t_parse := stats_tick_now() if track_stats else {}
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if track_stats {
			opts.stats.parse_ms += stats_tick_ms(t_parse)
		}
		if n == 0 {
			break
		}
		t_eval := stats_tick_now() if track_stats else {}
		defer if track_stats {
			opts.stats.eval_ms += stats_tick_ms(t_eval)
		}
		for i in 0 ..< n {
			r_info := out_recs[i]
			if r_info.err != nil {
				if !handle_bad_record(opts, src, r_info, &res) {
					return res
				}
				continue
			}
			raw := record_slice(src, r_info)
			meta := make_record_meta(opts, res.records, r_info, raw)
			res.records += 1
			if track_stats {
				tot_nodes += u64(len(docs[i].nodes))
			}
			matched, wrong, perr := eval_predicate_doc(&docs[i], cw, meta, opts, &pred_heap, &pred_heap_ready, &res.saw_str_num_cmp)
			is_tainted := perr == .Tainted
			if wrong || is_tainted {
				if is_tainted && (res.emitted > 0 || (!opts.rerun_whole_on_taint && !dec.rerun_safe)) {
					res.err = .Tainted
					res.tainted = true
					return res
				}
				if opts.eval == nil {
					res.err = .Failed
					return res
				}
				stats_set_fallback(opts.stats, "partial_scan_tainted" if is_tainted else "predicate_type_mismatch")
			} else if perr != .None {
				res.err = perr
				return res
			} else if !matched {
				if track_stats {
					tot_scanned += 1
					tot_pruned += 1
				}
				continue
			}
			if track_stats {
				tot_scanned += 1
				tot_matched += 1
			}

			sub, ok := rerun_record_whole(dec, src, dsv_header_end, raw, meta, opts, r_info = r_info, dsv_reb = &dsv_reb)
			if !ok {
				res.err = .Failed if (wrong || is_tainted) else .Unsupported
				return res
			}
			merge_result(&res, sub)
			if is_tainted {
				res.reran_whole = true
			}
			if sub.err != .None {
				return res
			}
		}
	}
	if recs.err != nil {
		res.err, res.read_err = tape_err_kind(recs.err), recs.err
	}
	return res
}

@(private = "file")
ensure_pred_heap :: #force_inline proc(pred_heap: ^query.Heap, ready: ^bool, alloc: runtime.Allocator, seed: u64 = 0) {
	if !ready^ {
		query.heap_init(pred_heap, alloc, seed = seed)
		ready^ = true
	}
}

@(private = "file")
eval_compare_doc :: #force_inline proc(
	doc: ^tape.Document,
	cmp: ^query.Simple_Compare,
	opts: ^Exec_Options,
	pred_heap: ^query.Heap,
	pred_heap_ready: ^bool,
	saw_str_num: ^bool = nil,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	if m, w, e, handled := eval_simple_compare_fast(doc, cmp, opts.read.dups, opts.allocator, saw_str_num); handled {
		return m, w, e
	}
	ensure_pred_heap(pred_heap, pred_heap_ready, opts.allocator, opts.read.seed)
	return eval_simple_compare(pred_heap, doc, cmp^, saw_str_num)
}

@(private)
eval_predicate_doc :: proc(
	doc: ^tape.Document,
	cw: ^query.Conditional_Whole,
	meta: Record_Meta,
	opts: ^Exec_Options,
	pred_heap: ^query.Heap,
	pred_heap_ready: ^bool,
	saw_str_num: ^bool = nil,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	if cmp, is_single := query.conditional_single_cmp(cw); is_single {
		return eval_compare_doc(doc, cmp, opts, pred_heap, pred_heap_ready, saw_str_num)
	}
	if len(cw.pred_ops) > 0 {
		return eval_cond_op(doc, cw.pred_ops, len(cw.pred_ops) - 1, opts, pred_heap, pred_heap_ready, saw_str_num = saw_str_num)
	}
	if opts.pred_eval == nil {
		if cw.num_pred.active {
			return false, true, .None
		}
		return false, false, .Unsupported
	}
	m, e := opts.pred_eval(opts.pred_ctx, doc, meta)
	return m, false, e
}

@(private)
compare_ord_op :: #force_inline proc "contextless" (a, b: $T, op: query.Compare_Op) -> bool {
	#partial switch op {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	}
	return false
}

// Evaluates null-operand comparison rules for jq and SQL 3-valued null semantics.
// When `handled` is true and `fallthrough_slow` is true, jq non-Eq/Ne null ordering falls back to `query.compare`.
@(private)
compare_null_prologue :: #force_inline proc "contextless" (
	lhs_is_null: bool,
	lit_type: query.Type,
	cmp: query.Simple_Compare,
) -> (matched, fallthrough_slow, handled: bool) {
	if lhs_is_null {
		if intrinsics.expect(cmp.sql_nulls, false) {
			return false, false, true
		}
		if cmp.op == .Eq || cmp.op == .Ne {
			eq := lit_type == .Null
			return eq if cmp.op == .Eq else !eq, false, true
		}
		return false, true, true
	}
	if intrinsics.expect(cmp.sql_nulls, false) && lit_type == .Null {
		return false, false, true
	}
	return false, false, false
}

@(private = "file")
find_object_member_ci :: proc(doc: ^tape.Document, obj: tape.Node_Index, name: string, dups: tape.Duplicates, alloc: runtime.Allocator) -> (val: tape.Node_Index, found: bool) {
	r := tape.Reader{doc = doc}
	it, _, cerr := tape.children(r, obj, alloc)
	if cerr != nil {
		return 0, false
	}
	defer tape.destroy_children(&it)
	pol := tape.read_dups(doc.format, dups)
	stack: [256]u8 = ---
	for {
		k_idx, v_idx, p := tape.next_child(r, &it, .All)
		if p != .Found {
			break
		}
		if k_idx == tape.NO_NODE {
			continue
		}
		if ks, ok := tape.node_text(doc, k_idx, stack[:]); ok && ascii_eq_fold(ks, name) {
			val, found = v_idx, true
			if pol == .First {
				return
			}
		}
	}
	return
}

@(private)
resolve_static_path :: #force_inline proc(
	doc: ^tape.Document,
	path: []tape.Step,
	dups: tape.Duplicates,
	allow_neg_index := false,
	null_propagates := false,
	ci := false,
	strict_columns := false,
	alloc := context.allocator,
) -> (node: tape.Node_Index, pres: tape.Presence, is_null: bool) {
	r := tape.Reader{doc = doc}
	node, pres = tape.root(r)
	if pres != .Found {
		return node, pres, false
	}
	for step in path {
		if null_propagates && doc.nodes[node].kind == .Null {
			return node, .Found, true
		}
		next: tape.Node_Index
		p: tape.Presence
		switch s in step {
		case tape.Name:
			next, p = tape.member(r, node, string(s), dups)
		case tape.Index:
			if !allow_neg_index && s < 0 {
				return node, .Wrong_Kind, false
			}
			next, p = tape.element(r, node, int(s))
		case tape.All, tape.Slice, tape.Descend:
			return node, .Wrong_Kind, false
		}
		switch p {
		case .Found:
			node = next
		case .Missing:
			if ci && doc.partial == nil {
				if step_name, is_n := step.(tape.Name); is_n {
					if ci_next, ci_ok := find_object_member_ci(doc, node, string(step_name), dups, alloc); ci_ok {
						node = ci_next
						continue
					}
					if strict_columns {
						return node, .Wrong_Kind, false
					}
					return node, .Found if null_propagates else .Missing, null_propagates
				}
			}
			if strict_columns || ci {
				return node, .Wrong_Kind, false
			}
			return node, .Found if null_propagates else .Missing, null_propagates
		case .Wrong_Kind, .Not_Loaded:
			return next, p, false
		}
	}
	return node, .Found, false
}

@(private = "file")
resolve_simple_path :: #force_inline proc(
	doc: ^tape.Document,
	cmp: ^query.Simple_Compare,
	dups: tape.Duplicates,
	alloc: runtime.Allocator,
) -> (cur: tape.Node_Index, is_null: bool, wrong_kind: bool, err: Exec_Error, handled: bool) {
	if len(doc.nodes) == 0 || doc.format == nil || .Binary in doc.format.caps || doc.format.dups == .Group {
		return 0, false, false, .None, false
	}
	node, pres, null_hit := resolve_static_path(
		doc, cmp.path, dups,
		allow_neg_index = true,
		null_propagates = true,
		ci = cmp.ci,
		strict_columns = cmp.strict_columns,
		alloc = alloc,
	)
	switch pres {
	case .Found:      return node, null_hit, false, .None, true
	case .Missing:    return node, true, false, .None, true
	case .Wrong_Kind: return 0, false, true, .None, true
	case .Not_Loaded: return 0, false, false, .Tainted, true
	}
	return 0, false, true, .None, true
}

@(private = "file")
eval_cond_op :: proc(
	doc: ^tape.Document,
	ops: []query.Cond_Op,
	idx: int,
	opts: ^Exec_Options,
	pred_heap: ^query.Heap,
	pred_heap_ready: ^bool,
	depth := 0,
	saw_str_num: ^bool = nil,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	if idx < 0 || idx >= len(ops) || depth > query.MAX_COND_OPS {
		return false, true, .None
	}
	op := &ops[idx]
	switch op.kind {
	case .None:
		return false, true, .None
	case .Compare:
		return eval_compare_doc(doc, &op.cmp, opts, pred_heap, pred_heap_ready, saw_str_num)
	case .Contains:
		if m, w, e, handled := eval_cond_contains_fast(doc, &op.cmp, opts.read.dups, opts.allocator); handled {
			return m, w, e
		}
		ensure_pred_heap(pred_heap, pred_heap_ready, opts.allocator, opts.read.seed)
		return eval_cond_contains_slow(pred_heap, doc, op.cmp)
	case .Truthy:
		if m, w, e, handled := eval_cond_truthy_fast(doc, &op.cmp, opts.read.dups, opts.allocator); handled {
			return m, w, e
		}
		ensure_pred_heap(pred_heap, pred_heap_ready, opts.allocator, opts.read.seed)
		return eval_cond_truthy_slow(pred_heap, doc, op.cmp)
	case .And:
		lm, lw, le := eval_cond_op(doc, ops, int(op.left), opts, pred_heap, pred_heap_ready, depth + 1, saw_str_num)
		if lw || le != .None || !lm {
			return false, lw, le
		}
		return eval_cond_op(doc, ops, int(op.right), opts, pred_heap, pred_heap_ready, depth + 1, saw_str_num)
	case .Or:
		lm, lw, le := eval_cond_op(doc, ops, int(op.left), opts, pred_heap, pred_heap_ready, depth + 1, saw_str_num)
		if lw || le != .None || lm {
			return lm, lw, le
		}
		return eval_cond_op(doc, ops, int(op.right), opts, pred_heap, pred_heap_ready, depth + 1, saw_str_num)
	case .Not:
		lm, lw, le := eval_cond_op(doc, ops, int(op.left), opts, pred_heap, pred_heap_ready, depth + 1, saw_str_num)
		if lw || le != .None {
			return false, lw, le
		}
		return !lm, false, .None
	}
	return false, true, .None
}

@(private = "file")
eval_cond_contains_fast :: proc(
	doc: ^tape.Document,
	cmp: ^query.Simple_Compare,
	dups: tape.Duplicates,
	alloc: runtime.Allocator,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error, handled: bool) {
	cur, is_null, wk, rerr, ok := resolve_simple_path(doc, cmp, dups, alloc)
	if !ok || wk || rerr != .None {
		return false, wk, rerr, ok
	}
	if is_null {
		return false, true, .None, true
	}
	t := doc.nodes[cur]
	if t.kind != .String && t.kind != .Plain {
		return false, true, .None, true
	}
	needle := transmute([]u8)query.text_of(cmp.literal)
	if t.spelling & tape.SPELLING_DECODE == 0 {
		return bytes.contains(tape.span_bytes(doc, t.lo, t.n), needle), false, .None, true
	}
	stack_buf: [512]u8 = ---
	if s, dok := tape.node_text(doc, cur, stack_buf[:]); dok {
		return bytes.contains(transmute([]u8)s, needle), false, .None, true
	}
	room := tape.text_room(doc, cur)
	if room > 0 {
		buf, aerr := make([]u8, room, alloc)
		if aerr != nil {
			return false, false, .No_Memory, true
		}
		defer delete(buf, alloc)
		if s, dok := tape.node_text(doc, cur, buf); dok {
			return bytes.contains(transmute([]u8)s, needle), false, .None, true
		}
	}
	return false, false, .None, false
}

@(private = "file")
eval_cond_truthy_fast :: proc(
	doc: ^tape.Document,
	cmp: ^query.Simple_Compare,
	dups: tape.Duplicates,
	alloc: runtime.Allocator,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error, handled: bool) {
	cur, is_null, wk, rerr, ok := resolve_simple_path(doc, cmp, dups, alloc)
	if !ok || wk || rerr != .None {
		return false, wk, rerr, ok
	}
	if is_null {
		return false, false, .None, true
	}
	k := doc.nodes[cur].kind
	return k != .Null && k != .False, false, .None, true
}

// Allocation-free fast path for `Simple_Compare` over non-binary scalar nodes on `tape.Document`.
@(private = "file")
eval_simple_compare_fast :: proc(
	doc: ^tape.Document,
	cmp: ^query.Simple_Compare,
	dups: tape.Duplicates = .Default,
	alloc := context.allocator,
	saw_str_num: ^bool = nil,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error, handled: bool) {
	cur, is_null, wk, rerr, ok := resolve_simple_path(doc, cmp, dups, alloc)
	if !ok || wk || rerr != .None {
		return false, wk, rerr, ok
	}

	lit_type := query.type_of(cmp.literal)
	if nm, slow, nh := compare_null_prologue(is_null || doc.nodes[cur].kind == .Null, lit_type, cmp^); nh {
		return nm, false, .None, !slow
	}

	t := doc.nodes[cur]
	if cmp.op == .Eq || cmp.op == .Ne {
		#partial switch t.kind {
		case .True:
			eq := lit_type == .True
			return eq if cmp.op == .Eq else !eq, false, .None, true
		case .False:
			eq := lit_type == .False
			return eq if cmp.op == .Eq else !eq, false, .None, true
		case .String, .Plain:
			if lit_type != .String {
				if cmp.sql_nulls && lit_type == .Number && saw_str_num != nil {
					saw_str_num^ = true
				}
				return cmp.op == .Ne, false, .None, true
			}
			lit_s := query.text_of(cmp.literal)
			if t.spelling & tape.SPELLING_DECODE == 0 {
				eq := string(tape.span_bytes(doc, t.lo, t.n)) == lit_s
				return eq if cmp.op == .Eq else !eq, false, .None, true
			}
			if m, ok_esc := compare_escaped_str(doc, cur, lit_s, cmp.op); ok_esc {
				return m, false, .None, true
			}
		case .Number:
			if lit_type != .Number {
				if cmp.sql_nulls && lit_type == .String && saw_str_num != nil {
					saw_str_num^ = true
				}
				return cmp.op == .Ne, false, .None, true
			}
			if res, rok := compare_number_node_literal(doc, cur, cmp.literal); rok {
				eq := res == 0
				return eq if cmp.op == .Eq else !eq, false, .None, true
			}
		}
		return false, false, .None, false
	}

	// String ordering fast path (`<`, `<=`, `>`, `>=`) without heap values.
	if (t.kind == .String || t.kind == .Plain) && lit_type == .String {
		lit_s := query.text_of(cmp.literal)
		if t.spelling & tape.SPELLING_DECODE == 0 {
			res := query.compare_bytes(tape.span_bytes(doc, t.lo, t.n), transmute([]u8)lit_s)
			return compare_ord_op(res, 0, cmp.op), false, .None, true
		}
		if m, ok_esc := compare_escaped_str(doc, cur, lit_s, cmp.op); ok_esc {
			return m, false, .None, true
		}
	}

	// Numeric ordering fast path (`<`, `<=`, `>`, `>=`) for signed/unsigned integers and exact float comparison.
	if t.kind == .Number && lit_type == .Number {
		if res, rok := compare_number_node_literal(doc, cur, cmp.literal); rok {
			return compare_ord_op(res, 0, cmp.op), false, .None, true
		}
	}
	return false, false, .None, false
}

// Cold out-of-line helper keeps the 256-byte decode buffer off `eval_simple_compare_fast`'s hot stack frame.
@(private = "file", cold)
compare_escaped_str :: #force_no_inline proc(doc: ^tape.Document, cur: tape.Node_Index, lit_s: string, op: query.Compare_Op) -> (matched: bool, handled: bool) {
	stack_buf: [256]u8 = ---
	s, dok := tape.node_text(doc, cur, stack_buf[:])
	if !dok { return false, false }
	if op == .Eq || op == .Ne {
		return (s == lit_s) == (op == .Eq), true
	}
	return compare_ord_op(query.compare_bytes(transmute([]u8)s, transmute([]u8)lit_s), 0, op), true
}

// Plain integer tokens that overflowed `u64` decode as `.Float`; callers defer to exact big-int handling.
@(private)
is_overflowed_int_float :: #force_inline proc(doc: ^tape.Document, node: tape.Node_Index, num: spell.Number) -> bool {
	if num.kind != .Float || (doc.format != nil && .Binary in doc.format.caps) {
		return false
	}
	form, _ := tape.number_form(doc, node)
	return form.frac_digits == 0 && !form.exponent && !form.point && form.kind == 0
}

// Compares a number node against a numeric literal, returning -1, 0, 1, or `ok = false` for wide/NaN/big-int cases.
@(private = "file")
compare_number_node_literal :: #force_inline proc(doc: ^tape.Document, cur: tape.Node_Index, lit: query.Value) -> (res: int, ok: bool) {
	num, nok := tape.node_number(doc, cur)
	if !nok || num.kind == .Wide { return 0, false }
	if num.kind == .Float {
		f := transmute(f64)num.bits
		if f != f || is_overflowed_int_float(doc, cur, num) { return 0, false }
	}
	lit_num: spell.Number
	if lit.kind == .Double {
		if lit.f != lit.f { return 0, false }
		lit_num = {kind = .Float, bits = transmute(u64)lit.f}
	} else {
		lit_i, lok := lit.i, true
		if lit.kind != .Int { lit_i, lok = query.as_i64(lit) }
		if !lok { return 0, false }
		lit_num = {kind = .Int, bits = u64(lit_i)}
	}
	return query.compare_spell_numbers(num, lit_num), true
}

@(private = "file")
resolve_heap_path :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	cmp: query.Simple_Compare,
) -> (cur: query.Value, wrong_kind: bool, err: Exec_Error) {
	h.tainted = false
	query.clear_error(h)

	v, st := query.document_value(h, doc^, owned = false)
	if st != .Ok {
		return query.ABSENT, false, .Failed
	}
	if h.tainted {
		query.release(h, v)
		return query.ABSENT, false, .Tainted
	}

	for step in cmp.path {
		tt := query.type_of(v)
		if tt == .Null || tt == .Absent {
			query.release(h, v)
			v = query.NULL
			break
		}
		next: query.Value
		nst: query.Status
		switch s in step {
		case tape.Name:
			if tt != .Object {
				query.release(h, v)
				return query.ABSENT, true, .None
			}
			next, nst = query.member(h, v, string(s))
		case tape.Index:
			if tt != .Array {
				query.release(h, v)
				return query.ABSENT, true, .None
			}
			next, nst = query.element(h, v, int(s))
		case tape.All, tape.Slice, tape.Descend:
			query.release(h, v)
			return query.ABSENT, true, .None
		}
		query.release(h, v)
		v = next
		if h.tainted {
			query.release(h, v)
			return query.ABSENT, false, .Tainted
		}
		if nst != .Ok {
			query.clear_error(h)
			query.release(h, v)
			return query.ABSENT, true, .None
		}
		if v.kind == .Absent {
			if cmp.strict_columns || cmp.ci {
				query.release(h, v)
				return query.ABSENT, true, .None
			}
			query.release(h, v)
			v = query.NULL
			break
		}
	}
	return v, false, .None
}

@(private = "file")
eval_cond_contains_slow :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	cmp: query.Simple_Compare,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	cur, wk, rerr := resolve_heap_path(h, doc, cmp)
	if wk || rerr != .None {
		return false, wk, rerr
	}
	defer query.release(h, cur)
	if query.type_of(cur) != .String {
		return false, true, .None
	}
	return bytes.contains(transmute([]u8)query.text_of(cur), transmute([]u8)query.text_of(cmp.literal)), false, .None
}

@(private = "file")
eval_cond_truthy_slow :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	cmp: query.Simple_Compare,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	cur, wk, rerr := resolve_heap_path(h, doc, cmp)
	if wk || rerr != .None {
		return false, wk, rerr
	}
	defer query.release(h, cur)
	t := query.type_of(cur)
	return t != .Null && t != .Absent && t != .False, false, .None
}

@(private = "file")
eval_simple_compare :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	cmp: query.Simple_Compare,
	saw_str_num: ^bool = nil,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	cur, wk, rerr := resolve_heap_path(h, doc, cmp)
	if wk || rerr != .None {
		return false, wk, rerr
	}
	defer query.release(h, cur)

	if intrinsics.expect(cmp.sql_nulls, false) {
		ct, lt := query.type_of(cur), query.type_of(cmp.literal)
		if ct == .Null || ct == .Absent || lt == .Null || lt == .Absent {
			return false, false, .None
		}
		if saw_str_num != nil && ((ct == .String && lt == .Number) || (ct == .Number && lt == .String)) {
			saw_str_num^ = true
		}
		if cmp.op != .Eq && cmp.op != .Ne {
			same_type := ct == lt || ((ct == .True || ct == .False) && (lt == .True || lt == .False))
			if !same_type {
				return false, false, .None
			}
		}
		if ct == .Number && lt == .Number {
			if query.is_nan_value(cur) || query.is_nan_value(cmp.literal) {
				return cmp.op == .Ne, false, .None
			}
		}
	}

	switch cmp.op {
	case .Eq, .Ne:
		eq, est := query.equal(h, cur, cmp.literal)
		if h.tainted {
			return false, false, .Tainted
		}
		if est != .Ok {
			query.clear_error(h)
			return false, false, .Failed
		}
		return eq if cmp.op == .Eq else !eq, false, .None
	case .Lt, .Le, .Gt, .Ge:
		c, cst := query.compare(h, cur, cmp.literal, query.JSON_ORDER)
		if h.tainted {
			return false, false, .Tainted
		}
		if cst != .Ok {
			query.clear_error(h)
			return false, false, .Failed
		}
		return compare_ord_op(c, 0, cmp.op), false, .None
	case .None:
	}
	return false, false, .Unsupported
}
