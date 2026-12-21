// Seeded deterministic sample documents of a `rules.Description`, each verified against `check.check_document`.
package schema

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

Sample_Options :: struct {
	seed:          u64,
	count:         int,
	depth:         int,
	tries:         int,
	size:          int,
	invalid:       bool,
	format_assert: bool,
	comments:      bool,
}

// Takes each sample, a document borrowed for the call: it does not own its source, which the sampler frees afterwards.
// Return `true` to continue generating samples, or `false` to stop early.
Sample_Sink :: #type proc(doc: ^tape.Document, user: rawptr) -> bool

@(private)
Gen :: struct {
	d:          ^rules.Description,
	state:      u64,
	extra:      int,
	room:       int,
	culprit:    rules.Node_Index,
	is_xml:     bool,
	xml_attrs:  map[rules.Node_Index]string,
	xml_id_seq: u64,
	scratch:    runtime.Allocator,
	eval:       ^mem.Dynamic_Arena,
	eval_a:     runtime.Allocator,
	backing:    runtime.Allocator,
	// Lazily initialized when a schema samples strings with `pattern`.
	re_arena:   mem.Dynamic_Arena,
	re_init:    bool,
	patterns:   rules.Programs,
	re_scratch: regex.Scratch,
	// The last sample `eval_sample` accepted, built on `eval`, which holds it until the next reset.
	tokens:     write.Token_Tape,
	doc:        tape.Document,
}

@(private)
below :: #force_inline proc "contextless" (g: ^Gen, n: int) -> int {
	return spell.splitmix_below(&g.state, n)
}

@(require_results)
sample_each :: proc(d: ^rules.Description, opts: Sample_Options, sink: Sample_Sink, user: rawptr, allocator := context.allocator) -> Error {
	if d == nil || d.root < 0 || int(d.root) >= len(d.nodes) {
		return make_error(.Bad_Option, "description", "empty description", allocator = allocator)
	}
	if sink == nil {
		return make_error(.Bad_Option, "sink", "nil sample sink", allocator = allocator)
	}
	if allocator.procedure == nil {
		return {kind = .No_Memory, message = "out of memory"}
	}
	asserted, aok := asserting(d, opts.format_assert, allocator)
	if !aok { return make_error(.No_Memory, "", "out of memory", allocator = allocator) }
	defer asserting_destroy(&asserted, opts.format_assert)
	plan, cerr := check.compile(&asserted, allocator)
	if cerr.kind != .None { return compile_failure(cerr) }
	defer check.plan_destroy(&plan)

	arena_block := 12 * 1024 if len(d.nodes) <= 32 else 64 * 1024
	arena, eval_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator, arena_block)
	defer mem.dynamic_arena_destroy(&arena)
	mem.dynamic_arena_init(&eval_arena, allocator, allocator, arena_block)
	defer mem.dynamic_arena_destroy(&eval_arena)

	g := Gen {
		d       = &asserted,
		state   = opts.seed,
		is_xml  = is_xml_sample_schema(&asserted, &plan),
		scratch = mem.dynamic_arena_allocator(&arena),
		eval    = &eval_arena,
		eval_a  = mem.dynamic_arena_allocator(&eval_arena),
		backing = allocator,
	}
	defer if g.re_init {
		regex.scratch_destroy(&g.re_scratch)
		mem.dynamic_arena_destroy(&g.re_arena)
	}

	for _ in 0 ..< max(opts.count, 1) {
		mem.dynamic_arena_reset(&arena)
		mem.dynamic_arena_reset(&eval_arena)
		g.xml_attrs = {}
		if !draw_verified(&g, &plan, opts) { return no_sample_error(&g, .No_Invalid_Sample if opts.invalid else .No_Sample, allocator) }
		if opts.comments && !attach_comments(&g) { return make_error(.No_Memory, "sample", "out of memory", allocator = allocator) }
		if !sink(&g.doc, user) { break }
	}
	return {}
}

