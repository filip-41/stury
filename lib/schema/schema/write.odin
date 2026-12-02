// Writes a `rules.Description` as a Draft 2020-12 JSON Schema document, which any format's writer spells.
// Iterative frame stack (bounded call stack), zero `core:mem/virtual`, zero `context.temp_allocator`.
package schema

import "base:runtime"
import "core:slice"
import "core:strconv"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/rules"

@(private)
DIALECT_URI :: "https://raw.githubusercontent.com/filip-41/stury/main/core/schema/meta/stury/format-assertion.json"

@(private = "file")
INLINE_USES :: 1024
@(private = "file")
INLINE_FRAMES :: 64
@(private = "file")
INLINE_COUNT :: 64

// The schema document of `d`, owned by the caller and freed with `tape.destroy_document`. The document nests at most
// `tape.DEFAULT_DEPTH` levels, and a deeper one is refused as `.Unsupported` with a message that says so.
@(require_results)
write_schema :: proc(d: ^rules.Description, allocator := context.allocator) -> (tape.Document, Error) {
	if d == nil || d.root < 0 || int(d.root) >= len(d.nodes) {
		return {}, make_error(.Bad_Option, "root", "empty description", allocator = allocator)
	}
	uses_inline: [INLINE_USES]u8 = ---
	uses: []u8
	uses_heap := false
	if len(d.nodes) <= INLINE_USES {
		runtime.mem_zero(&uses_inline[0], len(d.nodes))
		uses = uses_inline[:len(d.nodes)]
	} else {
		e1: runtime.Allocator_Error
		uses, e1 = make([]u8, len(d.nodes), allocator)
		if e1 != nil { return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
		uses_heap = true
	}
	defer if uses_heap { delete(uses, allocator) }

	frames_inline: [INLINE_FRAMES]Node_Frame = ---
	w := Schema_Writer{
		d          = d,
		uses       = uses,
		frames     = &frames_inline[0],
		frames_cap = INLINE_FRAMES,
		allocator  = allocator,
	}
	w.defs.allocator = allocator
	w.refs_buf.allocator = allocator
	w.num_buf.buf.allocator = allocator
	defer {
		if w.frames_cap > INLINE_FRAMES { free(w.frames, allocator) }
		delete(w.ref_spans, allocator)
		delete(w.refs_buf)
		delete(w.defs)
		strings.builder_destroy(&w.num_buf)
	}

	count_uses(&w, d.root, false)
	if len(d.anchors) > 0 {
		for changed := true; changed; {
			changed = false
			for x in d.anchors {
				if w.uses[x.node] != 2 && dynamic_reached(&w, x.name) {
					count_uses(&w, x.node, true)
					changed = true
				}
			}
		}
	}
	for changed := w.anchored; changed; {
		changed = false
		for k := 0; k < len(w.defs); k += 1 {
			if resource := d.nodes[w.defs[k]].resource; resource != d.root && w.uses[resource] != 2 {
				count_uses(&w, resource, true)
				changed = true
			}
		}
	}
	if w.oom { return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
	if w.refused != "" { return {}, make_error(.Unsupported, w.refused, "unsupported schema feature for 2020-12 writer", allocator = allocator) }
	if len(w.defs) > 0 {
		slice.sort(w.defs[:])
		spans, e2 := make([]Ref_Span, len(d.nodes), allocator)
		if e2 != nil { return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
		w.ref_spans = spans
		name_defs(&w)
		if w.oom { return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
	}
	if !tw_start(&w.tw, allocator) {
		return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator)
	}
	if non_zero_reserve(&w.tw.tt.nodes, 8 * w.reached) != nil || non_zero_reserve(&w.tw.tt.texts, 32 * w.reached) != nil {
		tw_drop(&w.tw)
		return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator)
	}

	if d.nodes[d.root].kinds == {} {
		tw_bool(&w.tw, false)
	} else if sw_enter_node(&w, d.root, nil, true) {
		sw_run(&w)
	}
	if w.oom || w.refused != "" || w.tw.err != nil {
		tw_drop(&w.tw)
		return {}, write_failure(&w, allocator)
	}
	out, err := tw_finish(&w.tw)
	if err != nil { return {}, make_error(.No_Memory, w.keyword, "out of memory", allocator = allocator) }
	return out, {}
}

// Allocation failure wins over a refusal and a refused keyword over a refused token. Past the depth cap the schema it was
// read from is valid, so the message says that the output nests too deep.
@(private = "file")
write_failure :: proc(w: ^Schema_Writer, allocator: runtime.Allocator) -> Error {
	refusal, refused_token := w.tw.err.(write.Refused)
	switch {
	case w.oom || (w.tw.err != nil && !refused_token):
		return make_error(.No_Memory, w.keyword, "out of memory", allocator = allocator)
	case w.refused != "":
		return make_error(.Unsupported, w.refused, "unsupported schema feature", allocator = allocator)
	case refusal.why == .Malformed:
		return make_error(.Unsupported, w.keyword, "schema nests deeper than the writer allows", allocator = allocator)
	}
	return make_error(.Unsupported, w.keyword, "unsupported schema feature", allocator = allocator)
}

@(private = "file")
Ref_Span :: struct { off, n: u32 }

@(private = "file")
Node_Stage :: enum u8 {
	All_Of, After_Wrap_Contains, Any_Of, One_Of, Singles,
	Prefix_Items, Array_Rest, After_Contains,
	Properties, Patterns, Object_Rest, Dep_Schemas, Defs, Done,
}

@(private = "file")
Node_Frame :: struct {
	node:           rules.Node_Index,
	idx:            u32,
	stage:          Node_Stage,
	container_open: bool,
	wrap_contains:  bool,
	emit_defs:      bool,
	format_pat:     string,
}

when size_of(int) == 8 {
	#assert(size_of(Node_Frame) == 32)
}

@(private = "file")
Schema_Writer :: struct {
	tw:               Token_Writer,
	d:                ^rules.Description,
	uses:             []u8,
	ref_spans:        []Ref_Span,
	refs_buf:         [dynamic]u8,
	defs:             [dynamic]rules.Node_Index,
	frames:           [^]Node_Frame,
	depth:            int,
	frames_cap:       int,
	reached:          int,
	num_buf:          strings.Builder,
	keyword:          string,
	refused:          string,
	anchored:         bool,
	has_uneval_items: bool,
	asserts:          bool,
	oom:              bool,
	allocator:        runtime.Allocator,
}

@(private = "file")
sw_ref_text :: #force_inline proc "contextless" (w: ^Schema_Writer, j: rules.Node_Index) -> string {
	sp := w.ref_spans[j]
	return string(w.refs_buf[sp.off:][:sp.n])
}

@(private = "file", cold)
sw_grow_frames :: #force_no_inline proc(w: ^Schema_Writer) -> bool {
	new_cap := w.frames_cap * 2
	fresh, err := make([]Node_Frame, new_cap, w.allocator)
	if err != nil { w.oom = true; return false }
	copy(fresh, w.frames[:w.depth])
	if w.frames_cap > INLINE_FRAMES { free(w.frames, w.allocator) }
	w.frames = raw_data(fresh)
	w.frames_cap = new_cap
	return true
}

