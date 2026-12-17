package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/model"

// Additional `stury serve` operations: `inspect`, `diff`, and `edit`.

@(private, optimization_mode = "favor_size")
handle_inspect :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	it, iok := serve_obj_open(doc, tape.ROOT, w, id_raw, alloc)
	if !iok { return }
	defer serve_obj_close(&it)

	inp := serve_input_fields_init(srv.o.dups)
	defer serve_input_fields_destroy(&inp, alloc)

	for {
		_, _, more, ok := serve_req_next_field(&it, &inp, nil, nil, w, id_raw)
		if !ok { return }
		if !more { break }
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, inp.has_budget, inp.budget_node, w, id_raw, alloc)
	if !bok { return }

	from_spec, from_framing, from_ok := serve_resolve_from_spec(inp.has_from, inp.from_str, inp.has_file, inp.file_path, true, "inspect", w, id_raw, alloc)
	if !from_ok { return }

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	raw_data, rok := serve_resolve_input_or_err(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, false, eff_budget, w, id_raw, balloc, alloc)
	if !rok { return }
	defer delete(raw_data, balloc)

	ro := serve_read_opts(eff_budget, inp.dups, balloc)
	info_json, ierr := engine.inspect_to_json(raw_data, from_spec, ro, inp.file_path if inp.has_file else "", balloc, allow_generic = true, framing = from_framing)
	if ierr != nil {
		if locked_allocator_exceeded(&bguard) {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
			return
		}
		if _, unsup := ierr.(engine.Inspect_Unsupported); unsup {
			serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", "inspect is not supported for this format", alloc = alloc)
			return
		}
		if te, is_tape := ierr.(tape.Error); is_tape {
			tc, tm, tl, tcol := format_tape_err_for_serve(raw_data, te, from_spec, alloc)
			defer delete(tm, alloc)
			serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
			return
		}
		serve_write_error(w, id_raw, "RUNTIME_ERROR", "inspect failed", alloc = alloc)
		return
	}
	defer delete(info_json, balloc)

	sb := serve_ok_begin(id_raw, 32 + len(info_json), alloc)
	strings.write_string(&sb, `"info":`)
	strings.write_bytes(&sb, info_json)
	serve_ok_finish(w, &sb)
}

@(private = "file", rodata)
SERVE_DIFF_FIELDS := [?]Serve_Field_Bit{
	{"old",              1 << 0},
	{"old_file",         1 << 1},
	{"new",              1 << 2},
	{"new_file",         1 << 3},
	{"old_from",         1 << 4},
	{"new_from",         1 << 5},
	{"emit_patch",       1 << 6},
	{"emit_merge_patch", 1 << 7},
	{"facts",            1 << 8},
	{"arrays",           1 << 9},
	{"ignore_paths",     1 << 10},
}

