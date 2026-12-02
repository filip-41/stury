// JSON Schema applicator fragments, `unique` item checking, and `.One_Match` union verification,
// compiled to `check.Plan` and evaluated via `check.check_document`.
package model

import "base:runtime"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import jschema "stury:lib/schema/schema"

@(private)
Schema_Of :: struct { type: typeid, fragment: rules.Description }

@(private)
init_desc :: proc(d: ^rules.Description, alloc: runtime.Allocator) -> runtime.Allocator_Error {
	d.allocator, d.nodes.allocator, d.arrays.allocator, d.objects.allocator = alloc, alloc, alloc, alloc
	d.texts.allocator, d.anchors.allocator, d.bases.allocator = alloc, alloc, alloc
	d.names = make(map[rules.Node_Index]string, 4, alloc) or_return
	return nil
}

register_schema :: proc(reg: ^Registry, T: typeid, fragment: ^rules.Description) -> runtime.Allocator_Error {
	if fragment == nil { return .Invalid_Argument }
	x := Schema_Of{type = T}
	init_desc(&x.fragment, reg_arena(reg)) or_return
	x.fragment.root = graft(&x.fragment, fragment, true) or_return
	_, err := append(&reg.schemas, x)
	return err
}

// Adds the schema whose document `tokens` spell, as `write_odin` emits it, to the rules of `T`. The schema is read as
// Draft 2020-12, its formats asserting under `format_assert`.
register_fragment :: proc(reg: ^Registry, T: typeid, tokens: []Fragment_Token, format_assert := false, allocator := context.allocator) -> Error {
	tt: write.Token_Tape
	write.token_tape_start(&tt, false, 0, allocator) or_return
	defer write.token_tape_drop(&tt)
	for t in tokens { write.token_tape_take(&tt, t.kind, t.text) or_return }
	if !write.token_tape_done(&tt) { return Model_Error{kind = .Bad_Option, want = {text = "fragment"}} }
	doc := write.token_tape_document(&tt) or_return
	c, serr := jschema.compile_document(&doc, opts = {format_assert = format_assert, draft = .D2020_12}, allocator = allocator)
	if serr.kind != .None {
		defer jschema.error_destroy(&serr)
		if serr.kind == .No_Memory { return runtime.Allocator_Error.Out_Of_Memory }
		kind: Error_Kind = .Unsupported if serr.kind == .Unsupported else .Bad_Option if serr.kind == .Bad_Option else .Check_Failed
		ptr, op, wt := alloc_error_strings(allocator, serr.path, serr.keyword, serr.message) or_return
		return Model_Error{kind = kind, at = serr.at, pointer = ptr, operand = op, want = {text = wt}, owned = true}
	}
	defer jschema.destroy(c)
	register_schema(reg, T, c.description) or_return
	return nil
}

