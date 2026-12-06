// JSON Schema `x-stury-validators` metadata export, import, annotation, and schema-driven document validation.
// Iterative explicit heap stacks (zero unbounded native recursion), OOM-safe, WASM-clean.
package model

import "base:runtime"
import "core:mem"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/schema/rules"
import jschema "stury:lib/schema/schema"

// Node visits one walk of a plan or a schema document may make when `Budget.steps` is 0. A plan whose types share fields
// is a graph, and a walk visits every path through it.
@(private = "file")
DEFAULT_VALIDATOR_WALK :: 65536

@(private)
walk_limit :: proc "contextless" (b: tape.Budget) -> int { return int(b.steps) if b.steps > 0 else DEFAULT_VALIDATOR_WALK }

// One instance-path binding of declarative named validators (`x-stury-validators`). The pointer is an RFC 6901 JSON
// Pointer in which a `*` segment stands for every member or element, and `~2` for a member named `*`.
Validator_Binding :: struct { pointer: string, validators: []string }

// A segment of a binding path: a member name, or the wildcard over members and elements.
@(private)
Binding_Step :: struct { name: string, wildcard: bool }

// Collection of named-validator bindings extracted from a `Model(T)` or a JSON Schema document.
Schema_Validators :: struct { bindings: []Validator_Binding, allocator: runtime.Allocator }

schema_validators_destroy :: proc(sv: ^Schema_Validators) {
	if sv == nil { return }
	free_validator_bindings(sv.bindings, sv.allocator)
	sv^ = {}
}

@(private)
free_validator_bindings :: proc(bindings: []Validator_Binding, a: runtime.Allocator) {
	for b in bindings {
		delete(b.pointer, a)
		for v in b.validators { delete(v, a) }
		delete(b.validators, a)
	}
	delete(bindings, a)
}

@(require_results)
model_validators :: proc(m: ^Model($T), direction := Direction.Load, allocator := context.allocator, budget := tape.Budget{}) -> (sv: Schema_Validators, err: Error) {
	if m == nil || len(m.plan.nodes) == 0 { return {}, Model_Error{kind = .Bad_Option, want = {text = "model"}} }
	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, allocator, allocator); defer mem.dynamic_arena_destroy(&scratch_arena)
	out := make([dynamic]Validator_Binding, allocator)
	defer if err != nil { free_validator_bindings(out[:], allocator) }
	collect_plan_validators(&m.plan, m.plan.root, direction, &out, allocator, mem.dynamic_arena_allocator(&scratch_arena), walk_limit(budget)) or_return
	return {bindings = out[:], allocator = allocator}, nil
}

