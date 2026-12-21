package markup

import "base:intrinsics"
import "base:runtime"
import "core:time"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"

// Container decoders for markup unmarshaling: structs, attributes, lists/slices/arrays, maps, and bit sets.

@(private)
fill_doc_struct :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Struct, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if !typed.is_plain_struct(info) { return tape.Bad_Option{"type"} }
	v, ok := group_take(cx, fr)
	if !ok { return nil }
	sp := get_struct_plan(cx, fr.ti, info) or_return
	_, err := fill_struct_node(cx, fr, sp, v, stack)
	return err
}

@(private = "file", cold)
check_refuse_dups :: #force_no_inline proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, v: tape.Node_Index) -> tape.Error {
	for b in cx.buckets {
		fp := &sp.fields[b.field_idx]
		if .List in fp.flags { continue }
		if b.count > 1 {
			fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(b.name)))
			return tape.Fault{at = b.dup_lo, rules = cx.cfg.rules, kind = .Duplicate_Key}
		}
		if .Attribute in cx.doc.present {
			for af in tape.facts_of(cx.doc, v) {
				if af.kind != .Attribute { continue }
				kt, _ := tape.attribute(cx.doc, af)
				aname := string(cx.doc.src[kt.lo:][:kt.n])
				if tape.text_decodes(kt) || .Held in cx.doc.flags {
					kerr: runtime.Allocator_Error
					aname, _, kerr = read_key_slow(cx, &kt)
					if kerr != nil { return kerr }
				}
				if len(aname) == 0 && cx.bad_text { return bad_text_err() }
				if aname == b.name {
					fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(b.name)))
					return tape.Fault{at = b.dup_lo, rules = cx.cfg.rules, kind = .Duplicate_Key}
				}
			}
		}
	}
	return nil
}

@(private = "file")
find_field_hinted :: #force_inline proc "contextless" (sp: ^Struct_Plan, name: string, hint: ^int) -> int {
	h := hint^
	if uint(h) < uint(len(sp.fields)) && sp.fields[h].name == name {
		hint^ = h + 1
		return h
	}
	fi := plan_find_field(sp, name)
	if fi >= 0 { hint^ = fi + 1 }
	return fi
}

