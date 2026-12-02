// Record, block, leaf, scope, and fill emission helpers for `compile`.
package check

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private)
refuse_plan :: proc(b: ^Builder, kind: Error_Kind, keyword := "") {
	if b.err.kind == .None {
		b.err = {kind = kind, keyword = keyword}
	}
}

// Appends `v`, ending the compile with `No_Memory` when the allocator refuses. A list starts at two elements, since
// most compile lists stay short and the arenas keep every outgrown buffer.
@(private)
push_checked :: proc(b: ^Builder, list: ^[dynamic]$T, v: T) -> bool {
	v := v // a large `v` is passed by reference, and may point into the buffer the growth below frees
	if len(list) == cap(list) && reserve(list, max(2 * cap(list), 2)) != nil {
		refuse_plan(b, .No_Memory)
		return false
	}
	if _, err := append(list, v); err != nil {
		refuse_plan(b, .No_Memory)
		return false
	}
	return true
}

// Takes back what the last factor member's lists took, keeping the blocks for the next member.
@(private)
reset_member_lists :: proc(b: ^Builder) {
	mem.dynamic_arena_reset(b.member_arena)
}

// Stores `m[key] = v`, ending the compile with `No_Memory` when the allocator refuses.
@(private)
put_checked :: proc(b: ^Builder, m: ^map[$K]$V, key: K, v: V) -> bool {
	if _, err := map_insert(m, key, v); err != nil {
		refuse_plan(b, .No_Memory)
		return false
	}
	return true
}

