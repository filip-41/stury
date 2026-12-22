package sq

import "core:math"
import "stury:lib/core/tape"
import "stury:lib/query"

// Operators, accessors, slicing, projection, facts, `with`, f-strings, constructors, key equality,
// key normalization, and the total order used by sorting and `order by`.

@(private)
SQ_PATTERN_MARK :: u16(0x5150)

@(private)
val_is_absent :: #force_inline proc "contextless" (v: query.Value) -> bool {
	return v.kind == .Absent
}

@(private)
val_is_null :: #force_inline proc "contextless" (v: query.Value) -> bool {
	return query.type_of(v) == .Null
}

// ---------------------------------------------------------------------------
// Types, temporals, and pattern values
// ---------------------------------------------------------------------------

@(private)
Pattern_Marker_Kind :: enum u8 {
	Regex_Or_Glob = 0,
	Structural    = 1,
	Peg           = 2,
}

@(private)
pattern_marker_encode :: #force_inline proc "contextless" (kind: Pattern_Marker_Kind, index: int) -> query.Value {
	v := query.int_value((i64(kind) << 32) | i64(u32(index)))
	v.mark = SQ_PATTERN_MARK
	return v
}

@(private)
pattern_marker_decode :: #force_inline proc "contextless" (v: query.Value) -> (kind: Pattern_Marker_Kind, index: int, ok: bool) {
	if v.mark != SQ_PATTERN_MARK || v.kind != .Int { return .Regex_Or_Glob, 0, false }
	raw := u64(v.i)
	return Pattern_Marker_Kind(raw >> 32), int(u32(raw)), true
}

@(private)
is_pattern_marker :: #force_inline proc "contextless" (v: query.Value) -> bool {
	return v.mark == SQ_PATTERN_MARK && v.kind == .Int
}

@(private)
eval_pattern_literal_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	if e.pattern_kind == .Regex && len(e.pattern_flags) > 0 && !valid_regex_flags(e.pattern_flags) {
		return query.ABSENT, ctx_raise(ctx, "invalid regex flag in pattern literal")
	}
	switch e.pattern_kind {
	case .Structural:
		if e.pattern_index < 0 || e.pattern_index >= len(ctx.prog.struct_patterns) {
			return query.ABSENT, ctx_raise(ctx, "invalid structural pattern literal")
		}
		return pattern_marker_encode(.Structural, e.pattern_index), .Ok
	case .Peg:
		if _, st := get_compiled_peg(ctx, e.pattern_index); st != .Ok { return query.ABSENT, st }
		return pattern_marker_encode(.Peg, e.pattern_index), .Ok
	case .Regex, .Glob:
		if e.pattern_index < 0 || e.pattern_index >= len(ctx.prog.patterns) {
			return query.ABSENT, ctx_raise(ctx, "invalid compiled pattern literal")
		}
		return pattern_marker_encode(.Regex_Or_Glob, e.pattern_index), .Ok
	}
	return query.ABSENT, ctx_raise(ctx, "invalid compiled pattern literal")
}

@(private)
value_temporal_kind :: #force_inline proc(ctx: ^Eval_Ctx, v: query.Value) -> tape.Date_Kind {
	if (v.kind == .String && !v.held) || !query.value_may_have_facts(v) {
		return .None
	}
	if query.type_of(v) != .String { return .None }
	return query.value_date_kind(ctx.h, v)
}

@(private)
type_name_of :: proc(ctx: ^Eval_Ctx, v: query.Value) -> string {
	if kind, _, ok := pattern_marker_decode(v); ok {
		return "grammar" if kind == .Peg else "pattern"
	}
	switch query.type_of(v) {
	case .Absent:       return "absent"
	case .Null:         return "null"
	case .False, .True: return "boolean"
	case .Number:       return "number"
	case .Bytes:        return "bytes"
	case .Array:        return "array"
	case .Object:       return "object"
	case .String:
		#partial switch value_temporal_kind(ctx, v) {
		case .Local_Date:                return "date"
		case .Local_Time:                return "time"
		case .Datetime, .Local_Datetime: return "datetime"
		}
		return "string"
	}
	return "absent"
}

@(private)
temporal_key_of :: proc(ctx: ^Eval_Ctx, v: query.Value) -> (key: query.Temporal_Key, dk: tape.Date_Kind, is_temporal: bool, parsed: bool) {
	dk = value_temporal_kind(ctx, v)
	if dk == .None { return {}, .None, false, false }
	k, ok := query.parse_temporal_key(query.text_of(v), dk)
	return k, dk, true, ok
}

// ---------------------------------------------------------------------------
// Key equality, tuple keys, and total order comparison
// ---------------------------------------------------------------------------

@(private)
SQ_KEY_MODE :: query.Key_Mode{.Temporal, .Distinct_Absent, .Nan_Equal}

@(private)
SQ_VALUE_COLL :: query.Collation{
	rank     = query.JSON_ORDER.rank,
	temporal = true,
}

@(private)
SQ_ORDER_NULLS_FIRST :: query.Collation{
	rank        = query.JSON_ORDER.rank,
	temporal    = true,
	nulls_first = true,
}

