package cli

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:stury"

// Schema and syntax validation (`check`) for `stury serve`.

@(private = "file", rodata)
SERVE_CHECK_FIELDS := [?]Serve_Field_Bit{
	{"schema",        1 << 0},
	{"schema_file",   1 << 1},
	{"key",           1 << 2},
	{"schema_format", 1 << 3},
	{"max_errors",    1 << 4},
	{"draft",         1 << 5},
	{"schema_draft",  1 << 5},
	{"format_assert", 1 << 6},
}

@(private, optimization_mode = "favor_size")
handle_check :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	inp := serve_input_fields_init(srv.o.dups)
	has_schema, has_schema_file, has_key, has_schema_fmt := false, false, false, false
	has_max_errors, has_draft, has_format_assert := false, false, false
	schema_node := tape.NO_NODE
	schema_file, key_str := "", ""
	sfmt := Serve_Schema_Fmt.Json
	draft := srv.o.schema_draft
	format_assert := srv.o.format_assert
	max_errors := 0
	seen: u32

	defer {
		serve_input_fields_destroy(&inp, alloc)
		delete(schema_file, alloc)
		delete(key_str, alloc)
	}

	for {
		ck, cv, p := tape.next_child(r, &ch, .Group)
		if p != .Found { break }
		k, kok := decode_node_str(doc, ck, alloc)
		if !kok { serve_write_error(w, id_raw, "INVALID_REQUEST", "invalid request key", alloc = alloc); return }
		defer delete(k, alloc)
		if cm, cok := serve_try_parse_common_field(&inp, doc, k, cv, w, id_raw, alloc, allow_sheet = true); cm {
			if !cok { return }
			continue
		}
		if _, cok := serve_claim_field(SERVE_CHECK_FIELDS[:], &seen, k, w, id_raw, alloc); !cok { return }
		switch k {
		case "schema":
			has_schema, schema_node = true, cv
		case "schema_file":
			s, sok := serve_field_str(doc, cv, "schema_file", w, id_raw, alloc)
			if !sok { return }
			schema_file, has_schema_file = s, true
		case "key":
			s, sok := serve_field_str(doc, cv, "key", w, id_raw, alloc)
			if !sok { return }
			if len(s) == 0 {
				delete(s, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"key" must be a non-empty string`, alloc = alloc)
				return
			}
			key_str, has_key = s, true
		case "schema_format":
			s, sok := serve_field_str(doc, cv, "schema_format", w, id_raw, alloc)
			if !sok { return }
			defer delete(s, alloc)
			sf, sfok := parse_schema_fmt(s)
			if !sfok {
				msg := fmt.aprintf("unsupported schema_format %q", s, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
				return
			}
			sfmt, has_schema_fmt = sf, true
		case "max_errors":
			v, vok := decode_node_u64(doc, cv)
			if !vok || v == 0 || v > u64(max(int)) {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"max_errors" must be a positive integer`, alloc = alloc)
				return
			}
			max_errors, has_max_errors = int(v), true
		case "draft", "schema_draft":
			s, sok := serve_field_str(doc, cv, k, w, id_raw, alloc)
			if !sok { return }
			defer delete(s, alloc)
			dv, dok := parse_draft_str(s)
			if !dok {
				msg := fmt.aprintf("invalid schema draft %q", s, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
				return
			}
			draft, has_draft = dv, true
		case "format_assert":
			b, bok := serve_field_bool(doc, cv, "format_assert", w, id_raw, alloc)
			if !bok { return }
			format_assert, has_format_assert = b, true
		}
	}

	if (has_schema && has_schema_file) || (has_key && (has_schema || has_schema_file)) {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema", "schema_file", and "key" are mutually exclusive`, alloc = alloc)
		return
	}
	if has_key {
		if has_schema_fmt || has_draft || has_format_assert {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema_format", "draft", and "format_assert" cannot be combined with "key"`, alloc = alloc)
			return
		}
	} else if !has_schema && !has_schema_file {
		if has_schema_fmt {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema_format" requires "schema" or "schema_file"`, alloc = alloc)
			return
		}
		if has_max_errors || has_draft || has_format_assert {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"draft", "format_assert", and "max_errors" require "schema", "schema_file", or "key"`, alloc = alloc)
			return
		}
	} else {
		if (sfmt == .Ddl || sfmt == .Xsd || sfmt == .Dtd) && has_draft {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"draft" only applies to JSON/YAML schemas`, alloc = alloc)
			return
		}
		if sfmt == .Dtd && has_format_assert {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"format_assert" does not apply to DTD schemas`, alloc = alloc)
			return
		}
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, inp.has_budget, inp.budget_node, w, id_raw, alloc)
	if !bok { return }

	from_spec, _, from_ok := serve_resolve_from_spec(inp.has_from, inp.from_str, inp.has_file, inp.file_path, false, "check", w, id_raw, alloc)
	if !from_ok { return }

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	if !has_schema && !has_schema_file && !has_key {
		ro := tape.Options{budget = eff_budget, dups = inp.dups, seed = tape.random_seed()}
		if eff_budget.memory > 0 { ro.scratch = balloc }
		if !serve_apply_sheet_opts(&inp.sheet_opts, from_spec, nil, &ro, w, id_raw, alloc) { return }
		doc_h, dok := serve_acquire_doc(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, false, ro, eff_budget, &bguard, w, id_raw, balloc, alloc)
		if !dok { return }
		serve_doc_handle_release(&doc_h, balloc)
		sb := serve_ok_begin(id_raw, 48, alloc)
		strings.write_string(&sb, `"valid":true,"errors":[],"cached":false`)
		serve_ok_finish(w, &sb)
		return
	}

	raw_data, dec_code, dec_msg := resolve_input_data(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, false, eff_budget, balloc, alloc)
	if dec_code != "" {
		defer delete(dec_msg, alloc)
		serve_write_error(w, id_raw, dec_code, dec_msg, alloc = alloc)
		return
	}
	defer delete(raw_data, balloc)

	entry: ^Serve_Cache_Entry
	cached := false
	if has_key {
		hit, ok_k := serve_cache_get_by_key(&srv.cache, key_str)
		if !ok_k {
			serve_write_error(w, id_raw, "CACHE_MISS", "compiled schema key not found in cache", alloc = alloc)
			return
		}
		if hit.kind != .Schema {
			serve_cache_entry_release(hit)
			serve_write_error(w, id_raw, "INVALID_REQUEST", `compiled "key" is not a schema`, alloc = alloc)
			return
		}
		entry, cached = hit, true
	} else {
		schema_src := ""
		schema_src_alloc := balloc
		if has_schema_file {
			sraw, scode, smsg := serve_read_contained_file(srv, schema_file, eff_budget, balloc, alloc)
			if scode != "" {
				defer delete(smsg, alloc)
				serve_write_error(w, id_raw, scode, smsg, alloc = alloc)
				return
			}
			schema_src = string(sraw)
		} else {
			schema_src_alloc = alloc
			sstr, sec, sem := extract_schema_source_str(doc, schema_node, sfmt, "schema", alloc)
			if sec != "" {
				defer delete(sem, alloc)
				serve_write_error(w, id_raw, sec, sem, alloc = alloc)
				return
			}
			schema_src = sstr
		}
		defer delete(schema_src, schema_src_alloc)

		ec, em := "", ""
		el, ecol := u64(0), u64(0)
		entry, cached, ec, em, el, ecol = serve_compile_or_get_schema(srv, schema_src, sfmt, draft, format_assert, inp.dups, eff_budget, alloc)
		if ec != "" {
			defer delete(em, alloc)
			serve_write_error(w, id_raw, ec, em, el, ecol, alloc)
			return
		}
	}
	defer serve_cache_entry_release(entry)

	sink: engine.Check_Sink
	engine.check_sink_init(&sink, balloc)
	defer engine.check_sink_destroy(&sink)

	chk_ro := tape.Options{budget = eff_budget, dups = inp.dups}
	if !serve_apply_sheet_opts(&inp.sheet_opts, from_spec, nil, &chk_ro, w, id_raw, alloc) { return }
	chk_sheet_opts, _ := chk_ro.format.(tape.Sheet_Options)
	chk_dsv_opts, _ := chk_ro.format.(tape.Dsv_Options)
	res := engine.check_schema(raw_data, from_spec, &entry.schema_prog.plan, {
		dups         = inp.dups,
		best_match   = true,
		skip_formats = srv.o.no_formats,
		budget       = eff_budget,
		scratch      = balloc if eff_budget.memory > 0 else {},
		seed         = tape.random_seed(),
	}, &sink, balloc, dsv_opts = chk_dsv_opts, sheet_opts = chk_sheet_opts)
	defer stury.destroy_check_result(&res)

	if sync.atomic_load(&bguard.exceeded) != 0 || res.err.kind == .No_Memory || res.err.kind == .Exceeded {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "validation budget exceeded", alloc = alloc)
		return
	}
	if res.err.kind == .Bad_Option {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "invalid validation option", alloc = alloc)
		return
	}
	if res.err.walk_err != nil {
		tc, tm, tl, tcol := format_tape_err_for_serve(raw_data, res.err.walk_err, from_spec, alloc)
		defer delete(tm, alloc)
		serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
		return
	}

	sb := serve_ok_begin(id_raw, 224, alloc)
	fmt.sbprintf(&sb, `"valid":%s,"errors":[`, "true" if res.valid else "false")

	truncated := false
	if !res.valid {
		entries := sink.entries[:]
		if max_errors > 0 && len(entries) > max_errors {
			entries = entries[:max_errors]
			truncated = true
		}
		me, owned_ptrs, me_ok := make_problem_entries(entries, alloc)
		if !me_ok {
			strings.builder_destroy(&sb)
			serve_write_error(w, id_raw, "INTERNAL_ERROR", "out of memory formatting validation errors", alloc = alloc)
			return
		}
		defer free_problem_entries(me, owned_ptrs, alloc)

		for e, idx in me {
			if idx > 0 { strings.write_byte(&sb, ',') }
			ce := entries[idx]
			msg := resolve_schema_error_msg(e, entries, idx, nil, alloc)
			defer delete(msg, alloc)
			strings.write_string(&sb, `{"pointer":`)
			write_json_escaped_string(&sb, e.pointer)
			strings.write_string(&sb, `,"code":`)
			write_json_escaped_string(&sb, model.error_code(e.kind))
			if ce.keyword != "" {
				strings.write_string(&sb, `,"keyword":`)
				write_json_escaped_string(&sb, ce.keyword)
			}
			if ce.keyword_location != "" {
				strings.write_string(&sb, `,"schema_path":`)
				write_json_escaped_string(&sb, ce.keyword_location)
			}
			strings.write_string(&sb, `,"message":`)
			write_json_escaped_string(&sb, msg)
			if ce.at != tape.NO_BYTE && len(raw_data) > 0 {
				pl := tape.offset_place(raw_data, nil, min(ce.at, u64(len(raw_data))))
				if pl.line > 0 {
					fmt.sbprintf(&sb, `,"line":%d,"col":%d`, pl.line, pl.col)
				}
			}
			strings.write_byte(&sb, '}')
		}
	}

	if truncated {
		fmt.sbprintf(&sb, `],"truncated":true,"cached":%s`, "true" if cached else "false")
	} else {
		fmt.sbprintf(&sb, `],"cached":%s`, "true" if cached else "false")
	}
	serve_ok_finish(w, &sb)
}