@(private, optimization_mode = "favor_size")
handle_diff :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	it, iok := serve_obj_open(doc, tape.ROOT, w, id_raw, alloc)
	if !iok { return }
	defer serve_obj_close(&it)

	inp := serve_input_fields_init(srv.o.dups)
	old_node, new_node := tape.NO_NODE, tape.NO_NODE
	old_file, new_file, old_from_str, new_from_str := "", "", "", ""
	emit_patch, emit_merge_patch, diff_facts := false, false, false
	arrays_mode := engine.Diff_Arrays.Sequence
	ignore_paths := make([dynamic]string, alloc)
	seen: u32
	defer {
		serve_input_fields_destroy(&inp, alloc)
		delete(old_file, alloc)
		delete(new_file, alloc)
		delete(old_from_str, alloc)
		delete(new_from_str, alloc)
		for p in ignore_paths { delete(p, alloc) }
		delete(ignore_paths)
	}

	for {
		k, cv, more, ok := serve_req_next_field(&it, &inp, SERVE_DIFF_FIELDS[:], &seen, w, id_raw, allow_sheet = true, allow_data_file = false)
		if !ok { return }
		if !more { break }
		switch k {
		case "old":
			old_node = cv
		case "new":
			new_node = cv
		case "old_file", "new_file", "old_from", "new_from":
			s, sok := serve_field_str(doc, cv, k, w, id_raw, alloc)
			if !sok { return }
			switch k {
			case "old_file": old_file = s
			case "new_file": new_file = s
			case "old_from": old_from_str = s
			case "new_from": new_from_str = s
			}
		case "emit_patch", "emit_merge_patch", "facts":
			b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
			if !bok { return }
			switch k {
			case "emit_patch":       emit_patch = b
			case "emit_merge_patch": emit_merge_patch = b
			case "facts":            diff_facts = b
			}
		case "arrays":
			s, sok := serve_field_str(doc, cv, "arrays", w, id_raw, alloc)
			if !sok { return }
			defer delete(s, alloc)
			switch s {
			case "sequence": arrays_mode = .Sequence
			case "set":      arrays_mode = .Set
			case "position": arrays_mode = .Position
			case:
				serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, `invalid "arrays" mode %q (expected "sequence", "set", or "position")`, s)
				return
			}
		case "ignore_paths":
			if doc.nodes[cv].kind != .Array {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"ignore_paths" must be an array of JSON Pointer strings`, alloc = alloc)
				return
			}
			ach, _, acerr := tape.children(it.r, cv, alloc, .All)
			if acerr != nil {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "ignore_paths"`, alloc = alloc)
				return
			}
			defer tape.destroy_children(&ach)
			for {
				_, elem, ep := tape.next_child(it.r, &ach, .All)
				if ep != .Found { break }
				ps, pok := serve_field_str(doc, elem, "ignore_paths[]", w, id_raw, alloc)
				if !pok { return }
				if st := check_rfc6901_ptr(ps); st != .Ok {
					serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, "invalid JSON Pointer %q in ignore_paths", ps)
					delete(ps, alloc)
					return
				}
				append(&ignore_paths, ps)
			}
		}
	}

	has_old      := (seen & (1 << 0)) != 0
	has_old_file := (seen & (1 << 1)) != 0
	has_new      := (seen & (1 << 2)) != 0
	has_new_file := (seen & (1 << 3)) != 0
	has_old_from := (seen & (1 << 4)) != 0
	has_new_from := (seen & (1 << 5)) != 0

	if emit_patch && emit_merge_patch {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"emit_patch" and "emit_merge_patch" are mutually exclusive`, alloc = alloc)
		return
	}
	if emit_merge_patch && len(ignore_paths) > 0 {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"ignore_paths" cannot be combined with "emit_merge_patch"`, alloc = alloc)
		return
	}
	if (emit_patch || emit_merge_patch) && diff_facts {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"facts" cannot be combined with "emit_patch" or "emit_merge_patch"`, alloc = alloc)
		return
	}
	if (emit_patch || emit_merge_patch) && arrays_mode != .Sequence {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"arrays" mode "set" or "position" cannot be combined with "emit_patch" or "emit_merge_patch"`, alloc = alloc)
		return
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, inp.has_budget, inp.budget_node, w, id_raw, alloc)
	if !bok { return }

	def_spec, _, def_ok := serve_resolve_from_spec(inp.has_from, inp.from_str, false, "", false, "diff", w, id_raw, alloc)
	if !def_ok { return }
	old_spec, _, old_ok := serve_resolve_from_spec(has_old_from, old_from_str, has_old_file && !inp.has_from, old_file, false, "diff", w, id_raw, alloc, def_spec, "old_from")
	if !old_ok { return }
	new_spec, _, new_ok := serve_resolve_from_spec(has_new_from, new_from_str, has_new_file && !inp.has_from, new_file, false, "diff", w, id_raw, alloc, def_spec, "new_from")
	if !new_ok { return }

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	ro_a := serve_read_opts(eff_budget, inp.dups, balloc)
	ro_b := ro_a
	if !serve_apply_sheet_opts(&inp.sheet_opts, old_spec, nil, &ro_a, w, id_raw, alloc, new_spec, &ro_b) { return }
	ea, has_ea := engine.entry_of_spec(old_spec)
	eb, has_eb := engine.entry_of_spec(new_spec)
	if has_ea && ea.family == .Sheet && has_eb && eb.family == .Sheet && inp.sheet_opts.so.sheet == "" && !inp.sheet_opts.so.all_sheets {
		so := inp.sheet_opts.so
		so.all_sheets = true
		ro_a.format = so
		ro_b.format = so
	}

	da_h, dok_a := serve_acquire_doc(srv, doc, has_old, old_node, has_old_file, old_file, inp.has_from || has_old_from, old_spec, false, ro_a, eff_budget, &bguard, w, id_raw, balloc, alloc, "old", "old_file")
	if !dok_a { return }
	defer serve_doc_handle_release(&da_h, balloc)

	db_h, dok_b := serve_acquire_doc(srv, doc, has_new, new_node, has_new_file, new_file, inp.has_from || has_new_from, new_spec, false, ro_b, eff_budget, &bguard, w, id_raw, balloc, alloc, "new", "new_file")
	if !dok_b { return }
	defer serve_doc_handle_release(&db_h, balloc)

	da := serve_doc_handle_doc(&da_h)
	db := serve_doc_handle_doc(&db_h)

	markup_attrs := (has_ea && (ea.family == .Html || ea.family == .Xml)) || (has_eb && (eb.family == .Html || eb.family == .Xml))
	dopts := engine.Diff_Options{
		arrays     = arrays_mode,
		facts      = diff_facts,
		attributes = markup_attrs && !emit_patch && !emit_merge_patch,
		max_depth  = int(eff_budget.depth),
		seed       = tape.random_seed(),
	}

	if emit_patch {
		patch, perr := engine.diff_to_patch(da, db, dopts, balloc)
		if perr != nil {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if locked_allocator_exceeded(&bguard) else "RUNTIME_ERROR", "diff patch failed", alloc = alloc)
			return
		}
		defer engine.destroy_diff_patch(&patch)
		if patch.too_deep {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "value nests past max_depth", alloc = alloc)
			return
		}
		pjson, op_count, _, pok := build_rfc6902_patch_json(&patch, ignore_paths[:], {indent = 0}, balloc)
		if !pok {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if locked_allocator_exceeded(&bguard) else "INTERNAL_ERROR", "failed to serialize patch", alloc = alloc)
			return
		}
		defer delete(pjson, balloc)
		sb := serve_ok_begin(id_raw, 48 + len(pjson), alloc)
		fmt.sbprintf(&sb, `"equal":%s,"patch":`, "true" if op_count == 0 else "false")
		strings.write_bytes(&sb, pjson)
		serve_ok_finish(w, &sb)
		return
	}

	if emit_merge_patch {
		mp_bytes, eq, emsg, is_oom := build_merge_patch_bytes(da^, db^, eff_budget, {indent = 0}, balloc)
		if is_oom || locked_allocator_exceeded(&bguard) {
			delete(emsg, balloc)
			delete(mp_bytes, balloc)
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if locked_allocator_exceeded(&bguard) else "INTERNAL_ERROR", "out of memory", alloc = alloc)
			return
		}
		if emsg != "" {
			defer delete(emsg, balloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", emsg, alloc = alloc)
			return
		}
		defer delete(mp_bytes, balloc)
		sb := serve_ok_begin(id_raw, 48 + len(mp_bytes), alloc)
		fmt.sbprintf(&sb, `"equal":%s,"merge_patch":`, "true" if eq else "false")
		strings.write_bytes(&sb, mp_bytes)
		serve_ok_finish(w, &sb)
		return
	}

	res, derr := engine.diff_documents(da, db, dopts, balloc)
	if derr != nil {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if locked_allocator_exceeded(&bguard) else "RUNTIME_ERROR", "diff failed", alloc = alloc)
		return
	}
	defer engine.destroy_diff_result(&res)
	if res.too_deep {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "value nests past max_depth", alloc = alloc)
		return
	}

	items_sb := strings.builder_make(0, 128, balloc)
	defer strings.builder_destroy(&items_sb)
	ptr_sb := strings.builder_make(0, 64, alloc)
	defer strings.builder_destroy(&ptr_sb)
	count := 0
	for c in res.changes {
		if len(ignore_paths) > 0 {
			strings.builder_reset(&ptr_sb)
			ptr := steps_to_rfc6901_ptr(&ptr_sb, c.path)
			if model.redact_pointer_matches(ptr, ignore_paths[:]) { continue }
		}
		if count > 0 { strings.write_byte(&items_sb, ',') }
		count += 1
		ot, ow, nt, nw := diff_change_texts(da, db, c, balloc)
		defer {
			if ow { delete(ot, balloc) }
			if nw { delete(nt, balloc) }
		}
		write_diff_change_json(&items_sb, da, db, c, ot, nt)
		if locked_allocator_exceeded(&bguard) {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
			return
		}
	}
	if locked_allocator_exceeded(&bguard) {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}

	sb := serve_ok_begin(id_raw, 48 + strings.builder_len(items_sb), alloc)
	fmt.sbprintf(&sb, `"equal":%s,"changes":[`, "true" if count == 0 else "false")
	strings.write_string(&sb, strings.to_string(items_sb))
	strings.write_byte(&sb, ']')
	serve_ok_finish(w, &sb)
}

