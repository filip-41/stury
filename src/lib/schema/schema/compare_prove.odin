// The inclusion prover: `included` is true only with a proof that every value the `from` conjunction takes, the `to`
// conjunction takes. False is never a proof of the opposite: `why` names the keyword it could not prove, and `foci`
// the places the witness search starts from.
package schema

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/regex"
import base_sort "stury:lib/base/sort"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private) MAX_BRANCHES :: 32 // the disjunctive branches of one conjunction
@(private) MAX_DEPTH :: 24    // nested inclusions, and the depth the change walk descends

@(private = "file") MAX_FINITE :: 8192     // the enum values one inclusion checks one by one
@(private = "file") STEP_BUDGET :: 40_000  // inclusions, equality pairs and finite values checked, per prover
@(private) MAX_FOCI :: 8 // the places kept for the witness search

@(private)
Prover :: struct {
	from, to:      ^Side,
	steps:         int,
	exhausted:     bool,
	has_bytes:     bool,
	has_xml_order: bool,
	why:           string,
	running:       map[string]int,
	patterns:      rules.Programs,
	re_scratch:    regex.Scratch,
	re_scratch_ok: bool,
	path:          [dynamic]tape.Step,
	frames:        [dynamic][2][]rules.Node_Index,
	foci:          [dynamic]Focus,
	attr_foci:     [dynamic]Attr_Focus,
	scratch:       runtime.Allocator,
	backing:       runtime.Allocator,
}

// `taken` is a value `a` takes and `b` refuses, when the proof met one.
@(private)
Focus :: struct {
	path:  []tape.Step,
	a, b:  []rules.Node_Index,
	taken: Maybe(rules.Value),
}

// Recorded when `attrs_included` fails on `rules.Node.attributes`, so `refute_attrs` can prove breaking XML attribute changes.
@(private)
Attr_Focus :: struct {
	path:       []tape.Step,
	from_nodes: []rules.Node_Index,
	from_attrs: []i32,
	to_attr:    i32,
}

@(private)
prover_of :: proc(from, to: ^Side, scratch, backing: runtime.Allocator) -> Prover {
	rs, rerr := regex.scratch_make(backing)
	return {
		from          = from,
		to            = to,
		has_bytes     = rules.description_uses_bytes(from.d) || rules.description_uses_bytes(to.d),
		has_xml_order = desc_has_xml_order(from.d) || desc_has_xml_order(to.d),
		running       = make(map[string]int, 32, scratch),
		patterns      = make(rules.Programs, 8, scratch),
		re_scratch    = rs,
		re_scratch_ok = rerr.kind == .None,
		path          = make([dynamic]tape.Step, scratch),
		frames        = make([dynamic][2][]rules.Node_Index, scratch),
		foci          = make([dynamic]Focus, scratch),
		attr_foci     = make([dynamic]Attr_Focus, scratch),
		scratch       = scratch,
		backing       = backing,
	}
}

@(private)
prover_destroy :: proc(p: ^Prover) {
	if p != nil && p.re_scratch_ok {
		regex.scratch_destroy(&p.re_scratch)
		p.re_scratch_ok = false
	}
}

@(private)
spent :: proc(p: ^Prover, steps := 1) -> bool {
	p.steps += steps
	if p.steps > STEP_BUDGET && !p.exhausted {
		p.exhausted, p.why = true, "budget"
		prover_refuse(p, "budget")
	}
	return p.exhausted
}

@(private)
prover_refuse :: proc(p: ^Prover, why: string) -> bool {
	if p.why == "" {
		p.why = why
	}
	if len(p.frames) > 0 && len(p.foci) < MAX_FOCI {
		top := p.frames[len(p.frames) - 1]
		if n := len(p.foci); n > 0 && slice.equal(p.foci[n - 1].a, top[0]) && slice.equal(p.foci[n - 1].b, top[1]) {
			return false
		}
		append(&p.foci, Focus{path = slice.clone(p.path[:], p.scratch), a = slice.clone(top[0], p.scratch), b = slice.clone(top[1], p.scratch)})
	}
	return false
}

