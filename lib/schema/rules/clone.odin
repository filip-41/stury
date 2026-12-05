// Canonical iterative deep cloning for `rules.Value` and `rules.Description`, plus grafting and shallow table clones.
// Zero recursion, zero `core:os`, zero `context.temp_allocator`, WASM-clean, OOM-safe.
package rules

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"

// Iteratively frees all heap storage owned by a cloned `Value` (`string`, `Bytes`, `Number_Text`, `[]Value`,
// `[]Member_Value`) and resets `v^ = nil`. Borrowed `Node_Ref`s are never mutated or freed.
value_destroy :: proc(v: ^Value, allocator := context.allocator) {
	if v == nil { return }
	#partial switch x in v^ {
	case nil, Null, bool, i64, u64, f64, Node_Ref:
		v^ = nil
		return
	case string:
		delete(x, allocator)
		v^ = nil
		return
	case Bytes:
		delete(([]u8)(x), allocator)
		v^ = nil
		return
	case Number_Text:
		delete(x.text, allocator)
		v^ = nil
		return
	}

	inline_buf: [64]Value = ---
	inline_n := 1
	inline_buf[0] = v^
	v^ = nil

	overflow: [dynamic]Value
	overflow.allocator = allocator
	defer delete(overflow)

	push_val :: proc(inline_buf: ^[64]Value, inline_n: ^int, overflow: ^[dynamic]Value, val: Value) {
		#partial switch x in val {
		case nil, Null, bool, i64, u64, f64, Node_Ref:
			return
		}
		if inline_n^ < len(inline_buf) {
			inline_buf[inline_n^] = val
			inline_n^ += 1
		} else {
			_, _ = append(overflow, val)
		}
	}

	for inline_n > 0 || len(overflow) > 0 {
		cur: Value
		if len(overflow) > 0 {
			cur = pop(&overflow)
		} else {
			inline_n -= 1
			cur = inline_buf[inline_n]
		}
		#partial switch x in cur {
		case string:
			delete(x, allocator)
		case Bytes:
			delete(([]u8)(x), allocator)
		case Number_Text:
			delete(x.text, allocator)
		case []Value:
			for elem in x {
				push_val(&inline_buf, &inline_n, &overflow, elem)
			}
			delete(x, allocator)
		case []Member_Value:
			for m in x {
				delete(m.key, allocator)
				push_val(&inline_buf, &inline_n, &overflow, m.value)
			}
			delete(x, allocator)
		}
	}
}