@(private = "file")
sw_push_frame :: #force_inline proc(w: ^Schema_Writer, f: Node_Frame) -> bool {
	if w.depth == w.frames_cap && !sw_grow_frames(w) { return false }
	w.frames[w.depth] = f
	w.depth += 1
	return true
}

@(private = "file", rodata)
SINGLE_KEYS := [6]string{"not", "if", "then", "else", "unevaluatedItems", "unevaluatedProperties"}

// Steps a node-list keyword (`anyOf`, `oneOf`, `prefixItems`). Returns true when a child frame was pushed.
@(private = "file")
sw_step_list :: proc(w: ^Schema_Writer, f: ^Node_Frame, key: string, list: []rules.Node_Index, next: Node_Stage) -> bool {
	if len(list) > 0 {
		if !f.container_open {
			sw_key(w, key)
			tw_open_array(&w.tw)
			f.container_open = true
		}
		for int(f.idx) < len(list) && !w.oom && w.tw.err == nil {
			child := list[f.idx]
			f.idx += 1
			if sw_enter_schema(w, child, nil) { return true }
		}
		if w.oom || w.tw.err != nil { return false }
		tw_close(&w.tw)
		f.container_open = false
	}
	f.idx = 0
	f.stage = next
	return false
}

@(private = "file")
sw_run :: proc(w: ^Schema_Writer) {
	outer: for w.depth > 0 && !w.oom && w.tw.err == nil {
		f := &w.frames[w.depth - 1]
		n := &w.d.nodes[f.node]
		switch f.stage {
		case .All_Of:
			if len(n.all_of) > 0 || f.format_pat != "" || f.wrap_contains {
				if !f.container_open {
					sw_key(w, "allOf")
					tw_open_array(&w.tw)
					f.container_open = true
				}
				for int(f.idx) < len(n.all_of) && !w.oom && w.tw.err == nil {
					child := n.all_of[f.idx]
					f.idx += 1
					if sw_enter_schema(w, child, nil) { continue outer }
				}
				if w.oom || w.tw.err != nil { break outer }
				if f.format_pat != "" {
					pat := f.format_pat
					f.format_pat = ""
					tw_open_object(&w.tw)
					sw_put(w, "pattern", pat)
					tw_close(&w.tw)
				}
				if f.wrap_contains {
					f.wrap_contains = false
					if c, has := w.d.arrays[n.array].contains.?; has {
						tw_open_object(&w.tw); sw_key(w, "not")
						tw_open_object(&w.tw); sw_key(w, "not")
						tw_open_object(&w.tw); sw_key(w, "contains")
						f.stage = .After_Wrap_Contains
						_ = sw_enter_schema(w, c, nil)
						continue outer
					}
				}
				tw_close(&w.tw)
				f.container_open = false
			}
			f.idx = 0
			f.stage = .Any_Of

		case .After_Wrap_Contains:
			a := w.d.arrays[n.array]
			if count, ok := a.min_contains.?; ok { sw_put_count(w, "minContains", count) }
			if count, ok := a.max_contains.?; ok { sw_put_count(w, "maxContains", count) }
			tw_close(&w.tw); tw_close(&w.tw); tw_close(&w.tw); tw_close(&w.tw)
			f.container_open = false
			f.idx = 0
			f.stage = .Any_Of

		case .Any_Of:
			if sw_step_list(w, f, "anyOf", n.any_of, .One_Of) { continue outer }

		case .One_Of:
			if sw_step_list(w, f, "oneOf", n.one_of, .Singles) { continue outer }

		case .Singles:
			singles := [6]Maybe(rules.Node_Index){n.not, n.cond.test, n.cond.then, n.cond.other, n.unevaluated_items, n.unevaluated_properties}
			for f.idx < 6 && !w.oom && w.tw.err == nil {
				k := f.idx
				f.idx += 1
				if id, ok := singles[k].?; ok {
					sw_key(w, SINGLE_KEYS[k])
					if sw_enter_schema(w, id, nil) { continue outer }
				}
			}
			f.idx = 0
			f.stage = .Prefix_Items if n.array >= 0 else (.Properties if n.object >= 0 else (.Defs if f.emit_defs else .Done))

		case .Prefix_Items:
			if sw_step_list(w, f, "prefixItems", w.d.arrays[n.array].prefix, .Array_Rest) { continue outer }

		case .Array_Rest:
			a := &w.d.arrays[n.array]
			if f.idx == 0 {
				f.idx = 1
				if a.items != rules.NONE {
					sw_key(w, "items")
					if sw_enter_schema(w, a.items, nil) { continue outer }
				}
			}
			if !w.oom && w.tw.err == nil && f.idx == 1 {
				f.idx = 2
				if c, has := a.contains.?; has && !(!a.evaluates_contains && w.has_uneval_items) {
					f.stage = .After_Contains
					f.idx = 0
					sw_key(w, "contains")
					_ = sw_enter_schema(w, c, nil)
					continue outer
				}
			}
			f.idx = 0
			f.stage = .Properties if n.object >= 0 else (.Defs if f.emit_defs else .Done)

		case .After_Contains:
			a := &w.d.arrays[n.array]
			if count, ok := a.min_contains.?; ok { sw_put_count(w, "minContains", count) }
			if count, ok := a.max_contains.?; ok { sw_put_count(w, "maxContains", count) }
			f.idx = 0
			f.stage = .Properties if n.object >= 0 else (.Defs if f.emit_defs else .Done)

		case .Properties:
			o := &w.d.objects[n.object]
			for int(f.idx) < len(o.members) && !w.oom && w.tw.err == nil {
				m := &o.members[f.idx]
				f.idx += 1
				if m.only_required { continue }
				if !f.container_open {
					sw_key(w, "properties")
					tw_open_object(&w.tw)
					f.container_open = true
				}
				sw_key_raw(w, "properties", m.name)
				if sw_enter_schema(w, m.node, &m.rules) { continue outer }
			}
			if w.oom || w.tw.err != nil { break outer }
			if f.container_open { tw_close(&w.tw); f.container_open = false }
			req_open := false
			for m in o.members {
				if !m.required { continue }
				if !req_open { sw_key(w, "required"); tw_open_array(&w.tw); req_open = true }
				tw_string(&w.tw, m.name)
			}
			if req_open { tw_close(&w.tw) }
			f.idx = 0
			f.stage = .Patterns if len(o.patterns) > 0 else .Object_Rest

		case .Patterns:
			o := &w.d.objects[n.object]
			if !f.container_open { sw_key(w, "patternProperties"); tw_open_object(&w.tw); f.container_open = true }
			for int(f.idx) < len(o.patterns) && !w.oom && w.tw.err == nil {
				p := o.patterns[f.idx]
				f.idx += 1
				sw_key_raw(w, "patternProperties", p.expression)
				if sw_enter_schema(w, p.node, nil) { continue outer }
			}
			if w.oom || w.tw.err != nil { break outer }
			tw_close(&w.tw)
			f.container_open = false
			f.idx = 0
			f.stage = .Object_Rest

		case .Object_Rest:
			o := &w.d.objects[n.object]
			if f.idx == 0 {
				f.idx = 1
				if o.additional != rules.NONE {
					sw_key(w, "additionalProperties")
					if sw_enter_schema(w, o.additional, nil) { continue outer }
				}
			}
			if !w.oom && w.tw.err == nil && f.idx == 1 {
				f.idx = 2
				if o.keys != rules.NONE {
					sw_key(w, "propertyNames")
					if sw_enter_schema(w, o.keys, nil) { continue outer }
				}
			}
			if w.oom || w.tw.err != nil { break outer }
			dep_req_open, has_dep_schemas := false, false
			for x in o.dependents {
				if x.node != nil { has_dep_schemas = true; continue }
				if !dep_req_open { sw_key(w, "dependentRequired"); tw_open_object(&w.tw); dep_req_open = true }
				sw_key_raw(w, "dependentRequired", x.name)
				tw_open_array(&w.tw)
				for s in x.required { tw_string(&w.tw, s) }
				tw_close(&w.tw)
			}
			if dep_req_open { tw_close(&w.tw) }
			f.idx = 0
			f.stage = .Dep_Schemas if has_dep_schemas else (.Defs if f.emit_defs else .Done)

		case .Dep_Schemas:
			o := &w.d.objects[n.object]
			for int(f.idx) < len(o.dependents) && !w.oom && w.tw.err == nil {
				x := o.dependents[f.idx]
				f.idx += 1
				node, ok := x.node.?
				if !ok { continue }
				if !f.container_open { sw_key(w, "dependentSchemas"); tw_open_object(&w.tw); f.container_open = true }
				sw_key_raw(w, "dependentSchemas", x.name)
				if sw_enter_schema(w, node, nil) { continue outer }
			}
			if w.oom || w.tw.err != nil { break outer }
			if f.container_open { tw_close(&w.tw); f.container_open = false }
			f.idx = 0
			f.stage = .Defs if f.emit_defs else .Done

		case .Defs:
			for int(f.idx) < len(w.defs) && !w.oom && w.tw.err == nil {
				at := w.defs[f.idx]
				f.idx += 1
				if at == f.node || at == w.d.root || home_of(w, at) != f.node { continue }
				if !f.container_open { sw_key(w, "$defs"); tw_open_object(&w.tw); f.container_open = true }
				sw_key_raw(w, "$defs", sw_ref_text(w, at)[len(DEFS):])
				if sw_enter_node(w, at, nil, false) { continue outer }
			}
			if w.oom || w.tw.err != nil { break outer }
			if f.container_open { tw_close(&w.tw); f.container_open = false }
			f.stage = .Done

		case .Done:
			tw_close(&w.tw)
			w.depth -= 1
		}
	}
}