@(private)
clone_slice :: proc(b: ^Builder, src: []$T, arena: runtime.Allocator) -> []T {
	if len(src) == 0 { return nil }
	out, err := make([]T, len(src), arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	copy(out, src)
	return out
}

@(private)
clone_str :: proc(b: ^Builder, arena: runtime.Allocator, s: string) -> string {
	if len(s) == 0 { return "" }
	cp, err := strings.clone(s, arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return ""
	}
	return cp
}

// Deep-clones a `rules.Value` (materializing any `Node_Ref` from a schema `tape.Document`) into `arena`.
@(private)
clone_value :: proc(b: ^Builder, v: rules.Value, arena, scratch: runtime.Allocator) -> rules.Value {
	Work :: struct {
		src: rules.Value,
		dst: ^rules.Value,
	}
	Group_Slot :: struct {
		key:  string,
		vals: [dynamic]rules.Value,
	}
	root_out: rules.Value
	stack := make([dynamic]Work, scratch)
	if !push_checked(b, &stack, Work{src = v, dst = &root_out}) { return {} }
	buf: [128]u8 = ---
	for len(stack) > 0 && b.err.kind == .None {
		w := pop(&stack)
		switch rules.value_kind(w.src) {
		case .Null:
			w.dst^ = rules.Null{}
		case .True:
			w.dst^ = true
		case .False:
			w.dst^ = false
		case .Number:
			txt, owned, ok := rules.value_number_text(w.src, buf[:], scratch)
			if !ok {
				refuse_plan(b, .No_Memory)
				return {}
			}
			w.dst^ = rules.Number_Text{text = clone_str(b, arena, txt)}
			if owned { delete(txt, scratch) }
		case .String:
			txt, owned, ok := rules.value_string(w.src, buf[:], scratch)
			if !ok {
				refuse_plan(b, .No_Memory)
				return {}
			}
			w.dst^ = clone_str(b, arena, txt)
			if owned { delete(txt, scratch) }
		case .Array:
			#partial switch av in w.src {
			case []rules.Value:
				out, err := make([]rules.Value, len(av), arena)
				if err != nil {
					refuse_plan(b, .No_Memory)
					return {}
				}
				w.dst^ = out
				for i := len(av) - 1; i >= 0; i -= 1 {
					if !push_checked(b, &stack, Work{src = av[i], dst = &out[i]}) { return {} }
				}
			case rules.Node_Ref:
				r := tape.Reader{doc = av.doc}
				it, p, cerr := tape.children(r, av.node, scratch)
				if cerr != nil {
					refuse_plan(b, .No_Memory)
					return {}
				}
				children := make([dynamic]tape.Node_Index, scratch)
				if p == .Found {
					for {
						_, ch, cp := tape.next_child(r, &it)
						if cp != .Found { break }
						if !push_checked(b, &children, ch) { break }
						}
						}
						tape.destroy_children(&it)
						if b.err.kind != .None { return {} }
				out, err := make([]rules.Value, len(children), arena)
				if err != nil {
					refuse_plan(b, .No_Memory)
					return {}
				}
				w.dst^ = out
				for i := len(children) - 1; i >= 0; i -= 1 {
					if !push_checked(b, &stack, Work{src = rules.Node_Ref{doc = av.doc, node = children[i]}, dst = &out[i]}) { return {} }
				}
			case:
				w.dst^ = nil
			}
		case .Object:
			#partial switch ov in w.src {
			case []rules.Member_Value:
				out, err := make([]rules.Member_Value, len(ov), arena)
				if err != nil {
					refuse_plan(b, .No_Memory)
					return {}
				}
				w.dst^ = out
				for i := len(ov) - 1; i >= 0; i -= 1 {
					out[i].key = clone_str(b, arena, ov[i].key)
					if !push_checked(b, &stack, Work{src = ov[i].value, dst = &out[i].value}) { return {} }
					}
			case rules.Node_Ref:
				r := tape.Reader{doc = ov.doc}
				it, p, cerr := tape.children(r, ov.node, scratch)
				if cerr != nil {
					refuse_plan(b, .No_Memory)
					return {}
				}
				is_group := ov.doc.format != nil && ov.doc.format.dups == .Group
				grouped := make([dynamic]Group_Slot, scratch)
				seen := make(map[string]int, 16, scratch)
				if p == .Found {
					for {
						k, val, cp := tape.next_child(r, &it, .Group if is_group else .Default)
						if cp != .Found { break }
						if k == tape.NO_NODE && it.keys_n == 0 { continue }
						kt := tape.cell_key(r, it) if (k == tape.NO_NODE && it.keys_n != 0) else ov.doc.nodes[k]
						key_str, key_owned, kok := doc_token_text(ov.doc, kt, scratch)
						if !kok {
							refuse_plan(b, .No_Memory)
							break
						}
						cloned_key := clone_str(b, arena, key_str)
						if key_owned { delete(key_str, scratch) }
						if b.err.kind != .None { break }
						ref := rules.Value(rules.Node_Ref{doc = ov.doc, node = val})
						if idx, dup := seen[cloned_key]; dup {
							if is_group {
								if !push_checked(b, &grouped[idx].vals, ref) { break }
							} else {
								grouped[idx].vals[0] = ref
							}
						} else {
							vl, verr := make([dynamic]rules.Value, 0, 1, scratch)
							if verr != nil {
								refuse_plan(b, .No_Memory)
								break
							}
							append(&vl, ref)
							if !push_checked(b, &grouped, Group_Slot{key = cloned_key, vals = vl}) || !put_checked(b, &seen, cloned_key, len(grouped) - 1) { break }
						}
					}
				}
				tape.destroy_children(&it)
				if b.err.kind != .None {
					return {}
				}
				out, err := make([]rules.Member_Value, len(grouped), arena)
				if err != nil {
					refuse_plan(b, .No_Memory)
					return {}
				}
				w.dst^ = out
				for i := len(grouped) - 1; i >= 0; i -= 1 {
					out[i].key = grouped[i].key
					if len(grouped[i].vals) == 1 {
						if !push_checked(b, &stack, Work{src = grouped[i].vals[0], dst = &out[i].value}) { return {} }
					} else {
						// XML `.Group` with 2+ repeated children -> virtual array of values.
						arr_out, aerr := make([]rules.Value, len(grouped[i].vals), arena)
						if aerr != nil {
							refuse_plan(b, .No_Memory)
							return {}
						}
						out[i].value = arr_out
						for j := len(grouped[i].vals) - 1; j >= 0; j -= 1 {
							if !push_checked(b, &stack, Work{src = grouped[i].vals[j], dst = &arr_out[j]}) { return {} }
						}
					}
				}
			case:
				w.dst^ = nil
			}
		}
	}
	return root_out
}