@(private)
collect_plan_validators :: proc(plan: ^Type_Plan, root_idx: i32, dir: Direction, out: ^[dynamic]Validator_Binding, allocator, scratch: runtime.Allocator, limit: int) -> Error {
	Frame :: struct { kind: enum u8 { Enter, Push_Field, Pop_Step, Leave_Node }, node_idx: i32, step: Binding_Step, refs: []Named_Validator_Ref }
	stack := make([dynamic]Frame, 0, 32, scratch) or_return
	steps := make([dynamic]Binding_Step, 0, 16, scratch) or_return
	active := make(map[i32]bool, 16, scratch) or_return
	append(&stack, Frame{kind = .Enter, node_idx = root_idx}) or_return

	for visits := 0; len(stack) > 0; {
		fr := pop(&stack)
		switch fr.kind {
		case .Pop_Step:   if len(steps) > 0 { pop(&steps) }
		case .Leave_Node: delete_key(&active, fr.node_idx)
		case .Push_Field:
			append(&steps, fr.step) or_return
			if len(fr.refs) > 0 { push_validator_binding(steps[:], fr.refs, out, allocator) or_return }
			append(&stack, Frame{kind = .Pop_Step}, Frame{kind = .Enter, node_idx = fr.node_idx}) or_return
		case .Enter:
			visits += 1
			if visits > limit { return Model_Error{kind = .Exceeded, want = {text = "validator schema walk"}} }
			if fr.node_idx < 0 || int(fr.node_idx) >= len(plan.nodes) { continue }
			at, _ := unwrap_node(plan, fr.node_idx, false)
			if at < 0 { continue }
			tn := &plan.nodes[at]
			if len(tn.named_validators) > 0 { push_validator_binding(steps[:], tn.named_validators, out, allocator) or_return }
			if active[at] { continue }
			map_insert(&active, at, true) or_return
			append(&stack, Frame{kind = .Leave_Node, node_idx = at}) or_return
			#partial switch tn.kind {
			case .Struct:
				si := &plan.structs[tn.struct_idx]
				for i := len(si.fields) - 1; i >= 0; i -= 1 {
					f := &si.fields[i]
					if (dir == .Dump && .Write_Only in f.flags) || (dir == .Load && .Read_Only in f.flags) { continue }
					append(&stack, Frame{kind = .Push_Field, node_idx = f.node, step = {name = f.name}, refs = f.named_validators}) or_return
				}
			case .Slice, .Dynamic, .Array, .Fixed_List, .Map:
				append(&stack, Frame{kind = .Push_Field, node_idx = tn.child, step = {wildcard = true}}) or_return
			}
		}
	}
	return nil
}

@(private)
append_unique_validator_names :: proc(existing: []string, refs: []Named_Validator_Ref, a: runtime.Allocator) -> (grown: []string, changed: bool, err: runtime.Allocator_Error) {
	extra := 0
	for ref, i in refs {
		dup := false
		for s in existing { if s == ref.name { dup = true; break } }
		for j := 0; !dup && j < i; j += 1 { if refs[j].name == ref.name { dup = true } }
		if !dup { extra += 1 }
	}
	if extra == 0 { return existing, false, nil }
	out := make([]string, len(existing) + extra, a) or_return
	copied := 0
	defer if err != nil {
		for j in len(existing) ..< len(existing) + copied { delete(out[j], a) }
		delete(out, a)
	}
	copy(out, existing)
	k := len(existing)
	for ref in refs {
		dup := false
		for s in out[:k] { if s == ref.name { dup = true; break } }
		if !dup { out[k] = strings.clone(ref.name, a) or_return; k += 1; copied += 1 }
	}
	return out, true, nil
}

@(private)
push_validator_binding :: proc(steps: []Binding_Step, refs: []Named_Validator_Ref, out: ^[dynamic]Validator_Binding, a: runtime.Allocator) -> (err: runtime.Allocator_Error) {
	ptr := format_string_pointer(steps, a) or_return
	kept := false
	defer if !kept { delete(ptr, a) }
	for &b in out {
		if b.pointer != ptr { continue }
		grown, changed := append_unique_validator_names(b.validators, refs, a) or_return
		if changed { delete(b.validators, a); b.validators = grown }
		return nil
	}
	names, _ := append_unique_validator_names(nil, refs, a) or_return
	if _, aerr := append(out, Validator_Binding{pointer = ptr, validators = names}); aerr != nil {
		for s in names { delete(s, a) }; delete(names, a); return aerr
	}
	kept = true
	return nil
}

@(private)
format_string_pointer :: proc(steps: []Binding_Step, allocator: runtime.Allocator) -> (res: string, err: runtime.Allocator_Error) {
	if len(steps) == 0 { return "", nil }
	n := 0
	for s in steps { n += 1 + (1 if s.wildcard else 2 if s.name == "*" else spell.token_escaped_len(s.name)) }
	buf := make([]u8, n, allocator) or_return
	w := 0
	for s in steps {
		buf[w] = '/'; w += 1
		switch {
		case s.wildcard:    buf[w] = '*'; w += 1
		case s.name == "*": buf[w], buf[w + 1] = '~', '2'; w += 2
		case:               w += spell.token_escape(buf[w:], s.name)
		}
	}
	return string(buf), nil
}

