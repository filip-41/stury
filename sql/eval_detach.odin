package sql

import "stury:lib/core/tape"
import "stury:lib/query"

// Partial-document pipeline detachment across `Name`, `Index`, `All`, `Slice`, and `Descend`
// steps so deferred pipelines (`CTE`, `ORDER BY`, `RIGHT`/`FULL` joins) detach only demanded
// subtrees instead of triggering unnecessary partial-node taints.

@(private = "file")
ensure_non_absent_child :: proc(h: ^query.Heap, child: query.Value, sub: ^query.Value, for_array: bool) -> (keep: bool, status: query.Status) {
	if sub.kind != .Absent {
		return true, .Ok
	}
	if child.kind == .Absent {
		if for_array {
			sub^ = query.NULL
			return true, .Ok
		}
		return false, .Ok
	}
	switch query.type_of(child) {
	case .Object:
		obj := query.make_object(h, 0) or_return
		sub^ = obj
		return true, .Ok
	case .Array:
		arr := query.make_array(h, 0) or_return
		sub^ = arr
		return true, .Ok
	case .Null, .Absent:
		sub^ = query.NULL
		return true, .Ok
	case .False, .True, .Number, .String, .Bytes:
		if !query.value_has_partial(child) {
			dv := query.detach_borrowed(h, child) or_return
			sub^ = dv
			return true, .Ok
		}
		sub^ = query.NULL
		return true, .Ok
	}
	sub^ = query.NULL
	return true, .Ok
}

@(private)
detach_row_for_pipeline :: proc(h: ^query.Heap, dem: query.Source_Demand, row: query.Value) -> (out: query.Value, status: query.Status) {
	if !query.value_has_partial(row) {
		return query.detach_borrowed(h, row)
	}
	if dem.mode == .None {
		return query.NULL, .Ok
	}
	if dem.mode == .Whole || len(dem.paths) == 0 {
		return query.detach_borrowed(h, row)
	}
	out = query.ABSENT
	defer if status != .Ok {
		query.release(h, out)
		out = query.ABSENT
	}
	for dp in dem.paths {
		if len(dp.steps) == 0 {
			if dp.grain == .Exists && query.value_has_partial(row) {
				if out.kind == .Absent {
					_ = ensure_non_absent_child(h, row, &out, for_array = true) or_return
				}
				continue
			}
			dv := query.detach_borrowed(h, row) or_return
			query.release(h, out)
			return dv, .Ok
		}
		merge_demanded_path(h, &out, row, dp.steps, dp.grain) or_return
	}
	if out.kind == .Absent {
		_ = ensure_non_absent_child(h, row, &out, for_array = true) or_return
	}
	return out, .Ok
}