@(private = "file")
dynamic_reached :: proc(w: ^Schema_Writer, name: string) -> bool {
	for u, j in w.uses {
		target, has := w.d.nodes[j].dynamic_ref.?
		if u == 0 || !has { continue }
		for x in w.d.anchors { if x.node == target && x.name == name { return true } }
	}
	return false
}

@(private = "file")
Count_Item :: struct { node: rules.Node_Index, by_ref: bool }

@(private = "file", cold)
count_grow :: #force_no_inline proc(w: ^Schema_Writer, ptr: ^[^]Count_Item, slen, scap: ^int) -> bool {
	new_cap := scap^ * 2
	fresh, err := make([]Count_Item, new_cap, w.allocator)
	if err != nil { w.oom = true; return false }
	copy(fresh, ptr^[:slen^])
	if scap^ > INLINE_COUNT { free(ptr^, w.allocator) }
	ptr^ = raw_data(fresh)
	scap^ = new_cap
	return true
}

@(private = "file")
count_push :: proc(w: ^Schema_Writer, ptr: ^[^]Count_Item, slen, scap: ^int, node: rules.Node_Index, by_ref: bool) {
	if node == rules.NONE { return }
	if slen^ == scap^ && !count_grow(w, ptr, slen, scap) { return }
	ptr^[slen^] = Count_Item{node, by_ref}
	slen^ += 1
}

