package jsonpath

import "core:math"
import "core:mem"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/query"

// Filter expression evaluation, RFC 9535 §2.3.5.2.2 comparisons, and I-Regexp execution/cache.

@(private)
Dyn_Regex_Entry :: struct {
	pattern:  string,
	anchored: bool,
	valid:    bool,
	re:       ^regex.Regex,
}

@(private = "file")
DYN_REGEX_CAP :: 64

@(private)
Dyn_Regex_Cache :: struct {
	arena:   mem.Dynamic_Arena,
	ready:   bool,
	entries: [dynamic]Dyn_Regex_Entry,
	scratch: regex.Scratch,
}

// ---- Non-Recursive Fast Path for Simple Filter Expressions ----

@(private = "file")
is_wildcard_prefix_query :: proc "contextless" (segs: []Segment) -> bool {
	n := len(segs)
	if n == 0 {
		return false
	}
	last := segs[n - 1]
	if last.kind != .Child || len(last.selectors) != 1 || last.selectors[0].kind != .Wildcard {
		return false
	}
	for seg in segs[:n - 1] {
		if !is_static_seg(seg) {
			return false
		}
	}
	return true
}

@(private = "file")
is_simple_leaf_val :: proc "contextless" (e: ^Expr) -> bool {
	if e == nil {
		return false
	}
	if e.kind == .Literal {
		return true
	}
	if e.kind == .Query {
		for seg in e.query.segments {
			if !is_static_seg(seg) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
is_simple_val_expr :: proc "contextless" (e: ^Expr) -> bool {
	if is_simple_leaf_val(e) {
		return true
	}
	if e != nil && e.kind == .Func {
		if e.func == .Length && len(e.args) == 1 {
			return is_simple_leaf_val(e.args[0])
		}
		if e.func == .Count && len(e.args) == 1 && e.args[0].kind == .Query {
			return is_wildcard_prefix_query(e.args[0].query.segments)
		}
	}
	return false
}

@(private = "file")
is_simple_atom_bool :: proc "contextless" (e: ^Expr) -> bool {
	if e == nil {
		return false
	}
	#partial switch e.kind {
	case .Compare:
		return is_simple_val_expr(e.a) && is_simple_val_expr(e.b)
	case .Func:
		return (e.func == .Match || e.func == .Search) && e.pat_state != .Dynamic && len(e.args) == 2 && is_simple_val_expr(e.args[0])
	case .Query:
		return is_simple_leaf_val(e)
	}
	return false
}

@(private)
is_simple_bool_expr :: proc "contextless" (e: ^Expr) -> bool {
	if e == nil {
		return false
	}
	if is_simple_atom_bool(e) {
		return true
	}
	if e.kind == .Not {
		return is_simple_atom_bool(e.a)
	}
	if e.kind == .And || e.kind == .Or {
		return is_simple_atom_bool(e.a) && is_simple_atom_bool(e.b)
	}
	return false
}

@(private = "file")
eval_simple_leaf_val :: proc(m: ^Machine, e: ^Expr, cur: query.Value) -> (val: query.Value, owned: bool, ok: bool) {
	if e.kind == .Literal {
		return e.literal, false, true
	}
	start := m.root if e.query.kind == .Root else cur
	if len(e.query.segments) == 0 {
		return start, false, true
	}
	v, found, end := eval_static_chain_fast(m.h, start, e.query.segments, false)
	if end != .Done {
		abort_run(m, end)
		return query.ABSENT, false, false
	}
	return v if found else query.ABSENT, found, true
}

@(private = "file")
eval_simple_val :: proc(m: ^Machine, e: ^Expr, cur: query.Value) -> (val: query.Value, owned: bool, ok: bool) {
	if e.kind != .Func {
		return eval_simple_leaf_val(m, e, cur)
	}
	if e.func == .Length {
		arg, arg_owned := eval_simple_leaf_val(m, e.args[0], cur) or_return
		defer if arg_owned {
			query.release(m.h, arg)
		}
		out := query.ABSENT
		#partial switch query.type_of(arg) {
		case .String:
			out = query.int_value(i64(query.codepoint_count_of(arg)))
		case .Bytes:
			out = query.int_value(i64(len(query.bytes_of(arg))))
		case .Array, .Object:
			n := query.length_of(m.h, arg)
			if m.h.tainted || m.h.err.kind != .None {
				abort_run(m, status_to_end(m.h))
				return query.ABSENT, false, false
			}
			out = query.int_value(i64(n))
		}
		return out, false, true
	}
	// `.Count` over `prefix[*]`
	q := e.args[0].query
	start := m.root if q.kind == .Root else cur
	prefix := q.segments[:len(q.segments) - 1]
	cont := start
	owns_cont := false
	if len(prefix) > 0 {
		found: bool
		end: Run_End
		cont, found, end = eval_static_chain_fast(m.h, start, prefix, false)
		if end != .Done {
			abort_run(m, end)
			return query.ABSENT, false, false
		}
		if !found {
			return query.int_value(0), false, true
		}
		owns_cont = true
	}
	defer if owns_cont {
		query.release(m.h, cont)
	}
	vt := query.type_of(cont)
	if m.h.tainted {
		abort_run(m, .Tainted)
		return query.ABSENT, false, false
	}
	if vt != .Array && vt != .Object {
		return query.int_value(0), false, true
	}
	n := query.length_of(m.h, cont)
	if m.h.tainted || m.h.err.kind != .None {
		abort_run(m, status_to_end(m.h))
		return query.ABSENT, false, false
	}
	return query.int_value(i64(n)), false, true
}

@(private = "file")
eval_simple_atom_bool :: proc(m: ^Machine, e: ^Expr, cur: query.Value) -> (res: bool, ok: bool) {
	#partial switch e.kind {
	case .Compare:
		lhs, lhs_owned := eval_simple_val(m, e.a, cur) or_return
		defer if lhs_owned {
			query.release(m.h, lhs)
		}
		rhs, rhs_owned := eval_simple_val(m, e.b, cur) or_return
		defer if rhs_owned {
			query.release(m.h, rhs)
		}
		return eval_compare(m, lhs, rhs, e.op)
	case .Func:
		str_val, str_owned := eval_simple_val(m, e.args[0], cur) or_return
		defer if str_owned {
			query.release(m.h, str_val)
		}
		if e.pat_state != .Valid {
			return false, true
		}
		return run_regex(m, e.compiled_re, str_val)
	case .Query:
		start := m.root if e.query.kind == .Root else cur
		if len(e.query.segments) == 0 {
			return true, true
		}
		v, found, end := eval_static_chain_fast(m.h, start, e.query.segments, false)
		if found {
			query.release(m.h, v)
		}
		if end != .Done {
			abort_run(m, end)
			return false, false
		}
		return found, true
	}
	return false, true
}

