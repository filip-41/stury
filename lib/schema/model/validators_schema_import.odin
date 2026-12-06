// Importing `"x-stury-validators"` from JSON Schema documents, registering onto a `Registry`, and validating documents.
// Iterative explicit heap stacks (zero unbounded native recursion), OOM-safe, WASM-clean.
package model

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(require_results)
extract_schema_validators :: proc(schema_doc: ^tape.Document, allocator := context.allocator, budget := tape.Budget{}) -> (sv: Schema_Validators, err: Error) {
	if schema_doc == nil || len(schema_doc.nodes) == 0 { return {}, Model_Error{kind = .Bad_Option, want = {text = "schema"}} }
	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, allocator, allocator); defer mem.dynamic_arena_destroy(&scratch_arena)
	out := make([dynamic]Validator_Binding, allocator)
	defer if err != nil { free_validator_bindings(out[:], allocator) }
	extract_schema_nodes(schema_doc, tape.ROOT, &out, allocator, mem.dynamic_arena_allocator(&scratch_arena), walk_limit(budget)) or_return
	return {bindings = out[:], allocator = allocator}, nil
}

// The member `name` of the object at `node`, the last one when it repeats.
@(private = "file")
doc_object_find :: proc(doc: ^tape.Document, node: tape.Node_Index, name: string) -> (tape.Node_Index, bool) {
	at, found := tape.member(tape.Reader{doc = doc}, node, name, .Last)
	return at, found == .Found
}

@(private = "file")
Doc_Member :: struct { node: tape.Node_Index, name: string }

// The members of the object at `parent` with their names, which `scratch` holds.
@(private = "file")
doc_members :: proc(doc: ^tape.Document, parent: tape.Node_Index, out: ^[dynamic]Doc_Member, scratch: runtime.Allocator) -> runtime.Allocator_Error {
	clear(out)
	r := tape.Reader{doc = doc}
	ch, p, cerr := tape.children(r, parent, scratch)
	if cerr != nil { return cerr }
	defer tape.destroy_children(&ch)
	if p != .Found { return nil }
	for {
		kn, vn, np := tape.next_child(r, &ch, .Last)
		if np != .Found { break }
		name, ok := clone_token_text(doc, doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch), scratch)
		if !ok { return .Out_Of_Memory }
		append(out, Doc_Member{vn, name}) or_return
	}
	return nil
}