// The `$defs` member a local `$ref` names by `tail`: percent escapes are decoded first, then `~1` and `~0`. A tail that does not
// decode names itself.
@(private)
ref_def_name :: proc(tail: string, scratch: runtime.Allocator) -> string {
	if strings.index_byte(tail, '%') < 0 && strings.index_byte(tail, '~') < 0 { return tail }
	hex :: proc "contextless" (c: u8) -> int {
		switch c {
		case '0' ..= '9': return int(c - '0')
		case 'a' ..= 'f': return int(c - 'a') + 10
		case 'A' ..= 'F': return int(c - 'A') + 10
		}
		return -1
	}
	buf, err := make([]u8, len(tail) + 1, scratch)
	if err != nil { return tail }
	buf[0] = '/'
	n := 1
	for i := 0; i < len(tail); i += 1 {
		c := tail[i]
		if c == '%' {
			if i + 2 >= len(tail) || hex(tail[i + 1]) < 0 || hex(tail[i + 2]) < 0 { return tail }
			c = u8(hex(tail[i + 1]) << 4 | hex(tail[i + 2])); i += 2
		}
		buf[n] = c; n += 1
	}
	parts, perr := spell.pointer_split(string(buf[:n]), scratch)
	if perr != .None || len(parts.tokens) != 1 { return tail }
	return parts.tokens[0]
}

// ============================================================================
// Exporting `"x-stury-validators"` into JSON Schema documents and JSON text
// ============================================================================

@(private)
annotate_schema_document_raw :: proc(plan: ^Type_Plan, schema_doc: ^tape.Document, direction: Direction, allocator: runtime.Allocator, limit: int) -> (doc: tape.Document, err: Error) {
	if plan == nil || schema_doc == nil || len(schema_doc.nodes) == 0 { return {}, Model_Error{kind = .Bad_Option, want = {text = "schema"}} }
	if !plan.has_named_validators {
		cloned, cerr := tape.clone_document(schema_doc, allocator)
		return cloned, cerr if cerr != nil else nil
	}
	ov: edit.Overlay
	if ierr := edit.init(&ov, schema_doc, allocator); ierr != nil {
		if aerr, is_oom := ierr.(runtime.Allocator_Error); is_oom { return {}, aerr }
		return {}, Model_Error{kind = .Bad_Option, want = {text = "overlay"}}
	}
	defer edit.destroy(&ov)
	root_h, rerr := edit.ensure_root(&ov)
	if rerr != nil {
		if aerr, is_oom := rerr.(runtime.Allocator_Error); is_oom { return {}, aerr }
		return {}, Model_Error{kind = .Bad_Option, want = {text = "root"}}
	}

	scratch_arena: mem.Dynamic_Arena; mem.dynamic_arena_init(&scratch_arena, allocator, allocator); defer mem.dynamic_arena_destroy(&scratch_arena)
	annotate_schema_nodes(plan, plan.root, direction, &ov, root_h, mem.dynamic_arena_allocator(&scratch_arena), limit) or_return
	mat, merr := edit.materialize_subtree(&ov, root_h, allocator = allocator)
	if merr != nil {
		if aerr, is_oom := merr.(runtime.Allocator_Error); is_oom { return {}, aerr }
		return {}, Model_Error{kind = .Unsupported, want = {text = "materialize"}}
	}
	return mat, nil
}

// The JSON Schema document of `m`, with the validators it names, freed by `tape.destroy_document`. The caller spells it
// in the format it wants.
@(require_results)
schema_document :: proc(m: ^Model($T), direction := Direction.Load, allocator := context.allocator, budget := tape.Budget{}) -> (doc: tape.Document, err: Error) {
	if m == nil { return {}, Model_Error{kind = .Bad_Option, want = {text = "model"}} }
	return schema_document_raw(&m.plan, m.judging, direction, allocator, walk_limit(budget))
}