@(private)
eval_simple_bool :: proc(m: ^Machine, e: ^Expr, cur: query.Value) -> (res: bool, ok: bool) {
	if e.kind == .And {
		a := eval_simple_atom_bool(m, e.a, cur) or_return
		if !a {
			return false, true
		}
		return eval_simple_atom_bool(m, e.b, cur)
	}
	if e.kind == .Or {
		a := eval_simple_atom_bool(m, e.a, cur) or_return
		if a {
			return true, true
		}
		return eval_simple_atom_bool(m, e.b, cur)
	}
	if e.kind == .Not {
		a := eval_simple_atom_bool(m, e.a, cur) or_return
		return !a, true
	}
	return eval_simple_atom_bool(m, e, cur)
}

// ---- Explicit-Stack Filter Expression Evaluation ----

@(private = "file")
push_expr :: #force_inline proc(m: ^Machine, expr: ^Expr, cur: query.Value, dest: Query_Dest) {
	push_eval_frame(m, {kind = .Expr, expr = expr, current = query.retain(cur), dest = dest})
}

@(private)
step_expr :: proc(m: ^Machine, f: ^Eval_Frame) {
	e := f.expr
	switch e.kind {
	case .Literal:
		query.release(m.h, m.res_val)
		m.res_val = e.literal
		pop_eval_frame(m)
	case .Paren, .Not:
		if f.stage == 0 {
			f.stage = 1
			push_expr(m, e.a, f.current, .Exists)
			return
		}
		if e.kind == .Not {
			m.res_bool = !m.res_bool
		}
		pop_eval_frame(m)
	case .Or, .And:
		if f.stage == 0 {
			f.stage = 1
			push_expr(m, e.a, f.current, .Exists)
			return
		}
		if f.stage == 1 {
			if m.res_bool == (e.kind == .Or) {
				pop_eval_frame(m)
				return
			}
			f.stage = 2
			push_expr(m, e.b, f.current, .Exists)
			return
		}
		pop_eval_frame(m)
	case .Query:
		if f.stage == 0 {
			f.stage, f.sub_bool, f.sub_count, f.sub_val = 1, false, 0, query.ABSENT
			start_val := m.root if e.query.kind == .Root else f.current
			push_eval_frame(m, {kind = .Seg_Step, segs = e.query.segments, val = query.retain(start_val), dest = f.dest, owner_idx = len(m.run.frames) - 1})
			return
		}
		#partial switch f.dest {
		case .Exists:
			m.res_bool = f.sub_bool
		case .Count:
			query.release(m.h, m.res_val)
			m.res_val = query.int_value(f.sub_count)
		case .Value:
			query.release(m.h, m.res_val)
			m.res_val, f.sub_val = f.sub_val, query.ABSENT
		}
		pop_eval_frame(m)
	case .Compare:
		if f.stage == 0 {
			f.stage = 1
			push_expr(m, e.a, f.current, .Value)
			return
		}
		if f.stage == 1 {
			f.saved_val, m.res_val, f.stage = m.res_val, query.ABSENT, 2
			push_expr(m, e.b, f.current, .Value)
			return
		}
		lhs, rhs := f.saved_val, m.res_val
		f.saved_val, m.res_val = query.ABSENT, query.ABSENT
		res, ok := eval_compare(m, lhs, rhs, e.op)
		query.release(m.h, lhs)
		query.release(m.h, rhs)
		if ok {
			m.res_bool = res
			pop_eval_frame(m)
		}
	case .Func:
		step_func_expr(m, f, e)
	}
}

