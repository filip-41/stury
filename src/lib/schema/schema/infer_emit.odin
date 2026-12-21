// Summary collapse and iterative `rules.Description` emission for schema inference.
package schema

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/schema/rules"

// Emits a `rules.Description` from `inf` without mutating `inf`. Allocates the description and any
// temporary map-collapse state from `allocator`.
@(require_results)
inferred :: proc(inf: ^Inferred, allocator := context.allocator) -> (rules.Description, runtime.Allocator_Error) {
	if inf == nil { return {}, .Invalid_Argument }
	if inf.refused { return {}, .Invalid_Argument }
	if inf.failed { return {}, .Out_Of_Memory }
	d := rules.description_init(allocator)
	ok := false
	defer if !ok { rules.description_destroy(&d) }

	empty_root := Summary{kinds = rules.EVERY_KIND}
	root := inf.root if inf.root != nil else &empty_root

	Task :: struct { idx: rules.Node_Index, p: ^Summary, markup: rules.Markup_Node }
	stack, serr := make([dynamic]Task, 0, 64, allocator)
	if serr != nil || cap(stack) == 0 { return {}, .Out_Of_Memory }
	defer delete(stack)

	root_idx, aerr := alloc_desc_node(&d)
	if aerr != nil { return {}, .Out_Of_Memory }
	d.root = root_idx
	if _, perr := append(&stack, Task{idx = root_idx, p = root}); perr != nil { return {}, .Out_Of_Memory }

	tmp: Inferred = ---
	tmp_init := false
	defer if tmp_init { inferred_destroy(&tmp) }
	want_ranges := inf.ranges

	for len(stack) > 0 {
		t := pop(&stack)
		p := t.p
		kinds := p.kinds if p.kinds != {} else rules.EVERY_KIND
		if .Number in kinds { kinds -= {.Integer} }
		d.nodes[t.idx].kinds = kinds
		if want_ranges {
			rl, rok := ranges_of(&d, p)
			if !rok { return {}, .Out_Of_Memory }
			d.nodes[t.idx].rules = rl
		}
		if t.markup != .Any { d.nodes[t.idx].rules.markup = t.markup }
		if p.arrays > 0 {
			a := rules.Array{items = rules.NONE}
			if p.items != nil {
				child_idx, cerr := alloc_desc_node(&d)
				if cerr != nil { return {}, .Out_Of_Memory }
				a.items = child_idx
				if _, perr := append(&stack, Task{idx = child_idx, p = p.items}); perr != nil { return {}, .Out_Of_Memory }
			}
			d.nodes[t.idx].array = i32(len(d.arrays))
			if _, aerr2 := append(&d.arrays, a); aerr2 != nil { return {}, .Out_Of_Memory }
		}
		if p.objects > 0 {
			o := rules.Object{additional = rules.NONE, keys = rules.NONE}
			collapsed_p: ^Summary
			if !p.collapsed && len(p.members) > 0 && p.forms != {} {
				if !tmp_init { tmp = {ranges = inf.ranges}; tmp_init = true }
				if !inf_ensure(&tmp, allocator) { return {}, .Out_Of_Memory }
				tmp_a := mem.dynamic_arena_allocator(&tmp.arena)
				merged := inf_fresh(&tmp, tmp_a)
				jstack, jerr := make([dynamic]Join_Pair, 0, len(p.members), allocator)
				if jerr != nil || cap(jstack) == 0 { return {}, .Out_Of_Memory }
				for om in p.members { _ = inf_push(&tmp, &jstack, Join_Pair{merged, om.at}) }
				join_drain(&tmp, tmp_a, &jstack)
				delete(jstack)
				if tmp.failed { return {}, .Out_Of_Memory }
				collapsed_p = merged
			} else if p.collapsed {
				collapsed_p = p.values
			}
			if p.collapsed || collapsed_p != nil {
				if collapsed_p != nil {
					val_idx, verr := alloc_desc_node(&d)
					if verr != nil { return {}, .Out_Of_Memory }
					o.additional = val_idx
					if _, perr := append(&stack, Task{idx = val_idx, p = collapsed_p}); perr != nil { return {}, .Out_Of_Memory }
				}
			} else if len(p.members) > 0 {
				order: [MAX_NAMES]int = ---
				n_mem := len(p.members)
				for k in 0 ..< n_mem {
					ord := p.members[k].ordinal
					j := k
					for j > 0 && p.members[order[j - 1]].ordinal > ord { order[j] = order[j - 1]; j -= 1 }
					order[j] = k
				}
				list, lerr := make([]rules.Member, n_mem, allocator)
				if lerr != nil || len(list) < n_mem { delete(list, allocator); return {}, .Out_Of_Memory }
				for k := n_mem - 1; k >= 0; k -= 1 {
					m := p.members[order[k]]
					at_idx, nerr := alloc_desc_node(&d)
					if nerr != nil { delete(list, allocator); return {}, .Out_Of_Memory }
					member_node, child_markup := at_idx, m.markup
					if m.collected {
						wrapped, werr := make_collected_node(&d, at_idx, m.attributed)
						if werr != nil { delete(list, allocator); return {}, .Out_Of_Memory }
						d.nodes[wrapped].rules.markup = m.markup
						member_node, child_markup = wrapped, .Any
					}
					name_copy, ncerr := rules.keep_text(&d, m.name)
					if ncerr != nil { delete(list, allocator); return {}, .Out_Of_Memory }
					list[k] = {name = name_copy, node = member_node, required = m.count == p.objects}
					before_st := len(stack)
					if _, perr := append(&stack, Task{idx = at_idx, p = m.at, markup = child_markup}); perr != nil || len(stack) == before_st {
						delete(list, allocator)
						return {}, .Out_Of_Memory
					}
				}
				o.members = list
			}
			d.nodes[t.idx].object = i32(len(d.objects))
			if _, oerr := append(&d.objects, o); oerr != nil { delete(o.members, allocator); return {}, .Out_Of_Memory }
		}
	}

	ok = true
	return d, .None
}

