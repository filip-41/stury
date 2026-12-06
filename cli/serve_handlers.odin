package cli

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"
import "stury:stury"

// Request operation handlers (`ping`, `stats`, `compile`, `query`, `check`, `convert`/`fmt`) for `stury serve`.

@(private)
handle_ping :: proc(w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	sb := strings.builder_make(0, 96, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":true,"version":`)
	write_json_escaped_string(&sb, VERSION)
	strings.write_string(&sb, "}\n")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}

@(private)
handle_stats :: proc(srv: ^Serve_State, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	entries, max_e: int
	hits, misses, evictions: u64
	{
		sync.mutex_guard(&srv.cache.lock)
		entries = srv.cache.count
		max_e = srv.cache.max_entries
		hits = srv.cache.hits
		misses = srv.cache.misses
		evictions = srv.cache.evictions
	}
	reqs := sync.atomic_load(&srv.total_requests)
	conns := sync.atomic_load(&srv.active_conns)

	sb := strings.builder_make(0, 192, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	fmt.sbprintf(
		&sb,
		`"ok":true,"cache":{{"entries":%d,"max":%d,"hits":%d,"misses":%d,"evictions":%d}},"requests":%d,"active_conns":%d}}` + "\n",
		entries, max_e, hits, misses, evictions, reqs, conns,
	)
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}

@(private = "file")
reject_non_empty_opts :: proc(doc: ^tape.Document, opts_node: tape.Node_Index, kind_label: string, alloc: runtime.Allocator) -> string {
	r := tape.Reader{doc = doc}
	och, _, ocerr := tape.children(r, opts_node, alloc, .All)
	if ocerr != nil {
		return strings.clone(`invalid "opts" object`, alloc)
	}
	defer tape.destroy_children(&och)
	ock, _, op := tape.next_child(r, &och, .All)
	if op != .Found {
		return ""
	}
	ok_name, _ := decode_node_str(doc, ock, alloc)
	defer delete(ok_name, alloc)
	return fmt.aprintf(`unknown compile option %q for %s`, ok_name, kind_label, allocator = alloc)
}

@(private)
handle_compile :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .All)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	kind_str := ""
	has_kind, has_source, has_opts := false, false, false
	source_node, opts_node := tape.NO_NODE, tape.NO_NODE
	seen: u32
	defer delete(kind_str, alloc)

	for {
		ck, cv, p := tape.next_child(r, &ch, .All)
		if p != .Found { break }
		k, kok := decode_node_str(doc, ck, alloc)
		if !kok {
			serve_write_error(w, id_raw, "INVALID_REQUEST", "invalid request key", alloc = alloc)
			return
		}
		defer delete(k, alloc)
		bit: u32
		switch k {
		case "id":     bit = 1 << 0
		case "op":     bit = 1 << 1
		case "kind":   bit = 1 << 2
		case "source": bit = 1 << 3
		case "opts":   bit = 1 << 4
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
		case "kind":
			s, sok := decode_node_str(doc, cv, alloc)
			if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"kind" must be a string`, alloc = alloc); return }
			kind_str, has_kind = s, true
		case "source":
			has_source, source_node = true, cv
		case "opts":
			if doc.nodes[cv].kind != .Object {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts" must be a JSON object`, alloc = alloc)
				return
			}
			has_opts, opts_node = true, cv
		}
	}

	if !has_kind {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "kind" field`, alloc = alloc)
		return
	}
	if !has_source {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "source" field`, alloc = alloc)
		return
	}

	entry: ^Serve_Cache_Entry
	cached: bool
	ec, em: string
	el, ecol: u64
	defer if em != "" { delete(em, alloc) }

	switch kind_str {
	case "jq":
		src, sok := decode_node_str(doc, source_node, alloc)
		if !sok {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"source" must be a string for kind "jq"`, alloc = alloc)
			return
		}
		defer delete(src, alloc)
		vars := make([dynamic]string, alloc)
		defer {
			for v in vars { delete(v, alloc) }
			delete(vars)
		}
		if has_opts {
			och, _, ocerr := tape.children(r, opts_node, alloc, .All)
			if ocerr != nil {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid "opts" object`, alloc = alloc)
				return
			}
			defer tape.destroy_children(&och)
			oseen: u32
			for {
				ock, ocv, op := tape.next_child(r, &och, .All)
				if op != .Found { break }
				ok_name, ok_ok := decode_node_str(doc, ock, alloc)
				if !ok_ok { serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid key in "opts"`, alloc = alloc); return }
				defer delete(ok_name, alloc)
				if ok_name != "vars" {
					msg := fmt.aprintf(`unknown compile option %q for jq`, ok_name, allocator = alloc)
					defer delete(msg, alloc)
					serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
					return
				}
				if (oseen & 1) != 0 {
					serve_write_error(w, id_raw, "INVALID_REQUEST", `duplicate option "vars"`, alloc = alloc)
					return
				}
				oseen |= 1
				if doc.nodes[ocv].kind != .Array {
					serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.vars" must be an array of strings`, alloc = alloc)
					return
				}
				vch, _, vcerr := tape.children(r, ocv, alloc, .All)
				if vcerr != nil {
					serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "opts.vars"`, alloc = alloc)
					return
				}
				defer tape.destroy_children(&vch)
				for {
					_, vnode, vp := tape.next_child(r, &vch, .All)
					if vp != .Found { break }
					vn, vnok := decode_node_str(doc, vnode, alloc)
					if !vnok || !is_jq_ident(vn) {
						delete(vn, alloc)
						serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.vars" entries must be valid jq variable names`, alloc = alloc)
						return
					}
					if !slice.contains(vars[:], vn) {
						append(&vars, vn)
					} else {
						delete(vn, alloc)
					}
				}
			}
			slice.sort(vars[:])
		}
		entry, cached, ec, em, el, ecol = serve_compile_or_get_jq(srv, src, vars[:], alloc)

	case "jsonpath", "sql":
		src, sok := decode_node_str(doc, source_node, alloc)
		if !sok {
			msg := fmt.aprintf(`"source" must be a string for kind %q`, kind_str, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return
		}
		defer delete(src, alloc)
		if has_opts {
			if oerr := reject_non_empty_opts(doc, opts_node, kind_str, alloc); oerr != "" {
				defer delete(oerr, alloc)
				serve_write_error(w, id_raw, "INVALID_REQUEST", oerr, alloc = alloc)
				return
			}
		}
		if kind_str == "jsonpath" {
			entry, cached, ec, em, el, ecol = serve_compile_or_get_jsonpath(srv, src, alloc)
		} else {
			entry, cached, ec, em, el, ecol = serve_compile_or_get_sql(srv, src, alloc)
		}

	case "schema":
		sfmt := Serve_Schema_Fmt.Json
		draft := srv.o.schema_draft
		format_assert := srv.o.format_assert
		dups := srv.o.dups
		if has_opts {
			och, _, ocerr := tape.children(r, opts_node, alloc, .All)
			if ocerr != nil {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid "opts" object`, alloc = alloc)
				return
			}
			defer tape.destroy_children(&och)
			oseen: u32
			for {
				ock, ocv, op := tape.next_child(r, &och, .All)
				if op != .Found { break }
				ok_name, ok_ok := decode_node_str(doc, ock, alloc)
				if !ok_ok { serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid key in "opts"`, alloc = alloc); return }
				defer delete(ok_name, alloc)
				obit: u32
				switch ok_name {
				case "schema_format": obit = 1 << 0
				case "draft":         obit = 1 << 1
				case "format_assert": obit = 1 << 2
				case "dups":          obit = 1 << 3
				case:
					msg := fmt.aprintf(`unknown compile option %q for schema`, ok_name, allocator = alloc)
					defer delete(msg, alloc)
					serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
					return
				}
				if (oseen & obit) != 0 {
					msg := fmt.aprintf(`duplicate compile option %q`, ok_name, allocator = alloc)
					defer delete(msg, alloc)
					serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
					return
				}
				oseen |= obit
				switch ok_name {
				case "schema_format":
					s, sok := decode_node_str(doc, ocv, alloc)
					if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.schema_format" must be a string`, alloc = alloc); return }
					defer delete(s, alloc)
					sf, sfok := parse_schema_fmt(s)
					if !sfok {
						msg := fmt.aprintf(`unsupported schema_format %q`, s, allocator = alloc)
						defer delete(msg, alloc)
						serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
						return
					}
					sfmt = sf
				case "draft":
					s, sok := decode_node_str(doc, ocv, alloc)
					if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.draft" must be a string`, alloc = alloc); return }
					defer delete(s, alloc)
					dv, dok := parse_draft_str(s)
					if !dok {
						msg := fmt.aprintf(`invalid schema draft %q`, s, allocator = alloc)
						defer delete(msg, alloc)
						serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
						return
					}
					draft = dv
				case "format_assert":
					b, bok := decode_node_bool(doc, ocv)
					if !bok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.format_assert" must be a boolean`, alloc = alloc); return }
					format_assert = b
				case "dups":
					s, sok := decode_node_str(doc, ocv, alloc)
					if !sok { serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.dups" must be a string`, alloc = alloc); return }
					defer delete(s, alloc)
					dv, dok := parse_dups_str(s)
					if !dok {
						msg := fmt.aprintf(`invalid dups policy %q`, s, allocator = alloc)
						defer delete(msg, alloc)
						serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
						return
					}
					dups = dv
				}
			}
		}

		src_str, sec, sem := extract_schema_source_str(doc, source_node, sfmt, "source", alloc)
		if sec != "" {
			defer delete(sem, alloc)
			serve_write_error(w, id_raw, sec, sem, alloc = alloc)
			return
		}
		defer delete(src_str, alloc)

		entry, cached, ec, em, el, ecol = serve_compile_or_get_schema(srv, src_str, sfmt, draft, format_assert, dups, srv.o.budget, alloc)

	case:
		msg := fmt.aprintf(`invalid compile kind %q (expected jq, jsonpath, sql, or schema)`, kind_str, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
		return
	}

	if ec != "" {
		serve_write_error(w, id_raw, ec, em, el, ecol, alloc)
		return
	}
	defer serve_cache_entry_release(entry)

	sb := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_byte(&sb, '{')
	serve_write_id_prefix(&sb, id_raw)
	strings.write_string(&sb, `"ok":true,"key":"`)
	strings.write_string(&sb, string(entry.key_hex[:]))
	fmt.sbprintf(&sb, `","cached":%s}}` + "\n", "true" if cached else "false")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}

