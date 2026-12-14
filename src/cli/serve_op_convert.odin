package cli

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:stury"

// Convert and format (`convert` | `fmt`) for `stury serve`.

@(private)
handle_convert :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, is_fmt: bool, alloc: runtime.Allocator, req_cancel: ^u32 = nil, req_timed_out: ^u32 = nil) {
	if req_timed_out != nil && sync.atomic_load(req_timed_out) != 0 {
		serve_write_error(w, id_raw, "TIMEOUT", "convert execution deadline exceeded", alloc = alloc)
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

	has_data, has_file, has_from, has_to, has_indent, has_budget := false, false, false, false, false, false
	data_node, budget_node := tape.NO_NODE, tape.NO_NODE
	file_path, from_str, to_str := "", "", ""
	indent := i8(2)
	compact, sort_keys, ascii, tab := false, false, false, false
	dups := srv.o.dups
	seen: u32

	defer {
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
		case "id":        bit = 1 << 0
		case "op":        bit = 1 << 1
		case "data":      bit = 1 << 2
		case "file":      bit = 1 << 3
		case "from":      bit = 1 << 4
		case "to":        bit = 1 << 5
		case "indent":    bit = 1 << 6
		case "compact":   bit = 1 << 7
		case "sort_keys": bit = 1 << 8
		case "ascii":     bit = 1 << 9
		case "tab":       bit = 1 << 10
		case "dups":      bit = 1 << 11
		case "budget":    bit = 1 << 12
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
		case "indent":
			v, vok := decode_node_i64(doc, cv)
			if !vok || v < -1 || v > 7 {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"indent" must be an integer in -1..7`, alloc = alloc)
				return
			}
			indent, has_indent = i8(v), true
		case "compact":
			b, bok := decode_node_bool(doc, cv)
			if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"compact" must be a boolean`, alloc = alloc); return }
			compact = b
		case "sort_keys":
			b, bok := decode_node_bool(doc, cv)
			if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"sort_keys" must be a boolean`, alloc = alloc); return }
			sort_keys = b
		case "ascii":
			b, bok := decode_node_bool(doc, cv)
			if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"ascii" must be a boolean`, alloc = alloc); return }
			ascii = b
		case "tab":
			b, bok := decode_node_bool(doc, cv)
			if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"tab" must be a boolean`, alloc = alloc); return }
			tab = b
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
		case "budget":
			has_budget, budget_node = true, cv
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
			op_name := "fmt" if is_fmt else "convert"
			msg := fmt.aprintf("framed input format %q is not supported for %s", from_str, op_name, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
			return
		}
		from_spec = sp
	}

	to_spec := from_spec if is_fmt else engine.spec_of_id(.Json)
	to_framing := engine.Framing.Single
	to_render := Output_Render.None
	if !has_to && !is_fmt {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "to" field for convert`, alloc = alloc)
		return
	}
	if has_to {
		if rk, is_r := parse_output_render(to_str); is_r {
			to_spec, to_framing, to_render = nil, .Single, rk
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
		}
	} else if is_fmt {
		if te, tok := engine.entry_of_spec(to_spec); tok && te.binary {
			msg := fmt.aprintf("binary output format %q is not supported over NDJSON", te.name, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
			return
		}
	}

	has_tab := (seen & (1 << 10)) != 0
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
	if to_render != .None {
		if has_indent || tab || ascii {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"indent", "tab", and "ascii" cannot be combined with table/markdown output`, alloc = alloc)
			return
		}
	} else if te, tok := engine.entry_of_spec(to_spec); tok {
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

	raw_data, dec_code, dec_msg := resolve_input_data(srv, doc, has_data, data_node, has_file, file_path, has_from, from_spec, true, eff_budget, balloc, alloc)
	if dec_code != "" {
		defer delete(dec_msg, alloc)
		serve_write_error(w, id_raw, dec_code, dec_msg, alloc = alloc)
		return
	}
	defer delete(raw_data, balloc)

	ro := tape.Options{budget = eff_budget, dups = dups}
	if eff_budget.memory > 0 { ro.scratch = balloc }
	in_doc, berr := stury.build(raw_data, from_spec, ro, balloc)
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
	defer tape.destroy_document(&in_doc)

	init_cap := 0 if eff_budget.memory > 0 else max(len(raw_data), 64)
	rendered := make([dynamic]u8, 0, init_cap, balloc)
	defer delete(rendered)

	out_cap := fmt_output_cap_bytes(eff_budget.memory, u64(len(raw_data)))
	cap_w := Cap_Writer{dst = dyn_bytes_writer(&rendered), limit = out_cap, armed = true}
	dst_w := cap_writer(&cap_w)

	werr: engine.Write_Error
	if to_render != .None {
		werr = write_doc_render_to(dst_w, &in_doc, to_render, {sort_keys = sort_keys, compact = compact}, balloc)
	} else {
		eff_indent := u8(0) if compact else u8(max(indent, 0))
		eff_tab := tab && !compact
		te, _ := engine.entry_of_spec(to_spec)
		if (te.family == .Toml || te.family == .Dotenv || te.family == .Ini || te.family == .Dsv) && !has_indent && !tab {
			eff_indent = 0
		}
		wopts := engine.Write_Options{
			indent    = eff_indent,
			tab       = eff_tab,
			sort_keys = sort_keys,
			ascii     = ascii,
			framing   = write_framing_of(to_framing),
		}
		_, werr = engine.write_to(dst_w, &in_doc, to_spec, wopts, balloc)
	}
	if werr != nil || cap_w.exceeded || sync.atomic_load(&bguard.exceeded) != 0 {
		if cap_w.exceeded {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "output exceeds amplification limit", alloc = alloc)
		} else if sync.atomic_load(&bguard.exceeded) != 0 {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		} else {
			wm := write_error_string_ctx(werr, &in_doc, to_spec, alloc)
			defer delete(wm, alloc)
			serve_write_error(w, id_raw, "RUNTIME_ERROR", wm, alloc = alloc)
		}
		return
	}

	sb := strings.builder_make(0, 96 + len(rendered), alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":true,"output":`)
	write_json_escaped_string(&sb, string(rendered[:]))
	strings.write_string(&sb, "}\n")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}