@(private = "file")
fill_struct_node :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, v: tape.Node_Index, stack: ^[dynamic]Doc_Frame) -> (need_stack: bool, err: tape.Error) {
	nfields := len(sp.fields)
	node := cx.doc.nodes[v]
	seen: Seen_Fields
	if nfields > 64 { seen.hi = make([]bool, nfields - 64, cx.tmp) or_return }
	defer if seen.hi != nil { delete(seen.hi, cx.tmp) }

	hint := 0
	if node.kind == .Null {
		if .Attribute in cx.doc.present { fill_struct_attributes(cx, fr, sp, v, &seen, &hint) or_return }
		return false, check_required_plan(cx, fr, sp, &seen, node.lo) if .Has_Required in sp.flags else nil
	}
	if node.kind != .Object {
		if node.kind > .Plain { return false, doc_refuse(cx, fr, node.lo, .Expected_Object) }
		has_attr := fill_struct_attributes(cx, fr, sp, v, &seen, &hint) or_return if .Attribute in cx.doc.present else false
		if .Has_Text in sp.flags {
			lo, hi := int(sp.text_field), int(sp.text_field) + 1
			if .Has_Multi_Text in sp.flags { lo, hi = 0, nfields }
			for fi in lo ..< hi {
				fp := &sp.fields[fi]
				if .Text not_in fp.flags { continue }
				mark_seen(&seen, fi)
				if fp.scalar_kind != .None {
					if serr := fill_scalar_fast(cx, fr, node, rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
						fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
						return false, serr
					}
				} else {
					if stack == nil { return true, nil }
					cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
					append(stack, Doc_Frame{val_node = v, group_len = 1, dst = rawptr(uintptr(fr.dst) + fp.offset), ti = fp.ti, path_idx = cpath, in_group = true}) or_return
				}
			}
		} else if !has_attr {
			return false, doc_refuse(cx, fr, node.lo, .Expected_Object)
		} else if cx.read.refuse_unknown {
			return false, doc_refuse(cx, fr, node.lo, .Unknown_Field, tape.Step(tape.Name(tape.TEXT_KEY)))
		}
		return false, check_required_plan(cx, fr, sp, &seen, node.lo + u64(node.n)) if .Has_Required in sp.flags else nil
	}

	if .Attribute in cx.doc.present { fill_struct_attributes(cx, fr, sp, v, &seen, &hint) or_return }

	// Fast path: when dups is neither `.Last` nor `.Refuse`, scalar child elements (`fi < 64`) decode in place
	// without touching `bmap`, `buckets`, `occs`, `group_pool`, or `stack`.
	direct_scalars := cx.opts.dups != .Last && cx.opts.dups != .Refuse
	direct_mask, bucketed_mask: u64
	bmap_init := false
	bmap_stack: [64]i32 = ---
	bmap: []i32
	defer if bmap_init && nfields > 64 { delete(bmap, cx.tmp) }

	nodes, src, held := cx.doc.nodes, cx.doc.src, .Held in cx.doc.flags
	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := k + 1
		ktok := nodes[k]
		mname := string(src[ktok.lo:][:ktok.n])
		if tape.text_decodes(ktok) || held {
			kerr: runtime.Allocator_Error
			mname, _, kerr = read_key_slow(cx, &ktok)
			if kerr != nil { return false, kerr }
		}
		fi := find_field_hinted(sp, mname, &hint)
		vtok := nodes[val]
		if fi < 0 {
			if cx.bad_text { return false, bad_text_err() }
			if cx.read.refuse_unknown { return false, doc_refuse(cx, fr, ktok.lo, .Unknown_Field, tape.Step(tape.Name(path_token_name(cx, ktok)))) }
			k = val + (tape.Node_Index(vtok.n) if vtok.kind >= .Array else 1)
			continue
		}
		fp := &sp.fields[fi]
		if fi < 64 {
			bit := u64(1) << uint(fi)
			if direct_mask & bit != 0 { k = val + (tape.Node_Index(vtok.n) if vtok.kind >= .Array else 1); continue }
			if direct_scalars && bucketed_mask & bit == 0 && fp.scalar_kind != .None && vtok.kind <= .Plain {
				direct_mask |= bit
				seen.lo |= bit
				if serr := fill_scalar_fast(cx, fr, vtok, rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
					fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
					return false, serr
				}
				k = val + 1
				continue
			}
			bucketed_mask |= bit
		}
		if !bmap_init {
			clear(&cx.occs); clear(&cx.buckets)
			bmap = bmap_stack[:nfields] if nfields <= 64 else (make([]i32, nfields, cx.tmp) or_return)
			for i in 0 ..< nfields { bmap[i] = -1 }
			bmap_init = true
		}
		mark_seen(&seen, fi)
		bi := bmap[fi]
		if bi < 0 {
			bi = i32(len(cx.buckets))
			bmap[fi] = bi
			append(&cx.buckets, Field_Bucket{field_idx = fi, first = val, dup_lo = ktok.lo, name = fp.name}) or_return
		}
		b := &cx.buckets[bi]
		if b.count == 1 { b.dup_lo = ktok.lo }
		b.count += 1
		append(&cx.occs, Member_Occ{u32(bi), val}) or_return
		k = val + (tape.Node_Index(vtok.n) if vtok.kind >= .Array else 1)
	}

	if .Has_Required in sp.flags && (nfields > 64 || (seen.lo & sp.req_mask_lo) != sp.req_mask_lo) {
		at := node.lo
		if cx.doc.format != nil && cx.doc.format.close_end != nil {
			if end_at, has_end := cx.doc.format.close_end(cx.doc, v); has_end { at = end_at }
		}
		check_required_plan(cx, fr, sp, &seen, at) or_return
	}
	if !bmap_init { return false, nil }
	if cx.opts.dups == .Refuse {
		check_refuse_dups(cx, fr, sp, v) or_return
	}
	if len(cx.occs) == 0 { return false, nil }
	if len(cx.buckets) == 1 {
		b := &cx.buckets[0]
		fp := &sp.fields[b.field_idx]
		if .String_Slice in fp.flags && (b.count > 1 || nodes[b.first].kind != .Array) {
			occs := cx.occs[:b.count]
			n := len(occs)
			raw := (^runtime.Raw_Slice)(rawptr(uintptr(fr.dst) + fp.offset))
			bytes := alloc_elem_bytes(cx, n, size_of(string), align_of(string), zeroed = false) or_return
			raw.data, raw.len = raw_data(bytes), n
			elem_ti := runtime.type_info_base(fp.ti).variant.(^runtime.Type_Info_Slice).elem
			if bad, serr := fill_string_nodes(cx, fr, ([^]string)(raw.data)[:n], occs, elem_ti); serr != nil {
				parent := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
				fr.path_idx = push_path_node(cx, parent, tape.Step(tape.Index(bad)))
				return false, serr
			}
			return false, nil
		}
	}
	if stack == nil { return true, nil }
	return false, push_struct_buckets(cx, fr, sp, stack)
}

