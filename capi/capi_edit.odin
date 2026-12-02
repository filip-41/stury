package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"

// Format-preserving overlay editing C ABI entry points over RFC 6901 JSON Pointer paths.

@(private = "file")
parse_pointer_index :: proc "contextless" (seg: string) -> (idx: int, ok: bool) {
	if len(seg) == 0 {
		return 0, false
	}
	if len(seg) > 1 && seg[0] == '0' {
		return 0, false
	}
	v: u64
	for i in 0 ..< len(seg) {
		ch := seg[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		d := u64(ch - '0')
		if v > (u64(max(int)) - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return int(v), true
}

@(private = "file")
unescape_pointer_seg :: proc(seg: string, alloc: runtime.Allocator) -> (out: string, owned: bool, err_code: Err_Code) {
	has_tilde := false
	for i in 0 ..< len(seg) {
		if seg[i] == '~' {
			has_tilde = true
			break
		}
	}
	if !has_tilde {
		return seg, false, .Ok
	}
	buf, aerr := make([dynamic]u8, 0, len(seg), alloc)
	if aerr != nil {
		return "", false, .No_Memory
	}
	for i := 0; i < len(seg); i += 1 {
		ch := seg[i]
		if ch == '~' {
			if i + 1 >= len(seg) {
				delete(buf)
				return "", false, .Invalid_Arg
			}
			next := seg[i + 1]
			if next == '0' {
				ch = '~'
			} else if next == '1' {
				ch = '/'
			} else {
				delete(buf)
				return "", false, .Invalid_Arg
			}
			i += 1
		}
		if _, perr := append(&buf, ch); perr != nil {
			delete(buf)
			return "", false, .No_Memory
		}
	}
	return string(buf[:]), true, .Ok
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
	owned_names: [dynamic]string,
	err_code: Err_Code,
	err_msg: cstring,
) {
	if len(pointer) == 0 {
		return nil, {}, .Ok, nil
	}
	if pointer[0] != '/' {
		return nil, {}, .Invalid_Arg, "invalid JSON Pointer"
	}
	out_steps, serr := make([dynamic]tape.Step, 0, 8, alloc)
	if serr != nil {
		return nil, {}, .No_Memory, "out of memory"
	}
	owned_names = make([dynamic]string, 0, 4, alloc)
	defer if err_code != .Ok {
		delete(out_steps)
		for s in owned_names {
			delete(s, alloc)
		}
		delete(owned_names)
		owned_names = {}
	}

	cur_h := ov.root
	cur_base := tape.ROOT
	have_cur := true

	pos := 1
	for {
		end := pos
		for end < len(pointer) && pointer[end] != '/' {
			end += 1
		}
		raw_seg := pointer[pos:end]
		seg, owned, uerr := unescape_pointer_seg(raw_seg, alloc)
		if uerr != .Ok {
			return nil, owned_names, uerr, "out of memory" if uerr == .No_Memory else "invalid JSON Pointer"
		}
		if owned {
			if _, aerr := append(&owned_names, seg); aerr != nil {
				delete(seg, alloc)
				return nil, owned_names, .No_Memory, "out of memory"
			}
		}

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
			if seg == "-" {
				if for_delete {
					return nil, owned_names, .Edit_Refused, "cannot delete RFC 6901 '-' array append target"
				}
				arr_len := 0
				if cur_h != edit.NO_HANDLE {
					arr_len = edit.container_len(ov, cur_h)
				} else if cur_base != tape.NO_NODE && ov.base != nil && uint(cur_base) < uint(len(ov.base.nodes)) {
					arr_len = max(0, tape.child_count(ov.base, cur_base, ov.base.nodes[cur_base]))
				}
				if _, aerr := append(&out_steps, tape.Step(tape.Index(arr_len))); aerr != nil {
					return nil, owned_names, .No_Memory, "out of memory"
				}
				have_cur = false
			} else if idx, is_idx := parse_pointer_index(seg); is_idx {
				if _, aerr := append(&out_steps, tape.Step(tape.Index(idx))); aerr != nil {
					return nil, owned_names, .No_Memory, "out of memory"
				}
				if cur_h != edit.NO_HANDLE {
					nh, nb, found := edit.lookup_element(ov, cur_h, idx)
					cur_h, cur_base, have_cur = nh, nb, found
				} else if cur_base != tape.NO_NODE {
					nb, p := tape.element(tape.Reader{doc = ov.base}, cur_base, idx)
					if p == .Found {
						cur_h = ov.by_base[nb] or_else edit.NO_HANDLE
						cur_base = nb
						have_cur = true
					} else {
						have_cur = false
					}
				}
			} else {
				return nil, owned_names, .Edit_Refused, "array pointer segment must be a non-negative integer or '-'"
			}
		} else if have_cur && cur_kind == .Object {
			if _, aerr := append(&out_steps, tape.Step(tape.Name(seg))); aerr != nil {
				return nil, owned_names, .No_Memory, "out of memory"
			}
			if cur_h != edit.NO_HANDLE {
				nh, nb, found := edit.lookup_member(ov, cur_h, seg)
				cur_h, cur_base, have_cur = nh, nb, found
			} else if cur_base != tape.NO_NODE {
				nb, p := tape.member(tape.Reader{doc = ov.base}, cur_base, seg)
				if p == .Found {
					cur_h = ov.by_base[nb] or_else edit.NO_HANDLE
					cur_base = nb
					have_cur = true
				} else {
					have_cur = false
				}
			}
		} else if have_cur {
			if seg == "-" {
				if for_delete {
					return nil, owned_names, .Edit_Refused, "cannot delete RFC 6901 '-' array append target"
				}
				return nil, owned_names, .Edit_Refused, "cannot append with '-' to non-array"
			}
			return nil, owned_names, .Edit_Refused, "cannot traverse or edit child of non-container"
		} else {
			if seg == "-" && !for_delete {
				if _, aerr := append(&out_steps, tape.Step(tape.Index(0))); aerr != nil {
					return nil, owned_names, .No_Memory, "out of memory"
				}
			} else {
				if _, aerr := append(&out_steps, tape.Step(tape.Name(seg))); aerr != nil {
					return nil, owned_names, .No_Memory, "out of memory"
				}
			}
		}

		if end >= len(pointer) {
			break
		}
		pos = end + 1
	}

	return out_steps[:], owned_names, .Ok, nil
}

@(private = "file")
free_pointer_steps :: proc(steps: []tape.Step, owned_names: ^[dynamic]string, alloc: runtime.Allocator) {
	delete(steps, alloc)
	for s in owned_names^ {
		delete(s, alloc)
	}
	delete(owned_names^)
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
	if aerr != nil {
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
	alloc := ov.allocator
	edit.destroy(ov)
	if alloc.procedure != nil {
		free(ov, alloc)
	}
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
	if out != nil {
		out^ = nil
	}
	if out_len != nil {
		out_len^ = 0
	}
	if dropped != nil {
		dropped^ = 0
	}
	if a == nil {
		return err_static(.Invalid_Arg, "null arena")
	}
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	if out == nil || out_len == nil {
		return err_static(.Invalid_Arg, "null output pointer")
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

	if len(cres.bytes) > 0 {
		copied, aerr := make([]u8, len(cres.bytes), arena_allocator(a))
		if aerr != nil {
			return err_static(.No_Memory, "out of memory")
		}
		copy(copied, cres.bytes)
		out^ = raw_data(copied)
		out_len^ = c.size_t(len(copied))
	}
	if dropped != nil {
		dropped^ = facts_to_u32(cres.dropped)
	}
	return err_ok()
}
