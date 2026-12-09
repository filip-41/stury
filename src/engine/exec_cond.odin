package engine

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// `.Conditional_Whole`: scans only predicate demand first, building and emitting the whole
// record or document only when the predicate matches.
@(private)
exec_conditional_whole :: proc(plan: ^query.Plan, dec: ^Decision, src: []u8, opts: ^Exec_Options, start_pos: u64 = 0) -> Exec_Result {
	if plan == nil {
		fb := opts^
		fb.fast_json = .None
		return exec_whole(dec, src, &fb) if dec.framing == .Single else exec_records(plan, dec, src, &fb, dec.parallel)
	}
	cw := &plan.hints.conditional
	num_pred := opts.direct_num_pred if opts.direct_num_pred.active else cw.num_pred
	can_dsv_num := num_pred.active && .Tabular_Header in dec.entry.caps && dec.framing == .Lines && opts.coalesce_emit && (opts.direct_tabular_cond || opts.fast_json != .None)
	if !cw.active || (cw.cmp.op == .None && opts.pred_eval == nil && !can_dsv_num) || dec.keep_origins || dups_needs_build(dec.entry, opts.read.dups) {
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
	if !framed {
		pdoc, serr := scan(src, &dem, dec.spec, {}, build_tape_opts(opts, allow_parallel = false), opts.allocator)
		if serr != nil {
			return {err = .No_Memory if is_alloc_err(serr) else .Read_Error, read_err = serr}
		}
		meta := Record_Meta{file_index = opts.file_index, file_path = opts.file_path, lo = 0, hi = u64(len(src)), raw_bytes = src}
		matched, wrong, perr := eval_predicate_doc(&pdoc, cw, meta, opts, &pred_heap, &pred_heap_ready)
		tape.destroy(&pdoc)
		if wrong || perr == .Tainted {
			if perr == .Tainted && !opts.rerun_whole_on_taint && !dec.rerun_safe {
				return {err = .Tainted, tainted = true}
			}
			if opts.eval == nil {
				return {err = .Failed}
			}
			notify_worker_fallback(opts, opts.file_index, 0)
			fb := opts^
			fb.fast_json = .None
			wres := exec_whole(dec, src, &fb)
			wres.reran_whole ||= perr == .Tainted
			return wres
		}
		if perr != .None {
			return {err = perr}
		}
		return exec_whole(dec, src, opts) if matched else {}
	}

	ro := build_tape_opts(opts, allow_parallel = opts.runner != nil && opts.runner.threads > 0)
	res: Exec_Result
	cur_start := start_pos
	if cur_start == 0 && .Tabular_Header in dec.entry.caps && tf == .Lines && ro.pieces == nil {
		if cres, tail_pos, handled := exec_dsv_conditional_parallel(dec, src, ro, cw, opts); handled {
			if tail_pos == 0 {
				return cres
			}
			res = cres
			cur_start = tail_pos
		}
	}
	if cur_start == 0 && dec.parallel && ro.runner != nil && ro.runner.threads > 0 && ro.pieces == nil && (tf == .Lines || tf == .Seq) {
		if cres, handled := exec_json_conditional_parallel(plan, dec, src, tf, ro, &dem, cw, opts); handled {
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
	for {
		n := tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, opts.allocator)
		if n == 0 {
			break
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
			matched, wrong, perr := eval_predicate_doc(&docs[i], cw, meta, opts, &pred_heap, &pred_heap_ready)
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
			} else if perr != .None {
				res.err = perr
				return res
			} else if !matched {
				continue
			}

			sub: Exec_Result
			ok: bool
			if .Tabular_Header in dec.entry.caps && len(raw) > 0 {
				sub, ok = exec_single_dsv_row_reused(&dsv_reb, dec, src, dsv_header_end, r_info, raw, meta, opts), true
			} else {
				sub, ok = rerun_record_whole(dec, src, dsv_header_end, raw, nil, meta, opts)
			}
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
		res.err = .No_Memory if is_alloc_err(recs.err) else .Read_Error
		res.read_err = recs.err
	}
	return res
}

@(private)
eval_predicate_doc :: proc(
	doc: ^tape.Document,
	cw: ^query.Conditional_Whole,
	meta: Record_Meta,
	opts: ^Exec_Options,
	pred_heap: ^query.Heap,
	pred_heap_ready: ^bool,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	if cw.cmp.op == .None {
		if opts.pred_eval == nil {
			if opts.direct_num_pred.active || cw.num_pred.active {
				return false, true, .None
			}
			return false, false, .Unsupported
		}
		m, e := opts.pred_eval(opts.pred_ctx, doc, meta)
		return m, false, e
	}
	if m, w, e, handled := eval_simple_compare_fast(doc, cw.cmp, opts.read.dups, opts.allocator); handled {
		return m, w, e
	}
	if !pred_heap_ready^ {
		query.heap_init(pred_heap, opts.allocator)
		pred_heap_ready^ = true
	}
	return eval_simple_compare(pred_heap, doc, cw.cmp)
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

// Allocation-free fast path for `Simple_Compare` over non-binary scalar nodes on `tape.Document`.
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

@(private = "file")
eval_simple_compare_fast :: proc(
	doc: ^tape.Document,
	cmp: query.Simple_Compare,
	dups: tape.Duplicates = .Default,
	alloc := context.allocator,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error, handled: bool) {
	if len(doc.nodes) == 0 || doc.format == nil || .Binary in doc.format.caps {
		return false, false, .None, false
	}
	r := tape.Reader{doc = doc}
	cur := tape.ROOT
	is_null := false
	for step in cmp.path {
		if is_null {
			break
		}
		k := doc.nodes[cur].kind
		if k == .Null {
			is_null = true
			break
		}
		next: tape.Node_Index
		p: tape.Presence
		switch s in step {
		case tape.Name:
			if k != .Object {
				return false, true, .None, true
			}
			next, p = tape.member(r, cur, string(s), dups)
		case tape.Index:
			if k != .Array {
				return false, true, .None, true
			}
			next, p = tape.element(r, cur, int(s))
		case tape.All, tape.Slice, tape.Descend:
			return false, true, .None, true
		}
		switch p {
		case .Found:
			cur = next
		case .Missing:
			if cmp.ci && doc.partial == nil {
				if step_name, is_n := step.(tape.Name); is_n {
					if ci_next, ci_ok := find_object_member_ci(doc, cur, string(step_name), dups, alloc); ci_ok {
						cur = ci_next
						continue
					}
					if cmp.strict_columns {
						return false, true, .None, true
					}
					is_null = true
					continue
				}
			}
			if cmp.strict_columns || cmp.ci {
				return false, true, .None, true
			}
			is_null = true
		case .Wrong_Kind:
			return false, true, .None, true
		case .Not_Loaded:
			return false, false, .Tainted, true
		}
	}

	lit_type := query.type_of(cmp.literal)
	if nm, slow, nh := compare_null_prologue(is_null || doc.nodes[cur].kind == .Null, lit_type, cmp); nh {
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
				return cmp.op == .Ne, false, .None, true
			}
			if t.spelling & tape.SPELLING_DECODE == 0 {
				eq := string(tape.span_bytes(doc, t.lo, t.n)) == query.text_of(cmp.literal)
				return eq if cmp.op == .Eq else !eq, false, .None, true
			}
		case .Number:
			if lit_type != .Number {
				return cmp.op == .Ne, false, .None, true
			}
			if lit_i, ok_lit := query.as_i64(cmp.literal); ok_lit {
				if num, ok_num := tape.node_number(doc, cur); ok_num {
					if num.kind == .Int {
						eq := i64(num.bits) == lit_i
						return eq if cmp.op == .Eq else !eq, false, .None, true
					}
					if num.kind == .Uint {
						eq := lit_i >= 0 && num.bits == u64(lit_i)
						return eq if cmp.op == .Eq else !eq, false, .None, true
					}
				}
			}
		}
		return false, false, .None, false
	}

	// Numeric ordering fast path (`<`, `<=`, `>`, `>=`) for signed/unsigned integers.
	if t.kind == .Number && lit_type == .Number {
		if lit_i, ok_lit := query.as_i64(cmp.literal); ok_lit {
			if num, ok_num := tape.node_number(doc, cur); ok_num {
				if num.kind == .Int {
					return compare_ord_op(i64(num.bits), lit_i, cmp.op), false, .None, true
				}
				if num.kind == .Uint && lit_i >= 0 {
					return compare_ord_op(num.bits, u64(lit_i), cmp.op), false, .None, true
				}
			}
		}
	}
	return false, false, .None, false
}

@(private = "file")
eval_simple_compare :: proc(
	h: ^query.Heap,
	doc: ^tape.Document,
	cmp: query.Simple_Compare,
) -> (matched: bool, wrong_kind: bool, err: Exec_Error) {
	h.tainted = false
	query.clear_error(h)

	cur, st := query.document_value(h, doc^, owned = false)
	if st != .Ok {
		return false, false, .Failed
	}
	defer query.release(h, cur)
	if h.tainted {
		return false, false, .Tainted
	}

	for step in cmp.path {
		tt := query.type_of(cur)
		if tt == .Null || tt == .Absent {
			query.release(h, cur)
			cur = query.NULL
			break
		}
		next: query.Value
		nst: query.Status
		switch s in step {
		case tape.Name:
			if tt != .Object {
				return false, true, .None
			}
			next, nst = query.member(h, cur, string(s))
		case tape.Index:
			if tt != .Array {
				return false, true, .None
			}
			next, nst = query.element(h, cur, int(s))
		case tape.All, tape.Slice, tape.Descend:
			return false, true, .None
		}
		query.release(h, cur)
		cur = next
		if h.tainted {
			return false, false, .Tainted
		}
		if nst != .Ok {
			query.clear_error(h)
			return false, true, .None
		}
		if cur.kind == .Absent {
			if cmp.strict_columns || cmp.ci {
				query.release(h, cur)
				return false, true, .None
			}
			query.release(h, cur)
			cur = query.NULL
			break
		}
	}

	if intrinsics.expect(cmp.sql_nulls, false) {
		ct, lt := query.type_of(cur), query.type_of(cmp.literal)
		if ct == .Null || ct == .Absent || lt == .Null || lt == .Absent {
			return false, false, .None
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