@(require_results)
sample :: proc(d: ^rules.Description, opts := Sample_Options{}, allocator := context.allocator) -> ([]tape.Document, Error) {
	Collect :: struct { list: [dynamic]tape.Document, oom: bool }
	ctx := Collect{list = make([dynamic]tape.Document, 0, min(max(opts.count, 1), 64), allocator)}
	err := sample_each(d, opts, proc(doc: ^tape.Document, user: rawptr) -> bool {
		c := (^Collect)(user)
		if c.oom { return false }
		owning := doc^
		owning.flags += {.Owns_Src}
		cp, cerr := tape.clone_document(&owning, c.list.allocator)
		if cerr != nil { c.oom = true; return false }
		if _, aerr := append(&c.list, cp); aerr != nil { tape.destroy_document(&cp); c.oom = true; return false }
		return true
	}, &ctx, allocator)
	if err.kind != .None || ctx.oom {
		for &t in ctx.list { tape.destroy_document(&t) }
		delete(ctx.list)
		if err.kind == .None { return nil, make_error(.No_Memory, "sample", "out of memory", allocator = allocator) }
		return nil, err
	}
	return ctx.list[:], {}
}

@(private = "file")
no_sample_error :: proc(g: ^Gen, kind: Error_Kind, allocator: runtime.Allocator) -> Error {
	at := g.culprit if g.culprit != rules.NONE else g.d.root
	steps := make([dynamic]tape.Step, g.scratch)
	seen, serr := make([]bool, len(g.d.nodes), g.scratch)
	if serr != nil || len(seen) < len(g.d.nodes) {
		return make_error(kind, "sample", "no sample found", allocator = allocator)
	}
	ps := Path_Search{d = g.d, target = at, steps = &steps, seen = seen}
	return make_error(kind, "sample", "no sample found", 0, steps[:] if reaches_node(&ps, g.d.root, 0) else nil, allocator)
}

@(private = "file")
Path_Search :: struct {
	d:      ^rules.Description,
	target: rules.Node_Index,
	steps:  ^[dynamic]tape.Step,
	seen:   []bool,
}

@(private = "file", rodata) ARM_WORDS := [3]string{"allOf", "anyOf", "oneOf"}
@(private = "file", rodata) SINGLE_WORDS := [6]string{"not", "if", "then", "else", "unevaluatedItems", "unevaluatedProperties"}

@(private = "file")
reaches_node :: proc(s: ^Path_Search, at: rules.Node_Index, depth: int) -> bool {
	if at == s.target { return true }
	if at == rules.NONE || s.seen[at] || depth > 64 { return false }
	s.seen[at] = true
	n := &s.d.nodes[at]
	if r, ok := n.ref.?; ok && through_node(s, r, depth + 1, tape.Name(rules.ref_keyword(n))) { return true }
	if r, ok := n.dynamic_ref.?; ok && through_node(s, r, depth + 1, tape.Name(rules.dynamic_keyword(n))) { return true }
	for arms, word in ([3][]rules.Node_Index{n.all_of, n.any_of, n.one_of}) {
		for x, i in arms { if through_node(s, x, depth + 1, tape.Name(ARM_WORDS[word]), tape.Index(i)) { return true } }
	}
	for x, word in ([?]Maybe(rules.Node_Index){n.not, n.cond.test, n.cond.then, n.cond.other, n.unevaluated_items, n.unevaluated_properties}) {
		if id, ok := x.?; ok && through_node(s, id, depth + 1, tape.Name(SINGLE_WORDS[word])) { return true }
	}
	if n.array >= 0 {
		a := &s.d.arrays[n.array]
		for x, i in a.prefix { if through_node(s, x, depth + 1, tape.Name("items" if a.tuple else "prefixItems"), tape.Index(i)) { return true } }
		if through_node(s, a.items, depth + 1, tape.Name("additionalItems" if a.tuple else "items")) { return true }
		if c, ok := a.contains.?; ok && through_node(s, c, depth + 1, tape.Name("contains")) { return true }
	}
	if n.object >= 0 {
		o := &s.d.objects[n.object]
		for m in o.members { if through_node(s, m.node, depth + 1, tape.Name("properties"), tape.Name(m.name)) { return true } }
		for p in o.patterns { if through_node(s, p.node, depth + 1, tape.Name("patternProperties"), tape.Name(p.expression)) { return true } }
		dep_kw := "dependencies" if o.dependencies else "dependentSchemas"
		for dep in o.dependents { if dn, ok := dep.node.?; ok && through_node(s, dn, depth + 1, tape.Name(dep_kw), tape.Name(dep.name)) { return true } }
		if through_node(s, o.additional, depth + 1, tape.Name("additionalProperties")) || through_node(s, o.keys, depth + 1, tape.Name("propertyNames")) { return true }
	}
	if ao, has := rules.node_attributes(n); has {
		for m in s.d.objects[ao].members {
			if through_node(s, m.node, depth + 1, tape.Name("attributes"), tape.Name(m.name)) { return true }
		}
	}
	return false
}