@(private)
block_of :: proc(b: ^Builder, count: int, key: Block_Key) -> (at: i32, fresh: bool) {
	if key.type != nil {
		if existing, ok := b.blocks[key]; ok { return existing, false }
	}
	at = i32(len(b.records))
	new_len := len(b.records) + count
	// `resize` grows to the exact length; double below 2048 and grow 1.5x above to keep compile linear with low peak overshoot.
	if new_len > cap(b.records) {
		c := cap(b.records)
		grow := max(2 * c, 16) if c < 2048 else c + c / 2
		room := max(new_len, grow)
		if reserve(&b.records, room) != nil || reserve(&b.meta, room) != nil || reserve(&b.uses, room) != nil {
			refuse_plan(b, .No_Memory)
			return -1, false
		}
	}
	if resize(&b.records, new_len) != nil || resize(&b.meta, new_len) != nil || resize(&b.uses, new_len) != nil {
		refuse_plan(b, .No_Memory)
		return -1, false
	}
	for i in int(at) ..< new_len {
		b.records[i] = Record{word = NO_KEY, meta = u32(i)}
		b.meta[i] = Meta{block = -1}
	}
	if key.type != nil && !put_checked(b, &b.blocks, key, at) { return -1, false }
	return at, true
}

@(private)
never :: proc(b: ^Builder, at: int) {
	b.records[at] = Record{word = NO_KEY, meta = u32(at), kind = .End}
	b.meta[at] = Meta{block = -1}
}

@(private)
known_struct :: proc(b: ^Builder, key: Block_Key, m: ^Meta) -> bool {
	at, ok := b.blocks[key]
	if !ok { return false }
	end := b.ends[at]
	m.block, m.members = at, end - at
	m.required_end, m.required_mask = b.meta[end].required_end, b.meta[end].required_mask
	return true
}

@(private)
struct_block :: proc(b: ^Builder, key: Block_Key, m: ^Meta, members: []rules.Member) -> i32 {
	n := len(members)
	at, _ := block_of(b, n + 1, key)
	if at < 0 { return -1 }
	end := int(at) + n
	if !put_checked(b, &b.ends, at, i32(end)) { return -1 }
	m.block, m.members = at, i32(n)
	never(b, end)
	req := make([dynamic]i32, b.tables)
	req_mask := u64(0)
	for x, i in members {
		if x.required {
			if !push_checked(b, &req, i32(i)) { return -1 }
			if i < 64 { req_mask |= u64(1) << uint(i) }
		}
	}
	b.meta[end].required = clone_slice(b, req[:], b.arena)
	b.meta[end].required_mask = req_mask
	m.required_mask = req_mask
	if len(req) > 0 {
		m.required_end = req[len(req) - 1] + 1
		b.meta[end].required_end = m.required_end
	}
	return at
}

@(private)
dynamic_ref_only :: proc "contextless" (n: ^rules.Node) -> bool {
	return n.dynamic_ref != nil && n.ref == nil && n.kinds == rules.EVERY_KIND && n.rules == {} && n.array < 0 && n.object < 0 && !n.has_enum && n.const_of == nil && len(n.any_of) == 0 && len(n.all_of) == 0 && len(n.one_of) == 0 && n.not == nil && n.cond == {} && n.unevaluated_items == nil && n.unevaluated_properties == nil
}

// Brent's cycle detection over a walk whose next state follows from the current one: `repeats` is true once a state
// comes round again, within about twice the walk's length, with no allocation.
@(private)
Walk_Cycle :: struct {
	mark:  u64,
	power: int,
	since: int,
}

