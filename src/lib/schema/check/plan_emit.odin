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
	append(list, v)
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
clone_value :: proc(b: ^Builder, v: rules.Value, arena: runtime.Allocator) -> rules.Value {
	out, err := rules.clone_value(v, arena, b.tables)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return {}
	}
	return out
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
		if non_zero_reserve(&b.records, room) != nil || non_zero_reserve(&b.meta, room) != nil || reserve(&b.uses, room) != nil {
			refuse_plan(b, .No_Memory)
			return -1, false
		}
	}
	if non_zero_resize(&b.records, new_len) != nil || non_zero_resize(&b.meta, new_len) != nil || resize(&b.uses, new_len) != nil {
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

@(private = "file")
known_struct :: proc(b: ^Builder, key: Block_Key, m: ^Meta) -> bool {
	at, ok := b.blocks[key]
	if !ok { return false }
	end := b.ends[at]
	m.block, m.members = at, end - at
	m.required_end, m.required_mask = b.meta[end].required_end, b.meta[end].required_mask
	return true
}

@(private = "file")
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
fill_checked :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, at: int, use: rules.Node_Index, name: string, site: []tape.Step, bare := false, step := false) {
	saved_scope := b.scope
	clear(&b.resolve_words)
	node := resolve_end(b, d, use, &b.resolve_words)
	end_scope := b.scope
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
			if v, is_nm := steps[1].(tape.Name); is_nm && len(string(v)) == len(name) && raw_data(string(v)) == raw_data(name) {
				steps[1] = tape.Name(cloned_name)
			}
		}
		for w, i in b.resolve_words {
			steps[len(site) + i] = tape.Name(w)
		}
	}
	push_checked(b, &b.fills, Fill{
		at        = i32(at),
		use       = use,
		node      = node,
		end_scope = end_scope,
		name      = cloned_name,
		steps     = steps,
		nest      = i32(b.nest),
		bare      = bare,
		step      = step,
	})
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
@(private = "file", rodata)
ADDITIONAL_ITEMS := [1]tape.Step{tape.Name("additionalItems")}
@(private, rodata)
UNEVALUATED_PROPERTIES := [1]tape.Step{tape.Name("unevaluatedProperties")}
@(private, rodata)
UNEVALUATED_ITEMS := [1]tape.Step{tape.Name("unevaluatedItems")}

@(private = "file")
note_additional :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, obj_idx: i32, additional: rules.Node_Index, other: []tape.Step, f: ^Record, u: ^Use) {
	u.additional = checked_block(b, d, arena, block_key(typeid_of(Maybe(rules.Object)), obj_idx, b.scope), nil, additional, other)
	add_end := resolve_end_ro(b, d, additional)
	u.add_false = add_end != rules.NONE && d.nodes[add_end].kinds == {}
	f.flags += {.Has_Additional}
}

@(private = "file")
note_attr_block :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, n: ^rules.Node, at: i32) {
	if ao, has_attrs := rules.node_attributes(n); has_attrs {
		if ablk := compile_attr_block(b, d, arena, ao); ablk > 0 {
			_ = put_checked(b, &b.attr_blocks, at, ablk)
		}
	}
}

