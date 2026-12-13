// Compile-time held-applicator (`Apply`) definitions and compilation (`holds`, `arm_record`, `checked_applies`).
package check

import "base:runtime"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
Apply_Kind :: enum u8 {
	Own,
	Ref,
	All,
	Any,
	One,
	Not,
	If,
	Dependent,
	Patterns,
	Names,
	Contains,
	Unique,
	Keys,
	Const,
	Enum,
	Unevaluated_Properties,
	Unevaluated_Items,
}

@(private)
Apply_Pattern :: struct {
	expression: string,
	regex:      ^regex.Regex,
	record:     i32,
}

@(private)
Apply_Dependent :: struct {
	name:    string,
	record:  i32,
	keyword: string,
}

@(private)
Apply :: struct {
	kind:          Apply_Kind,
	keyword:       string,
	record:        i32,
	arms:          []i32,
	test:          i32,
	then_rec:      i32,
	else_rec:      i32,
	patterns:      []Apply_Pattern,
	named:         map[string]struct{},
	additional:    i32,
	dependents:    []Apply_Dependent,
	min_contains:  u64,
	max_contains:  u64,
	extra:         struct #raw_union {
		operands: []rules.Value,
		keys:     []rules.Key_Constraint,
	},
	evals:         ^Static_Eval,
}

@(private)
arm_operands :: proc "contextless" (n: ^rules.Node) -> bool {
	if c, has := n.const_of.?; has {
		if k := rules.value_kind(c); k == .Object || k == .Array { return true }
	}
	if n.has_enum {
		for v in n.enum_of {
			if k := rules.value_kind(v); k == .Object || k == .Array { return true }
		}
	}
	return false
}

// Follows the `propertyNames` chain as a loop. A chain that comes round to a schema already seen holds nothing.
@(private)
holds :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index) -> bool {
	saved_scope := b.scope
	defer b.scope = saved_scope
	walk: Walk_Cycle
	cur := node
	for cur != rules.NONE {
		if repeats(&walk, u64(u32(cur)) | (u64(b.scope) << 32)) { return false }
		n := &d.nodes[cur]
		if len(n.all_of) > 0 || len(n.any_of) > 0 || len(n.one_of) > 0 || n.not != nil || (n.cond.test != nil && (n.cond.then != nil || n.cond.other != nil)) || n.ref != nil || n.dynamic_ref != nil || n.unevaluated_items != nil || n.unevaluated_properties != nil || n.rules.unique || arm_operands(n) {
			return true
		}
		if n.array >= 0 && (d.arrays[n.array].contains != nil || len(d.arrays[n.array].keys) > 0) { return true }
		if n.object < 0 { return false }
		o := &d.objects[n.object]
		if len(o.patterns) > 0 && n.object not_in b.inline { return true }
		for dep in o.dependents {
			if dep.node != nil { return true }
		}
		cur = resolve_end(b, d, b.arena, o.keys)
	}
	return false
}

@(private = "file")
site_hash :: proc "contextless" (site: []tape.Step) -> u64 {
	if len(site) == 0 { return 0 }
	h := u64(0x9E3779B97F4A7C15)
	for s in site {
		#partial switch v in s {
		case tape.Name:  h = (h ~ u64(tape.text_hash(transmute([]u8)string(v))) ~ 1) * 0xBF58476D1CE4E5B9
		case tape.Index: h = (h ~ u64(v) ~ 2) * 0xBF58476D1CE4E5B9
		}
	}
	return h
}

// Allocates (or reuses via `b.arm_cache` for cyclic `$ref`s) a standalone `Checked` record for an arm's subschema.
@(private)
arm_record :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index, site: []tape.Step, bare := false) -> i32 {
	cache_key := Arm_Key{node = node, scope = b.scope, bare = bare, site_tag = site_hash(site)}
	if existing, ok := b.arm_cache[cache_key]; ok { return existing }
	at, _ := block_of(b, 2, {})
	if at < 0 { return 0 }
	if !put_checked(b, &b.arm_cache, cache_key, at) { return 0 }
	never(b, int(at) + 1)
	fill_checked(b, d, arena, int(at), node, "", site, bare = bare)
	return at
}