@(private)
expand_branches :: proc(d: ^rules.Description, ids: []rules.Node_Index, scratch: runtime.Allocator) -> ([][dynamic]rules.Node_Index, bool) {
	bs, fits := rules.branches(d, ids, true, MAX_BRANCHES, scratch, scratch)
	if !fits {
		bs, fits = rules.branches(d, ids, false, MAX_BRANCHES, scratch, scratch)
	}
	return bs, fits
}

@(private)
included_at :: proc(p: ^Prover, step: tape.Step, a, b: []rules.Node_Index, depth: int) -> bool {
	if _, err := append(&p.path, step); err != nil {
		p.exhausted = true
		return prover_refuse(p, "budget")
	}
	defer pop(&p.path)
	return included(p, a, b, depth + 1)
}

@(private)
included :: proc(p: ^Prover, a, b: []rules.Node_Index, depth: int) -> bool {
	if spent(p) {
		return false
	}
	if depth > MAX_DEPTH {
		return prover_refuse(p, "depth")
	}
	if len(a) == 1 && len(b) == 1 && same_node(p, a[0], b[0]) {
		return true
	}
	key := strings.concatenate({conjunction_key(p.from.d, a, p.scratch), "|", conjunction_key(p.to.d, b, p.scratch)}, p.scratch)
	// A pair met again deeper down is assumed included: read refuses a cycle through references and in-place
	// subschemas alone, so the way back passed a member or item step.
	if at, held := p.running[key]; held {
		return at < depth || prover_refuse(p, "$ref")
	}
	p.running[key] = depth
	defer delete_key(&p.running, key)
	if _, err := append(&p.frames, [2][]rules.Node_Index{a, b}); err != nil {
		p.exhausted = true
		return prover_refuse(p, "budget")
	}
	defer pop(&p.frames)

	as, a_fits := expand_branches(p.from.d, a, p.scratch)
	bs, b_fits := rules.branches(p.to.d, b, false, MAX_BRANCHES, p.scratch, p.scratch)
	if !a_fits || !b_fits {
		return prover_refuse(p, "anyOf")
	}
	single_to := len(bs) == 1
	for ab in as {
		covered := false
		for bb in bs {
			if covered = branch_included(p, a, b, ab, bb, single_to, depth); covered {
				break
			}
		}
		if !covered {
			return false
		}
	}
	return true
}

// The length-prefixed sorted distinct nodes `ids` reach through bare references, encoded as explicit `u32le`.
@(private = "file")
conjunction_key :: proc(d: ^rules.Description, ids: []rules.Node_Index, scratch: runtime.Allocator) -> string {
	reached := make([dynamic]u32le, 0, len(ids) + 1, scratch)
	append(&reached, 0)
	for id in ids {
		at := id
		for hops := 0; hops < MAX_DEPTH * 4; hops += 1 {
			n := &d.nodes[at]
			if !rules.ref_only(n) || n.integer_spelled {
				break
			}
			at = n.ref.?
		}
		append(&reached, u32le(at))
	}
	body := reached[1:]
	base_sort.ordered(body)
	kept := 0
	for id, i in body {
		if i == 0 || id != body[i - 1] {
			body[kept] = id
			kept += 1
		}
	}
	reached[0] = u32le(kept)
	return string(slice.to_bytes(reached[:kept + 1]))
}

@(private)
nodes_of :: proc(d: ^rules.Description, ids: []rules.Node_Index, scratch: runtime.Allocator) -> []^rules.Node {
	out, err := make([]^rules.Node, len(ids), scratch)
	if err != nil { return nil }
	for id, i in ids {
		out[i] = &d.nodes[id]
	}
	return out
}