@(private)
repeats :: proc "contextless" (c: ^Walk_Cycle, state: u64) -> bool {
	if c.power == 0 {
		c^ = {mark = state, power = 1}
		return false
	}
	if state == c.mark { return true }
	c.since += 1
	if c.since == c.power { c^ = {mark = state, power = 2 * c.power} }
	return false
}

// Follows pure `$ref` and `$dynamicRef`/`$recursiveRef` chains while updating `b.scope`. Returns `NONE` on a cycle.
@(private)
resolve_end :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, use: rules.Node_Index, step_words: ^[dynamic]string = nil) -> rules.Node_Index {
	if use == rules.NONE { return rules.NONE }
	cur := use
	walk: Walk_Cycle
	for cur != rules.NONE && int(cur) < len(d.nodes) {
		enter_scope(b, d, arena, cur)
		if repeats(&walk, u64(u32(cur)) | (u64(b.scope) << 32)) { return rules.NONE }
		n := &d.nodes[cur]
		if rules.ref_only(n) {
			if step_words != nil && !push_checked(b, step_words, rules.ref_keyword(n)) { return rules.NONE }
			cur = n.ref.?
			continue
		}
		if dynamic_ref_only(n) {
			if step_words != nil && !push_checked(b, step_words, rules.dynamic_keyword(n)) { return rules.NONE }
			cur = dynamic_target(b, d, n, n.dynamic_ref.?)
			continue
		}
		return cur
	}
	return rules.NONE
}

@(private)
resolve_end_ro :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, use: rules.Node_Index) -> rules.Node_Index {
	saved := b.scope
	defer b.scope = saved
	return resolve_end(b, d, arena, use)
}

@(private = "file")
static_site_of :: #force_inline proc "contextless" (site: []tape.Step) -> ([]tape.Step, bool) {
	if len(site) != 1 { return nil, false }
	p := &site[0]
	if p == &ADDITIONAL[0] { return ADDITIONAL[:], true }
	if p == &ITEMS[0] { return ITEMS[:], true }
	if p == &ADDITIONAL_ITEMS[0] { return ADDITIONAL_ITEMS[:], true }
	if p == &UNEVALUATED_PROPERTIES[0] { return UNEVALUATED_PROPERTIES[:], true }
	if p == &UNEVALUATED_ITEMS[0] { return UNEVALUATED_ITEMS[:], true }
	return nil, false
}

@(private)
fill_checked :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, at: int, use: rules.Node_Index, name: string, edge: rules.Rules, site: []tape.Step, bare := false, step := false) {
	saved_scope := b.scope
	clear(&b.resolve_words)
	_ = resolve_end(b, d, arena, use, &b.resolve_words)
	b.scope = saved_scope
	cloned_name := clone_str(b, arena, name)
	steps: []tape.Step
	if len(b.resolve_words) == 0 && len(site) == 0 {
		steps = nil
	} else if ro, is_ro := static_site_of(site); len(b.resolve_words) == 0 && is_ro {
		steps = ro
	} else {
		err: runtime.Allocator_Error
		steps, err = make([]tape.Step, len(site) + len(b.resolve_words), arena)
		if err != nil {
			refuse_plan(b, .No_Memory)
			return
		}
		copy(steps, site)
		if len(name) > 0 && len(site) == 2 {
			if v, is_nm := steps[1].(tape.Name); is_nm && raw_data(string(v)) == raw_data(name) {
				steps[1] = tape.Name(cloned_name)
			}
		}
		for w, i in b.resolve_words {
			steps[len(site) + i] = tape.Name(w)
		}
	}
	if _, ferr := append(&b.fills, Fill{
		at = i32(at),
		use = use,
		name = cloned_name,
		edge = edge,
		steps = steps,
		scope = saved_scope,
		nest = i32(b.nest),
		bare = bare,
		step = step,
	}); ferr != nil {
		refuse_plan(b, .No_Memory)
	}
}