@(private)
schema_document_raw :: proc(plan: ^Type_Plan, judging: ^Applied, direction: Direction, allocator: runtime.Allocator, limit: int) -> (doc: tape.Document, err: Error) {
	if plan == nil || len(plan.nodes) == 0 { return {}, Model_Error{kind = .Bad_Option, want = {text = "model"}} }
	desc := describe(plan, direction, allocator, judging) or_return; defer rules.description_destroy(&desc)
	written, serr := jschema.write_schema(&desc, allocator)
	if serr.kind != .None {
		kind := serr.kind
		jschema.error_destroy(&serr)
		if kind == .No_Memory { return {}, runtime.Allocator_Error.Out_Of_Memory }
		return {}, Model_Error{kind = .Unsupported, want = {text = "schema"}}
	}
	if !plan.has_named_validators { return written, nil }
	defer tape.destroy_document(&written)
	return annotate_schema_document_raw(plan, &written, direction, allocator, limit)
}

@(private)
overlay_child_handle :: proc(ov: ^edit.Overlay, parent: edit.Handle, key: string) -> edit.Handle {
	h, base, ok := edit.lookup_member(ov, parent, key)
	if !ok { return edit.NO_HANDLE }
	if h != edit.NO_HANDLE { return h }
	if base == tape.NO_NODE { return edit.NO_HANDLE }
	nh, err := edit.handle_for_base(ov, base)
	return nh if err == nil else edit.NO_HANDLE
}

@(private)
schema_resolve_ref_handle :: proc(ov: ^edit.Overlay, root_h, h: edit.Handle, scratch: runtime.Allocator) -> edit.Handle {
	ref_h, ref_base, has_ref := edit.lookup_member(ov, h, "$ref")
	if !has_ref { return h }
	ref_str := ""
	ok := false
	if ref_h != edit.NO_HANDLE {
		if n, nok := edit.get_node(ov, ref_h); nok && n.state == .Replaced && n.val.kind == .String {
			cl, err := strings.clone(n.val.text, scratch); ref_str, ok = cl, err == nil
		}
	} else if ref_base != tape.NO_NODE && ov.base != nil && int(ref_base) < len(ov.base.nodes) && ov.base.nodes[ref_base].kind == .String {
		ref_str, ok = clone_token_text(ov.base, ov.base.nodes[ref_base], scratch)
	}
	if !ok || !strings.has_prefix(ref_str, "#/$defs/") { return h }
	dh := overlay_child_handle(ov, root_h, "$defs")
	if dh == edit.NO_HANDLE { return h }
	th := overlay_child_handle(ov, dh, ref_def_name(ref_str[len("#/$defs/"):], scratch))
	return th if th != edit.NO_HANDLE else h
}

@(private)
overlay_set_validators :: proc(ov: ^edit.Overlay, obj_h: edit.Handle, refs: []Named_Validator_Ref, scratch: runtime.Allocator) -> Error {
	if len(refs) == 0 || obj_h == edit.NO_HANDLE { return nil }
	names := make([dynamic]string, 0, len(refs) + 2, scratch)
	push_u :: proc(names: ^[dynamic]string, s: string) -> runtime.Allocator_Error {
		for n in names { if n == s { return nil } }
		_, err := append(names, s); return err
	}
	if vh, vbase, found := edit.lookup_member(ov, obj_h, X_STURY_VALIDATORS_KEY); found {
		if vh != edit.NO_HANDLE {
			if n, ok := edit.get_node(ov, vh); ok && n.state == .Replaced && n.val.kind == .Array {
				for eh in n.elems {
					if en, eok := edit.get_node(ov, eh); eok && en.state == .Replaced && en.val.kind == .String {
						push_u(&names, strings.clone(en.val.text, scratch) or_return) or_return
					}
				}
			}
		} else if vbase != tape.NO_NODE && ov.base != nil && int(vbase) < len(ov.base.nodes) && ov.base.nodes[vbase].kind == .Array {
			elems, aok := extract_array(rules.Node_Ref{ov.base, vbase}, scratch)
			if !aok { return runtime.Allocator_Error.Out_Of_Memory }
			buf: [128]u8 = ---
			for elem in elems {
				if rules.value_kind(elem) != .String { continue }
				s, owned, sok := rules.value_string(elem, buf[:], scratch)
				if !sok { return runtime.Allocator_Error.Out_Of_Memory }
				defer if owned { delete(s, scratch) }
				push_u(&names, strings.clone(s, scratch) or_return) or_return
			}
		}
	}
	for ref in refs { push_u(&names, ref.name) or_return }
	elems := make([]edit.Handle, len(names), scratch) or_return
	for name, i in names {
		sh, serr := edit.new_node(ov, edit.val_string(name))
		if serr != nil { return runtime.Allocator_Error.Out_Of_Memory }
		elems[i] = sh
	}
	if _, merr := edit.set_member(ov, obj_h, X_STURY_VALIDATORS_KEY, edit.val_array(elems)); merr != nil {
		if aerr, is_oom := merr.(runtime.Allocator_Error); is_oom { return aerr }
		return Model_Error{kind = .Unsupported, want = {text = X_STURY_VALIDATORS_KEY}}
	}
	return nil
}

