package sql

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import "stury:lib/query"

// Expression evaluation, SQL 3-valued Kleene boolean logic, comparisons, NaN/group equality,
// CAST, LIKE/ILIKE, and embedded `~<lang>(...)` calls. Scalar functions live in `funcs.odin`.

Run_End :: enum u8 {
	Done,     // completed normally
	Stopped,  // emit callback returned false or LIMIT reached
	Tainted,  // partial-document read miss (uncatchable)
	Exceeded, // step, depth, memory budget, or external cancel tripped
	Failed,   // runtime evaluation error (e.g. divide by zero, invalid CAST)
}

@(private)
Tri_Bool :: enum u8 {
	False,
	True,
	Unknown,
}

@(private = "file")
CANCEL_CHECK_CHUNK :: u64(256)

@(private)
Tab_Col_Cache :: struct {
	name_ptr: rawptr,
	name_len: int,
	col_idx:  i32, // >= 0: header column offset, -1: missing, -2: slow fallback
}

@(private)
Eval_Ctx :: struct {
	prog:            ^Program,
	h:               ^query.Heap,
	rows:            []query.Value,
	outer_rows:      []query.Value,
	params:          []query.Embed_Var,
	aux:             []Aux_Table,
	agg_vals:        []query.Value,
	select_vals:     []query.Value,
	select_stmt:     ^Select_Stmt,
	tab_doc:         ^query.Doc_Block,
	tab_tbl:         tape.Table,
	tab_end:         tape.Node_Index,
	tab_cache:       [16]Tab_Col_Cache,
	tab_cache_n:     int,
	has_steps:       bool,
	steps_left:      u64,
	steps_rem:       u64,
	steps_unlimited: bool,
	cancel:          ^u32,
	depth:           int,
	max_depth:       int,
	embed_depth:     u8,
	max_embed_depth: u8,
	keep_origins:    bool,
	embed_host:      ^query.Embed_Host,
	end:             Run_End,
	err_msg:         string,
	err_msg_owned:   bool,
}

@(private)
eval_ctx_init :: proc(ec: ^Eval_Ctx, prog: ^Program, h: ^query.Heap, opts: Eval_Options, aux: []Aux_Table = nil) {
	has_steps := opts.budget.steps > 0 || opts.cancel != nil
	steps_left := opts.budget.steps
	steps_rem := u64(0)
	steps_unlimited := false
	if opts.cancel != nil {
		// Start with `steps_left = 0` so the very first `tick_step` observes an already-set `cancel` flag.
		steps_left = 0
		if opts.budget.steps > 0 {
			steps_rem = opts.budget.steps
		} else {
			steps_unlimited = true
		}
	}
	raw_depth := int(opts.budget.depth) if opts.budget.depth > 0 else query.depth_limit(h)
	ec^ = {
		prog            = prog,
		h               = h,
		params          = opts.params,
		aux             = aux,
		has_steps       = has_steps,
		steps_left      = steps_left,
		steps_rem       = steps_rem,
		steps_unlimited = steps_unlimited,
		cancel          = opts.cancel,
		max_depth       = max(raw_depth, 8),
		embed_depth     = opts.embed_depth,
		max_embed_depth = opts.max_embed_depth,
		keep_origins    = opts.keep_origins,
		embed_host      = opts.embed_host,
		end             = .Done,
	}
}

@(private)
eval_ctx_destroy_err :: proc(ec: ^Eval_Ctx) {
	if ec.err_msg_owned && len(ec.err_msg) > 0 && ec.h != nil {
		delete(ec.err_msg, query.heap_allocator(ec.h))
	}
	ec.err_msg = ""
	ec.err_msg_owned = false
}

@(private)
ec_total_steps_left :: proc "contextless" (ec: ^Eval_Ctx) -> (rem: u64, limited: bool) {
	if !ec.has_steps || ec.steps_unlimited {
		return 0, false
	}
	return ec.steps_left + ec.steps_rem, true
}

@(private)
ec_restore_steps_left :: proc "contextless" (ec: ^Eval_Ctx, rem: u64) {
	if !ec.has_steps || ec.steps_unlimited {
		return
	}
	if ec.cancel != nil {
		ec.steps_left = 0
		ec.steps_rem = rem
	} else {
		ec.steps_left = rem
		ec.steps_rem = 0
	}
}

@(private = "file", cold)
refill_steps :: proc(ec: ^Eval_Ctx) -> bool {
	if ec.cancel != nil {
		if intrinsics.atomic_load_explicit(ec.cancel, .Relaxed) != 0 {
			return false
		}
		if ec.steps_unlimited {
			ec.steps_left = CANCEL_CHECK_CHUNK
			return true
		}
		if ec.steps_rem > 0 {
			chunk := min(ec.steps_rem, CANCEL_CHECK_CHUNK)
			ec.steps_rem -= chunk
			ec.steps_left = chunk
			return true
		}
	}
	return false
}

@(private)
tick_step :: #force_inline proc(ec: ^Eval_Ctx) -> bool {
	if ec.h.tainted {
		ec.end = .Tainted
		return false
	}
	if !ec.has_steps {
		return true
	}
	if ec.steps_left == 0 && !refill_steps(ec) {
		eval_ctx_destroy_err(ec)
		ec.end = .Exceeded
		ec.err_msg = "step budget or cancellation limit exceeded"
		return false
	}
	ec.steps_left -= 1
	return true
}

@(private)
ec_fail_heap :: proc(ec: ^Eval_Ctx) -> (query.Value, bool) {
	if ec.h.tainted {
		ec.end = .Tainted
		return query.ABSENT, false
	}
	k := ec.h.err.kind
	if k == .Memory || k == .Budget || k == .Depth {
		eval_ctx_destroy_err(ec)
		ec.end = .Exceeded
		ec.err_msg = "memory or depth budget exceeded"
	} else {
		ec.end = .Failed
		if ec.err_msg == "" {
			eval_ctx_destroy_err(ec)
			switch k {
			case .Zero_Divisor: ec.err_msg = "division by zero"
			case .Types:        ec.err_msg = "type error in SQL expression"
			case .Range:        ec.err_msg = "value out of range"
			case .Parse:        ec.err_msg = "parse error in SQL CAST"
			case .None, .Raised, .Pattern, .Memory, .Budget, .Depth:
				ec.err_msg = "SQL evaluation error"
			}
		}
	}
	return query.ABSENT, false
}