@(private)
fill_pending :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator) {
	for len(b.fills) > 0 && b.err.kind == .None {
		fill_one(b, d, arena, pop(&b.fills))
	}
	clear(&b.fills)
	b.nest, b.scope = 0, 0
}

@(private, rodata)
ADDITIONAL := [1]tape.Step{tape.Name("additionalProperties")}
@(private, rodata)
ITEMS := [1]tape.Step{tape.Name("items")}
@(private, rodata)
ADDITIONAL_ITEMS := [1]tape.Step{tape.Name("additionalItems")}
@(private, rodata)
UNEVALUATED_PROPERTIES := [1]tape.Step{tape.Name("unevaluatedProperties")}
@(private, rodata)
UNEVALUATED_ITEMS := [1]tape.Step{tape.Name("unevaluatedItems")}

@(private = "file")
fill_one :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, x: Fill) {
	b.scope, b.nest = x.scope, int(x.nest)
	if b.nest >= MAX_FILL {
		refuse_plan(b, .Exceeded, "depth")
		return
	}
	b.nest += 1
	at, use, name, edge, bare := int(x.at), x.use, x.name, x.edge, x.bare
	node := resolve_end(b, d, arena, use)

	f := Record{word = NO_KEY, meta = u32(at), kind = .Checked}
	m := Meta{name = name, block = -1}
	u := Use{site = x.steps}
	if x.step {
		f.flags += {.Step}
	}
	if len(name) > 0 {
		k := hook.expected_key(name)
		f.word, f.head, f.tail = k.word, k.head, k.tail
	}

	if node != rules.NONE && !bare && holds(b, d, node, edge) {
		hk := block_key(nil, i32(node), b.scope)
		v_rec: i32
		if cached, ok := b.held[hk]; edge == {} && ok {
			u.applies, v_rec, u.factor, u.arr_factor = cached.applies, cached.verdict_rec, cached.factor, cached.arr_factor
		} else {
			u.applies, v_rec = checked_applies(b, d, arena, node, edge)
			u.factor = factor_of(b, d, arena, node, edge)
			u.arr_factor = array_factor_of(b, d, arena, node, edge)
			if edge == {} && b.err.kind == .None {
				put_checked(b, &b.held, hk, Held_Compiled{u.applies, v_rec, u.factor, u.arr_factor})
			}
		}
		if v_rec >= 0 && v_rec != i32(at) {
			u.verdict_rec = v_rec + 1
		}
		if len(u.applies) > 0 {
			f.flags += {.Held}
		}
		if u.factor != nil || u.arr_factor != nil {
			f.flags += {.Factored}
		}
	} else if node != rules.NONE {
		n := &d.nodes[node]
		f.rule_set = node_leaf(b, d, node, edge, arena, strip = true)
		if f.rule_set > 0 {
			l := &b.leaves[f.rule_set - 1]
			if l.min_members > 0 || l.max_members < max(u64) {
				f.flags += {.Counted}
			}
		}
		if .Object in n.kinds || n.object >= 0 {
			o := d.objects[n.object] if n.object >= 0 else rules.Object{additional = rules.NONE, keys = rules.NONE}
			if len(o.patterns) > 0 && n.object not_in b.inline { o.additional = rules.NONE }
			o.members, u.requires = dependent_members(b, arena, o)
			obj_key := block_key(typeid_of(rules.Object), n.object, b.scope)
			other := UNEVALUATED_PROPERTIES[:] if b.unevaluated[{0, n.object}] else ADDITIONAL[:]
			if !known_struct(b, obj_key, &m) && struct_block(b, obj_key, &m, o.members) >= 0 {
				checked_members(b, d, arena, m.block, o, other)
			}
			if m.required_end > 0 || len(u.requires) > 0 {
				f.flags += {.Required}
			}
			if o.additional != rules.NONE {
				u.additional = checked_block(b, d, arena, block_key(typeid_of(Maybe(rules.Object)), n.object, b.scope), nil, o.additional, other)
				add_end := resolve_end_ro(b, d, arena, o.additional)
				u.add_false = add_end != rules.NONE && d.nodes[add_end].kinds == {}
				f.flags += {.Has_Additional}
			}
			if p, inline := b.inline[n.object]; inline {
				site := [2]tape.Step{tape.Name("patternProperties"), tape.Name(p.expression)}
				u.pattern = checked_block(b, d, arena, block_key(typeid_of(rules.Pattern), n.object, b.scope), nil, p.node, site[:])
				u.regex = p.regex
				f.flags += {.Has_Additional}
			}
			saved_kscope := b.scope
			if keys := resolve_end(b, d, arena, o.keys); keys != rules.NONE && !holds(b, d, keys, {}) {
				u.keys = node_leaf(b, d, keys, {}, arena)
				if u.keys > 0 {
					f.flags += {.Has_Keys}
					if ks, has_ks := b.keys_sites[node]; has_ks { u.keys_site = ks }
				}
			}
			b.scope = saved_kscope
		}
		if .Array in n.kinds || n.array >= 0 {
			a := d.arrays[n.array] if n.array >= 0 else rules.Array{items = rules.NONE}
			rest := UNEVALUATED_ITEMS[:] if b.unevaluated[{1, n.array}] else ADDITIONAL_ITEMS[:] if a.tuple else ITEMS[:]
			u.items = checked_block(b, d, arena, block_key(typeid_of(rules.Array), n.array, b.scope), a.prefix, a.items, rest, "items" if a.tuple else "prefixItems")
			if len(a.prefix) > 0 || resolve_end_ro(b, d, arena, a.items) != rules.NONE {
				f.flags += {.Inside}
			}
		}
	}

	if m.block < 0 { m.block = b.p.nothing }
	if u.items == 0 { u.items = b.p.nothing }
	b.records[at], b.meta[at], b.uses[at] = f, m, u
}