// Iteratively deep-clones `v` into `allocator`, materializing any `Node_Ref` (honoring `doc.format.dups`, including
// XML `.Group` virtual arrays) into self-contained programmatic values. On OOM, frees all partial allocations in
// `allocator` and returns `.Out_Of_Memory`.
@(require_results)
clone_value :: proc(v: Value, allocator := context.allocator, scratch := context.allocator, copy_strings := true) -> (out: Value, err: runtime.Allocator_Error) {
	// Fast path for non-container programmatic scalars.
	#partial switch x in v {
	case nil:
		return nil, nil
	case Null, bool, i64, u64, f64:
		return x, nil
	case string:
		if !copy_strings || len(x) == 0 { return x, nil }
		cp := strings.clone(x, allocator) or_return
		return cp, nil
	case Bytes:
		if !copy_strings || len(x) == 0 { return x if !copy_strings else Bytes(nil), nil }
		cp := slice.clone(([]u8)(x), allocator) or_return
		return Bytes(cp), nil
	case Number_Text:
		if !copy_strings || len(x.text) == 0 { return x if !copy_strings else Number_Text{}, nil }
		cp := strings.clone(x.text, allocator) or_return
		return Number_Text{text = cp}, nil
	}

	Frame :: struct {
		src:   Value,
		dst:   ^Value,
		group: [dynamic]Value,
	}

	push_frame :: proc(ib: ^[16]Frame, sp: ^int, hs: ^[dynamic]Frame, fr: Frame) -> runtime.Allocator_Error {
		if len(hs^) == 0 && sp^ < len(ib^) {
			ib[sp^] = fr
			sp^ += 1
			return nil
		}
		if len(hs^) == 0 && sp^ > 0 {
			reserve(hs, sp^ + 16) or_return
			append(hs, ..ib[:sp^]) or_return
			sp^ = 0
		}
		append(hs, fr) or_return
		return nil
	}

	root_out: Value
	inline_buf: [16]Frame = ---
	sp := 0
	heap_stack: [dynamic]Frame
	heap_stack.allocator = scratch
	cur_group: [dynamic]Value
	defer {
		delete(cur_group)
		for i in 0 ..< sp { delete(inline_buf[i].group) }
		for &fr in heap_stack { delete(fr.group) }
		delete(heap_stack)
		if err != nil && copy_strings {
			value_destroy(&root_out, allocator)
		}
	}

	push_frame(&inline_buf, &sp, &heap_stack, Frame{src = v, dst = &root_out}) or_return

	buf: [256]u8 = ---
	for len(heap_stack) > 0 || sp > 0 {
		delete(cur_group)
		cur_group = nil
		fr: Frame
		if len(heap_stack) > 0 {
			fr = pop(&heap_stack)
		} else {
			sp -= 1
			fr = inline_buf[sp]
		}
		cur_group = fr.group

		switch x in fr.src {
		case nil:
			fr.dst^ = nil
		case Null, bool, i64, u64, f64:
			fr.dst^ = x
		case string:
			if !copy_strings || len(x) == 0 {
				fr.dst^ = x if !copy_strings else ""
			} else {
				cp := strings.clone(x, allocator) or_return
				fr.dst^ = cp
			}
		case Bytes:
			if !copy_strings || len(x) == 0 {
				fr.dst^ = x if !copy_strings else Bytes(nil)
			} else {
				cp := slice.clone(([]u8)(x), allocator) or_return
				fr.dst^ = Bytes(cp)
			}
		case Number_Text:
			if !copy_strings || len(x.text) == 0 {
				fr.dst^ = x if !copy_strings else Number_Text{}
			} else {
				cp := strings.clone(x.text, allocator) or_return
				fr.dst^ = Number_Text{text = cp}
			}
		case []Value:
			if len(x) == 0 {
				fr.dst^ = ([]Value)(nil)
				continue
			}
			arr := make([]Value, len(x), allocator) or_return
			fr.dst^ = arr
			for i := len(x) - 1; i >= 0; i -= 1 {
				push_frame(&inline_buf, &sp, &heap_stack, Frame{src = x[i], dst = &arr[i]}) or_return
			}
		case []Member_Value:
			if len(x) == 0 {
				fr.dst^ = ([]Member_Value)(nil)
				continue
			}
			obj := make([]Member_Value, len(x), allocator) or_return
			fr.dst^ = obj
			for m, i in x {
				if !copy_strings {
					obj[i].key = m.key
				} else if len(m.key) > 0 {
					obj[i].key = strings.clone(m.key, allocator) or_return
				}
			}
			for i := len(x) - 1; i >= 0; i -= 1 {
				push_frame(&inline_buf, &sp, &heap_stack, Frame{src = x[i].value, dst = &obj[i].value}) or_return
			}
		case Node_Ref:
			switch value_kind(x) {
			case .Null:
				fr.dst^ = Null{}
			case .False:
				fr.dst^ = false
			case .True:
				fr.dst^ = true
			case .String:
				s, held, st := string_text_ex(x, buf[:], scratch)
				if st == .Out_Of_Memory { return nil, .Out_Of_Memory }
				if st != .Ok {
					fr.dst^ = ""
				} else if len(s) == 0 {
					delete(held, scratch)
					fr.dst^ = ""
				} else {
					cp, cerr := strings.clone(s, allocator)
					delete(held, scratch)
					if cerr != nil { return nil, .Out_Of_Memory }
					fr.dst^ = cp
				}
			case .Bytes:
				raw, held, st := bytes_ex(x, buf[:], scratch)
				if st == .Out_Of_Memory { return nil, .Out_Of_Memory }
				if st != .Ok || len(raw) == 0 {
					delete(held, scratch)
					fr.dst^ = Bytes(nil)
				} else {
					cp, cerr := slice.clone(raw, allocator)
					delete(held, scratch)
					if cerr != nil { return nil, .Out_Of_Memory }
					fr.dst^ = Bytes(cp)
				}
			case .Number:
				s, own, st := number_text_ex(x, buf[:], scratch)
				if st == .Out_Of_Memory { return nil, .Out_Of_Memory }
				if st == .Ok {
					cp, cerr := strings.clone(s, allocator)
					if own { delete(s, scratch) }
					if cerr != nil { return nil, .Out_Of_Memory }
					fr.dst^ = Number_Text{text = cp}
				} else {
					nf, raw_b := number_special(x)
					switch nf {
					case .Nan:     fr.dst^ = math.nan_f64()
					case .Pos_Inf: fr.dst^ = math.inf_f64(1)
					case .Neg_Inf: fr.dst^ = math.inf_f64(-1)
					case .None:
						if len(raw_b) > 0 {
							cp := strings.clone(string(raw_b), allocator) or_return
							fr.dst^ = Number_Text{text = cp}
						} else {
							fr.dst^ = Null{}
						}
					}
				}
			case .Array:
				elems, owned, ok := collect_array(x, scratch)
				if !ok { return nil, .Out_Of_Memory }
				if len(elems) == 0 {
					if owned { delete(elems, scratch) }
					fr.dst^ = ([]Value)(nil)
					continue
				}
				arr, aerr := make([]Value, len(elems), allocator)
				if aerr != nil {
					if owned { delete(elems, scratch) }
					return nil, .Out_Of_Memory
				}
				fr.dst^ = arr
				for i := len(elems) - 1; i >= 0; i -= 1 {
					if perr := push_frame(&inline_buf, &sp, &heap_stack, Frame{src = elems[i], dst = &arr[i]}); perr != nil {
						if owned { delete(elems, scratch) }
						return nil, .Out_Of_Memory
					}
				}
				if owned { delete(elems, scratch) }
			case .Object:
				members, ok := collect_object(x, .Default, scratch)
				if !ok { return nil, .Out_Of_Memory }
				if len(members) == 0 {
					free_members(members, scratch)
					fr.dst^ = ([]Member_Value)(nil)
					continue
				}
				obj, oerr := make([]Member_Value, len(members), allocator)
				if oerr != nil {
					free_members(members, scratch)
					return nil, .Out_Of_Memory
				}
				fr.dst^ = obj
				for &m, i in members {
					if len(m.key) > 0 {
						cp, cerr := strings.clone(m.key, allocator)
						if cerr != nil {
							free_members(members, scratch)
							return nil, .Out_Of_Memory
						}
						obj[i].key = cp
					}
				}
				for i := len(members) - 1; i >= 0; i -= 1 {
					if perr := push_frame(&inline_buf, &sp, &heap_stack, Frame{src = members[i].val, dst = &obj[i].value, group = members[i].group}); perr != nil {
						free_members(members, scratch)
						return nil, .Out_Of_Memory
					}
					members[i].group = nil
				}
				free_members(members, scratch)
			}
		}
	}

	return root_out, nil
}

