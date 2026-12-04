// The witness search: values built from each side's keywords and hints, placed at the prover's foci, until one the
// `from` side takes and the `to` side refuses, as both sides' plans judge it.
package schema

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

@(private = "file") MAX_CANDIDATES :: 12    // the values of one node kept to build containers from
@(private = "file") MAX_WITNESS_DEPTH :: 5  // the nesting of a built value
@(private = "file") MAX_BUILT :: 20_000     // the values and items built in one search
@(private = "file") MAX_LISTED :: 256       // the enum values and member names one node offers
@(private = "file") ARRAY_VARIANTS :: 6     // the arrays built for one length
@(private = "file") MAX_HINTS :: 48         // the numbers, counts, names and strings kept of each kind
@(private = "file") PATTERN_SAMPLES :: 3    // the strings drawn from one pattern
@(private = "file") MAX_PLACED :: 4         // the values tried at one focus
@(private = "file") MAX_OUTER :: 64         // the whole values a focus value is placed into
@(private = "file") MAX_PREFIX_PLACED :: 64 // the array index a focus value is placed at

@(private = "file")
Hints :: struct {
	numbers: [dynamic]f64,
	counts:  [dynamic]int,
	names:   [dynamic]string,
	strings: [dynamic]string,
}

@(private = "file")
Search :: struct {
	from, to: ^Side,
	hints:    Hints,
	budget:   int,
	eval:     mem.Dynamic_Arena,
	eval_a:   runtime.Allocator,
	scratch:  runtime.Allocator,
	backing:  runtime.Allocator,
	cut:      bool,
}

// A value `from` takes and `to` refuses, which lives as long as `scratch` and the descriptions. `exhausted` says the
// search was cut short rather than having tried everything it builds.
@(private)
refute :: proc(from, to: ^Side, foci: []Focus, scratch, backing: runtime.Allocator) -> (witness: rules.Value, found, exhausted: bool) {
	s := Search {
		from    = from,
		to      = to,
		budget  = MAX_BUILT,
		scratch = scratch,
		backing = backing,
		hints   = {
			numbers = make([dynamic]f64, scratch),
			counts  = make([dynamic]int, scratch),
			names   = make([dynamic]string, scratch),
			strings = make([dynamic]string, scratch),
		},
	}
	mem.dynamic_arena_init(&s.eval, backing, backing)
	defer mem.dynamic_arena_destroy(&s.eval)
	s.eval_a = mem.dynamic_arena_allocator(&s.eval)

	append(&s.hints.numbers, 0, 1, -1, 0.5, 1.5, 2, 1e9)
	append(&s.hints.counts, 0, 1, 2)
	append(&s.hints.strings, "", "a", "ab")
	for d in ([2]^rules.Description{from.d, to.d}) {
		gather(&s.hints, d, scratch, backing)
	}
	trim_hints(&s.hints)

	judge_of(from, from.d.root)
	judge_of(to, to.d.root)
	whole := candidates(&s, {from.d.root}, 0)
	for f in foci {
		for w in found_at(&s, f) {
			for i in -1 ..< min(len(whole), MAX_OUTER) {
				outer: rules.Value = whole[i] if i >= 0 else rules.Null{}
				if witness = placed(outer, f.path, w, scratch); confirmed(&s, {from.d.root}, {to.d.root}, witness) && witness_spellable(&s, witness) {
					return witness, true, false
				}
			}
		}
	}
	for v in whole {
		if confirmed(&s, {from.d.root}, {to.d.root}, v) && witness_spellable(&s, v) {
			return v, true, false
		}
	}
	return nil, false, s.budget <= 0 || s.cut
}

