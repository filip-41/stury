package sql

import "base:runtime"
import "core:fmt"
import "stury:lib/core/tape"
import "stury:lib/query"

@(private)
ec_fail_unknown_col :: #force_no_inline proc(ec: ^Eval_Ctx, col: string) -> (query.Value, bool) {
	if ec.end == .Done {
		eval_ctx_destroy_err(ec)
		ec.end = .Failed
		msg := fmt.aprintf("unknown column: %s (pass --null-missing-columns to treat missing fields as NULL)", col, allocator = query.heap_allocator(ec.h))
		if len(msg) > 0 {
			ec.err_msg = msg
			ec.err_msg_owned = true
		} else {
			ec.err_msg = "unknown column"
		}
	}
	return query.ABSENT, false
}

@(private)
ec_fail_unbound_param :: #force_no_inline proc(ec: ^Eval_Ctx, name: string) -> (query.Value, bool) {
	if ec.end == .Done {
		eval_ctx_destroy_err(ec)
		ec.end = .Failed
		msg := fmt.aprintf("unbound SQL parameter '$%s'", name, allocator = query.heap_allocator(ec.h))
		if len(msg) > 0 {
			ec.err_msg = msg
			ec.err_msg_owned = true
		} else {
			ec.err_msg = "unbound SQL parameter"
		}
	}
	return query.ABSENT, false
}

@(private = "file")
ec_fail_ambiguous_col :: #force_no_inline proc(ec: ^Eval_Ctx, col: string) -> (query.Value, bool) {
	if ec.end == .Done {
		eval_ctx_destroy_err(ec)
		ec.end = .Failed
		msg := fmt.aprintf("ambiguous column: %s (qualify with table alias)", col, allocator = query.heap_allocator(ec.h))
		if len(msg) > 0 {
			ec.err_msg = msg
			ec.err_msg_owned = true
		} else {
			ec.err_msg = "ambiguous column (qualify with table alias)"
		}
	}
	return query.ABSENT, false
}

// Row path navigation (with O(1) `Tabular_Ext` column-offset cache) and embedded `~<lang>(...)` execution.