@(private)
ec_fail :: proc(ec: ^Eval_Ctx, end: Run_End, msg: string) -> (query.Value, bool) {
	eval_ctx_destroy_err(ec)
	ec.end = end
	ec.err_msg = msg
	return query.ABSENT, false
}

@(private)
to_tri_bool :: proc(h: ^query.Heap, v: query.Value) -> Tri_Bool {
	switch query.type_of(v) {
	case .Absent, .Null:
		return .Unknown
	case .True:
		return .True
	case .False:
		return .False
	case .Number:
		if iv, ok := query.as_i64(v); ok {
			return .True if iv != 0 else .False
		}
		f := query.as_f64(v)
		if math.is_nan(f) {
			return .Unknown
		}
		return .True if f != 0 else .False
	case .String, .Bytes, .Array, .Object:
		return .Unknown
	}
	return .Unknown
}

@(private)
tri_to_value :: #force_inline proc "contextless" (tb: Tri_Bool) -> query.Value {
	switch tb {
	case .True:    return query.TRUE
	case .False:   return query.FALSE
	case .Unknown: return query.NULL
	}
	return query.NULL
}

@(private)
tri_not :: #force_inline proc "contextless" (a: Tri_Bool) -> Tri_Bool {
	switch a {
	case .True:    return .False
	case .False:   return .True
	case .Unknown: return .Unknown
	}
	return .Unknown
}

// Evaluates `e` into a 3-valued boolean (`.True`, `.False`, `.Unknown`).
@(private)
eval_predicate :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (tb: Tri_Bool, ok: bool) {
	if e == nil {
		return .True, true
	}
	if e.kind == .Binary {
		#partial switch e.binary_op {
		case .And, .Or, .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
			if !tick_step(ec) {
				return .False, false
			}
			ec.depth += 1
			if ec.depth > ec.max_depth {
				ec.depth -= 1
				_, _ = ec_fail(ec, .Exceeded, "maximum evaluation depth exceeded")
				return .False, false
			}
			defer ec.depth -= 1

			#partial switch e.binary_op {
			case .And:
				la := eval_predicate(ec, e.a) or_return
				if la == .False {
					return .False, true
				}
				lb := eval_predicate(ec, e.b) or_return
				if lb == .False {
					return .False, true
				}
				return (.True if (la == .True && lb == .True) else .Unknown), true

			case .Or:
				la := eval_predicate(ec, e.a) or_return
				if la == .True {
					return .True, true
				}
				lb := eval_predicate(ec, e.b) or_return
				if lb == .True {
					return .True, true
				}
				return (.False if (la == .False && lb == .False) else .Unknown), true

			case .Eq, .Ne, .Lt, .Le, .Gt, .Ge:
				h := ec.h
				lv := eval_expr(ec, e.a) or_return
				defer query.release(h, lv)
				rv := eval_expr(ec, e.b) or_return
				defer query.release(h, rv)
				if is_sql_null(lv) || is_sql_null(rv) {
					return .Unknown, true
				}
				if e.binary_op == .Eq || e.binary_op == .Ne {
					eq, est := sql_equal(h, lv, rv)
					if est != .Ok {
						_, _ = ec_fail_heap(ec)
						return .False, false
					}
					matched := eq if e.binary_op == .Eq else !eq
					return (.True if matched else .False), true
				}
				cmp, valid, cst := sql_compare_non_null(h, lv, rv)
				if cst != .Ok {
					_, _ = ec_fail_heap(ec)
					return .False, false
				}
				if !valid {
					return .Unknown, true
				}
				matched: bool
				#partial switch e.binary_op {
				case .Lt: matched = cmp < 0
				case .Le: matched = cmp <= 0
				case .Gt: matched = cmp > 0
				case .Ge: matched = cmp >= 0
				}
				return (.True if matched else .False), true
			}
		}
	}
	v, vok := eval_expr(ec, e)
	if !vok {
		return .False, false
	}
	defer query.release(ec.h, v)
	if ec.h.tainted {
		ec.end = .Tainted
		return .False, false
	}
	return to_tri_bool(ec.h, v), true
}

