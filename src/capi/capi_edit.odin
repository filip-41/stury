package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Format-preserving overlay editing C ABI entry points over RFC 6901 JSON Pointer paths.

@(private = "file")
err_from_edit :: proc(a: ^Arena, e: edit.Error) -> Err {
	switch v in e {
	case edit.Refusal:
		return {code = .Edit_Refused, at = v.at, message = arena_cstring(a, v.detail, "edit refused")}
	case tape.Fault:
		return {code = .Syntax, at = v.at, message = arena_cstring(a, tape.fault_rule(v).message, "syntax error")}
	case tape.Exceeded:
		return {code = .Budget, at = v.at, message = "budget exceeded"}
	case tape.Bad_Option:
		return {code = .Invalid_Arg, at = tape.NO_BYTE, message = arena_cstring(a, v.option, "invalid edit option")}
	case runtime.Allocator_Error:
		return err_static(.No_Memory, "out of memory")
	}
	return err_static(.Edit_Refused, "edit refused")
}

@(private = "file")
follow_base_lookup :: proc "contextless" (ov: ^edit.Overlay, nb: tape.Node_Index, p: tape.Presence) -> (edit.Handle, tape.Node_Index, bool) {
	if p != .Found {
		return edit.NO_HANDLE, tape.NO_NODE, false
	}
	return ov.by_base[nb] or_else edit.NO_HANDLE, nb, true
}

// Parses an RFC 6901 JSON Pointer (`""` for root, `"/a/0/b"`, `"/a/-"` for array append) into concrete
// `tape.Step`s, resolving array indices, `-` append targets, and object keys against `ov`'s current structure.
@(private = "file")
resolve_pointer_steps :: proc(
	ov: ^edit.Overlay,
	pointer: string,
	for_delete: bool,
	alloc: runtime.Allocator,
) -> (
	steps: []tape.Step,
	parsed: spell.Pointer,
	err_code: Err_Code,
	err_msg: cstring,
) {
	perr: spell.Pointer_Error
	parsed, perr = spell.pointer_split(pointer, alloc)
	switch perr {
	case .None:
	case .Out_Of_Memory:
		return nil, {}, .No_Memory, "out of memory"
	case .Missing_Slash, .Bad_Escape:
		return nil, {}, .Invalid_Arg, "invalid JSON Pointer"
	}
	if len(parsed.tokens) == 0 {
		return nil, parsed, .Ok, nil
	}
	out_steps, serr := make([]tape.Step, len(parsed.tokens), alloc)
	if serr != nil {
		spell.pointer_destroy(parsed, alloc)
		return nil, {}, .No_Memory, "out of memory"
	}
	defer if err_code != .Ok {
		delete(out_steps, alloc)
		spell.pointer_destroy(parsed, alloc)
		parsed = {}
	}

	cur_h := ov.root
	cur_base := tape.ROOT
	have_cur := true

	for seg, i in parsed.tokens {
		cur_kind := tape.Kind.Null
		if have_cur {
			if cur_h != edit.NO_HANDLE {
				cur_kind = edit.node_kind(ov, cur_h)
			} else if cur_base != tape.NO_NODE && ov.base != nil && uint(cur_base) < uint(len(ov.base.nodes)) {
				cur_kind = ov.base.nodes[cur_base].kind
			} else {
				have_cur = false
			}
		}

		if have_cur && cur_kind == .Array {
			idx, append_end, is_idx := spell.array_index(seg)
			if append_end {
				if for_delete {
					return nil, parsed, .Edit_Refused, "cannot delete RFC 6901 '-' array append target"
				}
				arr_len := 0
				if cur_h != edit.NO_HANDLE {
					arr_len = edit.container_len(ov, cur_h)
				} else if cur_base != tape.NO_NODE && ov.base != nil && uint(cur_base) < uint(len(ov.base.nodes)) {
					arr_len = max(0, tape.child_count(ov.base, cur_base, ov.base.nodes[cur_base]))
				}
				out_steps[i] = tape.Index(arr_len)
				have_cur = false
			} else if is_idx {
				out_steps[i] = tape.Index(idx)
				if cur_h != edit.NO_HANDLE {
					nh, nb, found := edit.lookup_element(ov, cur_h, idx)
					cur_h, cur_base, have_cur = nh, nb, found
				} else if cur_base != tape.NO_NODE {
					nb, p := tape.element(edit.base_reader(ov), cur_base, idx)
					cur_h, cur_base, have_cur = follow_base_lookup(ov, nb, p)
				}
			} else {
				return nil, parsed, .Edit_Refused, "array pointer segment must be a non-negative integer or '-'"
			}
		} else if have_cur && cur_kind == .Object {
			out_steps[i] = tape.Name(seg)
			if cur_h != edit.NO_HANDLE {
				nh, nb, found := edit.lookup_member(ov, cur_h, seg)
				cur_h, cur_base, have_cur = nh, nb, found
			} else if cur_base != tape.NO_NODE {
				nb, p := tape.member(edit.base_reader(ov), cur_base, seg)
				cur_h, cur_base, have_cur = follow_base_lookup(ov, nb, p)
			}
		} else if have_cur {
			if seg == "-" {
				if for_delete {
					return nil, parsed, .Edit_Refused, "cannot delete RFC 6901 '-' array append target"
				}
				return nil, parsed, .Edit_Refused, "cannot append with '-' to non-array"
			}
			return nil, parsed, .Edit_Refused, "cannot traverse or edit child of non-container"
		} else {
			out_steps[i] = tape.Index(0) if (seg == "-" && !for_delete) else tape.Name(seg)
		}
	}

	return out_steps, parsed, .Ok, nil
}