@(private)
run_embed_program :: proc(
	ec: ^Eval_Ctx,
	embed_idx: int,
	input: query.Value,
	max_outputs: u64,
	emit: query.Emit_Proc,
	emit_data: rawptr,
) -> query.Run_End {
	if ec.prog == nil || embed_idx < 0 || embed_idx >= len(ec.prog.embeds) {
		eval_ctx_destroy_err(ec)
		ec.end = .Failed
		ec.err_msg = "invalid embedded query reference"
		return .Failed
	}
	cap_d := query.effective_embed_depth(ec.max_embed_depth)
	if ec.embed_depth >= cap_d {
		eval_ctx_destroy_err(ec)
		ec.end = .Exceeded
		ec.err_msg = "embedded query nesting limit exceeded"
		return .Exceeded
	}
	ep := &ec.prog.embeds[embed_idx]
	if ep.provider.run == nil {
		eval_ctx_destroy_err(ec)
		ec.end = .Failed
		ec.err_msg = "embedded query provider missing runner"
		return .Failed
	}

	// Forward both `$params` and `--with`/URI aux tables into nested embedded queries (`sql -> ~sql`, `sql -> ~jq`).
	vars := ec.params
	var_stack: [16]query.Embed_Var
	var_heap: []query.Embed_Var
	defer if var_heap != nil {
		delete(var_heap, query.heap_allocator(ec.h))
	}
	if len(ec.aux) > 0 {
		need := len(ec.params) + len(ec.aux)
		buf: []query.Embed_Var
		if need <= len(var_stack) {
			buf = var_stack[:need]
		} else {
			herr: runtime.Allocator_Error
			var_heap, herr = make([]query.Embed_Var, need, query.heap_allocator(ec.h))
			if herr != nil {
				eval_ctx_destroy_err(ec)
				ec.end = .Exceeded
				ec.err_msg = "memory budget exceeded"
				return .Exceeded
			}
			buf = var_heap
		}
		n := 0
		for pv in ec.params {
			buf[n] = pv
			n += 1
		}
		for a in ec.aux {
			dup := false
			for i in 0 ..< len(ec.params) {
				if ec.params[i].is_aux && ec.params[i].name == a.name {
					dup = true
					break
				}
			}
			if !dup {
				buf[n] = {name = a.name, value = a.value, is_aux = true}
				n += 1
			}
		}
		vars = buf[:n]
	}

	rem, limited := ec_total_steps_left(ec)
	steps_ptr: ^u64 = &rem if limited else nil
	err_s := ""
	err_owned := false
	req := query.Embed_Run_Request{
		handle               = ep.handle,
		h                    = ec.h,
		input                = input,
		vars                 = vars,
		max_outputs          = max_outputs,
		steps_remaining      = steps_ptr,
		cancel               = ec.steps.cancel,
		embed_depth          = ec.embed_depth + 1,
		max_embed_depth      = cap_d,
		keep_origins         = ec.keep_origins,
		allow_partial_output = true,
		host                 = ec.embed_host,
		err_msg              = &err_s,
		err_msg_owned        = &err_owned,
	}
	eend := ep.provider.run(req, emit, emit_data)
	if limited {
		ec_restore_steps_left(ec, rem)
	}
	if ec.h.tainted {
		if err_owned && len(err_s) > 0 { delete(err_s, query.heap_allocator(ec.h)) }
		ec.end = .Tainted
		return .Tainted
	}
	switch eend {
	case .Done:
		if err_owned && len(err_s) > 0 { delete(err_s, query.heap_allocator(ec.h)) }
		return .Done
	case .Stopped:
		if err_owned && len(err_s) > 0 { delete(err_s, query.heap_allocator(ec.h)) }
		return .Stopped
	case .Tainted:
		if err_owned && len(err_s) > 0 { delete(err_s, query.heap_allocator(ec.h)) }
		ec.end = .Tainted
		return .Tainted
	case .Exceeded:
		eval_ctx_destroy_err(ec)
		ec.end = .Exceeded
		ec.err_msg = err_s if err_s != "" else "embedded query budget exceeded"
		ec.err_msg_owned = err_owned && err_s != ""
		return .Exceeded
	case .Failed:
		eval_ctx_destroy_err(ec)
		ec.end = .Failed
		ec.err_msg = err_s if err_s != "" else "embedded query failed"
		ec.err_msg_owned = err_owned && err_s != ""
		return .Failed
	}
	return .Done
}