@(private = "file")
extract_schema_nodes :: proc(doc: ^tape.Document, root: tape.Node_Index, out: ^[dynamic]Validator_Binding, allocator, scratch: runtime.Allocator, limit: int) -> Error {
	Frame :: struct { kind: enum u8 { Enter, Push_Step, Pop_Step, Leave_Node }, node: tape.Node_Index, step: Binding_Step }
	bad_tag :: proc(steps: []Binding_Step, want: string, a: runtime.Allocator) -> Error {
		ptr, perr := format_string_pointer(steps, a)
		if perr != nil { return perr }
		wt, werr := strings.clone(want, a)
		if werr != nil { delete(ptr, a); return werr }
		return Model_Error{kind = .Bad_Tag, pointer = ptr, want = {text = wt}, owned = len(ptr) > 0 || len(wt) > 0}
	}

	stack := make([dynamic]Frame, 0, 32, scratch) or_return
	steps := make([dynamic]Binding_Step, 0, 16, scratch) or_return
	active := make(map[tape.Node_Index]bool, 16, scratch) or_return
	props_buf := make([dynamic]Doc_Member, 0, 16, scratch) or_return
	append(&stack, Frame{kind = .Enter, node = root}) or_return

	for visits := 0; len(stack) > 0; {
		fr := pop(&stack)
		switch fr.kind {
		case .Pop_Step:   if len(steps) > 0 { pop(&steps) }
		case .Leave_Node: delete_key(&active, fr.node)
		case .Push_Step:
			append(&steps, fr.step) or_return
			append(&stack, Frame{kind = .Pop_Step}, Frame{kind = .Enter, node = fr.node}) or_return
		case .Enter:
			visits += 1
			if visits > limit { return Model_Error{kind = .Exceeded, want = {text = "validator schema extract"}} }
			node := fr.node
			if node == tape.NO_NODE || int(node) >= len(doc.nodes) || doc.nodes[node].kind != .Object || active[node] { continue }
			map_insert(&active, node, true) or_return
			append(&stack, Frame{kind = .Leave_Node, node = node}) or_return

			if vnode, has_v := doc_object_find(doc, node, X_STURY_VALIDATORS_KEY); has_v {
				if doc.nodes[vnode].kind != .Array { return bad_tag(steps[:], X_STURY_VALIDATORS_KEY, allocator) }
				elems, aok := extract_array(rules.Node_Ref{doc, vnode}, scratch)
				if !aok { return runtime.Allocator_Error.Out_Of_Memory }
				refs := make([]Named_Validator_Ref, len(elems), scratch) or_return
				buf: [128]u8 = ---
				for elem, i in elems {
					if rules.value_kind(elem) != .String { return bad_tag(steps[:], X_STURY_VALIDATORS_KEY, allocator) }
					s, owned, sok := rules.value_string(elem, buf[:], scratch)
					if !sok { return runtime.Allocator_Error.Out_Of_Memory }
					defer if owned { delete(s, scratch) }
					if !valid_validator_name(s) { return bad_tag(steps[:], s, allocator) }
					refs[i] = {name = strings.clone(s, scratch) or_return}
				}
				if len(refs) > 0 { push_validator_binding(steps[:], refs, out, allocator) or_return }
			}

			if all_node, has_all := doc_object_find(doc, node, "allOf"); has_all && doc.nodes[all_node].kind == .Array {
				elems, aok := extract_array(rules.Node_Ref{doc, all_node}, scratch)
				if !aok { return runtime.Allocator_Error.Out_Of_Memory }
				for i := len(elems) - 1; i >= 0; i -= 1 {
					if ref, is_ref := elems[i].(rules.Node_Ref); is_ref { append(&stack, Frame{kind = .Enter, node = ref.node}) or_return }
				}
			}
			for key in ([2]string{"additionalProperties", "items"}) {
				if sub, has := doc_object_find(doc, node, key); has && doc.nodes[sub].kind == .Object {
					append(&stack, Frame{kind = .Push_Step, node = sub, step = {wildcard = true}}) or_return
				}
			}
			if props_node, has_props := doc_object_find(doc, node, "properties"); has_props && doc.nodes[props_node].kind == .Object {
				doc_members(doc, props_node, &props_buf, scratch) or_return
				for i := len(props_buf) - 1; i >= 0; i -= 1 {
					append(&stack, Frame{kind = .Push_Step, node = props_buf[i].node, step = {name = props_buf[i].name}}) or_return
				}
			}
			if ref_node, has_ref := doc_object_find(doc, node, "$ref"); has_ref && doc.nodes[ref_node].kind == .String {
				if ref_text, rok := clone_token_text(doc, doc.nodes[ref_node], scratch); rok {
					if target, tok := resolve_local_def(doc, ref_text, scratch); tok { append(&stack, Frame{kind = .Enter, node = target}) or_return }
				}
			}
		}
	}
	return nil
}

@(private = "file")
resolve_local_def :: proc(doc: ^tape.Document, ref: string, scratch: runtime.Allocator) -> (tape.Node_Index, bool) {
	key, name := "", ""
	if strings.has_prefix(ref, "#/$defs/") { key, name = "$defs", ref[len("#/$defs/"):] } else if strings.has_prefix(ref, "#/definitions/") { key, name = "definitions", ref[len("#/definitions/"):] } else { return tape.NO_NODE, false }
	defs, ok := doc_object_find(doc, tape.ROOT, key)
	if !ok { return tape.NO_NODE, false }
	return doc_object_find(doc, defs, ref_def_name(name, scratch))
}

