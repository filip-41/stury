package sq

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "stury:lib/base/peg"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/query"

// Pattern matching (`match`, `for`/`join` patterns, pattern literals) over the compiled immutable
// `Program` automata with a per-run `regex.Scratch`.

@(private)
Pattern_Cap :: struct {
	name:  string,
	value: query.Value, // owned
}

@(private)
Pattern_Caps :: struct {
	items: [dynamic]Pattern_Cap,
}

@(private)
pattern_caps_init :: proc(caps: ^Pattern_Caps, h: ^query.Heap) {
	caps.items.allocator = query.heap_allocator(h)
}

@(private)
pattern_caps_destroy :: proc(h: ^query.Heap, caps: ^Pattern_Caps) {
	for it in caps.items { query.release(h, it.value) }
	delete(caps.items)
	caps^ = {}
}

@(private)
pattern_caps_truncate :: proc(h: ^query.Heap, caps: ^Pattern_Caps, saved_len: int) {
	if caps == nil { return }
	for i := saved_len; i < len(caps.items); i += 1 {
		query.release(h, caps.items[i].value)
	}
	resize(&caps.items, saved_len)
}

@(private)
alloc_regex_found :: proc(h: ^query.Heap, width: int, stack_buf: []int) -> (found: []int, heap_buf: []int, status: query.Status) {
	if width <= len(stack_buf) {
		return stack_buf[:width], nil, .Ok
	}
	arr, err := make([]int, width, query.heap_allocator(h))
	if err != nil {
		return nil, nil, query.fail_memory(h)
	}
	return arr, arr, .Ok
}

@(private)
pattern_caps_put :: proc(ctx: ^Eval_Ctx, caps: ^Pattern_Caps, name: string, v: query.Value) -> query.Status {
	if caps == nil || name == "" {
		query.release(ctx.h, v)
		return .Ok
	}
	if _, aerr := append(&caps.items, Pattern_Cap{name = name, value = v}); aerr != nil {
		query.release(ctx.h, v)
		return query.fail_memory(ctx.h)
	}
	return .Ok
}

@(private)
valid_regex_flags :: proc(flags_text: string) -> bool {
	for i in 0 ..< len(flags_text) {
		switch flags_text[i] {
		case 'i', 'm', 's', 'x':
		case:
			return false
		}
	}
	return true
}

@(private)
regex_search_for_pattern :: proc(ctx: ^Eval_Ctx, re: ^regex.Regex, s: string, start: int, found: []int) -> (bool, query.Status) {
	sc, sst := ctx_scratch(ctx)
	if sst != .Ok { return false, sst }
	hit, retry, rst := query.regex_search_bounded(re, sc, s, start, found, ctx.steps)
	if rst != .Ok {
		if ctx.h.err.kind != .None { return false, .Error }
		if retry {
			return false, ctx_raise(ctx, "regular expression match exceeded the retry limit")
		}
		_ = query.fail(ctx.h, .Budget, .None)
		ctx.h.err.budget = .Steps
		return false, .Error
	}
	return hit, .Ok
}

@(private)
capture_type_at :: #force_inline proc "contextless" (capture_types: []Capture_Type, g: int) -> Capture_Type {
	if g >= 0 && g < len(capture_types) {
		return capture_types[g]
	}
	return .String
}

@(private)
parse_typed_capture :: proc(raw: string, kind: Capture_Type) -> (query.Value, bool) {
	#partial switch kind {
	case .Int:
		parse_s := raw[1:] if len(raw) > 1 && raw[0] == '+' && raw[1] != '-' else raw
		if !spell.is_plain_int_dec(parse_s) { return query.ABSENT, false }
		n, pok := strconv.parse_i64_of_base(parse_s, 10)
		if !pok { return query.ABSENT, false }
		return query.int_value(n), true
	case .Float:
		parse_s := raw[1:] if len(raw) > 1 && raw[0] == '+' && raw[1] != '-' else raw
		sn, ok := spell.number_strict(transmute([]u8)parse_s, 0, u64(len(parse_s)))
		if !ok { return query.ABSENT, false }
		f: f64
		#partial switch sn.kind {
		case .Int:   f = f64(i64(sn.bits))
		case .Uint:  f = f64(sn.bits)
		case .Float: f = transmute(f64)sn.bits
		case .Wide:
			pf, pok := strconv.parse_f64(parse_s)
			if !pok { return query.ABSENT, false }
			f = pf
		}
		if math.is_nan(f) || math.is_inf(f, 0) { return query.ABSENT, false }
		return query.double_value(f), true
	case .Bool:
		if strings.equal_fold(raw, "true") { return query.TRUE, true }
		if strings.equal_fold(raw, "false") { return query.FALSE, true }
	}
	return query.ABSENT, false
}

