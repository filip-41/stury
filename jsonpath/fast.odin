package jsonpath

import "core:strings"
import "stury:lib/query"

// Direct zero-frame fast paths for `!has_steps` queries (with or without normalized paths) and shared static stepping.

@(private)
Fast_Shape :: enum u8 {
	General,
	Static_Chain,   // all segments are single-selector `.Child` (`.Name` or `.Index`)
	Wildcard_Chain, // static prefix, single `.Child` `.Wildcard`, static suffix
	Filter_Chain,   // static prefix, single `.Child` `.Filter` (simple expr), static suffix
}

@(private)
is_static_seg :: #force_inline proc "contextless" (seg: Segment) -> bool {
	if seg.kind != .Child || len(seg.selectors) != 1 {
		return false
	}
	k := seg.selectors[0].kind
	return k == .Name || k == .Index
}

@(private)
classify_fast_shape :: proc "contextless" (segs: []Segment) -> (Fast_Shape, int) {
	split := -1
	for seg, i in segs {
		if !is_static_seg(seg) {
			split = i
			break
		}
	}
	if split < 0 {
		return .Static_Chain, len(segs)
	}
	seg := segs[split]
	if seg.kind != .Child || len(seg.selectors) != 1 {
		return .General, 0
	}
	sel := seg.selectors[0]
	if sel.kind != .Wildcard && sel.kind != .Filter {
		return .General, 0
	}
	for tail in segs[split + 1:] {
		if !is_static_seg(tail) {
			return .General, 0
		}
	}
	if sel.kind == .Wildcard {
		return .Wildcard_Chain, split
	}
	if sel.filter != nil && is_simple_bool_expr(sel.filter) {
		return .Filter_Chain, split
	}
	return .General, 0
}

// Applies one `.Name` or `.Index` selector to `cur` without releasing `cur`.
@(private)
step_static_once_idx :: #force_inline proc(h: ^query.Heap, cur: query.Value, sel: Selector) -> (next: query.Value, norm_idx: i64, found: bool, end: Run_End) {
	vtype := query.type_of(cur)
	if h.tainted {
		return query.ABSENT, 0, false, .Tainted
	}
	st: query.Status
	if sel.kind == .Name {
		if vtype != .Object {
			return query.ABSENT, 0, false, .Done
		}
		next, st = query.member(h, cur, sel.name)
	} else {
		if vtype != .Array {
			return query.ABSENT, 0, false, .Done
		}
		norm_idx = sel.index
		if sel.index < 0 {
			arr_len := i64(query.length_of(h, cur))
			if h.tainted {
				return query.ABSENT, 0, false, .Tainted
			}
			norm_idx = arr_len + sel.index
			if norm_idx < 0 || norm_idx >= arr_len {
				return query.ABSENT, 0, false, .Done
			}
		} else if sel.index > i64(max(int)) {
			return query.ABSENT, 0, false, .Done
		}
		next, st = query.element(h, cur, int(norm_idx))
	}
	if h.tainted || st != .Ok {
		query.release(h, next)
		return query.ABSENT, 0, false, .Tainted if h.tainted else status_to_end(h)
	}
	if next.kind == .Absent {
		return query.ABSENT, 0, false, .Done
	}
	return next, norm_idx, true, .Done
}

@(private)
step_static_once :: #force_inline proc(h: ^query.Heap, cur: query.Value, sel: Selector) -> (next: query.Value, found: bool, end: Run_End) {
	next, _, found, end = step_static_once_idx(h, cur, sel)
	return
}

// Evaluates a slice of static single-selector `.Child` (`.Name`/`.Index`) segments in place.
// When `owns_start` is true, `start` is always consumed (either returned in `val` or released on miss/error).
// When `owns_start` is false, `start` is never released and returned `val` is owned when `found`.
@(private)
eval_static_chain_fast :: proc(h: ^query.Heap, start: query.Value, segs: []Segment, owns_start: bool) -> (val: query.Value, found: bool, end: Run_End) {
	cur := start
	owned := owns_start
	for seg in segs {
		next, ok, hop_end := step_static_once(h, cur, seg.selectors[0])
		if owned {
			query.release(h, cur)
		}
		if hop_end != .Done || !ok {
			return query.ABSENT, false, hop_end
		}
		cur, owned = next, true
	}
	if !owned {
		cur = query.retain(cur)
	}
	return cur, true, .Done
}

// Same as `eval_static_chain_fast`, also appending normalized path segments directly to `path_buf`.
@(private = "file")
eval_static_chain_path :: proc(h: ^query.Heap, start: query.Value, segs: []Segment, owns_start: bool, path_buf: ^strings.Builder) -> (val: query.Value, found: bool, end: Run_End) {
	cur := start
	owned := owns_start
	for seg in segs {
		sel := seg.selectors[0]
		next, norm_idx, ok, hop_end := step_static_once_idx(h, cur, sel)
		if owned {
			query.release(h, cur)
		}
		if hop_end != .Done || !ok {
			return query.ABSENT, false, hop_end
		}
		aerr := append_norm_name(path_buf, sel.name) if sel.kind == .Name else append_norm_index(path_buf, norm_idx)
		if aerr != nil {
			query.release(h, next)
			return query.ABSENT, false, .Exceeded
		}
		cur, owned = next, true
	}
	if !owned {
		cur = query.retain(cur)
	}
	return cur, true, .Done
}

@(private)
fast_emit :: #force_inline proc(h: ^query.Heap, val: query.Value, norm_path: string, emit: Emit_Proc, data: rawptr) -> Run_End {
	if h.tainted || query.value_has_partial(val) {
		query.release(h, val)
		h.tainted = true
		return .Tainted
	}
	cont := emit(data, val, norm_path)
	if h.tainted {
		return .Tainted
	}
	return .Done if cont else .Stopped
}