@(private = "file")
scatter_group_pool :: proc(cx: ^Doc_Cx, buckets: []$B, occs: []Member_Occ) -> runtime.Allocator_Error {
	multi_total := 0
	for &b in buckets { if b.count > 1 { multi_total += int(b.count) } }
	if multi_total == 0 { return nil }
	pool_base := len(cx.group_pool)
	reserve_grow(&cx.group_pool, multi_total) or_return
	(^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_base + multi_total
	cur := u32(pool_base)
	#reverse for &b in buckets {
		if b.count > 1 { b.lo, cur, b.count = cur, cur + b.count, 0 } else { b.lo = max(u32) }
	}
	for occ in occs {
		b := &buckets[occ.bi]
		if b.lo != max(u32) { cx.group_pool[b.lo + b.count] = occ.val; b.count += 1 }
	}
	return nil
}

@(private = "file")
push_struct_buckets :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	scatter_group_pool(cx, cx.buckets[:], cx.occs[:]) or_return
	reserve_grow(stack, len(cx.buckets)) or_return
	#reverse for b in cx.buckets {
		fp := &sp.fields[b.field_idx]
		cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Name(b.name)))
		vnode := b.first if b.count == 1 else cx.group_pool[b.lo]
		glo := u32(0) if b.count == 1 else b.lo
		append(stack, Doc_Frame{val_node = vnode, group_lo = glo, group_len = b.count, dst = rawptr(uintptr(fr.dst) + fp.offset), ti = fp.ti, path_idx = cpath, in_group = true}) or_return
	}
	return nil
}

@(private = "file")
fill_string_nodes :: #force_inline proc(cx: ^Doc_Cx, fr: ^Doc_Frame, dsts: []string, items: []$E, elem_ti: ^runtime.Type_Info) -> (bad_idx: int, err: tape.Error) {
	nodes, src, held := cx.doc.nodes, cx.doc.src, .Held in cx.doc.flags
	for item, idx in items {
		when E == Member_Occ { tok := nodes[item.val] } else { tok := nodes[item] }
		if tok.kind == .Null { dsts[idx] = ""; continue }
		if (tok.kind == .Plain || tok.kind == .String || tok.kind == .Number) && !tape.text_decodes(tok) && !held {
			s, aerr := store_string_span(cx, src[tok.lo:][:tok.n])
			if aerr != nil { return idx, aerr }
			dsts[idx] = s
			continue
		}
		if serr := fill_token_scalar(cx, fr, tok, &dsts[idx], elem_ti); serr != nil { return idx, serr }
	}
	return -1, nil
}