@(private)
coerce_capture_value :: proc(
	h: ^query.Heap,
	raw: string,
	kind: Capture_Type,
) -> (val: query.Value, ok: bool, status: query.Status) {
	if kind == .String {
		tv, tst := query.text_value(h, raw)
		return tv, tst == .Ok, tst
	}
	v, pok := parse_typed_capture(raw, kind)
	return v, pok, .Ok
}

@(private)
regex_search_typed :: proc(
	ctx: ^Eval_Ctx,
	re: ^regex.Regex,
	s: string,
	start: int,
	found: []int,
	capture_types: []Capture_Type,
	overlap := false,
) -> (bool, query.Status) {
	has_typed := false
	for kind in capture_types {
		if kind != .String { has_typed = true; break }
	}
	if !has_typed {
		return regex_search_for_pattern(ctx, re, s, start, found)
	}
	for at := start; at <= len(s); {
		if at > start {
			if st := ctx_step(ctx); st != .Ok { return false, st }
		}
		hit, hst := regex_search_for_pattern(ctx, re, s, at, found)
		if hst != .Ok || !hit { return false, hst }
		valid := true
		for kind, g in capture_types {
			if kind == .String || 2 * g + 1 >= len(found) || found[2 * g] < 0 { continue }
			lo, hi := found[2 * g], found[2 * g + 1]
			if lo < 0 || hi < lo || hi > len(s) { valid = false; break }
			if _, ok := parse_typed_capture(s[lo:hi], kind); !ok { valid = false; break }
		}
		if valid { return true, .Ok }
		lo, hi := found[0], found[1]
		next_at := utf8_next_pos(s, lo) if overlap else (utf8_next_pos(s, hi) if hi == lo else hi)
		if next_at <= at { break }
		at = next_at
	}
	return false, .Ok
}

@(private)
regex_capture_value :: proc(
	h: ^query.Heap,
	s: string,
	found: []int,
	g: int,
	kind := Capture_Type.String,
) -> (query.Value, query.Status) {
	if g >= 0 && 2 * g + 1 < len(found) && found[2 * g] >= 0 {
		lo, hi := found[2 * g], found[2 * g + 1]
		if lo >= 0 && hi >= lo && hi <= len(s) {
			v, ok, st := coerce_capture_value(h, s[lo:hi], kind)
			if st != .Ok { return query.ABSENT, st }
			if ok { return v, .Ok }
		}
	}
	return query.ABSENT, .Ok
}

@(private)
for_each_named_capture :: proc(
	ctx: ^Eval_Ctx,
	names: []string,
	s: string,
	found: []int,
	capture_types: []Capture_Type,
	missing_as_null: bool,
	user: rawptr,
	fn: proc(ctx: ^Eval_Ctx, name: string, val: query.Value, user: rawptr) -> query.Status,
) -> query.Status {
	for g in 1 ..< len(names) {
		if names[g] == "" || g != query.regex_find_capture_group(names, names[g], found) { continue }
		cv, cst := regex_capture_value(ctx.h, s, found, g, capture_type_at(capture_types, g))
		if cst != .Ok { return cst }
		if missing_as_null && cv.kind == .Absent { cv = query.NULL }
		if st := fn(ctx, names[g], cv, user); st != .Ok { return st }
	}
	return .Ok
}

// Appends every named capture of `re` from `found` into `caps`, coalescing duplicate Oniguruma names.
@(private)
collect_regex_captures :: proc(
	ctx: ^Eval_Ctx,
	names: []string,
	s: string,
	found: []int,
	capture_types: []Capture_Type,
	caps: ^Pattern_Caps,
) -> query.Status {
	return for_each_named_capture(ctx, names, s, found, capture_types, false, caps, proc(ctx: ^Eval_Ctx, name: string, val: query.Value, user: rawptr) -> query.Status {
		return pattern_caps_put(ctx, (^Pattern_Caps)(user), name, val)
	})
}