// Evaluates `e` and returns an owned `query.Value` (caller MUST release).
@(private)
eval_expr :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (res: query.Value, ok: bool) {
	if e == nil {
		return query.NULL, true
	}
	if !tick_step(ec) {
		return query.ABSENT, false
	}
	ec.depth += 1
	if ec.depth > ec.max_depth {
		ec.depth -= 1
		return ec_fail(ec, .Exceeded, "maximum evaluation depth exceeded")
	}
	defer ec.depth -= 1

	h := ec.h
	switch e.kind {
	case .Literal:
		if e.lit_num_raw != "" {
			v, pok, st := query.parse_number(h, e.lit_num_raw)
			if st != .Ok {
				return ec_fail_heap(ec)
			}
			if !pok {
				return ec_fail(ec, .Failed, "invalid wide numeric literal")
			}
			return v, true
		}
		return e.literal, true

	case .Param:
		// Prefer explicit `$param` / arg-2 bindings (`!pv.is_aux`) over `--with` / URI aux tables.
		for pv in ec.params {
			if !pv.is_aux && pv.name == e.param_name {
				if pv.value.kind == .Absent {
					return query.NULL, true
				}
				return query.retain(pv.value), true
			}
		}
		for pv in ec.params {
			if pv.is_aux && pv.name == e.param_name {
				if pv.value.kind == .Absent {
					return query.NULL, true
				}
				return query.retain(pv.value), true
			}
		}
		return query.NULL, true

	case .Path:
		return eval_path(ec, e)

	case .Unary:
		val, vok := eval_expr(ec, e.a)
		if !vok {
			return query.ABSENT, false
		}
		defer query.release(h, val)
		switch e.unary_op {
		case .Not:
			return tri_to_value(tri_not(to_tri_bool(h, val))), true
		case .Pos:
			if is_sql_null(val) {
				return query.NULL, true
			}
			if query.type_of(val) != .Number {
				return ec_fail(ec, .Failed, "unary '+' requires a numeric operand")
			}
			return query.retain(val), true
		case .Neg:
			if is_sql_null(val) {
				return query.NULL, true
			}
			if query.type_of(val) != .Number {
				return ec_fail(ec, .Failed, "unary '-' requires a numeric operand")
			}
			neg, st := query.num_neg(h, val)
			if st != .Ok {
				return ec_fail_heap(ec)
			}
			return neg, true
		}

	case .Binary:
		return eval_binary(ec, e)

	case .Is_Null:
		val, vok := eval_expr(ec, e.a)
		if !vok {
			return query.ABSENT, false
		}
		defer query.release(h, val)
		is_n := is_sql_null(val)
		return query.bool_value(!is_n if e.negated else is_n), true

	case .Is_Bool:
		val, vok := eval_expr(ec, e.a)
		if !vok {
			return query.ABSENT, false
		}
		defer query.release(h, val)
		tb := to_tri_bool(h, val)
		want: Tri_Bool = .True if e.bool_target else .False
		matched := tb == want
		return query.bool_value(!matched if e.negated else matched), true

	case .In_List:
		return eval_in_list(ec, e)

	case .Between:
		return eval_between(ec, e)

	case .Like:
		return eval_like(ec, e)

	case .Case:
		return eval_case(ec, e)

	case .Cast:
		return eval_cast(ec, e)

	case .Call:
		if is_agg_func(e.func_kind) {
			if e.agg_idx >= 0 && e.agg_idx < len(ec.agg_vals) {
				return query.retain(ec.agg_vals[e.agg_idx]), true
			}
			return query.NULL, true
		}
		return eval_scalar_call(ec, e)

	case .Embed, .Array_Embed, .Exists_Embed:
		return eval_embed_expr(ec, e)
	}
	return query.NULL, true
}

@(private)
run_embed_program :: proc(
	ec: ^Eval_Ctx,
	embed_idx: int,
	input: query.Value,
	max_outputs: u64,
	emit: query.Embed_Emit_Proc,
	emit_data: rawptr,
) -> Run_End {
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
		handle          = ep.handle,
		provider_ctx    = ep.provider.ctx,
		h               = ec.h,
		input           = input,
		vars            = vars,
		max_outputs     = max_outputs,
		steps_remaining = steps_ptr,
		cancel          = ec.cancel,
		embed_depth          = ec.embed_depth + 1,
		max_embed_depth      = cap_d,
		keep_origins         = ec.keep_origins,
		allow_partial_output = true,
		host                 = ec.embed_host,
		err_msg         = &err_s,
		err_msg_owned   = &err_owned,
	}
	eend := ep.provider.run(ep.provider.ctx, req, emit, emit_data)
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

@(private = "file")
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

	switch e.kind {
	case .Exists_Embed:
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

	case .Literal, .Param, .Path, .Unary, .Binary, .Is_Null, .Is_Bool, .In_List, .Between, .Like, .Case, .Cast, .Call:
	}
	return query.NULL, true
}

@(private = "file")
tab_resolve_col :: proc(doc: ^tape.Document, tbl: tape.Table, name: string) -> i32 {
	if doc.ext == nil {
		return -1
	}
	ext, is_tab := &doc.ext.format.(tape.Tabular_Ext)
	if !is_tab || int(tbl.keys_lo) + int(tbl.keys_n) > len(ext.keys) {
		return -1
	}
	keys := ext.keys[tbl.keys_lo:][:tbl.keys_n]
	stack: [256]u8 = ---
	for ktok, ci in keys {
		if ks, ok := tape.node_text(doc, ktok, stack[:]); ok {
			if ks == name {
				return i32(ci)
			}
		} else {
			return -2
		}
	}
	return -1
}