@(private = "file")
count_uses :: proc(w: ^Schema_Writer, start: rules.Node_Index, start_by_ref: bool) {
	inline_buf: [INLINE_COUNT]Count_Item = ---
	stack_ptr: [^]Count_Item = &inline_buf[0]
	stack_len, stack_cap := 0, INLINE_COUNT
	defer if stack_cap > INLINE_COUNT { free(stack_ptr, w.allocator) }

	count_push(w, &stack_ptr, &stack_len, &stack_cap, start, start_by_ref)
	for stack_len > 0 && !w.oom {
		stack_len -= 1
		it := stack_ptr[stack_len]
		i := it.node
		prev := w.uses[i]
		seen := prev > 0
		next: u8 = 2 if it.by_ref || (seen && w.d.nodes[i].kinds != {}) || prev == 2 else 1
		w.uses[i] = next
		if prev != 2 && next == 2 {
			if _, err := append(&w.defs, i); err != nil { w.oom = true; return }
		}
		if seen { continue }
		w.reached += 1
		n := &w.d.nodes[i]
		if n.integer_spelled { sw_refuse(w, "integer") }
		if n.dynamic_ref != nil { w.anchored = true }
		if n.unevaluated_items != nil { w.has_uneval_items = true }
		if !w.asserts && n.rules.assert_format && rules.format_of(n.rules.format) != .None { w.asserts = true }
		if dr, has := n.dynamic_ref.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, dr, true) }
		if r, has := n.ref.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, r, true) }
		for c in n.any_of { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		for c in n.all_of { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		for c in n.one_of { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		if id, has := n.not.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.cond.test.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.cond.then.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.cond.other.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.unevaluated_items.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if id, has := n.unevaluated_properties.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) }
		if n.array >= 0 {
			a := w.d.arrays[n.array]
			for c in a.prefix { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
			count_push(w, &stack_ptr, &stack_len, &stack_cap, a.items, false)
			if c, has := a.contains.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, c, false) }
		}
		if n.object >= 0 {
			o := w.d.objects[n.object]
			for m in o.members {
				if !w.asserts && m.rules.assert_format && rules.format_of(m.rules.format) != .None { w.asserts = true }
				count_push(w, &stack_ptr, &stack_len, &stack_cap, m.node, false)
			}
			for p in o.patterns { count_push(w, &stack_ptr, &stack_len, &stack_cap, p.node, false) }
			for x in o.dependents { if id, has := x.node.?; has { count_push(w, &stack_ptr, &stack_len, &stack_cap, id, false) } }
			count_push(w, &stack_ptr, &stack_len, &stack_cap, o.additional, false)
			count_push(w, &stack_ptr, &stack_len, &stack_cap, o.keys, false)
		}
	}
}