@(private = "file")
step_func_expr :: proc(m: ^Machine, f: ^Eval_Frame, e: ^Expr) {
	switch e.func {
	case .Length:
		if f.stage == 0 {
			f.stage = 1
			push_expr(m, e.args[0], f.current, .Value)
			return
		}
		arg := m.res_val
		m.res_val = query.ABSENT
		out := query.ABSENT
		#partial switch query.type_of(arg) {
		case .String:
			out = query.int_value(i64(query.codepoint_count_of(arg)))
		case .Bytes:
			out = query.int_value(i64(len(query.bytes_of(arg))))
		case .Array, .Object:
			n := query.length_of(m.h, arg)
			if m.h.tainted || m.h.err.kind != .None {
				query.release(m.h, arg)
				abort_run(m, status_to_end(m.h))
				return
			}
			out = query.int_value(i64(n))
		}
		query.release(m.h, arg)
		m.res_val = out
		pop_eval_frame(m)
	case .Count, .Value:
		if f.stage == 0 {
			f.stage = 1
			push_expr(m, e.args[0], f.current, .Count if e.func == .Count else .Value)
			return
		}
		pop_eval_frame(m)
	case .Match, .Search:
		if f.stage == 0 {
			f.stage = 1
			push_expr(m, e.args[0], f.current, .Value)
			return
		}
		if f.stage == 1 {
			if e.pat_state != .Dynamic {
				str_val := m.res_val
				m.res_val = query.ABSENT
				defer query.release(m.h, str_val)
				hit, ok := false, true
				if e.pat_state == .Valid {
					hit, ok = run_regex(m, e.compiled_re, str_val)
				}
				if ok {
					m.res_bool = hit
					pop_eval_frame(m)
				}
				return
			}
			f.saved_val, m.res_val, f.stage = m.res_val, query.ABSENT, 2
			push_expr(m, e.args[1], f.current, .Value)
			return
		}
		str_val, pat_val := f.saved_val, m.res_val
		f.saved_val, m.res_val = query.ABSENT, query.ABSENT
		hit, ok := run_dynamic_regex(m, str_val, pat_val, anchored = e.func == .Match)
		query.release(m.h, str_val)
		query.release(m.h, pat_val)
		if ok {
			m.res_bool = hit
			pop_eval_frame(m)
		}
	}
}

