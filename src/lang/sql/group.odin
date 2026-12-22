package sql

import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/query"

// Streaming O(|groups|) hash aggregation (`GROUP BY`, `HAVING`, `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`/`ARRAY_AGG`/`STRING_AGG`).

@(private)
Median_State :: struct {
	f64s:      [dynamic]f64,
	exact:     [dynamic]query.Value,
	q_p:       f64,
	has_q_p:   bool,
	use_exact: bool,
	not_int:   bool,
	has_nan:   bool,
}

@(private)
Agg_Acc :: struct {
	spec:         Agg_Spec,
	count:        i64,
	sum_int:      i128,
	sum_big:      query.Value,
	sum_dbl:      f64,
	w_mean:       f64,
	w_m2:         f64,
	sum_is_big:   bool,
	sum_is_dbl:   bool,
	sum_is_dec:   bool,
	sum_dec_scale: i8,
	has_val:      bool,
	ext_val:      query.Value,
	arr_val:      query.Value,
	str_buf:      strings.Builder,
	str_init:     bool,
	med:          ^Median_State, // lazily allocated only for MEDIAN/QUANTILE aggregates
	distinct_set: query.Value_Set,
}

@(private)
Group_Entry :: struct {
	hash:        u64,
	keys:        []query.Value,
	sample_rows: []query.Value,
	aggs:        []Agg_Acc,
}

@(private)
Group_Table :: struct {
	h:       ^query.Heap,
	entries: [dynamic]Group_Entry,
	buckets: []i32,
}

@(private)
group_table_init :: proc(gt: ^Group_Table, h: ^query.Heap) {
	gt^ = {h = h}
	gt.entries.allocator = query.heap_allocator(h)
}

@(private)
group_table_destroy :: proc(gt: ^Group_Table) {
	if gt == nil || gt.h == nil {
		return
	}
	h := gt.h
	alloc := query.heap_allocator(h)
	for &e in gt.entries {
		destroy_one_group_entry(h, &e)
	}
	delete(gt.entries)
	delete(gt.buckets, alloc)
	gt^ = {}
}

@(private)
group_table_rehash :: proc(gt: ^Group_Table, new_cap: int) -> query.Status {
	alloc := query.heap_allocator(gt.h)
	buckets, err := make([]i32, new_cap, alloc)
	if err != nil {
		return .Error
	}
	mask := new_cap - 1
	for e, idx in gt.entries {
		at := int(e.hash) & mask
		for buckets[at] != 0 {
			at = (at + 1) & mask
		}
		buckets[at] = i32(idx + 1)
	}
	delete(gt.buckets, alloc)
	gt.buckets = buckets
	return .Ok
}

@(private)
keys_equal :: proc(h: ^query.Heap, a, b: []query.Value) -> (eq: bool, st: query.Status) {
	if len(a) != len(b) {
		return false, .Ok
	}
	for i in 0 ..< len(a) {
		item_eq := query.equal_group(h, a[i], b[i]) or_return
		if !item_eq {
			return false, .Ok
		}
	}
	return true, .Ok
}

@(private)
detach_maybe_borrowed :: proc(h: ^query.Heap, v: query.Value) -> (query.Value, query.Status) {
	if v.kind == .Node && !v.held {
		d := (^query.Doc_Block)(v.p)
		d.rc += 1
		owned := query.Value{p = d, n = v.n, kind = .Node, held = true}
		out, st := query.detach_borrowed(h, owned)
		query.release(h, owned)
		return out, st
	}
	return query.detach_borrowed(h, v)
}

