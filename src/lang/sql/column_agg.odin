package sql

import "base:runtime"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/query"

// Fused columnar batch feed for single-table grouped/aggregate queries over
// plain columns (see `extract_column_agg_hint`). Rows arrive as decoded
// column batches (one Parquet RowGroup or Arrow RecordBatch chunk) instead of
// per-row documents; group keys and aggregate arguments are read straight from
// column nodes. Only called when `prog.plan.hints.column_agg` is active.

@(private = "file", cold, require_results)
decode_batch_string_slow :: #force_no_inline proc(run: ^Run, format: ^tape.Format, src: []u8, n: tape.Node) -> (query.Value, query.Run_End) {
	h := run.h
	alloc := query.heap_allocator(h)
	buf: [1024]u8 = ---
	stub := tape.Document{src = src, format = format}
	s, owned, dstat := tape.decode_text(&stub, n, buf[:], alloc)
	if dstat == .Out_Of_Memory {
		run.err_msg = "memory budget exceeded"
		return query.ABSENT, .Exceeded
	}
	if dstat != .Ok {
		run.err_msg = "column batch value decode failed"
		return query.ABSENT, .Failed
	}
	defer if owned != nil {
		delete(owned, alloc)
	}
	v, st := query.text_value(h, s)
	if st != .Ok {
		return query.ABSENT, map_heap_end(h)
	}
	return v, .Done
}

@(private = "file", cold, require_results)
parse_batch_number_str :: #force_no_inline proc(run: ^Run, s: string) -> (query.Value, query.Run_End) {
	v, vok, st := query.parse_number(run.h, s)
	if st != .Ok {
		return query.ABSENT, map_heap_end(run.h)
	}
	if !vok {
		run.err_msg = "column batch value decode failed"
		return query.ABSENT, .Failed
	}
	return v, .Done
}

@(private, require_results)
column_batch_scalar :: #force_inline proc(run: ^Run, batch: ^tape.Column_Batch, col, row: int) -> (query.Value, query.Run_End) #no_bounds_check {
	return column_batch_scalar_node(run, batch.format, batch.src, batch.cols[col][row])
}

@(private, require_results)
column_batch_scalar_node :: #force_inline proc(run: ^Run, format: ^tape.Format, src: []u8, n: tape.Node) -> (query.Value, query.Run_End) {
	#partial switch n.kind {
	case .Null:
		return query.NULL, .Done
	case .True:
		return query.TRUE, .Done
	case .False:
		return query.FALSE, .Done
	case .String:
		if n.spelling & tape.SPELLING_DECODE == 0 {
			return query.text_borrowed(string(src[n.lo:][:n.n])), .Done
		}
		return decode_batch_string_slow(run, format, src, n)
	case .Bytes:
		return query.bytes_borrowed(src[n.lo:][:n.n]), .Done
	case .Number:
		if format == nil || format.number == nil {
			run.err_msg = "column batch value decode failed"
			return query.ABSENT, .Failed
		}
		num := format.number(src, n)
		#partial switch num.kind {
		case .Int:
			return query.int_value(i64(num.bits)), .Done
		case .Float:
			return query.double_value(transmute(f64)num.bits), .Done
		case .Uint:
			if num.bits <= u64(max(i64)) {
				return query.int_value(i64(num.bits)), .Done
			}
			buf: [24]u8 = ---
			return parse_batch_number_str(run, strconv.write_uint(buf[:], num.bits, 10))
		case .Wide:
			return parse_batch_number_str(run, string(src[n.lo:][:n.n]))
		}
	}
	run.err_msg = "column batch value decode failed"
	return query.ABSENT, .Failed
}

@(private = "file", require_results)
column_batch_resolve :: proc(batch: ^tape.Column_Batch, name: string, ci: bool) -> int {
	for bn, i in batch.names {
		if bn == name {
			return i
		}
	}
	if ci {
		for bn, i in batch.names {
			if ascii_eq_fold(bn, name) {
				return i
			}
		}
	}
	return -1
}

// Copies a borrowed `.String`/`.Bytes` batch scalar into heap storage in-place
// so long-lived group keys and MIN/MAX winners outlive the current batch slab.
@(private = "file", require_results)
detach_borrowed_scalar :: #force_inline proc(h: ^query.Heap, v: ^query.Value) -> query.Run_End {
	if v.held {
		return .Done
	}
	#partial switch v.kind {
	case .String:
		nv, st := query.text_value(h, query.text_of(v^))
		if st != .Ok {
			return map_heap_end(h)
		}
		v^ = nv
	case .Bytes:
		nv, st := query.bytes_value(h, query.bytes_of(v^))
		if st != .Ok {
			return map_heap_end(h)
		}
		v^ = nv
	}
	return .Done
}