@(private = "file")
fill_one :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, x: Fill) {
	b.scope, b.nest = x.end_scope, int(x.nest)
	if b.nest >= MAX_FILL {
		refuse_plan(b, .Exceeded, "depth")
		return
	}
	b.nest += 1
	at, use, node, name, bare := int(x.at), x.use, x.node, x.name, x.bare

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

	if node != rules.NONE && !bare && holds(b, d, node) {
		hk := block_key(nil, i32(node), b.scope)
		v_rec: i32
		if cached, ok := b.held[hk]; ok {
			u.applies, v_rec, u.factor, u.arr_factor = cached.applies, cached.verdict_rec, cached.factor, cached.arr_factor
		} else {
			u.applies, v_rec = checked_applies(b, d, arena, node)
			u.factor = factor_of(b, d, arena, node)
			u.arr_factor = array_factor_of(b, d, arena, node)
			if b.err.kind == .None {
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
		if u.factor == nil || u.factor.attrs == 0 {
			note_attr_block(b, d, arena, &d.nodes[node], i32(at))
		}
	} else if node != rules.NONE {
		n := &d.nodes[node]
		f.rule_set = node_leaf(b, d, node, arena, strip = true)
		if f.rule_set > 0 {
			l := &b.leaves[f.rule_set - 1]
			if l.min_members > 0 || l.max_members < max(u64) {
				f.flags += {.Counted}
			}
			if rules.leaf_id_role(l) != .None {
				b.p.has_xml_ids = true
				if !b.in_xml_type_registry && !(len(u.site) >= 2 && u.site[0] == tape.Name("attributes")) {
					b.p.has_xml_elem_ids = true
				}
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
				note_additional(b, d, arena, n.object, o.additional, other, &f, &u)
			}
			if p, inline := b.inline[n.object]; inline {
				site := [2]tape.Step{tape.Name("patternProperties"), tape.Name(p.expression)}
				u.pattern = checked_block(b, d, arena, block_key(typeid_of(rules.Pattern), n.object, b.scope), nil, p.node, site[:])
				u.regex = p.regex
				f.flags += {.Has_Additional}
			}
			saved_kscope := b.scope
			if keys := resolve_end(b, d, o.keys); keys != rules.NONE && !holds(b, d, keys) {
				u.keys = node_leaf(b, d, keys, arena)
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
			if len(a.prefix) > 0 || resolve_end_ro(b, d, a.items) != rules.NONE {
				f.flags += {.Inside}
			}
		}
		note_attr_block(b, d, arena, n, i32(at))
		if len(b.obj_cms) > 0 && n.object >= 0 {
			note_obj_cm(b, n.object, i32(at))
		}
	}

	if m.block < 0 { m.block = b.p.nothing }
	if u.items == 0 { u.items = b.p.nothing }
	b.records[at], b.meta[at], b.uses[at] = f, m, u
	note_xml_rec_info(b, d, i32(at), use, node)
}

@(private = "file")
find_xml_type_for_node :: proc(b: ^Builder, d: ^rules.Description, idx: rules.Node_Index) -> (decl_type: i32, decl_bt: u8, flags: rules.Xsd_Type_Flags) {
	cur := idx
	walk: Walk_Cycle
	for cur != rules.NONE && int(cur) < len(d.nodes) {
		if repeats(&walk, u64(u32(cur))) { return 0, 0, flags }
		dn := &d.nodes[cur]
		flags += dn.xsd_type_flags
		if len(b.node_xml_type) > 0 {
			if ti, ok := b.node_xml_type[cur]; ok {
				return ti, dn.xsd_builtin, flags
			}
		}
		if dn.xsd_builtin > 0 {
			return 0, dn.xsd_builtin, flags
		}
		if ref, has_ref := dn.ref.?; has_ref {
			cur = ref
			continue
		}
		if len(dn.any_of) == 2 && dn.xsd_nillable {
			cur = dn.any_of[0]
			continue
		}
		break
	}
	return 0, 0, flags
}

@(private)
extract_xml_info :: proc(b: ^Builder, d: ^rules.Description, use, node: rules.Node_Index) -> (info: Xml_Rec_Info, has_info: bool) {
	nillable := false
	flags: rules.Xsd_Type_Flags
	decl_type := i32(0)
	decl_bt := u8(0)
	if use != rules.NONE && int(use) < len(d.nodes) {
		un := &d.nodes[use]
		nillable ||= un.xsd_nillable
		dt, dbt, df := find_xml_type_for_node(b, d, use)
		decl_type, decl_bt = dt, dbt
		flags += df
	}
	if node != rules.NONE && int(node) < len(d.nodes) {
		en := &d.nodes[node]
		nillable ||= en.xsd_nillable
		flags += en.xsd_type_flags
		if decl_type == 0 {
			dt, dbt, df := find_xml_type_for_node(b, d, node)
			decl_type = dt
			if decl_bt == 0 { decl_bt = dbt }
			flags += df
		} else if decl_bt == 0 {
			decl_bt = en.xsd_builtin
		}
	}
	if nillable { b.p.has_nillable = true }
	if .Abstract in flags { b.p.has_xml_abstract = true }
	if nillable || flags != {} || decl_type != 0 || decl_bt != 0 {
		return {
			nillable      = nillable,
			flags         = flags,
			declared_type = decl_type,
			declared_bt   = decl_bt,
		}, true
	}
	return {}, false
}

@(private = "file")
note_xml_rec_info :: proc(b: ^Builder, d: ^rules.Description, rec_at: i32, use, node: rules.Node_Index) {
	if info, has_info := extract_xml_info(b, d, use, node); has_info {
		_ = put_checked(b, &b.xml_rec_info, rec_at, info)
	}
}

@(private = "file", cold)
note_obj_cm :: #force_no_inline proc(b: ^Builder, obj: i32, rec_at: i32) {
	if cm_ref, has_cm := b.obj_cms[obj]; has_cm {
		_ = put_checked(b, &b.cm_blocks, rec_at, cm_ref)
	}
}

@(private = "file", cold)
clone_plan_wildcard :: proc(b: ^Builder, arena: runtime.Allocator, src: rules.Xml_Wildcard) -> rules.Xml_Wildcard {
	dst := src
	dst.ns_list = nil
	if len(src.ns_list) > 0 {
		sl, err := make([]string, len(src.ns_list), arena)
		if err != nil {
			refuse_plan(b, .No_Memory)
			return {}
		}
		for ns, i in src.ns_list {
			sl[i] = clone_str(b, arena, ns)
			if b.err.kind != .None { return {} }
		}
		dst.ns_list = sl
	}
	return dst
}

@(private, cold)
init_plan_content_models :: #force_no_inline proc(b: ^Builder, arena: runtime.Allocator, src: []rules.Xml_Content_Model) {
	b.obj_cms = make(map[i32]i32, len(src), b.tables)
	b.cm_blocks = make(map[i32]i32, 0, b.tables)
	cms, cerr := make([]rules.Xml_Content_Model, len(src), arena)
	if cerr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	for cm, i in src {
		dst := cm
		dst.particles = nil
		if len(cm.particles) > 0 {
			ps, perr := make([]rules.Xml_Particle, len(cm.particles), arena)
			if perr != nil {
				refuse_plan(b, .No_Memory)
				return
			}
			for pt, j in cm.particles {
				ps[j] = pt
				ps[j].wildcard.ns_list = nil
				if !pt.is_any {
					ps[j].name = clone_str(b, arena, pt.name)
					if b.err.kind != .None { return }
				} else {
					ps[j].wildcard = clone_plan_wildcard(b, arena, pt.wildcard)
					if b.err.kind != .None { return }
				}
			}
			dst.particles = ps
		}
		cms[i] = dst
		if !put_checked(b, &b.obj_cms, cm.object, i32(i) + 1) { return }
	}
	b.p.content_models = cms
}

@(private, cold)
init_plan_attr_wildcards :: #force_no_inline proc(b: ^Builder, arena: runtime.Allocator, src: []rules.Xml_Attr_Wildcard) {
	b.obj_attr_wcs = make(map[i32]i32, len(src), b.tables)
	b.attr_wc_blocks = make(map[i32]i32, 0, b.tables)
	wcs, werr := make([]rules.Xml_Wildcard, len(src), arena)
	if werr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	for aw, i in src {
		wcs[i] = clone_plan_wildcard(b, arena, aw.wildcard)
		if b.err.kind != .None { return }
		if !put_checked(b, &b.obj_attr_wcs, aw.object, i32(i) + 1) { return }
	}
	b.p.attr_wildcards = wcs
}