// ---- Query Execution ----

@(private = "file")
Serve_Query_Emit :: struct {
	w:             ^Serve_Writer,
	id_raw:        string,
	stream:        bool,
	to_is_json:    bool,
	to_spec:       engine.Spec,
	to_render:     Output_Render,
	to_framing:    engine.Framing,
	budget:        tape.Budget,
	balloc:        runtime.Allocator,
	bguard:        ^Locked_Allocator,
	count:         u64,
	items_buf:     [dynamic]u8,
	item_sb:       strings.Builder,
	write_failed:  bool,
	oom:           bool,
	fmt_err_msg:   string,
	alloc:         runtime.Allocator,
}

@(private = "file")
write_framing_of :: proc "contextless" (fr: engine.Framing) -> engine.Write_Record_Framing {
	if fr == .Seq { return .Seq }
	if fr == .Lines { return .Lines }
	return .None
}

@(private = "file")
serve_query_emit_cb :: proc(ctx: rawptr, json_bytes: []u8) -> bool {
	em := (^Serve_Query_Emit)(ctx)
	if em.write_failed || em.oom || em.fmt_err_msg != "" {
		return false
	}
	if em.stream {
		strings.builder_reset(&em.item_sb)
		strings.write_byte(&em.item_sb, '{')
		serve_write_id_prefix(&em.item_sb, em.id_raw)
		if em.to_is_json {
			strings.write_string(&em.item_sb, `"event":"item","value":`)
			strings.write_bytes(&em.item_sb, json_bytes)
		} else {
			doc, berr := engine.build(json_bytes, engine.spec_of_id(.Json), {budget = em.budget}, em.balloc)
			if berr != nil {
				if (em.bguard != nil && sync.atomic_load(&em.bguard.exceeded) != 0) || is_tape_exceeded(berr) {
					em.oom = true
				} else if _, is_a := berr.(runtime.Allocator_Error); is_a {
					em.oom = true
				} else {
					em.fmt_err_msg = strings.clone("failed to decode emitted value for output format", em.alloc)
				}
				return false
			}
			defer tape.destroy_document(&doc)
			wopts := engine.Write_Options{indent = 2, framing = write_framing_of(em.to_framing)}
			out, _, werr := engine.write(&doc, em.to_spec, wopts, em.balloc)
			if werr != nil {
				delete(out, em.balloc)
				if em.bguard != nil && sync.atomic_load(&em.bguard.exceeded) != 0 {
					em.oom = true
				} else if _, is_a := werr.(runtime.Allocator_Error); is_a {
					em.oom = true
				} else {
					em.fmt_err_msg = write_error_string_ctx(werr, &doc, em.to_spec, em.alloc)
				}
				return false
			}
			defer delete(out, em.balloc)
			strings.write_string(&em.item_sb, `"event":"item","output":`)
			write_json_escaped_string(&em.item_sb, string(out))
		}
		strings.write_string(&em.item_sb, "}\n")
		if !serve_writer_send(em.w, transmute([]u8)strings.to_string(em.item_sb)) {
			em.write_failed = true
			return false
		}
		em.count += 1
		return true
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

@(private = "file")
serve_jp_emit_cb :: proc(ctx: rawptr, json_bytes: []u8, _: string) -> bool {
	return serve_query_emit_cb(ctx, json_bytes)
}

@(private = "file")
serve_jq_worker_setup :: proc(_: rawptr, w: ^stury.Query_Worker) -> bool {
	w.hooks = {
		data       = w,
		markup     = engine.markup_hook,
		parse_json = engine.parse_json_hook,
		now        = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
		random     = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
	}
	return true
}

@(private)
handle_query :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .All)
	if cerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", "failed to inspect request", alloc = alloc)
		return
	}
	defer tape.destroy_children(&ch)

	lang_str, filter_str, file_path, from_str, to_str := "", "", "", "", ""
	has_lang, has_filter, has_data, has_file, has_from, has_to, has_vars, has_budget := false, false, false, false, false, false, false, false
	stream := false
	dups := srv.o.dups
	data_node, vars_node, budget_node := tape.NO_NODE, tape.NO_NODE, tape.NO_NODE
	seen: u32

	defer {
		delete(lang_str, alloc)
		delete(filter_str, alloc)
		delete(file_path, alloc)
		delete(from_str, alloc)
		delete(to_str, alloc)
	}

	for {
		ck, cv, p := tape.next_child(r, &ch, .All)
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
			dups = dv
		}
	}

	if !has_lang {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "lang" field`, alloc = alloc)
		return
	}
	if lang_str != "jq" && lang_str != "jsonpath" && lang_str != "sql" {
		msg := fmt.aprintf(`invalid query lang %q (expected jq, jsonpath, or sql)`, lang_str, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
		return
	}
	if !has_filter {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `missing required "filter" field`, alloc = alloc)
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
		vch, _, vcerr := tape.children(r, vars_node, alloc, .All)
		if vcerr != nil {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "vars"`, alloc = alloc)
			return
		}
		defer tape.destroy_children(&vch)
		for {
			vck, vcv, vp := tape.next_child(r, &vch, .All)
			if vp != .Found { break }
			if lang_str != "jq" {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"vars" is only supported for lang "jq"`, alloc = alloc)
				return
			}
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

	switch lang_str {
	case "jq":
		entry, cached, ec, em, el, ecol = serve_compile_or_get_jq(srv, filter_str, sorted_var_names, alloc)
	case "jsonpath":
		entry, cached, ec, em, el, ecol = serve_compile_or_get_jsonpath(srv, filter_str, alloc)
	case "sql":
		entry, cached, ec, em, el, ecol = serve_compile_or_get_sql(srv, filter_str, alloc)
	}
	if ec != "" {
		serve_write_error(w, id_raw, ec, em, el, ecol, alloc)
		return
	}
	defer serve_cache_entry_release(entry)

	if lang_str == "sql" {
		is_framed := from_framing == .Lines || from_framing == .Seq || from_framing == .Elements || from_framing == .Members
		plan := stury.sql_plan_for_framing(entry.sql_prog, is_framed)
		if plan_has_uri_aux(&entry.sql_prog.doc_plan) || plan_has_uri_aux(plan) {
			serve_write_error(w, id_raw, "FORBIDDEN_IO", "SQL file URI sources are not supported in stury serve", alloc = alloc)
			return
		}
	}

	if sync.atomic_load(&bguard.exceeded) != 0 {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}

	em_state := Serve_Query_Emit{
		w          = w,
		id_raw     = id_raw,
		stream     = stream,
		to_is_json = to_is_json,
		to_spec    = to_spec,
		to_render  = to_render,
		to_framing = to_framing,
		budget     = eff_budget,
		balloc     = balloc,
		bguard     = &bguard,
		item_sb    = strings.builder_make(0, 256 if stream else 0, alloc),
		alloc      = alloc,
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
	read_err: tape.Error
	err_text := ""
	err_text_owned := false
	defer if err_text_owned && err_text != "" { delete(err_text, alloc) }

	switch lang_str {
	case "jq":
		svars: []stury.Session_Var
		if len(var_names) > 0 {
			svars = make([]stury.Session_Var, len(var_names), alloc)
		}
		defer {
			for &sv in svars {
				if sv.has_doc { tape.destroy_document(&sv.doc) }
			}
			delete(svars, alloc)
		}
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
		jres := stury.jq_run(entry.jq_prog, raw_data, from_spec, serve_query_emit_cb, &em_state, {
			read            = read_opts,
			budget          = eff_budget,
			framing         = from_framing,
			cancel          = &srv.cancel,
			budget_exceeded = &bguard.exceeded if eff_budget.memory > 0 else nil,
			vars            = svars,
			build_config    = BUILD_CONFIG,
			hooks           = {worker_setup = serve_jq_worker_setup},
		}, balloc)
		defer stury.jq_run_result_destroy(&jres)
		qerr = jres.err
		read_err = jres.read_err
		if jres.message != "" {
			err_text = strings.clone(jres.message, alloc)
			err_text_owned = true
		}

	case "jsonpath":
		jpres := stury.jsonpath_eval(entry.jp_prog, raw_data, from_spec, serve_jp_emit_cb, &em_state, {
			read    = read_opts,
			budget  = eff_budget,
			framing = from_framing,
		}, balloc)
		qerr = jpres.err
		read_err = jpres.read_err

	case "sql":
		sres := stury.sql_eval(entry.sql_prog, raw_data, from_spec, serve_query_emit_cb, &em_state, {
			read    = read_opts,
			budget  = eff_budget,
			framing = from_framing,
			cancel  = &srv.cancel,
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
	if em_state.fmt_err_msg != "" {
		serve_write_error(w, id_raw, "RUNTIME_ERROR", em_state.fmt_err_msg, alloc = alloc)
		return
	}
	if sync.atomic_load(&bguard.exceeded) != 0 || em_state.oom {
		serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
		return
	}
	if qerr != .None && !(qerr == .Stopped && sync.atomic_load(&srv.cancel) == 0 && !em_state.write_failed && !em_state.oom) {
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
	rendered := make([dynamic]u8, 0, 256, balloc)
	defer delete(rendered)
	werr: engine.Write_Error
	if to_render != .None {
		werr = write_doc_render_to(dyn_bytes_writer(&rendered), &out_doc, to_render, {node = target_node}, balloc)
	} else {
		wopts := engine.Write_Options{
			indent  = 0 if to_framing == .Lines else 2,
			node    = target_node,
			framing = write_framing_of(to_framing),
		}
		_, werr = engine.write_to(dyn_bytes_writer(&rendered), &out_doc, to_spec, wopts, balloc)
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

// ---- Schema / Syntax Validation (`check`) ----

@(private)
handle_check :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .All)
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
	max_errors := srv.o.max_errors
	seen: u32

	defer {
		delete(schema_file, alloc)
		delete(file_path, alloc)
		delete(from_str, alloc)
	}

	for {
		ck, cv, p := tape.next_child(r, &ch, .All)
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
	if has_schema_fmt && !has_schema && !has_schema_file {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"schema_format" requires "schema" or "schema_file"`, alloc = alloc)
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
		dups    = dups,
		budget  = eff_budget,
		scratch = balloc if eff_budget.memory > 0 else {},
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

	if !res.valid {
		entries := sink.entries[:]
		if max_errors > 0 && len(entries) > max_errors {
			entries = entries[:max_errors]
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

	fmt.sbprintf(&sb, `],"cached":%s}}` + "\n", "true" if cached else "false")
	_ = serve_writer_send(w, transmute([]u8)strings.to_string(sb))
}

// ---- Convert / Format (`convert` | `fmt`) ----

@(private)
handle_convert :: proc(srv: ^Serve_State, doc: ^tape.Document, w: ^Serve_Writer, id_raw: string, is_fmt: bool, alloc: runtime.Allocator) {
	r := tape.Reader{doc = doc}
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .All)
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
		ck, cv, p := tape.next_child(r, &ch, .All)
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
			if v < 0 { tab = true }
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

	rendered := make([dynamic]u8, 0, max(len(raw_data), 64), balloc)
	defer delete(rendered)

	werr: engine.Write_Error
	if to_render != .None {
		werr = write_doc_render_to(dyn_bytes_writer(&rendered), &in_doc, to_render, {sort_keys = sort_keys, compact = compact}, balloc)
	} else {
		eff_indent := u8(0) if compact else u8(max(indent, 0))
		eff_tab := tab && !compact
		te, _ := engine.entry_of_spec(to_spec)
		if te.family == .Toml && !has_indent && !tab {
			eff_indent = 0
		}
		wopts := engine.Write_Options{
			indent    = eff_indent,
			tab       = eff_tab,
			sort_keys = sort_keys,
			ascii     = ascii,
			framing   = write_framing_of(to_framing),
		}
		_, werr = engine.write_to(dyn_bytes_writer(&rendered), &in_doc, to_spec, wopts, balloc)
	}
	if werr != nil || sync.atomic_load(&bguard.exceeded) != 0 {
		if sync.atomic_load(&bguard.exceeded) != 0 {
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