@(private)
clone_rules_value :: proc(v: rules.Value, arena, scratch: runtime.Allocator) -> (res: rules.Value, err: runtime.Allocator_Error) {
	Frame :: struct { src: rules.Value, dst: ^rules.Value }
	stack := make([dynamic]Frame, 0, 16, scratch) or_return; defer delete(stack)
	append(&stack, Frame{v, &res}) or_return
	buf: [128]u8 = ---
	for len(stack) > 0 {
		f := pop(&stack)
		switch x in f.src {
		case rules.Null, bool, i64, u64, f64: f.dst^ = x
		case nil:                             f.dst^ = rules.Null{}
		case rules.Number_Text:               f.dst^ = rules.Number_Text{strings.clone(x.text, arena) or_return}
		case string:                          f.dst^ = strings.clone(x, arena) or_return
		case []rules.Value:
			out := make([]rules.Value, len(x), arena) or_return; f.dst^ = out
			for i := len(x) - 1; i >= 0; i -= 1 { append(&stack, Frame{x[i], &out[i]}) or_return }
		case []rules.Member_Value:
			out := make([]rules.Member_Value, len(x), arena) or_return; f.dst^ = out
			for i := len(x) - 1; i >= 0; i -= 1 { out[i].key = strings.clone(x[i].key, arena) or_return; append(&stack, Frame{x[i].value, &out[i].value}) or_return }
		case rules.Node_Ref:
			if x.doc == nil || int(x.node) >= len(x.doc.nodes) { f.dst^ = rules.Null{}; continue }
			switch rules.value_kind(x) {
			case .Null:  f.dst^ = rules.Null{}
			case .False: f.dst^ = false
			case .True:  f.dst^ = true
			case .String, .Number:
				is_str := rules.value_kind(x) == .String
				s: string; owned, ok: bool
				if is_str { s, owned, ok = rules.value_string(x, buf[:], scratch) } else { s, owned, ok = rules.value_number_text(x, buf[:], scratch) }
				defer if owned { delete(s, scratch) }
				if !ok { if is_str { return nil, .Out_Of_Memory }; f.dst^ = rules.Null{}; continue }
				c := strings.clone(s, arena) or_return
				f.dst^ = rules.Value(c) if is_str else rules.Value(rules.Number_Text{c})
			case .Array:
				elems, aok := extract_array(x, scratch)
				if !aok { return nil, .Out_Of_Memory }
				out := make([]rules.Value, len(elems), arena) or_return; f.dst^ = out
				for i := len(elems) - 1; i >= 0; i -= 1 { append(&stack, Frame{elems[i], &out[i]}) or_return }
			case .Object:
				r := tape.Reader{doc = x.doc}
				ch, p, cerr := tape.children(r, x.node, scratch)
				if cerr != nil { return nil, cerr }
				defer tape.destroy_children(&ch)
				if p != .Found { f.dst^ = rules.Null{}; continue }
				list := make([dynamic]rules.Member_Value, arena)
				for {
					kn, vn, np := tape.next_child(r, &ch, .Last)
					if np != .Found { break }
					kc, kok := clone_token_text(x.doc, x.doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch), arena)
					if !kok { return nil, .Out_Of_Memory }
					append(&list, rules.Member_Value{kc, rules.Node_Ref{x.doc, vn}}) or_return
				}
				out := list[:]; f.dst^ = out
				for i := len(out) - 1; i >= 0; i -= 1 { append(&stack, Frame{out[i].value, &out[i].value}) or_return }
			}
		}
	}
	return res, nil
}