@(private = "file")
through_node :: proc(s: ^Path_Search, node: rules.Node_Index, depth: int, steps: ..tape.Step) -> bool {
	if node == rules.NONE { return false }
	before := len(s.steps)
	if _, aerr := append(s.steps, ..steps); aerr != nil { return false }
	if reaches_node(s, node, depth) { return true }
	resize(s.steps, before)
	return false
}

// Token-tape format tagged with `FORMAT_ID_XML` so `check.check_document` activates XML attribute,
// `targetNamespace`, and content-model checking on sampled XML documents while `xml.write` still XML-escapes text.
@(private, rodata)
XML_SAMPLE_FORMAT := tape.Format {
	name      = "xml-tokens",
	id        = tape.FORMAT_ID_XML,
	options   = .None,
	facts     = tape.COMMENTS + {.Attribute},
	caps      = {.Json_Numbers},
	dups      = .Last,
	number    = tape.number_strict,
	same_text = tape.plain_same_text,
	key_hash  = tape.plain_key_hash,
}

@(private = "file")
is_xml_sample_schema :: proc "contextless" (d: ^rules.Description, plan: ^check.Plan) -> bool {
	if _, is_xml := d.ext.(rules.Xml_Schema_Ext); is_xml { return true }
	return plan.has_attrs || len(plan.target_ns) > 0
}

@(private = "file")
check_passed :: #force_inline proc "contextless" (valid: bool, sink: ^check.Sink, single_fail: bool) -> bool {
	return (!valid && len(sink.entries) == 1) if single_fail else valid
}

@(private)
eval_sample :: proc(g: ^Gen, plan: ^check.Plan, v: rules.Value, single_fail: bool) -> bool {
	mem.dynamic_arena_reset(g.eval)
	g.xml_id_seq = 0
	sink: check.Sink
	if single_fail { check.sink_init(&sink, g.eval_a) }
	defer if single_fail { check.sink_destroy(&sink) }
	if g.is_xml {
		ok: bool
		g.doc, ok = value_to_xml_tape(g, v, &g.tokens, g.eval_a)
		if !ok { return false }
		res := check.check_document(&g.doc, plan, {}, &sink if single_fail else nil, g.eval_a)
		valid := res.valid
		check.result_destroy(&res)
		return check_passed(valid, &sink, single_fail)
	}
	res := check.check_value(v, plan, {}, &sink if single_fail else nil, g.eval_a)
	valid := res.valid
	check.result_destroy(&res)
	if !check_passed(valid, &sink, single_fail) { return false }
	ok: bool
	g.doc, ok = value_to_tape(v, &g.tokens, g.eval_a)
	return ok
}

@(private = "file")
sample_val_cmp :: proc(a, b: rules.Value, scratch: runtime.Allocator) -> (cmp: int, ok: bool) {
	b1, b2: [64]u8 = ---, ---
	if at, _, aok := rules.value_number_text(a, b1[:], scratch); aok && spell.valid_decimal_text(at) {
		if bt, _, bok := rules.value_number_text(b, b2[:], scratch); bok && spell.valid_decimal_text(bt) {
			return spell.decimal_compare(spell.decimal_parse(at), spell.decimal_parse(bt)), true
		}
		return 0, false
	}
	if as, aok := a.(string); aok {
		if bs, bok := b.(string); bok {
			return strings.compare(as, bs), true
		}
		return 0, false
	}
	if ab, aok := a.(bool); aok {
		if bb, bok := b.(bool); bok {
			return (1 if ab else 0) - (1 if bb else 0), true
		}
	}
	return 0, false
}