// Builds a minimal one-row sample object from the already-detached group keys.
// `col_agg_expr_ok` restricts SELECT/HAVING/ORDER BY column references to group
// columns, so non-group columns are never read from `sample_rows`.
@(private = "file", require_results)
column_batch_sample_row :: proc(run: ^Run, names: []string, group_idx: []int, keys: []query.Value) -> (query.Value, query.Run_End) {
	h := run.h
	obj, ost := query.make_object(h, len(group_idx))
	if ost != .Ok {
		return query.ABSENT, map_heap_end(h)
	}
	for ci, i in group_idx {
		k, kst := query.text_value(h, names[ci])
		if kst != .Ok {
			query.release(h, obj)
			return query.ABSENT, map_heap_end(h)
		}
		if post := query.object_put(h, &obj, k, query.retain(keys[i])); post != .Ok {
			query.release(h, obj)
			return query.ABSENT, map_heap_end(h)
		}
	}
	return obj, .Done
}

@(private = "file")
release_scratch_values :: proc(h: ^query.Heap, vals: []query.Value) {
	for &v in vals {
		if v.held {
			query.release(h, v)
		}
		v = query.ABSENT
	}
}

@(private = "file", require_results)
batch_scratch :: proc(stack: []$T, n: int, alloc: runtime.Allocator) -> (s: []T, heap: []T, err: runtime.Allocator_Error) {
	if n <= len(stack) {
		return stack[:n], nil, nil
	}
	heap = make([]T, n, alloc) or_return
	return heap, heap, nil
}

@(private = "file")
DICT_DENSE_MAX :: 4096

@(private = "file")
DICT_SPARSE_MAX :: 65536

@(private = "file")
DICT_DENSE_MIN_ROWS :: 256

@(private = "file")
DICT_BYPASS_MIN_ROWS :: 100_000

@(private = "file")
Dict_Hash_Slot :: struct {
	dict_id: u32,
	slot_p1: u32,
}

@(private = "file", require_results)
dict_hash_u32 :: #force_inline proc "contextless" (x: u32) -> u32 {
	v := x ~ (x >> 16)
	v *= 0x85ebca6b
	v ~= v >> 13
	v *= 0xc2b2ae35
	return v ~ (v >> 16)
}

@(private = "file", require_results)
read_batch_agg_args :: #force_inline proc(
	run: ^Run,
	batch: ^tape.Column_Batch,
	hint: ^query.Column_Agg,
	agg_idx: []int,
	row: int,
	arg_scratch: []query.Value,
	any_arg_held: ^bool,
) -> query.Run_End #no_bounds_check {
	for asp, ai in hint.aggs {
		arg_scratch[ai] = query.ABSENT
		if asp.kind == .Count_Star {
			continue
		}
		av, aend := column_batch_scalar(run, batch, agg_idx[ai], row)
		if aend != .Done {
			return aend
		}
		arg_scratch[ai] = av
		if av.held {
			any_arg_held^ = true
		}
		if (asp.kind == .Sum || asp.kind == .Avg) && !is_sql_null(av) && query.type_of(av) != .Number {
			run.err_msg = "SUM/AVG requires numeric values"
			return .Failed
		}
	}
	return .Done
}