@(private)
graft :: proc(into, from: ^rules.Description, own: bool) -> (root: rules.Node_Index, err: runtime.Allocator_Error) {
	a := into.allocator
	nb, ab, ob := rules.Node_Index(len(into.nodes)), i32(len(into.arrays)), i32(len(into.objects))
	at :: proc(i, by: rules.Node_Index) -> rules.Node_Index { return i if i == rules.NONE else i + by }
	mat :: proc(i: Maybe(rules.Node_Index), by: rules.Node_Index) -> Maybe(rules.Node_Index) { x, has := i.?; return x + by if has else nil }
	lat :: proc(xs: []rules.Node_Index, by: rules.Node_Index, a: runtime.Allocator) -> (out: []rules.Node_Index, err: runtime.Allocator_Error) {
		if len(xs) == 0 { return nil, nil }
		out = make([]rules.Node_Index, len(xs), a) or_return
		for x, i in xs { out[i] = at(x, by) }
		return out, nil
	}
	tcopy :: proc(s: string, own: bool, a: runtime.Allocator) -> (string, runtime.Allocator_Error) { return strings.clone(s, a) if own && len(s) > 0 else s, nil }
	rcopy :: proc(r: rules.Rules, own: bool, a: runtime.Allocator) -> (rules.Rules, runtime.Allocator_Error) { if own { return clone_rules(r, a) }; return r, nil }
	vcopy :: proc(xs: []rules.Value, own: bool, a: runtime.Allocator) -> (out: []rules.Value, err: runtime.Allocator_Error) {
		if len(xs) == 0 { return nil, nil }
		out = make([]rules.Value, len(xs), a) or_return
		for x, i in xs { out[i] = clone_rules_value(x, a, a) or_return if own else x }
		return out, nil
	}

	for n in from.nodes {
		x := n
		x.array, x.object = n.array + ab if n.array >= 0 else -1, n.object + ob if n.object >= 0 else -1
		x.any_of, x.all_of, x.one_of = lat(n.any_of, nb, a) or_return, lat(n.all_of, nb, a) or_return, lat(n.one_of, nb, a) or_return
		x.enum_of, x.examples = vcopy(n.enum_of, own, a) or_return, vcopy(n.examples, own, a) or_return
		x.not, x.ref, x.dynamic_ref, x.resource = mat(n.not, nb), mat(n.ref, nb), mat(n.dynamic_ref, nb), at(n.resource, nb)
		x.cond = {mat(n.cond.test, nb), mat(n.cond.then, nb), mat(n.cond.other, nb)}
		x.unevaluated_items, x.unevaluated_properties = mat(n.unevaluated_items, nb), mat(n.unevaluated_properties, nb)
		x.rules = rcopy(n.rules, own, a) or_return
		x.description, x.title = tcopy(n.description, own, a) or_return, tcopy(n.title, own, a) or_return
		x.content_encoding, x.content_media_type = tcopy(n.content_encoding, own, a) or_return, tcopy(n.content_media_type, own, a) or_return
		if c, has := n.const_of.?; has && own { x.const_of = clone_rules_value(c, a, a) or_return }
		if d, has := n.default_of.?; has && own { x.default_of = clone_rules_value(d, a, a) or_return }
		append(&into.nodes, x) or_return
	}
	for arr in from.arrays {
		x := arr; x.prefix, x.items, x.contains = lat(arr.prefix, nb, a) or_return, at(arr.items, nb), mat(arr.contains, nb)
		append(&into.arrays, x) or_return
	}
	for o in from.objects {
		x := o; x.additional, x.keys, x.members, x.patterns, x.dependents = at(o.additional, nb), at(o.keys, nb), nil, nil, nil
		if len(o.members) > 0 {
			x.members = make([]rules.Member, len(o.members), a) or_return
			for m, i in o.members { x.members[i] = m; x.members[i].name = tcopy(m.name, own, a) or_return; x.members[i].node = at(m.node, nb); x.members[i].rules = rcopy(m.rules, own, a) or_return }
		}
		if len(o.patterns) > 0 {
			x.patterns = make([]rules.Pattern, len(o.patterns), a) or_return
			for p, i in o.patterns { x.patterns[i] = {tcopy(p.expression, own, a) or_return, at(p.node, nb)} }
		}
		if len(o.dependents) > 0 {
			x.dependents = make([]rules.Dependent, len(o.dependents), a) or_return
			for dep, i in o.dependents {
				reqs: []string
				if len(dep.required) > 0 { reqs = make([]string, len(dep.required), a) or_return; for req, k in dep.required { reqs[k] = tcopy(req, own, a) or_return } }
				x.dependents[i] = {tcopy(dep.name, own, a) or_return, reqs, mat(dep.node, nb)}
			}
		}
		append(&into.objects, x) or_return
	}
	for anc in from.anchors { append(&into.anchors, rules.Anchor{tcopy(anc.name, own, a) or_return, at(anc.resource, nb), at(anc.node, nb)}) or_return }
	if into.names == nil { into.names = make(map[rules.Node_Index]string, 4, a) or_return }
	for k, v in from.names { map_insert(&into.names, at(k, nb), tcopy(v, own, a) or_return) or_return }
	return at(from.root, nb), nil
}

@(private)
Applied :: struct { schemas: []Schema_Of, unions: []typeid, judged: map[Judged_Key]^Judged, kept: mem.Dynamic_Arena, kept_ready: bool, allocator: runtime.Allocator }
@(private)
Judged :: struct { type: typeid, unique: bool, plan: check.Plan }
@(private)
Judged_Key :: struct { type: typeid, unique: bool }