@(private = "file")
ensure_desc_allocators :: proc(d: ^Description) {
	if d.allocator.procedure == nil { d.allocator = context.allocator }
	a := d.allocator
	if d.nodes.allocator.procedure == nil { d.nodes.allocator = a }
	if d.arrays.allocator.procedure == nil { d.arrays.allocator = a }
	if d.objects.allocator.procedure == nil { d.objects.allocator = a }
	if d.texts.allocator.procedure == nil { d.texts.allocator = a }
	if d.anchors.allocator.procedure == nil { d.anchors.allocator = a }
	if d.names.allocator.procedure == nil { d.names.allocator = a }
	if d.roots.allocator.procedure == nil { d.roots.allocator = a }
	if d.bases.allocator.procedure == nil { d.bases.allocator = a }
	if d.owned_values.allocator.procedure == nil { d.owned_values.allocator = a }
}

@(private = "file", require_results)
keep_text :: proc(d: ^Description, s: string, own: bool) -> (out: string, err: runtime.Allocator_Error) {
	if !own || len(s) == 0 { return s, nil }
	cp := strings.clone(s, d.allocator) or_return
	if _, aerr := append(&d.texts, cp); aerr != nil {
		delete(cp, d.allocator)
		return "", .Out_Of_Memory
	}
	return cp, nil
}