@(private = "file")
regex_match_compiled :: proc(
	ctx: ^Eval_Ctx,
	pat_idx: int,
	val: query.Value,
	pat_captures: []Pattern_Capture,
	bind_slots: bool,
	caps: ^Pattern_Caps,
	err_msg: string,
) -> (bool, query.Status) {
	h := ctx.h
	if pat_idx < 0 || pat_idx >= len(ctx.prog.patterns) {
		return false, ctx_raise(ctx, err_msg)
	}
	cp := &ctx.prog.patterns[pat_idx]
	if !valid_regex_flags(cp.flags_text) { return false, ctx_raise(ctx, "invalid regex flag") }
	re := cp.regex
	if re == nil { return false, ctx_raise(ctx, err_msg) }
	if query.type_of(val) != .String { return false, .Ok }
	s := query.text_of(val)
	has_typed := len(cp.capture_types) > 0
	need_caps := (bind_slots && len(pat_captures) > 0) || caps != nil
	need_found := need_caps || has_typed
	names: []string
	found_stack: [64]int
	found_heap: []int
	found: []int
	if need_found {
		names = regex.group_names(re)
		ast: query.Status
		found, found_heap, ast = alloc_regex_found(h, max(2, 2 * len(names)), found_stack[:])
		if ast != .Ok { return false, ast }
	}
	defer if found_heap != nil { delete(found_heap, query.heap_allocator(h)) }
	hit, hst := regex_search_typed(ctx, re, s, 0, found, cp.capture_types)
	if hst != .Ok || !hit { return false, hst }
	if !need_caps { return true, .Ok }
	for cap in pat_captures {
		g := query.regex_find_capture_group(names, cap.name, found)
		cv, cst := regex_capture_value(h, s, found, g, capture_type_at(cp.capture_types, g))
		if cst != .Ok { return false, cst }
		if bind_slots && cap.slot >= 0 {
			ctx_set_slot(ctx, cap.slot, cv)
			cv = query.ABSENT
		}
		if caps != nil {
			if cs := pattern_caps_put(ctx, caps, cap.name, cv); cs != .Ok { return false, cs }
			cv = query.ABSENT
		}
		if cv.kind != .Absent { query.release(h, cv) }
	}
	if caps != nil && len(pat_captures) == 0 {
		if cs := collect_regex_captures(ctx, names, s, found, cp.capture_types, caps); cs != .Ok { return false, cs }
	}
	return true, .Ok
}

@(private)
get_compiled_peg :: proc(ctx: ^Eval_Ctx, idx: int) -> (^peg.Program, query.Status) {
	if idx < 0 || idx >= len(ctx.prog.pegs) || ctx.prog.pegs[idx].prog == nil {
		return nil, ctx_raise(ctx, "invalid compiled PEG grammar")
	}
	return ctx.prog.pegs[idx].prog, .Ok
}

@(private = "file")
collect_peg_object_captures :: proc(
	ctx: ^Eval_Ctx,
	pp: ^peg.Program,
	doc_val: query.Value,
	caps: ^Pattern_Caps,
) -> query.Status {
	h := ctx.h
	c, cst := query.cursor_open(h, doc_val)
	if cst != .Ok { return cst }
	defer query.cursor_close(&c)
	for {
		if sst := ctx_step(ctx); sst != .Ok { return sst }
		k, x, more, nst := query.cursor_next(h, &c)
		if nst != .Ok {
			query.release(h, k)
			query.release(h, x)
			return nst
		}
		if !more {
			query.release(h, k)
			query.release(h, x)
			break
		}
		key_s := query.text_of(k) if query.type_of(k) == .String else ""
		stable_name := ""
		for pk in pp.keys {
			if pk == key_s {
				stable_name = pk
				break
			}
		}
		query.release(h, k)
		if cs := pattern_caps_put(ctx, caps, stable_name, x); cs != .Ok {
			return cs
		}
	}
	return .Ok
}