@(private = "file", rodata)
SERVE_EDIT_FIELDS := [?]Serve_Field_Bit{
	{"filter",       1 << 0},
	{"key",          1 << 1},
	{"patch",        1 << 2},
	{"merge_patch",  1 << 3},
	{"reflow",       1 << 4},
	{"edit_anchors", 1 << 5},
}

@(private, optimization_mode = "favor_size")
handle_edit :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	it, iok := serve_obj_open(doc, tape.ROOT, w, id_raw, alloc)
	if !iok { return }
	defer serve_obj_close(&it)

	inp := serve_input_fields_init(srv.o.dups)
	patch_node := tape.NO_NODE
	filter_str, key_str := "", ""
	reflow, edit_anchors := false, false
	seen: u32
	defer {
		serve_input_fields_destroy(&inp, alloc)
		delete(filter_str, alloc)
		delete(key_str, alloc)
	}

	for {
		k, cv, more, ok := serve_req_next_field(&it, &inp, SERVE_EDIT_FIELDS[:], &seen, w, id_raw)
		if !ok { return }
		if !more { break }
		switch k {
		case "filter":
			s, sok := serve_field_str(doc, cv, "filter", w, id_raw, alloc)
			if !sok { return }
			filter_str = s
		case "key":
			s, sok := serve_field_nonempty_str(doc, cv, "key", w, id_raw, alloc)
			if !sok { return }
			key_str = s
		case "patch", "merge_patch":
			patch_node = cv
		case "reflow", "edit_anchors":
			b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
			if !bok { return }
			if k == "reflow" { reflow = b } else { edit_anchors = b }
		}
	}

	has_filter      := (seen & (1 << 0)) != 0
	has_key         := (seen & (1 << 1)) != 0
	has_patch       := (seen & (1 << 2)) != 0
	has_merge_patch := (seen & (1 << 3)) != 0

	mode_count := (1 if has_filter else 0) + (1 if has_key else 0) + (1 if has_patch else 0) + (1 if has_merge_patch else 0)
	if mode_count != 1 {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `edit requires exactly one of "filter", "key", "patch", or "merge_patch"`, alloc = alloc)
		return
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, inp.has_budget, inp.budget_node, w, id_raw, alloc)
	if !bok { return }

	from_spec, _, from_ok := serve_resolve_from_spec(inp.has_from, inp.from_str, inp.has_file, inp.file_path, false, "edit", w, id_raw, alloc)
	if !from_ok { return }
	fe, _ := engine.entry_of_spec(from_spec)
	if fe.binary {
		serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", "edit requires a text input format", alloc = alloc)
		return
	}

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	// Treat string "data" as raw formatted source text even when "from" is omitted so
	// callers can send formatted JSON/JSONC directly and preserve comments/whitespace.
	ro := serve_read_opts(eff_budget, inp.dups, balloc)
	doc_h, dok := serve_acquire_doc(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, true, ro, eff_budget, &bguard, w, id_raw, balloc, alloc)
	if !dok { return }
	defer serve_doc_handle_release(&doc_h, balloc)

	in_doc := serve_doc_handle_doc(&doc_h)
	raw_data := serve_doc_handle_raw(&doc_h)

	patch_bytes: []u8
	defer delete(patch_bytes, balloc)
	pdoc: tape.Document
	has_pdoc := false
	defer if has_pdoc { tape.destroy_document(&pdoc) }

	h: query.Heap
	query.heap_init(&h, balloc, memory_limit = eff_budget.memory, depth = int(eff_budget.depth), seed = tape.random_seed())
	defer query.heap_destroy(&h)

	ov_inp, ov, ost := query.overlay_from_doc(&h, in_doc^, doc_owned = false)
	if ost != .Ok {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if locked_allocator_exceeded(&bguard) else "INTERNAL_ERROR", "out of memory", alloc = alloc)
		return
	}
	defer query.release(&h, ov_inp)
	doc_inp, doc_ok := query.overlay_base_root(ov_inp)
	if !doc_ok {
		serve_write_error(w, id_raw, "INTERNAL_ERROR", "failed to read input document root", alloc = alloc)
		return
	}
	defer query.release(&h, doc_inp)

	pval := query.ABSENT
	defer if pval.kind != .Absent { query.release(&h, pval) }

	out_val := query.ABSENT
	defer if out_val.kind != .Absent { query.release(&h, out_val) }
	cached := false

	if has_filter || has_key {
		entry: ^Serve_Cache_Entry
		if has_key {
			hit, ok_k := serve_cache_take_key(srv, key_str, {.Jq}, "compiled jq filter key not found in cache", `compiled "key" is not a jq filter`, w, id_raw, alloc)
			if !ok_k { return }
			entry, cached = hit, true
		} else {
			ec, em := "", ""
			el, ecol := u64(0), u64(0)
			entry, cached, ec, em, el, ecol = serve_compile_or_get_jq(srv, filter_str, nil, alloc)
			if ec != "" {
				defer delete(em, alloc)
				serve_write_error(w, id_raw, ec, em, el, ecol, alloc)
				return
			}
		}
		defer serve_cache_entry_release(entry)

		if plan_has_uri_aux(&entry.jq_prog.plan.contract) {
			serve_write_error(w, id_raw, "FORBIDDEN_IO", "SQL file URI sources are not supported in stury serve", alloc = alloc)
			return
		}
		if strings.contains(entry.opts_key, ":v=") {
			serve_write_error(w, id_raw, "INVALID_REQUEST", "edit filter cannot reference unbound external variables", alloc = alloc)
			return
		}
		cancel_ptr := req_cancel if req_cancel != nil else &srv.cancel
		ehost: query.Embed_Host
		jhooks: jq.Hooks
		serve_jq_hooks_init(&ehost, &jhooks, nil)
		jrun: jq.Run
		jq.run_init(&jrun, entry.jq_prog.prog, &h, nil, &jhooks, steps = int(min(eff_budget.steps, u64(max(int)))), cancel = cancel_ptr, keep_origins = true)
		defer jq.run_destroy(&jrun)

		eouts_vals := make([dynamic]query.Value, 0, 2, balloc)
		defer {
			for v in eouts_vals { query.release(&h, v) }
			delete(eouts_vals)
		}
		// `jq.run_value` takes ownership of one reference on `input`, so pass a retained view
		// while keeping `defer query.release(&h, doc_inp)` balanced on every return path.
		end, eouts_oom := jq_run_value_collect(&jrun, query.retain(doc_inp), &eouts_vals)
		if eouts_oom || locked_allocator_exceeded(&bguard) {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
			return
		}
		if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 && end != .Done {
			serve_write_error(w, id_raw, "TIMEOUT", "edit execution deadline exceeded", alloc = alloc)
			return
		}
		if end == .Halted {
			serve_write_error(w, id_raw, "RUNTIME_ERROR", "filter halted", alloc = alloc)
			return
		}
		if end != .Done {
			qe := query.take_error(&h)
			is_budget := qe.kind == .Budget || qe.kind == .Depth || (qe.kind == .Memory && eff_budget.memory > 0)
			msg := jq.error_message(&h, &qe, alloc)
			query.destroy_error(&h, &qe)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if is_budget else "RUNTIME_ERROR", msg, alloc = alloc)
			return
		}
		if len(eouts_vals) != 1 {
			serve_write_errorf(w, id_raw, "RUNTIME_ERROR", alloc, "edit filter must emit exactly 1 output, got %d", len(eouts_vals))
			return
		}
		out_val = eouts_vals[0]
		_ = query.retain(out_val)
	} else {
		// RFC 6902 patch accepts an inline JSON array or a JSON-encoded string;
		// RFC 7396 merge_patch always encodes the JSON value directly (strings are valid replacement values).
		if !has_merge_patch && doc.nodes[patch_node].kind == .String {
			ps, pok := decode_node_str(doc, patch_node, balloc)
			if !pok {
				if locked_allocator_exceeded(&bguard) {
					serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
				} else {
					serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to decode patch string", alloc = alloc)
				}
				return
			}
			patch_bytes = transmute([]u8)ps
		} else {
			pb, pok := encode_node_json(doc, patch_node, balloc)
			if !pok {
				if locked_allocator_exceeded(&bguard) {
					serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
				} else {
					serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to encode patch value", alloc = alloc)
				}
				return
			}
			patch_bytes = pb
		}

		pdok: bool
		pdoc, pdok = serve_build_doc(patch_bytes, engine.spec_of_id(.Json), serve_read_opts(eff_budget, .Default, balloc), &bguard, w, id_raw, balloc, alloc)
		if !pdok { return }
		has_pdoc = true

		pvst: query.Status
		pval, pvst = query.document_value(&h, pdoc, owned = false)
		if pvst != .Ok {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if locked_allocator_exceeded(&bguard) else "INTERNAL_ERROR", "out of memory", alloc = alloc)
			return
		}

		pst: query.Status
		if has_merge_patch {
			out_val, pst = query.apply_merge_patch(&h, doc_inp, pval)
		} else {
			out_val, pst = query.apply_patch(&h, doc_inp, pval)
		}
		if pst != .Ok {
			qe := query.take_error(&h)
			defer query.destroy_error(&h, &qe)
			is_budget := locked_allocator_exceeded(&bguard) || qe.kind == .Budget || qe.kind == .Depth || (qe.kind == .Memory && eff_budget.memory > 0)
			msg := qe.detail if qe.detail != "" else ("memory budget exceeded" if is_budget else "patch failed")
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if is_budget else "RUNTIME_ERROR", msg, alloc = alloc)
			return
		}
	}

	eopts := engine.Edit_Options{budget = eff_budget, reflow = reflow, edit_anchors = edit_anchors}
	cres, rerr := engine.reconcile_edit(&h, ov, out_val, from_spec, eopts, balloc)
	defer engine.destroy_commit_result(&cres)
	if rerr != nil {
		if locked_allocator_exceeded(&bguard) {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
			return
		}
		msg := edit_error_text(rerr, alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "RUNTIME_ERROR", msg, alloc = alloc)
		return
	}
	out_limit, _ := query_output_limit_for(eff_budget.memory, u64(len(raw_data)))
	if out_limit > 0 && u64(len(cres.bytes)) > out_limit {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "edit output amplification limit exceeded", alloc = alloc)
		return
	}
	changed := !bytes.equal(raw_data, cres.bytes)

	sb := serve_ok_begin(id_raw, 64 + len(cres.bytes), alloc)
	strings.write_string(&sb, `"output":`)
	write_json_escaped_string(&sb, string(cres.bytes))
	strings.write_string(&sb, `,"changed":true` if changed else `,"changed":false`)
	serve_ok_finish_cached(w, &sb, cached)
}