@(private)
eval_embed_expr :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	target: query.Value
	if e.a != nil {
		tv, tok := eval_expr(ec, e.a)
		if !tok {
			return query.ABSENT, false
		}
		target = tv
	} else if len(ec.rows) > 0 {
		target = query.retain(ec.rows[0])
	} else {
		target = query.NULL
	}
	defer query.release(h, target)

	is_peg_null := e.embed_idx >= 0 && int(e.embed_idx) < len(ec.prog.embeds) &&
		ec.prog.embeds[e.embed_idx].lang == .Peg && is_sql_null(target)

	switch e.kind {
	case .Exists_Embed:
		if is_peg_null {
			return query.FALSE, true
		}
		Exists_Sink :: struct {
			h:   ^query.Heap,
			hit: bool,
		}
		sink := Exists_Sink{h = h}
		cb :: proc(d: rawptr, v: query.Value) -> bool {
			s := (^Exists_Sink)(d)
			query.release(s.h, v)
			s.hit = true
			return false
		}
		end := run_embed_program(ec, e.embed_idx, target, max_outputs = 1, emit = cb, emit_data = &sink)
		if end != .Done && end != .Stopped {
			return query.ABSENT, false
		}
		return query.bool_value(sink.hit), true

	case .Array_Embed:
		if is_peg_null {
			arr, ast := query.make_array(h, 0)
			if ast != .Ok {
				return ec_fail_heap(ec)
			}
			return arr, true
		}
		Arr_Sink :: struct {
			h:      ^query.Heap,
			arr:    query.Value,
			failed: bool,
		}
		arr, ast := query.make_array(h, 4)
		if ast != .Ok {
			return ec_fail_heap(ec)
		}
		sink := Arr_Sink{h = h, arr = arr}
		cb :: proc(d: rawptr, v: query.Value) -> bool {
			s := (^Arr_Sink)(d)
			// `query.append_owned` consumes `v` even on error (no extra release).
			if st := query.append_owned(s.h, &s.arr, v); st != .Ok {
				s.failed = true
				return false
			}
			return true
		}
		end := run_embed_program(ec, e.embed_idx, target, max_outputs = 0, emit = cb, emit_data = &sink)
		if sink.failed {
			query.release(h, sink.arr)
			return ec_fail_heap(ec)
		}
		if end != .Done && end != .Stopped {
			query.release(h, sink.arr)
			return query.ABSENT, false
		}
		return sink.arr, true

	case .Embed:
		if is_peg_null {
			return query.NULL, true
		}
		Scalar_Sink :: struct {
			h:     ^query.Heap,
			val:   query.Value,
			count: int,
		}
		sink := Scalar_Sink{h = h, val = query.NULL}
		cb :: proc(d: rawptr, v: query.Value) -> bool {
			s := (^Scalar_Sink)(d)
			s.count += 1
			if s.count == 1 {
				s.val = v
				return true
			}
			query.release(s.h, v)
			return false
		}
		end := run_embed_program(ec, e.embed_idx, target, max_outputs = 2, emit = cb, emit_data = &sink)
		if sink.count > 1 {
			query.release(h, sink.val)
			return ec_fail(ec, .Failed, "embedded ~<lang> in scalar position returned more than one value; wrap in ARRAY(...) or EXISTS(...)")
		}
		if end != .Done && end != .Stopped {
			query.release(h, sink.val)
			return query.ABSENT, false
		}
		if sink.count == 0 {
			return query.NULL, true
		}
		return sink.val, true

	case .Literal, .Param, .Path, .Unary, .Binary, .Is_Null, .Is_Bool, .In_List, .Between, .Like, .Case, .Cast, .Call, .Subquery, .In_Subquery, .Exists_Subquery:
	}
	return query.NULL, true
}

@(private = "file")
tab_resolve_col :: proc(doc: ^tape.Document, tbl: tape.Table, name: string, ci: bool) -> i32 {
	if doc.ext == nil {
		return -1
	}
	ext, is_tab := &doc.ext.format.(tape.Tabular_Ext)
	if !is_tab || int(tbl.keys_lo) + int(tbl.keys_n) > len(ext.keys) {
		return -1
	}
	keys := ext.keys[tbl.keys_lo:][:tbl.keys_n]
	stack: [256]u8 = ---
	ci_match := i32(-1)
	for ktok, ci_idx in keys {
		if ks, ok := tape.node_text(doc, ktok, stack[:]); ok {
			if ks == name {
				return i32(ci_idx)
			}
			if ci && ci_match < 0 && ascii_eq_fold(ks, name) {
				ci_match = i32(ci_idx)
			}
		} else {
			return -2
		}
	}
	return ci_match
}

// Looks up `name` in the cached unique-key `Tabular_Ext` table for `row_at`.
// Returns `hit = true` when handled by the tabular fast path (`found = true` -> valid `cell_at`).
@(private = "file")
tab_lookup_cell :: #force_inline proc(
	ec: ^Eval_Ctx,
	d: ^query.Doc_Block,
	row_at: tape.Node_Index,
	name: string,
	ci: bool,
) -> (cell_at: tape.Node_Index, hit: bool, found: bool) {
	if ec.tab_doc == nil || d != ec.tab_doc || row_at < ec.tab_tbl.first_row || row_at >= ec.tab_end {
		return 0, false, false
	}
	rn := d.doc.nodes[row_at]
	if rn.kind != .Object {
		return 0, false, false
	}
	col := i32(-2)
	nptr := rawptr(raw_data(name))
	nlen := len(name)
	#no_bounds_check for i in 0 ..< ec.tab_cache_n {
		entry := ec.tab_cache[i]
		if entry.name_ptr == nptr && entry.name_len == nlen && entry.ci == ci {
			col = entry.col_idx
			break
		}
	}
	if col == -2 && ec.tab_cache_n < len(ec.tab_cache) {
		col = tab_resolve_col(&d.doc, ec.tab_tbl, name, ci)
		if col != -2 {
			ec.tab_cache[ec.tab_cache_n] = {name_ptr = nptr, name_len = nlen, ci = ci, col_idx = col}
			ec.tab_cache_n += 1
		}
	}
	if col == -1 {
		return 0, true, false
	}
	if col < 0 {
		return 0, false, false
	}
	cells := min(int(rn.n) - 1, int(ec.tab_tbl.keys_n))
	if int(col) >= cells {
		// Column exists in this ragged table's schema, just absent on this narrower row -> NULL.
		return tape.NO_NODE, true, true
	}
	return row_at + 1 + tape.Node_Index(col), true, true
}