@(private = "file")
bump_value :: proc(v: rules.Value, scratch: runtime.Allocator) -> (rules.Value, bool) {
	buf: [64]u8 = ---
	if nt, _, aok := rules.value_number_text(v, buf[:], scratch); aok && spell.valid_decimal_text(nt) {
		d := spell.decimal_parse(nt)
		if d.wide == "" && d.point <= 18 {
			if f, fok := strconv.parse_f64(nt); fok {
				s := strconv.write_float(buf[:], f + 1, 'g', -1, 64, {})
				if cp, cerr := strings.clone(s, scratch); cerr == nil {
					return rules.Number_Text{text = cp}, true
				}
			}
		}
	} else if s, sok := v.(string); sok {
		if cp, cerr := strings.concatenate({s, "x"}, scratch); cerr == nil { return cp, true }
	}
	return v, false
}

@(private = "file")
repair_sql_row :: proc(mems: []rules.Member_Value, checks: []rules.Sql_Check, scratch: runtime.Allocator) {
	passes := min(len(checks) * 2, 16)
	for _ in 0 ..< passes {
		changed := false
		for chk in checks {
			li, ri := -1, -1
			for m, idx in mems {
				if m.key == chk.lhs { li = idx }
				if m.key == chk.rhs { ri = idx }
			}
			if li < 0 || ri < 0 || li == ri { continue }
			cmp, ok := sample_val_cmp(mems[li].value, mems[ri].value, scratch)
			if !ok { continue }
			switch chk.op {
			case .Eq:
				if cmp != 0 {
					mems[ri].value = mems[li].value
					changed = true
				}
			case .Lt:
				if cmp > 0 {
					mems[li].value, mems[ri].value = mems[ri].value, mems[li].value
					changed = true
				} else if cmp == 0 {
					if nv, nok := bump_value(mems[ri].value, scratch); nok { mems[ri].value = nv; changed = true }
				}
			case .Lte:
				if cmp > 0 {
					mems[li].value, mems[ri].value = mems[ri].value, mems[li].value
					changed = true
				}
			case .Gt:
				if cmp < 0 {
					mems[li].value, mems[ri].value = mems[ri].value, mems[li].value
					changed = true
				} else if cmp == 0 {
					if nv, nok := bump_value(mems[li].value, scratch); nok { mems[li].value = nv; changed = true }
				}
			case .Gte:
				if cmp < 0 {
					mems[li].value, mems[ri].value = mems[ri].value, mems[li].value
					changed = true
				}
			case .Neq:
				if cmp == 0 {
					if nv, nok := bump_value(mems[ri].value, scratch); nok { mems[ri].value = nv; changed = true }
				}
			}
		}
		if !changed { break }
	}
}

@(private = "file")
repair_sql_checks :: proc(v: rules.Value, checks: []rules.Sql_Check, scratch: runtime.Allocator) {
	if mems, is_obj := v.([]rules.Member_Value); is_obj {
		repair_sql_row(mems, checks, scratch)
	} else if arr, is_arr := v.([]rules.Value); is_arr {
		for el in arr {
			if el_mems, is_obj2 := el.([]rules.Member_Value); is_obj2 {
				repair_sql_row(el_mems, checks, scratch)
			}
		}
	}
}

@(private = "file")
draw_verified :: proc(g: ^Gen, plan: ^check.Plan, opts: Sample_Options) -> bool {
	depth := min(opts.depth if opts.depth > 0 else 4, 32)
	tries := opts.tries if opts.tries > 0 else 64
	sql_checks: []rules.Sql_Check
	if sext, is_sql := g.d.ext.(rules.Sql_Table_Ext); is_sql {
		sql_checks = sext.checks
	}
	for attempt in 0 ..< tries {
		g.extra, g.room, g.culprit = min(attempt / 4, 16), opts.size if opts.size > 0 else 1 << 16, rules.NONE
		clear(&g.xml_attrs)
		v, drawn := draw_value(g, {g.d.root}, depth)
		if !drawn { continue }
		if opts.invalid {
			if break_value(g, plan, v) { return true }
		} else {
			if len(sql_checks) > 0 {
				repair_sql_checks(v, sql_checks, g.scratch)
			}
			if eval_sample(g, plan, v, false) {
				return true
			}
		}
	}
	return opts.invalid && break_value(g, plan, rules.Null{})
}

