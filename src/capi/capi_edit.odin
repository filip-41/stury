package capi

import "base:runtime"
import "core:c"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:stury"

// Format-preserving overlay editing C ABI entry points over RFC 6901 JSON Pointer paths and jq updates.

STURY_COMMIT_REFLOW             :: u32(1) << 0
STURY_COMMIT_EDIT_ANCHORS       :: u32(1) << 1
STURY_COMMIT_OVERWRITE_FORMULAS :: u32(1) << 2

@(private = "file")
err_from_edit :: proc(a: ^Arena, e: edit.Error) -> Err {
	switch v in e {
	case edit.Refusal:
		return {code = .Edit_Refused, at = v.at, message = arena_cstring(a, v.detail, "edit refused")}
	case tape.Fault:
		return err_from_tape(a, v, nil, {}, has_fmt = false)
	case tape.Exceeded:
		return err_from_tape(a, v, nil, {}, has_fmt = false)
	case tape.Bad_Option:
		return err_from_tape(a, v, nil, {}, has_fmt = false)
	case runtime.Allocator_Error:
		return err_from_tape(a, v, nil, {}, has_fmt = false)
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
resolve_overlay_pointer :: proc(
	ov: ^edit.Overlay,
	pointer: [^]u8,
	pointer_len: c.size_t,
	for_delete: bool,
	alloc: runtime.Allocator,
) -> (
	steps: []tape.Step,
	parsed: spell.Pointer,
	noop: bool,
	err: Err,
) {
	if ov == nil {
		return nil, {}, false, err_static(.Invalid_Arg, "null overlay")
	}
	ptr, ok := c_string(pointer, pointer_len)
	if !ok {
		return nil, {}, false, err_static(.Invalid_Arg, "invalid pointer buffer or length")
	}
	perr: spell.Pointer_Error
	parsed, perr = spell.pointer_split(ptr, alloc)
	switch perr {
	case .None:
	case .Out_Of_Memory:
		return nil, {}, false, err_static(.No_Memory, "out of memory")
	case .Missing_Slash, .Bad_Escape:
		return nil, {}, false, err_static(.Invalid_Arg, "invalid JSON Pointer")
	}
	if len(parsed.tokens) == 0 {
		return nil, parsed, false, err_ok()
	}
	out_steps, serr := make([]tape.Step, len(parsed.tokens), alloc)
	if serr != nil {
		spell.pointer_destroy(parsed, alloc)
		return nil, {}, false, err_static(.No_Memory, "out of memory")
	}
	defer if err.code != .Ok || noop {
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
					return nil, parsed, false, err_static(.Edit_Refused, "cannot delete RFC 6901 '-' array append target")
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
				if for_delete {
					return nil, parsed, true, err_ok()
				}
				return nil, parsed, false, err_static(.Edit_Refused, "array pointer segment must be a non-negative integer or '-'")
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
					return nil, parsed, false, err_static(.Edit_Refused, "cannot delete RFC 6901 '-' array append target")
				}
				return nil, parsed, false, err_static(.Edit_Refused, "cannot append with '-' to non-array")
			}
			if for_delete {
				return nil, parsed, true, err_ok()
			}
			return nil, parsed, false, err_static(.Edit_Refused, "cannot traverse or edit child of non-container")
		} else {
			out_steps[i] = tape.Index(0) if (seg == "-" && !for_delete) else tape.Name(seg)
		}
	}

	return out_steps, parsed, false, err_ok()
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
	alloc := runtime.default_allocator()
	steps, owned, _, perr := resolve_overlay_pointer(ov, pointer, pointer_len, false, alloc)
	if perr.code != .Ok { return perr }
	defer free_pointer_steps(steps, &owned, alloc)
	if json == nil && json_len == 0 {
		return err_static(.Invalid_Arg, "null JSON buffer")
	}
	json_bytes, jok := c_bytes(json, json_len)
	if !jok {
		return err_static(.Invalid_Arg, "invalid JSON buffer or length")
	}
	doc, berr := engine.build(json_bytes, engine.spec_of_id(.Json), {scratch = alloc}, alloc)
	if berr != nil {
		return err_from_tape(a, berr, json_bytes, .Json, decompressed = true)
	}
	defer tape.destroy_document(&doc)
	if len(doc.nodes) == 0 {
		return err_static(.Syntax, "empty JSON value")
	}

	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)
	doc_val, dst := query.document_value(&h, doc, owned = false)
	if dst != .Ok {
		return err_static(.No_Memory, "out of memory")
	}
	defer query.release(&h, doc_val)

	tmp_h, terr := edit.new_node(ov, edit.val_null())
	if terr != nil {
		return err_from_edit(a, terr)
	}
	if werr := query.write_value_to_handle(&h, ov, tmp_h, doc_val); werr != nil {
		edit.discard_node(ov, tmp_h)
		return err_from_edit(a, werr)
	}
	dst_h, serr := edit.set_path(ov, steps, edit.val_null())
	if serr != nil {
		edit.discard_node(ov, tmp_h)
		return err_from_edit(a, serr)
	}
	if merr := edit.move_node_payload(ov, dst_h, tmp_h); merr != nil {
		edit.discard_node(ov, tmp_h)
		return err_from_edit(a, merr)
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
	alloc := runtime.default_allocator()
	steps, owned, noop, perr := resolve_overlay_pointer(ov, pointer, pointer_len, true, alloc)
	if perr.code != .Ok { return perr }
	if noop { return err_ok() }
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
	flags: u32,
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
	known_flags := STURY_COMMIT_REFLOW | STURY_COMMIT_EDIT_ANCHORS | STURY_COMMIT_OVERWRITE_FORMULAS
	if flags & ~known_flags != 0 {
		return err_static(.Invalid_Arg, "unknown commit flags")
	}
	target_spec: engine.Spec = nil
	if target != FORMAT_UNKNOWN {
		id, fmt_ok := format_id_from_c(target)
		if !fmt_ok { return err_static(.Invalid_Arg, "unknown target format id") }
		target_spec = engine.spec_of_id(id)
	}
	eopts := edit.Options {
		reflow             = (flags & STURY_COMMIT_REFLOW) != 0,
		edit_anchors       = (flags & STURY_COMMIT_EDIT_ANCHORS) != 0,
		overwrite_formulas = (flags & STURY_COMMIT_OVERWRITE_FORMULAS) != 0,
	}
	cres, cerr := engine.edit_commit(ov, target_spec, eopts, runtime.default_allocator())
	if cerr != nil {
		return err_from_edit(a, cerr)
	}
	defer edit.destroy_commit_result(&cres)

	return finish_arena_out(a, cres.bytes, cres.dropped, out, out_len, dropped)
}