@(private = "file")
fill_attr_field :: #force_inline proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, fi: int, vt: tape.Token, seen: ^Seen_Fields) -> tape.Error {
	mark_seen(seen, fi)
	fp := &sp.fields[fi]
	if fp.scalar_kind != .None {
		if serr := fill_scalar_fast(cx, fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp); serr != nil {
			fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))
			return serr
		}
		return nil
	}
	child_fr := Doc_Frame{path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(fp.name)))}
	if serr := fill_attr_value(cx, &child_fr, vt, rawptr(uintptr(fr.dst) + fp.offset), fp.ti); serr != nil {
		fr.path_idx = child_fr.path_idx
		return serr
	}
	return nil
}

@(private = "file", cold)
fill_attr_slow :: #force_no_inline proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, af: ^tape.Fact, seen: ^Seen_Fields) -> tape.Error {
	kt, vt := tape.attribute(cx.doc, af^)
	aname := string(cx.doc.src[kt.lo:][:kt.n])
	if tape.text_decodes(kt) || .Held in cx.doc.flags {
		kerr: runtime.Allocator_Error
		aname, _, kerr = read_key_slow(cx, &kt)
		if kerr != nil { return kerr }
	}
	if len(aname) == 0 && cx.bad_text { return bad_text_err() }
	if fi := plan_find_field(sp, aname); fi >= 0 {
		return fill_attr_field(cx, fr, sp, fi, vt, seen)
	}
	if cx.read.refuse_unknown && af.marks & cx.cfg.ignore_attr_marks == {} {
		return doc_refuse(cx, fr, af.lo, .Unknown_Field, tape.Step(tape.Name(path_token_name(cx, kt))))
	}
	return nil
}

// Hot attribute loop: splits standard quoted `name="val"` / `name='val'` attributes inline without
// calling `tape.attribute`, routing decoded/unquoted/boolean/DTD attributes to cold `fill_attr_slow`.
@(private = "file")
fill_struct_attributes :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, v: tape.Node_Index, seen: ^Seen_Fields, hint: ^int) -> (has_attr: bool, err: tape.Error) {
	doc := cx.doc
	src := doc.src
	held := .Held in doc.flags
	for &af in facts_of_fast(cx, v) {
		if af.kind != .Attribute { continue }
		has_attr = true
		p, n := int(af.spelling), int(af.n)
		if !held && af.marks & {.Name_Decodes, .Decodes} == {} && p + 3 <= n {
			span := src[af.lo:][:n]
			q := span[p + 1]
			if span[p] == '=' && (q == '"' || q == '\'') && span[n - 1] == q {
				aname := string(span[:p])
				fi := find_field_hinted(sp, aname, hint)
				if fi >= 0 {
					vt := tape.Token{lo = af.lo + u64(p + 2), n = u32(n - p - 3), kind = .String}
					fill_attr_field(cx, fr, sp, fi, vt, seen) or_return
				} else if cx.read.refuse_unknown && af.marks & cx.cfg.ignore_attr_marks == {} {
					return has_attr, doc_refuse(cx, fr, af.lo, .Unknown_Field, tape.Step(tape.Name(aname)))
				}
				continue
			}
		}
		fill_attr_slow(cx, fr, sp, &af, seen) or_return
	}
	return has_attr, nil
}

@(private = "file")
fill_attr_value :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, tok: tape.Token, dst: rawptr, ti: ^runtime.Type_Info) -> tape.Error {
	cur_dst, cur_ti := dst, ti
	seen: [32]^runtime.Type_Info = ---
	nseen := 0
	for {
		base := runtime.type_info_base(cur_ti)
		if u, is_u := base.variant.(^runtime.Type_Info_Union); is_u && len(u.variants) == 1 && !u.no_nil {
			if !seen_type_add(seen[:], &nseen, base) { return tape.Bad_Option{"type"} }
			set_union_tag(cur_dst, u, cur_ti.size, 1)
			cur_ti = u.variants[0]
			continue
		}
		if ptr, is_p := base.variant.(^runtime.Type_Info_Pointer); is_p && ptr.elem != nil {
			if !seen_type_add(seen[:], &nseen, base) { return tape.Bad_Option{"type"} }
			p := ensure_pointer(cx, cur_dst, ptr.elem) or_return
			cur_dst, cur_ti = p, ptr.elem
			continue
		}
		return fill_token_scalar(cx, fr, tok, cur_dst, cur_ti)
	}
}