@(private)
fast_scalar_or_key_equal :: #force_inline proc(ctx: ^Eval_Ctx, a, b: query.Value) -> (bool, query.Status) {
	if a.kind == .Absent || b.kind == .Absent {
		return a.kind == .Absent && b.kind == .Absent, .Ok
	}
	ta, tb := query.type_of(a), query.type_of(b)
	if ta != tb { return false, .Ok }
	if ta == .String && !query.value_may_have_facts(a) && !query.value_may_have_facts(b) {
		return query.text_of(a) == query.text_of(b), .Ok
	}
	if ta == .Number && a.kind == .Int && b.kind == .Int {
		return a.i == b.i, .Ok
	}
	return query.equal_with(ctx.h, a, b, SQ_KEY_MODE)
}

@(private)
key_equal :: proc(ctx: ^Eval_Ctx, a, b: query.Value) -> (bool, query.Status) {
	return fast_scalar_or_key_equal(ctx, a, b)
}

@(private)
make_key_tuple :: proc(ctx: ^Eval_Ctx, vals: []query.Value) -> (res: query.Value, status: query.Status) {
	h := ctx.h
	res = query.make_array(h, len(vals)) or_return
	defer if status != .Ok { query.release(h, res) }
	for v in vals {
		query.append_owned(h, &res, query.retain(v)) or_return
	}
	return res, .Ok
}

@(private)
is_nullish :: #force_inline proc "contextless" (v: query.Value) -> bool {
	return val_is_absent(v) || val_is_null(v)
}

@(private)
compare_order_key :: proc(ctx: ^Eval_Ctx, a, b: query.Value, nulls_first, descending: bool) -> (int, query.Status) {
	an, bn := is_nullish(a), is_nullish(b)
	if an || bn {
		if an && bn {
			if val_is_absent(a) == val_is_absent(b) { return 0, .Ok }
			return (-1 if val_is_absent(a) else 1), .Ok
		}
		if an { return (-1 if nulls_first else 1), .Ok }
		return (1 if nulls_first else -1), .Ok
	}
	cmp, st := query.compare(ctx.h, a, b, SQ_VALUE_COLL, ctx.steps)
	if st != .Ok { return 0, st }
	return (-cmp if descending else cmp), .Ok
}

// ---------------------------------------------------------------------------
// Conditions, borrowed leaf fast path, operators
// ---------------------------------------------------------------------------

// Evaluates leaf expressions (literals, slot/input idents, and direct `slot.field` / `input.field`
// member lookups) borrowed when possible with zero refcount churn on `.Node` documents.
// Returned borrowed `.Node` values must only be read transiently (never retained into outputs).
@(private)
eval_borrowed_leaf :: #force_inline proc(ctx: ^Eval_Ctx, e: ^Expr) -> (val: query.Value, owned: bool, status: query.Status) #no_bounds_check {
	if e == nil { return query.ABSENT, false, .Ok }
	#partial switch e.kind {
	case .Absent: return query.ABSENT, false, .Ok
	case .Null:   return query.NULL, false, .Ok
	case .Bool:   return query.bool_value(e.bool_val), false, .Ok
	case .Int:    return query.int_value(e.int_val), false, .Ok
	case .Float:  return query.double_value(e.float_val), false, .Ok
	case .String: return query.text_borrowed(e.text), false, .Ok
	case .Ident:
		if v, ok := eval_borrowed_ident(ctx, e); ok {
			return v, false, .Ok
		}
	case .Member, .Opt_Member:
		if base, bok := eval_borrowed_ident(ctx, e.base); bok {
			if val_is_absent(base) || val_is_null(base) {
				return query.ABSENT, false, .Ok
			}
			if query.type_of(base) != .Object {
				if e.kind == .Opt_Member { return query.ABSENT, false, .Ok }
				return query.ABSENT, false, ctx_raise(ctx, "cannot access member '", e.name, "' of ", type_name_of(ctx, base))
			}
			return query.member_fast(ctx.h, base, e.name, false)
		}
	}
	v, st := eval_value_expr(ctx, e)
	return v, true, st
}

@(private = "file")
eval_comparison :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (bool, query.Status) {
	a, oa, ast := eval_borrowed_leaf(ctx, e.a)
	if ast != .Ok { return false, ast }
	b, ob, bst := eval_borrowed_leaf(ctx, e.b)
	if bst != .Ok {
		if oa { query.release(ctx.h, a) }
		return false, bst
	}
	defer {
		if oa { query.release(ctx.h, a) }
		if ob { query.release(ctx.h, b) }
	}
	if a.mark == SQ_PATTERN_MARK || b.mark == SQ_PATTERN_MARK {
		return false, ctx_raise(ctx, "pattern values cannot be operated on")
	}
	#partial switch e.op {
	case .Eq, .Ne:
		eq, est := fast_scalar_or_key_equal(ctx, a, b)
		if est != .Ok { return false, est }
		return (!eq if e.op == .Ne else eq), .Ok
	case .Lt, .Le, .Gt, .Ge:
		return eval_ordering(ctx, a, b, e.op)
	case .In, .Not_In:
		ins, ist := eval_in_operator(ctx, a, b)
		if ist != .Ok { return false, ist }
		return (!ins if e.op == .Not_In else ins), .Ok
	}
	return false, .Ok
}