@(private = "file")
DEFS :: "#/$defs/"

@(private = "file")
name_defs :: proc(w: ^Schema_Writer) {
	if non_zero_reserve(&w.refs_buf, 24 * len(w.defs)) != nil { w.oom = true; return }
	taken, terr := make(map[string]bool, max(16, len(w.defs)), w.allocator)
	if terr != nil { w.oom = true; return }
	owned_names: [dynamic]string
	owned_names.allocator = w.allocator
	defer {
		for s in owned_names { delete(s, w.allocator) }
		delete(owned_names)
		delete(taken)
	}
	keep_owned :: proc(w: ^Schema_Writer, owned: ^[dynamic]string, parts: ..string) -> (string, bool) {
		s, err := strings.concatenate(parts, w.allocator)
		if err != nil { w.oom = true; return "", false }
		if _, aerr := append(owned, s); aerr != nil { delete(s, w.allocator); w.oom = true; return "", false }
		return s, true
	}
	ibuf: [24]u8 = ---
	for j in w.defs {
		name := w.d.names[j] or_else ""
		if name == "" || taken[name] || !plain_name(name) {
			cand, ok := keep_owned(w, &owned_names, "n", strconv.write_int(ibuf[:], i64(j), 10))
			if !ok { return }
			for taken[cand] {
				cand, ok = keep_owned(w, &owned_names, cand, "_")
				if !ok { return }
			}
			name = cand
		}
		taken[name] = true
		off := len(w.refs_buf)
		if _, err := append(&w.refs_buf, DEFS); err != nil { w.oom = true; return }
		if _, err := append(&w.refs_buf, name); err != nil { w.oom = true; return }
		w.ref_spans[j] = {u32(off), u32(len(w.refs_buf) - off)}
	}
}

