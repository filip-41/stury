package jsonpath

import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/query"

// Direct zero-frame fast paths for `!has_steps` queries (with or without normalized paths) and shared static stepping.

@(private)
Fast_Shape :: enum u8 {
	General,
	Static_Chain,   // all segments are single-selector `.Child` (`.Name` or `.Index`)
	Wildcard_Chain, // static prefix, single `.Child` `.Wildcard`, static suffix
	Filter_Chain,   // static prefix, single `.Child` `.Filter` (simple expr), static suffix
	Slice_Chain,    // static prefix, single `.Child` `.Slice`, static suffix
	Descend_Name,   // static prefix, single `.Descendant` `.Name`, static suffix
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
	if len(seg.selectors) != 1 {
		return .General, 0
	}
	sel := seg.selectors[0]
	if seg.kind == .Descendant {
		if sel.kind != .Name {
			return .General, 0
		}
		for tail in segs[split + 1:] {
			if !is_static_seg(tail) {
				return .General, 0
			}
		}
		return .Descend_Name, split
	}
	if sel.kind != .Wildcard && sel.kind != .Filter && sel.kind != .Slice {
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
	if sel.kind == .Slice {
		return .Slice_Chain, split
	}
	if sel.filter != nil && is_simple_bool_expr(sel.filter) {
		return .Filter_Chain, split
	}
	return .General, 0
}

// Applies one `.Name` or `.Index` selector to `cur` without releasing `cur`.
@(private = "file")
step_static_once_idx :: #force_inline proc(h: ^query.Heap, cur: query.Value, sel: Selector) -> (next: query.Value, norm_idx: i64, found: bool, end: Run_End) {
	vtype := query.type_of(cur)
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
			if h.tainted || h.err.kind != .None {
				return query.ABSENT, 0, false, status_to_end(h)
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
	if len(segs) == 0 {
		return start if owns_start else query.retain(start), true, .Done
	}
	// Fast tape-node walk: stays in `tape.Node_Index` across all hops, skipping per-hop refcount churn.
	if start.kind == .Node {
		d := (^query.Doc_Block)(start.p)
		if d.doc.format == nil || d.doc.format.dups != .Group {
			defer if owns_start {
				query.release(h, start)
			}
			r := tape.Reader{doc = &d.doc, index = &d.index}
			nodes := d.doc.nodes
			at := tape.Node_Index(start.n)
			for seg in segs {
				if int(at) >= len(nodes) {
					return query.ABSENT, false, .Done
				}
				sel := seg.selectors[0]
				p: tape.Presence
				if sel.kind == .Name {
					if nodes[at].kind != .Object {
						return query.ABSENT, false, .Done
					}
					at, p = tape.member(r, at, sel.name)
				} else {
					if nodes[at].kind != .Array {
						return query.ABSENT, false, .Done
					}
					idx := sel.index
					if idx < 0 {
						arr_len, lp, lerr := tape.length(r, at, query.heap_allocator(h))
						if lerr != nil {
							return query.ABSENT, false, .Exceeded
						}
						if lp == .Not_Loaded {
							h.tainted = true
							return query.ABSENT, false, .Tainted
						}
						idx = i64(arr_len) + idx
						if idx < 0 || idx >= i64(arr_len) {
							return query.ABSENT, false, .Done
						}
					} else if idx > i64(max(int)) {
						return query.ABSENT, false, .Done
					}
					at, p = tape.element(r, at, int(idx))
				}
				if p != .Found {
					if p == .Not_Loaded {
						h.tainted = true
						return query.ABSENT, false, .Tainted
					}
					return query.ABSENT, false, .Done
				}
			}
			v, st := query.node_at(h, d, at)
			if h.tainted || st != .Ok {
				query.release(h, v)
				return query.ABSENT, false, .Tainted if h.tainted else status_to_end(h)
			}
			return v, true, .Done
		}
	}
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
run_fast_path :: proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr) -> (end: Run_End, handled: bool) {
	if run.fast_shape == .Static_Chain {
		h := run.h
		segs := run.prog.root.segments
		if !run.opts.want_paths {
			val, found, e := eval_static_chain_fast(h, root, segs, false)
			if e != .Done || !found {
				return e, true
			}
			return fast_emit(h, val, "", emit, data), true
		}
		strings.builder_reset(&run.path_buf)
		if _, aerr := append(&run.path_buf.buf, '$'); aerr != nil {
			return .Exceeded, true
		}
		val, found, e := eval_static_chain_path(h, root, segs, false, &run.path_buf)
		if e != .Done || !found {
			return e, true
		}
		return fast_emit(h, val, strings.to_string(run.path_buf), emit, data), true
	}
	if run.fast_shape == .Descend_Name {
		if run.opts.want_paths {
			return .Done, false
		}
		return run_fast_descend_name(run, root, emit, data)
	}
	if run.opts.want_paths {
		return run_fast_path_mode(run, root, emit, data, true), true
	}
	return run_fast_path_mode(run, root, emit, data, false), true
}

@(private = "file")
run_fast_path_mode :: #force_no_inline proc(run: ^Run, root: query.Value, emit: Emit_Proc, data: rawptr, $WANT_PATHS: bool) -> Run_End {
	h := run.h
	segs := run.prog.root.segments
	when WANT_PATHS {
		strings.builder_reset(&run.path_buf)
		if _, aerr := append(&run.path_buf.buf, '$'); aerr != nil {
			return .Exceeded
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
	if run.fast_shape == .Slice_Chain {
		return run_fast_slice_loop(run, h, cont_val, vtype, segs[run.split_idx].selectors[0], suffix, emit, data, WANT_PATHS)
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
	if run.fast_shape == .Wildcard_Chain {
		return run_fast_chain_loop(run, h, root, &cur, is_obj, suffix, nil, emit, data, WANT_PATHS, false)
	}
	return run_fast_chain_loop(run, h, root, &cur, is_obj, suffix, segs[run.split_idx].selectors[0].filter, emit, data, WANT_PATHS, true)
}

@(private = "file")
run_fast_slice_loop :: proc(
	run: ^Run,
	h: ^query.Heap,
	cont_val: query.Value,
	vtype: query.Type,
	sel: Selector,
	suffix: []Segment,
	emit: Emit_Proc,
	data: rawptr,
	$WANT_PATHS: bool,
) -> Run_End {
	step_v := sel.step if sel.has_step else i64(1)
	if step_v == 0 || vtype != .Array {
		return .Done
	}
	n := i64(query.length_of(h, cont_val))
	if h.tainted || h.err.kind != .None {
		return status_to_end(h)
	}
	raw_start := sel.start if sel.has_start else (i64(0) if step_v >= 0 else n - 1)
	raw_end := sel.end if sel.has_end else (n if step_v >= 0 else -n - 1)
	n_start := raw_start if raw_start >= 0 else n + raw_start
	n_end := raw_end if raw_end >= 0 else n + raw_end
	lo_lim := i64(0) if step_v > 0 else i64(-1)
	hi_lim := n if step_v > 0 else n - 1
	idx := clamp(n_start, lo_lim, hi_lim)
	bound := clamp(n_end, lo_lim, hi_lim)

	when WANT_PATHS {
		base_len := len(run.path_buf.buf)
	}
	for (idx < bound) if step_v > 0 else (idx > bound) {
		cur_idx := idx
		idx += step_v
		child, st := query.element(h, cont_val, int(cur_idx))
		if h.tainted || st != .Ok {
			query.release(h, child)
			return .Tainted if h.tainted else status_to_end(h)
		}
		if child.kind == .Absent {
			continue
		}
		when WANT_PATHS {
			non_zero_resize(&run.path_buf.buf, base_len)
			if aerr := append_norm_index(&run.path_buf, cur_idx); aerr != nil {
				query.release(h, child)
				return .Exceeded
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
	return .Tainted if h.tainted else .Done
}

@(private = "file")
run_fast_chain_loop :: #force_inline proc(
	run: ^Run,
	h: ^query.Heap,
	root: query.Value,
	cur: ^query.Cursor,
	is_obj: bool,
	suffix: []Segment,
	pred: ^Expr,
	emit: Emit_Proc,
	data: rawptr,
	$WANT_PATHS: bool,
	$IS_FILTER: bool,
) -> Run_End {
	when WANT_PATHS {
		base_len := len(run.path_buf.buf)
		elem_idx: i64 = 0
		// Pre-format purely named static suffixes once per run so hot wildcard/filter loops copy one span per match.
		suf_buf: [128]u8 = ---
		suf_len := 0
		has_static_suf := len(suffix) > 0
		for seg in suffix {
			if seg.selectors[0].kind != .Name {
				has_static_suf = false
				break
			}
			nm := seg.selectors[0].name
			if suf_len + len(nm) + 4 > len(suf_buf) {
				has_static_suf = false
				break
			}
			#no_bounds_check for k in 0 ..< len(nm) {
				c := nm[k]
				if c < 0x20 || c == '\'' || c == '\\' {
					has_static_suf = false
					break
				}
			}
			if !has_static_suf {
				break
			}
			#no_bounds_check {
				suf_buf[suf_len] = '['
				suf_buf[suf_len + 1] = '\''
				copy(suf_buf[suf_len + 2:], nm)
				suf_buf[suf_len + 2 + len(nm)] = '\''
				suf_buf[suf_len + 3 + len(nm)] = ']'
			}
			suf_len += len(nm) + 4
		}
	}
	when IS_FILTER {
		m := Machine{run = run, h = h, root = root}
	}
	for {
		key, child, more, cst := query.cursor_next(h, cur)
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
		when IS_FILTER {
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
				if has_static_suf {
					leaf, found, end = eval_static_chain_fast(h, child, suffix, true)
					if end != .Done {
						return end
					}
					if !found {
						continue
					}
					cur_len := len(run.path_buf.buf)
					if cur_len + suf_len > cap(run.path_buf.buf) {
						if rerr := reserve(&run.path_buf.buf, max(cap(run.path_buf.buf) * 2, cur_len + suf_len)); rerr != nil {
							query.release(h, leaf)
							return .Exceeded
						}
					}
					non_zero_resize(&run.path_buf.buf, cur_len + suf_len)
					copy(run.path_buf.buf[cur_len:], suf_buf[:suf_len])
				} else {
					leaf, found, end = eval_static_chain_path(h, child, suffix, true, &run.path_buf)
					if end != .Done {
						return end
					}
					if !found {
						continue
					}
				}
			} else {
				leaf, found, end = eval_static_chain_fast(h, child, suffix, true)
				if end != .Done {
					return end
				}
				if !found {
					continue
				}
			}
		}
		path_str := strings.to_string(run.path_buf) when WANT_PATHS else ""
		if end := fast_emit(h, leaf, path_str, emit, data); end != .Done {
			return end
		}
	}
}
