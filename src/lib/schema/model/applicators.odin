// JSON Schema applicator fragments, `unique` item checking, and `.One_Match` union verification,
// compiled to `check.Plan` and evaluated via `check.check_document`.
package model

import "base:runtime"
import "core:math"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"
import jschema "stury:lib/schema/schema"

// A token of the document of a schema fragment, as `gen.write_odin` emits it for `model.register_fragment`.
Fragment_Token :: struct { kind: tape.Token_Kind, text: string }

@(private)
Schema_Of :: struct { type: typeid, fragment: rules.Description }

register_schema :: proc(reg: ^Registry, T: typeid, fragment: ^rules.Description) -> runtime.Allocator_Error {
	if reg == nil || fragment == nil { return .Invalid_Argument }
	arena := reg_arena(reg)
	x := Schema_Of{type = T}
	x.fragment = rules.clone_description(fragment, arena, arena) or_return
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
Applied :: struct { schemas: []Schema_Of, unions: []typeid, judged: map[Judged_Key]^Judged, kept: mem.Dynamic_Arena, allocator: runtime.Allocator }
@(private)
Judged :: struct { plan: check.Plan }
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
	j.allocator = allocator
	j.judged = make(map[Judged_Key]^Judged, len(keys), allocator) or_return
	mem.dynamic_arena_init(&j.kept, allocator, allocator)
	kept_alloc := mem.dynamic_arena_allocator(&j.kept)
	j_owned := j
	defer if err != nil { judging_destroy(j_owned) }

	if len(unions_dyn) > 0 { j.unions = slice.clone(unions_dyn[:], allocator) or_return }
	if reg != nil && len(reg.schemas) > 0 {
		j.schemas = make([]Schema_Of, len(reg.schemas), allocator) or_return
		for &x, i in reg.schemas {
			j.schemas[i].type = x.type
			j.schemas[i].fragment = rules.clone_description(&x.fragment, kept_alloc, scratch) or_return
		}
	}
	for k in keys {
		if perr := pattern_beside_extra(j, plan, k.type, scratch); perr.kind != .None { return nil, perr }
		x := new(Judged, allocator) or_return
		if _, merr := map_insert(&j.judged, Judged_Key{k.type, k.unique}, x); merr != nil { free(x, allocator); return nil, merr }
		d := rules.description_init(scratch)
		d.root = 0
		build_judged_description(j, plan, k, &d, scratch) or_return
		cp, cerr := check.compile(&d, allocator)
		if cerr.kind != .None {
			if cerr.kind == .No_Memory { return nil, runtime.Allocator_Error.Out_Of_Memory }
			return nil, Model_Error{kind = map_rules_kind(cerr.kind), want = {k.type, cerr.keyword}}
		}
		x.plan = cp
	}
	for &tn in plan.nodes { if tn.type != nil { tn.judged = judged_of(j, tn.type, false) != nil || (tn.has_unique && judged_of(j, tn.type, true) != nil) } }
	for &si in plan.structs { for &sf in si.stream_fields { if sf.node >= 0 && plan.nodes[sf.node].judged { sf.flags -= {.Plain_Leaf} } } }
	return j, nil
}

@(private)
pattern_beside_extra :: proc(j: ^Applied, plan: ^Type_Plan, type: typeid, scratch: runtime.Allocator) -> Model_Error {
	si := find_struct_info(plan, type)
	if si == nil || si.capture_idx < 0 || plan.nodes[plan.nodes[si.capture_node].child].kind == .Value { return {} }
	for &x in j.schemas {
		if x.type != type { continue }
		ways, complete := rules.branches(&x.fragment, {x.fragment.root}, false, 64, scratch, scratch)
		if !complete { return {kind = .Unsupported, want = {type, "patternProperties"}} }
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
				sub: Reading
				reading_init(&sub, plan, d, .Load, j, d.allocator, scratch)
				root.one_of = desc_arms_of(&sub, u, !u.no_nil)
				if sub.failed { return sub.refusal if sub.refusal.kind != .None else runtime.Allocator_Error.Out_Of_Memory }
				break
			}
		}
	}
	frags := fragments_of(j, d, k.type, false, scratch) or_return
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
fragments_of :: proc(j: ^Applied, d: ^rules.Description, type: typeid, own := false, scratch: runtime.Allocator = {}) -> (roots: []rules.Node_Index, err: runtime.Allocator_Error) {
	if j == nil { return nil, nil }
	count := 0
	for x in j.schemas { if x.type == type { count += 1 } }
	if count == 0 { return nil, nil }
	roots = make([]rules.Node_Index, count, d.allocator) or_return
	sc := scratch if scratch.procedure != nil else d.allocator
	idx := 0
	for &x in j.schemas {
		if x.type == type {
			r, gerr := rules.graft(d, &x.fragment, own, sc)
			if gerr != nil {
				delete(roots, d.allocator)
				return nil, gerr
			}
			roots[idx] = r
			idx += 1
		}
	}
	return roots, nil
}