@(private = "file", cold)
xml_decl_record :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, node: rules.Node_Index) -> i32 {
	at, _ := block_of(b, 2, {})
	if at < 0 { return -1 }
	never(b, int(at) + 1)
	fill_checked(b, d, arena, int(at), node, "", nil)
	return -1 if b.err.kind != .None else at
}

@(private, cold)
compile_xml_global_decls :: #force_no_inline proc(
	b: ^Builder,
	d: ^rules.Description,
	arena: runtime.Allocator,
	src: []rules.Xml_Global_Decl,
	out: ^[]Xml_Global_Rec,
) {
	recs, rerr := make([]Xml_Global_Rec, len(src), arena)
	if rerr != nil {
		refuse_plan(b, .No_Memory)
		return
	}
	for gd, i in src {
		at := xml_decl_record(b, d, arena, gd.node)
		if at < 0 { return }
		nm := clone_str(b, arena, gd.name)
		if b.err.kind != .None { return }
		recs[i] = {name = nm, rec_idx = at}
	}
	out^ = recs
}

@(private, cold)
compile_xml_type_registry :: #force_no_inline proc(
	b: ^Builder,
	d: ^rules.Description,
	arena: runtime.Allocator,
	src: []rules.Xml_Type_Decl,
) {
	if len(src) == 0 { return }
	prev_reg := b.in_xml_type_registry
	defer b.in_xml_type_registry = prev_reg
	b.node_xml_type = make(map[rules.Node_Index]i32, len(src) * 2, b.tables)
	node_rec := make(map[rules.Node_Index]i32, len(src), b.tables)
	out, oerr := make([]Xml_Type_Info, len(src), arena)
	if oerr != nil {
		refuse_plan(b, .No_Memory)
		return
	}

	for td, i in src {
		rec_idx := i32(-1)
		if existing, has_ex := node_rec[td.node]; has_ex {
			rec_idx = existing
		} else {
			b.in_xml_type_registry = td.bt_id != 0
			at := xml_decl_record(b, d, arena, td.node)
			if at < 0 { return }
			fill_pending(b, d, arena)
			rec_idx = at
			if !put_checked(b, &node_rec, td.node, at) { return }
		}
		out[i] = {
			name         = clone_str(b, arena, td.name),
			rec_idx      = rec_idx,
			base_idx     = td.base_idx,
			base_builtin = td.base_builtin,
			bt_id        = td.bt_id,
			deriv        = td.deriv,
			flags        = td.flags,
		}
		if b.err.kind != .None { return }
		if td.node not_in b.node_xml_type && !put_checked(b, &b.node_xml_type, td.node, i32(i) + 1) { return }
	}
	b.p.xml_types = out
}