@(private = "file")
collect_list_elems :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame) -> (elems: []tape.Node_Index, pool_restore: int, err: tape.Error) {
	pool_restore = -1
	arr_node := tape.NO_NODE
	if fr.in_group {
		if fr.group_len == 0 { return nil, -1, nil }
		if fr.group_len == 1 {
			// Returned `(&fr.val_node)[:1]` alias is consumed synchronously before `fr` exits.
			if cx.doc.nodes[fr.val_node].kind == .Array { arr_node = fr.val_node } else { return ([^]tape.Node_Index)(&fr.val_node)[:1], -1, nil }
		} else {
			return cx.group_pool[fr.group_lo:][:fr.group_len], -1, nil
		}
	} else {
		node := cx.doc.nodes[fr.val_node]
		if node.kind == .Null { return nil, -1, nil }
		if node.kind != .Array { return nil, -1, doc_refuse(cx, fr, node.lo, .Expected_Array) }
		arr_node = fr.val_node
	}
	base := len(cx.group_pool)
	reserve_grow(&cx.group_pool, int(tape.child_count(cx.doc, arr_node, cx.doc.nodes[arr_node]))) or_return
	for c, end := arr_node + 1, tape.node_after(cx.doc, arr_node); c < end; c = tape.node_after(cx.doc, c) {
		append(&cx.group_pool, c) or_return
	}
	return cx.group_pool[base:], base, nil
}

@(private = "file")
push_elem_range :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, elems: []tape.Node_Index, start: int, data: rawptr, elem_size: int, elem_ti: ^runtime.Type_Info, stack: ^[dynamic]Doc_Frame) -> runtime.Allocator_Error {
	if start >= len(elems) { return nil }
	reserve_grow(stack, len(elems) - start) or_return
	for idx := len(elems) - 1; idx >= start; idx -= 1 {
		cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Index(idx)))
		append(stack, Doc_Frame{val_node = elems[idx], dst = rawptr(uintptr(data) + uintptr(idx * elem_size)), ti = elem_ti, path_idx = cpath}) or_return
	}
	return nil
}

@(private = "file")
push_list_frames :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, elems: []tape.Node_Index, data: rawptr, elem_size: int, elem_ti: ^runtime.Type_Info, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	sk := classify_scalar(elem_ti)
	if sk != .None {
		if sk == .String {
			if bad, serr := fill_string_nodes(cx, fr, ([^]string)(data)[:len(elems)], elems, elem_ti); serr != nil {
				fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Index(bad)))
				return serr
			}
			return nil
		}
		fp := Field_Plan{ti = elem_ti, size = u32(elem_size), scalar_kind = sk}
		nodes := cx.doc.nodes
		for elem_node, idx in elems {
			if serr := fill_scalar_fast(cx, fr, nodes[elem_node], rawptr(uintptr(data) + uintptr(idx * elem_size)), &fp); serr != nil {
				fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Index(idx)))
				return serr
			}
		}
		return nil
	}
	if sinfo, is_struct := runtime.type_info_base(elem_ti).variant.(^runtime.Type_Info_Struct); is_struct && elem_ti.id != typed.Raw && elem_ti.id != time.Time {
		if !typed.is_plain_struct(sinfo) { return tape.Bad_Option{"type"} }
		if cx.opts.dups != .Last && cx.opts.dups != .Refuse {
			sp := get_struct_plan(cx, elem_ti, sinfo) or_return
			if .Flat in sp.flags {
				for elem_node, idx in elems {
					if cx.doc.nodes[elem_node].kind == .Array {
						push_elem_range(cx, fr, elems, idx, data, elem_size, elem_ti, stack) or_return
						return nil
					}
					cpath := push_path_node(cx, fr.path_idx, tape.Step(tape.Index(idx)))
					cfr := Doc_Frame{val_node = elem_node, dst = rawptr(uintptr(data) + uintptr(idx * elem_size)), ti = elem_ti, path_idx = cpath}
					need_stack, serr := fill_struct_node(cx, &cfr, sp, elem_node, nil)
					if serr != nil { fr.path_idx = cfr.path_idx; return serr }
					if need_stack {
						push_elem_range(cx, fr, elems, idx + 1, data, elem_size, elem_ti, stack) or_return
						return push_struct_buckets(cx, &cfr, sp, stack)
					}
				}
				return nil
			}
		}
	}
	push_elem_range(cx, fr, elems, 0, data, elem_size, elem_ti, stack) or_return
	return nil
}