@(private)
judging_of :: proc(reg: ^Registry, plan: ^Type_Plan, allocator, scratch: runtime.Allocator) -> (j: ^Applied, err: Error) {
	unions_dyn := make([dynamic]typeid, scratch)
	if reg != nil { for u in reg.unions { if u.mode == .One_Match { append(&unions_dyn, u.type) or_return } } }
	probe := Applied{schemas = reg.schemas[:] if reg != nil else nil, unions = unions_dyn[:]}
	keys := judged_keys(&probe, plan, scratch) or_return
	if len(keys) == 0 { return nil, nil }

	j = new(Applied, allocator) or_return
	j.allocator, j.kept_ready = allocator, true
	j.judged = make(map[Judged_Key]^Judged, len(keys), allocator) or_return
	mem.dynamic_arena_init(&j.kept, allocator, allocator)
	kept_alloc := mem.dynamic_arena_allocator(&j.kept)
	defer if err != nil { judging_destroy(j); j = nil }

	if len(unions_dyn) > 0 { j.unions = slice.clone(unions_dyn[:], allocator) or_return }
	if reg != nil && len(reg.schemas) > 0 {
		j.schemas = make([]Schema_Of, len(reg.schemas), allocator) or_return
		for &x, i in reg.schemas {
			j.schemas[i].type = x.type
			init_desc(&j.schemas[i].fragment, kept_alloc) or_return
			j.schemas[i].fragment.root = graft(&j.schemas[i].fragment, &x.fragment, true) or_return
		}
	}
	for k in keys {
		if perr := pattern_beside_extra(j, plan, k.type, scratch); perr.kind != .None { return j, perr }
		x := new(Judged, allocator) or_return
		if _, merr := map_insert(&j.judged, Judged_Key{k.type, k.unique}, x); merr != nil { free(x, allocator); return j, merr }
		x.type, x.unique = k.type, k.unique
		d: rules.Description
		init_desc(&d, scratch) or_return
		build_judged_description(j, plan, k, &d, scratch) or_return
		cp, cerr := check.compile(&d, allocator)
		if cerr.kind != .None { return j, Model_Error{kind = map_rules_kind(cerr.kind), want = {k.type, cerr.keyword}} }
		x.plan = cp
	}
	for &tn in plan.nodes { if tn.type != nil { tn.judged = judged_of(j, tn.type, tn.has_unique) != nil || judged_of(j, tn.type, false) != nil } }
	for &si in plan.structs { for &sf in si.stream_fields { if sf.node >= 0 && plan.nodes[sf.node].judged { sf.flags -= {.Plain_Leaf} } } }
	return j, nil
}

@(private)
pattern_beside_extra :: proc(j: ^Applied, plan: ^Type_Plan, type: typeid, scratch: runtime.Allocator) -> Model_Error {
	si := find_struct_info(plan, type)
	if si == nil || si.capture_idx < 0 || plan.nodes[plan.nodes[si.capture_node].child].kind == .Value { return {} }
	for &x in j.schemas {
		if x.type != type { continue }
		ways, _ := rules.branches(&x.fragment, {x.fragment.root}, false, 64, scratch, scratch)
		for way in ways {
			for i in way { if o := x.fragment.nodes[i].object; o >= 0 && len(x.fragment.objects[o].patterns) > 0 { return {kind = .Unsupported, want = {type, "patternProperties"}} } }
		}
	}
	return {}
}

@(private)
judged_keys :: proc(j: ^Applied, plan: ^Type_Plan, scratch: runtime.Allocator) -> (res: []Judged_Key, err: runtime.Allocator_Error) {
	keys := make([dynamic]Judged_Key, scratch)
	add :: proc(keys: ^[dynamic]Judged_Key, k: Judged_Key) -> runtime.Allocator_Error { if !slice.contains(keys[:], k) { append(keys, k) or_return }; return nil }
	for &tn in plan.nodes {
		if tn.type == nil { continue }
		if tn.has_unique && tn.kind != .Maybe && tn.kind != .Ptr { add(&keys, {tn.type, true}) or_return }
		if judges(j, tn.type) { add(&keys, {tn.type, tn.has_unique}) or_return; if tn.has_unique { add(&keys, {tn.type, false}) or_return } }
	}
	for &si in plan.structs {
		for &f in si.fields {
			if .Has_Unique in f.flags {
				unwrapped, _ := unwrap_node(plan, f.node, .Not_Null in f.flags)
				if ut := plan.nodes[unwrapped].type; ut != nil { add(&keys, {ut, true}) or_return }
			}
		}
	}
	return keys[:], nil
}

@(private)
judges :: proc(j: ^Applied, type: typeid) -> bool {
	if j == nil { return false }
	for x in j.schemas { if x.type == type { return true } }
	return one_match(j, type)
}
@(private)
one_match :: proc(j: ^Applied, type: typeid) -> bool { return j != nil && slice.contains(j.unions, type) }

