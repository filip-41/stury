// Seeded deterministic sample documents of a `rules.Description`, each verified against `check.check_document`.
package schema

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/core/docbuf"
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
Sample_Sink :: #type proc(doc: ^tape.Document, user: rawptr)

@(private)
Part :: struct {
	node: rules.Node_Index,
}

@(private)
Gen :: struct {
	d:          ^rules.Description,
	state:      u64,
	extra:      int,
	room:       int,
	culprit:    rules.Node_Index,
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
rng_next :: #force_inline proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9e3779b97f4a7c15
	z := state^
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

@(private)
below :: #force_inline proc "contextless" (g: ^Gen, n: int) -> int {
	return int(rng_next(&g.state) % u64(max(n, 1)))
}

@(require_results)
sample_each :: proc(d: ^rules.Description, opts: Sample_Options, sink: Sample_Sink, user: rawptr, allocator := context.allocator) -> Error {
	if d == nil || d.root < 0 || int(d.root) >= len(d.nodes) {
		return make_error(.Bad_Option, "description", "empty description", allocator = allocator)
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
		if !draw_verified(&g, &plan, opts) { return no_sample_error(&g, .No_Invalid_Sample if opts.invalid else .No_Sample, allocator) }
		if opts.comments { attach_comments(&g) }
		sink(&g.doc, user)
	}
	return {}
}

@(require_results)
sample :: proc(d: ^rules.Description, opts := Sample_Options{}, allocator := context.allocator) -> ([]tape.Document, Error) {
	Collect :: struct { list: [dynamic]tape.Document, oom: bool }
	ctx := Collect{list = make([dynamic]tape.Document, 0, min(max(opts.count, 1), 64), allocator)}
	err := sample_each(d, opts, proc(doc: ^tape.Document, user: rawptr) {
		c := (^Collect)(user)
		if c.oom { return }
		owning := doc^
		owning.flags += {.Owns_Src}
		cp, cerr := tape.clone_document(&owning, c.list.allocator)
		if cerr != nil { c.oom = true; return }
		before := len(c.list)
		if _, aerr := append(&c.list, cp); aerr != nil || len(c.list) == before { tape.destroy_document(&cp); c.oom = true }
	}, &ctx, allocator)
	if err.kind != .None || ctx.oom {
		for &t in ctx.list { tape.destroy_document(&t) }
		delete(ctx.list)
		if err.kind == .None { return nil, make_error(.No_Memory, "sample", "out of memory", allocator = allocator) }
		return nil, err
	}
	return ctx.list[:], {}
}

@(private)
format_sample :: proc(name: string, allocator: runtime.Allocator) -> string {
	g := Gen{scratch = allocator, backing = allocator}
	return format_text(&g, name)
}

@(private = "file")
no_sample_error :: proc(g: ^Gen, kind: Error_Kind, allocator: runtime.Allocator) -> Error {
	at := g.culprit if g.culprit != rules.NONE else g.d.root
	steps := make([dynamic]tape.Step, g.scratch)
	seen := make([]bool, len(g.d.nodes), g.scratch)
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
	return false
}

@(private = "file")
through_node :: proc(s: ^Path_Search, node: rules.Node_Index, depth: int, steps: ..tape.Step) -> bool {
	if node == rules.NONE { return false }
	before := len(s.steps)
	append(s.steps, ..steps)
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
	number    = docbuf.strict_number,
	same_text = docbuf.plain_same_text,
	key_hash  = docbuf.plain_key_hash,
}

@(private = "file")
is_xml_sample_schema :: proc "contextless" (d: ^rules.Description, plan: ^check.Plan) -> bool {
	if _, is_xml := d.ext.(rules.Xml_Schema_Ext); is_xml { return true }
	return plan.has_attrs || len(plan.target_ns) > 0
}