@(private = "file")
branch_included :: proc(p: ^Prover, a, b: []rules.Node_Index, ab, bb: [dynamic]rules.Node_Index, single_to: bool, depth: int) -> bool {
	an := nodes_of(p.from.d, ab[:], p.scratch)
	bn := nodes_of(p.to.d, bb[:], p.scratch)
	mask := rules.EVERY_KIND if p.has_bytes else rules.EVERY_JSON_KIND
	ka := rules.kinds_of(p.from.d, ab[:]) & mask
	kb := rules.kinds_of(p.to.d, bb[:]) & mask
	if ka == {} { // a branch whose types contradict takes nothing
		return true
	}
	if branch_contradicts(p, ab[:]) { // a branch holding a node and its complement also takes nothing
		return true
	}
	for list in ([2][]^rules.Node{an, bn}) {
		for n in list {
			if n.has_enum || n.const_of != nil {
				if !finite_included(p, ab[:], a, b, ka) { return false }
				if p.has_xml_order {
					for bn_i in bn {
						if bn_i.object >= 0 && !xml_order_included(p, an, bn_i.object) { return false }
					}
				}
				for bn_i in bn {
					if bn_i.attributes > 0 { return attrs_included(p, ab[:], an, bn, single_to, depth) }
				}
				return true
			}
		}
	}
	if ka - kb != {} {
		return prover_refuse(p, "type")
	}
	for n, i in bn {
		if len(n.one_of) == 0 && n.not == nil && n.cond == {} && n.unevaluated_items == nil && n.unevaluated_properties == nil && n.dynamic_ref == nil {
			continue
		}
		matched := false
		for m in ab {
			matched ||= same_node(p, m, bb[i])
		}
		if matched {
			continue
		}
		_, _, lowered := unevaluated_block(p.to.d, n, p.scratch, materialize = false)
		if n.dynamic_ref != nil || n.unevaluated_items != nil || (n.unevaluated_properties != nil && !lowered) {
			return prover_refuse(p, "$dynamicRef" if n.dynamic_ref != nil else "applicator")
		}
		if !applicators_hold(p, ab[:], ka, n, depth) {
			return false
		}
	}
	return facets_included(p, ab[:], an, bn, ka, single_to, depth)
}

@(private = "file")
applicators_hold :: proc(p: ^Prover, ab: []rules.Node_Index, ka: rules.Kinds, n: ^rules.Node, depth: int) -> bool {
	if negated, has := n.not.?; has && ka & rules.kinds_of(p.to.d, {negated}) != {} {
		// A `not` whose facets no `from` value can meet is already kept; otherwise it could not be proved here.
		if !facets_disjoint(p.from.d, ab, p.to.d, negated) {
			return prover_refuse(p, "not")
		}
	}
	// A failed arm is not the reason of the verdict.
	why := p.why
	one_holds := len(n.one_of) == 0
	for arm, i in n.one_of {
		if !included(p, ab, nodes_or_none(arm, p.scratch), depth + 1) {
			continue
		}
		one_holds = true
		for other, j in n.one_of {
			one_holds &&= i == j || disjoint(p, p.to.d, arm, other)
		}
		break
	}
	test, has_test := n.cond.test.?
	cond_holds := !has_test || !one_holds
	if !cond_holds {
		cond_holds = included(p, ab, nodes_or_none(n.cond.then.? or_else rules.NONE, p.scratch), depth + 1) &&
			(included(p, ab, nodes_or_none(n.cond.other.? or_else rules.NONE, p.scratch), depth + 1) || included(p, ab, nodes_or_none(test, p.scratch), depth + 1))
	}
	if !p.exhausted {
		p.why = why
	}
	if !one_holds {
		return prover_refuse(p, "oneOf")
	}
	return cond_holds || prover_refuse(p, "if")
}

@(private = "file")
disjoint :: proc(p: ^Prover, d: ^rules.Description, x, y: rules.Node_Index) -> bool {
	xs, x_fits := rules.branches(d, {x}, true, MAX_BRANCHES, p.scratch, p.scratch)
	ys, y_fits := rules.branches(d, {y}, true, MAX_BRANCHES, p.scratch, p.scratch)
	if !x_fits || !y_fits {
		return false
	}
	for bx in xs {
		for by in ys {
			if spent(p) || !branches_disjoint(p, d, bx[:], by[:]) {
				return false
			}
		}
	}
	return true
}

