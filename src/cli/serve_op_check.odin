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
	{"format_assert", 1 << 6},
}

@(private, optimization_mode = "favor_size")
handle_check :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	it, iok := serve_obj_open(doc, tape.ROOT, w, id_raw, alloc)
	if !iok { return }
	defer serve_obj_close(&it)

	inp := serve_input_fields_init(srv.o.dups)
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
		k, cv, more, ok := serve_req_next_field(&it, &inp, SERVE_CHECK_FIELDS[:], &seen, w, id_raw, allow_sheet = true)
		if !ok { return }
		if !more { break }
		switch k {
		case "schema":
			schema_node = cv
		case "schema_file":
			s, sok := serve_field_str(doc, cv, "schema_file", w, id_raw, alloc)
			if !sok { return }
			schema_file = s
		case "key":
			s, sok := serve_field_nonempty_str(doc, cv, "key", w, id_raw, alloc)
			if !sok { return }
			key_str = s
		case "schema_format":
			sf, sfok := serve_field_schema_fmt(doc, cv, "schema_format", w, id_raw, alloc)
			if !sfok { return }
			sfmt = sf
		case "max_errors":
			v, vok := decode_node_u64(doc, cv)
			if !vok || v == 0 || v > u64(max(int)) {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"max_errors" must be a positive integer`, alloc = alloc)
				return
			}
			max_errors = int(v)
		case "draft":
			dv, dok := serve_field_draft(doc, cv, k, w, id_raw, alloc)
			if !dok { return }
			draft = dv
		case "format_assert":
			b, bok := serve_field_bool(doc, cv, "format_assert", w, id_raw, alloc)
			if !bok { return }
			format_assert = b
		}
	}

	has_schema        := (seen & (1 << 0)) != 0
	has_schema_file   := (seen & (1 << 1)) != 0
	has_key           := (seen & (1 << 2)) != 0
	has_schema_fmt    := (seen & (1 << 3)) != 0
	has_max_errors    := (seen & (1 << 4)) != 0
	has_draft         := (seen & (1 << 5)) != 0
	has_format_assert := (seen & (1 << 6)) != 0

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
		ro := serve_read_opts(eff_budget, inp.dups, balloc)
		if !serve_apply_sheet_opts(&inp.sheet_opts, from_spec, nil, &ro, w, id_raw, alloc) { return }
		doc_h, dok := serve_acquire_doc(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, false, ro, eff_budget, &bguard, w, id_raw, balloc, alloc)
		if !dok { return }
		serve_doc_handle_release(&doc_h, balloc)
		sb := serve_ok_begin(id_raw, 48, alloc)
		strings.write_string(&sb, `"valid":true,"errors":[]`)
		serve_ok_finish_cached(w, &sb, false)
		return
	}

	raw_data, rok := serve_resolve_input_or_err(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, false, eff_budget, w, id_raw, balloc, alloc)
	if !rok { return }
	defer delete(raw_data, balloc)

	entry: ^Serve_Cache_Entry
	cached := false
	if has_key {
		hit, ok_k := serve_cache_take_key(srv, key_str, {.Schema}, "compiled schema key not found in cache", `compiled "key" is not a schema`, w, id_raw, alloc)
		if !ok_k { return }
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

	chk_ro := serve_read_opts(eff_budget, inp.dups, balloc)
	if !serve_apply_sheet_opts(&inp.sheet_opts, from_spec, nil, &chk_ro, w, id_raw, alloc) { return }
	res := engine.check_schema(raw_data, from_spec, &entry.schema_prog.plan, {
		dups         = inp.dups,
		best_match   = true,
		skip_formats = srv.o.no_formats,
		budget       = eff_budget,
		format       = chk_ro.format,
		scratch      = chk_ro.scratch,
		seed         = chk_ro.seed,
	}, &sink, balloc)
	defer stury.destroy_check_result(&res)

	if locked_allocator_exceeded(&bguard) || res.err.kind == .No_Memory || res.err.kind == .Exceeded {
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

	if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 {
		serve_write_error(w, id_raw, "TIMEOUT", "validation deadline exceeded", alloc = alloc)
		return
	}
	if sync.atomic_load(&srv.cancel) != 0 || (req_cancel != nil && sync.atomic_load(req_cancel) != 0) {
		serve_write_error(w, id_raw, "RUNTIME_ERROR", "request cancelled", alloc = alloc)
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
		from_e, from_e_ok := engine.entry_of_spec(from_spec)
		emit_place := from_e_ok && !from_e.binary && len(raw_data) > 0
		lidx := tape.Line_Index{allocator = balloc}
		defer tape.destroy_line_index(&lidx)
		for ce, idx in entries {
			if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 {
				strings.builder_destroy(&sb)
				serve_write_error(w, id_raw, "TIMEOUT", "validation deadline exceeded", alloc = alloc)
				return
			}
			if sync.atomic_load(&srv.cancel) != 0 || (req_cancel != nil && sync.atomic_load(req_cancel) != 0) {
				strings.builder_destroy(&sb)
				serve_write_error(w, id_raw, "RUNTIME_ERROR", "request cancelled", alloc = alloc)
				return
			}
			if idx > 0 { strings.write_byte(&sb, ',') }
			d := format_schema_error_detail(ce, nil, alloc)
			if !d.ok {
				strings.builder_destroy(&sb)
				serve_write_error(w, id_raw, "INTERNAL_ERROR", "out of memory formatting validation errors", alloc = alloc)
				return
			}
			strings.write_string(&sb, `{"pointer":`)
			write_json_escaped_string(&sb, d.ptr)
			strings.write_string(&sb, `,"code":`)
			write_json_escaped_string(&sb, model.error_code(d.mk))
			if ce.keyword != "" {
				strings.write_string(&sb, `,"keyword":`)
				write_json_escaped_string(&sb, ce.keyword)
			}
			if ce.keyword_location != "" {
				strings.write_string(&sb, `,"schema_path":`)
				write_json_escaped_string(&sb, ce.keyword_location)
			}
			strings.write_string(&sb, `,"message":`)
			write_json_escaped_string(&sb, d.msg)
			schema_error_detail_destroy(&d, alloc)
			if emit_place && ce.at != tape.NO_BYTE {
				pl := tape.offset_place(raw_data, &lidx, min(ce.at, u64(len(raw_data))))
				if pl.line > 0 {
					fmt.sbprintf(&sb, `,"line":%d,"col":%d`, pl.line, pl.col)
				}
			}
			strings.write_byte(&sb, '}')
		}
	}

	strings.write_byte(&sb, ']')
	if truncated {
		strings.write_string(&sb, `,"truncated":true`)
	}
	serve_ok_finish_cached(w, &sb, cached)
}