@(private = "file", require_results)
clone_rules_into :: proc(d: ^Description, r: Rules, own: bool) -> (out: Rules, err: runtime.Allocator_Error) {
	out = r
	if !own { return out, nil }
	out.minimum = keep_text(d, r.minimum, true) or_return
	out.maximum = keep_text(d, r.maximum, true) or_return
	out.multiple_of = keep_text(d, r.multiple_of, true) or_return
	out.pattern = keep_text(d, r.pattern, true) or_return
	out.format = keep_text(d, r.format, true) or_return
	return out, nil
}

@(private = "file", require_results)
keep_value :: proc(d: ^Description, v: Value, own: bool, scratch: runtime.Allocator) -> (out: Value, err: runtime.Allocator_Error) {
	if !own { return v, nil }
	cv := clone_value(v, d.allocator, scratch) or_return
	if _, aerr := append(&d.owned_values, cv); aerr != nil {
		value_destroy(&cv, d.allocator)
		return nil, .Out_Of_Memory
	}
	return cv, nil
}

@(private = "file", require_results)
keep_values :: proc(d: ^Description, xs: []Value, own: bool, scratch: runtime.Allocator) -> (out: []Value, err: runtime.Allocator_Error) {
	if len(xs) == 0 { return nil, nil }
	out = make([]Value, len(xs), d.allocator) or_return
	defer if err != nil { delete(out, d.allocator) }
	for x, i in xs {
		out[i] = keep_value(d, x, own, scratch) or_return
	}
	return out, nil
}