@(require_results)
register_schema_validators :: proc(reg: ^Registry, $T: typeid, schema_doc: ^tape.Document, tag := SHARED_TAG) -> Error {
	if reg == nil || schema_doc == nil || len(schema_doc.nodes) == 0 { return Model_Error{kind = .Bad_Option, want = {text = "schema"}} }
	alloc := reg.loads.allocator if reg.loads.allocator.procedure != nil else context.allocator
	sv := extract_schema_validators(schema_doc, alloc) or_return; defer schema_validators_destroy(&sv)
	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, alloc, alloc); defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)
	buf := make([dynamic]u8, 0, 32, scratch) or_return
	for b in sv.bindings {
		if len(b.validators) == 0 { continue }
		clear(&buf)
		for name, i in b.validators {
			if i > 0 { append(&buf, ',') or_return }
			append(&buf, ..transmute([]u8)string("validate=")) or_return
			append(&buf, ..transmute([]u8)name) or_return
		}
		rule_tag := string(buf[:])
		if len(b.pointer) == 0 {
			register_type(reg, Type_Rule{type = T, tag = rule_tag}) or_return
		} else if owner, field_name, matched := resolve_struct_field_path(type_info_of(T), b.pointer, tag, reg, scratch); matched {
			register_field(reg, Field_Rule_Of{type = owner, field = field_name, tag = rule_tag}) or_return
		}
	}
	return nil
}

@(private = "file")
resolve_struct_field_path :: proc(ti: ^runtime.Type_Info, pointer, tag_key: string, reg: ^Registry, scratch: runtime.Allocator) -> (owner: typeid, odin_field: string, ok: bool) {
	if ti == nil || len(pointer) == 0 || pointer[0] != '/' { return nil, "", false }
	cur_ti, rest := ti, pointer[1:]
	for {
		slash := strings.index_byte(rest, '/')
		seg, is_last := rest[:slash] if slash >= 0 else rest, slash < 0
		cur_ti = held_base(cur_ti)
		base := runtime.type_info_base(cur_ti)
		if seg == "*" {
			#partial switch v in base.variant {
			case ^runtime.Type_Info_Slice:                        cur_ti = v.elem
			case ^runtime.Type_Info_Dynamic_Array:                cur_ti = v.elem
			case ^runtime.Type_Info_Array:                        cur_ti = v.elem
			case ^runtime.Type_Info_Enumerated_Array:             if !v.is_sparse { cur_ti = v.elem } else { return nil, "", false }
			case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array: cur_ti = v.elem
			case ^runtime.Type_Info_Map:                          cur_ti = v.value
			case: return nil, "", false
			}
			if is_last { return nil, "", false }
			rest = rest[slash + 1:]; continue
		}
		st, is_st := base.variant.(^runtime.Type_Info_Struct)
		if !is_st { return nil, "", false }
		found_idx := -1
		for i in 0 ..< int(st.field_count) {
			fname := st.names[i]
			if fname == "_" { continue }
			ft, terr := parse_format_tag(st.tags[i], tag_key, scratch)
			if terr != nil || ft.refused != "" { return nil, "", false }
			if ft.skip { continue }
			wire := fname
			if ft.has_name { wire = ft.name } else if reg != nil && reg.naming.fields != .None {
				if rn, rerr := rename_text(fname, reg.naming.fields, scratch); rerr == nil { wire = rn }
			}
			if pointer_segment_equals(seg, wire) { found_idx = i; break }
		}
		if found_idx < 0 { return nil, "", false }
		if is_last { return cur_ti.id, st.names[found_idx], true }
		cur_ti, rest = st.types[found_idx], rest[slash + 1:]
	}
}