// Walks `steps` over `row` (shared by expression evaluation and `FROM table.path` navigation).
@(private)
eval_path_on_row :: proc(ec: ^Eval_Ctx, row: query.Value, steps: []tape.Step) -> (val: query.Value, found: bool, ok: bool) {
	h := ec.h
	// Fast single-step member access without unnecessary retain/release of `row`.
	if len(steps) == 1 {
		if s, is_name := steps[0].(tape.Name); is_name {
			name := string(s)
			// O(1) cached column-offset lookup for unique-key `Tabular_Ext` rows (CSV/TSV/Arrow/Parquet).
			if ec.tab_doc != nil && row.kind == .Node && row.p == rawptr(ec.tab_doc) {
				d := ec.tab_doc
				row_at := tape.Node_Index(row.n)
				if row_at >= ec.tab_tbl.first_row && row_at < ec.tab_end {
					rn := d.doc.nodes[row_at]
					if rn.kind == .Object {
						col := i32(-2)
						nptr := rawptr(raw_data(name))
						nlen := len(name)
						#no_bounds_check for i in 0 ..< ec.tab_cache_n {
							entry := ec.tab_cache[i]
							if entry.name_ptr == nptr && entry.name_len == nlen {
								col = entry.col_idx
								break
							}
						}
						if col == -2 && ec.tab_cache_n < len(ec.tab_cache) {
							col = tab_resolve_col(&d.doc, ec.tab_tbl, name)
							if col != -2 {
								ec.tab_cache[ec.tab_cache_n] = {name_ptr = nptr, name_len = nlen, col_idx = col}
								ec.tab_cache_n += 1
							}
						}
						if col == -1 {
							return query.NULL, false, true
						}
						if col >= 0 {
							cells := min(int(rn.n) - 1, int(ec.tab_tbl.keys_n))
							if int(col) >= cells {
								return query.NULL, false, true
							}
							cell_at := row_at + 1 + tape.Node_Index(col)
							if !h.detach_scalars {
								t := d.doc.nodes[cell_at]
								if t.kind == .Number || t.kind >= .Array ||
									(u8(t.kind) - u8(tape.Kind.Bytes) <= 2 && t.role != .Key && t.spelling & tape.SPELLING_DECODE == 0) {
									d.rc += 1
									return {p = d, n = u32(cell_at), kind = .Node, held = true}, true, true
								}
								if !ec.keep_origins {
									#partial switch t.kind {
									case .Null:  return query.NULL, true, true
									case .False: return query.FALSE, true, true
									case .True:  return query.TRUE, true, true
									}
								}
							}
							v, vst := query.node_at(h, d, cell_at)
							if vst != .Ok {
								_, _ = ec_fail_heap(ec)
								return query.ABSENT, false, false
							}
							return v, true, true
						}
					}
				}
			}

			vt := query.type_of(row)
			if h.tainted {
				ec.end = .Tainted
				return query.ABSENT, false, false
			}
			if vt == .Absent || vt == .Null {
				return query.NULL, false, true
			}
			if vt != .Object {
				if ascii_eq_fold(name, "value") {
					return query.retain(row), true, true
				}
				return query.NULL, false, true
			}
			next, st := query.member(h, row, name)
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
			if next.kind == .Absent {
				return query.NULL, false, true
			}
			return next, true, true
		}
	}

	cur := query.retain(row)
	for step, si in steps {
		vt := query.type_of(cur)
		if h.tainted {
			query.release(h, cur)
			ec.end = .Tainted
			return query.ABSENT, false, false
		}
		if vt == .Absent || vt == .Null {
			query.release(h, cur)
			return query.NULL, false, true
		}
		next: query.Value
		st: query.Status
		#partial switch s in step {
		case tape.Name:
			if vt != .Object {
				// Non-object rows (matching `SELECT *` -> `{"value": row}`) expose
				// themselves via the implicit `value` column on the first step.
				if si == 0 && ascii_eq_fold(string(s), "value") {
					continue
				}
				query.release(h, cur)
				return query.NULL, false, true
			}
			next, st = query.member(h, cur, string(s))
		case tape.Index:
			if vt != .Array {
				query.release(h, cur)
				return query.NULL, false, true
			}
			idx := int(s)
			if idx < 0 {
				arr_len := query.length_of(h, cur)
				if h.tainted {
					query.release(h, cur)
					ec.end = .Tainted
					return query.ABSENT, false, false
				}
				idx = arr_len + idx
				if idx < 0 || idx >= arr_len {
					query.release(h, cur)
					return query.NULL, false, true
				}
			}
			next, st = query.element(h, cur, idx)
		case:
			query.release(h, cur)
			return query.NULL, false, true
		}
		query.release(h, cur)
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
		if next.kind == .Absent {
			return query.NULL, false, true
		}
		cur = next
	}
	return cur, true, true
}

@(private = "file")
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
		val, _, ok := eval_path_on_row(ec, src_rows[e.table_idx], e.steps)
		return val, ok
	}
	// Unqualified outer-only lookup (e.g. `FROM UNNEST(items)` inside nested LATERAL).
	if e.is_outer {
		for i := len(ec.outer_rows) - 1; i >= 0; i -= 1 {
			val, found, ok := eval_path_on_row(ec, ec.outer_rows[i], e.steps)
			if !ok {
				return query.ABSENT, false
			}
			if found {
				return val, true
			}
			query.release(ec.h, val)
		}
		return query.NULL, true
	}
	// Unqualified lookup: search local tables left-to-right, then fall back to outer LATERAL scopes innermost-first.
	for row in ec.rows {
		val, found, ok := eval_path_on_row(ec, row, e.steps)
		if !ok {
			return query.ABSENT, false
		}
		if found {
			return val, true
		}
		query.release(ec.h, val)
	}
	for i := len(ec.outer_rows) - 1; i >= 0; i -= 1 {
		val, found, ok := eval_path_on_row(ec, ec.outer_rows[i], e.steps)
		if !ok {
			return query.ABSENT, false
		}
		if found {
			return val, true
		}
		query.release(ec.h, val)
	}
	return query.NULL, true
}

@(private = "file")
eval_binary :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	// 3-valued short-circuiting AND / OR:
	// - `FALSE AND x` -> `FALSE` (even if `x` is NULL)
	// - `TRUE OR x`   -> `TRUE`  (even if `x` is NULL)
	if e.binary_op == .And {
		la, ok1 := eval_predicate(ec, e.a)
		if !ok1 {
			return query.ABSENT, false
		}
		if la == .False {
			return query.FALSE, true
		}
		lb, ok2 := eval_predicate(ec, e.b)
		if !ok2 {
			return query.ABSENT, false
		}
		if lb == .False {
			return query.FALSE, true
		}
		return query.TRUE if (la == .True && lb == .True) else query.NULL, true
	}
	if e.binary_op == .Or {
		la, ok1 := eval_predicate(ec, e.a)
		if !ok1 {
			return query.ABSENT, false
		}
		if la == .True {
			return query.TRUE, true
		}
		lb, ok2 := eval_predicate(ec, e.b)
		if !ok2 {
			return query.ABSENT, false
		}
		if lb == .True {
			return query.TRUE, true
		}
		return query.FALSE if (la == .False && lb == .False) else query.NULL, true
	}

	lv, ok1 := eval_expr(ec, e.a)
	if !ok1 {
		return query.ABSENT, false
	}
	defer query.release(h, lv)
	rv, ok2 := eval_expr(ec, e.b)
	if !ok2 {
		return query.ABSENT, false
	}
	defer query.release(h, rv)

	// SQL NULL propagation: NULL <op> anything -> NULL.
	if is_sql_null(lv) || is_sql_null(rv) {
		return query.NULL, true
	}

	switch e.binary_op {
	case .Add, .Sub, .Mul, .Div, .Mod:
		if query.type_of(lv) != .Number || query.type_of(rv) != .Number {
			return ec_fail(ec, .Failed, "arithmetic operator requires numeric operands")
		}
		out: query.Value
		st: query.Status
		#partial switch e.binary_op {
		case .Add: out, st = query.num_add(h, lv, rv)
		case .Sub: out, st = query.num_sub(h, lv, rv)
		case .Mul: out, st = query.num_mul(h, lv, rv)
		case .Div: out, st = query.num_div(h, lv, rv)
		case .Mod: out, st = query.num_rem(h, lv, rv, truncate = false)
		}
		if st != .Ok {
			return ec_fail_heap(ec)
		}
		return out, true

	case .Concat:
		ls, lok := value_to_text(ec, lv)
		if !lok {
			return query.ABSENT, false
		}
		defer query.release(h, ls)
		rs, rok := value_to_text(ec, rv)
		if !rok {
			return query.ABSENT, false
		}
		defer query.release(h, rs)
		a_txt, b_txt := query.text_of(ls), query.text_of(rs)
		buf, berr := make([]u8, len(a_txt) + len(b_txt), query.heap_allocator(h))
		if berr != nil {
			return ec_fail(ec, .Exceeded, "memory budget exceeded")
		}
		defer delete(buf, query.heap_allocator(h))
		copy(buf[:len(a_txt)], a_txt)
		copy(buf[len(a_txt):], b_txt)
		out, st := query.text_value(h, string(buf))
		if st != .Ok {
			return ec_fail_heap(ec)
		}
		return out, true

	case .Eq, .Ne:
		eq, est := sql_equal(h, lv, rv)
		if est != .Ok {
			return ec_fail_heap(ec)
		}
		return query.bool_value(eq if e.binary_op == .Eq else !eq), true

	case .Lt, .Le, .Gt, .Ge:
		cmp, valid, cst := sql_compare_non_null(h, lv, rv)
		if cst != .Ok {
			return ec_fail_heap(ec)
		}
		if !valid {
			return query.NULL, true
		}
		#partial switch e.binary_op {
		case .Lt: return query.bool_value(cmp < 0), true
		case .Le: return query.bool_value(cmp <= 0), true
		case .Gt: return query.bool_value(cmp > 0), true
		case .Ge: return query.bool_value(cmp >= 0), true
		}

	case .And, .Or:
	}
	return query.NULL, true
}