@(private = "file")
Attr_Block_Tag :: struct {}

@(private)
compile_attr_block :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, ao: i32) -> i32 {
	key := block_key(typeid_of(Attr_Block_Tag), ao, b.scope)
	at, fresh := block_of(b, 2, key)
	if !fresh { return at + 1 if at >= 0 else 0 }
	never(b, int(at) + 1)
	o := d.objects[ao]
	f := Record{word = NO_KEY, meta = u32(at), kind = .Checked}
	m := Meta{block = -1}
	u := Use{}
	obj_key := block_key(typeid_of(rules.Object), ao, b.scope)
	if !known_struct(b, obj_key, &m) && struct_block(b, obj_key, &m, o.members) >= 0 {
		for x, i in o.members {
			site := [2]tape.Step{tape.Name("attributes"), tape.Name(x.name)}
			fill_checked(b, d, arena, int(m.block) + i, x.node, x.name, site[:])
		}
	}
	if m.required_end > 0 { f.flags += {.Required} }
	if o.additional != rules.NONE {
		note_additional(b, d, arena, ao, o.additional, ADDITIONAL[:], &f, &u)
	}
	if len(b.obj_attr_wcs) > 0 {
		if wc_ref, has_wc := b.obj_attr_wcs[ao]; has_wc {
			_ = put_checked(b, &b.attr_wc_blocks, at, wc_ref)
		}
	}
	if m.block < 0 { m.block = b.p.nothing }
	u.items = b.p.nothing
	b.records[at], b.meta[at], b.uses[at] = f, m, u
	return at + 1
}

@(private = "file")
dependent_members :: proc(b: ^Builder, arena: runtime.Allocator, o: rules.Object) -> ([]rules.Member, []Requires) {
	place :: proc(b: ^Builder, arena: runtime.Allocator, members: ^[dynamic]rules.Member, index: ^map[string]i32, name: string) -> (i32, bool) {
		if at, found := index[name]; found { return at, true }
		at := i32(len(members))
		nm := clone_str(b, arena, name)
		if b.err.kind != .None { return 0, false }
		if !push_checked(b, members, rules.Member{name = nm, node = rules.NONE, only_required = true}) { return 0, false }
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

@(private = "file")
checked_members :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, at: i32, o: rules.Object, other: []tape.Step) {
	for x, i in o.members {
		if x.only_required {
			fill_checked(b, d, arena, int(at) + i, o.additional, x.name, other)
			continue
		}
		site := [2]tape.Step{tape.Name("properties"), tape.Name(x.name)}
		fill_checked(b, d, arena, int(at) + i, x.node, x.name, site[:])
	}
}

@(private)
checked_block :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, key: Block_Key, prefix: []rules.Node_Index, rest: rules.Node_Index, site: []tape.Step, word := "prefixItems") -> i32 {
	at, fresh := block_of(b, len(prefix) + 2, key)
	if !fresh { return at + 1 }
	never(b, int(at) + len(prefix) + 1)
	for x, i in prefix {
		steps := [2]tape.Step{tape.Name(word), tape.Index(i)}
		fill_checked(b, d, arena, int(at) + i, x, "", steps[:], step = true)
	}
	fill_checked(b, d, arena, int(at) + len(prefix), rest, "", site)
	return at + 1
}