@(private)
annotate_schema_nodes :: proc(plan: ^Type_Plan, root_idx: i32, dir: Direction, ov: ^edit.Overlay, root_h: edit.Handle, scratch: runtime.Allocator, limit: int) -> Error {
	Frame :: struct { kind: enum u8 { Enter, Leave_Node }, node_idx: i32, cur_h: edit.Handle }
	stack := make([dynamic]Frame, 0, 32, scratch) or_return
	active := make(map[i32]bool, 16, scratch) or_return
	append(&stack, Frame{kind = .Enter, node_idx = root_idx, cur_h = root_h}) or_return

	for visits := 0; len(stack) > 0; {
		fr := pop(&stack)
		if fr.kind == .Leave_Node { delete_key(&active, fr.node_idx); continue }
		visits += 1
		if visits > limit { return Model_Error{kind = .Exceeded, want = {text = "validator schema annotate"}} }
		if fr.node_idx < 0 || fr.cur_h == edit.NO_HANDLE { continue }
		at, _ := unwrap_node(plan, fr.node_idx, false)
		if at < 0 { continue }
		tn := &plan.nodes[at]
		target_h := schema_resolve_ref_handle(ov, root_h, fr.cur_h, scratch)
		if len(tn.named_validators) > 0 { overlay_set_validators(ov, target_h, tn.named_validators, scratch) or_return }
		if active[at] { continue }
		map_insert(&active, at, true) or_return
		append(&stack, Frame{kind = .Leave_Node, node_idx = at}) or_return

		#partial switch tn.kind {
		case .Struct:
			ph := overlay_child_handle(ov, target_h, "properties")
			if ph == edit.NO_HANDLE { continue }
			si := &plan.structs[tn.struct_idx]
			for i := len(si.fields) - 1; i >= 0; i -= 1 {
				f := &si.fields[i]
				if (dir == .Dump && .Write_Only in f.flags) || (dir == .Load && .Read_Only in f.flags) { continue }
				field_obj := overlay_child_handle(ov, ph, f.name)
				if field_obj == edit.NO_HANDLE { continue }
				if len(f.named_validators) > 0 { overlay_set_validators(ov, field_obj, f.named_validators, scratch) or_return }
				append(&stack, Frame{kind = .Enter, node_idx = f.node, cur_h = field_obj}) or_return
			}
		case .Slice, .Dynamic, .Array, .Fixed_List, .Map:
			ch := overlay_child_handle(ov, target_h, "additionalProperties" if tn.kind == .Map else "items")
			if ch != edit.NO_HANDLE { append(&stack, Frame{kind = .Enter, node_idx = tn.child, cur_h = ch}) or_return }
		}
	}
	return nil
}