@(private)
eval_condition_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (bool, query.Status) {
	if e == nil { return false, .Ok }
	if st := ctx_enter(ctx); st != .Ok { return false, st }
	defer ctx.depth -= 1
	if st := ctx_step(ctx); st != .Ok { return false, st }

	#partial switch e.kind {
	case .Bool:
		return e.bool_val, .Ok
	case .Null, .Absent:
		return false, .Ok
	case .Unary:
		if e.unop == .Not {
			c, st := eval_condition_value(ctx, e.a)
			if st != .Ok { return false, st }
			return !c, .Ok
		}
	case .Binary:
		#partial switch e.op {
		case .And:
			la, st := eval_condition_value(ctx, e.a)
			if st != .Ok || !la { return false, st }
			return eval_condition_value(ctx, e.b)
		case .Or:
			la, st := eval_condition_value(ctx, e.a)
			if st != .Ok || la { return la, st }
			return eval_condition_value(ctx, e.b)
		case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .In, .Not_In:
			prev_off := ctx.cur_offset
			ctx.cur_offset = e.offset
			defer ctx.cur_offset = prev_off
			return eval_comparison(ctx, e)
		}
	case .Member, .Opt_Member, .Ident:
		prev_off := ctx.cur_offset
		ctx.cur_offset = e.offset
		defer ctx.cur_offset = prev_off
		v, owned, st := eval_borrowed_leaf(ctx, e)
		if st != .Ok { return false, st }
		defer if owned { query.release(ctx.h, v) }
		return condition_of_value(ctx, v)
	}
	v, st := eval_value_expr(ctx, e)
	if st != .Ok { return false, st }
	defer query.release(ctx.h, v)
	prev_off := ctx.cur_offset
	ctx.cur_offset = e.offset
	defer ctx.cur_offset = prev_off
	return condition_of_value(ctx, v)
}

@(private)
condition_of_value :: proc(ctx: ^Eval_Ctx, v: query.Value) -> (bool, query.Status) {
	#partial switch query.type_of(v) {
	case .Absent, .Null, .False:
		return false, .Ok
	case .True:
		return true, .Ok
	}
	return false, ctx_raise(ctx, "condition must be a boolean, null, or absent, got ", type_name_of(ctx, v))
}

@(private)
eval_unary :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	#partial switch e.unop {
	case .Neg:
		v, st := eval_value_expr(ctx, e.a)
		if st != .Ok { return query.ABSENT, st }
		defer query.release(ctx.h, v)
		if v.kind == .Absent {
			return query.ABSENT, ctx_raise(ctx, "unary '-' cannot take absent")
		}
		if is_pattern_marker(v) {
			return query.ABSENT, ctx_raise(ctx, "pattern values cannot be operated on")
		}
		if val_is_null(v) {
			return query.NULL, .Ok
		}
		if !query.is_number(v) {
			return query.ABSENT, ctx_fail_type(ctx, v)
		}
		return query.num_neg(ctx.h, v)
	case .Not:
		cond, st := eval_condition_value(ctx, e.a)
		if st != .Ok { return query.ABSENT, st }
		return query.bool_value(!cond), .Ok
	}
	return query.ABSENT, ctx_raise(ctx, "unsupported unary operator")
}

@(private)
eval_ordering :: proc(ctx: ^Eval_Ctx, a, b: query.Value, op: Bin_Op) -> (bool, query.Status) {
	if val_is_absent(a) || val_is_absent(b) {
		name := "<" if op == .Lt else ("<=" if op == .Le else (">" if op == .Gt else ">="))
		return false, ctx_raise(ctx, "absent is not allowed in comparison '", name, "' (coalesce with '??' or test with present())")
	}
	if val_is_null(a) || val_is_null(b) { return false, .Ok }
	cmp := 0
	if query.is_number(a) && query.is_number(b) {
		if a.kind == .Int && b.kind == .Int {
			cmp = int(a.i > b.i) - int(a.i < b.i)
		} else {
			if query.is_nan_value(a) || query.is_nan_value(b) { return false, .Ok }
			cmp = query.compare_numbers(ctx.h, a, b)
			if ctx.h.err.kind == .Memory { return false, .Error }
		}
	} else {
		ta, tb := query.type_of(a), query.type_of(b)
		if (ta == .False || ta == .True) && (tb == .False || tb == .True) {
			cmp = int(ta == .True) - int(tb == .True)
		} else if ta != tb {
			return false, ctx_raise(ctx, "cannot compare ", type_name_of(ctx, a), " with ", type_name_of(ctx, b))
		} else {
			#partial switch ta {
			case .String:
				if !query.value_may_have_facts(a) && !query.value_may_have_facts(b) {
					sa, sb := query.text_of(a), query.text_of(b)
					cmp = int(sa > sb) - int(sa < sb)
				} else {
					ka, dka, isa, oka := temporal_key_of(ctx, a)
					kb, dkb, isb, okb := temporal_key_of(ctx, b)
					if isa || isb {
						if !isa || !isb { return false, ctx_raise(ctx, "cannot compare temporal value with plain string") }
						if dka != dkb { return false, ctx_raise(ctx, "cannot compare temporal values of different kinds") }
						if !oka || !okb { return false, ctx_raise(ctx, "invalid temporal value in comparison") }
						c, ok := query.temporal_compare(ka, kb)
						if !ok { return false, ctx_raise(ctx, "cannot compare temporal values") }
						cmp = c
					} else {
						sa, sb := query.text_of(a), query.text_of(b)
						cmp = int(sa > sb) - int(sa < sb)
					}
				}
			case .Bytes:
				cmp = query.compare_bytes(query.bytes_of(a), query.bytes_of(b))
			case:
				return false, ctx_raise(ctx, "values of type ", type_name_of(ctx, a), " are not ordered")
			}
		}
	}
	#partial switch op {
	case .Lt: return cmp < 0, .Ok
	case .Le: return cmp <= 0, .Ok
	case .Gt: return cmp > 0, .Ok
	case .Ge: return cmp >= 0, .Ok
	}
	return false, .Ok
}

