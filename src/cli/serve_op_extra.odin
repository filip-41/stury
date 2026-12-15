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

// Additional `stury serve` operations: `inspect`, `diff`, and `edit`.

@(private = "file")
serve_check_cancel_timeout :: proc(w: ^Serve_Writer, id_raw, op_name: string, alloc: runtime.Allocator, req_cancel, req_timed_out: ^u32) -> bool {
	if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 {
		msg := fmt.aprintf("%s execution deadline exceeded", op_name, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "TIMEOUT", msg, alloc = alloc)
		return false
	}
	if req_cancel != nil && sync.atomic_load(req_cancel) != 0 {
		serve_write_error(w, id_raw, "RUNTIME_ERROR", "request cancelled", alloc = alloc)
		return false
	}
	return true
}

@(private)
handle_inspect :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	if !serve_check_cancel_timeout(w, id_raw, "inspect", alloc, req_cancel, req_timed_out) { return }
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	has_data, has_file, has_from, has_budget := false, false, false, false
	data_node, budget_node := tape.NO_NODE, tape.NO_NODE
	file_path, from_str := "", ""
	dups := srv.o.dups
	seen: u32
	defer {
		delete(file_path, alloc)
		delete(from_str, alloc)
	}

	for {
		ck, cv, p := tape.next_child(r, &ch, .Group)
		if p != .Found { break }
		k, kok := decode_node_str(doc, ck, alloc)
		if !kok { serve_write_error(w, id_raw, "INVALID_REQUEST", "invalid request key", alloc = alloc); return }
		defer delete(k, alloc)
		bit: u32
		switch k {
		case "id":     bit = 1 << 0
		case "op":     bit = 1 << 1
		case "data":   bit = 1 << 2
		case "file":   bit = 1 << 3
		case "from":   bit = 1 << 4
		case "dups":   bit = 1 << 5
		case "budget": bit = 1 << 6
		case:
			msg := fmt.aprintf("unknown field %q", k, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		if (seen & bit) != 0 {
			msg := fmt.aprintf("duplicate field %q", k, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		seen |= bit
		switch k {
		case "data":
			has_data, data_node = true, cv
		case "file":
			s, sok := serve_field_str(doc, cv, "file", w, id_raw, alloc)
			if !sok { return }
			file_path, has_file = s, true
		case "from":
			s, sok := serve_field_str(doc, cv, "from", w, id_raw, alloc)
			if !sok { return }
			from_str, has_from = s, true
		case "dups":
			dv, dok := serve_field_dups(doc, cv, w, id_raw, alloc)
			if !dok { return }
			dups = dv
		case "budget":
			has_budget, budget_node = true, cv
		}
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, has_budget, budget_node, w, id_raw, alloc)
	if !bok { return }

	from_spec, from_framing, from_ok := serve_resolve_from_spec(has_from, from_str, has_file, file_path, true, "inspect", w, id_raw, alloc)
	if !from_ok { return }

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	raw_data, dec_code, dec_msg := resolve_input_data(srv, doc, has_data, data_node, has_file, file_path, has_from, from_spec, false, eff_budget, balloc, alloc)
	if dec_code != "" {
		defer delete(dec_msg, alloc)
		serve_write_error(w, id_raw, dec_code, dec_msg, alloc = alloc)
		return
	}
	defer delete(raw_data, balloc)

	ro := tape.Options{budget = eff_budget, dups = dups, seed = tape.random_seed()}
	if eff_budget.memory > 0 { ro.scratch = balloc }
	info_json, ierr := engine.inspect_to_json(raw_data, from_spec, ro, file_path if has_file else "", balloc, allow_generic = true, framing = from_framing)
	if ierr != nil {
		if sync.atomic_load(&bguard.exceeded) != 0 {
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

	sb := strings.builder_make(0, 96 + len(info_json), alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":true,"info":`)
	strings.write_bytes(&sb, info_json)
	strings.write_string(&sb, "}\n")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}

@(private)
handle_diff :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	if !serve_check_cancel_timeout(w, id_raw, "diff", alloc, req_cancel, req_timed_out) { return }
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	has_old, has_old_file, has_new, has_new_file := false, false, false, false
	has_from, has_old_from, has_new_from, has_budget := false, false, false, false
	old_node, new_node, budget_node := tape.NO_NODE, tape.NO_NODE, tape.NO_NODE
	old_file, new_file, from_str, old_from_str, new_from_str := "", "", "", "", ""
	emit_patch, emit_merge_patch, diff_facts := false, false, false
	arrays_mode := engine.Diff_Arrays.Sequence
	dups := srv.o.dups
	ignore_paths := make([dynamic]string, alloc)
	sheet_opts: Serve_Sheet_Opts
	seen: u32
	defer {
		delete(old_file, alloc)
		delete(new_file, alloc)
		delete(from_str, alloc)
		delete(old_from_str, alloc)
		delete(new_from_str, alloc)
		for p in ignore_paths { delete(p, alloc) }
		delete(ignore_paths)
		serve_sheet_opts_destroy(&sheet_opts, alloc)
	}

	for {
		ck, cv, p := tape.next_child(r, &ch, .Group)
		if p != .Found { break }
		k, kok := decode_node_str(doc, ck, alloc)
		if !kok { serve_write_error(w, id_raw, "INVALID_REQUEST", "invalid request key", alloc = alloc); return }
		defer delete(k, alloc)
		bit: u32
		switch k {
		case "id":               bit = 1 << 0
		case "op":               bit = 1 << 1
		case "old":              bit = 1 << 2
		case "old_file":         bit = 1 << 3
		case "new":              bit = 1 << 4
		case "new_file":         bit = 1 << 5
		case "from":             bit = 1 << 6
		case "old_from":         bit = 1 << 7
		case "new_from":         bit = 1 << 8
		case "emit_patch":       bit = 1 << 9
		case "emit_merge_patch": bit = 1 << 10
		case "facts":            bit = 1 << 11
		case "arrays":           bit = 1 << 12
		case "ignore_paths":     bit = 1 << 13
		case "dups":             bit = 1 << 14
		case "budget":           bit = 1 << 15
		case:
			if sm, sok := serve_try_parse_sheet_field(&sheet_opts, doc, k, cv, w, id_raw, alloc); sm {
				if !sok { return }
				continue
			}
			msg := fmt.aprintf("unknown field %q", k, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		if (seen & bit) != 0 {
			msg := fmt.aprintf("duplicate field %q", k, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		seen |= bit
		switch k {
		case "old":
			has_old, old_node = true, cv
		case "old_file":
			s, sok := serve_field_str(doc, cv, "old_file", w, id_raw, alloc)
			if !sok { return }
			old_file, has_old_file = s, true
		case "new":
			has_new, new_node = true, cv
		case "new_file":
			s, sok := serve_field_str(doc, cv, "new_file", w, id_raw, alloc)
			if !sok { return }
			new_file, has_new_file = s, true
		case "from":
			s, sok := serve_field_str(doc, cv, "from", w, id_raw, alloc)
			if !sok { return }
			from_str, has_from = s, true
		case "old_from":
			s, sok := serve_field_str(doc, cv, "old_from", w, id_raw, alloc)
			if !sok { return }
			old_from_str, has_old_from = s, true
		case "new_from":
			s, sok := serve_field_str(doc, cv, "new_from", w, id_raw, alloc)
			if !sok { return }
			new_from_str, has_new_from = s, true
		case "emit_patch":
			b, bok := serve_field_bool(doc, cv, "emit_patch", w, id_raw, alloc)
			if !bok { return }
			emit_patch = b
		case "emit_merge_patch":
			b, bok := serve_field_bool(doc, cv, "emit_merge_patch", w, id_raw, alloc)
			if !bok { return }
			emit_merge_patch = b
		case "facts":
			b, bok := serve_field_bool(doc, cv, "facts", w, id_raw, alloc)
			if !bok { return }
			diff_facts = b
		case "arrays":
			s, sok := serve_field_str(doc, cv, "arrays", w, id_raw, alloc)
			if !sok { return }
			defer delete(s, alloc)
			switch s {
			case "sequence": arrays_mode = .Sequence
			case "set":      arrays_mode = .Set
			case "position": arrays_mode = .Position
			case:
				msg := fmt.aprintf(`invalid "arrays" mode %q (expected "sequence", "set", or "position")`, s, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
				return
			}
		case "ignore_paths":
			if doc.nodes[cv].kind != .Array {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"ignore_paths" must be an array of JSON Pointer strings`, alloc = alloc)
				return
			}
			ach, _, acerr := tape.children(r, cv, alloc, .All)
			if acerr != nil {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "ignore_paths"`, alloc = alloc)
				return
			}
			defer tape.destroy_children(&ach)
			for {
				_, elem, ep := tape.next_child(r, &ach, .All)
				if ep != .Found { break }
				ps, pok := serve_field_str(doc, elem, "ignore_paths[]", w, id_raw, alloc)
				if !pok { return }
				if st := check_rfc6901_ptr(ps); st != .Ok {
					msg := fmt.aprintf("invalid JSON Pointer %q in ignore_paths", ps, allocator = alloc)
					delete(ps, alloc)
					defer delete(msg, alloc)
					serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
					return
				}
				append(&ignore_paths, ps)
			}
		case "dups":
			dv, dok := serve_field_dups(doc, cv, w, id_raw, alloc)
			if !dok { return }
			dups = dv
		case "budget":
			has_budget, budget_node = true, cv
		}
	}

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

	eff_budget, bok := serve_resolve_budget(srv, doc, has_budget, budget_node, w, id_raw, alloc)
	if !bok { return }

	def_spec, _, def_ok := serve_resolve_from_spec(has_from, from_str, false, "", true, "diff", w, id_raw, alloc)
	if !def_ok { return }
	old_spec, _, old_ok := serve_resolve_from_spec(has_old_from, old_from_str, has_old_file && !has_from, old_file, true, "diff", w, id_raw, alloc, def_spec, "old_from")
	if !old_ok { return }
	new_spec, _, new_ok := serve_resolve_from_spec(has_new_from, new_from_str, has_new_file && !has_from, new_file, true, "diff", w, id_raw, alloc, def_spec, "new_from")
	if !new_ok { return }

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	old_raw, oc, om := resolve_input_data(srv, doc, has_old, old_node, has_old_file, old_file, has_from || has_old_from, old_spec, false, eff_budget, balloc, alloc, "old", "old_file")
	if oc != "" {
		defer delete(om, alloc)
		serve_write_error(w, id_raw, oc, om, alloc = alloc)
		return
	}
	defer delete(old_raw, balloc)

	new_raw, nc, nm := resolve_input_data(srv, doc, has_new, new_node, has_new_file, new_file, has_from || has_new_from, new_spec, false, eff_budget, balloc, alloc, "new", "new_file")
	if nc != "" {
		defer delete(nm, alloc)
		serve_write_error(w, id_raw, nc, nm, alloc = alloc)
		return
	}
	defer delete(new_raw, balloc)

	ro_a := tape.Options{budget = eff_budget, dups = dups, seed = tape.random_seed()}
	if eff_budget.memory > 0 { ro_a.scratch = balloc }
	ro_b := ro_a
	ea, has_ea := engine.entry_of_spec(old_spec)
	eb, has_eb := engine.entry_of_spec(new_spec)
	a_sheet := has_ea && ea.family == .Sheet
	b_sheet := has_eb && eb.family == .Sheet
	if sheet_opts.any_set {
		if sheet_opts.sel_cnt > 1 {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"sheet", "table", "range", "defined_name", and "all_sheets" are mutually exclusive`, alloc = alloc)
			return
		}
		if a_sheet { ro_a.format = sheet_opts.so }
		if b_sheet { ro_b.format = sheet_opts.so }
		if !a_sheet && !b_sheet {
			a_tab := has_ea && ea.tabular
			b_tab := has_eb && eb.tabular
			if sheet_opts.has_no_header && !sheet_opts.has_sheet_only && (a_tab || b_tab) {
				if a_tab { ro_a.format = tape.Dsv_Options{no_header = sheet_opts.so.no_header} }
				if b_tab { ro_b.format = tape.Dsv_Options{no_header = sheet_opts.so.no_header} }
			} else {
				serve_write_error(w, id_raw, "INVALID_REQUEST", "spreadsheet options apply only to XLSX/ODS input", alloc = alloc)
				return
			}
		}
	}
	if a_sheet && b_sheet && sheet_opts.so.sheet == "" && !sheet_opts.so.all_sheets {
		so := sheet_opts.so
		so.all_sheets = true
		ro_a.format = so
		ro_b.format = so
	}

	da, dok_a := serve_build_doc(old_raw, old_spec, ro_a, &bguard, w, id_raw, balloc, alloc)
	if !dok_a { return }
	defer tape.destroy_document(&da)

	db, dok_b := serve_build_doc(new_raw, new_spec, ro_b, &bguard, w, id_raw, balloc, alloc)
	if !dok_b { return }
	defer tape.destroy_document(&db)

	dopts := engine.Diff_Options{
		arrays    = arrays_mode,
		facts     = diff_facts,
		max_depth = int(eff_budget.depth),
		seed      = tape.random_seed(),
	}

	if emit_patch {
		patch, perr := engine.diff_to_patch(&da, &db, dopts, balloc)
		if perr != nil {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if sync.atomic_load(&bguard.exceeded) != 0 else "RUNTIME_ERROR", "diff patch failed", alloc = alloc)
			return
		}
		defer engine.destroy_diff_patch(&patch)
		if patch.too_deep {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "value nests past max_depth", alloc = alloc)
			return
		}
		pjson, op_count, _, pok := build_rfc6902_patch_json(&patch, ignore_paths[:], {indent = 0}, balloc)
		if !pok {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if sync.atomic_load(&bguard.exceeded) != 0 else "INTERNAL_ERROR", "failed to serialize patch", alloc = alloc)
			return
		}
		defer delete(pjson, balloc)
		sb := strings.builder_make(0, 96 + len(pjson), alloc)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		serve_write_id_prefix(&sb, id_raw)
		fmt.sbprintf(&sb, `"ok":true,"equal":%s,"patch":`, "true" if op_count == 0 else "false")
		strings.write_bytes(&sb, pjson)
		strings.write_string(&sb, "}\n")
		_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
		return
	}

	if emit_merge_patch {
		mp_bytes, eq, emsg, is_oom := build_merge_patch_bytes(da, db, eff_budget, {indent = 0}, balloc)
		if is_oom || sync.atomic_load(&bguard.exceeded) != 0 {
			delete(emsg, balloc)
			delete(mp_bytes, balloc)
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if sync.atomic_load(&bguard.exceeded) != 0 else "INTERNAL_ERROR", "out of memory", alloc = alloc)
			return
		}
		if emsg != "" {
			defer delete(emsg, balloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", emsg, alloc = alloc)
			return
		}
		defer delete(mp_bytes, balloc)
		sb := strings.builder_make(0, 96 + len(mp_bytes), alloc)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		serve_write_id_prefix(&sb, id_raw)
		fmt.sbprintf(&sb, `"ok":true,"equal":%s,"merge_patch":`, "true" if eq else "false")
		strings.write_bytes(&sb, mp_bytes)
		strings.write_string(&sb, "}\n")
		_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
		return
	}

	res, derr := engine.diff_documents(&da, &db, dopts, balloc)
	if derr != nil {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if sync.atomic_load(&bguard.exceeded) != 0 else "RUNTIME_ERROR", "diff failed", alloc = alloc)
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
			if pointer_matches_redact(ptr, ignore_paths[:]) { continue }
		}
		if count > 0 { strings.write_byte(&items_sb, ',') }
		count += 1
		ot, ow := c.old_text, false
		nt, nw := c.new_text, false
		if c.op != .Fact {
			if c.op != .Added { ot, ow = node_json_text(&da, c.old_node, c.old_text, balloc) }
			if c.op != .Removed { nt, nw = node_json_text(&db, c.new_node, c.new_text, balloc) }
		}
		defer {
			if ow { delete(ot, balloc) }
			if nw { delete(nt, balloc) }
		}
		write_diff_change_json(&items_sb, &da, &db, c, ot, nt)
	}

	sb := strings.builder_make(0, 96 + strings.builder_len(items_sb), alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	fmt.sbprintf(&sb, `"ok":true,"equal":%s,"changes":[`, "true" if count == 0 else "false")
	strings.write_string(&sb, strings.to_string(items_sb))
	strings.write_string(&sb, "]}\n")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}

@(private)
handle_edit :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	if !serve_check_cancel_timeout(w, id_raw, "edit", alloc, req_cancel, req_timed_out) { return }
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	has_filter, has_key, has_patch, has_merge_patch := false, false, false, false
	has_data, has_file, has_from, has_budget := false, false, false, false
	patch_node, data_node, budget_node := tape.NO_NODE, tape.NO_NODE, tape.NO_NODE
	filter_str, key_str, file_path, from_str := "", "", "", ""
	reflow, edit_anchors := false, false
	dups := srv.o.dups
	seen: u32
	defer {
		delete(filter_str, alloc)
		delete(key_str, alloc)
		delete(file_path, alloc)
		delete(from_str, alloc)
	}

	for {
		ck, cv, p := tape.next_child(r, &ch, .Group)
		if p != .Found { break }
		k, kok := decode_node_str(doc, ck, alloc)
		if !kok { serve_write_error(w, id_raw, "INVALID_REQUEST", "invalid request key", alloc = alloc); return }
		defer delete(k, alloc)
		bit: u32
		switch k {
		case "id":           bit = 1 << 0
		case "op":           bit = 1 << 1
		case "filter":       bit = 1 << 2
		case "key":          bit = 1 << 3
		case "patch":        bit = 1 << 4
		case "merge_patch":  bit = 1 << 5
		case "data":         bit = 1 << 6
		case "file":         bit = 1 << 7
		case "from":         bit = 1 << 8
		case "reflow":       bit = 1 << 9
		case "edit_anchors": bit = 1 << 10
		case "dups":         bit = 1 << 11
		case "budget":       bit = 1 << 12
		case:
			msg := fmt.aprintf("unknown field %q", k, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		if (seen & bit) != 0 {
			msg := fmt.aprintf("duplicate field %q", k, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		seen |= bit
		switch k {
		case "filter":
			s, sok := serve_field_str(doc, cv, "filter", w, id_raw, alloc)
			if !sok { return }
			filter_str, has_filter = s, true
		case "key":
			s, sok := serve_field_str(doc, cv, "key", w, id_raw, alloc)
			if !sok { return }
			if len(s) == 0 {
				delete(s, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"key" must be a non-empty string`, alloc = alloc)
				return
			}
			key_str, has_key = s, true
		case "patch":
			has_patch, patch_node = true, cv
		case "merge_patch":
			has_merge_patch, patch_node = true, cv
		case "data":
			has_data, data_node = true, cv
		case "file":
			s, sok := serve_field_str(doc, cv, "file", w, id_raw, alloc)
			if !sok { return }
			file_path, has_file = s, true
		case "from":
			s, sok := serve_field_str(doc, cv, "from", w, id_raw, alloc)
			if !sok { return }
			from_str, has_from = s, true
		case "reflow":
			b, bok := serve_field_bool(doc, cv, "reflow", w, id_raw, alloc)
			if !bok { return }
			reflow = b
		case "edit_anchors":
			b, bok := serve_field_bool(doc, cv, "edit_anchors", w, id_raw, alloc)
			if !bok { return }
			edit_anchors = b
		case "dups":
			dv, dok := serve_field_dups(doc, cv, w, id_raw, alloc)
			if !dok { return }
			dups = dv
		case "budget":
			has_budget, budget_node = true, cv
		}
	}

	mode_count := (1 if has_filter else 0) + (1 if has_key else 0) + (1 if has_patch else 0) + (1 if has_merge_patch else 0)
	if mode_count != 1 {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `edit requires exactly one of "filter", "key", "patch", or "merge_patch"`, alloc = alloc)
		return
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, has_budget, budget_node, w, id_raw, alloc)
	if !bok { return }

	from_spec, from_fr, from_ok := serve_resolve_from_spec(has_from, from_str, has_file, file_path, true, "edit", w, id_raw, alloc)
	if !from_ok { return }
	if has_from && from_fr != .Single {
		msg := fmt.aprintf("framed input format %q is not supported for edit", from_str, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
		return
	}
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
	raw_data, dec_code, dec_msg := resolve_input_data(srv, doc, has_data, data_node, has_file, file_path, has_from, from_spec, true, eff_budget, balloc, alloc)
	if dec_code != "" {
		defer delete(dec_msg, alloc)
		serve_write_error(w, id_raw, dec_code, dec_msg, alloc = alloc)
		return
	}
	defer delete(raw_data, balloc)

	ro := tape.Options{budget = eff_budget, dups = dups, seed = tape.random_seed()}
	if eff_budget.memory > 0 { ro.scratch = balloc }
	in_doc, dok := serve_build_doc(raw_data, from_spec, ro, &bguard, w, id_raw, balloc, alloc)
	if !dok { return }

	patch_bytes: []u8
	defer delete(patch_bytes, balloc)
	pdoc: tape.Document
	has_pdoc := false
	defer if has_pdoc { tape.destroy_document(&pdoc) }

	h: query.Heap
	query.heap_init(&h, balloc, memory_limit = eff_budget.memory, depth = int(eff_budget.depth), seed = tape.random_seed())
	defer query.heap_destroy(&h)

	inp, ov, ost := query.overlay_from_doc(&h, in_doc, doc_owned = true)
	if ost != .Ok {
		tape.destroy_document(&in_doc)
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if sync.atomic_load(&bguard.exceeded) != 0 else "INTERNAL_ERROR", "out of memory", alloc = alloc)
		return
	}
	defer query.release(&h, inp)
	doc_inp, _ := query.overlay_base_root(inp)
	defer query.release(&h, doc_inp)

	pval := query.ABSENT
	defer if pval.kind != .Absent { query.release(&h, pval) }

	out_val := query.ABSENT
	defer if out_val.kind != .Absent { query.release(&h, out_val) }
	cached := false

	if has_filter || has_key {
		entry: ^Serve_Cache_Entry
		if has_key {
			hit, ok_k := serve_cache_get_by_key(&srv.cache, key_str)
			if !ok_k {
				serve_write_error(w, id_raw, "CACHE_MISS", "compiled jq filter key not found in cache", alloc = alloc)
				return
			}
			if hit.kind != .Jq {
				serve_cache_entry_release(hit)
				serve_write_error(w, id_raw, "INVALID_REQUEST", `compiled "key" is not a jq filter`, alloc = alloc)
				return
			}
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

		Edit_Outs :: struct { vals: [dynamic]query.Value, oom: bool }
		eouts := Edit_Outs{vals = make([dynamic]query.Value, 0, 2, balloc)}
		defer {
			for v in eouts.vals { query.release(&h, v) }
			delete(eouts.vals)
		}
		// `jq.run_value` takes ownership of one reference on `input`, so pass a retained view
		// while keeping `defer query.release(&h, doc_inp)` balanced on every return path.
		end := jq.run_value(&jrun, query.retain(doc_inp), proc(d: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
			ep := (^Edit_Outs)(d)
			if _, aerr := append(&ep.vals, v); aerr != nil {
				query.release(hp, v)
				ep.oom = true
				return false
			}
			return true
		}, rawptr(&eouts))
		if eouts.oom || sync.atomic_load(&bguard.exceeded) != 0 {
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
		if len(eouts.vals) != 1 {
			msg := fmt.aprintf("edit filter must emit exactly 1 output, got %d", len(eouts.vals), allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", msg, alloc = alloc)
			return
		}
		out_val = eouts.vals[0]
		_ = query.retain(out_val)
	} else {
		// RFC 6902 patch accepts an inline JSON array or a JSON-encoded string;
		// RFC 7396 merge_patch always encodes the JSON value directly (strings are valid replacement values).
		if !has_merge_patch && doc.nodes[patch_node].kind == .String {
			ps, pok := decode_node_str(doc, patch_node, balloc)
			if !pok {
				serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to decode patch string", alloc = alloc)
				return
			}
			patch_bytes = transmute([]u8)ps
		} else {
			pb, pok := encode_node_json(doc, patch_node, balloc)
			if !pok {
				serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to encode patch value", alloc = alloc)
				return
			}
			patch_bytes = pb
		}

		pberr: tape.Error
		pdoc, pberr = engine.build(patch_bytes, engine.spec_of_id(.Json), {budget = eff_budget, seed = tape.random_seed()}, balloc)
		if pberr != nil {
			tc, tm, tl, tcol := format_tape_err_for_serve(patch_bytes, pberr, engine.spec_of_id(.Json), alloc)
			defer delete(tm, alloc)
			serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
			return
		}
		has_pdoc = true

		pvst: query.Status
		pval, pvst = query.document_value(&h, pdoc, owned = false)
		if pvst != .Ok {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if sync.atomic_load(&bguard.exceeded) != 0 else "INTERNAL_ERROR", "out of memory", alloc = alloc)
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
			msg := qe.detail if qe.detail != "" else "patch failed"
			serve_write_error(w, id_raw, "RUNTIME_ERROR", msg, alloc = alloc)
			query.destroy_error(&h, &qe)
			return
		}
	}

	eopts := engine.Edit_Options{budget = eff_budget, reflow = reflow, edit_anchors = edit_anchors}
	cres, rerr := engine.reconcile_edit(&h, ov, out_val, from_spec, eopts, balloc)
	defer engine.destroy_commit_result(&cres)
	if rerr != nil {
		if sync.atomic_load(&bguard.exceeded) != 0 {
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

	sb := strings.builder_make(0, 128 + len(cres.bytes), alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":true,"output":`)
	write_json_escaped_string(&sb, string(cres.bytes))
	fmt.sbprintf(&sb, `,"changed":%s,"cached":%s}}` + "\n", "true" if changed else "false", "true" if cached else "false")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}