@(private = "file", require_results)
merge_partial_dict_acc :: proc(run: ^Run, dacc, sacc: ^Agg_Acc) -> query.Run_End {
	h := run.h
	switch dacc.spec.kind {
	case .Count_Star, .Count:
		dacc.count += sacc.count
		return .Done
	case .Sum, .Avg:
		if !sacc.has_val {
			return .Done
		}
		dacc.count += sacc.count
		if !dacc.has_val {
			dacc.has_val = true
			dacc.sum_int = sacc.sum_int
			dacc.sum_dbl = sacc.sum_dbl
			dacc.sum_is_dbl = sacc.sum_is_dbl
			if sacc.sum_is_big {
				dacc.sum_big = sacc.sum_big
				dacc.sum_is_big = true
				sacc.sum_big = {}
				sacc.sum_is_big = false
			}
			return .Done
		}
		if !dacc.sum_is_dbl && !sacc.sum_is_dbl {
			if !dacc.sum_is_big && !sacc.sum_is_big {
				iv := sacc.sum_int
				overflow := (iv > 0 && dacc.sum_int > max(i128) - iv) || (iv < 0 && dacc.sum_int < min(i128) - iv)
				if !overflow {
					dacc.sum_int += iv
					return .Done
				}
			}
			dv := query.retain(dacc.sum_big) if dacc.sum_is_big else i128_to_query_value_checked(h, dacc.sum_int) or_return
			defer query.release(h, dv)
			sv := sacc.sum_big if sacc.sum_is_big else i128_to_query_value_checked(h, sacc.sum_int) or_return
			if sacc.sum_is_big {
				sacc.sum_big = {}
				sacc.sum_is_big = false
			}
			defer query.release(h, sv)
			next, nst := query.num_add(h, dv, sv)
			if nst != .Ok { return map_heap_end(h) }
			if dacc.sum_is_big { query.release(h, dacc.sum_big) }
			dacc.sum_big = next
			dacc.sum_is_big = true
			return .Done
		}
		if !dacc.sum_is_dbl {
			if dacc.sum_is_big {
				dacc.sum_dbl = query.as_f64(dacc.sum_big)
				query.release(h, dacc.sum_big)
				dacc.sum_big = {}
				dacc.sum_is_big = false
			} else {
				dacc.sum_dbl = f64(dacc.sum_int)
			}
			dacc.sum_is_dbl = true
		}
		dacc.sum_dbl += agg_sum_as_f64(sacc)
		if sacc.sum_is_big {
			query.release(h, sacc.sum_big)
			sacc.sum_big = {}
			sacc.sum_is_big = false
		}
		return .Done
	case .Min, .Max:
		if !sacc.has_val {
			return .Done
		}
		if uend := update_agg_acc(run, dacc, sacc.ext_val, query.ABSENT); uend != .Done {
			return uend
		}
		if dacc.has_val && !dacc.ext_val.held {
			return detach_borrowed_scalar(h, &dacc.ext_val)
		}
		return .Done
	case .Array_Agg, .String_Agg, .Median, .Stddev_Samp, .Stddev_Pop, .Var_Samp, .Var_Pop, .Quantile:
		run.err_msg = "column batch unsupported aggregate"
		return .Failed
	}
	return .Done
}

@(private = "file", require_results)
i128_to_query_value_checked :: #force_inline proc(h: ^query.Heap, v: i128) -> (query.Value, query.Run_End) {
	qv, st := i128_to_query_value(h, v)
	if st != .Ok {
		return query.ABSENT, map_heap_end(h)
	}
	return qv, .Done
}

@(private = "file", require_results)
dict_sparse_grow :: proc(buckets: ^[]Dict_Hash_Slot, new_cap: int, alloc: runtime.Allocator) -> bool {
	next, err := make([]Dict_Hash_Slot, new_cap, alloc)
	if err != nil {
		return false
	}
	mask := u32(new_cap - 1)
	for b in buckets^ {
		if b.slot_p1 == 0 { continue }
		at := dict_hash_u32(b.dict_id) & mask
		for next[at].slot_p1 != 0 {
			at = (at + 1) & mask
		}
		next[at] = b
	}
	delete(buckets^, alloc)
	buckets^ = next
	return true
}