@(private = "file")
free_pointer_steps :: proc(steps: []tape.Step, parsed: ^spell.Pointer, alloc: runtime.Allocator) {
	delete(steps, alloc)
	spell.pointer_destroy(parsed^, alloc)
}

@(export)
stury_overlay_new :: proc "c" (a: ^Arena, doc: ^tape.Document, out: ^^edit.Overlay) -> Err {
	context = runtime.default_context()
	if out != nil {
		out^ = nil
	}
	if doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	if out == nil {
		return err_static(.Invalid_Arg, "null output overlay pointer")
	}
	alloc := runtime.default_allocator()
	ov, aerr := new(edit.Overlay, alloc)
	if aerr != nil || ov == nil {
		return err_static(.No_Memory, "out of memory")
	}
	if ierr := edit.init(ov, doc, alloc); ierr != nil {
		free(ov, alloc)
		return err_from_edit(a, ierr)
	}
	out^ = ov
	return err_ok()
}

@(export)
stury_overlay_free :: proc "c" (ov: ^edit.Overlay) {
	if ov == nil {
		return
	}
	context = runtime.default_context()
	edit.destroy(ov)
	free(ov, runtime.default_allocator())
}

@(private = "file")
overlay_set_value :: proc(
	a: ^Arena,
	ov: ^edit.Overlay,
	pointer: [^]u8,
	pointer_len: c.size_t,
	val: edit.Edit_Value,
) -> Err {
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	ptr, ok := c_string(pointer, pointer_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid pointer buffer or length")
	}
	alloc := runtime.default_allocator()
	steps, owned, perr, pmsg := resolve_pointer_steps(ov, ptr, false, alloc)
	if perr != .Ok {
		return err_static(perr, pmsg)
	}
	defer free_pointer_steps(steps, &owned, alloc)

	if _, serr := edit.set_path(ov, steps, val); serr != nil {
		return err_from_edit(a, serr)
	}
	return err_ok()
}

@(export)
stury_overlay_set_raw :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	pointer: [^]u8,
	pointer_len: c.size_t,
	raw: [^]u8,
	raw_len: c.size_t,
) -> Err {
	context = runtime.default_context()
	raw_str, ok := c_string(raw, raw_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid raw value buffer or length")
	}
	return overlay_set_value(a, ov, pointer, pointer_len, edit.val_raw(raw_str))
}

@(export)
stury_overlay_set_string :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	pointer: [^]u8,
	pointer_len: c.size_t,
	val: [^]u8,
	val_len: c.size_t,
) -> Err {
	context = runtime.default_context()
	val_str, ok := c_string(val, val_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid string buffer or length")
	}
	return overlay_set_value(a, ov, pointer, pointer_len, edit.val_string(val_str))
}

@(export)
stury_overlay_set_int :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	pointer: [^]u8,
	pointer_len: c.size_t,
	val: i64,
) -> Err {
	context = runtime.default_context()
	return overlay_set_value(a, ov, pointer, pointer_len, edit.val_int(val))
}

@(export)
stury_overlay_del_path :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	pointer: [^]u8,
	pointer_len: c.size_t,
) -> Err {
	context = runtime.default_context()
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	ptr, ok := c_string(pointer, pointer_len)
	if !ok {
		return err_static(.Invalid_Arg, "invalid pointer buffer or length")
	}
	alloc := runtime.default_allocator()
	steps, owned, perr, pmsg := resolve_pointer_steps(ov, ptr, true, alloc)
	if perr != .Ok {
		return err_static(perr, pmsg)
	}
	defer free_pointer_steps(steps, &owned, alloc)

	if derr := edit.del_path(ov, steps); derr != nil {
		return err_from_edit(a, derr)
	}
	return err_ok()
}

@(export)
stury_overlay_commit :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	target: u32,
	reflow: bool,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, dropped); perr.code != .Ok {
		return perr
	}
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	target_spec: engine.Spec = nil
	if target != FORMAT_UNKNOWN {
		id, fmt_ok := format_id_from_c(target)
		if !fmt_ok {
			return err_static(.Invalid_Arg, "unknown target format id")
		}
		target_spec = engine.spec_of_id(id)
	}
	cres, cerr := engine.edit_commit(ov, target_spec, {reflow = reflow}, runtime.default_allocator())
	if cerr != nil {
		return err_from_edit(a, cerr)
	}
	defer edit.destroy_commit_result(&cres)

	return finish_arena_out(a, cres.bytes, cres.dropped, out, out_len, dropped)
}