@(private)
spend :: #force_inline proc(g: ^Gen, n: int) -> bool { g.room -= n; return g.room >= 0 }

@(private = "file")
takes :: proc "contextless" (k: rules.Kinds, of: rules.Kind) -> bool { return of in k || (of == .Integer && .Number in k) }

@(private = "file")
FLATTEN_DEDUP_FROM :: 32

@(private = "file")
flatten_parts :: proc(g: ^Gen, out: ^[dynamic]rules.Node_Index, seen: ^map[rules.Node_Index]struct{}, node: rules.Node_Index, hops: int) -> bool {
	if node == rules.NONE { return true }
	if len(out^) >= FLATTEN_DEDUP_FROM {
		if seen.allocator.procedure == nil {
			m, merr := make(map[rules.Node_Index]struct{}, 64, g.scratch)
			if merr != nil { return false }
			seen^ = m
			for prev in out^ {
				if prev != rules.NONE { seen^[prev] = {} }
			}
		}
		if node in seen^ { return true }
		seen^[node] = {}
	}
	if hops > 128 { return false }
	if _, aerr := append(out, node); aerr != nil { return false }
	n := &g.d.nodes[node]
	if r, ok := n.ref.?; ok && !flatten_parts(g, out, seen, r, hops + 1) { return false }
	if r, ok := n.dynamic_ref.?; ok && !flatten_parts(g, out, seen, r, hops + 1) { return false }
	for a in n.all_of { if !flatten_parts(g, out, seen, a, hops + 1) { return false } }
	for arms in ([2][]rules.Node_Index{n.any_of, n.one_of}) {
		if len(arms) > 0 && !flatten_parts(g, out, seen, arms[below(g, len(arms))], hops + 1) { return false }
	}
	if test, ok := n.cond.test.?; ok {
		then, has_then := n.cond.then.?
		other, has_other := n.cond.other.?
		if below(g, 2) == 0 {
			if !flatten_parts(g, out, seen, test, hops + 1) || (has_then && !flatten_parts(g, out, seen, then, hops + 1)) { return false }
		} else if has_other && !flatten_parts(g, out, seen, other, hops + 1) {
			return false
		}
	}
	return true
}

@(private)
draw_value :: proc(g: ^Gen, given: []rules.Node_Index, depth: int, only_string := false) -> (v: rules.Value, ok: bool) {
	defer if !ok && g.culprit == rules.NONE {
		for p in given { if p != rules.NONE { g.culprit = p } }
	}
	if depth < -6 || !spend(g, 1) { return }
	all: []rules.Node_Index
	single_rule: [1]^rules.Rules
	list: []^rules.Rules
	if len(given) == 1 && given[0] != rules.NONE {
		n := &g.d.nodes[given[0]]
		if n.ref == nil && n.dynamic_ref == nil && len(n.all_of) == 0 && len(n.any_of) == 0 && len(n.one_of) == 0 && n.cond.test == nil {
			all = given
			single_rule[0] = &n.rules
			list = single_rule[:]
		}
	}
	if all == nil {
		all_dyn := make([dynamic]rules.Node_Index, g.scratch)
		seen: map[rules.Node_Index]struct{}
		for p in given {
			if !flatten_parts(g, &all_dyn, &seen, p, 0) { return }
		}
		all = all_dyn[:]
	}
	for p in all {
		if p == rules.NONE { continue }
		n := &g.d.nodes[p]
		if n.const_of != nil {
			if only_string && rules.value_kind(n.const_of) != .String { return }
			return n.const_of, true
		}
		if n.has_enum {
			if !only_string {
				if len(n.enum_of) == 0 { return }
				return n.enum_of[below(g, len(n.enum_of))], true
			}
			str_cands := make([dynamic]rules.Value, g.scratch)
			for ev in n.enum_of {
				if rules.value_kind(ev) == .String { append(&str_cands, ev) }
			}
			if len(str_cands) == 0 { return }
			return str_cands[below(g, len(str_cands))], true
		}
	}
	allowed := rules.Kinds{.String} if only_string else (rules.EVERY_KIND - {.Bytes})
	if depth <= 0 { allowed -= {.Array, .Object} }
	for p in all {
		if p == rules.NONE { continue }
		k := g.d.nodes[p].kinds
		if .Number in k { k += {.Integer} }
		allowed &= k
	}
	count := card(allowed)
	if count == 0 { return }
	at := below(g, count)
	bits := transmute(u8)allowed
	for _ in 0 ..< at { bits &= bits - 1 }
	kind := rules.Kind(intrinsics.count_trailing_zeros(bits))
	if kind == .Null { return rules.Null{}, true }
	if kind == .Bool { return below(g, 2) == 0, true }
	inline_rules: [8]^rules.Rules = ---
	if list == nil {
		if len(all) <= len(inline_rules) {
			rn := 0
			for p in all {
				if p != rules.NONE {
					inline_rules[rn] = &g.d.nodes[p].rules
					rn += 1
				}
			}
			list = inline_rules[:rn]
		} else {
			list_dyn := make([dynamic]^rules.Rules, 0, len(all), g.scratch)
			for p in all {
				if p != rules.NONE { append(&list_dyn, &g.d.nodes[p].rules) }
			}
			list = list_dyn[:]
		}
	}
	#partial switch kind {
	case .Integer, .Number: return draw_number(g, list, kind == .Integer)
	case .String:           return draw_string(g, list)
	case .Array:            return draw_array(g, list, all, depth)
	case .Object:           return draw_object(g, all, list, depth)
	}
	return
}