@(private = "file")
plain_name :: proc "contextless" (name: string) -> bool {
	for c in transmute([]u8)name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-' || c == '.') { return false }
	}
	return true
}

@(private = "file")
ID_PREFIX :: "https://schema.invalid/r"

@(private = "file")
id_of_buf :: proc(resource: rules.Node_Index, buf: ^[48]u8) -> string {
	copy(buf[:], ID_PREFIX)
	digits := strconv.write_int(buf[len(ID_PREFIX):], i64(resource), 10)
	return string(buf[:len(ID_PREFIX) + len(digits)])
}

@(private = "file")
sw_put_joined :: proc(w: ^Schema_Writer, key: string, parts: ..string) {
	total := 0
	for p in parts { total += len(p) }
	if total <= 128 {
		buf: [128]u8 = ---
		n := 0
		for p in parts { copy(buf[n:], p); n += len(p) }
		sw_put(w, key, string(buf[:n]))
		return
	}
	strings.builder_reset(&w.num_buf)
	for p in parts {
		if _, err := strings.write_string(&w.num_buf, p); err != nil { w.oom = true; return }
	}
	sw_put(w, key, strings.to_string(w.num_buf))
}

@(private = "file")
sw_put_ref :: proc(w: ^Schema_Writer, key: string, i: rules.Node_Index) {
	if !w.anchored {
		sw_put(w, key, "#" if i == w.d.root else sw_ref_text(w, i))
		return
	}
	id_buf: [48]u8 = ---
	id := id_of_buf(w.d.nodes[i].resource, &id_buf)
	if w.d.nodes[i].resource == i { sw_put(w, key, id); return }
	sw_put_joined(w, key, id, sw_ref_text(w, i))
}

@(private = "file")
home_of :: proc "contextless" (w: ^Schema_Writer, j: rules.Node_Index) -> rules.Node_Index {
	return w.d.root if (!w.anchored || w.d.nodes[j].resource == j) else w.d.nodes[j].resource
}

@(private = "file")
sw_enter_schema :: proc(w: ^Schema_Writer, i: rules.Node_Index, extra: ^rules.Rules) -> bool {
	if w.d.nodes[i].kinds == {} { tw_bool(&w.tw, false); return false }
	if w.uses[i] != 2 { return sw_enter_node(w, i, extra, false) }
	tw_open_object(&w.tw)
	sw_put_ref(w, "$ref", i)
	if extra != nil && extra^ != {} {
		if pat := sw_put_rules(w, extra^); pat != "" {
			sw_key(w, "allOf")
			tw_open_array(&w.tw)
			tw_open_object(&w.tw)
			sw_put(w, "pattern", pat)
			tw_close(&w.tw)
			tw_close(&w.tw)
		}
	}
	tw_close(&w.tw)
	return false
}