// Compiles `Use.applies` (full errors mode) and optional conjoined `verdict_rec` (`-1` for none) for held node `node`.
@(private)
checked_applies :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index) -> (applies: []Apply, verdict_rec: i32) {
	push_ref :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, list: ^[dynamic]Apply, target: rules.Node_Index, kw: string) {
		site := [1]tape.Step{tape.Name(kw)}
		saved := b.scope
		enter_scope(b, d, arena, target)
		rec := arm_record(b, d, arena, target, site[:])
		b.scope = saved
		push_checked(b, list, Apply{kind = .Ref, keyword = kw, record = rec})
	}
	push_arms :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, list: ^[dynamic]Apply, kind: Apply_Kind, kw: string, nodes: []rules.Node_Index) -> bool {
		if len(nodes) == 0 { return true }
		arms, err := make([]i32, len(nodes), arena)
		if err != nil {
			refuse_plan(b, .No_Memory)
			return false
		}
		for a, i in nodes {
			site := [2]tape.Step{tape.Name(kw), tape.Index(i)}
			arms[i] = arm_record(b, d, arena, a, site[:])
		}
		push_checked(b, list, Apply{kind = kind, keyword = kw, arms = arms})
		return true
	}

	n := &d.nodes[node]
	list := make([dynamic]Apply, b.tables)

	if has_own_keywords(b, d, n) {
		push_checked(b, &list, Apply{kind = .Own, record = arm_record(b, d, arena, node, nil, bare = true)})
	}
	if r, has := n.ref.?; has { push_ref(b, d, arena, &list, r, rules.ref_keyword(n)) }
	if dr, has := n.dynamic_ref.?; has {
		push_ref(b, d, arena, &list, dynamic_target(b, d, n, dr), rules.dynamic_keyword(n))
	}
	if !push_arms(b, d, arena, &list, .All, "allOf", n.all_of) || !push_arms(b, d, arena, &list, .Any, "anyOf", n.any_of) || !push_arms(b, d, arena, &list, .One, "oneOf", n.one_of) {
		return nil, -1
	}
	if nt, has := n.not.?; has {
		site := [1]tape.Step{tape.Name("not")}
		push_checked(b, &list, Apply{kind = .Not, keyword = "not", record = arm_record(b, d, arena, nt, site[:])})
	}
	if test, has := n.cond.test.?; has && (n.cond.then != nil || n.cond.other != nil) {
		if_s, th_s, el_s := [1]tape.Step{tape.Name("if")}, [1]tape.Step{tape.Name("then")}, [1]tape.Step{tape.Name("else")}
		then_rec := arm_record(b, d, arena, n.cond.then.?, th_s[:]) if n.cond.then != nil else -1
		else_rec := arm_record(b, d, arena, n.cond.other.?, el_s[:]) if n.cond.other != nil else -1
		push_checked(b, &list, Apply{kind = .If, keyword = "if", test = arm_record(b, d, arena, test, if_s[:]), then_rec = then_rec, else_rec = else_rec})
	}
	if n.object >= 0 {
		o := &d.objects[n.object]
		if len(o.patterns) > 0 && n.object not_in b.inline {
			pats, perr := make([]Apply_Pattern, len(o.patterns), arena)
			if perr != nil {
				refuse_plan(b, .No_Memory)
				return nil, -1
			}
			for p, i in o.patterns {
				re, rerr := rules.program_of(&b.programs, p.expression, arena, b.tables, automaton = false)
				if rerr.kind != .None {
					refuse_plan(b, .No_Memory if rerr.kind == .Memory else .Unsupported, "patternProperties")
					return nil, -1
				}
				expr := clone_str(b, arena, p.expression)
				site := [2]tape.Step{tape.Name("patternProperties"), tape.Name(expr)}
				pats[i] = {expression = expr, regex = re, record = arm_record(b, d, arena, p.node, site[:])}
			}
			named := make(map[string]struct{}, len(o.members), arena)
			for m in o.members {
				if m.only_required { continue }
				if _, err := map_insert(&named, clone_str(b, arena, m.name), struct{}{}); err != nil { refuse_plan(b, .No_Memory) }
			}
			add_rec := i32(-1)
			if o.additional != rules.NONE {
				site := UNEVALUATED_PROPERTIES[:] if b.unevaluated[{0, n.object}] else ADDITIONAL[:]
				add_rec = arm_record(b, d, arena, o.additional, site)
			}
			push_checked(b, &list, Apply{kind = .Patterns, keyword = "patternProperties", patterns = pats, named = named, additional = add_rec})
		}
		deps := make([dynamic]Apply_Dependent, b.tables)
		kw := "dependencies" if o.dependencies else "dependentSchemas"
		for dep in o.dependents {
			if dn, has := dep.node.?; has {
				nm := clone_str(b, arena, dep.name)
				site := [2]tape.Step{tape.Name(kw), tape.Name(nm)}
				push_checked(b, &deps, Apply_Dependent{name = nm, record = arm_record(b, d, arena, dn, site[:]), keyword = kw})
			}
		}
		if len(deps) > 0 {
			push_checked(b, &list, Apply{kind = .Dependent, keyword = kw, dependents = clone_slice(b, deps[:], arena)})
		}
		saved_ks := b.scope
		keys := resolve_end(b, d, arena, o.keys)
		b.scope = saved_ks
		if keys != rules.NONE && holds(b, d, keys) {
			site := [1]tape.Step{tape.Name("propertyNames")}
			push_checked(b, &list, Apply{kind = .Names, keyword = "propertyNames", record = arm_record(b, d, arena, o.keys, site[:])})
		}
	}
	if n.array >= 0 {
		a := &d.arrays[n.array]
		if c, has := a.contains.?; has {
			site := [1]tape.Step{tape.Name("contains")}
			push_checked(b, &list, Apply{
				kind = .Contains,
				keyword = "contains",
				record = arm_record(b, d, arena, c, site[:]),
				min_contains = a.min_contains.? or_else 1,
				max_contains = a.max_contains.? or_else max(u64),
			})
		}
		if len(a.keys) > 0 {
			ckeys, kerr := make([]rules.Key_Constraint, len(a.keys), arena)
			if kerr != nil {
				refuse_plan(b, .No_Memory)
				return nil, -1
			}
			for kc, ki in a.keys {
				ckeys[ki].primary = kc.primary
				if len(kc.members) > 0 {
					ms, merr := make([]string, len(kc.members), arena)
					if merr != nil {
						refuse_plan(b, .No_Memory)
						return nil, -1
					}
					for mn, mi in kc.members {
						ms[mi] = clone_str(b, arena, mn)
					}
					ckeys[ki].members = ms
				}
			}
			push_checked(b, &list, Apply{kind = .Keys, keyword = "uniqueKeys", extra = {keys = ckeys}})
		}
	}
	if n.rules.unique {
		push_checked(b, &list, Apply{kind = .Unique, keyword = "uniqueItems"})
	}
	if arm_operands(n) {
		if c, has := n.const_of.?; has {
			ops, err := make([]rules.Value, 1, arena)
			if err != nil {
				refuse_plan(b, .No_Memory)
				return nil, -1
			}
			ops[0] = clone_value(b, c, arena, b.tables)
			push_checked(b, &list, Apply{kind = .Const, keyword = "const", extra = {operands = ops}})
		}
		if n.has_enum {
			ops, err := make([]rules.Value, len(n.enum_of), arena)
			if err != nil {
				refuse_plan(b, .No_Memory)
				return nil, -1
			}
			for v, i in n.enum_of {
				ops[i] = clone_value(b, v, arena, b.tables)
			}
			push_checked(b, &list, Apply{kind = .Enum, keyword = "enum", extra = {operands = ops}})
		}
	}
	if up, has := n.unevaluated_properties.?; has {
		push_checked(b, &list, Apply{kind = .Unevaluated_Properties, keyword = "unevaluatedProperties", record = arm_record(b, d, arena, up, UNEVALUATED_PROPERTIES[:]), evals = static_evaluates(b, arena, evaluates(b, d, arena, node, skip_own_uneval = true))})
	}
	if ui, has := n.unevaluated_items.?; has {
		push_checked(b, &list, Apply{kind = .Unevaluated_Items, keyword = "unevaluatedItems", record = arm_record(b, d, arena, ui, UNEVALUATED_ITEMS[:]), evals = static_evaluates(b, arena, evaluates(b, d, arena, node, skip_own_uneval = true))})
	}

	applies = clone_slice(b, list[:], arena)
	verdict_rec = -1
	if conj := conjoin_verdict(b, d, arena, b.tables, node); conj != rules.NONE {
		verdict_rec = arm_record(b, d, arena, conj, nil)
	}
	return applies, verdict_rec
}

@(private = "file")
has_own_keywords :: proc(b: ^Builder, d: ^rules.Description, n: ^rules.Node) -> bool {
	if n.kinds != rules.EVERY_KIND || n.integer_spelled || n.xsd_calendar || (!arm_operands(n) && (n.has_enum || n.const_of != nil)) {
		return true
	}
	r := n.rules
	if r.minimum != "" || r.maximum != "" || r.multiple_of != "" || r.pattern != "" || (r.assert_format && !r.format_foreign && rules.format_of(r.format) != .None) || r.min_length > 0 || r.max_length != nil || r.min_items > 0 || r.max_items != nil || r.min_members > 0 || r.max_members != nil {
		return true
	}
	if n.array >= 0 && (len(d.arrays[n.array].prefix) > 0 || d.arrays[n.array].items != rules.NONE) {
		return true
	}
	if n.object >= 0 {
		o := &d.objects[n.object]
		if len(o.members) > 0 || o.additional != rules.NONE || o.keys != rules.NONE || n.object in b.inline {
			return true
		}
		for dep in o.dependents {
			if len(dep.required) > 0 { return true }
		}
	}
	if n.attributes > 0 { return true }
	return false
}