@(private = "file")
apply_overlay_update :: proc(
	a: ^Arena,
	ov: ^edit.Overlay,
	prog: ^Query_Handle,
	budget: ^Budget,
	lang: Query_Lang,
) -> Err {
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	is_sq := lang == .Sq
	res: stury.Query_Result
	alloc := runtime.default_allocator()
	if prog == nil || prog.lang != lang {
		return err_static(.Invalid_Arg, "expected a compiled sq query" if is_sq else "expected a compiled jq query")
	}
	if is_sq {
		p, ok := prog.prog.(^stury.Sq_Program)
		if !ok || p == nil { return err_static(.Invalid_Arg, "expected a compiled sq query") }
		res = stury.overlay_apply_sq(ov, p, budget_from_c(budget), alloc)
	} else {
		p, ok := prog.prog.(^stury.Jq_Program)
		if !ok || p == nil { return err_static(.Invalid_Arg, "expected a compiled jq query") }
		res = stury.overlay_apply_jq(ov, p, budget_from_c(budget), alloc)
	}
	defer stury.query_result_destroy(&res)
	if res.edit_err != nil {
		return err_from_edit(a, res.edit_err)
	}
	if res.err != .None {
		hmsg: cstring = "sq update program halted" if is_sq else "jq update program halted"
		rmsg: cstring = "sq update runtime error" if is_sq else "jq update runtime error"
		return err_from_query(a, res.err, nil, res.message, nil, .Json, hmsg, rmsg, false)
	}
	return err_ok()
}

@(export)
stury_overlay_apply_jq :: proc "c" (a: ^Arena, ov: ^edit.Overlay, prog: ^Query_Handle, budget: ^Budget) -> Err {
	context = runtime.default_context()
	return apply_overlay_update(a, ov, prog, budget, .Jq)
}

@(export)
stury_overlay_apply_sq :: proc "c" (a: ^Arena, ov: ^edit.Overlay, prog: ^Query_Handle, budget: ^Budget) -> Err {
	context = runtime.default_context()
	return apply_overlay_update(a, ov, prog, budget, .Sq)
}