@(private = "file")
sw_enter_node :: proc(w: ^Schema_Writer, i: rules.Node_Index, extra: ^rules.Rules, is_root: bool) -> bool {
	n := &w.d.nodes[i]
	if n.kinds == {} { tw_bool(&w.tw, false); return false }
	tw_open_object(&w.tw)
	if is_root {
		sw_put(w, "$schema", DIALECT_URI if w.asserts else "https://json-schema.org/draft/2020-12/schema")
	}
	rl: rules.Rules
	if is_root {
		rl = n.rules
	} else if (extra == nil || extra^ == {}) && n.rules == {} {
		rl = {}
	} else {
		edge := extra^ if extra != nil else {}
		clash: string
		rl, clash = rules.merged(n, edge)
		if clash == "" && n.rules.assert_format && edge.assert_format && n.rules.format != edge.format { clash = "format" }
		if clash != "" { sw_refuse(w, clash) }
	}
	if w.anchored {
		if n.resource == i {
			id_buf: [48]u8 = ---
			sw_put(w, "$id", id_of_buf(i, &id_buf))
		}
		for x in w.d.anchors {
			if x.node == i {
				if strings.has_prefix(x.name, "$") {
					sw_put_joined(w, "$dynamicAnchor", "_", x.name[1:])
				} else {
					sw_put(w, "$dynamicAnchor", x.name)
				}
			}
		}
	}
	if n.kinds != rules.EVERY_KIND {
		sw_key(w, "type")
		many := card(n.kinds) > 1
		if many { tw_open_array(&w.tw) }
		for t in TYPE_KINDS { if t.kinds <= n.kinds { tw_string(&w.tw, t.name) } }
		if many { tw_close(&w.tw) }
	}
	if n.title != "" { sw_put(w, "title", n.title) }
	if n.description != "" { sw_put(w, "description", n.description) }
	if n.content_encoding != "" { sw_put(w, "contentEncoding", n.content_encoding) }
	if n.content_media_type != "" { sw_put(w, "contentMediaType", n.content_media_type) }
	if v, ok := n.default_of.?; ok { sw_key(w, "default"); tw_value(&w.tw, v, w.allocator) }
	if len(n.examples) > 0 {
		sw_key(w, "examples")
		tw_open_array(&w.tw)
		for v in n.examples { tw_value(&w.tw, v, w.allocator) }
		tw_close(&w.tw)
	}
	if n.deprecated { sw_key(w, "deprecated"); tw_bool(&w.tw, true) }
	if ref, ok := n.ref.?; ok { sw_put_ref(w, "$ref", ref) }
	if target, ok := n.dynamic_ref.?; ok && .Dynamic_Static in n.spelled {
		sw_put_ref(w, "$dynamicRef", target)
	} else if ok {
		for x in w.d.anchors {
			if x.node == target {
				id_buf: [48]u8 = ---
				id := id_of_buf(x.resource, &id_buf)
				if strings.has_prefix(x.name, "$") {
					sw_put_joined(w, "$dynamicRef", id, "#_", x.name[1:])
				} else {
					sw_put_joined(w, "$dynamicRef", id, "#", x.name)
				}
				break
			}
		}
	}
	if n.has_enum {
		sw_key(w, "enum")
		tw_open_array(&w.tw)
		for v in n.enum_of { tw_value(&w.tw, v, w.allocator) }
		tw_close(&w.tw)
	}
	if v, ok := n.const_of.?; ok { sw_key(w, "const"); tw_value(&w.tw, v, w.allocator) }

	format_pat := sw_put_rules(w, rl) if rl != {} else ""
	wrap_contains := n.array >= 0 && w.d.arrays[n.array].contains != nil && !w.d.arrays[n.array].evaluates_contains && w.has_uneval_items
	emit_defs := len(w.defs) > 0 && (is_root || (w.anchored && n.resource == i))

	stage: Node_Stage
	switch {
	case len(n.all_of) > 0 || format_pat != "" || wrap_contains: stage = .All_Of
	case len(n.any_of) > 0:                                      stage = .Any_Of
	case len(n.one_of) > 0:                                      stage = .One_Of
	case n.not != nil || n.cond != {} || n.unevaluated_items != nil || n.unevaluated_properties != nil:
		stage = .Singles
	case n.array >= 0:                                           stage = .Prefix_Items
	case n.object >= 0:                                          stage = .Properties
	case emit_defs:                                              stage = .Defs
	case:
		tw_close(&w.tw)
		return false
	}
	return sw_push_frame(w, Node_Frame{
		node          = i,
		stage         = stage,
		wrap_contains = wrap_contains,
		emit_defs     = emit_defs,
		format_pat    = format_pat,
	})
}