@(private = "file")
merge_demanded_path :: proc(h: ^query.Heap, dst: ^query.Value, src: query.Value, steps: []tape.Step, grain: tape.Grain) -> query.Status {
	if len(steps) == 0 {
		if grain == .Exists && query.value_has_partial(src) {
			if dst.kind == .Absent {
				_ = ensure_non_absent_child(h, src, dst, for_array = true) or_return
			}
			return .Ok
		}
		dv := query.detach_borrowed(h, src) or_return
		query.release(h, dst^)
		dst^ = dv
		return .Ok
	}
	step := steps[0]
	rest := steps[1:]
	switch s in step {
	case tape.Name:
		if query.type_of(src) != .Object {
			return .Ok
		}
		child := query.member(h, src, string(s)) or_return
		defer query.release(h, child)
		if h.tainted {
			return .Error
		}
		if child.kind == .Absent {
			return .Ok
		}
		if dst.kind != .Object {
			obj := query.make_object(h, 4) or_return
			query.release(h, dst^)
			dst^ = obj
		}
		sub, sst := query.member(h, dst^, string(s))
		if sst != .Ok {
			return sst
		}
		if mst := merge_demanded_path(h, &sub, child, rest, grain); mst != .Ok {
			query.release(h, sub)
			return mst
		}
		keep, kerr := ensure_non_absent_child(h, child, &sub, for_array = false)
		if kerr != .Ok {
			query.release(h, sub)
			return kerr
		}
		if !keep {
			return .Ok
		}
		k, kst := query.text_value(h, string(s))
		if kst != .Ok {
			query.release(h, sub)
			return kst
		}
		return query.object_put(h, dst, k, sub)

	case tape.Index:
		if query.type_of(src) != .Array {
			return .Ok
		}
		idx := int(s)
		neg_idx := idx < 0
		arr_len := 0
		if neg_idx {
			arr_len = query.length_of(h, src)
			if h.tainted {
				return .Error
			}
			idx = arr_len + idx
			if idx < 0 || idx >= arr_len {
				return .Ok
			}
		}
		child := query.element(h, src, idx) or_return
		defer query.release(h, child)
		if h.tainted {
			return .Error
		}
		if child.kind == .Absent {
			return .Ok
		}
		if dst.kind != .Array {
			arr := query.make_array(h, max(arr_len, idx + 1)) or_return
			query.release(h, dst^)
			dst^ = arr
		}
		sub := query.ABSENT
		if idx < query.length_of(h, dst^) {
			est: query.Status
			sub, est = query.element(h, dst^, idx)
			if est != .Ok {
				return est
			}
		}
		if mst := merge_demanded_path(h, &sub, child, rest, grain); mst != .Ok {
			query.release(h, sub)
			return mst
		}
		_, kerr := ensure_non_absent_child(h, child, &sub, for_array = true)
		if kerr != .Ok {
			query.release(h, sub)
			return kerr
		}
		query.array_put(h, dst, idx, sub) or_return
		// Pad detached array to original length so negative indices remain invariant.
		if neg_idx && arr_len > 0 && query.length_of(h, dst^) < arr_len {
			query.array_put(h, dst, arr_len - 1, query.NULL) or_return
		}
		return .Ok

	case tape.Slice:
		if query.type_of(src) != .Array {
			return .Ok
		}
		if !query.value_has_partial(src) {
			dv := query.detach_borrowed(h, src) or_return
			query.release(h, dst^)
			dst^ = dv
			return .Ok
		}
		arr_len := query.length_of(h, src)
		if h.tainted {
			return .Error
		}
		neg_bound := s.lo < 0
		lo := int(s.lo)
		if lo < 0 { lo = max(0, arr_len + lo) }
		lo = min(lo, arr_len)
		hi := arr_len
		if hv, has_hi := s.hi.?; has_hi {
			if hv < 0 { neg_bound = true }
			hi = int(hv)
			if hi < 0 { hi = max(0, arr_len + hi) }
			hi = min(hi, arr_len)
		}
		if s.limit > 0 && hi - lo > int(s.limit) {
			hi = lo + int(s.limit)
		}
		if dst.kind != .Array {
			arr := query.make_array(h, max(arr_len if neg_bound else hi, 0)) or_return
			query.release(h, dst^)
			dst^ = arr
		}
		for idx in lo ..< hi {
			child := query.element(h, src, idx) or_return
			if h.tainted {
				query.release(h, child)
				return .Error
			}
			if child.kind == .Absent {
				continue
			}
			sub := query.ABSENT
			if idx < query.length_of(h, dst^) {
				est: query.Status
				sub, est = query.element(h, dst^, idx)
				if est != .Ok {
					query.release(h, child)
					return est
				}
			}
			mst := merge_demanded_path(h, &sub, child, rest, grain)
			if mst != .Ok {
				query.release(h, child)
				query.release(h, sub)
				return mst
			}
			_, kerr := ensure_non_absent_child(h, child, &sub, for_array = true)
			query.release(h, child)
			if kerr != .Ok {
				query.release(h, sub)
				return kerr
			}
			query.array_put(h, dst, idx, sub) or_return
		}
		if neg_bound && arr_len > 0 && query.length_of(h, dst^) < arr_len {
			query.array_put(h, dst, arr_len - 1, query.NULL) or_return
		}
		return .Ok

	case tape.All:
		if !query.value_has_partial(src) {
			dv := query.detach_borrowed(h, src) or_return
			query.release(h, dst^)
			dst^ = dv
			return .Ok
		}
		st := query.type_of(src)
		if st == .Array {
			if dst.kind != .Array {
				arr := query.make_array(h, query.length_of(h, src)) or_return
				query.release(h, dst^)
				dst^ = arr
			}
			cur := query.cursor_open(h, src) or_return
			defer query.cursor_close(&cur)
			if h.tainted {
				return .Error
			}
			idx := 0
			for {
				k, elem, more := query.cursor_next(h, &cur) or_return
				query.release(h, k)
				if h.tainted {
					query.release(h, elem)
					return .Error
				}
				if !more {
					break
				}
				sub := query.ABSENT
				if idx < query.length_of(h, dst^) {
					est: query.Status
					sub, est = query.element(h, dst^, idx)
					if est != .Ok {
						query.release(h, elem)
						return est
					}
				}
				mst := merge_demanded_path(h, &sub, elem, rest, grain)
				if mst != .Ok {
					query.release(h, elem)
					query.release(h, sub)
					return mst
				}
				_, kerr := ensure_non_absent_child(h, elem, &sub, for_array = true)
				query.release(h, elem)
				if kerr != .Ok {
					query.release(h, sub)
					return kerr
				}
				query.array_put(h, dst, idx, sub) or_return
				idx += 1
			}
			return .Ok
		}
		if st == .Object {
			if dst.kind != .Object {
				obj := query.make_object(h, query.length_of(h, src)) or_return
				query.release(h, dst^)
				dst^ = obj
			}
			cur := query.cursor_open(h, src) or_return
			defer query.cursor_close(&cur)
			if h.tainted {
				return .Error
			}
			for {
				k, val, more := query.cursor_next(h, &cur) or_return
				if h.tainted {
					query.release(h, k)
					query.release(h, val)
					return .Error
				}
				if !more {
					query.release(h, k)
					break
				}
				ks := query.text_of(k)
				sub, sst := query.member(h, dst^, ks)
				if sst != .Ok {
					query.release(h, k)
					query.release(h, val)
					return sst
				}
				mst := merge_demanded_path(h, &sub, val, rest, grain)
				if mst != .Ok {
					query.release(h, val)
					query.release(h, k)
					query.release(h, sub)
					return mst
				}
				keep, kerr := ensure_non_absent_child(h, val, &sub, for_array = false)
				query.release(h, val)
				if kerr != .Ok {
					query.release(h, k)
					query.release(h, sub)
					return kerr
				}
				if !keep {
					query.release(h, k)
					continue
				}
				dk, kst := query.text_value(h, ks)
				query.release(h, k)
				if kst != .Ok {
					query.release(h, sub)
					return kst
				}
				query.object_put(h, dst, dk, sub) or_return
			}
			return .Ok
		}

	case tape.Descend:
		// Recursive descent: detach whole subtree (taints cleanly on unkept partial nodes for whole-doc fallback).
		dv := query.detach_borrowed(h, src) or_return
		query.release(h, dst^)
		dst^ = dv
		return .Ok
	}
	return .Ok
}