// True when a non-binary `.Node` with `n.kind == .Float` is an actual floating-point literal (not a wide plain integer
// `< min(i64)` or `> max(u64)` that lossily rounded into `f64`).
@(private)
node_float_is_exact :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> bool {
	if doc.format != nil && .Binary in doc.format.caps {
		return false
	}
	form, _ := tape.number_form(doc, at)
	return form.frac_digits != 0 || form.exponent || form.point || form.kind != 0
}

// Single-parse SQL numeric comparison (avoids parsing `.Node` numbers twice for NaN check + compare).
// Returns `valid = false` when either operand is NaN.
@(private = "file")
sql_compare_node_int :: #force_inline proc(h: ^query.Heap, a: query.Value, bi: i64) -> (cmp: int, valid: bool, handled: bool) {
	EXACT_INT_BOUND :: i64(1) << 53
	d := (^query.Doc_Block)(a.p)
	at := tape.Node_Index(a.n)
	if n, nok := tape.node_number(&d.doc, at); nok {
		if n.kind == .Int {
			av := i64(n.bits)
			return int(av > bi) - int(av < bi), true, true
		}
		if n.kind == .Float && node_float_is_exact(&d.doc, at) {
			af := transmute(f64)n.bits
			if math.is_nan(af) {
				return 0, false, true
			}
			if bi > -EXACT_INT_BOUND && bi < EXACT_INT_BOUND {
				bf := f64(bi)
				return int(af > bf) - int(af < bf), true, true
			}
			return query.compare_numbers(h, query.double_value(af), query.int_value(bi)), true, true
		}
	}
	return 0, false, false
}

@(private = "file")
sql_compare_node_double :: #force_inline proc(h: ^query.Heap, a: query.Value, bf: f64) -> (cmp: int, valid: bool, handled: bool) {
	EXACT_INT_BOUND :: i64(1) << 53
	if math.is_nan(bf) {
		return 0, false, true
	}
	d := (^query.Doc_Block)(a.p)
	at := tape.Node_Index(a.n)
	if n, nok := tape.node_number(&d.doc, at); nok {
		if n.kind == .Float && node_float_is_exact(&d.doc, at) {
			af := transmute(f64)n.bits
			if math.is_nan(af) {
				return 0, false, true
			}
			return int(af > bf) - int(af < bf), true, true
		}
		if n.kind == .Int {
			av := i64(n.bits)
			if av > -EXACT_INT_BOUND && av < EXACT_INT_BOUND {
				af := f64(av)
				return int(af > bf) - int(af < bf), true, true
			}
			return query.compare_numbers(h, query.int_value(av), query.double_value(bf)), true, true
		}
	}
	return 0, false, false
}

@(private = "file")
sql_compare_numbers :: #force_inline proc(h: ^query.Heap, a, b: query.Value) -> (cmp: int, valid: bool) {
	if a.kind == .Int && b.kind == .Int {
		return int(a.i > b.i) - int(a.i < b.i), true
	}
	if a.kind == .Double && b.kind == .Double {
		if math.is_nan(a.f) || math.is_nan(b.f) {
			return 0, false
		}
		return int(a.f > b.f) - int(a.f < b.f), true
	}
	if a.kind == .Node && b.kind == .Int {
		if c, v, ok := sql_compare_node_int(h, a, b.i); ok {
			return c, v
		}
	} else if a.kind == .Int && b.kind == .Node {
		if c, v, ok := sql_compare_node_int(h, b, a.i); ok {
			return -c, v
		}
	} else if a.kind == .Node && b.kind == .Double {
		if c, v, ok := sql_compare_node_double(h, a, b.f); ok {
			return c, v
		}
	} else if a.kind == .Double && b.kind == .Node {
		if c, v, ok := sql_compare_node_double(h, b, a.f); ok {
			return -c, v
		}
	} else if a.kind == .Node && b.kind == .Node {
		da, db := (^query.Doc_Block)(a.p), (^query.Doc_Block)(b.p)
		ata, atb := tape.Node_Index(a.n), tape.Node_Index(b.n)
		na, oka := tape.node_number(&da.doc, ata)
		nb, okb := tape.node_number(&db.doc, atb)
		if oka && okb {
			if na.kind == .Int && nb.kind == .Int {
				av, bv := i64(na.bits), i64(nb.bits)
				return int(av > bv) - int(av < bv), true
			}
			if na.kind == .Float && nb.kind == .Float &&
				node_float_is_exact(&da.doc, ata) &&
				node_float_is_exact(&db.doc, atb) {
				af, bf := transmute(f64)na.bits, transmute(f64)nb.bits
				if math.is_nan(af) || math.is_nan(bf) {
					return 0, false
				}
				return int(af > bf) - int(af < bf), true
			}
		}
	}
	if query.is_nan_value(a) || query.is_nan_value(b) {
		return 0, false
	}
	return query.compare_numbers(h, a, b), true
}