@(private = "file")
In_Search_Ctx :: struct {
	ctx:   ^Eval_Ctx,
	lhs:   query.Value,
	found: bool,
}

@(private = "file")
in_search_cb :: proc(raw: rawptr, elem: query.Value) -> (bool, query.Status) {
	ic := (^In_Search_Ctx)(raw)
	eq, eqs := fast_scalar_or_key_equal(ic.ctx, ic.lhs, elem)
	if eqs != .Ok { return false, eqs }
	if eq {
		ic.found = true
		return false, .Ok
	}
	return true, .Ok
}

@(private)
eval_in_operator :: proc(ctx: ^Eval_Ctx, lhs, rhs: query.Value) -> (bool, query.Status) {
	if lhs.kind == .Absent || val_is_absent(rhs) || val_is_null(rhs) { return false, .Ok }
	if query.type_of(rhs) != .Array {
		return false, ctx_raise(ctx, "the right operand of 'in' must be an array")
	}
	ic := In_Search_Ctx{ctx = ctx, lhs = lhs}
	_, st := eval_array_items(ctx, rhs, in_search_cb, &ic)
	if st != .Ok { return false, st }
	return ic.found, .Ok
}

@(private)
eval_binary :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	#partial switch e.op {
	case .Coalesce:
		lhs, st := eval_value_expr(ctx, e.a)
		if st != .Ok { return query.ABSENT, st }
		if val_is_absent(lhs) || val_is_null(lhs) {
			query.release(ctx.h, lhs)
			return eval_value_expr(ctx, e.b)
		}
		return lhs, .Ok
	case .And:
		la, st := eval_condition_value(ctx, e.a)
		if st != .Ok { return query.ABSENT, st }
		if !la { return query.FALSE, .Ok }
		rb, rst := eval_condition_value(ctx, e.b)
		if rst != .Ok { return query.ABSENT, rst }
		return query.bool_value(rb), .Ok
	case .Or:
		la, st := eval_condition_value(ctx, e.a)
		if st != .Ok { return query.ABSENT, st }
		if la { return query.TRUE, .Ok }
		rb, rst := eval_condition_value(ctx, e.b)
		if rst != .Ok { return query.ABSENT, rst }
		return query.bool_value(rb), .Ok
	case .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .In, .Not_In:
		res, rst := eval_comparison(ctx, e)
		if rst != .Ok { return query.ABSENT, rst }
		return query.bool_value(res), .Ok
	}
	a, ast := eval_value_expr(ctx, e.a)
	if ast != .Ok { return query.ABSENT, ast }
	b, bst := eval_value_expr(ctx, e.b)
	if bst != .Ok {
		query.release(ctx.h, a)
		return query.ABSENT, bst
	}
	defer {
		query.release(ctx.h, a)
		query.release(ctx.h, b)
	}
	if a.mark == SQ_PATTERN_MARK || b.mark == SQ_PATTERN_MARK {
		return query.ABSENT, ctx_raise(ctx, "pattern values cannot be operated on")
	}
	#partial switch e.op {
	case .Add, .Sub, .Mul, .Div, .Rem:
		if a.kind == .Absent || b.kind == .Absent {
			return query.ABSENT, ctx_raise(ctx, "absent is not allowed in arithmetic")
		}
		if val_is_null(a) || val_is_null(b) {
			return query.NULL, .Ok
		}
		#partial switch e.op {
		case .Add:
			if query.is_number(a) && query.is_number(b) { return query.num_add(ctx.h, a, b) }
			ta, tb := query.type_of(a), query.type_of(b)
			if ta == tb {
				#partial switch ta {
				case .String: return query.text_concat(ctx.h, a, b)
				case .Bytes:  return query.bytes_concat(ctx.h, a, b)
				case .Array:  return query.array_concat(ctx.h, a, b)
				}
			}
			return query.ABSENT, ctx_raise(ctx, "cannot apply '+' to ", type_name_of(ctx, a), " and ", type_name_of(ctx, b))
		case .Sub:
			if !query.is_number(a) || !query.is_number(b) { return query.ABSENT, ctx_raise(ctx, "'-' requires numbers") }
			return query.num_sub(ctx.h, a, b)
		case .Mul:
			if !query.is_number(a) || !query.is_number(b) { return query.ABSENT, ctx_raise(ctx, "'*' requires numbers") }
			return query.num_mul(ctx.h, a, b)
		case .Div:
			if !query.is_number(a) || !query.is_number(b) { return query.ABSENT, ctx_raise(ctx, "'/' requires numbers") }
			return query.num_div(ctx.h, a, b)
		case .Rem:
			if !query.is_number(a) || !query.is_number(b) { return query.ABSENT, ctx_raise(ctx, "'%' requires numbers") }
			return query.num_rem(ctx.h, a, b, truncate = false)
		}
	case .Same:
		if a.kind == .Absent || b.kind == .Absent {
			return query.ABSENT, ctx_raise(ctx, "'same' does not accept absent")
		}
		eq, est := query.values_same(ctx.h, a, b, ctx.steps)
		if est != .Ok { return query.ABSENT, est }
		return query.bool_value(eq), .Ok
	case .Is:
		if a.kind == .Absent || b.kind == .Absent {
			return query.ABSENT, ctx_raise(ctx, "'is' does not accept absent")
		}
		return query.bool_value(query.same_origin(a, b)), .Ok
	}
	return query.ABSENT, ctx_raise(ctx, "unsupported binary operator")
}