// Appends every node, array, object, anchor, name, named root, base, and optional metadata of `from` into `into`,
// rebasing all indices, and returns the rebased index of `from.root`.
// When `own` is true, strings are cloned into `into.texts` and `Value`s are deep-cloned into `into.owned_values`
// so `into` is completely independent of `from` and freed cleanly by `description_destroy`.
@(require_results)
graft :: proc(into, from: ^Description, own := true, scratch := context.allocator) -> (root: Node_Index, err: runtime.Allocator_Error) {
	ensure_desc_allocators(into)
	a := into.allocator
	nb := Node_Index(len(into.nodes))
	ab := i32(len(into.arrays))
	ob := i32(len(into.objects))

	at :: proc "contextless" (i, by: Node_Index) -> Node_Index {
		return i if i == NONE else i + by
	}
	mat :: proc "contextless" (i: Maybe(Node_Index), by: Node_Index) -> Maybe(Node_Index) {
		x, has := i.?
		return x + by if has else nil
	}
	lat :: proc(xs: []Node_Index, by: Node_Index, alloc: runtime.Allocator) -> (out: []Node_Index, err: runtime.Allocator_Error) {
		if len(xs) == 0 { return nil, nil }
		out = make([]Node_Index, len(xs), alloc) or_return
		for x, i in xs { out[i] = at(x, by) }
		return out, nil
	}

	reserve(&into.nodes, len(into.nodes) + len(from.nodes)) or_return
	reserve(&into.arrays, len(into.arrays) + len(from.arrays)) or_return
	reserve(&into.objects, len(into.objects) + len(from.objects)) or_return

	for n in from.nodes {
		x := n
		x.any_of, x.all_of, x.one_of = nil, nil, nil
		x.enum_of, x.examples = nil, nil
		x.array = n.array + ab if n.array >= 0 else -1
		x.object = n.object + ob if n.object >= 0 else -1
		x.attributes = n.attributes + ob if n.attributes > 0 else 0
		x.not = mat(n.not, nb)
		x.ref = mat(n.ref, nb)
		x.dynamic_ref = mat(n.dynamic_ref, nb)
		x.resource = at(n.resource, nb)
		x.cond = {mat(n.cond.test, nb), mat(n.cond.then, nb), mat(n.cond.other, nb)}
		x.unevaluated_items = mat(n.unevaluated_items, nb)
		x.unevaluated_properties = mat(n.unevaluated_properties, nb)

		pushed := false
		defer if !pushed {
			delete(x.any_of, a)
			delete(x.all_of, a)
			delete(x.one_of, a)
			delete(x.enum_of, a)
			delete(x.examples, a)
		}
		x.any_of = lat(n.any_of, nb, a) or_return
		x.all_of = lat(n.all_of, nb, a) or_return
		x.one_of = lat(n.one_of, nb, a) or_return
		x.enum_of = keep_values(into, n.enum_of, own, scratch) or_return
		x.examples = keep_values(into, n.examples, own, scratch) or_return
		x.rules = clone_rules_into(into, n.rules, own) or_return
		x.description = keep_text(into, n.description, own) or_return
		x.title = keep_text(into, n.title, own) or_return
		x.content_encoding = keep_text(into, n.content_encoding, own) or_return
		x.content_media_type = keep_text(into, n.content_media_type, own) or_return
		if c, has := n.const_of.?; has {
			x.const_of = keep_value(into, c, own, scratch) or_return
		}
		if def, has := n.default_of.?; has {
			x.default_of = keep_value(into, def, own, scratch) or_return
		}
		append(&into.nodes, x) or_return
		pushed = true
	}

	for arr in from.arrays {
		x := arr
		x.prefix, x.keys = nil, nil
		x.items = at(arr.items, nb)
		x.contains = mat(arr.contains, nb)

		pushed := false
		defer if !pushed {
			delete(x.prefix, a)
			for k in x.keys { delete(k.members, a) }
			delete(x.keys, a)
		}
		x.prefix = lat(arr.prefix, nb, a) or_return
		if len(arr.keys) > 0 {
			x.keys = make([]Key_Constraint, len(arr.keys), a) or_return
			for k, i in arr.keys {
				x.keys[i].primary = k.primary
				if len(k.members) > 0 {
					ms := make([]string, len(k.members), a) or_return
					x.keys[i].members = ms
					for nm, j in k.members {
						ms[j] = keep_text(into, nm, own) or_return
					}
				}
			}
		}
		append(&into.arrays, x) or_return
		pushed = true
	}

	for o in from.objects {
		x := o
		x.additional = at(o.additional, nb)
		x.keys = at(o.keys, nb)
		x.members, x.patterns, x.dependents = nil, nil, nil

		pushed := false
		defer if !pushed {
			delete(x.members, a)
			delete(x.patterns, a)
			for dep in x.dependents { delete(dep.required, a) }
			delete(x.dependents, a)
		}
		if len(o.members) > 0 {
			x.members = make([]Member, len(o.members), a) or_return
			for m, i in o.members {
				x.members[i] = {
					name          = keep_text(into, m.name, own) or_return,
					node          = at(m.node, nb),
					required      = m.required,
					only_required = m.only_required,
				}
			}
		}
		if len(o.patterns) > 0 {
			x.patterns = make([]Pattern, len(o.patterns), a) or_return
			for p, i in o.patterns {
				x.patterns[i] = {
					expression = keep_text(into, p.expression, own) or_return,
					node       = at(p.node, nb),
				}
			}
		}
		if len(o.dependents) > 0 {
			x.dependents = make([]Dependent, len(o.dependents), a) or_return
			for dep, i in o.dependents {
				x.dependents[i].node = mat(dep.node, nb)
				x.dependents[i].name = keep_text(into, dep.name, own) or_return
				if len(dep.required) > 0 {
					reqs := make([]string, len(dep.required), a) or_return
					x.dependents[i].required = reqs
					for req, k in dep.required {
						reqs[k] = keep_text(into, req, own) or_return
					}
				}
			}
		}
		append(&into.objects, x) or_return
		pushed = true
	}

	for anc in from.anchors {
		append(&into.anchors, Anchor{
			name     = keep_text(into, anc.name, own) or_return,
			resource = at(anc.resource, nb),
			node     = at(anc.node, nb),
		}) or_return
	}

	if len(from.names) > 0 {
		if into.names == nil {
			into.names = make(map[Node_Index]string, max(4, len(from.names)), a) or_return
		}
		for k, v in from.names {
			txt := keep_text(into, v, own) or_return
			map_insert(&into.names, at(k, nb), txt) or_return
		}
	}

	for r in from.roots {
		append(&into.roots, Named_Root{
			name = keep_text(into, r.name, own) or_return,
			node = at(r.node, nb),
		}) or_return
	}

	clone_steps :: proc(into: ^Description, src_steps: []tape.Step, own: bool, a: runtime.Allocator) -> (out: []tape.Step, err: runtime.Allocator_Error) {
		if len(src_steps) == 0 { return nil, nil }
		out = make([]tape.Step, len(src_steps), a) or_return
		for s, i in src_steps {
			switch step in s {
			case tape.Name:
				nm, nerr := keep_text(into, string(step), own)
				if nerr != nil {
					delete(out, a)
					return nil, nerr
				}
				out[i] = tape.Name(nm)
			case tape.Index:
				out[i] = step
			case tape.All:
				out[i] = step
			case tape.Slice:
				out[i] = step
			case tape.Descend:
				out[i] = step
			}
		}
		return out, nil
	}

	for b in from.bases {
		steps := clone_steps(into, b.steps, own, a) or_return
		target, terr := clone_steps(into, b.target, own, a)
		if terr != nil {
			delete(steps, a)
			return NONE, terr
		}
		uri, uerr := keep_text(into, b.uri, own)
		if uerr != nil {
			delete(steps, a)
			delete(target, a)
			return NONE, uerr
		}
		owner, oerr := keep_text(into, b.owner, own)
		if oerr != nil {
			delete(steps, a)
			delete(target, a)
			return NONE, oerr
		}
		if _, aerr := append(&into.bases, Base{steps = steps, uri = uri, owner = owner, target = target}); aerr != nil {
			delete(steps, a)
			delete(target, a)
			return NONE, .Out_Of_Memory
		}
	}

	if into.uri == "" && from.uri != "" {
		into.uri = keep_text(into, from.uri, own) or_return
	}

	clone_xml_cms :: proc(into: ^Description, src_cms: []Xml_Content_Model, existing: []Xml_Content_Model, ob: i32, own: bool, a: runtime.Allocator) -> (out: []Xml_Content_Model, err: runtime.Allocator_Error) {
		if len(src_cms) == 0 { return existing, nil }
		res := make([]Xml_Content_Model, len(existing) + len(src_cms), a) or_return
		cloned_n := 0
		defer if err != nil {
			for k in 0 ..< cloned_n {
				delete(res[len(existing) + k].particles, a)
			}
			delete(res, a)
		}
		if len(existing) > 0 { copy(res, existing) }
		for cm, i in src_cms {
			dst := cm
			dst.object = cm.object + ob
			dst.particles = nil
			if len(cm.particles) > 0 {
				ps := make([]Xml_Particle, len(cm.particles), a) or_return
				dst.particles = ps
				for pt, j in cm.particles {
					ps[j] = pt
					if !pt.is_any {
						nm, nerr := keep_text(into, pt.name, own)
						if nerr != nil {
							delete(ps, a)
							return nil, nerr
						}
						ps[j].name = nm
					}
				}
			}
			res[len(existing) + i] = dst
			cloned_n += 1
		}
		if len(existing) > 0 { delete(existing, a) }
		return res, nil
	}

	if into.ext == nil && from.ext != nil {
		#partial switch e in from.ext {
		case Json_Schema_Ext:
			into.ext = Json_Schema_Ext{
				schema_uri = keep_text(into, e.schema_uri, own) or_return,
			}
		case Sql_Table_Ext:
			into.ext = Sql_Table_Ext{
				schema_name = keep_text(into, e.schema_name, own) or_return,
				table_name  = keep_text(into, e.table_name, own) or_return,
			}
		case Xml_Schema_Ext:
			tns := keep_text(into, e.target_namespace, own) or_return
			cms := clone_xml_cms(into, e.content_models, nil, ob, own, a) or_return
			into.ext = Xml_Schema_Ext{
				target_namespace = tns,
				content_models   = cms,
			}
		}
	} else if fe, ok_f := from.ext.(Xml_Schema_Ext); ok_f && len(fe.content_models) > 0 {
		if ie, ok_i := into.ext.(Xml_Schema_Ext); ok_i {
			cms := clone_xml_cms(into, fe.content_models, ie.content_models, ob, own, a) or_return
			into.ext = Xml_Schema_Ext{
				target_namespace = ie.target_namespace,
				content_models   = cms,
			}
		}
	}

	return at(from.root, nb), nil
}

