package cli

import "base:runtime"
import "core:fmt"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:stury"

@(private = "file")
Serve_Query_Emit :: struct {
	w:               ^Serve_Writer,
	id_raw:          string,
	stream:          bool,
	to_is_json:      bool,
	to_spec:         engine.Spec,
	to_framing:      engine.Framing,
	budget:          tape.Budget,
	balloc:          runtime.Allocator,
	bguard:          ^Locked_Allocator,
	count:           u64,
	items_buf:       [dynamic]u8,
	item_sb:         strings.Builder,
	write_failed:    bool,
	oom:             bool,
	fmt_err_msg:     string,
	alloc:           runtime.Allocator,
	// Query-output amplification cap for this request (see `query_output_limit_for`):
	// `output_bytes` counts logical output bytes only (JSON values / rendered output),
	// never NDJSON envelope overhead, and never both compact and rendered forms.
	output_limit:    u64,
	output_from_mem: bool,
	output_exceeded: bool,
	output_bytes:    u64,
	cancel:          ^u32,
	srv_cancel:      ^u32,
}

// Counts `n` logical output bytes against the request cap; on exceed flags the
// request and returns false so the caller stops emission without sending more.
@(private = "file", optimization_mode = "favor_size")
serve_output_note :: proc(em: ^Serve_Query_Emit, n: u64) -> bool {
	if em.output_limit == 0 || n == 0 {
		return true
	}
	room := em.output_limit - em.output_bytes
	if n > room {
		em.output_exceeded = true
		return false
	}
	em.output_bytes += n
	return true
}

@(private = "file", optimization_mode = "favor_size")
serve_query_emit_cb :: proc(ctx: rawptr, json_bytes: []u8) -> bool {
	em := (^Serve_Query_Emit)(ctx)
	if em.write_failed || em.oom || em.output_exceeded || em.fmt_err_msg != "" {
		return false
	}
	if (em.cancel != nil && sync.atomic_load(em.cancel) != 0) || (em.srv_cancel != nil && sync.atomic_load(em.srv_cancel) != 0) {
		return false
	}
	if em.stream {
		if em.to_is_json && !serve_output_note(em, u64(len(json_bytes))) {
			return false
		}
		strings.builder_reset(&em.item_sb)
		strings.write_byte(&em.item_sb, '{')
		serve_write_id_prefix(&em.item_sb, em.id_raw)
		if em.to_is_json {
			strings.write_string(&em.item_sb, `"event":"item","value":`)
			strings.write_bytes(&em.item_sb, json_bytes)
		} else {
			doc, berr := engine.build(json_bytes, engine.spec_of_id(.Json), {budget = em.budget}, em.balloc)
			if berr != nil {
				_, is_a := berr.(runtime.Allocator_Error)
				if locked_allocator_exceeded(em.bguard) || is_tape_exceeded(berr) || is_a {
					em.oom = true
				} else {
					em.fmt_err_msg = strings.clone("failed to decode emitted value for output format", em.alloc)
				}
				return false
			}
			defer tape.destroy_document(&doc)
			te, _ := engine.entry_of_spec(em.to_spec)
			no_indent := em.to_framing == .Lines || serve_no_indent_family(te.family)
			eff_indent := u8(0) if no_indent else u8(2)
			wopts := engine.Write_Options{indent = eff_indent, framing = write_framing_of(em.to_spec, em.to_framing)}
			rem_limit := em.output_limit - em.output_bytes if em.output_limit > 0 else u64(0)
			out_buf := make([dynamic]u8, 0, 256 if em.budget.memory == 0 else 0, em.balloc)
			defer delete(out_buf)
			cap_w := Cap_Writer{dst = dyn_bytes_writer(&out_buf), limit = rem_limit, armed = em.output_limit > 0}
			_, werr := engine.write_to(cap_writer(&cap_w), &doc, em.to_spec, wopts, em.balloc)
			if cap_w.exceeded {
				em.output_exceeded = true
				return false
			}
			if werr != nil {
				_, is_a := werr.(runtime.Allocator_Error)
				if locked_allocator_exceeded(em.bguard) || is_a {
					em.oom = true
				} else {
					em.fmt_err_msg = write_error_string_ctx(werr, &doc, em.to_spec, em.alloc)
				}
				return false
			}
			if !serve_output_note(em, u64(len(out_buf))) {
				return false
			}
			strings.write_string(&em.item_sb, `"event":"item","output":`)
			write_json_escaped_string(&em.item_sb, string(out_buf[:]))
		}
		strings.write_string(&em.item_sb, "}\n")
		if !serve_writer_send(em.w, transmute([]u8)strings.to_string(em.item_sb)) {
			em.write_failed = true
			return false
		}
		em.count += 1
		return true
	}

	// Count before appending so an over-cap request never buffers partial results.
	// For non-JSON `--to` this compact count is only a collection guard; the final
	// rendered output is judged separately (rendered bytes alone, no double count).
	if !serve_output_note(em, u64(len(json_bytes)) + (1 if em.count > 0 else 0)) {
		return false
	}
	if em.count > 0 {
		if _, err := append(&em.items_buf, ','); err != nil {
			em.oom = true
			return false
		}
	}
	if _, err := append(&em.items_buf, ..json_bytes); err != nil {
		em.oom = true
		return false
	}
	em.count += 1
	return true
}