@(private)
peg_match_compiled :: proc(
	ctx: ^Eval_Ctx,
	peg_idx: int,
	val: query.Value,
	pat_captures: []Pattern_Capture,
	bind_slots: bool,
	caps: ^Pattern_Caps,
	rule_name := "",
) -> (bool, query.Status) {
	h := ctx.h
	pp, ppst := get_compiled_peg(ctx, peg_idx)
	if ppst != .Ok { return false, ppst }
	entry := pp.entry_rule
	if len(rule_name) > 0 {
		if rule_name == "%skip" {
			return false, ctx_raise(ctx, "cannot use '%skip' as a parse entry rule")
		}
		rid, rok := peg.find_rule(pp, rule_name)
		if !rok {
			return false, ctx_raise(ctx, "unknown PEG rule '", rule_name, "'")
		}
		entry = rid
	}
	if val.kind == .Absent || query.type_of(val) != .String {
		return false, .Ok
	}
	s := query.text_of(val)
	sc, scst := ensure_peg_scratch(ctx)
	if scst != .Ok { return false, scst }
	need_caps := (bind_slots && len(pat_captures) > 0) || caps != nil
	if !need_caps {
		res, st := query.peg_match_full(h, pp, sc, s, entry, emit = false, budget = ctx.steps)
		if st != .Ok { return false, st }
		return res.status == .Ok, .Ok
	}
	origin, spans, has_source := peg_provenance_for_value(ctx, val)
	defer if spans != nil { delete(spans, query.heap_allocator(h)) }
	doc_val, res, st := query.peg_parse_to_document(
		h, pp, sc, s, entry,
		partial = false, start = 0,
		budget = ctx.steps, max_nodes = ctx.opts.max_nodes,
		origin = origin, synthetic = !has_source, origin_spans = spans,
	)
	if st != .Ok { return false, st }
	if res.status != .Ok { return false, .Ok }
	defer query.release(h, doc_val)
	is_obj := query.type_of(doc_val) == .Object
	for cap in pat_captures {
		cv := query.ABSENT
		if is_obj {
			mv, mst := query.member(h, doc_val, cap.name)
			if mst != .Ok { return false, mst }
			cv = mv
		}
		if bind_slots && cap.slot >= 0 {
			if caps != nil {
				ctx_set_slot(ctx, cap.slot, query.retain(cv))
			} else {
				ctx_set_slot(ctx, cap.slot, cv)
				cv = query.ABSENT
			}
		}
		if caps != nil {
			if cs := pattern_caps_put(ctx, caps, cap.name, cv); cs != .Ok { return false, cs }
			cv = query.ABSENT
		}
		if cv.kind != .Absent { query.release(h, cv) }
	}
	if caps != nil && len(pat_captures) == 0 && is_obj {
		if cs := collect_peg_object_captures(ctx, pp, doc_val, caps); cs != .Ok { return false, cs }
	}
	return true, .Ok
}

@(private)
Mismatch_Step :: struct {
	is_index: bool,
	index:    int,
	field:    string,
}

@(private)
Mismatch_Kind :: enum u8 {
	None,
	Absent,
	Expected_Type,
	Literal,
	Array_Len,
	Array_Min_Len,
	Elem_Absent,
	Missing_Field,
	Regex,
	Glob,
	Peg,
	Or_None,
}

@(private)
Mismatch_Info :: struct {
	kind:     Mismatch_Kind,
	expected: string,
	actual:   string,
	field:    string,
	want_n:   int,
	got_n:    int,
	steps:    [dynamic]Mismatch_Step,
}

@(private = "file")
set_mismatch :: #force_inline proc(m: ^Mismatch_Info, kind: Mismatch_Kind, expected := "", actual := "", field := "", want_n := 0, got_n := 0) {
	if m == nil { return }
	m.kind, m.expected, m.actual, m.field, m.want_n, m.got_n = kind, expected, actual, field, want_n, got_n
}

@(private)
format_mismatch_info :: proc(alloc: runtime.Allocator, m: ^Mismatch_Info) -> string {
	if m == nil || m.kind == .None { return "" }
	b: strings.Builder
	strings.builder_init(&b, alloc)
	#reverse for s in m.steps {
		if s.is_index {
			fmt.sbprintf(&b, "at index %d: ", s.index)
		} else {
			fmt.sbprintf(&b, "field '%s': ", s.field)
		}
	}
	switch m.kind {
	case .None:
	case .Absent:        strings.write_string(&b, "value is absent")
	case .Expected_Type: fmt.sbprintf(&b, "expected %s, got %s", m.expected, m.actual)
	case .Literal:       strings.write_string(&b, "literal mismatch")
	case .Array_Len:     fmt.sbprintf(&b, "expected array of %d %s, got %d", m.want_n, "element" if m.want_n == 1 else "elements", m.got_n)
	case .Array_Min_Len: fmt.sbprintf(&b, "expected array of at least %d %s, got %d", m.want_n, "element" if m.want_n == 1 else "elements", m.got_n)
	case .Elem_Absent:   fmt.sbprintf(&b, "element %d is absent", m.want_n)
	case .Missing_Field: fmt.sbprintf(&b, "missing field '%s'", m.field)
	case .Regex:         strings.write_string(&b, "regex pattern did not match")
	case .Glob:          strings.write_string(&b, "glob pattern did not match")
	case .Peg:           strings.write_string(&b, "PEG grammar did not match")
	case .Or_None:       strings.write_string(&b, "no alternative matched")
	}
	return strings.to_string(b)
}