@(private = "file", require_results)
try_feed_dict_partial :: proc(
	run: ^Run,
	batch: ^tape.Column_Batch,
	group_idx, agg_idx: []int,
	arg_scratch: []query.Value,
) -> (done_all: bool, resume_row: int, end: query.Run_End) {
	if len(group_idx) != 1 || batch.dicts == nil {
		return false, 0, .Done
	}
	gci := group_idx[0]
	if gci < 0 || gci >= len(batch.dicts) {
		return false, 0, .Done
	}
	d := batch.dicts[gci]
	if d.nodes == nil || len(d.ids) < batch.nrows {
		return false, 0, .Done
	}
	if batch.nrows == 0 {
		return true, 0, .Done
	}

	hint := &run.prog.plan.hints.column_agg
	for asp in hint.aggs {
		#partial switch asp.kind {
		case .Count_Star, .Count, .Sum, .Avg, .Min, .Max:
		case: return false, 0, .Done
		}
	}

	gt := &run.groups
	when ODIN_TEST {
		bypass_min_rows := run.dict_bypass_min_rows if run.dict_bypass_min_rows > 0 else u64(DICT_BYPASS_MIN_ROWS)
		bypass_check_min := run.dict_bypass_check_min if run.dict_bypass_check_min > 0 else 8192
		bypass_check_mask := (bypass_check_min - 1) if (run.dict_bypass_check_min > 0 && (bypass_check_min & (bypass_check_min - 1)) == 0) else 1023
	} else {
		bypass_min_rows :: u64(DICT_BYPASS_MIN_ROWS)
		bypass_check_min :: 8192
		bypass_check_mask :: 1023
	}
	if run.ec.join_expanded >= bypass_min_rows && u64(len(gt.entries)) * 5 > run.ec.join_expanded * 4 {
		return false, 0, .Done
	}

	n_sel := batch.nrows
	if batch.row_mask != nil {
		n_sel = 0
		#no_bounds_check for r in 0 ..< batch.nrows {
			if batch.row_mask[r] { n_sel += 1 }
		}
	}
	if n_sel == 0 {
		return true, 0, .Done
	}

	dict_len := len(d.nodes)
	if !(dict_len <= DICT_DENSE_MAX || (dict_len <= DICT_SPARSE_MAX && n_sel >= dict_len / 2)) {
		return false, 0, .Done
	}

	h := run.h
	alloc := query.heap_allocator(h)
	n_aggs := len(hint.aggs)
	use_dense := dict_len <= DICT_DENSE_MAX && n_sel >= DICT_DENSE_MIN_ROWS

	dense: []i32
	defer delete(dense, alloc)
	sparse: []Dict_Hash_Slot
	defer delete(sparse, alloc)

	if use_dense {
		dm, derr := make([]i32, dict_len + 1, alloc)
		if derr != nil {
			run.err_msg = "memory budget exceeded"
			return false, 0, .Exceeded
		}
		for &v in dm { v = -1 }
		dense = dm
	} else {
		cap := 32
		want_cap := min(max(n_sel * 2, 32), (dict_len + 1) * 2)
		for cap < want_cap && cap < (1 << 20) {
			cap <<= 1
		}
		sp, serr := make([]Dict_Hash_Slot, cap, alloc)
		if serr != nil {
			run.err_msg = "memory budget exceeded"
			return false, 0, .Exceeded
		}
		sparse = sp
	}

	partial_ids := make([dynamic]u32, alloc)
	defer delete(partial_ids)
	partial_accs := make([dynamic]Agg_Acc, alloc)
	defer {
		for &acc in partial_accs {
			destroy_agg_acc(h, &acc)
		}
		delete(partial_accs)
	}

	any_arg_held := false
	defer if any_arg_held {
		release_scratch_values(h, arg_scratch)
	}

	s := run.prog.stmt
	d_len_u32 := u32(dict_len)
	rows_seen := 0
	bypassed := false
	next_row := batch.nrows

	#no_bounds_check for r in 0 ..< batch.nrows {
		if batch.row_mask != nil && !batch.row_mask[r] {
			continue
		}
		if !tick_step(&run.ec) {
			return false, 0, run.ec.end
		}
		id := d.ids[r]
		if id != tape.DICT_NULL_ID && id >= d_len_u32 {
			run.err_msg = "column batch invalid dictionary id"
			return false, 0, .Failed
		}

		slot := -1
		if use_dense {
			di_idx := dict_len if id == tape.DICT_NULL_ID else int(id)
			slot = int(dense[di_idx])
			if slot < 0 {
				slot = len(partial_ids)
				dense[di_idx] = i32(slot)
			}
		} else {
			if len(partial_ids) * 4 >= len(sparse) * 3 {
				if !dict_sparse_grow(&sparse, len(sparse) * 2, alloc) {
					run.err_msg = "memory budget exceeded"
					return false, 0, .Exceeded
				}
			}
			mask := u32(len(sparse) - 1)
			at := dict_hash_u32(id) & mask
			for sparse[at].slot_p1 != 0 {
				if sparse[at].dict_id == id {
					slot = int(sparse[at].slot_p1 - 1)
					break
				}
				at = (at + 1) & mask
			}
			if slot < 0 {
				slot = len(partial_ids)
				sparse[at] = {dict_id = id, slot_p1 = u32(slot + 1)}
			}
		}

		if slot == len(partial_ids) {
			if _, aerr := append(&partial_ids, id); aerr != nil {
				run.err_msg = "memory budget exceeded"
				return false, 0, .Exceeded
			}
			if n_aggs > 0 {
				old_len := len(partial_accs)
				if rerr := resize(&partial_accs, old_len + n_aggs); rerr != nil {
					run.err_msg = "memory budget exceeded"
					return false, 0, .Exceeded
				}
				for ai in 0 ..< n_aggs {
					partial_accs[old_len + ai].spec = {kind = s.aggregates[ai].kind}
				}
			}
		}

		if aend := read_batch_agg_args(run, batch, hint, agg_idx, r, arg_scratch, &any_arg_held); aend != .Done {
			return false, 0, aend
		}

		base_acc := slot * n_aggs
		for ai in 0 ..< n_aggs {
			if uend := update_agg_acc(run, &partial_accs[base_acc + ai], arg_scratch[ai], query.ABSENT); uend != .Done {
				return false, 0, uend
			}
		}
		if any_arg_held {
			release_scratch_values(h, arg_scratch)
			any_arg_held = false
		}

		run.ec.join_expanded += 1
		rows_seen += 1
		if run.ec.join_expanded >= bypass_min_rows && rows_seen >= bypass_check_min && (rows_seen & bypass_check_mask) == 0 {
			if len(partial_ids) * 5 > rows_seen * 4 {
				bypassed = true
				next_row = r + 1
				break
			}
		}
	}

	// Flush accumulated per-dictionary partial groups into global `Group_Table` once per distinct dict ID.
	key_arr: [1]query.Value = {query.ABSENT}
	defer if key_arr[0].held {
		query.release(h, key_arr[0])
	}
	for id, slot in partial_ids {
		kv := query.NULL
		if id != tape.DICT_NULL_ID {
			kend: query.Run_End
			kv, kend = column_batch_scalar_node(run, batch.format, batch.src, d.nodes[id])
			if kend != .Done {
				return false, 0, kend
			}
			if kv.kind == .Absent {
				kv = query.NULL
			}
		}
		key_arr[0] = kv
		vh, hst := query.hash(h, kv)
		if hst != .Ok {
			return false, 0, map_heap_end(h)
		}
		kh := spell.mix64((u64(0x9e3779b97f4a7c15) ~ h.seed) ~ vh)
		gi, fend := group_find(run, gt, kh, key_arr[:])
		if fend != .Done {
			return false, 0, fend
		}
		if gi < 0 {
			if dend := detach_borrowed_scalar(h, &key_arr[0]); dend != .Done {
				return false, 0, dend
			}
			sample, send := column_batch_sample_row(run, batch.names, group_idx, key_arr[:])
			if send != .Done {
				return false, 0, send
			}
			tuple := [1]query.Value{sample}
			gi, send = group_create(run, s, gt, kh, key_arr[:], tuple[:])
			query.release(h, sample)
			if key_arr[0].held {
				query.release(h, key_arr[0])
			}
			key_arr[0] = query.ABSENT
			if send != .Done {
				return false, 0, send
			}
		} else {
			if key_arr[0].held {
				query.release(h, key_arr[0])
			}
			key_arr[0] = query.ABSENT
		}
		entry := &gt.entries[gi]
		base_acc := slot * n_aggs
		for &dacc, ai in entry.aggs {
			if mend := merge_partial_dict_acc(run, &dacc, &partial_accs[base_acc + ai]); mend != .Done {
				return false, 0, mend
			}
		}
	}

	return !bypassed, next_row, .Done
}