@(private = "file")
draw_array :: proc(g: ^Gen, list: []^rules.Rules, parts: []rules.Node_Index, depth: int) -> (v: rules.Value, ok: bool) {
	lo, hi, unique := u64(0), max(u64), false
	for r in list { lo, hi, unique = max(lo, r.min_items), min(hi, r.max_items.? or_else max(u64)), unique || r.unique }
	blocks := make([dynamic]^rules.Array, g.scratch)
	rem_need := make([dynamic]u64, g.scratch)
	max_need, max_prefix := u64(0), 0
	for p in parts {
		if p == rules.NONE || g.d.nodes[p].array < 0 { continue }
		a := &g.d.arrays[g.d.nodes[p].array]
		append(&blocks, a)
		max_prefix = max(max_prefix, len(a.prefix))
		bneed := u64(0)
		if a.contains != nil {
			bneed = a.min_contains.? or_else 1
			if bneed > (a.max_contains.? or_else max(u64)) { return }
			max_need = max(max_need, bneed)
		}
		append(&rem_need, bneed)
	}
	lo = max(lo, max_need)
	if lo > hi || lo > u64(max(g.room, 0)) { return }
	target := min(hi, lo + u64(below(g, 3 + g.extra))) if depth > 0 else lo
	items := make([dynamic]rules.Value, g.scratch)
	base_at := make([dynamic]rules.Node_Index, g.scratch)
	with_contains := make([dynamic]rules.Node_Index, g.scratch)
	used_contains := make([]bool, len(blocks), g.scratch)
	for i := 0; ; i += 1 {
		still_need := false
		for rn in rem_need { if rn > 0 { still_need = true; break } }
		if (u64(i) >= target && !still_need) || u64(i) >= hi || u64(i) >= u64(max(g.room, 0)) { break }
		clear(&base_at)
		for a in blocks {
			if i < len(a.prefix) { append(&base_at, a.prefix[i]) } else if a.items != rules.NONE { append(&base_at, a.items) }
		}
		clear(&with_contains)
		append(&with_contains, ..base_at[:])
		mem.zero_slice(used_contains)
		tried_contains := false
		for a, bi in blocks {
			if c, has := a.contains.?; has && rem_need[bi] > 0 && (i >= max_prefix || u64(i) + rem_need[bi] >= hi) {
				append(&with_contains, c)
				used_contains[bi], tried_contains = true, true
			}
		}
		e: rules.Value
		got, matched_contains := false, false
		if tried_contains {
			for _ in 0 ..< (6 if unique else 1) {
				if e, got = draw_value(g, with_contains[:], depth - 1); got && !(unique && val_repeated(g, items[:], e)) { matched_contains = true; break }
			}
		}
		if !got {
			for _ in 0 ..< (6 if unique else 1) {
				if e, got = draw_value(g, base_at[:], depth - 1); got && !(unique && val_repeated(g, items[:], e)) { break }
			}
		}
		if !got {
			if u64(i) < lo || still_need { return }
			break
		}
		if matched_contains {
			for bi in 0 ..< len(rem_need) { if used_contains[bi] && rem_need[bi] > 0 { rem_need[bi] -= 1 } }
		}
		append(&items, e)
	}
	for rn in rem_need { if rn > 0 { return } }
	if u64(len(items)) < lo { return }
	return items[:], true
}