// Refutes XML attribute inclusion failures recorded in `attr_foci` by confirming that the `from` element is reachable
// in a valid `from` document and finding a witness attribute object accepted by `from` attributes and refused by `to`.
@(private)
refute_attrs :: proc(from, to: ^Side, attr_foci: []Attr_Focus, scratch, backing: runtime.Allocator) -> (witness: rules.Value, found: bool) {
	s := Search {
		from    = from,
		to      = to,
		budget  = MAX_BUILT,
		scratch = scratch,
		backing = backing,
		hints   = {
			numbers = make([dynamic]f64, scratch),
			counts  = make([dynamic]int, scratch),
			names   = make([dynamic]string, scratch),
			strings = make([dynamic]string, scratch),
		},
	}
	mem.dynamic_arena_init(&s.eval, backing, backing)
	defer mem.dynamic_arena_destroy(&s.eval)
	s.eval_a = mem.dynamic_arena_allocator(&s.eval)

	append(&s.hints.numbers, 0, 1, -1, 0.5, 1.5, 2, 1e9)
	append(&s.hints.counts, 0, 1, 2)
	append(&s.hints.strings, "", "a", "ab")
	for d in ([2]^rules.Description{from.d, to.d}) {
		gather(&s.hints, d, scratch, backing)
	}
	trim_hints(&s.hints)
	judge_of(from, from.d.root)
	whole := candidates(&s, {from.d.root}, 0)

	for af in attr_foci {
		// Verify `from` is genuinely satisfiable at `af.path` before claiming `.No`.
		base_outer: rules.Value
		reachable := false
		if len(af.path) == 0 {
			for v in whole {
				mem.dynamic_arena_reset(&s.eval)
				if ok, known := accepts_value(from, {from.d.root}, v, s.eval_a); ok && known {
					base_outer, reachable = v, true
					break
				}
			}
		} else {
			inner_cands := candidates(&s, af.from_nodes, min(len(af.path), MAX_WITNESS_DEPTH))
			outer_loop: for i in -1 ..< min(len(whole), MAX_OUTER) {
				outer: rules.Value = whole[i] if i >= 0 else rules.Null{}
				for iv in inner_cands {
					cand := placed(outer, af.path, iv, scratch)
					mem.dynamic_arena_reset(&s.eval)
					if ok, known := accepts_value(from, {from.d.root}, cand, s.eval_a); ok && known {
						base_outer, reachable = cand, true
						break outer_loop
					}
				}
			}
		}
		if !reachable { continue }

		fa_d, ferr := rules.clone_description_shallow(from.d, scratch, copy_meta = false)
		if ferr != nil { continue }
		ta_d, terr := rules.clone_description_shallow(to.d, scratch, copy_meta = false)
		if terr != nil { continue }

		if len(af.from_attrs) == 0 {
			fa_d.root = rules.Node_Index(len(fa_d.nodes))
			append(&fa_d.nodes, rules.Node{kinds = {.Object}, array = -1, object = -1})
		} else if len(af.from_attrs) == 1 {
			fa_d.root = rules.Node_Index(len(fa_d.nodes))
			append(&fa_d.nodes, rules.Node{kinds = {.Object}, array = -1, object = af.from_attrs[0]})
		} else {
			ids, ierr := make([]rules.Node_Index, len(af.from_attrs), scratch)
			if ierr != nil { continue }
			for ao, k in af.from_attrs {
				ids[k] = rules.Node_Index(len(fa_d.nodes))
				append(&fa_d.nodes, rules.Node{kinds = {.Object}, array = -1, object = ao})
			}
			fa_d.root = rules.Node_Index(len(fa_d.nodes))
			append(&fa_d.nodes, rules.Node{kinds = {.Object}, array = -1, object = -1, all_of = ids})
		}
		ta_d.root = rules.Node_Index(len(ta_d.nodes))
		append(&ta_d.nodes, rules.Node{kinds = {.Object}, array = -1, object = af.to_attr})

		fa_side := Side{d = &fa_d, allocator = backing}
		ta_side := Side{d = &ta_d, allocator = backing}
		fa_side.judges = make(map[rules.Node_Index]^check.Plan, 4, backing)
		ta_side.judges = make(map[rules.Node_Index]^check.Plan, 4, backing)
		aw, afound, _ := refute(&fa_side, &ta_side, nil, scratch, backing)
		side_destroy(&fa_side)
		side_destroy(&ta_side)
		if !afound { continue }

		attr_wrap, werr := make([]rules.Member_Value, 1, scratch)
		if werr != nil { continue }
		attr_wrap[0] = {key = "@attributes", value = aw}
		w := placed(base_outer, af.path, attr_wrap, scratch)
		if witness_spellable(&s, w) {
			return w, true
		}
	}
	return nil, false
}