@(private = "file")
is_pos_int_col :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || s[0] < '1' || s[0] > '9' { return false }
	for i in 1 ..< len(s) {
		if s[i] < '0' || s[i] > '9' { return false }
	}
	return true
}

@(private = "file")
is_ragged_doc_col :: proc(ec: ^Eval_Ctx, row: query.Value, name: string, ci: bool) -> bool {
	if row.kind != .Node { return false }
	d := (^query.Doc_Block)(row.p)
	if d == nil || d.doc.ext == nil { return false }
	ext, is_tab := &d.doc.ext.format.(tape.Tabular_Ext)
	if !is_tab || len(ext.tables) == 0 || ext.tables[0].width != 0 { return false }
	if tab_resolve_col(&d.doc, ext.tables[0], name, ci) >= 0 {
		return true
	}
	// Streamed ragged DSV records parse one row per mini-document, so an extra positional column
	// like `"3"` on a later row may not be in an earlier narrow row's header keys yet.
	if d.doc.format != nil && d.doc.format.options == .Dsv && is_pos_int_col(name) {
		return true
	}
	return false
}

@(private = "file")
member_lookup :: proc(ec: ^Eval_Ctx, obj: query.Value, name: string, ci: bool) -> (val: query.Value, found: bool, ok: bool) {
	h := ec.h
	next, st := query.member(h, obj, name)
	if h.tainted {
		query.release(h, next)
		ec.end = .Tainted
		return query.ABSENT, false, false
	}
	if st != .Ok {
		query.release(h, next)
		_, _ = ec_fail_heap(ec)
		return query.ABSENT, false, false
	}
	if next.kind != .Absent {
		return next, true, true
	}
	if !ci {
		return query.NULL, false, true
	}
	// If `obj` is backed by a partial document, exact-case demand pruning may have skipped a differently-cased key.
	// Taint so the engine rebuilds the full document and retries.
	if query.value_has_partial(obj) {
		h.tainted = true
		ec.end = .Tainted
		return query.ABSENT, false, false
	}
	cur, cst := query.cursor_open(h, obj)
	if h.tainted {
		query.cursor_close(&cur)
		ec.end = .Tainted
		return query.ABSENT, false, false
	}
	if cst != .Ok {
		query.cursor_close(&cur)
		_, _ = ec_fail_heap(ec)
		return query.ABSENT, false, false
	}
	defer query.cursor_close(&cur)
	for {
		k, v, more, nst := query.cursor_next(h, &cur)
		if h.tainted {
			query.release(h, k)
			query.release(h, v)
			ec.end = .Tainted
			return query.ABSENT, false, false
		}
		if nst != .Ok {
			query.release(h, k)
			query.release(h, v)
			_, _ = ec_fail_heap(ec)
			return query.ABSENT, false, false
		}
		if !more {
			break
		}
		matched := ascii_eq_fold(query.text_of(k), name)
		query.release(h, k)
		if matched {
			return v, true, true
		}
		query.release(h, v)
	}
	return query.NULL, false, true
}