@(private)
eval_if :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	cond, st := eval_condition_value(ctx, e.cond)
	if st != .Ok { return query.ABSENT, st }
	if cond {
		return eval_value_expr(ctx, e.then_expr)
	}
	if e.has_else && e.else_expr != nil {
		return eval_value_expr(ctx, e.else_expr)
	}
	return query.ABSENT, .Ok
}

// ---------------------------------------------------------------------------
// Interpolation, constructors, `with`
// ---------------------------------------------------------------------------

@(private)
eval_interp_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	h := ctx.h
	out, aerr := make([dynamic]u8, 0, 32, query.heap_allocator(h))
	if aerr != nil { return query.NULL, query.fail_memory(h) }
	defer delete(out)
	for part in e.parts {
		if part.expr == nil {
			if !append_text_raw(&out, part.text) { return query.NULL, query.fail_memory(h) }
			continue
		}
		v, st := eval_value_expr(ctx, part.expr)
		if st != .Ok { return query.NULL, st }
		if v.kind == .Absent {
			query.release(h, v)
			return query.NULL, ctx_raise(ctx, "cannot interpolate absent")
		}
		t := query.type_of(v)
		if t == .Array || t == .Object {
			query.release(h, v)
			return query.NULL, ctx_raise(ctx, "cannot interpolate a container value")
		}
		if is_pattern_marker(v) {
			query.release(h, v)
			return query.NULL, ctx_raise(ctx, "cannot interpolate a pattern value")
		}
		ok, ts := scalar_text_to_buffer(ctx, &out, v)
		query.release(h, v)
		if ts != .Ok { return query.NULL, ts }
		if !ok { return query.NULL, ctx_raise(ctx, "value cannot be interpolated") }
	}
	return query.text_value(h, string(out[:]))
}

@(private)
Array_Append_Ctx :: struct {
	ctx:   ^Eval_Ctx,
	array: ^query.Value,
}

@(private)
array_append_sink :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	ac := (^Array_Append_Ctx)(raw)
	if st := query.append_owned(ac.ctx.h, ac.array, query.retain(v)); st != .Ok {
		return false, st
	}
	return true, .Ok
}

@(private)
eval_array_literal :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (out: query.Value, status: query.Status) {
	h := ctx.h
	arr := query.make_array(h, len(e.items)) or_return
	defer if status != .Ok { query.release(h, arr) }
	ac := Array_Append_Ctx{ctx = ctx, array = &arr}
	for item in e.items {
		if expr_is_seq_runtime(ctx, item.expr) {
			_, sst := eval_seq_expr(ctx, item.expr, array_append_sink, &ac)
			if sst != .Ok { return query.NULL, sst }
			continue
		}
		v, vst := eval_value_expr(ctx, item.expr)
		if vst != .Ok { return query.NULL, vst }
		if item.spread {
			if val_is_absent(v) || val_is_null(v) {
				query.release(h, v)
				continue
			}
			if query.type_of(v) != .Array {
				t := type_name_of(ctx, v)
				query.release(h, v)
				return query.NULL, ctx_raise(ctx, "array spread requires an array or sequence, got ", t)
			}
			_, sst := eval_array_items(ctx, v, array_append_sink, &ac)
			query.release(h, v)
			if sst != .Ok { return query.NULL, sst }
			continue
		}
		if v.kind == .Absent {
			query.release(h, v)
			return query.NULL, ctx_raise(ctx, "array literal cannot contain absent")
		}
		if is_pattern_marker(v) {
			query.release(h, v)
			return query.NULL, ctx_raise(ctx, "array literal cannot contain a pattern value")
		}
		query.append_owned(h, &arr, v) or_return
	}
	return arr, .Ok
}

@(private = "file")
eval_object_field_fast :: #force_inline proc(ctx: ^Eval_Ctx, val_e: ^Expr) -> (query.Value, query.Status) #no_bounds_check {
	if val_e != nil && val_e.kind == .Member {
		if base, ok := eval_borrowed_ident(ctx, val_e.base); ok && query.type_of(base) == .Object {
			mv, _, mst := query.member_fast(ctx.h, base, val_e.name, true)
			if mst != .Ok { _ = ctx_wrap_query_err(ctx, val_e.offset) }
			return mv, mst
		}
	}
	return eval_value_expr(ctx, val_e)
}