@(private)
dependent_members :: proc(b: ^Builder, arena: runtime.Allocator, o: rules.Object) -> ([]rules.Member, []Requires) {
	place :: proc(b: ^Builder, arena: runtime.Allocator, members: ^[dynamic]rules.Member, index: ^map[string]i32, name: string) -> (i32, bool) {
		if at, found := index[name]; found { return at, true }
		at := i32(len(members))
		if !push_checked(b, members, rules.Member{name = clone_str(b, arena, name), node = rules.NONE, only_required = true}) { return 0, false }
		return at, put_checked(b, index, name, at)
	}
	members := make([dynamic]rules.Member, b.tables)
	index: map[string]i32
	requires := make([dynamic]Requires, b.tables)
	for x in o.dependents {
		if len(x.required) == 0 { continue }
		if len(members) == 0 {
			index = make(map[string]i32, 16, b.tables)
			if _, err := append(&members, ..o.members); err != nil {
				refuse_plan(b, .No_Memory)
				return o.members, nil
			}
			for m, i in o.members {
				if m.name not_in index && !put_checked(b, &index, m.name, i32(i)) { return o.members, nil }
			}
		}
		wants, err := make([]i32, len(x.required), arena)
		if err != nil {
			refuse_plan(b, .No_Memory)
			return o.members, nil
		}
		trigger, ok := place(b, arena, &members, &index, x.name)
		r := Requires{trigger = trigger, wants = wants, keyword = "dependencies" if o.dependencies else "dependentRequired"}
		for name, i in x.required {
			if !ok { break }
			r.wants[i], ok = place(b, arena, &members, &index, name)
		}
		if !ok || !push_checked(b, &requires, r) { return o.members, nil }
	}
	if len(requires) == 0 { return o.members, nil }
	return members[:], clone_slice(b, requires[:], arena)
}