@(require_results)
validate_schema_validators :: proc(doc: ^tape.Document, sv: ^Schema_Validators, vr: ^Validator_Registry, sink: ^Sink = nil, allocator := context.allocator) -> Error {
	if doc == nil || len(doc.nodes) == 0 || sv == nil { return Model_Error{kind = .Bad_Option, want = {text = "document"}} }
	if len(sv.bindings) == 0 { return nil }
	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, allocator, allocator); defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)
	from := len(sink.entries) if sink != nil else 0
	first: Model_Error; oom := false; rep: Report; report_init(&rep, scratch); defer report_destroy(&rep)
	w := Doc_Walk{doc = doc, vr = vr, rep = &rep, sink = sink, first = &first, oom = &oom, allocator = allocator, scratch = scratch}
	w.steps.allocator, w.stack.allocator, w.kids.allocator = scratch, scratch, scratch
	reserve(&w.steps, 16); reserve(&w.stack, 32); reserve(&w.kids, 16)
	defer doc_walk_release(&w)
	for b in sv.bindings {
		clear(&w.steps)
		run_binding_on_doc(&w, b.pointer, b.validators)
		if oom || (sink == nil && first.kind != .None) { break }
	}
	if sink != nil { order_sink(sink, from) }
	if oom { error_destroy(first, allocator); return runtime.Allocator_Error.Out_Of_Memory }
	return first if first.kind != .None else nil
}

@(private = "file")
Doc_Frame :: struct {
	kind:       enum u8 { Enter, Push_Step, Pop_Step },
	node:       tape.Node_Index,
	pattern:    string,
	step:       tape.Step,
	key:        tape.Token, // with `member`, the name of the child, which Push_Step copies
	member:     bool,
	owned:      string, // a name copy that the Pop_Step frame frees
}

@(private = "file")
Doc_Child :: struct { node: tape.Node_Index, key: tape.Token, member: bool }

// The state of one walk of a document by the bindings of a `Schema_Validators`. `stack` holds the frames still to run,
// so the names it owns are freed at their Pop_Step and at most one copy per open level is alive.
@(private = "file")
Doc_Walk :: struct {
	doc:                ^tape.Document,
	vr:                 ^Validator_Registry,
	rep:                ^Report,
	sink:               ^Sink,
	first:              ^Model_Error,
	oom:                ^bool,
	allocator, scratch: runtime.Allocator,
	steps:              [dynamic]tape.Step,
	stack:              [dynamic]Doc_Frame,
	kids:               [dynamic]Doc_Child,
}

// Frees the names the pending frames own and empties the stack, which a walk that stopped early leaves full.
@(private = "file")
doc_walk_release :: proc(w: ^Doc_Walk) {
	for fr in w.stack { delete(fr.owned, w.allocator) }
	clear(&w.stack)
}

// The member name a pattern segment spells: `~0`, `~1` and `~2` stand for `~`, `/` and `*`. A copy comes from
// `allocator` and is `owned` by the caller.
@(private = "file")
segment_name :: proc(seg: string, allocator: runtime.Allocator) -> (name: string, owned, ok: bool) {
	if strings.index_byte(seg, '~') < 0 { return seg, false, true }
	buf, err := make([]u8, len(seg), allocator)
	if err != nil { return "", false, false }
	n := 0
	for i := 0; i < len(seg); i += 1 {
		c := seg[i]
		if c == '~' && i + 1 < len(seg) && seg[i + 1] >= '0' && seg[i + 1] <= '2' { c = POINTER_ESCAPES[seg[i + 1] - '0']; i += 1 }
		buf[n] = c; n += 1
	}
	return string(buf[:n]), true, true
}