@(private)
fill_alloc_list :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, elem: ^runtime.Type_Info, elem_size: int, is_dyn: bool, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if elem_size == 0 { return tape.Bad_Option{"type"} }
	elems, pool_restore := collect_list_elems(cx, fr) or_return
	defer if pool_restore >= 0 { (^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_restore } else { release_group(cx, fr) }
	data: rawptr
	if is_dyn {
		raw := (^runtime.Raw_Dynamic_Array)(fr.dst)
		old_alloc := raw.allocator
		if raw.allocator.procedure == nil { raw.allocator = cx.caller }
		if len(elems) == 0 { raw.len = 0; return nil }
		bytes := alloc_elem_bytes(cx, len(elems), elem_size, elem.align) or_return
		if raw.data != nil {
			append(&cx.deferred_frees, Deferred_Free{ptr = raw.data, size = raw.cap * elem_size, alloc = old_alloc if old_alloc.procedure != nil else cx.caller}) or_return
		}
		raw.data, raw.len, raw.cap, raw.allocator = raw_data(bytes), len(elems), len(elems), cx.caller
		data = raw.data
	} else {
		raw := (^runtime.Raw_Slice)(fr.dst)
		if len(elems) == 0 { raw^ = {}; return nil }
		bytes := alloc_elem_bytes(cx, len(elems), elem_size, elem.align) or_return
		raw.data, raw.len = raw_data(bytes), len(elems)
		data = raw.data
	}
	return push_list_frames(cx, fr, elems, data, elem_size, elem, stack)
}
@(private)
fill_fixed_array :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, elem_ti: ^runtime.Type_Info, elem_size, count: int, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	if elem_size == 0 { return tape.Bad_Option{"type"} }
	elems, pool_restore := collect_list_elems(cx, fr) or_return
	defer if pool_restore >= 0 { (^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_restore } else { release_group(cx, fr) }
	if len(elems) > count { return doc_refuse(cx, fr, cx.doc.nodes[elems[count]].lo, .Too_Many, tape.Step(tape.Index(count))) }
	if len(elems) < count {
		at := cx.doc.nodes[elems[len(elems) - 1]].lo if len(elems) > 0 else cx.doc.nodes[fr.val_node].lo
		return doc_refuse(cx, fr, at, .Too_Few)
	}
	return push_list_frames(cx, fr, elems, fr.dst, elem_size, elem_ti, stack)
}