@(private = "file")
val_repeated :: proc(g: ^Gen, items: []rules.Value, e: rules.Value) -> bool {
	// `g.eval` holds no live `draw_value` allocations; resetting it here is safe.
	mem.dynamic_arena_reset(g.eval)
	for x in items {
		if eq, err := rules.value_equal(x, e, .Last, g.eval_a); err == nil && eq { return true }
	}
	return false
}

@(private = "file")
Obj_Entry :: struct {
	name:     string,
	parts:    [dynamic]rules.Node_Index,
	required: bool,
}

@(private = "file")
add_block_members :: proc(g: ^Gen, entries: ^[dynamic]Obj_Entry, b: ^rules.Object) {
	for &m in b.members {
		e := obj_entry(g, entries, m.name)
		if e == nil { return }
		e.required ||= m.required
		if !m.only_required { append(&e.parts, m.node) }
	}
}

@(private = "file")
draw_object :: proc(g: ^Gen, parts: []rules.Node_Index, list: []^rules.Rules, depth: int) -> (v: rules.Value, ok: bool) {
	blocks := make([dynamic]^rules.Object, g.scratch)
	entries := make([dynamic]Obj_Entry, g.scratch)
	for p in parts {
		if p != rules.NONE && g.d.nodes[p].object >= 0 { append(&blocks, &g.d.objects[g.d.nodes[p].object]) }
	}
	for b in blocks { add_block_members(g, &entries, b) }
	seen_deps := make(map[rules.Node_Index]bool, g.scratch)
	for _ in 0 ..< 4 {
		for b_i := 0; b_i < len(blocks); b_i += 1 {
			b := blocks[b_i]
			for dep in b.dependents {
				if !entry_present(entries[:], dep.name, depth) { continue }
				for name in dep.required { if e := obj_entry(g, &entries, name); e != nil { e.required = true } }
				if dn, has_dn := dep.node.?; has_dn && !seen_deps[dn] {
					seen_deps[dn] = true
					dep_parts := make([dynamic]rules.Node_Index, g.scratch)
					dep_seen: map[rules.Node_Index]struct{}
					if flatten_parts(g, &dep_parts, &dep_seen, dn, 0) {
						for dp in dep_parts {
							if dp == rules.NONE { continue }
							if !takes(g.d.nodes[dp].kinds, .Object) { g.culprit = dp; return }
							if g.d.nodes[dp].object >= 0 {
								db := &g.d.objects[g.d.nodes[dp].object]
								append(&blocks, db)
								add_block_members(g, &entries, db)
							}
						}
					}
				}
			}
		}
	}
	for &e in entries {
		for b in blocks {
			if !block_listed(b, e.name) && b.additional != rules.NONE { append(&e.parts, b.additional) }
		}
	}
	least, most := u64(0), max(u64)
	for r in list {
		least = max(least, r.min_members)
		most = min(most, r.max_members.? or_else max(u64))
	}
	if least > most || least > u64(max(g.room, 0)) { return }
	wanted := make([dynamic]Obj_Entry, g.scratch)
	for &e, idx in entries {
		if e.required || (depth > 0 && below(g, 2) == 0) || u64(len(wanted) + (len(entries) - idx - 1)) < least { append(&wanted, e) }
	}
	more := u64(0)
	for b in blocks {
		for p in b.patterns {
			if depth <= 0 { continue }
			re: ^regex.Regex
			for tries := 0; (u64(len(wanted)) < least || (tries == 0 && below(g, 2) == 0)) && u64(len(wanted)) < most && tries < 8; tries += 1 {
				name, rerr := regex.sample(p.expression, &g.state, g.extra + tries, 0, g.scratch, g.backing)
				if rerr.kind != .None { continue }
				if tries > 0 && (entry_named(entries[:], name) || entry_named(wanted[:], name)) {
					name = fmt.aprintf("%s%c", name, 'a' + u8(tries % 26), allocator = g.scratch)
				}
				if entry_named(entries[:], name) || entry_named(wanted[:], name) { continue }
				if tries > 0 {
					if re == nil { re = sample_pattern_regex(g, p.expression) }
					if re != nil {
						if hit, serr := regex.search(re, name, 0, nil, &g.re_scratch, regex.STEP_LIMIT); serr.kind != .None || !hit { continue }
					}
				}
				e := Obj_Entry{name = name, parts = make([dynamic]rules.Node_Index, g.scratch)}
				append(&e.parts, p.node)
				append(&wanted, e)
				if u64(len(wanted)) >= least { break }
			}
		}
		if len(b.members) == 0 && b.additional != rules.NONE && g.d.nodes[b.additional].kinds != {} && len(wanted) == 0 && depth > 0 {
			more = u64(1 + below(g, 2))
		}
	}
	for u64(len(wanted)) < least + more && u64(len(wanted)) < most {
		name, found_fresh := "", false
		for retry in 0 ..< 8 {
			cand, cok := draw_key_text(g, blocks[:], len(wanted) + retry)
			if !cok { break }
			if !entry_named(wanted[:], cand) {
				name, found_fresh = cand, true
				break
			}
		}
		if !found_fresh { break }
		e := Obj_Entry{name = name, parts = make([dynamic]rules.Node_Index, g.scratch)}
		for b in blocks { if b.additional != rules.NONE { append(&e.parts, b.additional) } }
		for p in parts {
			if p != rules.NONE { if u, has := g.d.nodes[p].unevaluated_properties.?; has { append(&e.parts, u) } }
		}
		append(&wanted, e)
	}
	out := make([dynamic]rules.Member_Value, g.scratch)
	for e in wanted {
		if u64(len(out)) >= most { break }
		x, got := draw_value(g, e.parts[:], depth - 1)
		if !got { if e.required { return }; continue }
		if g.is_xml && !e.required {
			if arr, is_arr := x.([]rules.Value); is_arr && len(arr) == 0 { continue }
		}
		append(&out, rules.Member_Value{key = e.name, value = x})
	}
	if u64(len(out)) < least { return }
	return out[:], true
}