// SQL equality between two NON-NULL values (1 == 1.0 is true, NaN == NaN is false — covering `.Double`, `.Node`, `.Overlay`).
@(private)
sql_equal :: proc(h: ^query.Heap, a, b: query.Value) -> (eq: bool, st: query.Status) {
	ta, tb := query.type_of(a), query.type_of(b)
	if ta != tb {
		return false, .Ok
	}
	#partial switch ta {
	case .False, .True:
		return true, .Ok
	case .Number:
		cmp, valid := sql_compare_numbers(h, a, b)
		return valid && cmp == 0, .Ok
	case .String:
		return query.text_of(a) == query.text_of(b), .Ok
	}
	return query.equal(h, a, b)
}

// Deep equality for SQL `GROUP BY` / `DISTINCT` / `COUNT(DISTINCT)` where `NaN` equals `NaN` (including inside arrays/objects).
@(private)
sql_group_equal :: proc(h: ^query.Heap, a, b: query.Value, depth := 0) -> (eq: bool, st: query.Status) {
	if depth > query.depth_limit(h) {
		return false, query.fail(h, .Depth, .Equal)
	}
	an, bn := is_sql_null(a), is_sql_null(b)
	if an || bn {
		return an && bn, .Ok
	}
	ta, tb := query.type_of(a), query.type_of(b)
	if ta != tb {
		return false, .Ok
	}
	switch ta {
	case .Absent, .Null, .False, .True:
		return true, .Ok
	case .Number:
		na, nb := query.is_nan_value(a), query.is_nan_value(b)
		if na || nb {
			return na && nb, .Ok
		}
		return query.numbers_equal(h, a, b), .Ok
	case .String:
		return query.text_of(a) == query.text_of(b), .Ok
	case .Bytes:
		ba, bb := query.bytes_of(a), query.bytes_of(b)
		return len(ba) == len(bb) && query.compare_bytes(ba, bb) == 0, .Ok
	case .Array:
		la, lb := query.length_of(h, a), query.length_of(h, b)
		if h.tainted { return false, .Error }
		if la != lb { return false, .Ok }
		ca := query.cursor_open(h, a) or_return
		defer query.cursor_close(&ca)
		cb := query.cursor_open(h, b) or_return
		defer query.cursor_close(&cb)
		for {
			ka, va, ma := query.cursor_next(h, &ca) or_return
			query.release(h, ka)
			kb, vb, mb := query.cursor_next(h, &cb) or_return
			query.release(h, kb)
			if !ma || !mb {
				query.release(h, va)
				query.release(h, vb)
				return !ma && !mb, .Ok
			}
			same, sst := sql_group_equal(h, va, vb, depth + 1)
			query.release(h, va)
			query.release(h, vb)
			if sst != .Ok || !same {
				return false, sst
			}
		}
	case .Object:
		la, lb := query.length_of(h, a), query.length_of(h, b)
		if h.tainted { return false, .Error }
		if la != lb { return false, .Ok }
		ca := query.cursor_open(h, a) or_return
		defer query.cursor_close(&ca)
		for {
			ka, va, ma := query.cursor_next(h, &ca) or_return
			if !ma {
				query.release(h, ka)
				query.release(h, va)
				return true, .Ok
			}
			vb, mst := query.member(h, b, query.text_of(ka))
			query.release(h, ka)
			if mst != .Ok || vb.kind == .Absent {
				query.release(h, va)
				query.release(h, vb)
				return false, mst
			}
			same, sst := sql_group_equal(h, va, vb, depth + 1)
			query.release(h, va)
			query.release(h, vb)
			if sst != .Ok || !same {
				return false, sst
			}
		}
	}
	return false, .Ok
}

// SQL ordering comparison between two NON-NULL values. Returns `valid = false` for incomparable types or NaN.
@(private)
sql_compare_non_null :: proc(h: ^query.Heap, a, b: query.Value) -> (cmp: int, valid: bool, st: query.Status) {
	ta, tb := query.type_of(a), query.type_of(b)
	if ta != tb {
		if (ta == .False || ta == .True) && (tb == .False || tb == .True) {
			return (1 if ta == .True else 0) - (1 if tb == .True else 0), true, .Ok
		}
		return 0, false, .Ok
	}
	switch ta {
	case .Absent, .Null:
		return 0, false, .Ok
	case .False, .True:
		return 0, true, .Ok
	case .Number:
		cmp, valid = sql_compare_numbers(h, a, b)
		return cmp, valid, .Ok
	case .String:
		return query.compare_bytes(transmute([]u8)query.text_of(a), transmute([]u8)query.text_of(b)), true, .Ok
	case .Bytes:
		return query.compare_bytes(query.bytes_of(a), query.bytes_of(b)), true, .Ok
	case .Array, .Object:
		c, cst := query.compare(h, a, b, query.JSON_ORDER)
		return c, cst == .Ok, cst
	}
	return 0, false, .Ok
}

// Total ordering for SQL `ORDER BY` (with `ASC`/`DESC` and `NULLS FIRST`/`NULLS LAST`).
@(private)
sql_order_compare :: proc(h: ^query.Heap, a, b: query.Value, desc: bool, nulls_first: Maybe(bool)) -> (cmp: int, st: query.Status) {
	an, bn := is_sql_null(a), is_sql_null(b)
	if an || bn {
		if an && bn {
			return 0, .Ok
		}
		// PostgreSQL / DuckDB defaults: ASC -> NULLS LAST, DESC -> NULLS FIRST.
		nf := nulls_first.? or_else desc
		if an {
			return -1 if nf else 1, .Ok
		}
		return 1 if nf else -1, .Ok
	}
	c, valid, cst := sql_compare_non_null(h, a, b)
	if cst != .Ok {
		return 0, cst
	}
	if !valid {
		c, cst = query.compare(h, a, b, query.JSON_ORDER)
		if cst != .Ok {
			return 0, cst
		}
	}
	return -c if desc else c, .Ok
}