// Matches `pat` against `val`. When `bind_slots` is true, pattern binders and regex captures
// write their lexical slots; otherwise binders act as wildcards and named captures can be
// collected into `caps`. Optional `mismatch` records the mismatch reason on failure.
@(private)
match_pattern :: proc(
	ctx: ^Eval_Ctx,
	pat: ^Pattern,
	val: query.Value,
	depth: int,
	bind_slots: bool,
	caps: ^Pattern_Caps = nil,
	mismatch: ^Mismatch_Info = nil,
) -> (matched: bool, status: query.Status) {
	if pat == nil { return true, .Ok }
	if ctx.depth + depth > ctx.max_depth {
		return false, query.fail(ctx.h, .Depth, .None)
	}
	if st := ctx_step(ctx); st != .Ok { return false, st }
	h := ctx.h
	saved_caps := len(caps.items) if caps != nil else 0
	defer if (!matched || status != .Ok) && caps != nil {
		pattern_caps_truncate(h, caps, saved_caps)
	}
	#partial switch pat.kind {
	case .Wildcard:
		if val.kind == .Absent { set_mismatch(mismatch, .Absent); return false, .Ok }
		return true, .Ok
	case .Absent:
		if val.kind != .Absent { set_mismatch(mismatch, .Expected_Type, "absent", type_name_of(ctx, val)); return false, .Ok }
		return true, .Ok
	case .Bind:
		if val.kind == .Absent { set_mismatch(mismatch, .Absent); return false, .Ok }
		if bind_slots && pat.slot >= 0 {
			ctx_set_slot(ctx, pat.slot, query.retain(val))
		}
		if caps != nil {
			if cs := pattern_caps_put(ctx, caps, pat.name, query.retain(val)); cs != .Ok { return false, cs }
		}
		return true, .Ok
	case .Null:
		if query.type_of(val) != .Null { set_mismatch(mismatch, .Expected_Type, "null", type_name_of(ctx, val)); return false, .Ok }
		return true, .Ok
	case .Bool:
		t := query.type_of(val)
		if t != .True && t != .False { set_mismatch(mismatch, .Expected_Type, "boolean", type_name_of(ctx, val)); return false, .Ok }
		if (t == .True) != pat.bool_val { set_mismatch(mismatch, .Literal); return false, .Ok }
		return true, .Ok
	case .Int, .Float:
		if is_pattern_marker(val) || !query.is_number(val) {
			set_mismatch(mismatch, .Expected_Type, "number", type_name_of(ctx, val))
			return false, .Ok
		}
		target := query.int_value(pat.int_val) if pat.kind == .Int else query.double_value(pat.float_val)
		if query.is_nan_value(val) || query.compare_numbers(h, val, target) != 0 {
			set_mismatch(mismatch, .Literal)
			return false, .Ok
		}
		return true, .Ok
	case .String:
		if query.type_of(val) != .String { set_mismatch(mismatch, .Expected_Type, "string", type_name_of(ctx, val)); return false, .Ok }
		if query.text_of(val) != pat.text { set_mismatch(mismatch, .Literal); return false, .Ok }
		return true, .Ok
	case .Array:
		if query.type_of(val) != .Array { set_mismatch(mismatch, .Expected_Type, "array", type_name_of(ctx, val)); return false, .Ok }
		n := query.length_of(h, val)
		required := len(pat.items)
		if pat.has_rest {
			if n < required { set_mismatch(mismatch, .Array_Min_Len, want_n = required, got_n = n); return false, .Ok }
		} else if n != required {
			set_mismatch(mismatch, .Array_Len, want_n = required, got_n = n)
			return false, .Ok
		}
		want_rest := pat.has_rest && pat.rest_name != ""
		rest := query.ABSENT
		c, cst := query.cursor_open(h, val)
		if cst != .Ok { return false, cst }
		defer query.cursor_close(&c)
		for item, i in pat.items {
			k, elem, more, nst := query.cursor_next(h, &c)
			query.release(h, k)
			if nst != .Ok { query.release(h, elem); return false, nst }
			if !more || elem.kind == .Absent {
				query.release(h, elem)
				set_mismatch(mismatch, .Elem_Absent, want_n = i)
				return false, .Ok
			}
			mok, mst := match_pattern(ctx, item, elem, depth + 1, bind_slots, caps, mismatch)
			query.release(h, elem)
			if mst != .Ok { return false, mst }
			if !mok {
				if mismatch != nil { append(&mismatch.steps, Mismatch_Step{is_index = true, index = i}) }
				return false, .Ok
			}
		}
		if want_rest {
			r, rst := query.make_array(h, max(n - required, 0))
			if rst != .Ok { return false, rst }
			rest = r
			for {
				if sst := ctx_step(ctx); sst != .Ok { query.release(h, rest); return false, sst }
				k, elem, more, nst := query.cursor_next(h, &c)
				query.release(h, k)
				if nst != .Ok { query.release(h, elem); query.release(h, rest); return false, nst }
				if !more { query.release(h, elem); break }
				if ast := query.append_owned(h, &rest, elem); ast != .Ok {
					query.release(h, rest)
					return false, ast
				}
			}
			if bind_slots && pat.rest_slot >= 0 {
				ctx_set_slot(ctx, pat.rest_slot, rest)
				rest = query.ABSENT
			}
			if caps != nil {
				if cs := pattern_caps_put(ctx, caps, pat.rest_name, rest); cs != .Ok { return false, cs }
				rest = query.ABSENT
			}
			if rest.kind != .Absent { query.release(h, rest) }
		}
		return true, .Ok
	case .Record:
		if query.type_of(val) != .Object { set_mismatch(mismatch, .Expected_Type, "object", type_name_of(ctx, val)); return false, .Ok }
		for f in pat.fields {
			mv, mst := query.member(h, val, f.key)
			if mst != .Ok { return false, mst }
			ok, pmst := match_pattern(ctx, f.pattern, mv, depth + 1, bind_slots, caps, mismatch)
			was_absent := mv.kind == .Absent
			query.release(h, mv)
			if pmst != .Ok { return false, pmst }
			if !ok {
				if mismatch != nil {
					if was_absent {
						clear(&mismatch.steps)
						set_mismatch(mismatch, .Missing_Field, field = f.key)
					} else {
						append(&mismatch.steps, Mismatch_Step{field = f.key})
					}
				}
				return false, .Ok
			}
		}
		if pat.has_rest && pat.rest_name != "" {
			rest, rst := query.make_object(h, 4)
			if rst != .Ok { return false, rst }
			c, cst := query.cursor_open(h, val)
			if cst != .Ok {
				query.release(h, rest)
				return false, cst
			}
			for {
				if sst := ctx_step(ctx); sst != .Ok {
					query.cursor_close(&c)
					query.release(h, rest)
					return false, sst
				}
				k, x, more, nst := query.cursor_next(h, &c)
				if nst != .Ok {
					query.release(h, k)
					query.release(h, x)
					query.cursor_close(&c)
					query.release(h, rest)
					return false, nst
				}
				if !more {
					query.release(h, k)
					query.release(h, x)
					break
				}
				ks := query.text_of(k)
				declared := false
				for f in pat.fields {
					if f.key == ks { declared = true; break }
				}
				if declared {
					query.release(h, k)
					query.release(h, x)
					continue
				}
				if ps := query.object_put(h, &rest, k, x); ps != .Ok {
					query.cursor_close(&c)
					query.release(h, rest)
					return false, ps
				}
			}
			query.cursor_close(&c)
			if bind_slots && pat.rest_slot >= 0 {
				ctx_set_slot(ctx, pat.rest_slot, rest)
				rest = query.ABSENT
			}
			if caps != nil {
				if cs := pattern_caps_put(ctx, caps, pat.rest_name, rest); cs != .Ok { return false, cs }
				rest = query.ABSENT
			}
			if rest.kind != .Absent { query.release(h, rest) }
		}
		return true, .Ok
	case .Regex:
		if query.type_of(val) != .String { set_mismatch(mismatch, .Expected_Type, "string", type_name_of(ctx, val)); return false, .Ok }
		ok, st := regex_match_compiled(ctx, pat.pattern_index, val, pat.captures, bind_slots, caps, "invalid compiled regex pattern")
		if st == .Ok && !ok { set_mismatch(mismatch, .Regex) }
		return ok, st
	case .Glob:
		if query.type_of(val) != .String { set_mismatch(mismatch, .Expected_Type, "string", type_name_of(ctx, val)); return false, .Ok }
		if pat.pattern_index < 0 || pat.pattern_index >= len(ctx.prog.patterns) {
			return false, ctx_raise(ctx, "invalid compiled glob pattern")
		}
		cp := &ctx.prog.patterns[pat.pattern_index]
		if !valid_regex_flags(cp.flags_text) { return false, ctx_raise(ctx, "invalid regex flag") }
		re := cp.regex
		if re == nil { return false, ctx_raise(ctx, "invalid compiled glob pattern") }
		hit, hst := regex_search_for_pattern(ctx, re, query.text_of(val), 0, nil)
		if hst != .Ok { return false, hst }
		if !hit { set_mismatch(mismatch, .Glob) }
		return hit, .Ok
	case .Structural:
		return match_pattern(ctx, pat.inner, val, depth + 1, bind_slots, caps, mismatch)
	case .Peg:
		if val.kind == .Absent { set_mismatch(mismatch, .Absent); return false, .Ok }
		if query.type_of(val) != .String { set_mismatch(mismatch, .Expected_Type, "string", type_name_of(ctx, val)); return false, .Ok }
		ok, st := peg_match_compiled(ctx, pat.pattern_index, val, pat.captures, bind_slots, caps)
		if st == .Ok && !ok { set_mismatch(mismatch, .Peg) }
		return ok, st
	case .Or:
		sub_m := mismatch if len(pat.alts) == 1 else nil
		for alt in pat.alts {
			alt_saved_caps := len(caps.items) if caps != nil else 0
			ok, ast := match_pattern(ctx, alt, val, depth + 1, bind_slots, caps, sub_m)
			if ast != .Ok {
				if bind_slots { bind_pattern_absent(ctx, alt) }
				return false, ast
			}
			if ok { return true, .Ok }
			if caps != nil { pattern_caps_truncate(h, caps, alt_saved_caps) }
			if bind_slots { bind_pattern_absent(ctx, alt) }
		}
		if len(pat.alts) != 1 { set_mismatch(mismatch, .Or_None) }
		return false, .Ok
	}
	return false, .Ok
}