@(private = "file", optimization_mode = "favor_size")
serve_jp_emit_cb :: proc(ctx: rawptr, json_bytes: []u8, _: string) -> bool {
	return serve_query_emit_cb(ctx, json_bytes)
}

@(private = "file", rodata)
SERVE_QUERY_FIELDS := [?]Serve_Field_Bit{
	{"lang",                 1 << 0},
	{"filter",               1 << 1},
	{"to",                   1 << 2},
	{"vars",                 1 << 3},
	{"stream",               1 << 4},
	{"key",                  1 << 5},
	{"null_missing_columns", 1 << 6},
}

@(private, optimization_mode = "favor_size")
handle_query :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	it, iok := serve_obj_open(doc, tape.ROOT, w, id_raw, alloc)
	if !iok { return }
	defer serve_obj_close(&it)

	inp := serve_input_fields_init(srv.o.dups)
	lang_str, filter_str, key_str, to_str := "", "", "", ""
	stream := false
	null_missing_columns := false
	vars_node := tape.NO_NODE
	seen: u32

	defer {
		serve_input_fields_destroy(&inp, alloc)
		delete(lang_str, alloc)
		delete(filter_str, alloc)
		delete(key_str, alloc)
		delete(to_str, alloc)
	}

	for {
		k, cv, more, ok := serve_req_next_field(&it, &inp, SERVE_QUERY_FIELDS[:], &seen, w, id_raw, allow_sheet = true, forbid_dups_all = true)
		if !ok { return }
		if !more { break }
		switch k {
		case "lang", "filter", "to":
			s, sok := serve_field_str(doc, cv, k, w, id_raw, alloc)
			if !sok { return }
			switch k {
			case "lang":   lang_str = s
			case "filter": filter_str = s
			case "to":     to_str = s
			}
		case "key":
			s, sok := serve_field_nonempty_str(doc, cv, "key", w, id_raw, alloc)
			if !sok { return }
			key_str = s
		case "null_missing_columns", "stream":
			b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
			if !bok { return }
			if k == "stream" { stream = b } else { null_missing_columns = b }
		case "vars":
			if doc.nodes[cv].kind != .Object {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"vars" must be a JSON object`, alloc = alloc)
				return
			}
			vars_node = cv
		}
	}

	has_lang   := (seen & (1 << 0)) != 0
	has_filter := (seen & (1 << 1)) != 0
	has_to     := (seen & (1 << 2)) != 0
	has_vars   := (seen & (1 << 3)) != 0
	has_key    := (seen & (1 << 5)) != 0

	if has_filter && has_key {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"filter" and "key" are mutually exclusive`, alloc = alloc)
		return
	}
	if !has_filter && !has_key {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "filter" or "key" field`, alloc = alloc)
		return
	}
	if has_lang && lang_str != "jq" && lang_str != "jsonpath" && lang_str != "sql" && lang_str != "sq" {
		serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, `invalid query lang %q (expected jq, jsonpath, sql, or sq)`, lang_str)
		return
	}
	if !has_key && !has_lang {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "lang" field`, alloc = alloc)
		return
	}
	if null_missing_columns && has_lang && lang_str != "sql" {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"null_missing_columns" only applies to lang "sql"`, alloc = alloc)
		return
	}
	if has_key && (seen & (1 << 6)) != 0 {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"null_missing_columns" cannot be combined with "key"`, alloc = alloc)
		return
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, inp.has_budget, inp.budget_node, w, id_raw, alloc)
	if !bok { return }

	from_spec, from_framing, from_ok := serve_resolve_from_spec(inp.has_from, inp.from_str, inp.has_file, inp.file_path, true, "query", w, id_raw, alloc)
	if !from_ok { return }

	to_spec := engine.spec_of_id(.Json)
	to_framing := engine.Framing.Single
	to_render := Output_Render.None
	to_is_json := true
	to_jcs := false
	if has_to {
		to_ok: bool
		to_spec, to_framing, to_render, to_is_json, to_jcs, to_ok = serve_resolve_to_spec(to_str, w, id_raw, alloc)
		if !to_ok { return }
	}
	if stream && !to_is_json {
		if to_jcs {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `streaming is not supported with "to": "json:jcs"`, alloc = alloc)
			return
		}
		if to_render != .None {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `streaming is not supported with table/markdown output`, alloc = alloc)
			return
		}
		if te, tok := engine.entry_of_spec(to_spec); tok && te.tabular {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `streaming is not supported with tabular output`, alloc = alloc)
			return
		}
	}

	// Per-request hard memory budget allocator (governs file reads, vars, execution, and output transcoding).
	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	raw_data, rok := serve_resolve_input_or_err(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, false, eff_budget, w, id_raw, balloc, alloc)
	if !rok { return }
	defer delete(raw_data, balloc)

	// Collect jq vars if present.
	var_names := make([dynamic]string, alloc)
	var_raws := make([dynamic][]u8, alloc)
	defer {
		for vn in var_names { delete(vn, alloc) }
		delete(var_names)
		for vr in var_raws { delete(vr, alloc) }
		delete(var_raws)
	}
	if has_vars {
		if has_lang && lang_str != "jq" && lang_str != "sql" && lang_str != "sq" {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"vars" is only supported for lang "jq", "sql", and "sq"`, alloc = alloc)
			return
		}
		vch, _, vcerr := tape.children(it.r, vars_node, alloc, .Group)
		if vcerr != nil {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "vars"`, alloc = alloc)
			return
		}
		defer tape.destroy_children(&vch)
		for {
			vck, vcv, vp := tape.next_child(it.r, &vch, .Group)
			if vp != .Found { break }
			vn, vnok := decode_node_str(doc, vck, alloc)
			if !vnok || !spell.is_simple_ident(vn) {
				delete(vn, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid variable name in "vars"`, alloc = alloc)
				return
			}
			if slice.contains(var_names[:], vn) {
				delete(vn, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", `duplicate variable name in "vars"`, alloc = alloc)
				return
			}
			vr, vrok := encode_node_json(doc, vcv, alloc)
			if !vrok {
				delete(vn, alloc)
				serve_write_error(w, id_raw, "INTERNAL_ERROR", `failed to encode variable value`, alloc = alloc)
				return
			}
			append(&var_names, vn)
			append(&var_raws, vr)
		}
	}

	sorted_var_names := make([]string, len(var_names), alloc)
	defer delete(sorted_var_names, alloc)
	copy(sorted_var_names, var_names[:])
	base_sort.ordered(sorted_var_names)

	entry: ^Serve_Cache_Entry
	cached: bool
	ec, em: string
	el, ecol: u64
	defer if em != "" { delete(em, alloc) }

	eff_lang := lang_str
	if has_key {
		hit, ok := serve_cache_take_key(srv, key_str, {.Jq, .Jsonpath, .Sql, .Sq}, "compiled filter key not found in cache", `"key" refers to a compiled schema, not a query filter`, w, id_raw, alloc)
		if !ok { return }
		entry_lang := "jq" if hit.kind == .Jq else ("jsonpath" if hit.kind == .Jsonpath else ("sq" if hit.kind == .Sq else "sql"))
		if has_lang && lang_str != entry_lang {
			serve_cache_entry_release(hit)
			serve_write_errorf(w, id_raw, "INVALID_REQUEST", alloc, `"key" refers to a %s program, not %q`, entry_lang, lang_str)
			return
		}
		if has_vars && hit.kind == .Jsonpath {
			serve_cache_entry_release(hit)
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"vars" is only supported for lang "jq", "sql", and "sq"`, alloc = alloc)
			return
		}
		entry, cached, eff_lang = hit, true, entry_lang
	} else {
		switch lang_str {
		case "jq":
			entry, cached, ec, em, el, ecol = serve_compile_or_get_jq(srv, filter_str, sorted_var_names, alloc)
		case "jsonpath":
			entry, cached, ec, em, el, ecol = serve_compile_or_get_jsonpath(srv, filter_str, alloc)
		case "sql":
			entry, cached, ec, em, el, ecol = serve_compile_or_get_sql(srv, filter_str, alloc, null_missing_columns = null_missing_columns, var_names = sorted_var_names)
		case "sq":
			entry, cached, ec, em, el, ecol = serve_compile_or_get_sq(srv, filter_str, alloc)
		}
		if ec != "" {
			serve_write_error(w, id_raw, ec, em, el, ecol, alloc)
			return
		}
	}
	defer serve_cache_entry_release(entry)

	is_framed := from_framing == .Lines || from_framing == .Seq || from_framing == .Elements || from_framing == .Members
	has_uri_aux := (eff_lang == "jq" && plan_has_uri_aux(&entry.jq_prog.plan.contract)) ||
		(eff_lang == "sql" && (plan_has_uri_aux(&entry.sql_prog.doc_plan) || plan_has_uri_aux(stury.sql_plan_for_framing(entry.sql_prog, is_framed))))
	if has_uri_aux {
		serve_write_error(w, id_raw, "FORBIDDEN_IO", "SQL file URI sources are not supported in stury serve", alloc = alloc)
		return
	}

	if locked_allocator_exceeded(&bguard) {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}

	// Query-output amplification cap from the request input size (`data`/`file`
	// bytes in `raw_data`) and the effective per-request budget, mirroring the CLI.
	out_limit, out_from_mem := query_output_limit_for(eff_budget.memory, u64(len(raw_data)))

	em_state := Serve_Query_Emit{
		w          = w,
		id_raw     = id_raw,
		stream     = stream,
		to_is_json = to_is_json,
		to_spec    = to_spec,
		to_framing = to_framing,
		budget     = eff_budget,
		balloc     = balloc,
		bguard     = &bguard,
		item_sb    = strings.builder_make(0, 256 if stream else 0, alloc),
		alloc      = alloc,
		output_limit    = out_limit,
		output_from_mem = out_from_mem,
		cancel          = req_cancel,
		srv_cancel      = &srv.cancel,
	}
	em_state.items_buf.allocator = balloc
	defer {
		delete(em_state.items_buf)
		strings.builder_destroy(&em_state.item_sb)
		if em_state.fmt_err_msg != "" { delete(em_state.fmt_err_msg, alloc) }
	}

	read_opts := serve_read_opts(eff_budget, inp.dups, balloc)
	if !serve_apply_sheet_opts(&inp.sheet_opts, from_spec, &from_framing, &read_opts, w, id_raw, alloc) { return }

	qerr := stury.Query_Error.None
	halt_code := 0
	read_err: tape.Error
	err_text := ""
	err_text_owned := false
	defer if err_text_owned && err_text != "" { delete(err_text, alloc) }

	cancel_ptr := req_cancel if req_cancel != nil else &srv.cancel
	svars: []stury.Session_Var
	if len(var_names) > 0 && (eff_lang == "jq" || eff_lang == "sql" || eff_lang == "sq") {
		svars = make([]stury.Session_Var, len(var_names), alloc)
	}
	defer {
		for &sv in svars {
			if sv.has_doc { tape.destroy_document(&sv.doc) }
		}
		delete(svars, alloc)
	}
	if len(svars) > 0 {
		for vn, idx in var_names {
			vdoc, vdok := serve_build_doc(var_raws[idx], engine.spec_of_id(.Json), serve_read_opts(eff_budget, .Default, balloc), &bguard, w, id_raw, balloc, alloc)
			if !vdok { return }
			svars[idx] = {name = vn, kind = .Document, doc = vdoc, has_doc = true}
		}
	}
	qopts := stury.Query_Options{
		read            = read_opts,
		budget          = eff_budget,
		framing         = from_framing,
		cancel          = cancel_ptr,
		budget_exceeded = &bguard.exceeded if eff_budget.memory > 0 else nil,
		vars            = svars,
	}
	switch eff_lang {
	case "jq", "sql", "sq":
		qres: stury.Query_Result
		if eff_lang == "jq" {
			qopts.build_config = BUILD_CONFIG
			qopts.hooks = {worker_setup = serve_jq_worker_setup}
			qres = stury.jq_run(entry.jq_prog, raw_data, from_spec, serve_query_emit_cb, &em_state, qopts, balloc)
			halt_code = qres.halt_code
		} else if eff_lang == "sq" {
			qopts.slurp = stury.sq_uses_inputs(entry.sq_prog)
			qres = stury.sq_eval(entry.sq_prog, raw_data, from_spec, serve_query_emit_cb, &em_state, qopts, balloc)
		} else {
			qres = stury.sql_eval(entry.sql_prog, raw_data, from_spec, serve_query_emit_cb, &em_state, qopts, balloc)
		}
		defer stury.query_result_destroy(&qres)
		qerr = qres.err
		read_err = qres.read_err
		if qres.message != "" {
			err_text = strings.clone(qres.message, alloc)
			err_text_owned = true
		}

	case "jsonpath":
		jpres := stury.jsonpath_eval(entry.jp_prog, raw_data, from_spec, serve_jp_emit_cb, &em_state, {
			read            = read_opts,
			budget          = eff_budget,
			framing         = from_framing,
			cancel          = cancel_ptr,
			budget_exceeded = qopts.budget_exceeded,
		}, balloc)
		defer stury.query_result_destroy(&jpres)
		qerr = jpres.err
		read_err = jpres.read_err
		if jpres.message != "" {
			err_text = strings.clone(jpres.message, alloc)
			err_text_owned = true
		}
	}

	if em_state.write_failed {
		return
	}
	if em_state.output_exceeded {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", query_output_cap_msg(em_state.output_from_mem), alloc = alloc)
		return
	}
	if em_state.fmt_err_msg != "" {
		serve_write_error(w, id_raw, "RUNTIME_ERROR", em_state.fmt_err_msg, alloc = alloc)
		return
	}
	if locked_allocator_exceeded(&bguard) || em_state.oom {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}
	timed_out := req_timed_out != nil && sync.atomic_load(req_timed_out) != 0
	if timed_out {
		serve_write_error(w, id_raw, "TIMEOUT", "query execution deadline exceeded", alloc = alloc)
		return
	}
	cancelled := sync.atomic_load(&srv.cancel) != 0 || (req_cancel != nil && sync.atomic_load(req_cancel) != 0)
	if qerr != .None && !(qerr == .Stopped && !cancelled) && !(qerr == .Halted && halt_code == 0) {
		switch qerr {
		case .Exceeded:
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", err_text if err_text != "" else "execution budget exceeded", alloc = alloc)
		case .No_Memory:
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED" if eff_budget.memory > 0 else "INTERNAL_ERROR", "out of memory", alloc = alloc)
		case .Read_Error:
			tc, tm, tl, tcol := format_tape_err_for_serve(raw_data, read_err, from_spec, alloc)
			defer delete(tm, alloc)
			serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
		case .Stopped:
			serve_write_error(w, id_raw, "RUNTIME_ERROR", "request cancelled", alloc = alloc)
		case .Bad_Option:
			serve_write_error(w, id_raw, "INVALID_REQUEST", err_text if err_text != "" else "invalid query option", alloc = alloc)
		case .None, .Failed, .Halted, .Tainted, .Write_Error:
			serve_write_error(w, id_raw, "RUNTIME_ERROR", err_text if err_text != "" else "query runtime error", alloc = alloc)
		}
		return
	}

	if stream {
		sb := serve_ok_begin(id_raw, 64, alloc)
		fmt.sbprintf(&sb, `"done":true,"count":%d`, em_state.count)
		serve_ok_finish_cached(w, &sb, cached)
		return
	}

	if to_is_json {
		sb := serve_ok_begin(id_raw, 64 + len(em_state.items_buf), alloc)
		strings.write_string(&sb, `"results":[`)
		strings.write_bytes(&sb, em_state.items_buf[:])
		strings.write_byte(&sb, ']')
		serve_ok_finish_cached(w, &sb, cached)
		return
	}

	// G243-F01 + G218-F02: zero query results with non-JSON `to` render empty output instead of `[]` or RUNTIME_ERROR.
	if em_state.count == 0 {
		sb := serve_ok_begin(id_raw, 32, alloc)
		strings.write_string(&sb, `"output":""`)
		serve_ok_finish_cached(w, &sb, cached)
		return
	}

	// Non-JSON output format: wrap collected JSON items into a JSON array and transcode.
	out_doc, berr := build_collected_json_doc(em_state.items_buf[:], eff_budget, balloc)
	if berr != nil {
		if locked_allocator_exceeded(&bguard) || is_tape_exceeded(berr) {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		} else {
			tc, tm, tl, tcol := format_tape_err_for_serve(nil, berr, engine.spec_of_id(.Json), alloc)
			defer delete(tm, alloc)
			serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
		}
		return
	}
	defer tape.destroy_document(&out_doc)

	multi_yaml := false
	wopts := engine.Write_Options{framing = write_framing_of(to_spec, to_framing)}
	if to_render == .None {
		te, _ := engine.entry_of_spec(to_spec)
		if em_state.count > 1 && (.Single_Doc_Write in te.caps || to_jcs) {
			to_disp := "json:jcs" if to_jcs else te.name
			serve_write_errorf(w, id_raw, "RUNTIME_ERROR", alloc, "format %q can only hold one document (query emitted %d results)", to_disp, em_state.count)
			return
		}
		no_indent := (te.family == .Json && (to_framing == .Lines || to_framing == .Seq)) || serve_no_indent_family(te.family)
		multi_yaml = em_state.count > 1 && (te.family == .Yaml || (te.family == .Json && (to_framing == .Lines || to_framing == .Seq)))
		wopts.indent = 0 if (no_indent || to_jcs) else 2
		wopts.sort_keys = to_jcs
		wopts.jcs = to_jcs
	}

	rendered := make([dynamic]u8, 0, 256 if eff_budget.memory == 0 else 0, balloc)
	defer delete(rendered)
	werr, cap_ex, ch_oom := render_collected_json_items(
		&rendered, &out_doc, em_state.count, to_spec, to_render, {}, wopts, multi_yaml, false, em_state.output_limit, balloc,
	)
	if ch_oom {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}
	if cap_ex {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", query_output_cap_msg(em_state.output_from_mem), alloc = alloc)
		return
	}
	if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 {
		serve_write_error(w, id_raw, "TIMEOUT", "query execution deadline exceeded", alloc = alloc)
		return
	}
	if werr != nil || locked_allocator_exceeded(&bguard) {
		if locked_allocator_exceeded(&bguard) {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		} else {
			wm := write_error_string_ctx(werr, &out_doc, to_spec, alloc)
			defer delete(wm, alloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", wm, alloc = alloc)
		}
		return
	}

	sb := serve_ok_begin(id_raw, 64 + len(rendered), alloc)
	strings.write_string(&sb, `"output":`)
	write_json_escaped_string(&sb, string(rendered[:]))
	serve_ok_finish_cached(w, &sb, cached)
}