@(private)
build_judged_description :: proc(j: ^Applied, plan: ^Type_Plan, k: Judged_Key, d: ^rules.Description, scratch: runtime.Allocator) -> Error {
	root := rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, rules = {unique = k.unique}}
	append(&d.nodes, root) or_return
	if one_match(j, k.type) {
		for &tn in plan.nodes {
			if tn.type == k.type && tn.kind == .Union {
				u := &plan.unions[tn.union_idx]
				sub := Reading{plan = plan, d = d, direction = .Load, allocator = d.allocator, scratch = scratch, nodes = make(map[Desc_Use]rules.Node_Index, 16, scratch) or_return, shapes = make(map[i32]i32, 16, scratch) or_return}
				root.one_of = desc_arms_of(&sub, u, !u.no_nil)
				if sub.failed { return runtime.Allocator_Error.Out_Of_Memory }
				break
			}
		}
	}
	frags := fragments_of(j, d, k.type) or_return
	if len(frags) > 0 && (len(root.one_of) == 0 || len(d.nodes[frags[0]].one_of) == 0) {
		first := d.nodes[frags[0]]
		first.rules.unique ||= root.rules.unique
		first.any_of, first.enum_of, first.examples = slice.clone(first.any_of, d.allocator) or_return, slice.clone(first.enum_of, d.allocator) or_return, slice.clone(first.examples, d.allocator) or_return
		first.one_of = root.one_of if len(root.one_of) > 0 else (slice.clone(first.one_of, d.allocator) or_return)
		if len(first.all_of) > 0 || len(frags) > 1 {
			all_of := make([]rules.Node_Index, len(first.all_of) + len(frags) - 1, d.allocator) or_return
			copy(all_of, first.all_of); copy(all_of[len(first.all_of):], frags[1:]); first.all_of = all_of
		} else { first.all_of = nil }
		root = first
	} else { root.all_of = frags }
	d.nodes[0] = root
	return nil
}

@(private)
fragments_of :: proc(j: ^Applied, d: ^rules.Description, type: typeid) -> (roots: []rules.Node_Index, err: runtime.Allocator_Error) {
	if j == nil { return nil, nil }
	count := 0
	for x in j.schemas { if x.type == type { count += 1 } }
	if count == 0 { return nil, nil }
	roots = make([]rules.Node_Index, count, d.allocator) or_return
	idx := 0
	for &x in j.schemas { if x.type == type { roots[idx] = graft(d, &x.fragment, false) or_return; idx += 1 } }
	return roots, nil
}

@(private)
judged_of :: proc(j: ^Applied, type: typeid, unique: bool) -> ^Judged {
	if j == nil { return nil }
	return j.judged[{type, unique}]
}

@(private)
judging_destroy :: proc(j: ^Applied) {
	if j == nil { return }
	a := j.allocator
	for _, x in j.judged { check.plan_destroy(&x.plan); free(x, a) }
	delete(j.judged); delete(j.schemas, a); delete(j.unions, a)
	if j.kept_ready { mem.dynamic_arena_destroy(&j.kept) }
	free(j, a)
}

@(private)
run_judged_on_doc :: proc(j: ^Judged, doc: ^tape.Document, node: tape.Node_Index, dups: tape.Duplicates, budget: tape.Budget, prefix_steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, exceeded: ^tape.Exceeded, allocator, scratch: runtime.Allocator, silent := false, secret := false) -> bool {
	if j == nil || doc == nil || int(node) >= len(doc.nodes) { return true }
	return run_check_plan(&j.plan, doc, dups, budget, prefix_steps, sink, first, oom, exceeded, nil, allocator, scratch, .Wrong_Kind, silent, secret, node)
}

@(private)
run_judged_on_value :: proc(j: ^Judged, v: rules.Value, dups: tape.Duplicates, budget: tape.Budget, prefix_steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, exceeded: ^tape.Exceeded, allocator, scratch: runtime.Allocator, silent := false, secret := false) -> bool {
	if j == nil { return true }
	if ref, is_ref := v.(rules.Node_Ref); is_ref && ref.doc != nil { return run_judged_on_doc(j, ref.doc, ref.node, dups, budget, prefix_steps, sink, first, oom, exceeded, allocator, scratch, silent, secret) }
	tt: write.Token_Tape
	if write.token_tape_start(&tt, false, 0, scratch) != nil { oom^ = true; return false }
	defer write.token_tape_drop(&tt)
	if eerr := emit_rules_value_tokens(&tt, write.token_tape_take, v, scratch); eerr != nil {
		if me, is_me := eerr.(Model_Error); is_me { return record_failure(sink, first, oom, allocator, me.kind, 0, prefix_steps, "", me.want, silent, secret) }
		oom^ = true; return false
	}
	sub_doc, terr := write.token_tape_document(&tt); if terr != nil { oom^ = true; return false }
	return run_judged_on_subdoc(j, &sub_doc, dups, budget, prefix_steps, sink, first, oom, exceeded, allocator, scratch, silent, secret)
}