@(private)
judged_of :: proc(j: ^Applied, type: typeid, unique: bool, fallback := false) -> ^Judged {
	if j == nil { return nil }
	if hit := j.judged[{type, unique}]; hit != nil { return hit }
	return j.judged[{type, false}] if (fallback && unique) else nil
}

@(private)
judging_destroy :: proc(j: ^Applied) {
	if j == nil { return }
	a := j.allocator
	for _, x in j.judged { check.plan_destroy(&x.plan); free(x, a) }
	delete(j.judged); delete(j.schemas, a); delete(j.unions, a)
	mem.dynamic_arena_destroy(&j.kept)
	free(j, a)
}

@(private)
run_judged_on_doc :: proc(j: ^Judged, doc: ^tape.Document, node: tape.Node_Index, dups: tape.Duplicates, budget: tape.Budget, prefix_steps: []tape.Step, sink: ^Sink, first: ^Model_Error, oom: ^bool, exceeded: ^tape.Exceeded, allocator, scratch: runtime.Allocator, silent := false, secret := false) -> bool {
	if j == nil || doc == nil || uint(node) >= uint(len(doc.nodes)) { return true }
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
	return run_judged_on_doc(j, &sub_doc, tape.ROOT, dups, budget, prefix_steps, sink, first, oom, exceeded, allocator, scratch, silent, secret)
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
			s, owned, st := rules.number_text_ex(f.val, buf[:], scratch); defer if owned { delete(s, scratch) }
			if st == .Out_Of_Memory { return runtime.Allocator_Error.Out_Of_Memory }
			if st != .Ok { return Model_Error{kind = .Non_Finite} }
			emit(ctx, .Number, s) or_return
		case string: emit(ctx, .String, x) or_return
		case rules.Bytes:
			b64 := encode_base64(([]u8)(x), scratch) or_return
			defer delete(b64, scratch)
			emit(ctx, .String, b64) or_return
		case []rules.Value:
			emit(ctx, .Array, "", u64(len(x))) or_return; append(&stack, Frame{kind = .Close}) or_return
			for i := len(x) - 1; i >= 0; i -= 1 { append(&stack, Frame{kind = .Val, val = x[i]}) or_return }
		case []rules.Member_Value:
			emit(ctx, .Object, "", u64(len(x))) or_return; append(&stack, Frame{kind = .Close}) or_return
			for i := len(x) - 1; i >= 0; i -= 1 { append(&stack, Frame{kind = .Val, val = x[i].value}, Frame{kind = .Key, key = x[i].key}) or_return }
		case rules.Node_Ref:
			if x.doc == nil || uint(x.node) >= uint(len(x.doc.nodes)) {
				emit(ctx, .Null, "") or_return
			} else {
				when NEEDS_COUNT {
					if werr := write.tokens_of_counted(x.doc, x.node, ctx, take, scratch); werr != nil { return werr }
				} else {
					take3 :: #force_inline proc(w: ^W, k: write.Token_Kind, t: string) -> write.Error { return take(w, k, t, 0) }
					if werr := write.tokens_of(x.doc, x.node, ctx, take3, scratch); werr != nil { return werr }
				}
			}
		}
	}
	return nil
}