@(private = "file")
node_as_value :: #force_inline proc(
	ec: ^Eval_Ctx,
	d: ^query.Doc_Block,
	at: tape.Node_Index,
	borrow: bool,
) -> (query.Value, bool) {
	h := ec.h
	if !h.detach_scalars {
		t := d.doc.nodes[at]
		if t.kind == .Number || t.kind >= .Array ||
			(u8(t.kind) - u8(tape.Kind.Bytes) <= 2 && t.role != .Key && t.spelling & tape.SPELLING_DECODE == 0) {
			if !borrow {
				d.rc += 1
			}
			return {p = d, n = u32(at), kind = .Node, held = !borrow}, true
		}
		if !ec.keep_origins {
			#partial switch t.kind {
			case .Null:  return query.NULL, true
			case .False: return query.FALSE, true
			case .True:  return query.TRUE, true
			}
		}
	}
	v, vst := query.node_at(h, d, at)
	if vst != .Ok {
		return ec_fail_heap(ec)
	}
	return v, true
}

// Walks `steps` over `row` (shared by expression evaluation and `FROM table.path` navigation).
// `missing_col` is non-empty when a `.Name` lookup missed on a non-null row/object (never on unmatched LEFT JOIN NULL rows).
@(private)
eval_path_on_row :: proc(ec: ^Eval_Ctx, row: query.Value, steps: []tape.Step, step_ci: []bool = nil) -> (val: query.Value, found: bool, missing_col: string, ok: bool) {
	h := ec.h
	// Fast single-step member access without unnecessary retain/release of `row`.
	if len(steps) == 1 {
		if s, is_name := steps[0].(tape.Name); is_name {
			name := string(s)
			ci := len(step_ci) > 0 && step_ci[0]
			// O(1) cached column-offset lookup for unique-key `Tabular_Ext` rows (CSV/TSV/Arrow/Parquet),
			// and direct `tape.member` for plain complete `.Node` objects (JSON/NDJSON/YAML/CBOR).
			if row.kind == .Node {
				d := (^query.Doc_Block)(row.p)
				row_at := tape.Node_Index(row.n)
				if cell_at, hit, tab_found := tab_lookup_cell(ec, d, row_at, name, ci); hit {
					if !tab_found {
						return query.NULL, false, name, true
					}
					v, vok := node_as_value(ec, d, cell_at, borrow = false)
					return v, vok, "", vok
				}
				if d.doc.ext == nil && d.doc.partial == nil && d.doc.nodes[row_at].kind == .Object {
					child_at, pres := tape.member(tape.Reader{doc = &d.doc, index = &d.index}, row_at, name)
					if pres == .Found {
						v, vok := node_as_value(ec, d, child_at, borrow = false)
						return v, vok, "", vok
					}
					if !ci {
						return query.NULL, false, name, true
					}
				}
			}

			vt := query.type_of(row)
			if h.tainted {
				ec.end = .Tainted
				return query.ABSENT, false, "", false
			}
			if vt == .Absent || vt == .Null {
				return query.NULL, false, "", true
			}
			if vt != .Object {
				if ascii_eq_fold(name, "value") {
					return query.retain(row), true, "", true
				}
				return query.NULL, false, name, true
			}
			mv, mfound, mok := member_lookup(ec, row, name, ci)
			if !mok {
				return query.ABSENT, false, "", false
			}
			if !mfound {
				return query.NULL, false, name, true
			}
			return mv, true, "", true
		}
	}

	cur := query.retain(row)
	for step, si in steps {
		vt := query.type_of(cur)
		if h.tainted {
			query.release(h, cur)
			ec.end = .Tainted
			return query.ABSENT, false, "", false
		}
		if vt == .Absent || vt == .Null {
			query.release(h, cur)
			return query.NULL, false, "", true
		}
		next: query.Value
		#partial switch s in step {
		case tape.Name:
			sname := string(s)
			if vt != .Object {
				// Non-object rows (matching `SELECT *` -> `{"value": row}`) expose
				// themselves via the implicit `value` column on the first step.
				if si == 0 && ascii_eq_fold(sname, "value") {
					continue
				}
				query.release(h, cur)
				return query.NULL, false, sname if si == 0 else "", true
			}
			ci := si < len(step_ci) && step_ci[si]
			is_ragged_col := si == 0 && is_ragged_doc_col(ec, cur, sname, ci)
			mv, mfound, mok := member_lookup(ec, cur, sname, ci)
			query.release(h, cur)
			if !mok {
				return query.ABSENT, false, "", false
			}
			if !mfound {
				if is_ragged_col {
					return query.NULL, true, "", true
				}
				return query.NULL, false, sname if si == 0 else "", true
			}
			cur = mv
			continue
		case tape.Index:
			if vt != .Array {
				query.release(h, cur)
				return query.NULL, false, "", true
			}
			idx := int(s)
			if idx < 0 {
				arr_len := query.length_of(h, cur)
				if h.tainted {
					query.release(h, cur)
					ec.end = .Tainted
					return query.ABSENT, false, "", false
				}
				idx = arr_len + idx
				if idx < 0 || idx >= arr_len {
					query.release(h, cur)
					return query.NULL, false, "", true
				}
			}
			st: query.Status
			next, st = query.element(h, cur, idx)
			query.release(h, cur)
			if h.tainted {
				query.release(h, next)
				ec.end = .Tainted
				return query.ABSENT, false, "", false
			}
			if st != .Ok {
				query.release(h, next)
				_, _ = ec_fail_heap(ec)
				return query.ABSENT, false, "", false
			}
			if next.kind == .Absent {
				return query.NULL, false, "", true
			}
			cur = next
		case:
			query.release(h, cur)
			return query.NULL, false, "", true
		}
	}
	return cur, true, "", true
}