feed_column_batch :: proc(run: ^Run, batch: ^tape.Column_Batch) -> query.Run_End {
	h := run.h
	s := run.prog.stmt
	hint := &run.prog.plan.hints.column_agg
	if !hint.active || batch == nil || batch.format == nil || batch.nrows < 0 || (batch.row_mask != nil && len(batch.row_mask) < batch.nrows) {
		run.err_msg = "column batch feed unavailable"
		return .Failed
	}
	alloc := query.heap_allocator(h)
	run.ec.rows = nil
	run.ec.agg_vals = nil
	run.ec.select_vals = nil

	group_idx_buf: [16]int = ---
	group_idx, group_idx_heap, gierr := batch_scratch(group_idx_buf[:], len(hint.group_cols), alloc)
	if gierr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(group_idx_heap, alloc)
	for gc, i in hint.group_cols {
		ci := column_batch_resolve(batch, gc.name, gc.ci)
		if ci < 0 || ci >= len(batch.cols) || len(batch.cols[ci]) < batch.nrows {
			run.err_msg = "column batch missing group column"
			return .Failed
		}
		group_idx[i] = ci
	}

	agg_idx_buf: [16]int = ---
	agg_idx, agg_idx_heap, aierr := batch_scratch(agg_idx_buf[:], len(hint.aggs), alloc)
	if aierr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(agg_idx_heap, alloc)
	for asp, i in hint.aggs {
		if asp.kind == .Count_Star {
			agg_idx[i] = -1
			continue
		}
		ci := column_batch_resolve(batch, asp.column, asp.ci)
		if ci < 0 || ci >= len(batch.cols) || len(batch.cols[ci]) < batch.nrows {
			run.err_msg = "column batch missing aggregate column"
			return .Failed
		}
		agg_idx[i] = ci
	}

	key_buf: [16]query.Value = ---
	key_scratch, key_heap, kerr := batch_scratch(key_buf[:], len(group_idx), alloc)
	if kerr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(key_heap, alloc)
	for &kv in key_scratch {
		kv = query.ABSENT
	}

	arg_buf: [16]query.Value = ---
	arg_scratch, arg_heap, aerr := batch_scratch(arg_buf[:], len(agg_idx), alloc)
	if aerr != nil {
		run.err_msg = "memory budget exceeded"
		return .Exceeded
	}
	defer delete(arg_heap, alloc)
	for &av0 in arg_scratch {
		av0 = query.ABSENT
	}

	any_key_held := false
	any_arg_held := false
	defer {
		if any_arg_held {
			release_scratch_values(h, arg_scratch)
		}
		if any_key_held {
			release_scratch_values(h, key_scratch)
		}
	}

	gt := &run.groups
	dict_done, start_row, dict_end := try_feed_dict_partial(run, batch, group_idx, agg_idx, arg_scratch)
	if dict_end != .Done {
		return dict_end
	}
	if dict_done {
		return .Done
	}

	for r in start_row ..< batch.nrows {
		if batch.row_mask != nil && !batch.row_mask[r] {
			continue
		}
		if !tick_step(&run.ec) {
			return run.ec.end
		}
		run.ec.join_expanded += 1
		kh := u64(0x9e3779b97f4a7c15) ~ h.seed
		for ci, gi2 in group_idx {
			kv, kend := column_batch_scalar(run, batch, ci, r)
			if kend != .Done {
				return kend
			}
			if kv.kind == .Absent {
				kv = query.NULL
			}
			key_scratch[gi2] = kv
			if kv.held {
				any_key_held = true
			}
			vh, hst := query.hash(h, kv)
			if hst != .Ok {
				return map_heap_end(h)
			}
			kh = spell.mix64(kh ~ vh)
		}
		if aend := read_batch_agg_args(run, batch, hint, agg_idx, r, arg_scratch, &any_arg_held); aend != .Done {
			return aend
		}
		gi, fend := group_find(run, gt, kh, key_scratch)
		if fend != .Done {
			return fend
		}
		if gi < 0 {
			for &kv in key_scratch {
				if dend := detach_borrowed_scalar(h, &kv); dend != .Done {
					return dend
				}
				if kv.held {
					any_key_held = true
				}
			}
			sample, send := column_batch_sample_row(run, batch.names, group_idx, key_scratch)
			if send != .Done {
				return send
			}
			tuple := [1]query.Value{sample}
			gi, send = group_create(run, s, gt, kh, key_scratch, tuple[:])
			query.release(h, sample)
			if any_key_held {
				release_scratch_values(h, key_scratch)
				any_key_held = false
			}
			if send != .Done {
				return send
			}
		}
		entry := &gt.entries[gi]
		for &acc, ai in entry.aggs {
			if uend := update_agg_acc(run, &acc, arg_scratch[ai], query.ABSENT); uend != .Done {
				return uend
			}
			// MIN/MAX may have stored the borrowed batch scalar; copy it now
			// (only on a win, mirroring the generic path's detach-on-win).
			if (hint.aggs[ai].kind == .Min || hint.aggs[ai].kind == .Max) && acc.has_val && !acc.ext_val.held {
				if dend := detach_borrowed_scalar(h, &acc.ext_val); dend != .Done {
					return dend
				}
			}
		}
		if any_arg_held {
			release_scratch_values(h, arg_scratch)
			any_arg_held = false
		}
		if any_key_held {
			release_scratch_values(h, key_scratch)
			any_key_held = false
		}
	}
	return .Done
}
