package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Format-preserving overlay editing C ABI entry points over RFC 6901 JSON Pointer paths.

@(private)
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

@(private = "file")
Json_Overlay_Frame :: struct {
	is_object:   bool,
	is_root:     bool,
	has_iter:    bool,
	iter:        tape.Children,
	elems:       [dynamic]edit.Handle,
	entries:     [dynamic]edit.Object_Entry,
	owned_keys:  [dynamic][]u8,
	pending_key: string,
}

@(private = "file")
destroy_json_overlay_frame :: proc(f: ^Json_Overlay_Frame, alloc: runtime.Allocator) {
	if f.has_iter {
		tape.destroy_children(&f.iter)
		f.has_iter = false
	}
	delete(f.elems)
	delete(f.entries)
	for kb in f.owned_keys {
		delete(kb, alloc)
	}
	delete(f.owned_keys)
}

@(private = "file")
json_node_to_overlay :: proc(
	a: ^Arena,
	ov: ^edit.Overlay,
	doc: ^tape.Document,
	root_at: tape.Node_Index,
	steps: []tape.Step,
	created: ^[dynamic]edit.Handle,
	alloc: runtime.Allocator,
) -> (
	h: edit.Handle,
	err: Err,
) {
	apply_val :: proc(
		a: ^Arena,
		ov: ^edit.Overlay,
		is_root: bool,
		steps: []tape.Step,
		val: edit.Edit_Value,
		created: ^[dynamic]edit.Handle,
	) -> (
		edit.Handle,
		Err,
	) {
		if is_root {
			res, serr := edit.set_path(ov, steps, val)
			if serr != nil {
				return edit.NO_HANDLE, err_from_edit(a, serr)
			}
			return res, err_ok()
		}
		nh, nerr := edit.new_node(ov, val)
		if nerr != nil {
			return edit.NO_HANDLE, err_from_edit(a, nerr)
		}
		if _, aerr := append(created, nh); aerr != nil {
			edit.discard_node(ov, nh)
			return edit.NO_HANDLE, err_static(.No_Memory, "out of memory")
		}
		return nh, err_ok()
	}

	start_node :: proc(
		a: ^Arena,
		ov: ^edit.Overlay,
		doc: ^tape.Document,
		reader: tape.Reader,
		at: tape.Node_Index,
		is_root: bool,
		steps: []tape.Step,
		created: ^[dynamic]edit.Handle,
		frames: ^[dynamic]Json_Overlay_Frame,
		alloc: runtime.Allocator,
	) -> (
		res: edit.Handle,
		done: bool,
		err: Err,
	) {
		if len(frames) > int(tape.DEFAULT_DEPTH) {
			return edit.NO_HANDLE, false, err_static(.Budget, "JSON value exceeds maximum nesting depth")
		}
		if uint(at) >= uint(len(doc.nodes)) {
			return edit.NO_HANDLE, false, err_static(.Syntax, "invalid JSON document node")
		}
		t := doc.nodes[at]
		#partial switch t.kind {
		case .Null:
			nh, nerr := apply_val(a, ov, is_root, steps, edit.val_null(), created)
			return nh, true, nerr
		case .False:
			nh, nerr := apply_val(a, ov, is_root, steps, edit.val_bool(false), created)
			return nh, true, nerr
		case .True:
			nh, nerr := apply_val(a, ov, is_root, steps, edit.val_bool(true), created)
			return nh, true, nerr
		case .Number:
			val: edit.Edit_Value
			if i, u, unsigned, exact := tape.number_exact(doc, at); exact {
				if unsigned {
					val = edit.Edit_Value{kind = .Uint, u = u}
				} else {
					val = edit.val_int(i)
				}
			} else {
				val = edit.val_number_text(string(tape.span_bytes(doc, t.lo, t.n)))
			}
			nh, nerr := apply_val(a, ov, is_root, steps, val, created)
			return nh, true, nerr
		case .String:
			s, owned, st := tape.decode_text(doc, at, nil, alloc)
			if st == .Out_Of_Memory {
				return edit.NO_HANDLE, false, err_static(.No_Memory, "out of memory")
			}
			if st != .Ok {
				return edit.NO_HANDLE, false, err_static(.Syntax, "invalid JSON string")
			}
			defer delete(owned, alloc)
			nh, nerr := apply_val(a, ov, is_root, steps, edit.val_string(s), created)
			return nh, true, nerr
		case .Array:
			f := Json_Overlay_Frame{is_object = false, is_root = is_root}
			cap_hint := max(0, tape.child_count(doc, at, t))
			elems, eerr := make([dynamic]edit.Handle, 0, cap_hint, alloc)
			if eerr != nil {
				return edit.NO_HANDLE, false, err_static(.No_Memory, "out of memory")
			}
			f.elems = elems
			c, p, cerr := tape.children(reader, at, alloc)
			if cerr != nil {
				destroy_json_overlay_frame(&f, alloc)
				return edit.NO_HANDLE, false, err_static(.No_Memory, "out of memory")
			}
			if p == .Found {
				f.iter = c
				f.has_iter = true
			} else {
				tape.destroy_children(&c)
			}
			if _, aerr := append(frames, f); aerr != nil {
				destroy_json_overlay_frame(&f, alloc)
				return edit.NO_HANDLE, false, err_static(.No_Memory, "out of memory")
			}
			return edit.NO_HANDLE, false, err_ok()
		case .Object:
			f := Json_Overlay_Frame{is_object = true, is_root = is_root}
			cap_hint := max(0, tape.child_count(doc, at, t))
			entries, eerr := make([dynamic]edit.Object_Entry, 0, cap_hint, alloc)
			if eerr != nil {
				return edit.NO_HANDLE, false, err_static(.No_Memory, "out of memory")
			}
			f.entries = entries
			f.owned_keys = make([dynamic][]u8, 0, 0, alloc)
			c, p, cerr := tape.children(reader, at, alloc)
			if cerr != nil {
				destroy_json_overlay_frame(&f, alloc)
				return edit.NO_HANDLE, false, err_static(.No_Memory, "out of memory")
			}
			if p == .Found {
				f.iter = c
				f.has_iter = true
			} else {
				tape.destroy_children(&c)
			}
			if _, aerr := append(frames, f); aerr != nil {
				destroy_json_overlay_frame(&f, alloc)
				return edit.NO_HANDLE, false, err_static(.No_Memory, "out of memory")
			}
			return edit.NO_HANDLE, false, err_ok()
		}
		return edit.NO_HANDLE, false, err_static(.Syntax, "unsupported JSON node kind")
	}

	frames := make([dynamic]Json_Overlay_Frame, 0, 16, alloc)
	defer {
		for &f in frames {
			destroy_json_overlay_frame(&f, alloc)
		}
		delete(frames)
	}

	reader := tape.Reader{doc = doc}
	root_h, root_done, root_err := start_node(a, ov, doc, reader, root_at, true, steps, created, &frames, alloc)
	if root_err.code != .Ok {
		return edit.NO_HANDLE, root_err
	}
	if root_done {
		return root_h, err_ok()
	}

	for len(frames) > 0 {
		top_idx := len(frames) - 1
		has_next := false
		kn, vn: tape.Node_Index
		if frames[top_idx].has_iter {
			np: tape.Presence
			kn, vn, np = tape.next_child(reader, &frames[top_idx].iter)
			has_next = (np == .Found)
		}
		if has_next {
			if frames[top_idx].is_object {
				ks, kowned, kst := tape.decode_text(doc, kn, nil, alloc)
				if kst == .Out_Of_Memory {
					return edit.NO_HANDLE, err_static(.No_Memory, "out of memory")
				}
				if kst != .Ok {
					return edit.NO_HANDLE, err_static(.Syntax, "invalid JSON object key")
				}
				if kowned != nil {
					if _, aerr := append(&frames[top_idx].owned_keys, kowned); aerr != nil {
						delete(kowned, alloc)
						return edit.NO_HANDLE, err_static(.No_Memory, "out of memory")
					}
				}
				frames[top_idx].pending_key = ks
			}
			ch, ch_done, ch_err := start_node(a, ov, doc, reader, vn, false, nil, created, &frames, alloc)
			if ch_err.code != .Ok {
				return edit.NO_HANDLE, ch_err
			}
			if ch_done {
				if frames[top_idx].is_object {
					if _, aerr := append(&frames[top_idx].entries, edit.Object_Entry{key = frames[top_idx].pending_key, value = ch}); aerr != nil {
						return edit.NO_HANDLE, err_static(.No_Memory, "out of memory")
					}
				} else {
					if _, aerr := append(&frames[top_idx].elems, ch); aerr != nil {
						return edit.NO_HANDLE, err_static(.No_Memory, "out of memory")
					}
				}
			}
			continue
		}

		f := pop(&frames)
		val := edit.val_object(f.entries[:]) if f.is_object else edit.val_array(f.elems[:])
		ch, ch_err := apply_val(a, ov, f.is_root, steps, val, created)
		destroy_json_overlay_frame(&f, alloc)
		if ch_err.code != .Ok {
			return edit.NO_HANDLE, ch_err
		}
		if f.is_root {
			return ch, err_ok()
		}
		parent := &frames[len(frames) - 1]
		if parent.is_object {
			if _, aerr := append(&parent.entries, edit.Object_Entry{key = parent.pending_key, value = ch}); aerr != nil {
				return edit.NO_HANDLE, err_static(.No_Memory, "out of memory")
			}
		} else {
			if _, aerr := append(&parent.elems, ch); aerr != nil {
				return edit.NO_HANDLE, err_static(.No_Memory, "out of memory")
			}
		}
	}
	return edit.NO_HANDLE, err_static(.Syntax, "invalid JSON document node")
}