@(private)
bind_pattern_absent :: proc(ctx: ^Eval_Ctx, pat: ^Pattern) {
	if pat == nil { return }
	#partial switch pat.kind {
	case .Bind:
		ctx_bind_slot_absent(ctx, pat.slot)
	case .Array:
		for item in pat.items { bind_pattern_absent(ctx, item) }
		if pat.has_rest && pat.rest_name != "" { ctx_bind_slot_absent(ctx, pat.rest_slot) }
	case .Record:
		for f in pat.fields { bind_pattern_absent(ctx, f.pattern) }
		if pat.has_rest && pat.rest_name != "" { ctx_bind_slot_absent(ctx, pat.rest_slot) }
	case .Regex, .Peg:
		for c in pat.captures { ctx_bind_slot_absent(ctx, c.slot) }
	case .Structural:
		bind_pattern_absent(ctx, pat.inner)
	case .Or:
		if len(pat.alts) > 0 { bind_pattern_absent(ctx, pat.alts[0]) }
	case .Wildcard, .Absent, .Null, .Bool, .Int, .Float, .String, .Glob:
	}
}

// Collects the slots a pattern binds (used to recognize join equality keys).
@(private)
collect_pattern_slots :: proc(pat: ^Pattern, out: ^[dynamic]int) -> bool {
	if pat == nil { return true }
	#partial switch pat.kind {
	case .Bind:
		if pat.slot >= 0 {
			if _, err := append(out, pat.slot); err != nil { return false }
		}
	case .Array:
		for item in pat.items { if !collect_pattern_slots(item, out) { return false } }
		if pat.has_rest && pat.rest_name != "" && pat.rest_slot >= 0 {
			if _, err := append(out, pat.rest_slot); err != nil { return false }
		}
	case .Record:
		for f in pat.fields { if !collect_pattern_slots(f.pattern, out) { return false } }
		if pat.has_rest && pat.rest_name != "" && pat.rest_slot >= 0 {
			if _, err := append(out, pat.rest_slot); err != nil { return false }
		}
	case .Regex, .Peg:
		for c in pat.captures {
			if c.slot >= 0 {
				if _, err := append(out, c.slot); err != nil { return false }
			}
		}
	case .Structural:
		return collect_pattern_slots(pat.inner, out)
	case .Or:
		if len(pat.alts) > 0 { return collect_pattern_slots(pat.alts[0], out) }
	case .Wildcard, .Absent, .Null, .Bool, .Int, .Float, .String, .Glob:
	}
	return true
}