@(private = "file")
sw_put_rules :: proc(w: ^Schema_Writer, rl: rules.Rules) -> string {
	if rl.minimum != "" { sw_put_number(w, "exclusiveMinimum" if rl.exclusive_minimum else "minimum", rl.minimum) }
	if rl.maximum != "" { sw_put_number(w, "exclusiveMaximum" if rl.exclusive_maximum else "maximum", rl.maximum) }
	if rl.multiple_of != "" { sw_put_number(w, "multipleOf", rl.multiple_of) }
	if rl.min_length > 0 { sw_put_count(w, "minLength", rl.min_length) }
	if rl.min_items > 0 { sw_put_count(w, "minItems", rl.min_items) }
	if rl.min_members > 0 { sw_put_count(w, "minProperties", rl.min_members) }
	if c, ok := rl.max_length.?; ok { sw_put_count(w, "maxLength", c) }
	if c, ok := rl.max_items.?; ok { sw_put_count(w, "maxItems", c) }
	if c, ok := rl.max_members.?; ok { sw_put_count(w, "maxProperties", c) }
	spelled := rules.FORMAT_PATTERNS[rules.format_of(rl.format)] if rl.assert_format else ""
	if rl.pattern != "" || spelled != "" { sw_put(w, "pattern", rl.pattern if rl.pattern != "" else spelled) }
	if rl.format != "" { sw_put(w, "format", rl.format) }
	if rl.unique { sw_key(w, "uniqueItems"); tw_bool(&w.tw, true) }
	if rl.read_only { sw_key(w, "readOnly"); tw_bool(&w.tw, true) }
	if rl.write_only { sw_key(w, "writeOnly"); tw_bool(&w.tw, true) }
	if rl.markup != .Any {
		sw_key(w, "xml")
		tw_open_object(&w.tw)
		sw_put(w, "nodeType", NODE_TYPES[rl.markup])
		tw_close(&w.tw)
	}
	return spelled if rl.pattern != "" && spelled != rl.pattern else ""
}

@(private = "file", rodata)
NODE_TYPES := [rules.Markup_Node]string{.Any = "", .Attribute = "attribute", .Element = "element", .Text = "text"}

// `keyword` stops advancing at the first refused token, so the error names the keyword that was being written.
@(private = "file")
sw_key :: #force_inline proc(w: ^Schema_Writer, name: string) {
	if w.tw.err == nil { w.keyword = name }
	tw_key(&w.tw, name)
}

// A name the schema chose, under the keyword `owner` that holds it.
@(private = "file")
sw_key_raw :: #force_inline proc(w: ^Schema_Writer, owner, name: string) {
	if w.tw.err == nil { w.keyword = owner }
	tw_key(&w.tw, name)
}

@(private = "file")
sw_refuse :: proc(w: ^Schema_Writer, keyword: string) {
	if w.refused == "" { w.refused = keyword }
}

// True when `rules.write_decimal(rules.decimal_of(s))` is guaranteed to spell `s` byte-for-byte.
@(private = "file")
is_canonical_decimal :: proc "contextless" (s: string) -> bool {
	if s == "0" { return true }
	i := 0
	if i < len(s) && s[i] == '-' { i += 1 }
	if i >= len(s) { return false }
	if s[i] == '0' {
		i += 1
		if i >= len(s) || s[i] != '.' { return false }
		i += 1
		zeros := 0
		for i < len(s) && s[i] == '0' { zeros += 1; i += 1 }
		if zeros > 20 || i >= len(s) { return false }
		for ; i < len(s); i += 1 {
			if s[i] < '0' || s[i] > '9' { return false }
		}
		return s[len(s) - 1] != '0'
	}
	if s[i] < '1' || s[i] > '9' { return false }
	start := i
	i += 1
	for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
	if i == len(s) { return i - start <= 20 }
	if s[i] != '.' { return false }
	i += 1
	if i >= len(s) { return false }
	for ; i < len(s); i += 1 {
		if s[i] < '0' || s[i] > '9' { return false }
	}
	return s[len(s) - 1] != '0'
}

@(private = "file")
sw_put_number :: proc(w: ^Schema_Writer, name, text: string) {
	sw_key(w, name)
	if is_canonical_decimal(text) {
		tw_number(&w.tw, text)
		return
	}
	if rules.valid_decimal_text(text) {
		strings.builder_reset(&w.num_buf)
		rules.write_decimal(&w.num_buf, rules.decimal_of(text))
		tw_number(&w.tw, strings.to_string(w.num_buf))
		return
	}
	if strings.contains_any(text, "xX") {
		if n, ok := strconv.parse_i64_maybe_prefixed(text); ok { tw_int(&w.tw, n); return }
	}
	sw_refuse(w, name)
}

@(private = "file")
sw_put :: #force_inline proc(w: ^Schema_Writer, name, text: string) { sw_key(w, name); tw_string(&w.tw, text) }

@(private = "file")
sw_put_count :: #force_inline proc(w: ^Schema_Writer, name: string, n: u64) { sw_key(w, name); tw_uint(&w.tw, n) }
