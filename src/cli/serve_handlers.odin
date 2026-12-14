package cli

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:lib/core/tape"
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
	och, _, ocerr := tape.children(r, opts_node, alloc, .Group)
	if ocerr != nil {
		return strings.clone(`invalid "opts" object`, alloc)
	}
	defer tape.destroy_children(&och)
	ock, _, op := tape.next_child(r, &och, .Group)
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
	ch, _, cerr := tape.children(r, tape.ROOT, alloc, .Group)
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
		ck, cv, p := tape.next_child(r, &ch, .Group)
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
			och, _, ocerr := tape.children(r, opts_node, alloc, .Group)
			if ocerr != nil {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid "opts" object`, alloc = alloc)
				return
			}
			defer tape.destroy_children(&och)
			oseen: u32
			for {
				ock, ocv, op := tape.next_child(r, &och, .Group)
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
				vch, _, vcerr := tape.children(r, ocv, alloc, .Group)
				if vcerr != nil {
					serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "opts.vars"`, alloc = alloc)
					return
				}
				defer tape.destroy_children(&vch)
				for {
					_, vnode, vp := tape.next_child(r, &vch, .Group)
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

	case "jsonpath":
		src, sok := decode_node_str(doc, source_node, alloc)
		if !sok {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"source" must be a string for kind "jsonpath"`, alloc = alloc)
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
		entry, cached, ec, em, el, ecol = serve_compile_or_get_jsonpath(srv, src, alloc)

	case "sql":
		src, sok := decode_node_str(doc, source_node, alloc)
		if !sok {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"source" must be a string for kind "sql"`, alloc = alloc)
			return
		}
		defer delete(src, alloc)
		null_missing := false
		svars := make([dynamic]string, alloc)
		defer {
			for v in svars { delete(v, alloc) }
			delete(svars)
		}
		if has_opts {
			och, _, ocerr := tape.children(r, opts_node, alloc, .Group)
			if ocerr != nil {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid "opts" object`, alloc = alloc)
				return
			}
			defer tape.destroy_children(&och)
			oseen: u32
			for {
				ock, ocv, op := tape.next_child(r, &och, .Group)
				if op != .Found { break }
				ok_name, ok_ok := decode_node_str(doc, ock, alloc)
				if !ok_ok { serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid key in "opts"`, alloc = alloc); return }
				defer delete(ok_name, alloc)
				obit: u32
				switch ok_name {
				case "vars":                 obit = 1 << 0
				case "null_missing_columns": obit = 1 << 1
				case:
					msg := fmt.aprintf(`unknown compile option %q for sql`, ok_name, allocator = alloc)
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
				if ok_name == "null_missing_columns" {
					b, bok := serve_field_bool(doc, ocv, "opts.null_missing_columns", w, id_raw, alloc)
					if !bok { return }
					null_missing = b
				} else {
					if doc.nodes[ocv].kind != .Array {
						serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.vars" must be an array of strings`, alloc = alloc)
						return
					}
					vch, _, vcerr := tape.children(r, ocv, alloc, .Group)
					if vcerr != nil {
						serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "opts.vars"`, alloc = alloc)
						return
					}
					defer tape.destroy_children(&vch)
					for {
						_, vnode, vp := tape.next_child(r, &vch, .Group)
						if vp != .Found { break }
						vn, vnok := decode_node_str(doc, vnode, alloc)
						if !vnok || !is_jq_ident(vn) {
							delete(vn, alloc)
							serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.vars" entries must be valid variable names`, alloc = alloc)
							return
						}
						if !slice.contains(svars[:], vn) {
							append(&svars, vn)
						} else {
							delete(vn, alloc)
						}
					}
				}
			}
			slice.sort(svars[:])
		}
		entry, cached, ec, em, el, ecol = serve_compile_or_get_sql(srv, src, alloc, null_missing_columns = null_missing, var_names = svars[:])

	case "schema":
		sfmt := Serve_Schema_Fmt.Json
		draft := srv.o.schema_draft
		format_assert := srv.o.format_assert
		dups := srv.o.dups
		if has_opts {
			och, _, ocerr := tape.children(r, opts_node, alloc, .Group)
			if ocerr != nil {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid "opts" object`, alloc = alloc)
				return
			}
			defer tape.destroy_children(&och)
			oseen: u32
			for {
				ock, ocv, op := tape.next_child(r, &och, .Group)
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
			if (sfmt == .Ddl || sfmt == .Xsd || sfmt == .Dtd) && (oseen & ((1 << 1) | (1 << 3))) != 0 {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.draft" and "opts.dups" only apply to JSON/YAML schemas`, alloc = alloc)
				return
			}
			if sfmt == .Dtd && (oseen & (1 << 2)) != 0 {
				serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.format_assert" does not apply to DTD schemas`, alloc = alloc)
				return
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

// ---- Query execution

@(private)
Serve_Query_Emit :: struct {
	w:             ^Serve_Writer,
	id_raw:        string,
	stream:        bool,
	to_is_json:    bool,
	to_spec:       engine.Spec,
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
	// Query-output amplification cap for this request (see `query_output_limit_for`):
	// `output_bytes` counts logical output bytes only (JSON values / rendered output),
	// never NDJSON envelope overhead, and never both compact and rendered forms.
	output_limit:     u64,
	output_from_mem:  bool,
	output_exceeded:  bool,
	output_bytes:     u64,
}

// Counts `n` logical output bytes against the request cap; on exceed flags the
// request and returns false so the caller stops emission without sending more.
@(private)
serve_output_note :: proc(em: ^Serve_Query_Emit, n: u64) -> bool {
	if em.output_limit == 0 || n == 0 {
		return true
	}
	room := em.output_limit - min(em.output_bytes, em.output_limit)
	if n > room {
		em.output_exceeded = true
		return false
	}
	em.output_bytes += n
	return true
}

@(private)
write_framing_of :: proc "contextless" (fr: engine.Framing) -> engine.Write_Record_Framing {
	if fr == .Seq { return .Seq }
	if fr == .Lines { return .Lines }
	return .None
}

@(private)
serve_query_emit_cb :: proc(ctx: rawptr, json_bytes: []u8) -> bool {
	em := (^Serve_Query_Emit)(ctx)
	if em.write_failed || em.oom || em.output_exceeded || em.fmt_err_msg != "" {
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
			te, _ := engine.entry_of_spec(em.to_spec)
			no_indent := em.to_framing == .Lines || te.family == .Toml || te.family == .Dotenv || te.family == .Ini || te.family == .Dsv
			eff_indent := u8(0) if no_indent else u8(2)
			wopts := engine.Write_Options{indent = eff_indent, framing = write_framing_of(em.to_framing)}
			rem_limit := em.output_limit - min(em.output_bytes, em.output_limit) if em.output_limit > 0 else u64(0)
			out_buf := make([dynamic]u8, 0, 256 if em.budget.memory == 0 else 0, em.balloc)
			defer delete(out_buf)
			cap_w := Cap_Writer{dst = dyn_bytes_writer(&out_buf), limit = rem_limit, armed = em.output_limit > 0}
			_, werr := engine.write_to(cap_writer(&cap_w), &doc, em.to_spec, wopts, em.balloc)
			if cap_w.exceeded {
				em.output_exceeded = true
				return false
			}
			if werr != nil {
				if em.bguard != nil && sync.atomic_load(&em.bguard.exceeded) != 0 {
					em.oom = true
				} else if _, is_a := werr.(runtime.Allocator_Error); is_a {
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

@(private)
serve_jp_emit_cb :: proc(ctx: rawptr, json_bytes: []u8, _: string) -> bool {
	return serve_query_emit_cb(ctx, json_bytes)
}

@(private)
serve_jq_worker_setup :: proc(_: rawptr, w: ^stury.Query_Worker) -> bool {
	w.embed_host = {
		data       = w,
		now        = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
		random     = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
		parse_json = engine.parse_json_hook,
		decode     = engine.decode_hook,
		encode     = engine.encode_hook,
	}
	w.hooks = {
		data       = w,
		markup     = engine.markup_hook,
		parse_json = w.embed_host.parse_json,
		now        = w.embed_host.now,
		random     = w.embed_host.random,
		embed_host = &w.embed_host,
	}
	return true
}