@(private)
run_judged_on_subdoc :: proc(j: ^Judged, sub_doc: ^tape.Document, dups: tape.Duplicates, budget: tape.Budget, prefix_steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, exceeded: ^tape.Exceeded, allocator, scratch: runtime.Allocator, silent := false, secret := false) -> bool {
	return run_check_plan(&j.plan, sub_doc, dups, budget, prefix_steps, sink, first, oom, exceeded, nil, allocator, scratch, .Wrong_Kind, silent, secret)
}

@(private)
run_check_plan :: proc(
	plan: ^check.Plan, sub_doc: ^tape.Document, dups: tape.Duplicates, budget: tape.Budget, prefix_steps: []tape.Step,
	sink: ^Sink, first: ^Model_Error, oom: ^bool, exceeded: ^tape.Exceeded, walk_err_out: ^tape.Error,
	allocator, scratch: runtime.Allocator, fallback_kind: Error_Kind, silent := false, secret := false, node := tape.ROOT,
) -> bool {
	chk_sink: check.Sink
	use_sink := sink != nil && !silent
	if use_sink { check.sink_init(&chk_sink, scratch) }
	defer check.sink_destroy(&chk_sink)

	res := check.check_document_node(sub_doc, node, plan, {dups = dups, budget = budget, scratch = scratch}, &chk_sink if use_sink else nil, scratch)
	defer check.result_destroy(&res)
	if res.valid { return true }
	if res.err.walk_err != nil {
		if exc, is_exc := res.err.walk_err.(tape.Exceeded); is_exc { if exceeded != nil { exceeded^ = exc }; return false }
		if _, is_oom := res.err.walk_err.(runtime.Allocator_Error); is_oom { oom^ = true; return false }
		if walk_err_out != nil { walk_err_out^ = res.err.walk_err; return false }
	}
	if res.err.kind == .No_Memory || chk_sink.oom { oom^ = true; return false }
	if res.err.kind == .Exceeded { if exceeded != nil { exceeded^ = {at = res.err.at, kind = .Steps} }; return false }

	steps, serr := make([dynamic]tape.Step, 0, len(prefix_steps) + 4, scratch)
	if serr != nil { oom^ = true; return false }
	defer delete(steps)

	errs := chk_sink.entries[:] if (use_sink && len(chk_sink.entries) > 0) else []check.Check_Error{res.err}
	for e in errs {
		k := map_rules_kind(e.kind)
		if k == .None { k = fallback_kind }
		clear(&steps)
		if len(prefix_steps) > 0 { if _, aerr := append(&steps, ..prefix_steps); aerr != nil { oom^ = true; return false } }
		if _, aerr := append(&steps, ..e.path); aerr != nil { oom^ = true; return false }
		if !record_failure(sink, first, oom, allocator, k, e.at, steps[:], e.expected, {text = e.keyword}, silent, secret) { break }
	}
	return false
}

@(private = "file")
emit_node_ref_counted :: proc(
	t: ^write.Tree, $TABLES: bool, ctx: ^$W,
	$take: proc(w: ^W, kind: write.Token_Kind, text: string, count: u64) -> write.Error,
) -> write.Error {
	for {
		st := write.tree_next(t, false, TABLES)
		if st.kind == .Done { break }
		if st.kind == .Close { take(ctx, .Close, "", 0) or_return; continue }
		if st.key != tape.NO_NODE || (TABLES && st.cell) {
			ktext: string
			kok: bool
			if st.key != tape.NO_NODE {
				ktext, kok = write.text_of(t, st.key)
			} else {
				ktext, kok = write.step_key_text(t, st)
			}
			if !kok { return t.err if t.err != nil else write.Refused{st.node, .No_Spelling} }
			take(ctx, .Key, ktext, 0) or_return
		}
		nd := t.nodes[st.node]
		switch nd.kind {
		case .Object, .Array:
			cnt := write.tree_open_count(t, st.node, nd)
			if cnt < 0 { return write.Refused{st.node, .Partial} }
			take(ctx, .Object if nd.kind == .Object else .Array, "", u64(cnt)) or_return
		case .Null:  take(ctx, .Null, "", 0) or_return
		case .True:  take(ctx, .True, "", 0) or_return
		case .False: take(ctx, .False, "", 0) or_return
		case .Number:
			nbuf: [write.NUMBER_ROOM]u8 = ---
			ntext, nok := write.number_text(t, st.node, &nbuf)
			if !nok { return t.err if t.err != nil else write.Refused{st.node, .No_Spelling} }
			take(ctx, .Number, ntext, 0) or_return
		case .Bytes:
			btext, bok := write.bytes_base64(t, st.node)
			if !bok { return t.err if t.err != nil else write.Refused{st.node, .No_Spelling} }
			take(ctx, .String, btext, 0) or_return
		case .String, .Plain:
			stext, sok := write.text_of(t, st.node)
			if !sok { return t.err if t.err != nil else write.Refused{st.node, .No_Spelling} }
			take(ctx, .String, stext, 0) or_return
		case .End:
		}
	}
	return t.err
}