@(private)
eval_match_value :: proc(ctx: ^Eval_Ctx, e: ^Expr) -> (query.Value, query.Status) {
	h := ctx.h
	subject, sst := eval_value_expr(ctx, e.subject)
	if sst != .Ok { return query.ABSENT, sst }
	defer query.release(h, subject)
	for &arm in e.arms {
		ok, mst := match_pattern(ctx, arm.pattern, subject, 0, true)
		if mst != .Ok { return query.ABSENT, mst }
		if !ok { continue }
		if arm.has_guard && arm.guard != nil {
			g, gst := eval_condition_value(ctx, arm.guard)
			if gst != .Ok { return query.ABSENT, gst }
			if !g { continue }
		}
		return eval_value_expr(ctx, arm.body)
	}
	if subject.kind == .Absent {
		return query.ABSENT, ctx_raise(ctx, "match expression had no matching arm for absent (add an 'absent -> ...' arm or coalesce with '??')")
	}
	return query.ABSENT, ctx_raise(ctx, "match expression had no matching arm")
}

// Matches a pattern value (compiled regex/glob handle or structural pattern literal).
@(private)
match_pattern_value :: proc(
	ctx: ^Eval_Ctx,
	pattern_val: query.Value,
	subject: query.Value,
	caps: ^Pattern_Caps = nil,
) -> (bool, query.Status) {
	if kind, idx, ok := pattern_marker_decode(pattern_val); ok {
		switch kind {
		case .Regex_Or_Glob:
			return regex_match_compiled(ctx, idx, subject, nil, false, caps, "invalid compiled pattern")
		case .Structural:
			if idx < 0 || idx >= len(ctx.prog.struct_patterns) {
				return false, ctx_raise(ctx, "invalid structural pattern")
			}
			return match_pattern(ctx, ctx.prog.struct_patterns[idx], subject, 0, false, caps)
		case .Peg:
			return peg_match_compiled(ctx, idx, subject, nil, false, caps)
		}
	}
	if query.type_of(pattern_val) == .String {
		if query.type_of(subject) != .String { return false, .Ok }
		return strings.contains(query.text_of(subject), query.text_of(pattern_val)), .Ok
	}
	return false, ctx_raise(ctx, "pattern argument must be a pattern literal or string")
}