@(private)
fill_doc_map :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Map, stack: ^[dynamic]Doc_Frame) -> tape.Error {
	v, ok := group_take(cx, fr)
	if !ok { return nil }
	node := cx.doc.nodes[v]
	if node.kind == .Null { return nil }
	if node.kind != .Object { return doc_refuse(cx, fr, node.lo, .Expected_Object) }
	if runtime.type_info_base(info.key).id != string { return tape.Bad_Option{"map"} }

	Map_Entry :: struct { key_tok: tape.Token, key_str: string, first: tape.Node_Index, count, lo: u32, dup_lo: u64, cpath: int, owned_tmp: bool }
	clear(&cx.occs)
	entries := make([dynamic]Map_Entry, 0, 8, cx.tmp) or_return
	defer { for e in entries { if e.owned_tmp { delete(e.key_str, cx.tmp) } }; delete(entries) }
	idx_map: map[string]int
	defer delete(idx_map)

	nodes := cx.doc.nodes
	for k, end := v + 1, tape.node_after(cx.doc, v); k < end; {
		val := k + 1
		ktok := nodes[k]
		kname, in_buf := string(cx.doc.src[ktok.lo:][:ktok.n]), false
		if tape.text_decodes(ktok) || .Held in cx.doc.flags {
			kerr: runtime.Allocator_Error
			kname, in_buf, kerr = read_key_slow(cx, &ktok)
			if kerr != nil { return kerr }
			if len(kname) == 0 && cx.bad_text { return bad_text_err() }
		}
		ei := -1
		if len(entries) >= 8 {
			if len(idx_map) == 0 {
				idx_map = make(map[string]int, 16, cx.tmp) or_return
				for &e, idx in entries {
					if _, merr := map_insert(&idx_map, e.key_str, idx); merr != nil { return merr }
				}
			}
			if found_i, has := idx_map[kname]; has { ei = found_i }
		} else {
			for &e, idx in entries { if e.key_str == kname { ei = idx; break } }
		}
		if ei < 0 {
			stored, owned := kname, false
			if in_buf && len(kname) > 0 {
				buf := make([]u8, len(kname), cx.tmp) or_return
				copy(buf, kname)
				stored, owned = string(buf), true
			}
			if _, aerr := append(&entries, Map_Entry{key_tok = ktok, key_str = stored, first = val, owned_tmp = owned}); aerr != nil {
				if owned { delete(stored, cx.tmp) }
				return aerr
			}
			ei = len(entries) - 1
			if len(idx_map) > 0 {
				if _, merr := map_insert(&idx_map, stored, ei); merr != nil { return merr }
			}
		}
		e := &entries[ei]
		if e.count == 1 { e.dup_lo = ktok.lo }
		e.count += 1
		append(&cx.occs, Member_Occ{u32(ei), val}) or_return
		k = tape.node_after(cx.doc, val)
	}

	val_is_list := can_be_list(info.value)
	for e in entries {
		if e.count > 1 && cx.opts.dups == .Refuse && !val_is_list {
			fr.path_idx = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(path_token_name(cx, e.key_tok))))
			return tape.Fault{at = e.dup_lo, rules = cx.cfg.rules, kind = .Duplicate_Key}
		}
	}
	if len(entries) == 0 { return nil }

	scatter_group_pool(cx, entries[:], cx.occs[:]) or_return

	ensure_buf(cx, max(info.value.size, 64)) or_return
	if info.value.size > 0 { intrinsics.mem_zero(raw_data(cx.buf), info.value.size) }

	raw := (^runtime.Raw_Map)(fr.dst)
	wa := work_alloc(cx)
	// Preserve pre-populated caller maps untouched until commit so error rollback never frees or mutates caller buffers.
	if raw.data != 0 {
		old_map := raw^
		if old_map.allocator.procedure == nil { old_map.allocator = cx.caller }
		new_map := typed.raw_map_alloc(info.map_info, typed.raw_map_log2_cap(old_map), wa) or_return
		if old_map.len > 0 {
			typed.raw_map_rehash(old_map, &new_map, info.map_info)
			new_map.len = old_map.len
		}
		append(&cx.deferred_frees, Deferred_Free{raw_map = old_map, map_info = info.map_info}) or_return
		raw^ = new_map
	}
	raw.allocator = wa
	defer raw.allocator = cx.caller

	for &e in entries {
		kstr, cloned := clone_map_key(cx, e.key_str, e.owned_tmp, wa) or_return
		_, _, just_inserted, merr := typed.raw_map_entry(raw, info.map_info, &kstr, raw_data(cx.buf))
		if merr != nil {
			if cloned { delete(kstr, wa) }
			return runtime.Allocator_Error.Out_Of_Memory
		}
		if !just_inserted && cloned { delete(kstr, wa) }
		e.cpath = push_path_node(cx, fr.path_idx, tape.Step(tape.Name(path_token_name(cx, e.key_tok))))
	}

	reserve_grow(stack, len(entries)) or_return
	#reverse for e in entries {
		k := e.key_str
		slot := typed.raw_map_get(raw, info.map_info, &k)
		if slot == nil { return runtime.Allocator_Error.Out_Of_Memory }
		vnode := e.first if e.count == 1 else cx.group_pool[e.lo]
		glo := u32(0) if e.count == 1 else e.lo
		append(stack, Doc_Frame{val_node = vnode, group_lo = glo, group_len = e.count, dst = slot, ti = info.value, path_idx = e.cpath, in_group = true}) or_return
	}
	return nil
}

