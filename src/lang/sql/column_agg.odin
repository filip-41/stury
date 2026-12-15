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
decode_batch_string_slow :: #force_no_inline proc(run: ^Run, format: ^tape.Format, src: []u8, n: tape.Node) -> (query.Value, Run_End) {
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
parse_batch_number_str :: #force_no_inline proc(run: ^Run, s: string) -> (query.Value, Run_End) {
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
column_batch_scalar :: #force_inline proc(run: ^Run, batch: ^tape.Column_Batch, col, row: int) -> (query.Value, Run_End) #no_bounds_check {
	return column_batch_scalar_node(run, batch.format, batch.src, batch.cols[col][row])
}

@(private, require_results)
column_batch_scalar_node :: #force_inline proc(run: ^Run, format: ^tape.Format, src: []u8, n: tape.Node) -> (query.Value, Run_End) {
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
detach_borrowed_scalar :: #force_inline proc(h: ^query.Heap, v: ^query.Value) -> Run_End {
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
column_batch_sample_row :: proc(run: ^Run, names: []string, group_idx: []int, keys: []query.Value) -> (query.Value, Run_End) {
	h := run.h
	obj, ost := query.make_object(h, len(group_idx))
	if ost != .Ok {
		return query.ABSENT, map_heap_end(h)
	}
	for ci, i in group_idx {
		if post := query.object_put(h, &obj, query.text_borrowed(names[ci]), query.retain(keys[i])); post != .Ok {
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

feed_column_batch :: proc(run: ^Run, batch: ^tape.Column_Batch) -> Run_End {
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
	for r in 0 ..< batch.nrows {
		if batch.row_mask != nil && !batch.row_mask[r] {
			continue
		}
		if !tick_step(&run.ec) {
			return run.ec.end
		}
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
		for asp, ai in hint.aggs {
			arg_scratch[ai] = query.ABSENT
			if asp.kind == .Count_Star {
				continue
			}
			av, aend := column_batch_scalar(run, batch, agg_idx[ai], r)
			if aend != .Done {
				return aend
			}
			arg_scratch[ai] = av
			if av.held {
				any_arg_held = true
			}
			if (asp.kind == .Sum || asp.kind == .Avg) && !is_sql_null(av) && query.type_of(av) != .Number {
				run.err_msg = "SUM/AVG requires numeric values"
				return .Failed
			}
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
