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

@(private)
handle_check :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 {
		serve_write_error(w, id_raw, "TIMEOUT", "check execution deadline exceeded", alloc = alloc)
		return
	}
	if req_cancel != nil && sync.atomic_load(req_cancel) != 0 {
		serve_write_error(w, id_raw, "RUNTIME_ERROR", "request cancelled", alloc = alloc)
		return
	}
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	has_schema, has_schema_file, has_schema_fmt, has_data, has_file, has_from, has_budget := false, false, false, false, false, false, false
	schema_node, data_node, budget_node := tape.NO_NODE, tape.NO_NODE, tape.NO_NODE
	schema_file, file_path, from_str := "", "", ""
	sfmt := Serve_Schema_Fmt.Json
	dups := srv.o.dups
	draft := srv.o.schema_draft
	format_assert := srv.o.format_assert
	max_errors := 0
	seen: u32

	defer {
		delete(schema_file, alloc)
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
		case "id":            bit = 1 << 0
		case "op":            bit = 1 << 1
		case "schema":        bit = 1 << 2
		case "schema_file":   bit = 1 << 3
		case "schema_format": bit = 1 << 4
		case "data":          bit = 1 << 5
		case "file":          bit = 1 << 6
		case "from":          bit = 1 << 7
		case "dups":          bit = 1 << 8
		case "max_errors":    bit = 1 << 9
		case "draft":         bit = 1 << 10
		case "format_assert": bit = 1 << 11
		case "budget":        bit = 1 << 12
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
		case "schema":
			has_schema, schema_node = true, cv
		case "schema_file":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema_file" must be a string`, alloc = alloc); return }
			schema_file, has_schema_file = s, true
		case "schema_format":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema_format" must be a string`, alloc = alloc); return }
			defer delete(s, alloc)
			sf, sfok := parse_schema_fmt(s)
			if !sfok {
				msg := fmt.aprintf("unsupported schema_format %q", s, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
				return
			}
			sfmt, has_schema_fmt = sf, true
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
		case "dups":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"dups" must be a string`, alloc = alloc); return }
			defer delete(s, alloc)
			dv, dok := parse_dups_str(s)
			if !dok {
				msg := fmt.aprintf("invalid dups policy %q", s, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
				return
			}
			dups = dv
		case "max_errors":
			v, vok := decode_node_u64(doc, cv)
			if !vok || v == 0 || v > u64(max(int)) {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"max_errors" must be a positive integer`, alloc = alloc)
				return
			}
			max_errors = int(v)
		case "draft":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"draft" must be a string`, alloc = alloc); return }
			defer delete(s, alloc)
			dv, dok := parse_draft_str(s)
			if !dok {
				msg := fmt.aprintf("invalid schema draft %q", s, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
				return
			}
			draft = dv
		case "format_assert":
			b, bok := decode_node_bool(doc, cv)
			if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"format_assert" must be a boolean`, alloc = alloc); return }
			format_assert = b
		case "budget":
			has_budget, budget_node = true, cv
		}
	}

	if has_schema && has_schema_file {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema" and "schema_file" are mutually exclusive`, alloc = alloc)
		return
	}
	if !has_schema && !has_schema_file {
		if has_schema_fmt {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema_format" requires "schema" or "schema_file"`, alloc = alloc)
			return
		}
		if (seen & ((1 << 9) | (1 << 10) | (1 << 11))) != 0 {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"draft", "format_assert", and "max_errors" require "schema" or "schema_file"`, alloc = alloc)
			return
		}
	} else {
		if (sfmt == .Ddl || sfmt == .Xsd || sfmt == .Dtd) && (seen & (1 << 10)) != 0 {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"draft" only applies to JSON/YAML schemas`, alloc = alloc)
			return
		}
		if sfmt == .Dtd && (seen & (1 << 11)) != 0 {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"format_assert" does not apply to DTD schemas`, alloc = alloc)
			return
		}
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
	if has_from {
		sp, fr, ok := parse_format(from_str)
		if !ok {
			msg := fmt.aprintf("unsupported input format %q", from_str, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
			return
		}
		fe, _ := engine.entry_of_spec(sp)
		if fr != .Single && .Columnar_Buffered_Write not_in fe.caps {
			msg := fmt.aprintf("framed input format %q is not supported for check", from_str, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
			return
		}
		from_spec = sp
	}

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

	if !has_schema && !has_schema_file {
		ro := tape.Options{budget = eff_budget, dups = dups}
		if eff_budget.memory > 0 { ro.scratch = balloc }
		vdoc, berr := stury.build(raw_data, from_spec, ro, balloc)
		if berr != nil {
			if sync.atomic_load(&bguard.exceeded) != 0 {
				serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
				return
			}
			tc, tm, tl, tcol := format_tape_err_for_serve(raw_data, berr, from_spec, alloc)
			defer delete(tm, alloc)
			serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
			return
		}
		tape.destroy_document(&vdoc)
		sb := strings.builder_make(0, 96, alloc)
		defer strings.builder_destroy(&sb)
		strings.write_byte(&sb, '{')
		serve_write_id_prefix(&sb, id_raw)
		strings.write_string(&sb, `"ok":true,"valid":true,"errors":[],"cached":false}` + "\n")
		_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
		return
	}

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

	entry, cached, ec, em, el, ecol := serve_compile_or_get_schema(srv, schema_src, sfmt, draft, format_assert, dups, eff_budget, alloc)
	if ec != "" {
		defer delete(em, alloc)
		serve_write_error(w, id_raw, ec, em, el, ecol, alloc)
		return
	}
	defer serve_cache_entry_release(entry)

	sink: engine.Check_Sink
	engine.check_sink_init(&sink, balloc)
	defer engine.check_sink_destroy(&sink)

	res := stury.check_schema(raw_data, from_spec, entry.schema_prog, {
		dups         = dups,
		best_match   = true,
		skip_formats = srv.o.no_formats,
		budget       = eff_budget,
		scratch      = balloc if eff_budget.memory > 0 else {},
	}, &sink, balloc)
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

	sb := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	fmt.sbprintf(&sb, `"ok":true,"valid":%s,"errors":[`, "true" if res.valid else "false")

	truncated := false
	if !res.valid {
		entries := sink.entries[:]
		if max_errors > 0 && len(entries) > max_errors {
			entries = entries[:max_errors]
			truncated = true
		}
		me, owned_ptrs, me_ok := make_problem_entries(entries, alloc)
		if !me_ok {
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
		fmt.sbprintf(&sb, `],"truncated":true,"cached":%s}}` + "\n", "true" if cached else "false")
	} else {
		fmt.sbprintf(&sb, `],"cached":%s}}` + "\n", "true" if cached else "false")
	}
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}