// Deep-clones `src` into a completely self-contained `Description` allocated with `allocator`.
// The caller frees the returned `Description` with `description_destroy`.
@(require_results)
clone_description :: proc(src: ^Description, allocator := context.allocator, scratch := context.allocator) -> (dst: Description, err: runtime.Allocator_Error) {
	res: Description
	res.allocator = allocator
	res.root = NONE
	ensure_desc_allocators(&res)
	defer if err != nil { description_destroy(&res) }
	res.root = graft(&res, src, true, scratch) or_return
	return res, nil
}

// Shallowly clones only the top-level dynamic tables (`nodes`, `arrays`, `objects`, and optionally `anchors`,
// `roots`, `bases`, `names`) of `src` into `allocator`, borrowing all inner slices and strings from `src`.
// Callers append synthetic nodes/arrays/objects without mutating `src`, then release with `description_destroy_shallow`
// (or destroy the backing arena wholesale).
@(require_results)
clone_description_shallow :: proc(
	src: ^Description,
	allocator := context.allocator,
	copy_meta := true,
	headroom := false,
) -> (dst: Description, err: runtime.Allocator_Error) {
	clone_vec :: proc(xs: []$T, alloc: runtime.Allocator, extra: bool) -> (out: [dynamic]T, cerr: runtime.Allocator_Error) {
		if len(xs) == 0 {
			out.allocator = alloc
			return out, nil
		}
		room := len(xs) + (min(len(xs) / 4, len(xs) / 8 + 32) if extra else 0)
		vec := make([dynamic]T, 0, room, alloc) or_return
		if _, aerr := append(&vec, ..xs); aerr != nil {
			delete(vec)
			return {}, .Out_Of_Memory
		}
		return vec, nil
	}

	res: Description
	res.allocator = allocator
	res.root = src.root
	res.uri = src.uri
	res.ext = src.ext
	ensure_desc_allocators(&res)
	defer if err != nil {
		if !copy_meta {
			res.anchors, res.roots, res.bases, res.names = {}, {}, {}, nil
		}
		description_destroy_shallow(&res)
	}

	res.nodes = clone_vec(src.nodes[:], allocator, headroom) or_return
	res.arrays = clone_vec(src.arrays[:], allocator, headroom) or_return
	res.objects = clone_vec(src.objects[:], allocator, headroom) or_return
	if copy_meta {
		res.anchors = clone_vec(src.anchors[:], allocator, false) or_return
		res.roots = clone_vec(src.roots[:], allocator, false) or_return
		res.bases = clone_vec(src.bases[:], allocator, false) or_return
		if len(src.names) > 0 {
			res.names = make(map[Node_Index]string, len(src.names), allocator) or_return
			for k, v in src.names {
				map_insert(&res.names, k, v) or_return
			}
		}
	} else {
		res.anchors = src.anchors
		res.roots = src.roots
		res.bases = src.bases
		res.names = src.names
	}
	return res, nil
}

// Frees only the top-level dynamic tables allocated by `clone_description_shallow` (leaving borrowed inner slices intact).
description_destroy_shallow :: proc(d: ^Description) {
	if d == nil { return }
	delete(d.nodes)
	delete(d.arrays)
	delete(d.objects)
	delete(d.anchors)
	delete(d.roots)
	delete(d.bases)
	delete(d.names)
	d^ = {}
}