// Regex helper used by regex_* builtins.
@(private)
get_regex_for_call :: proc(
	ctx: ^Eval_Ctx,
	pattern_val: query.Value,
	flags_text: string,
) -> (re: ^regex.Regex, capture_types: []Capture_Type, status: query.Status) {
	h := ctx.h
	if !valid_regex_flags(flags_text) {
		return nil, nil, ctx_raise(ctx, "invalid regex flag")
	}
	if kind, idx, ok := pattern_marker_decode(pattern_val); ok {
		switch kind {
		case .Structural:
			return nil, nil, ctx_raise(ctx, "a structural pattern cannot be used where a regular expression is required")
		case .Peg:
			return nil, nil, ctx_raise(ctx, "a PEG grammar cannot be used where a regular expression is required")
		case .Regex_Or_Glob:
		}
		if idx < 0 || idx >= len(ctx.prog.patterns) {
			return nil, nil, ctx_raise(ctx, "invalid compiled pattern")
		}
		cp := &ctx.prog.patterns[idx]
		if cp.kind != .Regex {
			return nil, nil, ctx_raise(ctx, "a glob pattern cannot be used where a regular expression is required")
		}
		if !valid_regex_flags(cp.flags_text) { return nil, nil, ctx_raise(ctx, "invalid regex flag") }
		if cp.regex == nil {
			return nil, nil, ctx_raise(ctx, "invalid compiled pattern")
		}
		extra := flags_from_text(flags_text)
		merged := cp.flags
		merged.fold = merged.fold || extra.fold
		merged.multiline = merged.multiline || extra.multiline
		merged.dotall = merged.dotall || extra.dotall
		merged.extend = merged.extend || extra.extend
		if merged == cp.flags {
			return cp.regex, cp.capture_types, .Ok
		}
		cache := ctx_regex_cache(ctx)
		if ctx.regex_cache_pinned == 0 { query.regex_cache_trim(cache) }
		compiled, cst := query.regex_compile(h, cache, query.text_borrowed(cp.pattern), .Oniguruma, merged)
		return compiled, cp.capture_types, cst
	}
	if query.type_of(pattern_val) != .String {
		return nil, nil, ctx_raise(ctx, "regular expression pattern must be a pattern literal or string")
	}
	cache := ctx_regex_cache(ctx)
	if ctx.regex_cache_pinned == 0 { query.regex_cache_trim(cache) }
	compiled, cst := query.regex_compile(h, cache, pattern_val, .Oniguruma, flags_from_text(flags_text))
	return compiled, nil, cst
}