@(private = "file")
confirmed :: proc(s: ^Search, a, b: []rules.Node_Index, v: rules.Value) -> bool {
	mem.dynamic_arena_reset(&s.eval)
	taken, known := accepts_value(s.from, a, v, s.eval_a)
	if !taken || !known { return false }
	refused, judged := accepts_value(s.to, b, v, s.eval_a)
	return !refused && judged
}

@(private = "file")
witness_spellable :: proc(s: ^Search, v: rules.Value) -> bool {
	mem.dynamic_arena_reset(&s.eval)
	tt: write.Token_Tape
	_, ok := value_to_tape(v, &tt, s.eval_a)
	if ok { write.token_tape_drop(&tt) }
	return ok
}

@(private = "file")
found_at :: proc(s: ^Search, f: Focus) -> []rules.Value {
	out := make([dynamic]rules.Value, s.scratch)
	if v, has := f.taken.?; has {
		append(&out, v)
	}
	for v in candidates(s, f.a, min(len(f.path), MAX_WITNESS_DEPTH)) {
		if len(out) == MAX_PLACED || s.budget <= 0 { break }
		if confirmed(s, f.a, f.b, v) { append(&out, v) }
	}
	return out[:]
}

@(private = "file")
placed :: proc(v: rules.Value, path: []tape.Step, w: rules.Value, scratch: runtime.Allocator) -> rules.Value {
	if len(path) == 0 { return w }
	#partial switch step in path[0] {
	case tape.Name:
		o, _ := v.([]rules.Member_Value)
		inner: rules.Value = rules.Null{}
		for m in o {
			if m.key == string(step) { inner = m.value }
		}
		return object_with(o, string(step), placed(inner, path[1:], w, scratch), scratch)
	case tape.Index:
		at := int(step)
		if at < 0 || at > MAX_PREFIX_PLACED { return v }
		items := make([dynamic]rules.Value, scratch)
		if a, is_arr := v.([]rules.Value); is_arr { append(&items, ..a) }
		if at < len(items) { items[at] = placed(items[at], path[1:], w, scratch) }
		// The padding holds the witness too, so that an `items` the path reached through sees it in every slot.
		for len(items) <= at { append(&items, placed(rules.Null{}, path[1:], w, scratch)) }
		return items[:]
	}
	return v
}

@(private = "file")
gather :: proc(h: ^Hints, d: ^rules.Description, scratch, backing: runtime.Allocator) {
	add_num :: proc(h: ^Hints, text: string) {
		if x, ok := strconv.parse_f64(text); text != "" && ok {
			append(&h.numbers, x, x + 1, x - 1, x * 2, x / 2)
		}
	}
	text_hint :: proc(h: ^Hints, v: rules.Value, scratch: runtime.Allocator) {
		if rules.value_kind(v) != .String { return }
		buf: [256]u8 = ---
		if t, owned, ok := rules.value_string(v, buf[:], scratch); ok {
			append(&h.strings, t if owned else strings.clone(t, scratch))
		}
	}
	for n in d.nodes {
		r := n.rules
		add_num(h, r.minimum)
		add_num(h, r.maximum)
		add_num(h, r.multiple_of)
		for c in ([?]u64{r.min_items, r.min_length, r.min_members, r.max_items.? or_else 0, r.max_length.? or_else 0, r.max_members.? or_else 0}) {
			cn := int(min(c, 1 << 20))
			append(&h.counts, cn, cn + 1)
		}
		if r.min_length > 0 || r.max_length != nil {
			for c in ([?]u64{r.min_length, r.min_length + 1, r.max_length.? or_else 0, (r.max_length.? or_else 0) + 1}) {
				append(&h.strings, strings.repeat("a", int(min(c, 64)), scratch))
			}
		}
		for v in n.enum_of { text_hint(h, v, scratch) }
		if c, has := n.const_of.?; has { text_hint(h, c, scratch) }
		pattern_samples(&h.strings, r.pattern, scratch, backing)
		if r.format != "" {
			if fs := format_sample(r.format, scratch); fs != "" { append(&h.strings, fs) }
		}
	}
	for o in d.objects {
		for m in o.members { append(&h.names, m.name) }
		for q in o.patterns { pattern_samples(&h.names, q.expression, scratch, backing) }
		for dep in o.dependents { append(&h.names, dep.name) }
	}
	for a in d.arrays {
		append(&h.counts, len(a.prefix), len(a.prefix) + 1)
	}
}