@(private)
eval_object_literal :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (out: query.Value, status: query.Status) {
	h := ctx.h
	obj := query.make_object(h, len(e.fields)) or_return
	defer if status != .Ok { query.release(h, obj) }
	if e.static_unique_keys {
		for f in e.fields {
			val := eval_object_field_fast(ctx, f.value) or_return
			if val.kind == .Absent { continue }
			if is_pattern_marker(val) {
				query.release(h, val)
				return query.NULL, ctx_raise(ctx, "object literal cannot contain a pattern value")
			}
			query.object_put_fresh(h, &obj, query.text_borrowed(f.key), val) or_return
		}
		return obj, .Ok
	}
	for f in e.fields {
		if f.spread {
			v := eval_value_expr(ctx, f.value) or_return
			if val_is_absent(v) || val_is_null(v) {
				query.release(h, v)
				continue
			}
			if query.type_of(v) != .Object {
				t := type_name_of(ctx, v)
				query.release(h, v)
				return query.NULL, ctx_raise(ctx, "object spread requires an object, got ", t)
			}
			mst := query.object_merge_into(h, &obj, v)
			query.release(h, v)
			if mst != .Ok { return query.NULL, mst }
			continue
		}
		key_val: query.Value
		if f.key_expr != nil {
			kv := eval_value_expr(ctx, f.key_expr) or_return
			if kv.kind == .Absent {
				query.release(h, kv)
				return query.NULL, ctx_raise(ctx, "computed object key cannot be absent")
			}
			if query.type_of(kv) != .String {
				t := type_name_of(ctx, kv)
				query.release(h, kv)
				return query.NULL, ctx_raise(ctx, "computed object key must be a string, got ", t)
			}
			kv2, kst2 := query.text_value(h, query.text_of(kv))
			query.release(h, kv)
			if kst2 != .Ok { return query.NULL, kst2 }
			key_val = kv2
		} else {
			key_val = query.text_borrowed(f.key)
		}
		val, vst := eval_value_expr(ctx, f.value)
		if vst != .Ok {
			if f.key_expr != nil { query.release(h, key_val) }
			return query.NULL, vst
		}
		if val.kind == .Absent {
			if f.key_expr != nil { query.release(h, key_val) }
			continue
		}
		if is_pattern_marker(val) {
			query.release(h, val)
			if f.key_expr != nil { query.release(h, key_val) }
			return query.NULL, ctx_raise(ctx, "object literal cannot contain a pattern value")
		}
		query.object_put(h, &obj, key_val, val) or_return
	}
	return obj, .Ok
}

// ---------------------------------------------------------------------------
// Fact read adapter (QL missing facts: absent / [])
// ---------------------------------------------------------------------------

@(private)
fact_kind_for_name :: #force_inline proc "contextless" (name: string) -> (tape.Fact_Kind, bool) {
	return query.fact_named(name)
}

@(private)
fact_repeated_kind :: proc(kind: tape.Fact_Kind) -> bool {
	#partial switch kind {
	case .Comment, .Comment_Inline, .Comment_Foot, .Instruction, .Instruction_Foot, .Directive:
		return true
	}
	return false
}

// Adapts a raw `query.fact_read` result to the sq fact contract. Consumes `res`.
@(private)
adapt_fact_result :: proc(ctx: ^Eval_Ctx, kind: tape.Fact_Kind, is_attr: bool, res: query.Value) -> (out: query.Value, status: query.Status) {
	h := ctx.h
	if is_attr {
		if val_is_null(res) {
			query.release(h, res)
			return query.ABSENT, .Ok
		}
		return res, .Ok
	}
	if kind == .Attribute {
		if val_is_null(res) {
			query.release(h, res)
			return query.make_array(h, 0)
		}
		if query.type_of(res) == .Object {
			obj := res
			defer query.release(h, obj)
			arr, ast := query.make_array(h, len(query.entries_of(obj)))
			if ast != .Ok { return query.NULL, ast }
			defer if status != .Ok { query.release(h, arr) }
			for e in query.entries_of(obj) {
				rec, rst := query.make_object(h, 2)
				if rst != .Ok { return query.NULL, rst }
				name_k := query.retain(e.key)
				val_v := query.retain(e.value)
				if ps := query.object_put_fresh(h, &rec, query.text_borrowed("name"), name_k); ps != .Ok {
					query.release(h, val_v)
					query.release(h, rec)
					return query.NULL, ps
				}
				if ps := query.object_put_fresh(h, &rec, query.text_borrowed("value"), val_v); ps != .Ok {
					query.release(h, rec)
					return query.NULL, ps
				}
				if ps := query.append_owned(h, &arr, rec); ps != .Ok { return query.NULL, ps }
			}
			return arr, .Ok
		}
		return res, .Ok
	}
	if fact_repeated_kind(kind) {
		if val_is_null(res) {
			query.release(h, res)
			return query.make_array(h, 0)
		}
		return res, .Ok
	}
	if val_is_null(res) {
		query.release(h, res)
		return query.ABSENT, .Ok
	}
	return res, .Ok
}

@(private)
sq_fact_read :: proc(ctx: ^Eval_Ctx, base: query.Value, name: string, attr: bool) -> (query.Value, query.Status) {
	h := ctx.h
	if attr {
		res, st := query.fact_read(h, base, .Attribute, name, true)
		if st != .Ok { return query.NULL, st }
		return adapt_fact_result(ctx, .Attribute, true, res)
	}
	kind, kok := query.fact_named(name)
	if !kok {
		return query.ABSENT, query.fail_unknown_fact(h, name)
	}
	res, st := query.fact_read(h, base, kind)
	if st != .Ok { return query.NULL, st }
	return adapt_fact_result(ctx, kind, false, res)
}

// ---------------------------------------------------------------------------
// Accessors
// ---------------------------------------------------------------------------

@(private)
Access_Args :: struct {
	idx:     query.Value,
	has_idx: bool,
	lo_val:  query.Value,
	has_lo:  bool,
	hi_val:  query.Value,
	has_hi:  bool,
}

@(private)
release_access_args :: proc(ctx: ^Eval_Ctx, aa: ^Access_Args) {
	if aa.has_idx { query.release(ctx.h, aa.idx) }
	if aa.has_lo { query.release(ctx.h, aa.lo_val) }
	if aa.has_hi { query.release(ctx.h, aa.hi_val) }
}