@(private = "file")
Join_Pair :: struct { dst, src: ^Summary }

@(private = "file")
collapse_into_stack :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary, stack: ^[dynamic]Join_Pair) -> bool {
	all := inf_child(inf, a, &p.values)
	old := p.members
	p.members, p.collapsed = nil, true
	for om in old { if !inf_push(inf, stack, Join_Pair{all, om.at}) { return false } }
	return true
}

@(private)
collapse_iterative :: proc(inf: ^Inferred, a: runtime.Allocator, p: ^Summary) {
	stack, serr := make([dynamic]Join_Pair, 0, len(p.members), inf.allocator)
	if serr != nil || (len(p.members) > 0 && cap(stack) == 0) { inf.failed = true; return }
	defer delete(stack)
	if collapse_into_stack(inf, a, p, &stack) { join_drain(inf, a, &stack) }
}

@(private = "file")
join_drain :: proc(inf: ^Inferred, a: runtime.Allocator, stack: ^[dynamic]Join_Pair) {
	for len(stack) > 0 && !inf.failed {
		pair := pop(stack)
		dst, src := pair.dst, pair.src
		if dst == nil || src == nil { continue }
		dst.kinds += src.kinds
		dst.unranged ||= src.unranged
		if src.ranged && !dst.unranged { widen_range(inf, a, dst, src.low, src.high) }
		if src.strings > 0 {
			dst.min_chars = src.min_chars if dst.strings == 0 else min(dst.min_chars, src.min_chars)
			dst.max_chars = max(dst.max_chars, src.max_chars)
			dst.strings += src.strings
			dst.bytes ||= src.bytes
		}
		if src.arrays > 0 {
			dst.min_items = src.min_items if dst.arrays == 0 else min(dst.min_items, src.min_items)
			dst.max_items = max(dst.max_items, src.max_items)
			dst.arrays += src.arrays
		}
		if src.items != nil && !inf_push(inf, stack, Join_Pair{inf_child(inf, a, &dst.items), src.items}) { return }
		dst.objects += src.objects
		dst.forms &= src.forms
		if src.collapsed && !dst.collapsed && !collapse_into_stack(inf, a, dst, stack) { return }
		if src.values != nil && !inf_push(inf, stack, Join_Pair{inf_child(inf, a, &dst.values), src.values}) { return }
		for m in src.members {
			if dst.collapsed {
				if !inf_push(inf, stack, Join_Pair{inf_child(inf, a, &dst.values), m.at}) { return }
				continue
			}
			at := -1
			for x, i in dst.members { if x.name == m.name { at = i; break } }
			if at < 0 {
				if len(dst.members) == MAX_NAMES {
					if !collapse_into_stack(inf, a, dst, stack) || !inf_push(inf, stack, Join_Pair{dst.values, m.at}) { return }
					continue
				}
				nm, nerr := strings.clone(m.name, a)
				if nerr != nil { inf.failed = true; return }
				if !inf_push(inf, &dst.members, Member_Seen{name = nm, at = inf_fresh(inf, a), markup = m.markup, ordinal = m.ordinal}) { return }
				at = len(dst.members) - 1
			}
			x := &dst.members[at]
			x.count += m.count
			x.collected ||= m.collected
			x.attributed ||= m.attributed
			x.ordinal = min(x.ordinal, m.ordinal)
			if x.markup != m.markup { x.markup = .Any }
			if !inf_push(inf, stack, Join_Pair{x.at, m.at}) { return }
		}
	}
}

