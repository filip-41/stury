// Seeded deterministic sample documents of a `rules.Description`, each verified against `check.check_document`.
// Zero `core:mem/virtual`, zero `context.temp_allocator`, explicit depth bound.
package schema

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "stury:lib/base/kernel"
import "stury:lib/base/regex"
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

@(private = "file")
Part :: struct {
	node: rules.Node_Index,
}

@(private = "file")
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
	// The last sample `eval_sample` accepted, built on the eval arena, which holds it until the next evaluation.
	tokens:     write.Token_Tape,
	doc:        tape.Document,
}

@(private = "file")
rng_next :: proc "contextless" (state: ^u64) -> u64 {
	state^ += 0x9e3779b97f4a7c15
	z := state^
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

@(private = "file")
below :: proc "contextless" (g: ^Gen, n: int) -> int {
	return int(rng_next(&g.state) % u64(max(n, 1)))
}

@(require_results)
sample_each :: proc(d: ^rules.Description, opts: Sample_Options, sink: Sample_Sink, user: rawptr, allocator := context.allocator) -> Error {
	if d == nil || d.root < 0 || int(d.root) >= len(d.nodes) {
		return make_error(.Bad_Option, "description", "empty description", allocator = allocator)
	}
	asserted := asserting(d, opts.format_assert, allocator)
	defer asserting_destroy(&asserted, opts.format_assert, allocator)
	plan, cerr := check.compile(&asserted, allocator)
	if cerr.kind != .None { return compile_failure(cerr) }
	defer check.plan_destroy(&plan)

	arena, eval_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	mem.dynamic_arena_init(&eval_arena, allocator, allocator)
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
	ctx := Collect{list = make([dynamic]tape.Document, allocator)}
	err := sample_each(d, opts, proc(doc: ^tape.Document, user: rawptr) {
		c := (^Collect)(user)
		if c.oom { return }
		owning := doc^
		owning.flags += {.Owns_Src}
		cp, cerr := tape.clone_document(&owning, c.list.allocator)
		if cerr != nil { c.oom = true; return }
		if _, aerr := append(&c.list, cp); aerr != nil { tape.destroy_document(&cp); c.oom = true }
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

@(private = "file")
eval_sample :: proc(g: ^Gen, plan: ^check.Plan, v: rules.Value, single_fail: bool) -> bool {
	if g.eval != nil { mem.dynamic_arena_reset(g.eval) }
	a := g.eval_a if g.eval != nil else g.backing
	sink: check.Sink
	if single_fail { check.sink_init(&sink, a) }
	defer if single_fail { check.sink_destroy(&sink) }
	res := check.check_value(v, plan, {}, &sink if single_fail else nil, a)
	valid := res.valid
	check.result_destroy(&res)
	passed := (!valid && len(sink.entries) == 1) if single_fail else valid
	if !passed { return false }
	ok: bool
	g.doc, ok = value_to_tape(v, &g.tokens, a)
	return ok
}

@(private = "file")
draw_verified :: proc(g: ^Gen, plan: ^check.Plan, opts: Sample_Options) -> bool {
	depth := min(opts.depth if opts.depth > 0 else 4, 32)
	tries := opts.tries if opts.tries > 0 else 64
	for attempt in 0 ..< tries {
		g.extra, g.room, g.culprit = attempt / 4, opts.size if opts.size > 0 else 1 << 16, rules.NONE
		v, drawn := draw_value(g, {{node = g.d.root}}, depth)
		if !drawn { continue }
		if opts.invalid {
			if break_value(g, plan, v) { return true }
		} else if eval_sample(g, plan, v, false) {
			return true
		}
	}
	return opts.invalid && break_value(g, plan, rules.Null{})
}

@(private = "file")
spend :: proc(g: ^Gen, n: int) -> bool { g.room -= n; return g.room >= 0 }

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

@(private = "file")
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
	candidates: [rules.Kind]bool
	count := 0
	for k in rules.Kind {
		candidates[k] = k != .Bytes && (depth > 0 || (k != .Array && k != .Object))
		for p in all { candidates[k] &&= p.node == rules.NONE || takes(g.d.nodes[p.node].kinds, k) }
		count += int(candidates[k])
	}
	if count == 0 { return }
	at, kind := below(g, count), rules.Kind.Null
	for k in rules.Kind {
		if candidates[k] {
			if at == 0 { kind = k; break }
			at -= 1
		}
	}
	if list == nil {
		if len(all) == 1 && all[0].node != rules.NONE {
			single_rule[0] = &g.d.nodes[all[0].node].rules
			list = single_rule[:]
		} else {
			list_dyn := make([dynamic]^rules.Rules, 0, len(all), g.scratch)
			for p in all {
				if p.node != rules.NONE { append(&list_dyn, &g.d.nodes[p.node].rules) }
			}
			list = list_dyn[:]
		}
	}
	switch kind {
	case .Null:            return rules.Null{}, true
	case .Bool:            return below(g, 2) == 0, true
	case .Integer, .Number: return draw_number(g, list, kind == .Integer)
	case .String:          return draw_string(g, list)
	case .Bytes:           return rules.Bytes(nil), false
	case .Array:           return draw_array(g, list, all, depth)
	case .Object:          return draw_object(g, all, list, depth)
	}
	return
}

@(private = "file")
parse_step_decimal :: proc(text: string, scratch: runtime.Allocator) -> (u128, int, bool) {
	d := rules.decimal_of(text)
	if d.head == "" || d.neg || d.wide != "" { return 0, 0, false }
	digits := strings.concatenate({d.head, d.tail}, scratch)
	if len(digits) == 0 || len(digits) > 36 { return 0, 0, false }
	m := u128(0)
	for c in transmute([]u8)digits {
		if c < '0' || c > '9' { return 0, 0, false }
		m = m * 10 + u128(c - '0')
	}
	if m == 0 { return 0, 0, false }
	e := int(clamp(d.point - i128(len(digits)), -100_000, 100_000))
	for m % 10 == 0 { m /= 10; e += 1 }
	return m, e, true
}

@(private = "file")
combine_steps :: proc "contextless" (m1: u128, e1: int, m2: u128, e2: int) -> (u128, int, bool) {
	e := min(e1, e2)
	a, b, d1, d2 := m1, m2, e1 - e, e2 - e
	if d1 > 36 || d2 > 36 { return 0, 0, false }
	for _ in 0 ..< d1 { if a > max(u128) / 10 { return 0, 0, false }; a *= 10 }
	for _ in 0 ..< d2 { if b > max(u128) / 10 { return 0, 0, false }; b *= 10 }
	gx, gy := a, b
	for gy != 0 { gx, gy = gy, gx % gy }
	q := a / gx
	if b > max(u128) / q { return 0, 0, false }
	m := q * b
	for m % 10 == 0 { m /= 10; e += 1 }
	return m, e, true
}

@(private = "file")
draw_number :: proc(g: ^Gen, list: []^rules.Rules, whole: bool) -> (v: rules.Value, ok: bool) {
	lo_txt, hi_txt := "", ""
	low_open, high_open, has_step := false, false, false
	step_m, step_e := u128(1), 0
	for r in list {
		if r.minimum != "" {
			if !rules.valid_decimal_text(r.minimum) { return }
			if lo_txt == "" {
				lo_txt, low_open = r.minimum, r.exclusive_minimum
			} else if cmp := rules.decimal_compare(rules.decimal_of(r.minimum), rules.decimal_of(lo_txt)); cmp > 0 || (cmp == 0 && r.exclusive_minimum) {
				lo_txt, low_open = r.minimum, r.exclusive_minimum
			}
		}
		if r.maximum != "" {
			if !rules.valid_decimal_text(r.maximum) { return }
			if hi_txt == "" {
				hi_txt, high_open = r.maximum, r.exclusive_maximum
			} else if cmp := rules.decimal_compare(rules.decimal_of(r.maximum), rules.decimal_of(hi_txt)); cmp < 0 || (cmp == 0 && r.exclusive_maximum) {
				hi_txt, high_open = r.maximum, r.exclusive_maximum
			}
		}
		if r.multiple_of != "" && !finer_than_doubles(r.multiple_of) {
			sm, se := parse_step_decimal(r.multiple_of, g.scratch) or_return
			if !has_step { step_m, step_e, has_step = sm, se, true } else { step_m, step_e = combine_steps(step_m, step_e, sm, se) or_return }
		}
	}
	if lo_txt != "" && hi_txt != "" {
		cmp := rules.decimal_compare(rules.decimal_of(lo_txt), rules.decimal_of(hi_txt))
		if cmp > 0 || (cmp == 0 && (low_open || high_open)) { return }
	}
	lo, hi := math.inf_f64(-1), math.inf_f64(1)
	if lo_txt != "" {
		parsed_lo, pok := strconv.parse_f64(lo_txt)
		if !pok || math.is_nan(parsed_lo) || math.is_inf(parsed_lo, 0) { return }
		lo = parsed_lo
	}
	if hi_txt != "" {
		parsed_hi, pok := strconv.parse_f64(hi_txt)
		if !pok || math.is_nan(parsed_hi) || math.is_inf(parsed_hi, 0) { return }
		hi = parsed_hi
	}
	if math.is_inf(lo, 0) && math.is_inf(hi, 0) { lo, hi = -100, 1000 } else if math.is_inf(lo, 0) { lo = hi - 1000 } else if math.is_inf(hi, 0) { hi = lo + 1000 }
	if lo > hi { return }
	if whole {
		if !has_step { step_m, step_e, has_step = 1, 0, true } else { step_m, step_e = combine_steps(step_m, step_e, 1, 0) or_return }
	}
	if has_step { return draw_stepped(g, step_m, step_e, lo, hi, lo_txt, hi_txt, low_open, high_open) }
	x := lo + (hi - lo) * (0.1 + 0.8 * f64(below(g, 1000)) / 1000)
	val := math.round(x * 100) / 100 if hi - lo >= 1 else x
	if math.is_nan(val) || math.is_inf(val, 0) { return }
	buf: [64]u8 = ---
	s := strconv.write_float(buf[:], val, 'g', -1, 64, {})
	if !decimal_in_bounds(s, lo_txt, hi_txt, low_open, high_open) {
		s = strconv.write_float(buf[:], lo + (hi - lo) * 0.5, 'g', -1, 64, {})
		if !decimal_in_bounds(s, lo_txt, hi_txt, low_open, high_open) { return }
	}
	return rules.Number_Text{text = strings.clone(s, g.scratch)}, true
}

@(private = "file")
decimal_in_bounds :: proc "contextless" (text, lo_txt, hi_txt: string, low_open, high_open: bool) -> bool {
	if !rules.valid_decimal_text(text) { return false }
	d := rules.decimal_of(text)
	if lo_txt != "" {
		if c := rules.decimal_compare(d, rules.decimal_of(lo_txt)); c < 0 || (c == 0 && low_open) { return false }
	}
	if hi_txt != "" {
		if c := rules.decimal_compare(d, rules.decimal_of(hi_txt)); c > 0 || (c == 0 && high_open) { return false }
	}
	return true
}

@(private = "file")
finer_than_doubles :: proc "contextless" (step: string) -> bool {
	d := rules.decimal_of(step)
	return d.head == "1" && d.tail == "" && (d.wide_neg if d.wide != "" else d.point <= -339)
}

@(private = "file")
draw_stepped :: proc(g: ^Gen, mantissa: u128, exp: int, lo, hi: f64, lo_txt, hi_txt: string, low_open, high_open: bool) -> (v: rules.Value, ok: bool) {
	if mantissa == 0 || mantissa > u128(max(i128)) / 2 { return }
	unit := f64(mantissa) * math.pow(10, f64(exp))
	if unit <= 0 || math.is_nan(unit) || math.is_inf(unit, 0) { return }
	first, last := math.ceil(lo / unit), math.floor(hi / unit)
	if math.is_nan(first) || math.is_inf(first, 0) || math.is_nan(last) || math.is_inf(last, 0) { return }
	LIMIT :: 1e18
	first, last = max(first, -LIMIT), min(last, LIMIT)
	if first > last { return }
	max_k := i128(max(i128)) / i128(mantissa)
	k_first, k_last := max(i128(first), -max_k), min(i128(last), max_k)
	if k_first > k_last { return }
	format_k :: proc(k: i128, mantissa: u128, exp: int, scratch: runtime.Allocator) -> string {
		b := strings.builder_make(scratch)
		rules.write_decimal(&b, rules.decimal_of(fmt.aprintf("%de%d", k * i128(mantissa), exp, allocator = scratch)))
		return strings.to_string(b)
	}
	if lo_txt != "" {
		lo_dec := rules.decimal_of(lo_txt)
		for _ in 0 ..< 4 {
			if k_first > k_last { return }
			if c := rules.decimal_compare(rules.decimal_of(format_k(k_first, mantissa, exp, g.scratch)), lo_dec); c > 0 || (c == 0 && !low_open) { break }
			k_first += 1
		}
	}
	if hi_txt != "" {
		hi_dec := rules.decimal_of(hi_txt)
		for _ in 0 ..< 4 {
			if k_first > k_last { return }
			if c := rules.decimal_compare(rules.decimal_of(format_k(k_last, mantissa, exp, g.scratch)), hi_dec); c < 0 || (c == 0 && !high_open) { break }
			k_last -= 1
		}
	}
	if k_first > k_last { return }
	cand := format_k(k_first + i128(below(g, int(min(k_last - k_first, 1_000_000)) + 1)), mantissa, exp, g.scratch)
	if !decimal_in_bounds(cand, lo_txt, hi_txt, low_open, high_open) { return }
	return rules.Number_Text{text = cand}, true
}

@(private = "file")
sample_pattern_regex :: proc(g: ^Gen, pattern: string) -> ^regex.Regex {
	if !g.re_init {
		mem.dynamic_arena_init(&g.re_arena, g.backing, g.backing)
		re_a := mem.dynamic_arena_allocator(&g.re_arena)
		g.patterns = make(rules.Programs, 8, re_a)
		sc, serr := regex.scratch_make(g.backing)
		if serr.kind != .None {
			mem.dynamic_arena_destroy(&g.re_arena)
			return nil
		}
		g.re_scratch = sc
		g.re_init = true
	}
	re, rerr := rules.program_of(&g.patterns, pattern, mem.dynamic_arena_allocator(&g.re_arena), g.backing, automaton = false)
	if rerr.kind != .None { return nil }
	return re
}

@(private = "file")
draw_string :: proc(g: ^Gen, list: []^rules.Rules) -> (v: rules.Value, ok: bool) {
	lo, hi, pattern, format := u64(0), max(u64), "", ""
	for r in list {
		lo, hi = max(lo, r.min_length), min(hi, r.max_length.? or_else max(u64))
		if pattern == "" { pattern = r.pattern }
		if format == "" { format = r.format }
	}
	if lo > hi || lo > u64(max(g.room, 0)) { return }
	re := sample_pattern_regex(g, pattern) if pattern != "" else nil
	max_tries := 16 if pattern != "" else 1
	for tries in 0 ..< max_tries {
		s := ""
		if pattern != "" {
			sampled, rerr := regex.sample(pattern, &g.state, g.extra + tries, int(lo), g.scratch, g.backing)
			if rerr.kind != .None { return }
			s = sampled
			if re != nil {
				hit, serr := regex.search(re, s, 0, nil, &g.re_scratch, 10_000)
				if serr.kind != .None || !hit { continue }
			}
		} else {
			if format != "" { s = format_text(g, format) }
			if s == "" { s = rand_letters(g, max(int(lo), 1 if hi > 0 else 0) + below(g, 1 + int(min(hi - lo, u64(4 + g.extra))))) }
		}
		if n := u64(kernel.count_chars(transmute([]u8)s)); n >= lo && n <= hi && spend(g, int(n)) { return s, true }
		if pattern == "" { return }
	}
	return
}

@(private = "file")
rand_letters :: proc(g: ^Gen, n: int) -> string {
	b := make([]u8, n, g.scratch)
	for &c in b { c = u8('a' + below(g, 26)) }
	return string(b)
}

@(private = "file")
format_text :: proc(g: ^Gen, name: string) -> string {
	switch name {
	case "date-time":             return fmt.aprintf("20%02d-%02d-%02dT%02d:%02d:%02dZ", below(g, 100), 1 + below(g, 12), 1 + below(g, 28), below(g, 24), below(g, 60), below(g, 60), allocator = g.scratch)
	case "date":                  return fmt.aprintf("20%02d-%02d-%02d", below(g, 100), 1 + below(g, 12), 1 + below(g, 28), allocator = g.scratch)
	case "time":                  return fmt.aprintf("%02d:%02d:%02dZ", below(g, 24), below(g, 60), below(g, 60), allocator = g.scratch)
	case "email", "idn-email":    return fmt.aprintf("%s@%s.com", rand_letters(g, 5), rand_letters(g, 5), allocator = g.scratch)
	case "hostname", "idn-hostname": return fmt.aprintf("%s.example.com", rand_letters(g, 5), allocator = g.scratch)
	case "ipv4":                  return fmt.aprintf("%d.%d.%d.%d", below(g, 256), below(g, 256), below(g, 256), below(g, 256), allocator = g.scratch)
	case "ipv6":                  return fmt.aprintf("2001:db8::%x:%x", below(g, 65536), below(g, 65536), allocator = g.scratch)
	case "uri", "iri":            return fmt.aprintf("https://%s.example.com/%s", rand_letters(g, 5), rand_letters(g, 4), allocator = g.scratch)
	case "uuid":                  return fmt.aprintf("%08x-%04x-4%03x-8%03x-%012x", rng_next(&g.state) & 0xffffffff, rng_next(&g.state) & 0xffff, rng_next(&g.state) & 0xfff, rng_next(&g.state) & 0xfff, rng_next(&g.state) & 0xffffffffffff, allocator = g.scratch)
	case "json-pointer":          return fmt.aprintf("/%s/%d", rand_letters(g, 4), below(g, 10), allocator = g.scratch)
	case "relative-json-pointer": return fmt.aprintf("%d/%s", below(g, 10), rand_letters(g, 4), allocator = g.scratch)
	case "duration":              return fmt.aprintf("P%dDT%dH", below(g, 30), below(g, 24), allocator = g.scratch)
	case "uri-reference", "iri-reference": return fmt.aprintf("/%s/%s", rand_letters(g, 4), rand_letters(g, 4), allocator = g.scratch)
	case "uri-template":          return strings.concatenate({"https://example.com/", rand_letters(g, 4), "/{", rand_letters(g, 3), "}"}, g.scratch)
	case "regex":                 return fmt.aprintf("^%s[0-9]+$", rand_letters(g, 3), allocator = g.scratch)
	}
	return ""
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
	if g.eval != nil { mem.dynamic_arena_reset(g.eval) }
	a := g.eval_a if g.eval != nil else g.backing
	for x in items {
		if eq, err := rules.value_equal(x, e, .Last, a); err == nil && eq { return true }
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
	out := make([dynamic]rules.Member_Value, g.scratch)
	for e in wanted {
		if len(out) >= most { break }
		x, got := draw_value(g, e.parts[:], depth - 1)
		if !got { if e.required { return }; continue }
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

@(private = "file")
break_value :: proc(g: ^Gen, plan: ^check.Plan, root: rules.Value) -> bool {
	v, cerr := rules.clone_value(root, g.scratch, g.scratch, copy_strings = false)
	if cerr != nil { return false }
	at := &v
	for {
		#partial switch &x in at^ {
		case []rules.Value:        if len(x) > 0 && below(g, 3) != 0 { at = &x[below(g, len(x))]; continue }
		case []rules.Member_Value: if len(x) > 0 && below(g, 3) != 0 { at = &x[below(g, len(x))].value; continue }
		}
		break
	}
	mutants := make([dynamic]rules.Value, g.scratch)
	append(&mutants, rules.Null{}, bool(true), rules.Number_Text{"-1e30"}, rules.Number_Text{"0.5"}, rules.Number_Text{"1e30"},
		string(""), strings.repeat("x", 300, g.scratch), rules.Value(([]rules.Value)(nil)), rules.Value(([]rules.Member_Value)(nil)))
	#partial switch x in at^ {
	case []rules.Value:
		if len(x) > 0 {
			append(&mutants, x[:len(x) - 1])
			if dup, err := make([]rules.Value, len(x) + 1, g.scratch); err == nil {
				copy(dup, x); dup[len(x)] = x[0]
				append(&mutants, dup)
			}
		}
		if ext, err := make([]rules.Value, len(x) + 1, g.scratch); err == nil {
			copy(ext, x); ext[len(x)] = rules.Null{}
			append(&mutants, ext)
		}
	case []rules.Member_Value:
		for _, i in x {
			if wo, err := make([]rules.Member_Value, len(x) - 1, g.scratch); err == nil {
				copy(wo[:i], x[:i]); copy(wo[i:], x[i + 1:])
				append(&mutants, wo)
			}
		}
		if ext, err := make([]rules.Member_Value, len(x) + 1, g.scratch); err == nil {
			copy(ext, x); ext[len(x)] = {key = "stray", value = rules.Null{}}
			append(&mutants, ext)
		}
	case string:
		append(&mutants, strings.concatenate({x, x, "x"}, g.scratch))
	}
	for len(mutants) > 0 {
		idx := below(g, len(mutants))
		old := at^
		at^ = mutants[idx]
		unordered_remove(&mutants, idx)
		if eval_sample(g, plan, v, true) { return true }
		at^ = old
	}
	return false
}

@(private = "file")
node_description :: proc(d: ^rules.Description, at: rules.Node_Index, hops := 0) -> string {
	if at == rules.NONE || int(at) >= len(d.nodes) || hops > 16 { return "" }
	n := &d.nodes[at]
	if n.description != "" { return n.description }
	if r, ok := n.ref.?; ok {
		if s := node_description(d, r, hops + 1); s != "" { return s }
	}
	for a in n.all_of {
		if s := node_description(d, a, hops + 1); s != "" { return s }
	}
	return ""
}

@(private = "file")
member_schema :: proc(d: ^rules.Description, at: rules.Node_Index, key: string, hops := 0) -> rules.Node_Index {
	if at == rules.NONE || int(at) >= len(d.nodes) || hops > 16 { return rules.NONE }
	n := &d.nodes[at]
	if n.object >= 0 {
		o := &d.objects[n.object]
		for m in o.members {
			if m.name == key && !m.only_required && m.node != rules.NONE { return m.node }
		}
		if o.additional != rules.NONE { return o.additional }
	}
	if r, ok := n.ref.?; ok {
		if m := member_schema(d, r, key, hops + 1); m != rules.NONE { return m }
	}
	for a in n.all_of {
		if m := member_schema(d, a, key, hops + 1); m != rules.NONE { return m }
	}
	return rules.NONE
}

@(private = "file")
item_schema :: proc(d: ^rules.Description, at: rules.Node_Index, idx: int, hops := 0) -> rules.Node_Index {
	if at == rules.NONE || int(at) >= len(d.nodes) || hops > 16 { return rules.NONE }
	n := &d.nodes[at]
	if n.array >= 0 {
		a := &d.arrays[n.array]
		if idx < len(a.prefix) && a.prefix[idx] != rules.NONE { return a.prefix[idx] }
		if a.items != rules.NONE { return a.items }
	}
	if r, ok := n.ref.?; ok {
		if m := item_schema(d, r, idx, hops + 1); m != rules.NONE { return m }
	}
	for a in n.all_of {
		if m := item_schema(d, a, idx, hops + 1); m != rules.NONE { return m }
	}
	return rules.NONE
}

@(private = "file")
emit_comment_lines :: proc(tt: ^write.Token_Tape, desc: string, scratch: runtime.Allocator) -> bool {
	rest := desc
	for line in strings.split_lines_iterator(&rest) {
		text := strings.concatenate({" ", line}, scratch) if len(line) > 0 else ""
		if write.token_tape_fact(tt, .Comment, text) != nil { return false }
	}
	return true
}

@(private = "file")
emit_commented_node :: proc(d: ^rules.Description, doc: ^tape.Document, at: tape.Node_Index, snode: rules.Node_Index, tt: ^write.Token_Tape, is_member_val: bool, scratch: runtime.Allocator) -> bool {
	if !is_member_val {
		if desc := node_description(d, snode); desc != "" {
			if !emit_comment_lines(tt, desc, scratch) { return false }
		}
	}
	t := doc.nodes[at]
	#partial switch t.kind {
	case .Object:
		if write.token_tape_take(tt, .Object, "") != nil { return false }
		end := at + tape.Node_Index(t.n)
		for k := at + 1; k < end; {
			kt := doc.nodes[k]
			kstr := string(doc.src[kt.lo:][:kt.n])
			v := k + 1
			ms := member_schema(d, snode, kstr)
			fact_lo := len(tt.facts)
			if desc := node_description(d, ms); desc != "" {
				if !emit_comment_lines(tt, desc, scratch) { return false }
			}
			if write.token_tape_take(tt, .Key, kstr) != nil { return false }
			val_node := tape.Node_Index(len(tt.nodes))
			for fi in fact_lo ..< len(tt.facts) {
				tt.facts[fi].node = val_node
			}
			if !emit_commented_node(d, doc, v, ms, tt, true, scratch) { return false }
			vt := doc.nodes[v]
			k = v + (tape.Node_Index(vt.n) if vt.kind >= .Array else 1)
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case .Array:
		if write.token_tape_take(tt, .Array, "") != nil { return false }
		end := at + tape.Node_Index(t.n)
		idx := 0
		for e := at + 1; e < end; {
			if !emit_commented_node(d, doc, e, item_schema(d, snode, idx), tt, false, scratch) { return false }
			et := doc.nodes[e]
			e += tape.Node_Index(et.n) if et.kind >= .Array else 1
			idx += 1
		}
		return write.token_tape_take(tt, .Close, "") == nil
	case:
		return write.tokens_of(doc, at, tt, write.token_tape_take, scratch) == nil
	}
}

@(private = "file")
attach_comments :: proc(g: ^Gen) {
	has_desc := false
	for n in g.d.nodes {
		if n.description != "" { has_desc = true; break }
	}
	if !has_desc { return }
	a := g.eval_a if g.eval != nil else g.backing
	tt: write.Token_Tape
	if write.token_tape_start(&tt, false, 0, a) != nil { return }
	if !emit_commented_node(g.d, &g.doc, tape.ROOT, g.d.root, &tt, false, g.scratch) {
		write.token_tape_drop(&tt)
		return
	}
	if doc, err := write.token_tape_document(&tt); err == nil {
		g.tokens = tt
		g.doc = doc
	} else {
		write.token_tape_drop(&tt)
	}
}