@(private = "file")
branches_disjoint :: proc(p: ^Prover, d: ^rules.Description, x, y: []rules.Node_Index) -> bool {
	shared := rules.kinds_of(d, x) & rules.kinds_of(d, y)
	if shared == {} || finite_apart(d, x, y, p.scratch) {
		return true
	}
	if shared - {.Object} != {} {
		return false
	}
	xb := object_blocks(d, nodes_of(d, x, p.scratch), p.scratch)
	yb := object_blocks(d, nodes_of(d, y, p.scratch), p.scratch)
	xn := names_of_blocks(xb[:], p.scratch)
	yn := names_of_blocks(yb[:], p.scratch)
	for blk in xb {
		for m in blk.members {
			if m.required && required_in(yb[:], yn, m.name) {
				x_nodes, _ := judging_nodes(p, xb[:], xn, m.name)
				y_nodes, _ := judging_nodes(p, yb[:], yn, m.name)
				if finite_apart(d, x_nodes, y_nodes, p.scratch) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file")
finite_of :: proc(d: ^rules.Description, ids: []rules.Node_Index, scratch: runtime.Allocator) -> ([]rules.Value, bool) {
	for id in ids {
		if at := rules.ref_end(d, id); at != rules.NONE {
			n := &d.nodes[at]
			if n.const_of != nil {
				one, err := slice.clone([]rules.Value{n.const_of}, scratch)
				return one, err == nil
			}
			if n.has_enum {
				return n.enum_of, true
			}
		}
	}
	return nil, false
}

@(private = "file")
finite_apart :: proc(d: ^rules.Description, x_ids, y_ids: []rules.Node_Index, scratch: runtime.Allocator) -> bool {
	x, x_finite := finite_of(d, x_ids, scratch)
	y, y_finite := finite_of(d, y_ids, scratch)
	if !x_finite || !y_finite {
		return false
	}
	for a in x {
		for b in y {
			if eq, err := rules.value_equal(a, b, .Last, scratch); err != nil || eq {
				return false
			}
		}
	}
	return true
}

@(private = "file")
attach_focus_witness :: proc(p: ^Prover, a, b: []rules.Node_Index, v: rules.Value) {
	if n := len(p.foci); n > 0 && p.foci[n - 1].taken == nil && slice.equal(p.foci[n - 1].a, a) && slice.equal(p.foci[n - 1].b, b) {
		p.foci[n - 1].taken = v
	}
}

@(private = "file")
finite_included :: proc(p: ^Prover, ab, a, b: []rules.Node_Index, ka: rules.Kinds) -> bool {
	values, finite := finite_of(p.from.d, ab, p.scratch)
	if !finite && ka - {.Null, .Bool} == {} {
		values, finite = []rules.Value{rules.Null{}, false, true}, true
	}
	if !finite || len(values) > MAX_FINITE {
		return prover_refuse(p, "enum")
	}
	if spent(p, len(values)) {
		return false
	}
	eval_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&eval_arena, p.backing, p.backing)
	defer mem.dynamic_arena_destroy(&eval_arena)
	eval_alloc := mem.dynamic_arena_allocator(&eval_arena)

	held := true
	for v in values {
		mem.dynamic_arena_reset(&eval_arena)
		taken, known := accepts_value(p.from, a, v, eval_alloc)
		held = known
		if held && taken {
			fits, decided := accepts_value(p.to, b, v, eval_alloc)
			held &&= fits && decided
			if !fits && decided {
				prover_refuse(p, "enum")
				attach_focus_witness(p, a, b, v)
				return false
			}
		}
		if !held {
			break
		}
	}
	return held || prover_refuse(p, "enum")
}

@(private = "file")
as_tight :: proc "contextless" (x, y: string, strict_x, strict_y, lower: bool) -> bool {
	return y == "" || (x != "" && rules.tighter(x, y, strict_x, strict_y, lower) >= 0)
}

@(private = "file")
canonical_int_bound_buf :: proc(text: string, strict, lower: bool, buf: []u8) -> (string, bool) {
	if text == "" { return "", false }
	d, ok := spell.decimal_parse(text)
	if !ok || d.wide != "" { return text, strict }
	if d.head == "" {
		if !strict {
			n := copy(buf, "0")
			return string(buf[:n]), false
		}
		n := copy(buf, "1" if lower else "-1")
		return string(buf[:n]), false
	}
	if d.point <= 0 {
		if d.neg {
			n := copy(buf, "0" if lower else "-1")
			return string(buf[:n]), false
		}
		n := copy(buf, "1" if lower else "0")
		return string(buf[:n]), false
	}
	if d.point > 37 {
		return text, strict
	}
	is_int := spell.decimal_integral(d)
	if is_int && !strict {
		return text, false
	}
	n := int(d.point)
	mag := u128(0)
	idx := 0
	for s in ([2]string{d.head, d.tail}) {
		for c in transmute([]u8)s {
			if idx >= n { break }
			mag = mag * 10 + u128(c - '0')
			idx += 1
		}
	}
	for idx < n {
		mag *= 10
		idx += 1
	}
	v := -i128(mag) if d.neg else i128(mag)
	if is_int {
		v += 1 if lower else -1
	} else if lower {
		if !d.neg { v += 1 }
	} else {
		if d.neg { v -= 1 }
	}
	return strconv.write_bits_128(buf[:], u128(v), 10, true, 128, strconv.digits, {}), false
}

@(private = "file")
canonical_int_bound :: proc(text: string, strict, lower: bool, scratch: runtime.Allocator) -> (string, bool) {
	if text == "" { return "", false }
	buf: [48]u8 = ---
	s, out_strict := canonical_int_bound_buf(text, strict, lower, buf[:])
	if s == text && out_strict == strict { return text, strict }
	if cloned, cerr := strings.clone(s, scratch); cerr == nil {
		return cloned, out_strict
	}
	return text, strict
}

@(private = "file")
at_most :: proc "contextless" (have, want: Maybe(u64)) -> bool {
	limit, bounded := want.?
	if !bounded {
		return true
	}
	h, has := have.?
	return has && h <= limit
}

@(private = "file")
merge_rule_step :: proc(have: ^rules.Rules, r: rules.Rules) -> string {
	edge := r
	edge.multiple_of, edge.pattern = "", ""
	tmp := rules.Node{rules = have^}
	merged, refused := rules.merged(&tmp, edge)
	if refused == "" { have^ = merged }
	return refused
}

@(private = "file")
facets_included :: proc(p: ^Prover, ab: []rules.Node_Index, an, bn: []^rules.Node, ka: rules.Kinds, single_to: bool, depth: int) -> bool {
	have: rules.Rules
	has_nillable, has_xsd_flags, has_xsd_builtin := false, false, false
	for a in an {
		if a.xsd_nillable { has_nillable = true }
		if a.xsd_type_flags != {} { has_xsd_flags = true }
		if a.xsd_builtin != 0 { has_xsd_builtin = true }
		if refused := merge_rule_step(&have, a.rules); refused != "" {
			return prover_refuse(p, refused)
		}
	}
	int_only := .Integer in ka && .Number not_in ka
	have_min, have_ex_min := have.minimum, have.exclusive_minimum
	have_max, have_ex_max := have.maximum, have.exclusive_maximum
	if int_only {
		have_min, have_ex_min = canonical_int_bound(have_min, have_ex_min, true, p.scratch)
		have_max, have_ex_max = canonical_int_bound(have_max, have_ex_max, false, p.scratch)
	}
	any_node :: #force_inline proc "contextless" (an: []^rules.Node, b: ^rules.Node, pred: proc "contextless" (a, b: ^rules.Node) -> bool) -> bool {
		for a in an { if pred(a, b) { return true } }
		return false
	}
	need_attrs := false
	for b in bn {
		if has_nillable && !b.xsd_nillable { return prover_refuse(p, "nillable") }
		if b.xml_id_role != .None && !any_node(an, b, proc "contextless" (a, b: ^rules.Node) -> bool { return a.xml_id_role == b.xml_id_role }) {
			return prover_refuse(p, "idRole")
		}
		if has_xsd_flags || b.xsd_type_flags != {} {
			if b.xsd_type_flags == {} || !any_node(an, b, proc "contextless" (a, b: ^rules.Node) -> bool { return a.xsd_type_flags == b.xsd_type_flags }) {
				return prover_refuse(p, "type")
			}
		}
		if has_xsd_builtin || b.xsd_builtin != 0 {
			if b.xsd_builtin == 0 || !any_node(an, b, proc "contextless" (a, b: ^rules.Node) -> bool { return a.xsd_builtin == b.xsd_builtin }) {
				return prover_refuse(p, "type")
			}
		}
		if b.attributes > 0 { need_attrs = true }
		r := &b.rules
		if ka & {.Integer, .Number} != {} {
			if b.xsd_decimal && !any_node(an, b, proc "contextless" (a, _: ^rules.Node) -> bool { return a.xsd_decimal }) {
				return prover_refuse(p, "type")
			}
			if b.integer_spelled && .Integer in ka && !any_node(an, b, proc "contextless" (a, _: ^rules.Node) -> bool { return a.integer_spelled }) {
				return prover_refuse(p, "type")
			}
			want_min, want_ex_min := r.minimum, r.exclusive_minimum
			want_max, want_ex_max := r.maximum, r.exclusive_maximum
			if int_only {
				want_min, want_ex_min = canonical_int_bound(want_min, want_ex_min, true, p.scratch)
				want_max, want_ex_max = canonical_int_bound(want_max, want_ex_max, false, p.scratch)
			}
			if !as_tight(have_min, want_min, have_ex_min, want_ex_min, true) {
				return prover_refuse(p, "minimum")
			}
			if !as_tight(have_max, want_max, have_ex_max, want_ex_max, false) {
				return prover_refuse(p, "maximum")
			}
			if r.multiple_of != "" {
				want_mult, want_ok := spell.decimal_parse(r.multiple_of)
				covered := false
				if want_ok {
					covered = .Number not_in ka && spell.decimal_compare(want_mult, spell.decimal_parse("1")) == 0
					if !covered {
						for a in an {
							if a.rules.multiple_of == "" { continue }
							have_mult, have_ok := spell.decimal_parse(a.rules.multiple_of)
							if have_ok {
								if multiple, exact := spell.decimal_multiple_of(have_mult, want_mult); multiple && exact {
									covered = true
									break
								}
							}
						}
					}
				}
				if !covered { return prover_refuse(p, "multipleOf") }
			}
		}
		if .String in ka {
			if b.xsd_calendar && !any_node(an, b, proc "contextless" (a, _: ^rules.Node) -> bool { return a.xsd_calendar }) {
				return prover_refuse(p, "format")
			}
			if have.min_length < r.min_length { return prover_refuse(p, "minLength") }
			if !at_most(have.max_length, r.max_length) { return prover_refuse(p, "maxLength") }
			if r.pattern != "" {
				pat_ok := false
				a_pats := make([dynamic]string, 0, len(an), p.scratch)
				for a in an {
					if a.rules.pattern == r.pattern {
						pat_ok = true
						break
					}
					if a.rules.pattern != "" {
						append(&a_pats, a.rules.pattern)
					}
				}
				if !pat_ok && len(a_pats) > 0 {
					inc, witness, has_w := regex.conjunction_included(a_pats[:], r.pattern, p.scratch, p.scratch)
					if inc == .Included {
						pat_ok = true
					} else if inc == .Not_Included && has_w {
						prover_refuse(p, "pattern")
						if len(p.frames) > 0 {
							top := p.frames[len(p.frames) - 1]
							attach_focus_witness(p, top[0], top[1], rules.Value(witness))
						}
						return false
					}
				}
				if !pat_ok { return prover_refuse(p, "pattern") }
			}
			if r.format != "" && r.assert_format {
				fmt_ok := false
				for a in an { if a.rules.format == r.format && a.rules.assert_format { fmt_ok = true; break } }
				if !fmt_ok { return prover_refuse(p, "format") }
			}
		}
		if .Array in ka && !array_included(p, an, &have, b, depth) { return false }
		if .Object in ka && !object_included(p, an, &have, b, depth) { return false }
	}
	if need_attrs { return attrs_included(p, ab, an, bn, single_to, depth) }
	return true
}

@(private = "file")
array_included :: proc(p: ^Prover, an: []^rules.Node, have: ^rules.Rules, b: ^rules.Node, depth: int) -> bool {
	r := &b.rules
	if have.min_items < r.min_items { return prover_refuse(p, "minItems") }
	if !at_most(have.max_items, r.max_items) { return prover_refuse(p, "maxItems") }
	if r.unique && !have.unique { return prover_refuse(p, "uniqueItems") }
	if b.array < 0 {
		return true
	}
	blocks := make([dynamic]^rules.Array, p.scratch)
	want := &p.to.d.arrays[b.array]
	longest := len(want.prefix)
	for a in an {
		if a.array >= 0 {
			append(&blocks, &p.from.d.arrays[a.array])
			longest = max(longest, len(p.from.d.arrays[a.array].prefix))
		}
	}
	for i in 0 ..= longest {
		if limit, bounded := have.max_items.?; bounded && u64(i) >= limit {
			break
		}
		target := want.prefix[i] if i < len(want.prefix) else want.items
		if target == rules.NONE {
			continue
		}
		hnodes := make([dynamic]rules.Node_Index, p.scratch)
		for blk in blocks {
			if e := blk.prefix[i] if i < len(blk.prefix) else blk.items; e != rules.NONE {
				append(&hnodes, e)
			}
		}
		if !included_at(p, tape.Index(i), hnodes[:], nodes_or_none(target, p.scratch), depth) {
			return false
		}
	}
	for wk in want.keys {
		covered := false
		for blk in blocks {
			for hk in blk.keys {
				if slice.equal(hk.members, wk.members) {
					covered = true
					break
				}
			}
			if covered { break }
		}
		if !covered { return prover_refuse(p, "uniqueKeys") }
	}
	need, wanted := want.contains.?
	needed := want.min_contains.? or_else 1
	if !wanted || (needed == 0 && want.max_contains == nil) {
		return true
	}
	for blk in blocks {
		if c, has := blk.contains.?; has && want.max_contains == nil && (blk.min_contains.? or_else 1) >= needed &&
			included(p, nodes_or_none(c, p.scratch), nodes_or_none(need, p.scratch), depth + 1) {
			return true
		}
	}
	return prover_refuse(p, "contains")
}

@(private = "file")
object_included :: proc(p: ^Prover, an: []^rules.Node, have: ^rules.Rules, b: ^rules.Node, depth: int) -> bool {
	r := &b.rules
	if have.min_members < r.min_members { return prover_refuse(p, "minProperties") }
	if !at_most(have.max_members, r.max_members) { return prover_refuse(p, "maxProperties") }
	blocks := object_blocks(p.from.d, an, p.scratch)
	for a in an {
		if block, exact, has := unevaluated_block(p.from.d, a, p.scratch); has && exact {
			append(&blocks, block)
		}
	}
	if b.object >= 0 && !members_included(p, blocks[:], &p.to.d.objects[b.object], depth) {
		return false
	}
	if b.object >= 0 && p.has_xml_order && !xml_order_included(p, an, b.object) {
		return false
	}
	if block, _, has := unevaluated_block(p.to.d, b, p.scratch); has && !members_included(p, blocks[:], block, depth) {
		return false
	}
	return true
}

@(private)
nodes_or_none :: proc(n: rules.Node_Index, scratch: runtime.Allocator) -> []rules.Node_Index {
	if n == rules.NONE { return nil }
	out, err := make([]rules.Node_Index, 1, scratch)
	if err != nil { return nil }
	out[0] = n
	return out
}

// Whether the `from` branch `ab` takes nothing because a node's `not` target is itself required by the
// branch: the same node after references (complement absorption, `allOf[S, not S]`). Only that shape is
// proved here; facet disjointness from the negated node would prove the opposite inclusion direction.
@(private = "file")
branch_contradicts :: proc(p: ^Prover, ab: []rules.Node_Index) -> bool {
	if len(ab) < 2 { return false }
	for id in ab {
		neg, has := p.from.d.nodes[id].not.?
		if !has {
			continue
		}
		neg_end := rules.ref_end(p.from.d, neg)
		if neg_end != rules.NONE {
			for m in ab {
				if m == id {
					continue
				}
				if m_end := rules.ref_end(p.from.d, m); m_end == neg_end {
					return true
				}
			}
		}
	}
	return false
}

// Whether no value satisfies both the conjunction `ab` (in `d_have`) and the single node `neg` (in `d_neg`):
// disjoint kinds, or — only when every kind both sides take is one the layer governs — disjoint string
// lengths, numeric bounds, or anchored-literal pattern prefixes. A facet layer proves nothing about values
// of other kinds (a number ignores `pattern`, a string ignores `minimum`), so each layer is kind-guarded
// by the computed overlap. Only a facet contradiction proves it; everything else answers false.
@(private = "file")
facets_disjoint :: proc(d_have: ^rules.Description, ab: []rules.Node_Index, d_neg: ^rules.Description, neg: rules.Node_Index) -> bool {
	if neg == rules.NONE || int(neg) >= len(d_neg.nodes) {
		return false
	}
	overlap := rules.kinds_of(d_have, ab) & rules.kinds_of(d_neg, {neg})
	if overlap == {} {
		return true
	}
	len_ok := overlap - {.String, .Bytes} == {}
	num_ok := overlap - {.Integer, .Number} == {}
	pat_ok := overlap - {.String} == {}
	nr := &d_neg.nodes[neg].rules
	if len_ok || num_ok {
		have: rules.Rules
		merged_ok := true
		for id in ab {
			if merge_rule_step(&have, d_have.nodes[id].rules) != "" {
				merged_ok = false
				break
			}
		}
		if merged_ok {
			if len_ok {
				if max_len, has := nr.max_length.?; has && have.min_length > max_len {
					return true
				}
				if have_max, has := have.max_length.?; has && nr.min_length > have_max {
					return true
				}
			}
			if num_ok {
				h_min, h_ex_min := have.minimum, have.exclusive_minimum
				h_max, h_ex_max := have.maximum, have.exclusive_maximum
				n_min, n_ex_min := nr.minimum, nr.exclusive_minimum
				n_max, n_ex_max := nr.maximum, nr.exclusive_maximum
				b1, b2, b3, b4: [48]u8 = ---, ---, ---, ---
				if overlap == {.Integer} {
					h_min, h_ex_min = canonical_int_bound_buf(h_min, h_ex_min, true, b1[:])
					h_max, h_ex_max = canonical_int_bound_buf(h_max, h_ex_max, false, b2[:])
					n_min, n_ex_min = canonical_int_bound_buf(n_min, n_ex_min, true, b3[:])
					n_max, n_ex_max = canonical_int_bound_buf(n_max, n_ex_max, false, b4[:])
				}
				if h_min != "" && n_max != "" && spell.valid_decimal_text(h_min) && spell.valid_decimal_text(n_max) {
					c := spell.decimal_compare(spell.decimal_parse(h_min), spell.decimal_parse(n_max))
					if c > 0 || (c == 0 && (h_ex_min || n_ex_max)) {
						return true
					}
				}
				if h_max != "" && n_min != "" && spell.valid_decimal_text(h_max) && spell.valid_decimal_text(n_min) {
					c := spell.decimal_compare(spell.decimal_parse(h_max), spell.decimal_parse(n_min))
					if c < 0 || (c == 0 && (h_ex_max || n_ex_min)) {
						return true
					}
				}
			}
		}
	}
	if pat_ok {
		if np := literal_prefix(nr.pattern); np != "" {
			for id in ab {
				if ap := literal_prefix(d_have.nodes[id].rules.pattern); ap != "" && !strings.has_prefix(np, ap) && !strings.has_prefix(ap, np) {
					return true
				}
			}
		}
	}
	return false
}

// The literal string every match of an anchored `pattern` starts with, or "" when it has none that is
// guaranteed: a missing `^`, or any top-level `|`, gives no prefix. Scanning stops before the first
// non-literal atom, and before an atom a quantifier (`*`, `?`, `+`, `{`) makes optional or repeated.
// Continues scanning past the prefix end only to catch a top-level unescaped `|` outside `[...]`.
@(private = "file")
literal_prefix :: proc "contextless" (pattern: string) -> string {
	if len(pattern) == 0 || pattern[0] != '^' {
		return ""
	}
	end := -1
	prev := 1
	in_class := false
	depth := 0
	for i := 1; i < len(pattern); {
		if end < 0 {
			r, size := utf8.decode_rune_in_string(pattern[i:])
			switch r {
			case '*', '?', '+', '{':
				end = prev
			case '\\', '.', '[', ']', '}', '(', ')', '$', '^':
				end = i
			case:
				prev = i
				i += size
				continue
			}
		}
		c := pattern[i]
		if c == '\\' {
			i += 2
			continue
		}
		switch c {
		case '[': in_class = true
		case ']': in_class = false
		case '(': if !in_class { depth += 1 }
		case ')': if !in_class && depth > 0 { depth -= 1 }
		case '|': if !in_class && depth == 0 { return "" }
		}
		i += 1
	}
	return pattern[1:] if end < 0 else pattern[1:end]
}