@(private = "file")
alloc_desc_node :: proc(d: ^rules.Description) -> (rules.Node_Index, runtime.Allocator_Error) {
	idx := rules.Node_Index(len(d.nodes))
	_, err := append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1})
	if err != nil || len(d.nodes) == int(idx) { return 0, .Out_Of_Memory }
	return idx, nil
}

@(private = "file")
make_collected_node :: proc(d: ^rules.Description, item: rules.Node_Index, alone: bool) -> (res: rules.Node_Index, err: runtime.Allocator_Error) {
	at := rules.Node_Index(len(d.nodes))
	if _, nerr := append(&d.nodes, rules.Node{kinds = {.Array}, array = i32(len(d.arrays)), object = -1}); nerr != nil || len(d.nodes) == int(at) {
		return 0, .Out_Of_Memory
	}
	before_arr := len(d.arrays)
	if _, aerr := append(&d.arrays, rules.Array{items = item}); aerr != nil || len(d.arrays) == before_arr {
		return 0, .Out_Of_Memory
	}
	if !alone { return at, nil }
	arms := make([]rules.Node_Index, 2, d.allocator) or_return
	if len(arms) < 2 { return 0, .Out_Of_Memory }
	arms[0], arms[1] = item, at
	wrapper := rules.Node_Index(len(d.nodes))
	if _, aerr := append(&d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, any_of = arms}); aerr != nil || len(d.nodes) == int(wrapper) {
		delete(arms, d.allocator)
		return 0, .Out_Of_Memory
	}
	return wrapper, nil
}

@(private = "file")
ranges_of :: proc(d: ^rules.Description, p: ^Summary) -> (r: rules.Rules, ok: bool) {
	if p.ranged && !p.unranged {
		lo, e1 := rules.keep_text(d, p.low)
		hi, e2 := rules.keep_text(d, p.high)
		if e1 != nil || e2 != nil { return {}, false }
		r.minimum, r.maximum = lo, hi
	}
	if p.strings > 0 && !p.bytes { r.min_length, r.max_length = p.min_chars, p.max_chars }
	if p.arrays > 0 { r.min_items, r.max_items = p.min_items, p.max_items }
	return r, true
}