@(private)
run_fast_path :: proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr) -> Run_End {
	if run.opts.want_paths {
		return run_fast_path_mode(run, root, emit, data, true)
	}
	return run_fast_path_mode(run, root, emit, data, false)
}

@(private = "file")
run_fast_path_mode :: proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr, $WANT_PATHS: bool) -> Run_End {
	h := run.h
	segs := run.prog.root.segments
	when WANT_PATHS {
		strings.builder_reset(&run.path_buf)
		if _, aerr := append(&run.path_buf.buf, '$'); aerr != nil {
			return .Exceeded
		}
	}

	if run.fast_shape == .Static_Chain {
		when WANT_PATHS {
			val, found, end := eval_static_chain_path(h, root, segs, false, &run.path_buf)
			if end != .Done || !found {
				return end
			}
			return fast_emit(h, val, strings.to_string(run.path_buf), emit, data)
		} else {
			val, found, end := eval_static_chain_fast(h, root, segs, false)
			if end != .Done || !found {
				return end
			}
			return fast_emit(h, val, "", emit, data)
		}
	}

	prefix := segs[:run.split_idx]
	suffix := segs[run.split_idx + 1:]
	cont_val := root
	owns_cont := false
	if len(prefix) > 0 {
		found: bool
		end: Run_End
		when WANT_PATHS {
			cont_val, found, end = eval_static_chain_path(h, root, prefix, false, &run.path_buf)
		} else {
			cont_val, found, end = eval_static_chain_fast(h, root, prefix, false)
		}
		if end != .Done || !found {
			return end
		}
		owns_cont = true
	}
	defer if owns_cont {
		query.release(h, cont_val)
	}
	vtype := query.type_of(cont_val)
	if h.tainted {
		return .Tainted
	}
	if vtype != .Array && vtype != .Object {
		return .Done
	}
	cur, st := query.cursor_open(h, cont_val)
	defer query.cursor_close(&cur)
	if h.tainted || st != .Ok {
		return .Tainted if h.tainted else status_to_end(h)
	}
	is_obj := vtype == .Object
	when WANT_PATHS {
		base_len := len(run.path_buf.buf)
		elem_idx: i64 = 0
	}

	if run.fast_shape == .Wildcard_Chain {
		for {
			key, child, more, cst := query.cursor_next(h, &cur)
			if h.tainted || cst != .Ok {
				if is_obj {
					query.release(h, key)
				}
				query.release(h, child)
				return .Tainted if h.tainted else status_to_end(h)
			}
			if !more {
				return .Tainted if h.tainted else .Done
			}
			when WANT_PATHS {
				non_zero_resize(&run.path_buf.buf, base_len)
				aerr := append_norm_name(&run.path_buf, query.text_of(key)) if is_obj else append_norm_index(&run.path_buf, elem_idx)
				elem_idx += 1
				if is_obj {
					query.release(h, key)
				}
				if aerr != nil {
					query.release(h, child)
					return .Exceeded
				}
			} else {
				if is_obj {
					query.release(h, key)
				}
			}
			leaf := child
			if len(suffix) > 0 {
				found: bool
				end: Run_End
				when WANT_PATHS {
					leaf, found, end = eval_static_chain_path(h, child, suffix, true, &run.path_buf)
				} else {
					leaf, found, end = eval_static_chain_fast(h, child, suffix, true)
				}
				if end != .Done {
					return end
				}
				if !found {
					continue
				}
			}
			path_str := strings.to_string(run.path_buf) when WANT_PATHS else ""
			if end := fast_emit(h, leaf, path_str, emit, data); end != .Done {
				return end
			}
		}
	}

	// `.Filter_Chain`
	pred := segs[run.split_idx].selectors[0].filter
	m := Machine{run = run, h = h, root = root}
	for {
		key, child, more, cst := query.cursor_next(h, &cur)
		if h.tainted || cst != .Ok {
			if is_obj {
				query.release(h, key)
			}
			query.release(h, child)
			return .Tainted if h.tainted else status_to_end(h)
		}
		if !more {
			return .Tainted if h.tainted else .Done
		}
		when WANT_PATHS {
			cur_idx := elem_idx
			elem_idx += 1
		}
		hit, ok := eval_simple_bool(&m, pred, child)
		if !ok {
			if is_obj {
				query.release(h, key)
			}
			query.release(h, child)
			return m.end
		}
		if !hit {
			if is_obj {
				query.release(h, key)
			}
			query.release(h, child)
			continue
		}
		when WANT_PATHS {
			non_zero_resize(&run.path_buf.buf, base_len)
			aerr := append_norm_name(&run.path_buf, query.text_of(key)) if is_obj else append_norm_index(&run.path_buf, cur_idx)
			if is_obj {
				query.release(h, key)
			}
			if aerr != nil {
				query.release(h, child)
				return .Exceeded
			}
		} else {
			if is_obj {
				query.release(h, key)
			}
		}
		leaf := child
		if len(suffix) > 0 {
			found: bool
			end: Run_End
			when WANT_PATHS {
				leaf, found, end = eval_static_chain_path(h, child, suffix, true, &run.path_buf)
			} else {
				leaf, found, end = eval_static_chain_fast(h, child, suffix, true)
			}
			if end != .Done {
				return end
			}
			if !found {
				continue
			}
		}
		path_str := strings.to_string(run.path_buf) when WANT_PATHS else ""
		if end := fast_emit(h, leaf, path_str, emit, data); end != .Done {
			return end
		}
	}
}