// SQL 3-valued `x [NOT] IN (e1, e2, ...)`.
@(private = "file")
eval_in_list :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	if len(e.list) == 0 {
		return query.bool_value(e.negated), true
	}
	lv, ok1 := eval_expr(ec, e.a)
	if !ok1 {
		return query.ABSENT, false
	}
	defer query.release(h, lv)
	if is_sql_null(lv) {
		return query.NULL, true
	}
	saw_null := false
	for item in e.list {
		rv, ok2 := eval_expr(ec, item)
		if !ok2 {
			return query.ABSENT, false
		}
		if is_sql_null(rv) {
			query.release(h, rv)
			saw_null = true
			continue
		}
		eq, est := sql_equal(h, lv, rv)
		query.release(h, rv)
		if est != .Ok {
			return ec_fail_heap(ec)
		}
		if eq {
			return query.bool_value(!e.negated), true
		}
	}
	if saw_null {
		return query.NULL, true
	}
	return query.bool_value(e.negated), true
}

// SQL 3-valued `x [NOT] BETWEEN lo AND hi`.
@(private = "file")
eval_between :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	xv, ok1 := eval_expr(ec, e.a)
	if !ok1 { return query.ABSENT, false }
	defer query.release(h, xv)
	lov, ok2 := eval_expr(ec, e.b)
	if !ok2 { return query.ABSENT, false }
	defer query.release(h, lov)
	hiv, ok3 := eval_expr(ec, e.c)
	if !ok3 { return query.ABSENT, false }
	defer query.release(h, hiv)

	ge_lo := Tri_Bool.Unknown
	if !is_sql_null(xv) && !is_sql_null(lov) {
		c, valid, cst := sql_compare_non_null(h, xv, lov)
		if cst != .Ok { return ec_fail_heap(ec) }
		if valid { ge_lo = .True if c >= 0 else .False }
	}
	le_hi := Tri_Bool.Unknown
	if !is_sql_null(xv) && !is_sql_null(hiv) {
		c, valid, cst := sql_compare_non_null(h, xv, hiv)
		if cst != .Ok { return ec_fail_heap(ec) }
		if valid { le_hi = .True if c <= 0 else .False }
	}
	res: Tri_Bool
	if ge_lo == .False || le_hi == .False {
		res = .False
	} else if ge_lo == .True && le_hi == .True {
		res = .True
	} else {
		res = .Unknown
	}
	if e.negated {
		res = tri_not(res)
	}
	return tri_to_value(res), true
}

@(private = "file")
eval_like :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	sv, ok1 := eval_expr(ec, e.a)
	if !ok1 { return query.ABSENT, false }
	defer query.release(h, sv)
	pv, ok2 := eval_expr(ec, e.b)
	if !ok2 { return query.ABSENT, false }
	defer query.release(h, pv)
	if is_sql_null(sv) || is_sql_null(pv) {
		return query.NULL, true
	}
	if query.type_of(sv) != .String || query.type_of(pv) != .String {
		return ec_fail(ec, .Failed, "LIKE/ILIKE requires string operands")
	}
	matched, mok := match_sql_like(ec, query.text_of(sv), query.text_of(pv), e.case_insensitive, e.escape)
	if !mok {
		return query.ABSENT, false
	}
	return query.bool_value(!matched if e.negated else matched), true
}

// Non-exponential iterative two-pointer SQL LIKE/ILIKE matcher over UTF-8 runes, with periodic step/cancel checks.
@(private)
match_sql_like :: proc(ec: ^Eval_Ctx, text, pat: string, ci: bool, esc: u8) -> (matched: bool, ok: bool) {
	ti, pi := 0, 0
	star_pi, star_ti := -1, -1
	esc_r := rune(esc)
	iters := u32(0)

	for ti < len(text) {
		iters += 1
		if iters & 63 == 0 && ec != nil && !tick_step(ec) {
			return false, false
		}
		if pi < len(pat) {
			pr, psize := utf8.decode_rune_in_string(pat[pi:])
			if esc != 0 && pr == esc_r && pi + psize < len(pat) {
				lit_r, lsize := utf8.decode_rune_in_string(pat[pi + psize:])
				tr, tsize := utf8.decode_rune_in_string(text[ti:])
				if runes_match(tr, lit_r, ci) {
					ti += tsize
					pi += psize + lsize
					continue
				}
			} else if pr == '%' {
				star_pi = pi
				star_ti = ti
				pi += psize
				continue
			} else if pr == '_' {
				_, tsize := utf8.decode_rune_in_string(text[ti:])
				ti += tsize
				pi += psize
				continue
			} else {
				tr, tsize := utf8.decode_rune_in_string(text[ti:])
				if runes_match(tr, pr, ci) {
					ti += tsize
					pi += psize
					continue
				}
			}
		}
		if star_pi >= 0 {
			_, tsize := utf8.decode_rune_in_string(text[star_ti:])
			star_ti += tsize
			ti = star_ti
			pi = star_pi + 1
			continue
		}
		return false, true
	}

	for pi < len(pat) {
		pr, psize := utf8.decode_rune_in_string(pat[pi:])
		if pr != '%' {
			return false, true
		}
		pi += psize
	}
	return true, true
}

@(private = "file")
runes_match :: #force_inline proc(a, b: rune, ci: bool) -> bool {
	if a == b {
		return true
	}
	if !ci {
		return false
	}
	return unicode.to_lower(a) == unicode.to_lower(b)
}

