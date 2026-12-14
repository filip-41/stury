package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:stury"

@(private)
handle_query :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	lang_str, filter_str, key_str, file_path, from_str, to_str := "", "", "", "", "", ""
	has_lang, has_filter, has_key, has_data, has_file, has_from, has_to, has_vars, has_budget := false, false, false, false, false, false, false, false, false
	stream := false
	null_missing_columns := false
	dups := srv.o.dups
	data_node, vars_node, budget_node := tape.NO_NODE, tape.NO_NODE, tape.NO_NODE
	seen: u32

	defer {
		delete(lang_str, alloc)
		delete(filter_str, alloc)
		delete(key_str, alloc)
		delete(file_path, alloc)
		delete(from_str, alloc)
		delete(to_str, alloc)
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
		case "lang":   bit = 1 << 2
		case "filter": bit = 1 << 3
		case "data":   bit = 1 << 4
		case "file":   bit = 1 << 5
		case "from":   bit = 1 << 6
		case "to":     bit = 1 << 7
		case "vars":   bit = 1 << 8
		case "stream": bit = 1 << 9
		case "budget": bit = 1 << 10
		case "dups":   bit = 1 << 11
		case "key":    bit = 1 << 12
		case "null_missing_columns": bit = 1 << 13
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
		case "lang":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"lang" must be a string`, alloc = alloc); return }
			lang_str, has_lang = s, true
		case "filter":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"filter" must be a string`, alloc = alloc); return }
			filter_str, has_filter = s, true
		case "key":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"key" must be a string`, alloc = alloc); return }
			key_str, has_key = s, true
		case "null_missing_columns":
			b, bok := decode_node_bool(doc, cv)
			if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"null_missing_columns" must be a boolean`, alloc = alloc); return }
			null_missing_columns = b
		case "data":
			has_data, data_node = true, cv
		case "file":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"file" must be a string`, alloc = alloc); return }
			file_path, has_file = s, true
		case "from":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"from" must be a string`, alloc = alloc); return }
			from_str, has_from = s, true
		case "to":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"to" must be a string`, alloc = alloc); return }
			to_str, has_to = s, true
		case "vars":
			if doc.nodes[cv].kind != .Object {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"vars" must be a JSON object`, alloc = alloc)
				return
			}
			has_vars, vars_node = true, cv
		case "stream":
			b, bok := decode_node_bool(doc, cv)
			if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"stream" must be a boolean`, alloc = alloc); return }
			stream = b
		case "budget":
			has_budget, budget_node = true, cv
		case "dups":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"dups" must be a string`, alloc = alloc); return }
			defer delete(s, alloc)
			dv, dok := parse_dups_str(s)
			if !dok {
				msg := fmt.aprintf(`invalid dups policy %q`, s, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
				return
			}
			if dv == .All {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"dups": "all" is not supported in query mode (duplicates would be lost)`, alloc = alloc)
				return
			}
			dups = dv
		}
	}

	if has_filter && has_key {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"filter" and "key" are mutually exclusive`, alloc = alloc)
		return
	}
	if !has_filter && !has_key {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "filter" or "key" field`, alloc = alloc)
		return
	}
	if has_lang && lang_str != "jq" && lang_str != "jsonpath" && lang_str != "sql" {
		msg := fmt.aprintf(`invalid query lang %q (expected jq, jsonpath, or sql)`, lang_str, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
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

	eff_budget := srv.o.budget
	if has_budget {
		b, berr := parse_budget_obj(doc, budget_node, srv.o.budget, alloc)
		if berr != "" {
			defer delete(berr, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", berr, alloc = alloc)
			return
		}
		eff_budget = b
	}

	from_spec := engine.spec_of_id(.Json)
	from_framing := engine.Framing.Single
	if has_from {
		sp, fr, ok := parse_format(from_str)
		if !ok {
			msg := fmt.aprintf("unsupported input format %q", from_str, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
			return
		}
		from_spec, from_framing = sp, fr
	}
	from_spec, from_framing = serve_infer_from_file(has_file, file_path, has_from, from_spec, from_framing)

	to_spec := engine.spec_of_id(.Json)
	to_framing := engine.Framing.Single
	to_render := Output_Render.None
	to_is_json := true
	if has_to {
		if rk, is_r := parse_output_render(to_str); is_r {
			to_spec, to_framing, to_render, to_is_json = nil, .Single, rk, false
		} else {
			sp, fr, ok := parse_format(to_str)
			if !ok {
				msg := fmt.aprintf("unsupported output format %q", to_str, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
				return
			}
			te, _ := engine.entry_of_spec(sp)
			if te.binary {
				msg := fmt.aprintf("binary output format %q is not supported over NDJSON", to_str, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
				return
			}
			to_spec, to_framing = sp, fr
			to_is_json = te.id == .Json && fr == .Single
		}
	}
	if stream && !to_is_json {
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

	raw_data, dec_code, dec_msg := resolve_input_data(srv, doc, has_data, data_node, has_file, file_path, has_from, from_spec, false, eff_budget, balloc, alloc)
	if dec_code != "" {
		defer delete(dec_msg, alloc)
		serve_write_error(w, id_raw, dec_code, dec_msg, alloc = alloc)
		return
	}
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
		if has_lang && lang_str != "jq" && lang_str != "sql" {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"vars" is only supported for lang "jq" and "sql"`, alloc = alloc)
			return
		}
		vch, _, vcerr := tape.children(r, vars_node, alloc, .Group)
		if vcerr != nil {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "vars"`, alloc = alloc)
			return
		}
		defer tape.destroy_children(&vch)
		for {
			vck, vcv, vp := tape.next_child(r, &vch, .Group)
			if vp != .Found { break }
			vn, vnok := decode_node_str(doc, vck, alloc)
			if !vnok || !is_jq_ident(vn) {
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
	slice.sort(sorted_var_names)

	entry: ^Serve_Cache_Entry
	cached: bool
	ec, em: string
	el, ecol: u64
	defer if em != "" { delete(em, alloc) }

	eff_lang := lang_str
	if has_key {
		hit, ok := serve_cache_get_by_key(&srv.cache, key_str)
		if !ok {
			serve_write_error(w, id_raw, "CACHE_MISS", "compiled filter key not found in cache", alloc = alloc)
			return
		}
		if hit.kind == .Schema {
			serve_cache_entry_release(hit)
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"key" refers to a compiled schema, not a query filter`, alloc = alloc)
			return
		}
		entry_lang := "jq" if hit.kind == .Jq else ("jsonpath" if hit.kind == .Jsonpath else "sql")
		if has_lang && lang_str != entry_lang {
			serve_cache_entry_release(hit)
			msg := fmt.aprintf(`"key" refers to a %s program, not %q`, entry_lang, lang_str, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		if has_vars && hit.kind == .Jsonpath {
			serve_cache_entry_release(hit)
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"vars" is only supported for lang "jq" and "sql"`, alloc = alloc)
			return
		}
		if null_missing_columns && hit.kind != .Sql {
			serve_cache_entry_release(hit)
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"null_missing_columns" only applies to lang "sql"`, alloc = alloc)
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
		}
		if ec != "" {
			serve_write_error(w, id_raw, ec, em, el, ecol, alloc)
			return
		}
	}
	defer serve_cache_entry_release(entry)

	if eff_lang == "sql" {
		is_framed := from_framing == .Lines || from_framing == .Seq || from_framing == .Elements || from_framing == .Members
		plan := stury.sql_plan_for_framing(entry.sql_prog, is_framed)
		if plan_has_uri_aux(&entry.sql_prog.doc_plan) || plan_has_uri_aux(plan) {
			serve_write_error(w, id_raw, "FORBIDDEN_IO", "SQL file URI sources are not supported in stury serve", alloc = alloc)
			return
		}
	} else if eff_lang == "jq" && plan_has_uri_aux(&entry.jq_prog.plan.contract) {
		serve_write_error(w, id_raw, "FORBIDDEN_IO", "SQL file URI sources are not supported in stury serve", alloc = alloc)
		return
	}

	if sync.atomic_load(&bguard.exceeded) != 0 {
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
	}
	em_state.items_buf.allocator = balloc
	defer {
		delete(em_state.items_buf)
		strings.builder_destroy(&em_state.item_sb)
		if em_state.fmt_err_msg != "" { delete(em_state.fmt_err_msg, alloc) }
	}

	read_opts := tape.Options{budget = eff_budget, dups = dups}
	if eff_budget.memory > 0 {
		read_opts.scratch = balloc
	}

	qerr := stury.Query_Error.None
	halt_code := 0
	read_err: tape.Error
	err_text := ""
	err_text_owned := false
	defer if err_text_owned && err_text != "" { delete(err_text, alloc) }

	cancel_ptr := req_cancel if req_cancel != nil else &srv.cancel
	svars: []stury.Session_Var
	if len(var_names) > 0 && (eff_lang == "jq" || eff_lang == "sql") {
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
			vdoc, vderr := engine.build(var_raws[idx], engine.spec_of_id(.Json), {budget = eff_budget}, balloc)
			if vderr != nil {
				if sync.atomic_load(&bguard.exceeded) != 0 {
					serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
					return
				}
				tc, tm, tl, tcol := format_tape_err_for_serve(var_raws[idx], vderr, engine.spec_of_id(.Json), alloc)
				defer delete(tm, alloc)
				serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
				return
			}
			svars[idx] = {name = vn, kind = .Document, doc = vdoc, has_doc = true}
		}
	}
	switch eff_lang {
	case "jq":
		jres := stury.jq_run(entry.jq_prog, raw_data, from_spec, serve_query_emit_cb, &em_state, {
			read            = read_opts,
			budget          = eff_budget,
			framing         = from_framing,
			cancel          = cancel_ptr,
			budget_exceeded = &bguard.exceeded if eff_budget.memory > 0 else nil,
			vars            = svars,
			build_config    = BUILD_CONFIG,
			hooks           = {worker_setup = serve_jq_worker_setup},
		}, balloc)
		defer stury.jq_run_result_destroy(&jres)
		qerr = jres.err
		halt_code = jres.halt_code
		read_err = jres.read_err
		if jres.message != "" {
			err_text = strings.clone(jres.message, alloc)
			err_text_owned = true
		}

	case "jsonpath":
		jpres := stury.jsonpath_eval(entry.jp_prog, raw_data, from_spec, serve_jp_emit_cb, &em_state, {
			read            = read_opts,
			budget          = eff_budget,
			framing         = from_framing,
			cancel          = cancel_ptr,
			budget_exceeded = &bguard.exceeded if eff_budget.memory > 0 else nil,
		}, balloc)
		qerr = jpres.err
		read_err = jpres.read_err

	case "sql":
		sres := stury.sql_eval(entry.sql_prog, raw_data, from_spec, serve_query_emit_cb, &em_state, {
			read            = read_opts,
			budget          = eff_budget,
			framing         = from_framing,
			vars            = svars,
			cancel          = cancel_ptr,
			budget_exceeded = &bguard.exceeded if eff_budget.memory > 0 else nil,
		}, balloc)
		defer stury.sql_eval_result_destroy(&sres)
		qerr = sres.err
		read_err = sres.read_err
		if sres.message != "" {
			err_text = strings.clone(sres.message, alloc)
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
	if sync.atomic_load(&bguard.exceeded) != 0 || em_state.oom {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}
	timed_out := req_timed_out != nil && sync.atomic_load(req_timed_out) != 0
	if timed_out && qerr != .None {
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
		sb := strings.builder_make(0, 128, alloc)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		serve_write_id_prefix(&sb, id_raw)
		fmt.sbprintf(&sb, `"ok":true,"done":true,"count":%d,"cached":%s}}` + "\n", em_state.count, "true" if cached else "false")
		_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
		return
	}

	if to_is_json {
		sb := strings.builder_make(0, 128 + len(em_state.items_buf), alloc)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		serve_write_id_prefix(&sb, id_raw)
		strings.write_string(&sb, `"ok":true,"results":[`)
		strings.write_bytes(&sb, em_state.items_buf[:])
		fmt.sbprintf(&sb, `],"cached":%s}}` + "\n", "true" if cached else "false")
		_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
		return
	}

	// Non-JSON output format: wrap collected JSON items into a JSON array and transcode.
	arr_buf := make([dynamic]u8, 0, len(em_state.items_buf) + 2, balloc)
	defer delete(arr_buf)
	if _, err := append(&arr_buf, '['); err != nil {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}
	if _, err := append(&arr_buf, ..em_state.items_buf[:]); err != nil {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}
	if _, err := append(&arr_buf, ']'); err != nil {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}
	out_doc, berr := engine.build(arr_buf[:], engine.spec_of_id(.Json), {budget = eff_budget}, balloc)
	if berr != nil {
		tc, tm, tl, tcol := format_tape_err_for_serve(arr_buf[:], berr, engine.spec_of_id(.Json), alloc)
		defer delete(tm, alloc)
		serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
		return
	}
	defer tape.destroy_document(&out_doc)

	target_node := tape.Node_Index(1) if em_state.count == 1 else tape.ROOT
	rendered := make([dynamic]u8, 0, 256 if eff_budget.memory == 0 else 0, balloc)
	defer delete(rendered)
	cap_w := Cap_Writer{dst = dyn_bytes_writer(&rendered), limit = em_state.output_limit, armed = em_state.output_limit > 0}
	out_w := cap_writer(&cap_w)
	werr: engine.Write_Error
	if to_render != .None {
		werr = write_doc_render_to(out_w, &out_doc, to_render, {node = target_node}, balloc)
	} else {
		te, _ := engine.entry_of_spec(to_spec)
		no_indent := to_framing == .Lines || te.family == .Toml || te.family == .Dotenv || te.family == .Ini || te.family == .Dsv
		if em_state.count > 1 && .Single_Doc_Write in te.caps {
			msg := fmt.aprintf("format %q can only hold one document (query emitted %d results)", te.name, em_state.count, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", msg, alloc = alloc)
			return
		}
		if em_state.count > 1 && te.family == .Yaml {
			or := tape.Reader{doc = &out_doc}
			oit, _, ocerr := tape.children(or, tape.ROOT, balloc)
			if ocerr != nil {
				serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
				return
			}
			defer tape.destroy_children(&oit)
			idx := 0
			for {
				_, elem, p := tape.next_child(or, &oit, .All)
				if p != .Found { break }
				if idx > 0 {
					_, _ = io.write_string(out_w, "---\n")
				}
				wopts := engine.Write_Options{indent = 2, node = elem, framing = write_framing_of(to_framing)}
				_, werr = engine.write_to(out_w, &out_doc, to_spec, wopts, balloc)
				if werr != nil || cap_w.exceeded { break }
				if len(rendered) > 0 && rendered[len(rendered) - 1] != '\n' {
					_ = io.write_byte(out_w, '\n')
				}
				idx += 1
			}
		} else {
			wopts := engine.Write_Options{
				indent  = 0 if no_indent else 2,
				node    = target_node,
				framing = write_framing_of(to_framing),
			}
			_, werr = engine.write_to(out_w, &out_doc, to_spec, wopts, balloc)
		}
	}
	if cap_w.exceeded {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", query_output_cap_msg(em_state.output_from_mem), alloc = alloc)
		return
	}
	if werr != nil || sync.atomic_load(&bguard.exceeded) != 0 {
		if sync.atomic_load(&bguard.exceeded) != 0 {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		} else {
			wm := write_error_string_ctx(werr, &out_doc, to_spec, alloc)
			defer delete(wm, alloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", wm, alloc = alloc)
		}
		return
	}

	sb := strings.builder_make(0, 128 + len(rendered), alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":true,"output":`)
	write_json_escaped_string(&sb, string(rendered[:]))
	fmt.sbprintf(&sb, `,"cached":%s}}` + "\n", "true" if cached else "false")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}