// ---- RFC 9535 §2.3.5.2.2 Comparison Semantics ----

@(private = "file")
eval_compare :: proc(m: ^Machine, a, b: query.Value, op: Compare_Op) -> (res: bool, ok: bool) {
	switch op {
	case .Eq: return rfc_equal(m, a, b)
	case .Ne: return !(rfc_equal(m, a, b) or_return), true
	case .Lt: return rfc_less(m, a, b)
	case .Gt: return rfc_less(m, b, a)
	case .Le:
		if rfc_less(m, a, b) or_return {
			return true, true
		}
		return rfc_equal(m, a, b)
	case .Ge:
		if rfc_less(m, b, a) or_return {
			return true, true
		}
		return rfc_equal(m, a, b)
	}
	return false, true
}

@(private = "file")
rfc_equal :: proc(m: ^Machine, a, b: query.Value) -> (bool, bool) {
	ta, tb := query.type_of(a), query.type_of(b)
	if m.h.tainted {
		abort_run(m, .Tainted)
		return false, false
	}
	if ta == .Absent && tb == .Absent {
		return true, true
	}
	if ta != tb {
		return false, true
	}
	#partial switch ta {
	case .Null, .False, .True:
		return true, true
	case .Number:
		eq := query.numbers_equal(m.h, a, b)
		if m.h.tainted || m.h.err.kind != .None {
			abort_run(m, status_to_end(m.h))
			return false, false
		}
		return eq, true
	case .String:
		return query.text_of(a) == query.text_of(b), true
	case .Bytes:
		return query.compare_bytes(query.bytes_of(a), query.bytes_of(b)) == 0, true
	case .Array, .Object:
		if query.value_has_partial(a) || query.value_has_partial(b) {
			m.h.tainted = true
			abort_run(m, .Tainted)
			return false, false
		}
		eq, st := query.equal(m.h, a, b)
		if m.h.tainted || st != .Ok {
			abort_run(m, .Tainted if m.h.tainted else status_to_end(m.h))
			return false, false
		}
		return eq, true
	}
	return false, true
}

@(private = "file")
number_is_nan :: #force_inline proc(v: query.Value) -> bool {
	return v.kind != .Int && v.kind != .Big && math.is_nan(v.f if v.kind == .Double else query.as_f64(v))
}

@(private = "file")
rfc_less :: proc(m: ^Machine, a, b: query.Value) -> (bool, bool) {
	ta, tb := query.type_of(a), query.type_of(b)
	if m.h.tainted {
		abort_run(m, .Tainted)
		return false, false
	}
	if ta != tb {
		return false, true
	}
	#partial switch ta {
	case .Number:
		if a.kind == .Int && b.kind == .Int {
			return a.i < b.i, true
		}
		if number_is_nan(a) || number_is_nan(b) {
			return false, true
		}
		cmp := query.compare_numbers(m.h, a, b)
		if m.h.tainted || m.h.err.kind != .None {
			abort_run(m, status_to_end(m.h))
			return false, false
		}
		return cmp < 0, true
	case .String:
		return query.text_of(a) < query.text_of(b), true
	case .Bytes:
		return query.compare_bytes(query.bytes_of(a), query.bytes_of(b)) < 0, true
	}
	return false, true
}