@(private)
checked_members :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, at: i32, o: rules.Object, other: []tape.Step) {
	for x, i in o.members {
		if x.only_required {
			fill_checked(b, d, arena, int(at) + i, o.additional, x.name, {}, other)
			continue
		}
		site := [2]tape.Step{tape.Name("properties"), tape.Name(x.name)}
		fill_checked(b, d, arena, int(at) + i, x.node, x.name, x.rules, site[:])
	}
}

// Moves `b.scope` into the scope a node of `node`'s resource opens: the resource's anchors that no enclosing scope binds
// yet bind in a scope of their own.
@(private)
enter_scope :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index) {
	if node == rules.NONE || len(d.anchors) == 0 { return }
	if len(b.scopes) == 0 && !push_checked(b, &b.scopes, Scope{resource = rules.NONE}) { return }
	if len(b.anchor_nodes) == 0 && !index_anchors(b, d) { return }
	resource := d.nodes[node].resource
	key := [2]i32{b.scope, i32(resource)}
	if entered, known := b.entered[key]; known {
		b.scope = entered
		return
	}
	fresh := false
	for x in d.anchors {
		if x.resource == resource && !scope_bound(b, x.name) {
			fresh = true
			break
		}
	}
	if fresh {
		at := -1
		for x, i in b.scopes {
			if x.outer == b.scope && x.resource == resource {
				at = i
				break
			}
		}
		if at < 0 {
			if !push_checked(b, &b.scopes, Scope{b.scope, resource}) { return }
			at = len(b.scopes) - 1
		}
		if !put_checked(b, &b.entered, key, i32(at)) { return }
		b.scope = i32(at)
	} else {
		put_checked(b, &b.entered, key, b.scope)
	}
}

@(private = "file")
index_anchors :: proc(b: ^Builder, d: ^rules.Description) -> bool {
	for x in d.anchors {
		if !put_checked(b, &b.anchor_nodes, Anchor_Key{x.name, x.resource}, x.node) { return false }
		if x.node not_in b.anchor_names && !put_checked(b, &b.anchor_names, x.node, x.name) { return false }
	}
	return true
}

@(private = "file")
scope_bound :: proc(b: ^Builder, name: string) -> bool {
	for at := b.scope; at != 0; at = b.scopes[at].outer {
		if (Anchor_Key{name, b.scopes[at].resource}) in b.anchor_nodes { return true }
	}
	return false
}

@(private)
dynamic_target :: proc(b: ^Builder, d: ^rules.Description, n: ^rules.Node, node: rules.Node_Index) -> rules.Node_Index {
	name, named := b.anchor_names[node]
	named &&= .Dynamic_Static not_in n.spelled
	target := node
	for at := b.scope; named && at != 0; at = b.scopes[at].outer {
		if found, ok := b.anchor_nodes[(Anchor_Key{name, b.scopes[at].resource})]; ok { target = found }
	}
	return target
}

@(private)
Node_Leaf :: struct {
	node:  rules.Node_Index,
	strip: bool,
}

@(private)
Edge_Leaf :: struct {
	using at: Node_Leaf,
	edge:     rules.Rules,
}

// The leaf of `node` under `edge`, without the `enum` and `const` an arm judges when `strip` and the node has them. A
// leaf depends on the node, the edge and the strip alone, so each is built once.
@(private)
node_leaf :: proc(b: ^Builder, d: ^rules.Description, node: rules.Node_Index, edge: rules.Rules, arena: runtime.Allocator, strip := false) -> i32 {
	n := &d.nodes[node]
	at := Node_Leaf{node, strip && arm_operands(n)}
	if edge == {} {
		if leaf, seen := b.node_leaves[at]; seen { return leaf }
	} else if leaf, seen := b.edge_leaves[{at, edge}]; seen {
		return leaf
	}
	judged := n^
	if at.strip { judged.has_enum, judged.enum_of, judged.const_of = false, nil, nil }
	leaf := checked_leaf(b, &judged, edge, arena)
	if b.err.kind != .None { return 0 }
	if edge == {} {
		put_checked(b, &b.node_leaves, at, leaf)
	} else {
		put_checked(b, &b.edge_leaves, Edge_Leaf{at, edge}, leaf)
	}
	return leaf
}

