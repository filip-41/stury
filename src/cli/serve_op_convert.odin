package cli

import "base:runtime"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"

// Convert and format (`convert` | `fmt`) for `stury serve`.

@(private = "file", rodata)
SERVE_CONVERT_FIELDS := [?]Serve_Field_Bit{
	{"to",        1 << 0},
	{"indent",    1 << 1},
	{"compact",   1 << 2},
	{"sort_keys", 1 << 3},
	{"ascii",     1 << 4},
	{"tab",       1 << 5},
}

@(private, optimization_mode = "favor_size")
handle_convert :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, is_fmt: bool, alloc: runtime.Allocator) {
	it, iok := serve_obj_open(doc, tape.ROOT, w, id_raw, "failed to inspect request", alloc)
	if !iok { return }
	defer serve_obj_close(&it)

	inp := serve_input_fields_init(srv.o.dups)
	has_to, has_indent := false, false
	to_str := ""
	indent := i8(2)
	compact, sort_keys, ascii, tab := false, false, false, false
	seen: u32

	defer {
		serve_input_fields_destroy(&inp, alloc)
		delete(to_str, alloc)
	}

	for {
		k, cv, more, ok := serve_req_next_field(&it, &inp, SERVE_CONVERT_FIELDS[:], &seen, w, id_raw, allow_sheet = true)
		if !ok { return }
		if !more { break }
		switch k {
		case "to":
			s, sok := serve_field_str(doc, cv, "to", w, id_raw, alloc)
			if !sok { return }
			to_str, has_to = s, true
		case "indent":
			v, vok := decode_node_i64(doc, cv)
			if !vok || v < -1 || v > 7 {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"indent" must be an integer in -1..7`, alloc = alloc)
				return
			}
			indent, has_indent = i8(v), true
		case "compact", "sort_keys", "ascii", "tab":
			b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
			if !bok { return }
			switch k {
			case "compact":   compact = b
			case "sort_keys": sort_keys = b
			case "ascii":     ascii = b
			case "tab":       tab = b
			}
		}
	}

	eff_budget, bok := serve_resolve_budget(srv, doc, inp.has_budget, inp.budget_node, w, id_raw, alloc)
	if !bok { return }

	from_spec, _, from_ok := serve_resolve_from_spec(inp.has_from, inp.from_str, inp.has_file, inp.file_path, false, "fmt" if is_fmt else "convert", w, id_raw, alloc)
	if !from_ok { return }

	to_spec := from_spec
	to_framing := engine.Framing.Single
	to_render := Output_Render.None
	to_jcs := false
	if !has_to && !is_fmt {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "to" field for convert`, alloc = alloc)
		return
	}
	if has_to {
		to_ok: bool
		to_spec, to_framing, to_render, _, to_jcs, to_ok = serve_resolve_to_spec(to_str, w, id_raw, alloc)
		if !to_ok { return }
	}
	te, has_te := engine.entry_of_spec(to_spec)
	if !has_to && is_fmt && has_te && te.binary {
		serve_write_errorf(w, id_raw, "UNSUPPORTED_FORMAT", alloc, "binary output format %q is not supported over NDJSON", te.name)
		return
	}

	has_tab := (seen & (1 << 5)) != 0
	if compact && (has_indent || tab) {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"compact" cannot be combined with "indent" or "tab"`, alloc = alloc)
		return
	}
	if has_indent && indent < 0 {
		if has_tab && !tab {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"indent": -1 conflicts with "tab": false`, alloc = alloc)
			return
		}
		tab = true
	} else if has_indent && tab {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"tab": true conflicts with non-negative "indent"`, alloc = alloc)
		return
	}
	if to_jcs && (has_indent || tab || ascii) {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"indent", "tab", and "ascii" cannot be combined with "to": "json:jcs"`, alloc = alloc)
		return
	}
	if to_render != .None {
		if has_indent || tab || ascii {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"indent", "tab", and "ascii" cannot be combined with table/markdown output`, alloc = alloc)
			return
		}
	} else if has_te {
		if te.tabular && (has_indent || tab || compact || ascii) {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"indent", "tab", "compact", and "ascii" cannot be combined with tabular output`, alloc = alloc)
			return
		}
		if te.id == .Json && to_framing == .Lines && (tab || (has_indent && indent > 0)) {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"tab" and positive "indent" cannot be combined with ndjson output`, alloc = alloc)
			return
		}
		if te.family == .Dotenv && (tab || (has_indent && indent > 0)) {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"tab" and positive "indent" cannot be combined with dotenv output`, alloc = alloc)
			return
		}
	}

	bguard: Locked_Allocator
	balloc := locked_allocator_of(&bguard, alloc, eff_budget.memory)
	defer locked_allocator_destroy(&bguard)

	ro := tape.Options{budget = eff_budget, dups = inp.dups, seed = tape.random_seed()}
	if eff_budget.memory > 0 { ro.scratch = balloc }
	if !serve_apply_sheet_opts(&inp.sheet_opts, from_spec, nil, &ro, w, id_raw, alloc) { return }

	doc_h, dok := serve_acquire_doc(srv, doc, inp.has_data, inp.data_node, inp.has_file, inp.file_path, inp.has_from, from_spec, true, ro, eff_budget, &bguard, w, id_raw, balloc, alloc)
	if !dok { return }
	defer serve_doc_handle_release(&doc_h, balloc)

	in_doc := serve_doc_handle_doc(&doc_h)
	raw_len := len(serve_doc_handle_raw(&doc_h))

	init_cap := 0 if eff_budget.memory > 0 else max(raw_len, 64)
	rendered := make([dynamic]u8, 0, init_cap, balloc)
	defer delete(rendered)

	out_cap := fmt_output_cap_bytes(eff_budget.memory, u64(raw_len))
	cap_w := Cap_Writer{dst = dyn_bytes_writer(&rendered), limit = out_cap, armed = true}
	dst_w := cap_writer(&cap_w)

	werr: engine.Write_Error
	if to_render != .None {
		werr = write_doc_render_to(dst_w, in_doc, to_render, {sort_keys = sort_keys, compact = compact}, balloc)
	} else {
		eff_indent := u8(0) if compact else u8(max(indent, 0))
		eff_tab := tab && !compact
		if (te.family == .Toml || te.family == .Dotenv || te.family == .Ini || te.family == .Dsv) && !has_indent && !tab {
			eff_indent = 0
		}
		wopts := engine.Write_Options{
			indent    = 0 if to_jcs else eff_indent,
			tab       = false if to_jcs else eff_tab,
			sort_keys = sort_keys || to_jcs,
			ascii     = false if to_jcs else ascii,
			framing   = write_framing_of(to_spec, to_framing),
			jcs       = to_jcs,
		}
		_, werr = engine.write_to(dst_w, in_doc, to_spec, wopts, balloc)
	}
	if werr != nil || cap_w.exceeded || locked_allocator_exceeded(&bguard) {
		if cap_w.exceeded {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "output exceeds amplification limit", alloc = alloc)
		} else if locked_allocator_exceeded(&bguard) {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		} else {
			wm := write_error_string_ctx(werr, in_doc, to_spec, alloc)
			defer delete(wm, alloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", wm, alloc = alloc)
		}
		return
	}

	sb := serve_ok_begin(id_raw, 32 + len(rendered), alloc)
	strings.write_string(&sb, `"output":`)
	write_json_escaped_string(&sb, string(rendered[:]))
	serve_ok_finish(w, &sb)
}