@(private)
eval_sample :: proc(g: ^Gen, plan: ^check.Plan, v: rules.Value, single_fail: bool) -> bool {
	mem.dynamic_arena_reset(g.eval)
	sink: check.Sink
	if single_fail { check.sink_init(&sink, g.eval_a) }
	defer if single_fail { check.sink_destroy(&sink) }
	if is_xml_sample_schema(g.d, plan) {
		ok: bool
		g.doc, ok = value_to_xml_tape(g, v, &g.tokens, g.eval_a)
		if !ok { return false }
		res := check.check_document(&g.doc, plan, {}, &sink if single_fail else nil, g.eval_a)
		valid := res.valid
		check.result_destroy(&res)
		return (!valid && len(sink.entries) == 1) if single_fail else valid
	}
	res := check.check_value(v, plan, {}, &sink if single_fail else nil, g.eval_a)
	valid := res.valid
	check.result_destroy(&res)
	passed := (!valid && len(sink.entries) == 1) if single_fail else valid
	if !passed { return false }
	ok: bool
	g.doc, ok = value_to_tape(v, &g.tokens, g.eval_a)
	return ok
}

@(private = "file")
sample_val_cmp :: proc "contextless" (a, b: rules.Value) -> (cmp: int, ok: bool) {
	if an, aok := a.(rules.Number_Text); aok {
		if bn, bok := b.(rules.Number_Text); bok {
			return rules.decimal_compare(rules.decimal_of(an.text), rules.decimal_of(bn.text)), true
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
repair_sql_row :: proc(mems: []rules.Member_Value, checks: []rules.Sql_Check) {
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
			cmp, ok := sample_val_cmp(mems[li].value, mems[ri].value)
			if !ok { continue }
			switch chk.op {
			case .Eq:
				if cmp != 0 {
					mems[ri].value = mems[li].value
					changed = true
				}
			case .Lt, .Lte:
				if cmp > 0 {
					mems[li].value, mems[ri].value = mems[ri].value, mems[li].value
					changed = true
				}
			case .Gt, .Gte:
				if cmp < 0 {
					mems[li].value, mems[ri].value = mems[ri].value, mems[li].value
					changed = true
				}
			case .Neq:
			}
		}
		if !changed { break }
	}
}

@(private = "file")
repair_sql_checks :: proc(v: rules.Value, checks: []rules.Sql_Check) {
	if mems, is_obj := v.([]rules.Member_Value); is_obj {
		repair_sql_row(mems, checks)
	} else if arr, is_arr := v.([]rules.Value); is_arr {
		for el in arr {
			if el_mems, is_obj2 := el.([]rules.Member_Value); is_obj2 {
				repair_sql_row(el_mems, checks)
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
		g.extra, g.room, g.culprit = attempt / 4, opts.size if opts.size > 0 else 1 << 16, rules.NONE
		v, drawn := draw_value(g, {{node = g.d.root}}, depth)
		if !drawn { continue }
		if opts.invalid {
			if break_value(g, plan, v) { return true }
		} else {
			if len(sql_checks) > 0 {
				repair_sql_checks(v, sql_checks)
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
flatten_parts :: proc(g: ^Gen, out: ^[dynamic]Part, seen: ^map[rules.Node_Index]struct{}, node: rules.Node_Index, hops: int) -> bool {
	if node == rules.NONE { return true }
	if len(out^) >= FLATTEN_DEDUP_FROM {
		if seen.allocator.procedure == nil {
			seen^ = make(map[rules.Node_Index]struct{}, 64, g.scratch)
			for prev in out^ {
				if prev.node != rules.NONE { seen^[prev.node] = {} }
			}
		}
		if node in seen^ { return true }
		seen^[node] = {}
	}
	if hops > 128 { return false }
	append(out, Part{node = node})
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
draw_value :: proc(g: ^Gen, given: []Part, depth: int) -> (v: rules.Value, ok: bool) {
	defer if !ok && g.culprit == rules.NONE {
		for p in given { if p.node != rules.NONE { g.culprit = p.node } }
	}
	if depth < -6 || !spend(g, 1) { return }
	all: []Part
	single_rule: [1]^rules.Rules
	list: []^rules.Rules
	if len(given) == 1 && given[0].node != rules.NONE {
		n := &g.d.nodes[given[0].node]
		if n.ref == nil && n.dynamic_ref == nil && len(n.all_of) == 0 && len(n.any_of) == 0 && len(n.one_of) == 0 && n.cond.test == nil {
			all = given
			single_rule[0] = &n.rules
			list = single_rule[:]
		}
	}
	if all == nil {
		all_dyn := make([dynamic]Part, g.scratch)
		seen: map[rules.Node_Index]struct{}
		for p in given {
			if !flatten_parts(g, &all_dyn, &seen, p.node, 0) { return }
		}
		all = all_dyn[:]
	}
	for p in all {
		if p.node == rules.NONE { continue }
		n := &g.d.nodes[p.node]
		if c, has := n.const_of.?; has { return c, true }
		if n.has_enum {
			if len(n.enum_of) == 0 { return }
			return n.enum_of[below(g, len(n.enum_of))], true
		}
	}
	allowed := rules.EVERY_KIND - {.Bytes}
	if depth <= 0 { allowed -= {.Array, .Object} }
	for p in all {
		if p.node == rules.NONE { continue }
		k := g.d.nodes[p.node].kinds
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
				if p.node != rules.NONE {
					inline_rules[rn] = &g.d.nodes[p.node].rules
					rn += 1
				}
			}
			list = inline_rules[:rn]
		} else {
			list_dyn := make([dynamic]^rules.Rules, 0, len(all), g.scratch)
			for p in all {
				if p.node != rules.NONE { append(&list_dyn, &g.d.nodes[p.node].rules) }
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
draw_array :: proc(g: ^Gen, list: []^rules.Rules, parts: []Part, depth: int) -> (v: rules.Value, ok: bool) {
	lo, hi, unique := u64(0), max(u64), false
	for r in list { lo, hi, unique = max(lo, r.min_items), min(hi, r.max_items.? or_else max(u64)), unique || r.unique }
	blocks := make([dynamic]^rules.Array, g.scratch)
	rem_need := make([dynamic]u64, g.scratch)
	max_need, max_prefix := u64(0), 0
	for p in parts {
		if p.node == rules.NONE || g.d.nodes[p.node].array < 0 { continue }
		a := &g.d.arrays[g.d.nodes[p.node].array]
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
	for i := 0; ; i += 1 {
		still_need := false
		for rn in rem_need { if rn > 0 { still_need = true; break } }
		if (u64(i) >= target && !still_need) || u64(i) >= hi || u64(i) >= u64(max(g.room, 0)) { break }
		base_at := make([dynamic]Part, g.scratch)
		for a in blocks {
			if i < len(a.prefix) { append(&base_at, Part{node = a.prefix[i]}) } else if a.items != rules.NONE { append(&base_at, Part{node = a.items}) }
		}
		with_contains := make([dynamic]Part, g.scratch)
		append(&with_contains, ..base_at[:])
		used_contains := make([]bool, len(blocks), g.scratch)
		tried_contains := false
		for a, bi in blocks {
			if c, has := a.contains.?; has && rem_need[bi] > 0 && (i >= max_prefix || u64(i) + rem_need[bi] >= hi) {
				append(&with_contains, Part{node = c})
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
	mem.dynamic_arena_reset(g.eval)
	for x in items {
		if eq, err := rules.value_equal(x, e, .Last, g.eval_a); err == nil && eq { return true }
	}
	return false
}

@(private = "file")
Obj_Entry :: struct {
	name:     string,
	parts:    [dynamic]Part,
	required: bool,
}

@(private = "file")
add_block_members :: proc(g: ^Gen, entries: ^[dynamic]Obj_Entry, b: ^rules.Object) {
	for &m in b.members {
		e := obj_entry(g, entries, m.name)
		if e == nil { return }
		e.required ||= m.required
		if !m.only_required { append(&e.parts, Part{node = m.node}) }
	}
}

@(private = "file")
draw_object :: proc(g: ^Gen, parts: []Part, list: []^rules.Rules, depth: int) -> (v: rules.Value, ok: bool) {
	blocks := make([dynamic]^rules.Object, g.scratch)
	entries := make([dynamic]Obj_Entry, g.scratch)
	for p in parts {
		if p.node != rules.NONE && g.d.nodes[p.node].object >= 0 { append(&blocks, &g.d.objects[g.d.nodes[p.node].object]) }
	}
	for b in blocks { add_block_members(g, &entries, b) }
	for &e in entries {
		for b in blocks {
			if !block_listed(b, e.name) && b.additional != rules.NONE { append(&e.parts, Part{node = b.additional}) }
		}
	}
	seen_deps := make(map[rules.Node_Index]bool, g.scratch)
	for _ in 0 ..< 4 {
		for b_i := 0; b_i < len(blocks); b_i += 1 {
			b := blocks[b_i]
			for dep in b.dependents {
				if !entry_present(entries[:], dep.name, depth) { continue }
				for name in dep.required { if e := obj_entry(g, &entries, name, b); e != nil { e.required = true } }
				if dn, has_dn := dep.node.?; has_dn && !seen_deps[dn] {
					seen_deps[dn] = true
					dep_parts := make([dynamic]Part, g.scratch)
					dep_seen: map[rules.Node_Index]struct{}
					if flatten_parts(g, &dep_parts, &dep_seen, dn, 0) {
						for dp in dep_parts {
							if dp.node == rules.NONE { continue }
							if !takes(g.d.nodes[dp.node].kinds, .Object) { g.culprit = dp.node; return }
							if g.d.nodes[dp.node].object >= 0 {
								db := &g.d.objects[g.d.nodes[dp.node].object]
								append(&blocks, db)
								add_block_members(g, &entries, db)
							}
						}
					}
				}
			}
		}
	}
	least, most := 0, max(int)
	for r in list {
		least = max(least, int(r.min_members))
		most = min(most, int(r.max_members.? or_else u64(max(int))))
	}
	wanted := make([dynamic]Obj_Entry, g.scratch)
	for &e, idx in entries {
		if e.required || (depth > 0 && below(g, 2) == 0) || len(wanted) + (len(entries) - idx - 1) < least { append(&wanted, e) }
	}
	more := 0
	for b in blocks {
		for p in b.patterns {
			if (len(wanted) < least || below(g, 2) == 0) && depth > 0 {
				if name, rerr := regex.sample(p.expression, &g.state, g.extra, 0, g.scratch, g.backing); rerr.kind == .None && !entry_named(wanted[:], name) {
					e := Obj_Entry{name = name, parts = make([dynamic]Part, g.scratch)}
					append(&e.parts, Part{node = p.node})
					append(&wanted, e)
				}
			}
		}
		if len(b.members) == 0 && b.additional != rules.NONE && len(wanted) == 0 && depth > 0 { more = 1 + below(g, 2) }
	}
	if least > max(g.room, 0) { return }
	for len(wanted) < least + more && len(wanted) < most {
		name, found_fresh := "", false
		for retry in 0 ..< 8 {
			if cand := draw_key_text(g, blocks[:], len(wanted) + retry); !entry_named(wanted[:], cand) {
				name, found_fresh = cand, true
				break
			}
		}
		if !found_fresh { break }
		e := Obj_Entry{name = name, parts = make([dynamic]Part, g.scratch)}
		for b in blocks { if b.additional != rules.NONE { append(&e.parts, Part{node = b.additional}) } }
		for p in parts {
			if p.node != rules.NONE { if u, has := g.d.nodes[p.node].unevaluated_properties.?; has { append(&e.parts, Part{node = u}) } }
		}
		append(&wanted, e)
	}
	_, is_xml := g.d.ext.(rules.Xml_Schema_Ext)
	out := make([dynamic]rules.Member_Value, g.scratch)
	for e in wanted {
		if len(out) >= most { break }
		x, got := draw_value(g, e.parts[:], depth - 1)
		if !got { if e.required { return }; continue }
		if is_xml && !e.required {
			if arr, is_arr := x.([]rules.Value); is_arr && len(arr) == 0 { continue }
		}
		append(&out, rules.Member_Value{key = e.name, value = x})
	}
	if len(out) < least { return }
	return out[:], true
}

@(private = "file")
obj_entry :: proc(g: ^Gen, entries: ^[dynamic]Obj_Entry, name: string, block: ^rules.Object = nil) -> ^Obj_Entry {
	for &e in entries { if e.name == name { return &e } }
	e := Obj_Entry{name = name, parts = make([dynamic]Part, g.scratch)}
	if block != nil && block.additional != rules.NONE { append(&e.parts, Part{node = block.additional}) }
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
draw_key_text :: proc(g: ^Gen, blocks: []^rules.Object, i: int) -> string {
	at := make([dynamic]Part, g.scratch)
	for b in blocks { if b.keys != rules.NONE { append(&at, Part{node = b.keys}) } }
	if len(at) > 0 {
		if k, ok := draw_value(g, at[:], 0); ok {
			if name, is_text := k.(string); is_text { return name }
		}
	}
	return fmt.aprintf("k%d", i + 1, allocator = g.scratch)
}