@(private)
pattern_samples :: proc(out: ^[dynamic]string, expression: string, scratch, backing: runtime.Allocator) {
	if expression == "" { return }
	state := u64(1)
	for _ in 0 ..< PATTERN_SAMPLES {
		if text, err := regex.sample(expression, &state, 2, 1, scratch, backing); err.kind == .None {
			append(out, text)
		}
	}
}

@(private = "file")
trim_hints :: proc(h: ^Hints) {
	once :: proc(list: ^[dynamic]$T) {
		kept := 0
		for x in list^ {
			if kept == MAX_HINTS { break }
			if !slice.contains(list[:kept], x) {
				list[kept] = x
				kept += 1
			}
		}
		resize(list, min(kept, MAX_HINTS))
	}
	once(&h.numbers)
	once(&h.names)
	once(&h.strings)
	slice.sort(h.counts[:])
	once(&h.counts)
}

@(private = "file")
candidates :: proc(s: ^Search, nodes: []rules.Node_Index, depth: int) -> []rules.Value {
	out := make([dynamic]rules.Value, s.scratch)
	s.budget -= 1
	if s.budget <= 0 { return nil }
	defer s.budget -= len(out)
	bs, fits := rules.branches(s.from.d, nodes, true, MAX_BRANCHES, s.scratch, s.scratch)
	if !fits { bs, fits = rules.branches(s.from.d, nodes, false, MAX_BRANCHES, s.scratch, s.scratch) }
	if !fits {
		s.cut = true
		return nil
	}
	for ab in bs {
		an := nodes_of(s.from.d, ab[:], s.scratch)
		kinds := rules.kinds_of(s.from.d, ab[:])
		for n in an {
			if n.has_enum || n.const_of != nil {
				listed := n.enum_of[:min(len(n.enum_of), MAX_LISTED)]
				s.cut ||= len(listed) < len(n.enum_of)
				append(&out, ..listed)
				if c, has := n.const_of.?; has { append(&out, c) }
				kinds = {}
				break
			}
		}
		if .Null in kinds { append(&out, rules.Null{}) }
		if .Bool in kinds { append(&out, bool(false), bool(true)) }
		if kinds & {.Integer, .Number} != {} { for x in s.hints.numbers { append(&out, x) } }
		if .String in kinds { for t in s.hints.strings { append(&out, t) } }
		if len(an) == 0 {
			append(&out, rules.Value(([]rules.Value)(nil)), rules.Value(([]rules.Member_Value)(nil)))
		} else if depth < MAX_WITNESS_DEPTH {
			if .Array in kinds { append(&out, ..cand_arrays(s, an, depth)) }
			if .Object in kinds { append(&out, ..cand_objects(s, an, depth)) }
		}
	}
	return out[:]
}

@(private = "file")
fitting :: proc(s: ^Search, nodes: []rules.Node_Index, depth: int) -> []rules.Value {
	out := make([dynamic]rules.Value, s.scratch)
	for v in candidates(s, nodes, depth) {
		if len(out) == MAX_CANDIDATES { break }
		mem.dynamic_arena_reset(&s.eval)
		if taken, known := accepts_value(s.from, nodes, v, s.eval_a); taken && known {
			append(&out, v)
		}
	}
	return out[:]
}