@(private = "file")
run_binding_on_doc :: proc(w: ^Doc_Walk, root_pattern: string, validators: []string) {
	doc_walk_release(w)
	if !push_oom(w.oom, &w.stack, Doc_Frame{kind = .Enter, node = tape.ROOT, pattern = root_pattern}) { return }
	doc, rep, sink, first, oom := w.doc, w.rep, w.sink, w.first, w.oom
	r := tape.Reader{doc = doc}

	for len(w.stack) > 0 && !oom^ && !(sink == nil && first.kind != .None) {
		fr := pop(&w.stack)
		switch fr.kind {
		case .Pop_Step:
			if len(w.steps) > 0 { pop(&w.steps) }
			delete(fr.owned, w.allocator)
		case .Push_Step:
			step, owned := fr.step, fr.owned
			if fr.member {
				name, ok := clone_token_text(doc, fr.key, w.allocator)
				if !ok { oom^ = true; return }
				step, owned = tape.Name(name), name
			}
			if !push_oom(oom, &w.stack, Doc_Frame{kind = .Pop_Step, owned = owned}) { delete(owned, w.allocator); return }
			if !push_oom(oom, &w.steps, step) || !push_oom(oom, &w.stack, Doc_Frame{kind = .Enter, node = fr.node, pattern = fr.pattern}) { return }
		case .Enter:
			node, pattern := fr.node, fr.pattern
			if node == tape.NO_NODE || int(node) >= len(doc.nodes) { continue }
			if len(pattern) == 0 {
				val, at := rules.Value(rules.Node_Ref{doc, node}), doc.nodes[node].lo
				for vname in validators {
					nv, found := lookup_named_validator(w.vr, vname)
					if !found {
						_ = record_failure(sink, first, oom, w.allocator, .Missing_Validator, at, w.steps[:], "", {text = vname})
						if oom^ || sink == nil { return }
						continue
					}
					report_reset(rep)
					if nv.vfn != nil { nv.vfn(val, rep, nv.data) } else if nv.fn != nil { nv.fn(any{&val, typeid_of(rules.Value)}, rep, nv.data) }
					if (rep.failed || rep.oom) && !emit_report(rep, w.steps[:], at, nil, sink, first, oom, w.allocator, w.scratch) { return }
				}
				continue
			}
			if pattern[0] != '/' { continue }
			rest := pattern[1:]
			slash := strings.index_byte(rest, '/')
			seg, next_pat := rest[:slash] if slash >= 0 else rest, rest[slash:] if slash >= 0 else ""
			nk := doc.nodes[node].kind
			if nk != .Object && nk != .Array { continue }
			if seg == "*" {
				ch, p, cerr := tape.children(r, node, w.scratch)
				if cerr != nil { oom^ = true; return }
				if p != .Found { continue }
				clear(&w.kids)
				for {
					kn, vn, np := tape.next_child(r, &ch, .Last if nk == .Object else .Default)
					if np != .Found { break }
					child := Doc_Child{node = vn, member = nk == .Object}
					if child.member { child.key = doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch) }
					if !push_oom(oom, &w.kids, child) { tape.destroy_children(&ch); return }
				}
				tape.destroy_children(&ch)
				for i := len(w.kids) - 1; i >= 0; i -= 1 {
					kid := w.kids[i]
					if !push_oom(oom, &w.stack, Doc_Frame{kind = .Push_Step, node = kid.node, pattern = next_pat, step = tape.Index(i), key = kid.key, member = kid.member}) { return }
				}
			} else if nk == .Object {
				name, owned, ok := segment_name(seg, w.allocator)
				if !ok { oom^ = true; return }
				child, found := tape.member(r, node, name, .Last)
				if found != .Found { if owned { delete(name, w.allocator) }; continue }
				if !push_oom(oom, &w.stack, Doc_Frame{kind = .Push_Step, node = child, pattern = next_pat, step = tape.Name(name), owned = name if owned else ""}) { if owned { delete(name, w.allocator) }; return }
			} else if want_idx, append_end, iok := spell.array_index(seg); iok && !append_end {
				child, found := tape.element(r, node, want_idx)
				if found == .Found && !push_oom(oom, &w.stack, Doc_Frame{kind = .Push_Step, node = child, pattern = next_pat, step = tape.Index(want_idx)}) { return }
			}
		}
	}
}