@(private)
eval_access_args :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (aa: Access_Args, status: query.Status) {
	defer if status != .Ok { release_access_args(ctx, &aa) }
	#partial switch e.kind {
	case .Index, .Opt_Index:
		aa.idx = eval_value_expr(ctx, e.lo) or_return
		aa.has_idx = true
	case .Slice, .Opt_Slice:
		if e.lo != nil {
			aa.lo_val = eval_value_expr(ctx, e.lo) or_return
			aa.has_lo = true
		}
		if e.hi != nil {
			aa.hi_val = eval_value_expr(ctx, e.hi) or_return
			aa.has_hi = true
		}
	}
	return aa, .Ok
}

@(private)
access_integer :: proc(v: query.Value) -> (int, bool) {
	if v.kind == .Absent || !query.is_number(v) { return 0, false }
	if i, ok := query.as_i64(v); ok {
		if i < i64(min(int)) { return min(int), true }
		if i > i64(max(int)) { return max(int), true }
		return int(i), true
	}
	f := query.as_f64(v)
	if math.is_nan(f) || math.is_inf(f, 0) || math.trunc(f) != f { return 0, false }
	if f < f64(min(int)) { return min(int), true }
	if f >= f64(max(int)) { return max(int), true }
	return int(f), true
}

@(private)
apply_access_value :: proc(ctx: ^Eval_Ctx, e: ^Expr, base: query.Value, aa: Access_Args) -> (query.Value, query.Status) {
	h := ctx.h
	defer query.release(h, base)
	opt := e.kind == .Opt_Member || e.kind == .Opt_Index || e.kind == .Opt_Slice
	if val_is_absent(base) {
		return query.ABSENT, .Ok
	}
	if e.kind == .Fact || e.kind == .Attr {
		return sq_fact_read(ctx, base, e.name, e.kind == .Attr)
	}
	if val_is_null(base) {
		return query.ABSENT, .Ok
	}
	#partial switch e.kind {
	case .Member, .Opt_Member:
		if query.type_of(base) != .Object {
			if opt { return query.ABSENT, .Ok }
			return query.ABSENT, ctx_raise(ctx, "cannot access member '", e.name, "' of ", type_name_of(ctx, base))
		}
		return query.member(h, base, e.name)
	case .Index, .Opt_Index:
		idx := aa.idx
		if idx.kind == .Absent {
			if opt { return query.ABSENT, .Ok }
			return query.ABSENT, ctx_raise(ctx, "index cannot be absent")
		}
		bt := query.type_of(base)
		if bt == .Object {
			if query.type_of(idx) != .String {
				if opt { return query.ABSENT, .Ok }
				return query.ABSENT, ctx_raise(ctx, "object index must be a string")
			}
			return query.member(h, base, query.text_of(idx))
		}
		if bt == .Array {
			i, ok := access_integer(idx)
			if !ok {
				if opt { return query.ABSENT, .Ok }
				return query.ABSENT, ctx_raise(ctx, "array index must be an integer")
			}
			return query.element(h, base, i)
		}
		if opt { return query.ABSENT, .Ok }
		return query.ABSENT, ctx_raise(ctx, "cannot index ", type_name_of(ctx, base), " with []")
	case .Slice, .Opt_Slice:
		bt := query.type_of(base)
		if bt != .Array && bt != .Bytes && bt != .String {
			if opt { return query.ABSENT, .Ok }
			return query.ABSENT, ctx_raise(ctx, "cannot slice ", type_name_of(ctx, base))
		}
		if (aa.has_lo && aa.lo_val.kind == .Absent) || (aa.has_hi && aa.hi_val.kind == .Absent) {
			if opt { return query.ABSENT, .Ok }
			return query.NULL, ctx_raise(ctx, "absent is not allowed as a slice bound")
		}
		from := aa.lo_val if aa.has_lo else query.NULL
		to := aa.hi_val if aa.has_hi else query.NULL
		res, st := query.slice(h, base, from, to, strict_int = true)
		if st != .Ok {
			if opt && h.err.kind == .Types {
				query.clear_error(h)
				return query.ABSENT, .Ok
			}
			if h.err.kind == .Types {
				query.clear_error(h)
				return query.NULL, ctx_raise(ctx, "slice bounds must be integers")
			}
			return query.NULL, st
		}
		return res, .Ok
	}
	return query.retain(base), .Ok
}

@(private)
eval_access_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	// Lazy catalog resolution for `sources.<alias>` and `sources["path/with/slashes.yaml"]`
	// without materializing the entire store.
	if ctx.opts.store_join != nil && ctx.opts.store_join.load_table != nil && sq_is_host_ident(e.base, .Sources) {
		#partial switch e.kind {
		case .Member, .Opt_Member:
			v, found, st := ctx_load_store_source(ctx, e.name)
			if st != .Ok { return query.ABSENT, st }
			return (v if found else query.ABSENT), .Ok
		case .Index, .Opt_Index:
			aa, ast := eval_access_args(ctx, e)
			if ast != .Ok { return query.ABSENT, ast }
			defer release_access_args(ctx, &aa)
			opt := e.kind == .Opt_Index
			if aa.idx.kind == .Absent {
				if opt { return query.ABSENT, .Ok }
				return query.ABSENT, ctx_raise(ctx, "index cannot be absent")
			}
			if query.type_of(aa.idx) != .String {
				if opt { return query.ABSENT, .Ok }
				return query.ABSENT, ctx_raise(ctx, "object index must be a string")
			}
			v, found, st := ctx_load_store_source(ctx, query.text_of(aa.idx))
			if st != .Ok { return query.ABSENT, st }
			return (v if found else query.ABSENT), .Ok
		}
	}
	base, bst := eval_value_expr(ctx, e.base)
	if bst != .Ok { return query.ABSENT, bst }
	aa, ast := eval_access_args(ctx, e)
	if ast != .Ok {
		query.release(ctx.h, base)
		return query.ABSENT, ast
	}
	defer release_access_args(ctx, &aa)
	return apply_access_value(ctx, e, base, aa)
}