@(private = "file")
eval_case :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	if e.a == nil {
		for w in e.whens {
			tb, ok := eval_predicate(ec, w.cond)
			if !ok { return query.ABSENT, false }
			if tb == .True {
				return eval_expr(ec, w.then)
			}
		}
	} else {
		op_v, ok := eval_expr(ec, e.a)
		if !ok { return query.ABSENT, false }
		defer query.release(h, op_v)
		if !is_sql_null(op_v) {
			for w in e.whens {
				cv, cok := eval_expr(ec, w.cond)
				if !cok { return query.ABSENT, false }
				if is_sql_null(cv) {
					query.release(h, cv)
					continue
				}
				eq, est := sql_equal(h, op_v, cv)
				query.release(h, cv)
				if est != .Ok { return ec_fail_heap(ec) }
				if eq {
					return eval_expr(ec, w.then)
				}
			}
		}
	}
	if e.b != nil {
		return eval_expr(ec, e.b)
	}
	return query.NULL, true
}

@(private)
value_to_text :: proc(ec: ^Eval_Ctx, v: query.Value) -> (query.Value, bool) {
	h := ec.h
	switch query.type_of(v) {
	case .Absent, .Null:
		return query.NULL, true
	case .String:
		return query.retain(v), true
	case .True:
		return query.text_borrowed("true"), true
	case .False:
		return query.text_borrowed("false"), true
	case .Number:
		if iv, ok := query.as_exact_i64(v); ok {
			buf: [32]u8
			out, st := query.text_value(h, strconv.write_int(buf[:], iv, 10))
			if st != .Ok { return ec_fail_heap(ec) }
			return out, true
		}
		buf := make([dynamic]u8, 0, 32, query.heap_allocator(h))
		defer delete(buf)
		if query.write_json(h, &buf, v) != .Ok {
			return ec_fail_heap(ec)
		}
		out, st := query.text_value(h, string(buf[:]))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true
	case .Bytes, .Array, .Object:
		buf := make([dynamic]u8, 0, 64, query.heap_allocator(h))
		defer delete(buf)
		if query.write_json(h, &buf, v) != .Ok {
			return ec_fail_heap(ec)
		}
		out, st := query.text_value(h, string(buf[:]))
		if st != .Ok { return ec_fail_heap(ec) }
		return out, true
	}
	return query.NULL, true
}

@(private)
f64_to_i64_checked :: proc "contextless" (f: f64) -> (i64, bool) {
	if math.is_nan(f) || math.is_inf(f, 0) {
		return 0, false
	}
	t := math.trunc(f)
	if t < -9223372036854775808.0 || t >= 9223372036854775808.0 {
		return 0, false
	}
	return i64(t), true
}

@(private = "file")
eval_cast :: proc(ec: ^Eval_Ctx, e: ^Expr) -> (query.Value, bool) {
	h := ec.h
	v, ok := eval_expr(ec, e.a)
	if !ok { return query.ABSENT, false }
	defer query.release(h, v)
	if is_sql_null(v) {
		return query.NULL, true
	}
	vt := query.type_of(v)
	switch e.cast_type {
	case .Int:
		switch vt {
		case .Number:
			if iv, exact := query.as_i64(v); exact {
				return query.int_value(iv), true
			}
			// Reject wide `.Big` integers directly without silently rounding through `f64`.
			if v.kind == .Big {
				if e.try_cast { return query.NULL, true }
				return ec_fail(ec, .Failed, "cannot CAST out-of-range integer to INT")
			}
			if v.kind == .Node || v.kind == .Overlay {
				num, nst := query.number_of(h, v)
				if nst != .Ok { return ec_fail_heap(ec) }
				is_big := num.kind == .Big
				query.release(h, num)
				if is_big {
					if e.try_cast { return query.NULL, true }
					return ec_fail(ec, .Failed, "cannot CAST out-of-range integer to INT")
				}
			}
			if iv, cok := f64_to_i64_checked(query.as_f64(v)); cok {
				return query.int_value(iv), true
			}
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST NaN/Inf or out-of-range number to INT")
		case .True:  return query.int_value(1), true
		case .False: return query.int_value(0), true
		case .String:
			s := strings.trim_space(query.text_of(v))
			if iv, iok := strconv.parse_i64_of_base(s, 10); iok {
				return query.int_value(iv), true
			}
			// Only fall back to float parsing when the string has decimal/exponent syntax (so out-of-range
			// integer strings like "-9223372036854775809" do not silently round through f64).
			if strings.contains_any(s, ".eE") {
				if fv, fok := strconv.parse_f64(s); fok {
					if iv, cok := f64_to_i64_checked(fv); cok {
						return query.int_value(iv), true
					}
				}
			}
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid integer string in CAST(... AS INT)")
		case .Absent, .Null, .Bytes, .Array, .Object:
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to INT")
		}
	case .Float:
		switch vt {
		case .Number:
			return query.double_value(query.as_f64(v)), true
		case .True:  return query.double_value(1.0), true
		case .False: return query.double_value(0.0), true
		case .String:
			s := strings.trim_space(query.text_of(v))
			if fv, fok := strconv.parse_f64(s); fok {
				return query.double_value(fv), true
			}
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid float string in CAST(... AS FLOAT)")
		case .Absent, .Null, .Bytes, .Array, .Object:
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to FLOAT")
		}
	case .Text:
		return value_to_text(ec, v)
	case .Bool:
		switch vt {
		case .True:  return query.TRUE, true
		case .False: return query.FALSE, true
		case .Number:
			if iv, iok := query.as_i64(v); iok {
				return query.bool_value(iv != 0), true
			}
			f := query.as_f64(v)
			if math.is_nan(f) {
				if e.try_cast { return query.NULL, true }
				return ec_fail(ec, .Failed, "cannot CAST NaN to BOOL")
			}
			return query.bool_value(f != 0), true
		case .String:
			s := strings.trim_space(query.text_of(v))
			if ascii_eq_fold(s, "true") || ascii_eq_fold(s, "t") || ascii_eq_fold(s, "yes") || s == "1" {
				return query.TRUE, true
			}
			if ascii_eq_fold(s, "false") || ascii_eq_fold(s, "f") || ascii_eq_fold(s, "no") || s == "0" {
				return query.FALSE, true
			}
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "invalid boolean string in CAST(... AS BOOL)")
		case .Absent, .Null, .Bytes, .Array, .Object:
			if e.try_cast { return query.NULL, true }
			return ec_fail(ec, .Failed, "cannot CAST value to BOOL")
		}
	}
	return query.NULL, true
}