@(export)
stury_overlay_set_json :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	pointer: [^]u8,
	pointer_len: c.size_t,
	json: [^]u8,
	json_len: c.size_t,
) -> Err {
	context = runtime.default_context()
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	ptr, pok := c_string(pointer, pointer_len)
	if !pok {
		return err_static(.Invalid_Arg, "invalid pointer buffer or length")
	}
	if json == nil && json_len == 0 {
		return err_static(.Invalid_Arg, "null JSON buffer")
	}
	json_bytes, jok := c_bytes(json, json_len)
	if !jok {
		return err_static(.Invalid_Arg, "invalid JSON buffer or length")
	}
	alloc := runtime.default_allocator()
	doc, berr := engine.build(json_bytes, engine.spec_of_id(.Json), {scratch = alloc}, alloc)
	if berr != nil {
		return err_from_tape(a, berr, json_bytes, engine.format_handle_of_id(.Json))
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) == 0 {
		return err_static(.Syntax, "empty JSON value")
	}

	steps, owned, perr, pmsg := resolve_pointer_steps(ov, ptr, false, alloc)
	if perr != .Ok {
		return err_static(perr, pmsg)
	}
	defer free_pointer_steps(steps, &owned, alloc)

	created := make([dynamic]edit.Handle, 0, 0, alloc)
	defer delete(created)

	_, jerr := json_node_to_overlay(a, ov, &doc, tape.ROOT, steps, &created, alloc)
	if jerr.code != .Ok {
		for ch in created {
			edit.discard_node(ov, ch)
		}
		return jerr
	}
	return err_ok()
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
	flags := STURY_COMMIT_REFLOW if reflow else u32(0)
	return stury_overlay_commit_ex(a, ov, target, flags, out, out_len, dropped)
}