@(private)
group_table_feed :: proc(run: ^Run, s: ^Select_Stmt, gt: ^Group_Table, tuple: []query.Value) -> query.Run_End {
	h := run.h
	alloc := query.heap_allocator(h)
	run.ec.rows = tuple
	run.ec.agg_vals = nil
	run.ec.select_vals = nil

	n_keys := len(s.group_by)
	key_buf: [16]query.Value = ---
	keys: []query.Value
	keys_heap := false
	if n_keys > 0 {
		if n_keys <= len(key_buf) {
			keys = key_buf[:n_keys]
		} else {
			kslice, kerr := make([]query.Value, n_keys, alloc)
			if kerr != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			keys = kslice
			keys_heap = true
		}
	}
	filled_keys := 0
	defer {
		for i in 0 ..< filled_keys {
			if keys[i].held {
				query.release(h, keys[i])
			}
		}
		if keys_heap {
			delete(keys, alloc)
		}
	}

	kh := u64(0x9e3779b97f4a7c15) ~ h.seed
	for ge, i in s.group_by {
		kv, kok := eval_operand_borrowed(&run.ec, ge)
		if !kok {
			return run.ec.end
		}
		if kv.kind == .Absent {
			kv = query.NULL
		}
		keys[i] = kv
		filled_keys = i + 1
		if query.value_has_partial(kv) {
			h.tainted = true
			return .Tainted
		}
		vh, hst := query.hash(h, kv)
		if hst != .Ok {
			return map_heap_end(h)
		}
		kh = spell.mix64(kh ~ vh)
	}

	// Pre-evaluate, type-check, and check partial taints on all aggregate arguments
	// before mutating `gt` or any `Agg_Acc` so a single-record `.Tainted` or runtime error leaves
	// accumulated group state intact.
	n_aggs := len(s.aggregates)
	arg_stack: [16]query.Value = ---
	del_stack: [16]query.Value = ---
	skip_stack: [16]bool = ---
	agg_args: []query.Value
	agg_delims: []query.Value
	agg_skip: []bool
	agg_heap := false
	if n_aggs > 0 {
		if n_aggs <= len(arg_stack) {
			agg_args = arg_stack[:n_aggs]
			agg_delims = del_stack[:n_aggs]
			agg_skip = skip_stack[:n_aggs]
		} else {
			as1, ae1 := make([]query.Value, n_aggs, alloc)
			if ae1 != nil {
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			as2, ae2 := make([]query.Value, n_aggs, alloc)
			if ae2 != nil {
				delete(as1, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			as3, ae3 := make([]bool, n_aggs, alloc)
			if ae3 != nil {
				delete(as1, alloc)
				delete(as2, alloc)
				run.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			agg_args, agg_delims, agg_skip = as1, as2, as3
			agg_heap = true
		}
	}
	filled_aggs := 0
	defer {
		for i in 0 ..< filled_aggs {
			if agg_args[i].held {
				query.release(h, agg_args[i])
			}
			if agg_delims[i].held {
				query.release(h, agg_delims[i])
			}
		}
		if agg_heap {
			delete(agg_args, alloc)
			delete(agg_delims, alloc)
			delete(agg_skip, alloc)
		}
	}
	for spec, ai in s.aggregates {
		agg_args[ai] = query.ABSENT
		agg_delims[ai] = query.ABSENT
		agg_skip[ai] = false
		filled_aggs = ai + 1
		if spec.filter != nil {
			fv, fok := eval_expr(&run.ec, spec.filter)
			if !fok { return run.ec.end }
			keep := fv.kind == .True
			query.release(h, fv)
			if !keep {
				agg_skip[ai] = true
				continue
			}
		}
		if spec.kind == .Count_Star {
			continue
		}
		av: query.Value
		aok: bool
		if !spec.is_distinct && spec.kind != .Array_Agg && spec.kind != .String_Agg {
			av, aok = eval_operand_borrowed(&run.ec, spec.arg)
		} else {
			av, aok = eval_expr(&run.ec, spec.arg)
		}
		if !aok {
			return run.ec.end
		}
		if spec.kind == .Array_Agg {
			norm := query.NULL if av.kind == .Absent else av
			dav, dst := query.detach_borrowed(h, norm)
			query.release(h, av)
			if dst != .Ok {
				return map_heap_end(h)
			}
			agg_args[ai] = dav
			continue
		}
		if is_sql_null(av) {
			agg_args[ai] = av
			continue
		}
		switch spec.kind {
		case .Count_Star, .Array_Agg:
		case .Count:
			if spec.is_distinct {
				dav, dst := query.detach_borrowed(h, av)
				query.release(h, av)
				if dst != .Ok {
					return map_heap_end(h)
				}
				agg_args[ai] = dav
			} else {
				agg_args[ai] = av
			}
		case .Sum, .Avg, .Median, .Stddev_Samp, .Stddev_Pop, .Var_Samp, .Var_Pop, .Quantile:
			if query.type_of(av) != .Number {
				if av.held { query.release(h, av) }
				run.err_msg = "numeric aggregate requires numeric values"
				return .Failed
			}
			if spec.kind == .Quantile {
				pv, pok := eval_expr(&run.ec, spec.delim)
				if !pok {
					if av.held { query.release(h, av) }
					return run.ec.end
				}
				if is_sql_null(pv) || query.type_of(pv) != .Number {
					query.release(h, pv)
					if av.held { query.release(h, av) }
					run.err_msg = "QUANTILE requires a numeric fraction in [0, 1]"
					return .Failed
				}
				pf := query.as_f64(pv)
				query.release(h, pv)
				if !(pf >= 0 && pf <= 1) {
					if av.held { query.release(h, av) }
					run.err_msg = "QUANTILE fraction must be between 0 and 1"
					return .Failed
				}
				agg_delims[ai] = query.double_value(pf)
			}
			if spec.is_distinct {
				dav, dst := query.detach_borrowed(h, av)
				query.release(h, av)
				if dst != .Ok {
					return map_heap_end(h)
				}
				agg_args[ai] = dav
			} else {
				agg_args[ai] = av
			}
		case .Min, .Max:
			if query.value_has_partial(av) {
				if av.held { query.release(h, av) }
				h.tainted = true
				return .Tainted
			}
			agg_args[ai] = av
		case .String_Agg:
			tv, tok := value_to_text(&run.ec, av)
			query.release(h, av)
			if !tok {
				return run.ec.end
			}
			dtv, dst := query.detach_borrowed(h, tv)
			query.release(h, tv)
			if dst != .Ok {
				return map_heap_end(h)
			}
			agg_args[ai] = dtv
			dv, dok := eval_expr(&run.ec, spec.delim)
			if !dok {
				return run.ec.end
			}
			if is_sql_null(dv) {
				agg_delims[ai] = dv
			} else {
				dtv2, dtok := value_to_text(&run.ec, dv)
				query.release(h, dv)
				if !dtok {
					return run.ec.end
				}
				agg_delims[ai] = dtv2
			}
		}
	}
	if h.tainted {
		return .Tainted
	}

	gi, gend := group_locate_or_create(run, s, gt, kh, keys, tuple)
	if gend != .Done {
		return gend
	}

	entry := &gt.entries[gi]
	for &acc, ai in entry.aggs {
		if agg_skip[ai] { continue }
		if uend := update_agg_acc(run, &acc, agg_args[ai], agg_delims[ai]); uend != .Done {
			return uend
		}
	}
	return .Done
}

// Returns the index of the group for `kh`/`keys`, or -1 when absent.
@(private, require_results)
group_find :: proc(run: ^Run, gt: ^Group_Table, kh: u64, keys: []query.Value) -> (gi: int, end: query.Run_End) {
	if len(gt.buckets) == 0 {
		return -1, .Done
	}
	h := run.h
	mask := len(gt.buckets) - 1
	for at := int(kh) & mask; ; at = (at + 1) & mask {
		slot := gt.buckets[at]
		if slot == 0 {
			return -1, .Done
		}
		cand := int(slot - 1)
		if gt.entries[cand].hash == kh {
			eq, est := keys_equal(h, gt.entries[cand].keys, keys)
			if est != .Ok {
				return -1, map_heap_end(h)
			}
			if eq {
				return cand, .Done
			}
		}
	}
}

// Creates a new group entry for `kh`/`keys` (known absent) and inserts it into `gt`.
@(private, require_results)
group_create :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	gt: ^Group_Table,
	kh: u64,
	keys: []query.Value,
	tuple: []query.Value,
) -> (gi: int, end: query.Run_End) {
	h := run.h
	// Construct the new group entry (including detaching `sample_rows`) before mutating `gt`.
	entry, eend := make_group_entry(h, s, kh, keys, tuple)
	if eend != .Done {
		if eend == .Exceeded {
			run.err_msg = "memory budget exceeded"
		}
		return -1, eend
	}
	if (len(gt.entries) + 1) * 2 > len(gt.buckets) {
		if group_table_rehash(gt, max(16, len(gt.buckets) * 2)) != .Ok {
			destroy_one_group_entry(h, &entry)
			run.err_msg = "memory budget exceeded"
			return -1, .Exceeded
		}
	}
	gi = len(gt.entries)
	if _, aerr := append(&gt.entries, entry); aerr != nil {
		destroy_one_group_entry(h, &entry)
		run.err_msg = "memory budget exceeded"
		return -1, .Exceeded
	}
	mask := len(gt.buckets) - 1
	at := int(kh) & mask
	for gt.buckets[at] != 0 {
		at = (at + 1) & mask
	}
	gt.buckets[at] = i32(gi + 1)
	return gi, .Done
}

// Finds the group for `kh`/`keys` or creates it (detaching `tuple` as the
// sample row) before any accumulator is mutated.
@(private, require_results)
group_locate_or_create :: proc(
	run: ^Run,
	s: ^Select_Stmt,
	gt: ^Group_Table,
	kh: u64,
	keys: []query.Value,
	tuple: []query.Value,
) -> (gi: int, end: query.Run_End) {
	found_gi, fend := group_find(run, gt, kh, keys)
	if fend != .Done {
		return -1, fend
	}
	if found_gi >= 0 {
		return found_gi, .Done
	}
	return group_create(run, s, gt, kh, keys, tuple)
}

@(private)
make_group_entry :: proc(
	h: ^query.Heap,
	s: ^Select_Stmt,
	kh: u64,
	keys: []query.Value,
	tuple: []query.Value,
) -> (entry: Group_Entry, end: query.Run_End) {
	alloc := query.heap_allocator(h)
	entry.hash = kh
	if len(keys) > 0 {
		kslice, kerr := make([]query.Value, len(keys), alloc)
		if kerr != nil {
			return {}, .Exceeded
		}
		entry.keys = kslice
		for k, i in keys {
			dk, dst := detach_maybe_borrowed(h, k)
			if dst != .Ok {
				destroy_one_group_entry(h, &entry)
				return {}, map_heap_end(h)
			}
			entry.keys[i] = dk
		}
	}
	if len(tuple) > 0 {
		srows, serr := make([]query.Value, len(tuple), alloc)
		if serr != nil {
			destroy_one_group_entry(h, &entry)
			return {}, .Exceeded
		}
		entry.sample_rows = srows
		for r, i in tuple {
			dr: query.Value
			dst: query.Status
			if i < len(s.slot_demands) {
				dr, dst = detach_row_for_pipeline(h, s.slot_demands[i], r)
			} else {
				dr, dst = query.detach_borrowed(h, r)
			}
			if dst != .Ok {
				destroy_one_group_entry(h, &entry)
				return {}, map_heap_end(h)
			}
			entry.sample_rows[i] = dr
		}
	}
	if len(s.aggregates) > 0 {
		aggs, aerr := make([]Agg_Acc, len(s.aggregates), alloc)
		if aerr != nil {
			destroy_one_group_entry(h, &entry)
			return {}, .Exceeded
		}
		entry.aggs = aggs
		for spec, i in s.aggregates {
			entry.aggs[i] = {spec = spec}
			if spec.is_distinct {
				query.value_set_init(&entry.aggs[i].distinct_set, h)
			}
		}
	}
	return entry, .Done
}

@(private)
destroy_agg_acc :: proc(h: ^query.Heap, acc: ^Agg_Acc) {
	alloc := query.heap_allocator(h)
	if acc.sum_is_big {
		query.release(h, acc.sum_big)
	}
	query.release(h, acc.ext_val)
	query.release(h, acc.arr_val)
	if acc.str_init {
		strings.builder_destroy(&acc.str_buf)
	}
	if acc.med != nil {
		delete(acc.med.f64s)
		for mv in acc.med.exact {
			query.release(h, mv)
		}
		delete(acc.med.exact)
		free(acc.med, alloc)
	}
	query.value_set_destroy(&acc.distinct_set)
	acc^ = {}
}

@(private)
destroy_one_group_entry :: proc(h: ^query.Heap, e: ^Group_Entry) {
	alloc := query.heap_allocator(h)
	for k in e.keys { query.release(h, k) }
	delete(e.keys, alloc)
	for r in e.sample_rows { query.release(h, r) }
	delete(e.sample_rows, alloc)
	for &acc in e.aggs {
		destroy_agg_acc(h, &acc)
	}
	delete(e.aggs, alloc)
	e^ = {}
}