@(private)
eval_path :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	if e.alias_ref >= 0 {
		if e.alias_ref < len(ec.select_vals) {
			if ec.select_vals[e.alias_ref].kind != .Absent {
				return query.retain(ec.select_vals[e.alias_ref]), true
			}
			// Lazily evaluate and memoize SELECT aliases on first reference (preserves HAVING short-circuiting).
			if ec.select_stmt != nil && e.alias_ref < len(ec.select_stmt.items) {
				item := ec.select_stmt.items[e.alias_ref]
				if item.kind == .Expr && item.expr != nil {
					prev_stmt := ec.select_stmt
					prev_vals := ec.select_vals
					ec.select_stmt = nil
					ec.select_vals = nil
					v, vok := eval_expr(ec, item.expr)
					ec.select_stmt = prev_stmt
					ec.select_vals = prev_vals
					if !vok {
						return query.ABSENT, false
					}
					if v.kind == .Absent {
						v = query.NULL
					}
					ec.select_vals[e.alias_ref] = v
					return query.retain(v), true
				}
			}
		}
		return query.NULL, true
	}
	if e.table_idx >= 0 {
		src_rows := ec.outer_rows if e.is_outer else ec.rows
		if e.table_idx >= len(src_rows) {
			return query.NULL, true
		}
		if e.whole_row {
			v := src_rows[e.table_idx]
			return query.NULL if v.kind == .Absent else query.retain(v), true
		}
		val, found, missing_col, ok := eval_path_on_row(ec, src_rows[e.table_idx], e.steps, e.step_ci)
		if !ok {
			return query.ABSENT, false
		}
		if !found && !ec.permissive && missing_col != "" {
			query.release(ec.h, val)
			return ec_fail_unknown_col(ec, missing_col)
		}
		return val, true
	}
	// Unqualified outer-only lookup (e.g. `FROM UNNEST(items)` inside nested LATERAL).
	if e.is_outer {
		miss := ""
		saw_null_row := false
		for i := len(ec.outer_rows) - 1; i >= 0; i -= 1 {
			rt := query.type_of(ec.outer_rows[i])
			if rt == .Null || rt == .Absent { saw_null_row = true }
			val, found, missing_col, ok := eval_path_on_row(ec, ec.outer_rows[i], e.steps, e.step_ci)
			if !ok {
				return query.ABSENT, false
			}
			if found {
				return val, true
			}
			if miss == "" && missing_col != "" { miss = missing_col }
			query.release(ec.h, val)
		}
		if !ec.permissive && !saw_null_row && miss != "" {
			return ec_fail_unknown_col(ec, miss)
		}
		return query.NULL, true
	}
	// Unqualified lookup: search all local tables (rejecting multi-table ambiguity unless USING-coalesced),
	// then fall back to outer LATERAL scopes innermost-first.
	miss := ""
	saw_null_row := false
	hit_tables := 0
	found_val := query.NULL
	for row, ri in ec.rows {
		rt := query.type_of(row)
		if rt == .Null || rt == .Absent { saw_null_row = true }
		val, found, missing_col, ok := eval_path_on_row(ec, row, e.steps, e.step_ci)
		if !ok {
			query.release(ec.h, found_val)
			return query.ABSENT, false
		}
		has_col := found || (len(e.steps) > 1 && rt != .Null && rt != .Absent && missing_col == "")
		if has_col {
			is_coalesced := ri < 64 && ((e.using_mask & (u64(1) << uint(ri))) != 0)
			if hit_tables == 0 {
				hit_tables = 1
				found_val = val
			} else if is_coalesced {
				if is_sql_null(found_val) && !is_sql_null(val) {
					query.release(ec.h, found_val)
					found_val = val
				} else {
					query.release(ec.h, val)
				}
			} else {
				query.release(ec.h, val)
				query.release(ec.h, found_val)
				col_name := ""
				if len(e.steps) > 0 {
					if nm, is_nm := e.steps[0].(tape.Name); is_nm {
						col_name = string(nm)
					}
				}
				return ec_fail_ambiguous_col(ec, col_name)
			}
		} else {
			if miss == "" && missing_col != "" { miss = missing_col }
			query.release(ec.h, val)
		}
	}
	if hit_tables > 0 {
		return found_val, true
	}
	for i := len(ec.outer_rows) - 1; i >= 0; i -= 1 {
		rt := query.type_of(ec.outer_rows[i])
		if rt == .Null || rt == .Absent { saw_null_row = true }
		val, found, missing_col, ok := eval_path_on_row(ec, ec.outer_rows[i], e.steps, e.step_ci)
		if !ok {
			return query.ABSENT, false
		}
		if found {
			return val, true
		}
		if miss == "" && missing_col != "" { miss = missing_col }
		query.release(ec.h, val)
	}
	if !ec.permissive && !saw_null_row && miss != "" {
		return ec_fail_unknown_col(ec, miss)
	}
	return query.NULL, true
}