@(private = "file")
cand_arrays :: proc(s: ^Search, an: []^rules.Node, depth: int) -> []rules.Value {
	blocks := make([dynamic]^rules.Array, s.scratch)
	for n in an { if n.array >= 0 { append(&blocks, &s.from.d.arrays[n.array]) } }
	out := make([dynamic]rules.Value, s.scratch)
	per_item := make([dynamic][]rules.Value, s.scratch)
	for count in s.hints.counts {
		if count > 6 { continue }
		for i in len(per_item) ..< count {
			have := make([dynamic]rules.Node_Index, s.scratch)
			for blk in blocks {
				if e := blk.prefix[i] if i < len(blk.prefix) else blk.items; e != rules.NONE { append(&have, e) }
			}
			if _, aerr := append(&per_item, fitting(s, have[:], depth + 1)); aerr != nil { return out[:] }
		}
		// Past the longest list of picks, a variant repeats an earlier one.
		variants := 1
		for picks in per_item[:count] {
			if len(picks) > 1 { variants = max(variants, min(len(picks) + 1, ARRAY_VARIANTS)) }
		}
		for variant in 0 ..< variants {
			items, ierr := make([]rules.Value, count, s.scratch)
			if ierr != nil { return out[:] }
			for picks, i in per_item[:count] {
				if len(picks) == 0 {
					items[i] = rules.Null{}
				} else {
					items[i] = picks[(i if variant == 1 else max(variant - 1, 0)) % len(picks)]
				}
			}
			s.budget -= len(items)
			append(&out, items)
		}
	}
	return out[:]
}

@(private = "file")
cand_objects :: proc(s: ^Search, an: []^rules.Node, depth: int) -> []rules.Value {
	blocks := object_blocks(s.from.d, an, s.scratch)
	names := make([dynamic]string, s.scratch)
	listed := make(map[string]int, 16, s.scratch)
	for blk in blocks {
		for m in blk.members {
			if m.name not_in listed {
				listed[m.name] = len(names)
				append(&names, m.name)
			}
		}
	}
	named := names_of_blocks(blocks[:], s.scratch)
	required := make([dynamic]string, s.scratch)
	for name in names {
		if required_in(blocks[:], named, name) { append(&required, name) }
	}
	s.cut ||= len(names) > MAX_LISTED || len(required) > MAX_LISTED
	resize(&names, min(len(names), MAX_LISTED))
	resize(&required, min(len(required), MAX_LISTED))
	kept := len(names)
	for name in s.hints.names {
		if at, seen := listed[name]; !seen || at >= kept {
			listed[name] = -1
			append(&names, name)
		}
	}
	append(&names, OTHER_NAME)
	base := make([dynamic]rules.Member_Value, s.scratch)
	for name in required {
		if picks := fitting(s, member_nodes(blocks[:], named, name, s.scratch), depth + 1); len(picks) > 0 {
			append(&base, rules.Member_Value{key = name, value = picks[0]})
		}
	}
	out := make([dynamic]rules.Value, s.scratch)
	append(&out, object_with(base[:], "", rules.Null{}, s.scratch))
	for name in names {
		picks := fitting(s, member_nodes(blocks[:], named, name, s.scratch), depth + 1)
		for v in picks[:min(4, len(picks))] {
			o := object_with(base[:], name, v, s.scratch)
			s.budget -= len(o)
			append(&out, o)
		}
	}
	return out[:]
}

@(private = "file")
object_with :: proc(base: []rules.Member_Value, name: string, value: rules.Value, scratch: runtime.Allocator) -> []rules.Member_Value {
	out := make([dynamic]rules.Member_Value, 0, len(base) + 1, scratch)
	for m in base {
		if m.key != name { append(&out, m) }
	}
	if name != "" { append(&out, rules.Member_Value{key = name, value = value}) }
	return out[:]
}