@(private)
emit_rules_value_tokens :: proc(
	ctx: ^$W,
	$take: proc(w: ^W, kind: write.Token_Kind, text: string) -> write.Error,
	v: rules.Value,
	scratch: runtime.Allocator,
) -> Error {
	wrap :: #force_inline proc(w: ^W, k: write.Token_Kind, t: string, _: u64) -> write.Error { return take(w, k, t) }
	return emit_rules_value_tokens_counted(ctx, wrap, v, scratch, false)
}

@(private)
emit_rules_value_tokens_counted :: proc(
	ctx: ^$W,
	$take: proc(w: ^W, kind: write.Token_Kind, text: string, count: u64) -> write.Error,
	v: rules.Value,
	scratch: runtime.Allocator,
	$NEEDS_COUNT: bool,
) -> Error {
	Frame :: struct { kind: enum u8 { Val, Key, Close }, val: rules.Value, key: string }
	stack := make([dynamic]Frame, 0, 16, scratch) or_return; defer delete(stack)
	append(&stack, Frame{kind = .Val, val = v}) or_return
	emit :: #force_inline proc(ctx: ^W, k: write.Token_Kind, t: string, count: u64 = 0) -> Error { werr := take(ctx, k, t, count); return werr if werr != nil else nil }
	buf: [128]u8 = ---
	for len(stack) > 0 {
		f := pop(&stack)
		switch f.kind {
		case .Key:   emit(ctx, .Key, f.key) or_return; continue
		case .Close: emit(ctx, .Close, "") or_return; continue
		case .Val:
		}
		switch x in f.val {
		case rules.Null, nil: emit(ctx, .Null, "") or_return
		case bool:            emit(ctx, .True if x else .False, "") or_return
		case i64, u64, f64, rules.Number_Text:
			if fv, is_f64 := x.(f64); is_f64 && (math.is_nan(fv) || math.is_inf(fv, 0)) { return Model_Error{kind = .Non_Finite} }
			s, owned, ok := rules.value_number_text(f.val, buf[:], scratch); defer if owned { delete(s, scratch) }
			if !ok { return Model_Error{kind = .Non_Finite} }
			emit(ctx, .Number, s) or_return
		case string: emit(ctx, .String, x) or_return
		case []rules.Value:
			emit(ctx, .Array, "", u64(len(x))) or_return; append(&stack, Frame{kind = .Close}) or_return
			for i := len(x) - 1; i >= 0; i -= 1 { append(&stack, Frame{kind = .Val, val = x[i]}) or_return }
		case []rules.Member_Value:
			emit(ctx, .Object, "", u64(len(x))) or_return; append(&stack, Frame{kind = .Close}) or_return
			for i := len(x) - 1; i >= 0; i -= 1 { append(&stack, Frame{kind = .Val, val = x[i].value}, Frame{kind = .Key, key = x[i].key}) or_return }
		case rules.Node_Ref:
			if x.doc == nil || int(x.node) >= len(x.doc.nodes) {
				emit(ctx, .Null, "") or_return
			} else {
				when NEEDS_COUNT {
					t: write.Tree
					tframes: write.Tree_Frames = ---
					if terr := write.tree_start(&t, x.doc, {node = x.node}, {}, scratch, tframes[:]); terr != nil { return terr }
					defer write.tree_end(&t)
					nerr := emit_node_ref_counted(&t, true, ctx, take) if write.tree_tables(&t) else emit_node_ref_counted(&t, false, ctx, take)
					if nerr != nil { return nerr }
				} else {
					take3 :: #force_inline proc(w: ^W, k: write.Token_Kind, t: string) -> write.Error { return take(w, k, t, 0) }
					if werr := write.tokens_of(x.doc, x.node, ctx, take3, scratch); werr != nil { return werr }
				}
			}
		}
	}
	return nil
}