@(private)
checked_leaf :: proc(b: ^Builder, n: ^rules.Node, edge: rules.Rules, arena: runtime.Allocator) -> i32 {
	l, refused, oom := rules.leaf_of(n, edge, arena, &b.programs, b.tables, automaton = false)
	if refused != "" || oom != nil {
		refuse_plan(b, .No_Memory if oom != nil else .Unsupported, refused)
		return 0
	}
	if rules.trivial(&l) { return 0 }
	if !leaf_bytes(&b.leaf_key, l) {
		refuse_plan(b, .No_Memory)
		return 0
	}
	if at, seen := b.leaf_index[string(b.leaf_key[:])]; seen { return at }
	key, kerr := strings.clone(string(b.leaf_key[:]), b.tables)
	if kerr != nil {
		refuse_plan(b, .No_Memory)
		return 0
	}
	if !push_checked(b, &b.leaves, l) { return 0 }
	if !put_checked(b, &b.leaf_index, key, i32(len(b.leaves))) { return 0 }
	return i32(len(b.leaves))
}

// Writes into `out` the bytes that tell leaves apart: each field judging reads, a bound or divisor only when set, and
// each text after its length. Equal bytes are equal leaves. A leaf's pattern is the program `Builder.programs` keeps
// for its expression, so equal patterns are one pointer.
@(private)
leaf_bytes :: proc(out: ^[dynamic]u8, l: rules.Leaf) -> bool {
	put :: proc(out: ^[dynamic]u8, v: $T) -> bool {
		v := v
		_, err := append(out, ..mem.ptr_to_bytes(&v))
		return err == nil
	}
	text :: proc(out: ^[dynamic]u8, t: string) -> bool {
		if !put(out, len(t)) { return false }
		_, err := append(out, t)
		return err == nil
	}
	decimal :: proc(out: ^[dynamic]u8, d: rules.Decimal) -> bool {
		return put(out, d.point) && put(out, [2]bool{d.neg, d.wide_neg}) && text(out, d.head) && text(out, d.tail) && text(out, d.wide)
	}
	bound :: proc(out: ^[dynamic]u8, b: rules.Bound) -> bool {
		if !b.set { return put(out, false) }
		return put(out, [3]bool{b.set, b.exclusive, b.whole}) && put(out, b.int) && decimal(out, b.exact)
	}
	clear(out)
	ok := put(out, [4]bool{l.integer_spelled, l.has_enum, l.constant, l.fast}) && put(out, [2]rules.Kinds{l.kinds, l.plain})
	ok = ok && put(out, l.formats) && put(out, l.pattern) && put(out, [6]u64{l.min_length, l.max_length, l.min_items, l.max_items, l.min_members, l.max_members})
	ok = ok && bound(out, l.minimum) && bound(out, l.maximum) && put(out, l.multiple_of.set)
	if ok && l.multiple_of.set { ok = put(out, l.multiple_of.whole) && decimal(out, l.multiple_of.exact) }
	for k in l.enum_keys {
		ok = ok && text(out, k)
	}
	return ok
}

@(private)
checked_block :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, key: Block_Key, prefix: []rules.Node_Index, rest: rules.Node_Index, site: []tape.Step, word := "prefixItems") -> i32 {
	at, fresh := block_of(b, len(prefix) + 2, key)
	if !fresh { return at + 1 }
	never(b, int(at) + len(prefix) + 1)
	for x, i in prefix {
		steps := [2]tape.Step{tape.Name(word), tape.Index(i)}
		fill_checked(b, d, arena, int(at) + i, x, "", {}, steps[:], step = true)
	}
	fill_checked(b, d, arena, int(at) + len(prefix), rest, "", {}, site)
	return at + 1
}