// Fast read-only operand evaluation for predicates and `GROUP BY` / algebraic aggregates.
// May return an unheld borrowed `.Node` (`held = false`) pointing into a live row document
// (so `query.release` is a no-op); callers that persist the value MUST use `detach_maybe_borrowed`.
@(private)
eval_operand_borrowed :: #force_inline proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	if !ec.steps.active && e != nil {
		if e.kind == .Literal && e.lit_num_raw == "" {
			return e.literal, true
		}
		if e.kind == .Path && e.table_idx >= 0 && !e.is_outer && !e.whole_row && e.alias_ref < 0 && len(e.steps) == 1 {
			if s, is_name := e.steps[0].(tape.Name); is_name && e.table_idx < len(ec.rows) {
				row := ec.rows[e.table_idx]
				if row.kind == .Node && !ec.h.detach_scalars {
					d := (^query.Doc_Block)(row.p)
					row_at := tape.Node_Index(row.n)
					name := string(s)
					ci := len(e.step_ci) > 0 && e.step_ci[0]
					if cell_at, hit, tab_found := tab_lookup_cell(ec, d, row_at, name, ci); hit {
						if !tab_found {
							if is_ragged_doc_col(ec, row, name, ci) {
								return query.NULL, true
							}
							if !ec.permissive {
								return ec_fail_unknown_col(ec, name)
							}
							return query.NULL, true
						}
						if cell_at == tape.NO_NODE {
							return query.NULL, true
						}
						return node_as_value(ec, d, cell_at, borrow = true)
					}
					if d.doc.ext == nil && d.doc.partial == nil && d.doc.nodes[row_at].kind == .Object {
						child_at, pres := tape.member(tape.Reader{doc = &d.doc, index = &d.index}, row_at, name)
						if pres == .Found {
							return node_as_value(ec, d, child_at, borrow = true)
						}
						if !ci {
							if !ec.permissive {
								return ec_fail_unknown_col(ec, name)
							}
							return query.NULL, true
						}
					}
				}
			}
		}
	}
	return eval_expr(ec, e)
}