@(private)
fill_doc_bit_set :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, info: ^runtime.Type_Info_Bit_Set) -> tape.Error {
	when ODIN_ENDIAN != .Little { #panic("fill_doc_bit_set assumes little-endian bit_set layout") }
	elems, pool_restore := collect_list_elems(cx, fr) or_return
	defer if pool_restore >= 0 { (^runtime.Raw_Dynamic_Array)(&cx.group_pool).len = pool_restore } else { release_group(cx, fr) }
	intrinsics.mem_zero(fr.dst, fr.ti.size)
	einfo, is_enum := runtime.type_info_base(info.elem).variant.(^runtime.Type_Info_Enum)
	for elem_node, idx in elems {
		tok := cx.doc.nodes[elem_node]
		step := tape.Step(tape.Index(idx))
		val: i64
		if is_enum {
			ev := decode_enum_token(cx, fr, tok, einfo, step) or_return
			if ev > u64(max(i64)) { return doc_refuse(cx, fr, tok.lo, .Above_Maximum, step) }
			val = i64(ev)
		} else {
			if tok.kind > .Plain { return doc_refuse(cx, fr, tok.lo, .Expected_Integer, step) }
			s := read_token_tmp(cx, tok) or_return
			n, ok := spell.number_strict(transmute([]u8)s, 0, u64(len(s)))
			if !ok || n.kind == .Float { return doc_refuse(cx, fr, tok.lo, .Expected_Integer, step) }
			if n.kind != .Int { return doc_refuse(cx, fr, tok.lo, .Below_Minimum if len(s) > 0 && s[0] == '-' else .Above_Maximum, step) }
			val = i64(n.bits)
		}
		if val < info.lower { return doc_refuse(cx, fr, tok.lo, .Below_Minimum, step) }
		if val > info.upper { return doc_refuse(cx, fr, tok.lo, .Above_Maximum, step) }
		bit := u64(val - info.lower)
		(^u8)(uintptr(fr.dst) + uintptr(bit / 8))^ |= 1 << uint(bit % 8)
	}
	return nil
}

@(private = "file")
mark_seen :: #force_inline proc "contextless" (s: ^Seen_Fields, idx: int) {
	if idx < 64 { s.lo |= u64(1) << uint(idx) } else if idx - 64 < len(s.hi) { s.hi[idx - 64] = true }
}
@(private = "file")
is_seen :: #force_inline proc "contextless" (s: Seen_Fields, idx: int) -> bool {
	return (s.lo & (u64(1) << uint(idx))) != 0 if idx < 64 else (idx - 64 < len(s.hi) && s.hi[idx - 64])
}

@(private = "file")
check_required_plan :: proc(cx: ^Doc_Cx, fr: ^Doc_Frame, sp: ^Struct_Plan, seen: ^Seen_Fields, at: u64) -> tape.Error {
	if .Has_Required not_in sp.flags || (len(sp.fields) <= 64 && (seen.lo & sp.req_mask_lo) == sp.req_mask_lo) { return nil }
	for &fp, fi in sp.fields {
		if .Required in fp.flags && !is_seen(seen^, fi) { return doc_refuse(cx, fr, at, .Missing_Field, tape.Step(tape.Name(fp.name))) }
	}
	return nil
}