// ---------------------------------------------------------------------------
// `with { ... }`
// ---------------------------------------------------------------------------

@(private)
eval_with :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	h := ctx.h
	base, bst := eval_value_expr(ctx, e.base)
	if bst != .Ok { return query.ABSENT, bst }
	for entry in e.with_entries {
		val, vst := eval_value_expr(ctx, entry.value)
		if vst != .Ok {
			query.release(h, base)
			return query.ABSENT, vst
		}
		if is_pattern_marker(val) {
			query.release(h, val)
			query.release(h, base)
			return query.ABSENT, ctx_raise(ctx, "pattern values cannot be used as fact values")
		}
		if base.kind == .Absent || val.kind == .Absent {
			query.release(h, val)
			continue
		}
		if entry.is_attr {
			nb, nst := query.fact_write_any(h, base, .Attribute, entry.name, true, val)
			if nst != .Ok { return query.ABSENT, nst }
			base = nb
		} else {
			kind, kok := fact_kind_for_name(entry.name)
			if !kok {
				query.release(h, val)
				query.release(h, base)
				return query.ABSENT, query.fail_unknown_fact(h, entry.name)
			}
			if kind == .Tag_Number {
				vt := query.type_of(val)
				if vt == .Array && query.length_of(h, val) == 0 {
					query.release(h, val)
					val = query.NULL
				} else if vt != .Null && !query.is_number(val) {
					query.release(h, val)
					query.release(h, base)
					return query.ABSENT, ctx_raise(ctx, "tag_number requires an integer")
				}
				kind = .Tag
			}
			nb, nst := query.fact_write_any(h, base, kind, "", false, val)
			if nst != .Ok { return query.ABSENT, nst }
			base = nb
		}
	}
	return base, .Ok
}

// ---------------------------------------------------------------------------
// Projection `[*]` and postfix access over sequences
// ---------------------------------------------------------------------------

@(private)
Project_Ctx :: struct {
	ctx:  ^Eval_Ctx,
	sink: Emit_Proc,
	user: rawptr,
}

@(private)
project_one_array :: proc(ctx: ^Eval_Ctx, arr: query.Value, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if val_is_absent(arr) || val_is_null(arr) {
		return true, .Ok
	}
	if query.type_of(arr) != .Array {
		return false, ctx_raise(ctx, "element projection requires an array, got ", type_name_of(ctx, arr))
	}
	return eval_array_items(ctx, arr, sink, user)
}

@(private)
project_seq_cb :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	pc := (^Project_Ctx)(raw)
	return project_one_array(pc.ctx, v, pc.sink, pc.user)
}

@(private)
eval_projection_seq :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	if expr_is_seq_runtime(ctx, e.base) {
		// Sequence bindings backed by a record array (`inputs` or a group's `into rows`)
		// treat `[*]` as iterating their elements directly without flattening array-valued rows.
		if e.base != nil && e.base.kind == .Ident {
			if (e.base.is_builtin && e.base.host == .Inputs) ||
			   (!e.base.is_builtin && !e.base.is_param && e.base.slot >= 0 && e.base.slot < len(ctx.seq_exprs) && ctx.seq_exprs[e.base.slot] == nil) {
				return eval_seq_expr(ctx, e.base, sink, user)
			}
		}
		pc := Project_Ctx{ctx = ctx, sink = sink, user = user}
		return eval_seq_expr(ctx, e.base, project_seq_cb, &pc)
	}
	base, bst := eval_value_expr(ctx, e.base)
	if bst != .Ok { return false, bst }
	defer query.release(ctx.h, base)
	return project_one_array(ctx, base, sink, user)
}

@(private)
Postfix_Seq_Ctx :: struct {
	ctx:  ^Eval_Ctx,
	e:    ^Expr,
	aa:   Access_Args,
	sink: Emit_Proc,
	user: rawptr,
}

@(private)
postfix_seq_cb :: proc(raw: rawptr, v: query.Value) -> (bool, query.Status) {
	pc := (^Postfix_Seq_Ctx)(raw)
	res, st := apply_access_value(pc.ctx, pc.e, query.retain(v), pc.aa)
	if st != .Ok { return false, st }
	return emit_single_value(pc.ctx, res, pc.sink, pc.user, check_pattern = false)
}

@(private)
eval_postfix_on_sequence :: proc(ctx: ^Eval_Ctx, e: ^Expr, sink: Emit_Proc, user: rawptr) -> (bool, query.Status) {
	aa, ast := eval_access_args(ctx, e)
	if ast != .Ok { return false, ast }
	defer release_access_args(ctx, &aa)
	pc := Postfix_Seq_Ctx{ctx = ctx, e = e, aa = aa, sink = sink, user = user}
	return eval_source_seq(ctx, e.base, postfix_seq_cb, &pc)
}