// ---- I-Regexp Execution & Dynamic Cache ----

@(private = "file")
run_regex :: proc(m: ^Machine, re: ^regex.Regex, str_val: query.Value) -> (bool, bool) {
	if query.type_of(str_val) != .String {
		return false, true
	}
	c := &m.run.re_cache
	if c.scratch.held.gate == nil {
		sc, err := regex.scratch_make(query.heap_allocator(m.h))
		if err.kind != .None {
			abort_run(m, .Exceeded)
			return false, false
		}
		c.scratch = sc
	}
	bounded := m.has_steps && !m.steps_unlimited
	steps := u64(0)
	if bounded {
		steps = m.steps_left + m.steps_rem
		if steps == 0 {
			abort_run(m, .Exceeded)
			return false, false
		}
	}
	found, err := regex.search(re, query.text_of(str_val), 0, nil, &c.scratch, steps)
	if bounded {
		spent := c.scratch.spent
		if spent >= m.steps_left {
			rem_spent := spent - m.steps_left
			m.steps_left = 0
			m.steps_rem = 0 if rem_spent >= m.steps_rem else m.steps_rem - rem_spent
		} else {
			m.steps_left -= spent
		}
	}
	if err.kind != .None {
		abort_run(m, .Exceeded if err.kind == .Steps || err.kind == .Memory else .Failed)
		return false, false
	}
	return found, true
}

@(private = "file")
run_dynamic_regex :: proc(m: ^Machine, str_val, pat_val: query.Value, anchored: bool) -> (bool, bool) {
	if query.type_of(str_val) != .String || query.type_of(pat_val) != .String {
		return false, true
	}
	pat := query.text_of(pat_val)
	c := &m.run.re_cache
	for &e in c.entries {
		if e.anchored == anchored && e.pattern == pat {
			if !e.valid {
				return false, true
			}
			return run_regex(m, e.re, str_val)
		}
	}
	counted := query.heap_allocator(m.h)
	if !c.ready {
		mem.dynamic_arena_init(&c.arena, counted, counted, block_size = 8 << 10, out_band_size = 2 << 10)
		c.entries = make([dynamic]Dyn_Regex_Entry, 0, 8, counted)
		c.ready = true
	} else if len(c.entries) >= DYN_REGEX_CAP {
		clear(&c.entries)
		mem.dynamic_arena_reset(&c.arena)
	}
	arena_alloc := mem.dynamic_arena_allocator(&c.arena)
	re, state, oom := compile_iregexp(pat, anchored, arena_alloc, counted)
	pat_copy, serr := strings.clone(pat, arena_alloc)
	if oom || serr != nil {
		abort_run(m, .Exceeded)
		return false, false
	}
	if _, aerr := append(&c.entries, Dyn_Regex_Entry{pattern = pat_copy, anchored = anchored, valid = state == .Valid, re = re}); aerr != nil {
		abort_run(m, .Exceeded)
		return false, false
	}
	if state != .Valid {
		return false, true
	}
	return run_regex(m, re, str_val)
}

@(private)
compile_iregexp :: proc(pat: string, anchored: bool, allocator, scratch: mem.Allocator) -> (re: ^regex.Regex, state: Compiled_Pattern_State, oom: bool) {
	syntax: regex.Syntax = .I_Regexp_Anchored if anchored else .I_Regexp
	compiled, err := regex.compile(pat, syntax, {}, allocator, scratch, automaton = true, spans = false)
	if err.kind != .None {
		return nil, .Invalid, err.kind == .Memory
	}
	ptr, alloc_err := new_clone(compiled, allocator)
	if alloc_err != nil {
		return nil, .Invalid, true
	}
	return ptr, .Valid, false
}

@(private)
dyn_regex_destroy :: proc(c: ^Dyn_Regex_Cache) {
	if c.ready {
		delete(c.entries)
		mem.dynamic_arena_destroy(&c.arena)
	}
	regex.scratch_destroy(&c.scratch)
	c^ = {}
}