@(private = "file")
obj_entry :: proc(g: ^Gen, entries: ^[dynamic]Obj_Entry, name: string) -> ^Obj_Entry {
	for &e in entries { if e.name == name { return &e } }
	e := Obj_Entry{name = name, parts = make([dynamic]rules.Node_Index, g.scratch)}
	if _, err := append(entries, e); err != nil { return nil }
	return &entries[len(entries) - 1]
}

@(private = "file")
block_listed :: proc "contextless" (b: ^rules.Object, name: string) -> bool {
	for m in b.members { if m.name == name && !m.only_required { return true } }
	return false
}

@(private = "file")
entry_named :: proc "contextless" (entries: []Obj_Entry, name: string) -> bool {
	for e in entries { if e.name == name { return true } }
	return false
}

@(private = "file")
entry_present :: proc "contextless" (entries: []Obj_Entry, name: string, depth: int) -> bool {
	for e in entries { if e.name == name { return e.required || depth > 0 } }
	return false
}

@(private = "file")
draw_key_text :: proc(g: ^Gen, blocks: []^rules.Object, i: int) -> (string, bool) {
	at := make([dynamic]rules.Node_Index, g.scratch)
	for b in blocks { if b.keys != rules.NONE { append(&at, b.keys) } }
	if len(at) > 0 {
		k, ok := draw_value(g, at[:], 0, only_string = true)
		if !ok { return "", false }
		buf: [256]u8 = ---
		t, owned, tok := rules.value_string(k, buf[:], g.scratch)
		if !tok { return "", false }
		return t if owned else strings.clone(t, g.scratch), true
	}
	return fmt.aprintf("k%d", i + 1, allocator = g.scratch), true
}
