package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Request operation handlers (`ping`, `stats`, `compile`, `query`, `check`, `convert`/`fmt`) for `stury serve`.

@(private, optimization_mode = "favor_size")
handle_ping :: proc(w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	sb := serve_ok_begin(id_raw, 32, alloc)
	strings.write_string(&sb, `"version":`)
	write_json_escaped_string(&sb, VERSION)
	serve_ok_finish(w, &sb)
}

@(private, optimization_mode = "favor_size")
handle_stats :: proc(srv: ^Serve_State, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) {
	entries, max_e: int
	hits, misses, evictions: u64
	{
		sync.mutex_guard(&srv.cache.lock)
		entries = srv.cache.s3.count
		max_e = srv.cache.s3.max_entries
		hits = srv.cache.hits
		misses = srv.cache.misses
		evictions = srv.cache.evictions
	}
	doc_entries, doc_max_e: int
	doc_bytes, doc_max_b, doc_hits, doc_misses, doc_evictions: u64
	{
		sync.mutex_guard(&srv.doc_cache.lock)
		doc_entries = srv.doc_cache.s3.count
		doc_max_e = srv.doc_cache.s3.max_entries
		doc_bytes = srv.doc_cache.cur_bytes
		doc_max_b = srv.doc_cache.max_bytes
		doc_hits = srv.doc_cache.hits
		doc_misses = srv.doc_cache.misses
		doc_evictions = srv.doc_cache.evictions
	}
	reqs := sync.atomic_load(&srv.total_requests)
	conns := sync.atomic_load(&srv.active_conns)

	sb := serve_ok_begin(id_raw, 224, alloc)
	fmt.sbprintf(
		&sb,
		`"cache":{{"entries":%d,"max":%d,"hits":%d,"misses":%d,"evictions":%d}},"doc_cache":{{"entries":%d,"max":%d,"bytes":%d,"max_bytes":%d,"hits":%d,"misses":%d,"evictions":%d}},"requests":%d,"active_conns":%d`,
		entries, max_e, hits, misses, evictions,
		doc_entries, doc_max_e, doc_bytes, doc_max_b, doc_hits, doc_misses, doc_evictions,
		reqs, conns,
	)
	serve_ok_finish(w, &sb)
}

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
serve_parse_compile_vars :: proc(doc: ^tape.Document, arr_node: tape.Node_Index, dst: ^[dynamic]string, w: ^Serve_Writer, id_raw: string, alloc: runtime.Allocator) -> bool {
	if doc.nodes[arr_node].kind != .Array {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.vars" must be an array of strings`, alloc = alloc)
		return false
	}
	r := tape.Reader{doc = doc}
	vch, _, vcerr := tape.children(r, arr_node, alloc, .Group)
	if vcerr != nil {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `failed to read "opts.vars"`, alloc = alloc)
		return false
	}
	defer tape.destroy_children(&vch)
	for {
		_, vnode, vp := tape.next_child(r, &vch, .Group)
		if vp != .Found { break }
		vn, vnok := decode_node_str(doc, vnode, alloc)
		if !vnok || !is_jq_ident(vn) {
			delete(vn, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"opts.vars" entries must be valid variable names`, alloc = alloc)
			return false
		}
		if !slice.contains(dst^[:], vn) {
			append(dst, vn)
		} else {
			delete(vn, alloc)
		}
	}
	return true
}

@(private = "file", rodata)
SERVE_COMPILE_FIELDS := [?]Serve_Field_Bit{
	{"id",     1 << 0},
	{"op",     1 << 1},
	{"kind",   1 << 2},
	{"source", 1 << 3},
	{"opts",   1 << 4},
}

@(private = "file", rodata)
SERVE_COMPILE_SQL_OPTS := [?]Serve_Field_Bit{
	{"vars",                 1 << 0},
	{"null_missing_columns", 1 << 1},
}

@(private = "file", rodata)
SERVE_COMPILE_SCHEMA_OPTS := [?]Serve_Field_Bit{
	{"schema_format", 1 << 0},
	{"draft",         1 << 1},
	{"schema_draft",  1 << 1},
	{"format_assert", 1 << 2},
	{"dups",          1 << 3},
}

@(private, optimization_mode = "favor_size")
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
		if _, cok := serve_claim_field(SERVE_COMPILE_FIELDS[:], &seen, k, w, id_raw, alloc); !cok { return }
		switch k {
		case "kind":
			s, sok := serve_field_str(doc, cv, "kind", w, id_raw, alloc)
			if !sok { return }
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
				if _, cok := serve_claim_field(SERVE_COMPILE_SQL_OPTS[:1], &oseen, ok_name, w, id_raw, alloc, `unknown compile option %q for jq`, `duplicate option %q`); !cok { return }
				if !serve_parse_compile_vars(doc, ocv, &vars, w, id_raw, alloc) { return }
			}
			base_sort.ordered(vars[:])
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
				if _, cok := serve_claim_field(SERVE_COMPILE_SQL_OPTS[:], &oseen, ok_name, w, id_raw, alloc, `unknown compile option %q for sql`, `duplicate compile option %q`); !cok { return }
				if ok_name == "null_missing_columns" {
					b, bok := serve_field_bool(doc, ocv, "opts.null_missing_columns", w, id_raw, alloc)
					if !bok { return }
					null_missing = b
				} else {
					if !serve_parse_compile_vars(doc, ocv, &svars, w, id_raw, alloc) { return }
				}
			}
			base_sort.ordered(svars[:])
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
				if _, cok := serve_claim_field(SERVE_COMPILE_SCHEMA_OPTS[:], &oseen, ok_name, w, id_raw, alloc, `unknown compile option %q for schema`, `duplicate compile option %q`); !cok { return }
				switch ok_name {
				case "schema_format":
					s, sok := serve_field_str(doc, ocv, "opts.schema_format", w, id_raw, alloc)
					if !sok { return }
					defer delete(s, alloc)
					sf, sfok := parse_schema_fmt(s)
					if !sfok {
						msg := fmt.aprintf(`unsupported schema_format %q`, s, allocator = alloc)
						defer delete(msg, alloc)
						serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
						return
					}
					sfmt = sf
				case "draft", "schema_draft":
					s, sok := serve_field_str(doc, ocv, "opts.draft", w, id_raw, alloc)
					if !sok { return }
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
					b, bok := serve_field_bool(doc, ocv, "opts.format_assert", w, id_raw, alloc)
					if !bok { return }
					format_assert = b
				case "dups":
					dv, dok := serve_field_dups(doc, ocv, w, id_raw, alloc)
					if !dok { return }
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

		entry, cached, ec, em, el, ecol = serve_compile_or_get_schema(srv, src_str, sfmt, draft, format_assert, dups, srv.budget, alloc)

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

	sb := serve_ok_begin(id_raw, 64, alloc)
	fmt.sbprintf(&sb, `"key":"%s","cached":%s`, string(entry.key_hex[:]), "true" if cached else "false")
	serve_ok_finish(w, &sb)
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
@(private, optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
write_framing_of :: proc "contextless" (sp: engine.Spec, fr: engine.Framing) -> engine.Write_Record_Framing {
	if te, ok := engine.entry_of_spec(sp); !ok || te.family != .Json {
		return .None
	}
	if fr == .Seq { return .Seq }
	if fr == .Lines { return .Lines }
	return .None
}

@(private, optimization_mode = "favor_size")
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
			wopts := engine.Write_Options{indent = eff_indent, framing = write_framing_of(em.to_spec, em.to_framing)}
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

@(private, optimization_mode = "favor_size")
serve_jp_emit_cb :: proc(ctx: rawptr, json_bytes: []u8, _: string) -> bool {
	return serve_query_emit_cb(ctx, json_bytes)
}

@(private, optimization_mode = "favor_size")
serve_jq_hooks_init :: proc(embed_host: ^query.Embed_Host, hooks: ^jq.Hooks, data: rawptr) {
	embed_host^ = {
		data       = data,
		now        = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
		random     = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
		parse_json = engine.parse_json_hook,
		decode     = engine.decode_hook,
		encode     = engine.encode_hook,
	}
	hooks^ = {
		data       = data,
		markup     = engine.markup_hook,
		parse_json = embed_host.parse_json,
		now        = embed_host.now,
		random     = embed_host.random,
		embed_host = embed_host,
	}
}

@(private, optimization_mode = "favor_size")
serve_jq_worker_setup :: proc(_: rawptr, w: ^stury.Query_Worker) -> bool {
	serve_jq_hooks_init(&w.embed_host, &w.hooks, w)
	return true
}

@(private)
Serve_Sheet_Opts :: struct {
	so:             tape.Sheet_Options,
	sel_cnt:        int,
	seen:           u32,
	owned:          string,
	any_set:        bool,
	has_sheet_only: bool,
	has_no_header:  bool,
}

@(private, optimization_mode = "favor_size")
serve_sheet_opts_destroy :: proc(ss: ^Serve_Sheet_Opts, alloc: runtime.Allocator) {
	delete(ss.owned, alloc)
	ss^ = {}
}

@(private = "file", rodata)
SERVE_SHEET_FIELDS := [?]Serve_Field_Bit{
	{"sheet",              1 << 0},
	{"all_sheets",         1 << 1},
	{"header_row",         1 << 2},
	{"table",              1 << 3},
	{"range",              1 << 4},
	{"defined_name",       1 << 5},
	{"skip_hidden_sheets", 1 << 6},
	{"skip_hidden_rows",   1 << 7},
	{"skip_hidden_cols",   1 << 8},
	{"fill_merged",        1 << 9},
	{"no_header",          1 << 10},
}

// Parses optional spreadsheet request fields shared across `query`, `check`, and `convert`.
// Returns `(matched, ok)`: when `matched && !ok`, an error response was already sent.
@(private, optimization_mode = "favor_size")
serve_try_parse_sheet_field :: proc(
	ss: ^Serve_Sheet_Opts,
	doc: ^tape.Document,
	k: string,
	cv: tape.Node_Index,
	w: ^Serve_Writer,
	id_raw: string,
	alloc: runtime.Allocator,
) -> (matched: bool, ok: bool) {
	_, m, dup := serve_match_field_bit(SERVE_SHEET_FIELDS[:], &ss.seen, k)
	if !m { return false, true }
	if dup {
		msg := fmt.aprintf("duplicate field %q", k, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
		return true, false
	}
	ss.any_set = true
	if k == "no_header" {
		ss.has_no_header = true
	} else {
		ss.has_sheet_only = true
	}
	switch k {
	case "sheet", "table", "range", "defined_name":
		s, sok := serve_field_str(doc, cv, k, w, id_raw, alloc)
		if !sok { return true, false }
		if len(s) == 0 {
			delete(s, alloc)
			msg := fmt.aprintf("%q must be a non-empty string", k, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
			return true, false
		}
		if k == "range" && !engine.is_valid_a1_range(s) {
			delete(s, alloc)
			serve_write_error(w, id_raw, "INVALID_REQUEST", `invalid "range" A1 syntax`, alloc = alloc)
			return true, false
		}
		delete(ss.owned, alloc)
		ss.owned = s
		ss.so.sheet = s
		switch k {
		case "sheet":        ss.so.selector = .Sheet
		case "table":        ss.so.selector = .Table
		case "range":        ss.so.selector = .Range
		case "defined_name": ss.so.selector = .Defined_Name
		}
		ss.sel_cnt += 1
	case "all_sheets":
		b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
		if !bok { return true, false }
		ss.so.all_sheets = b
		if b { ss.sel_cnt += 1 }
	case "header_row":
		v, vok := decode_node_i64(doc, cv)
		if !vok || v < 1 || v > i64(max(u16)) {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"header_row" must be an integer in 1..65535`, alloc = alloc)
			return true, false
		}
		ss.so.header_row = u16(v)
	case "skip_hidden_sheets":
		b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
		if !bok { return true, false }
		if b { ss.so.flags += {.Skip_Hidden_Sheets} }
	case "skip_hidden_rows":
		b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
		if !bok { return true, false }
		if b { ss.so.flags += {.Skip_Hidden_Rows} }
	case "skip_hidden_cols":
		b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
		if !bok { return true, false }
		if b { ss.so.flags += {.Skip_Hidden_Cols} }
	case "fill_merged":
		b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
		if !bok { return true, false }
		if b { ss.so.flags += {.Fill_Merged} }
	case "no_header":
		b, bok := serve_field_bool(doc, cv, k, w, id_raw, alloc)
		if !bok { return true, false }
		ss.so.no_header = b
	}
	return true, true
}

@(private, optimization_mode = "favor_size")
serve_apply_sheet_opts :: proc(
	ss: ^Serve_Sheet_Opts,
	sp: engine.Spec,
	fr: ^engine.Framing,
	ro: ^tape.Options,
	w: ^Serve_Writer,
	id_raw: string,
	alloc: runtime.Allocator,
) -> bool {
	if !ss.any_set { return true }
	if ss.sel_cnt > 1 {
		serve_write_error(w, id_raw, "INVALID_REQUEST", `"sheet", "table", "range", "defined_name", and "all_sheets" are mutually exclusive`, alloc = alloc)
		return false
	}
	if fe, ok := engine.entry_of_spec(sp); ok {
		if fe.family == .Sheet {
			ro.format = ss.so
			if ss.so.all_sheets && fr != nil {
				fr^ = .Single
			}
			return true
		}
		if fe.tabular && ss.has_no_header && !ss.has_sheet_only {
			if d, is_dsv := ro.format.(tape.Dsv_Options); is_dsv {
				d.no_header = ss.so.no_header
				ro.format = d
			} else {
				ro.format = tape.Dsv_Options{no_header = ss.so.no_header}
			}
			return true
		}
		msg := fmt.aprintf("spreadsheet options apply only to XLSX/ODS input, not %s", fe.name, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
		return false
	}
	return true
}

// Resolves an optional `"from"` format string plus filename inference for `serve` ops.
// When `allow_framed` is false, rejects non-single framing unless tabular or columnar-buffered.
@(private, optimization_mode = "favor_size")
serve_resolve_from_spec :: proc(
	has_from: bool,
	from_str: string,
	has_file: bool,
	file_path: string,
	allow_framed: bool,
	op_name: string,
	w: ^Serve_Writer,
	id_raw: string,
	alloc: runtime.Allocator,
	default_spec: engine.Spec = nil,
	field_label := "input",
) -> (sp: engine.Spec, fr: engine.Framing, ok: bool) {
	sp = default_spec if default_spec != nil else engine.spec_of_id(.Json)
	fr = .Single
	if has_from {
		psp, pfr, pok := parse_format(from_str)
		if !pok {
			msg := fmt.aprintf("unsupported %s format %q", field_label, from_str, allocator = alloc)
			defer delete(msg, alloc)
			serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
			return nil, .Single, false
		}
		if !allow_framed && pfr != .Single {
			fe, _ := engine.entry_of_spec(psp)
			if !fe.tabular && .Columnar_Buffered_Write not_in fe.caps {
				msg := fmt.aprintf("framed input format %q is not supported for %s", from_str, op_name, allocator = alloc)
				defer delete(msg, alloc)
				serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
				return nil, .Single, false
			}
		}
		sp, fr = psp, pfr
	}
	sp, fr = serve_infer_from_file(has_file, file_path, has_from, sp, fr)
	return sp, fr, true
}

// Resolves a `"to"` format/renderer string for `serve` ops, refusing binary outputs over NDJSON.
@(private, optimization_mode = "favor_size")
serve_resolve_to_spec :: proc(
	to_str: string,
	w: ^Serve_Writer,
	id_raw: string,
	alloc: runtime.Allocator,
) -> (sp: engine.Spec, fr: engine.Framing, rend: Output_Render, is_json: bool, to_jcs: bool, ok: bool) {
	if strings.equal_fold(to_str, "json:jcs") {
		return engine.spec_of_id(.Json), .Single, .None, false, true, true
	}
	if rk, is_r := parse_output_render(to_str); is_r {
		return nil, .Single, rk, false, false, true
	}
	psp, pfr, pok := parse_format(to_str)
	if !pok {
		msg := fmt.aprintf("unsupported output format %q", to_str, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
		return nil, .Single, .None, false, false, false
	}
	te, _ := engine.entry_of_spec(psp)
	if te.binary {
		msg := fmt.aprintf("binary output format %q is not supported over NDJSON", to_str, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "UNSUPPORTED_FORMAT", msg, alloc = alloc)
		return nil, .Single, .None, false, false, false
	}
	return psp, pfr, .None, te.id == .Json && pfr == .Single, false, true
}

// Builds a tape document for a `serve` request and reports memory/parse errors directly to `w`.
@(private, optimization_mode = "favor_size")
serve_build_doc :: proc(
	raw: []u8,
	sp: engine.Spec,
	ro: tape.Options,
	bguard: ^Locked_Allocator,
	w: ^Serve_Writer,
	id_raw: string,
	balloc, alloc: runtime.Allocator,
) -> (doc: tape.Document, ok: bool) {
	berr: tape.Error
	doc, berr = engine.build(raw, sp, ro, balloc)
	if berr != nil {
		if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
			serve_write_error(w, id_raw, "BUDGET_EXCEEDED", "memory budget exceeded", alloc = alloc)
			return {}, false
		}
		tc, tm, tl, tcol := format_tape_err_for_serve(raw, berr, sp, alloc)
		defer delete(tm, alloc)
		serve_write_error(w, id_raw, tc, tm, tl, tcol, alloc)
		return {}, false
	}
	return doc, true
}

@(private = "file", optimization_mode = "favor_size")
serve_format_opts_key :: proc(ro: tape.Options, buf: []u8, alloc: runtime.Allocator) -> (key: string, owned: bool) {
	sb := strings.builder_from_bytes(buf)
	switch o in ro.format {
	case nil:
		return "", false
	case tape.Dsv_Options:
		fmt.sbprintf(&sb, "dsv:%d:%d:%d:%d:%d", o.delimiter, o.comment, 1 if o.no_header else 0, 1 if o.infer else 0, 1 if o.crlf else 0)
		return strings.to_string(sb), false
	case tape.Xml_Options:
		if 32 + len(o.root) <= len(buf) {
			fmt.sbprintf(&sb, "xml:%d:%d:%d:%d:%s", 1 if o.infer else 0, int(o.arrays), 1 if o.transcoded else 0, 1 if o.allow_mixed else 0, o.root)
			return strings.to_string(sb), false
		}
		return fmt.aprintf("xml:%d:%d:%d:%d:%s", 1 if o.infer else 0, int(o.arrays), 1 if o.transcoded else 0, 1 if o.allow_mixed else 0, o.root, allocator = alloc), true
	case tape.Yaml_Options:
		fmt.sbprintf(&sb, "yaml:%d:%d", int(o.dialect), 1 if o.no_merge else 0)
		return strings.to_string(sb), false
	case tape.Sheet_Options:
		if 48 + len(o.sheet) <= len(buf) {
			fmt.sbprintf(&sb, "sheet:%d:%d:%d:%x:%d:%s", o.header_row, 1 if o.no_header else 0, 1 if o.all_sheets else 0, transmute(u8)o.flags, int(o.selector), o.sheet)
			return strings.to_string(sb), false
		}
		return fmt.aprintf("sheet:%d:%d:%d:%x:%d:%s", o.header_row, 1 if o.no_header else 0, 1 if o.all_sheets else 0, transmute(u8)o.flags, int(o.selector), o.sheet, allocator = alloc), true
	}
	return "", false
}

@(private)
Serve_Doc_Handle :: struct {
	entry:    ^Serve_Doc_Entry,
	doc:      tape.Document,
	raw_data: []u8,
}

@(private, optimization_mode = "favor_size")
serve_doc_handle_doc :: proc "contextless" (h: ^Serve_Doc_Handle) -> ^tape.Document {
	return &h.entry.doc if h.entry != nil else &h.doc
}

@(private, optimization_mode = "favor_size")
serve_doc_handle_raw :: proc "contextless" (h: ^Serve_Doc_Handle) -> []u8 {
	return serve_doc_entry_raw_bytes(h.entry) if h.entry != nil else h.raw_data
}

@(private, optimization_mode = "favor_size")
serve_doc_handle_release :: proc(h: ^Serve_Doc_Handle, balloc: runtime.Allocator) {
	if h == nil { return }
	if h.entry != nil {
		serve_doc_entry_release(h.entry)
		h.entry = nil
	} else {
		tape.destroy_document(&h.doc)
		delete(h.raw_data, balloc)
		h.raw_data = nil
	}
}

// Resolves input bytes (from contained file or inline data) and returns a parsed `tape.Document`,
// hitting `srv.doc_cache` when format/options/budget match and caching safe parsed documents on miss.
@(private, optimization_mode = "favor_size")
serve_acquire_doc :: proc(
	srv: ^Serve_State,
	req_doc: ^tape.Document,
	has_data: bool,
	data_node: tape.Node_Index,
	has_file: bool,
	file_path: string,
	has_from: bool,
	from_spec: engine.Spec,
	string_is_raw_when_no_from: bool,
	ro: tape.Options,
	eff_budget: tape.Budget,
	bguard: ^Locked_Allocator,
	w: ^Serve_Writer,
	id_raw: string,
	balloc, alloc: runtime.Allocator,
	data_field := "data",
	file_field := "file",
) -> (h: Serve_Doc_Handle, ok: bool) {
	fe, has_fe := engine.entry_of_spec(from_spec)
	fopts_buf: [256]u8
	fmt_opts_key, fmt_opts_owned := serve_format_opts_key(ro, fopts_buf[:], alloc)
	defer if fmt_opts_owned { delete(fmt_opts_key, alloc) }

	can_cache := has_fe && (eff_budget == srv.budget) && (srv.doc_cache.s3.max_entries > 0) && (srv.doc_cache.max_bytes > 0)

	raw_data: []u8
	key_kind := Serve_Doc_Key_Kind.Content
	canon_path := ""
	defer if canon_path != "" { delete(canon_path, alloc) }
	mtime_ns, file_size: i64
	fid: Follow_File_Id

	if !has_data && has_file {
		tf, cp, mt, fsz, f_id, oc, om := serve_open_contained_file(srv, file_path, eff_budget, alloc)
		if oc != "" {
			defer delete(om, alloc)
			serve_write_error(w, id_raw, oc, om, alloc = alloc)
			return {}, false
		}
		canon_path = cp
		mtime_ns, file_size, fid = mt, fsz, f_id
		if can_cache && fid.valid && u64(max(file_size, 0)) <= srv.doc_cache.max_bytes {
			if hit, hok := serve_doc_cache_get_file(&srv.doc_cache, canon_path, mtime_ns, file_size, fid.dev, fid.ino, fe.id, ro.dups, fmt_opts_key); hok {
				_ = os.close(tf)
				return {entry = hit}, true
			}
			key_kind = .File
		} else {
			can_cache = false
		}
		exceeded := false
		fbytes, rok := read_open_file_heap(tf, canon_path, int(file_size), {}, balloc, eff_budget.memory, &exceeded)
		_ = os.close(tf)
		if !rok {
			ec, em := serve_contained_io_err(file_path, exceeded || sync.atomic_load(&bguard.exceeded) != 0, alloc)
			defer delete(em, alloc)
			serve_write_error(w, id_raw, ec, em, alloc = alloc)
			return {}, false
		}
		prep, pcode, pmsg := serve_prepare_file_bytes(fbytes, from_spec, eff_budget, balloc, alloc)
		if pcode != "" {
			defer delete(pmsg, alloc)
			serve_write_error(w, id_raw, pcode, pmsg, alloc = alloc)
			return {}, false
		}
		raw_data = prep
	} else {
		rdata, dcode, dmsg := resolve_input_data(srv, req_doc, has_data, data_node, has_file, file_path, has_from, from_spec, string_is_raw_when_no_from, eff_budget, balloc, alloc, data_field, file_field)
		if dcode != "" {
			defer delete(dmsg, alloc)
			serve_write_error(w, id_raw, dcode, dmsg, alloc = alloc)
			return {}, false
		}
		raw_data = rdata
		if can_cache && u64(len(raw_data)) <= srv.doc_cache.max_bytes {
			if hit, hok := serve_doc_cache_get_content(&srv.doc_cache, raw_data, fe.id, ro.dups, fmt_opts_key); hok {
				delete(raw_data, balloc)
				return {entry = hit}, true
			}
		} else {
			can_cache = false
		}
	}

	in_doc, dok := serve_build_doc(raw_data, from_spec, ro, bguard, w, id_raw, balloc, alloc)
	if !dok {
		delete(raw_data, balloc)
		return {}, false
	}

	if can_cache {
		needs_raw_extra := .Owns_Src not_in in_doc.flags && (in_doc.ext == nil || in_doc.ext.sheet.archive_mode != .Heap)
		raw_extra := raw_data if needs_raw_extra else nil
		if serve_doc_estimate_bytes(&in_doc, raw_extra) <= srv.doc_cache.max_bytes {
			if ne, ok_mk := serve_doc_make_entry(&in_doc, raw_data, key_kind, canon_path, mtime_ns, file_size, fid.dev, fid.ino, fe.id, ro.dups, fmt_opts_key, srv.doc_cache.s3.alloc); ok_mk {
				if live, ok_put := serve_doc_cache_put(&srv.doc_cache, ne); ok_put {
					tape.destroy_document(&in_doc)
					delete(raw_data, balloc)
					return {entry = live}, true
				} else {
					serve_doc_entry_release(live)
				}
			}
		}
	}

	return {doc = in_doc, raw_data = raw_data}, true
}

// ---- Shared input field parser across serve request handlers

@(private)
Serve_Input_Fields :: struct {
	has_data:    bool,
	has_file:    bool,
	has_from:    bool,
	has_budget:  bool,
	data_node:   tape.Node_Index,
	budget_node: tape.Node_Index,
	file_path:   string,
	from_str:    string,
	dups:        tape.Duplicates,
	sheet_opts:  Serve_Sheet_Opts,
	seen:        u32,
}

@(private, optimization_mode = "favor_size")
serve_input_fields_init :: proc "contextless" (default_dups: tape.Duplicates) -> Serve_Input_Fields {
	return {
		data_node   = tape.NO_NODE,
		budget_node = tape.NO_NODE,
		dups        = default_dups,
	}
}

@(private, optimization_mode = "favor_size")
serve_input_fields_destroy :: proc(inp: ^Serve_Input_Fields, alloc: runtime.Allocator) {
	delete(inp.file_path, alloc)
	delete(inp.from_str, alloc)
	serve_sheet_opts_destroy(&inp.sheet_opts, alloc)
}

@(private = "file", rodata)
SERVE_COMMON_FIELDS := [?]Serve_Field_Bit{
	{"id",     1 << 0},
	{"op",     1 << 1},
	{"from",   1 << 2},
	{"dups",   1 << 3},
	{"budget", 1 << 4},
	{"data",   1 << 5},
	{"file",   1 << 6},
}

// Parses common request fields (`id`, `op`, `from`, `dups`, `budget`, plus `data`/`file` when `allow_data_file`,
// and spreadsheet fields when `allow_sheet`). Returns `(matched, ok)`.
@(private, optimization_mode = "favor_size")
serve_try_parse_common_field :: proc(
	inp: ^Serve_Input_Fields,
	doc: ^tape.Document,
	k: string,
	cv: tape.Node_Index,
	w: ^Serve_Writer,
	id_raw: string,
	alloc: runtime.Allocator,
	allow_sheet := false,
	allow_data_file := true,
	forbid_dups_all := false,
) -> (matched: bool, ok: bool) {
	tbl := SERVE_COMMON_FIELDS[:] if allow_data_file else SERVE_COMMON_FIELDS[:5]
	_, m, dup := serve_match_field_bit(tbl, &inp.seen, k)
	if !m {
		if allow_sheet {
			return serve_try_parse_sheet_field(&inp.sheet_opts, doc, k, cv, w, id_raw, alloc)
		}
		return false, true
	}
	if dup {
		msg := fmt.aprintf("duplicate field %q", k, allocator = alloc)
		defer delete(msg, alloc)
		serve_write_error(w, id_raw, "INVALID_REQUEST", msg, alloc = alloc)
		return true, false
	}
	switch k {
	case "data":
		inp.has_data, inp.data_node = true, cv
	case "file":
		s, sok := serve_field_str(doc, cv, "file", w, id_raw, alloc)
		if !sok { return true, false }
		inp.file_path, inp.has_file = s, true
	case "from":
		s, sok := serve_field_str(doc, cv, "from", w, id_raw, alloc)
		if !sok { return true, false }
		inp.from_str, inp.has_from = s, true
	case "dups":
		dv, dok := serve_field_dups(doc, cv, w, id_raw, alloc)
		if !dok { return true, false }
		if forbid_dups_all && dv == .All {
			serve_write_error(w, id_raw, "INVALID_REQUEST", `"dups": "all" is not supported in query mode (duplicates would be lost)`, alloc = alloc)
			return true, false
		}
		inp.dups = dv
	case "budget":
		inp.has_budget, inp.budget_node = true, cv
	}
	return true, true
}

// ---- Shared collected-JSON-items parsing and non-JSON rendering (`serve` + `repl`)

// Wraps comma-separated compact JSON items into `[...]` and builds a `tape.Document`.
@(private, optimization_mode = "favor_size")
build_collected_json_doc :: proc(
	items_buf: []u8,
	budget: tape.Budget,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	arr, aerr := make([dynamic]u8, 0, len(items_buf) + 2, balloc)
	if aerr != nil { return {}, aerr }
	defer delete(arr)
	if _, e := append(&arr, '['); e != nil { return {}, e }
	if _, e := append(&arr, ..items_buf); e != nil { return {}, e }
	if _, e := append(&arr, ']'); e != nil { return {}, e }
	return engine.build(arr[:], engine.spec_of_id(.Json), {budget = budget}, balloc)
}

// Renders a collected-items array document to a non-JSON target (`to_render` or `to_spec`),
// bounded by `output_limit` via `Cap_Writer`.
@(private, optimization_mode = "favor_size")
render_collected_json_items :: proc(
	out_buf: ^[dynamic]u8,
	doc: ^tape.Document,
	count: u64,
	to_spec: engine.Spec,
	to_render: Output_Render,
	render_opts: engine.Render_Options,
	write_opts: engine.Write_Options,
	multi_doc_loop: bool,
	ensure_newline: bool,
	output_limit: u64,
	balloc: runtime.Allocator,
) -> (werr: engine.Write_Error, cap_exceeded: bool, children_oom: bool) {
	cap_w := Cap_Writer{dst = dyn_bytes_writer(out_buf), limit = output_limit, armed = output_limit > 0}
	out_w := cap_writer(&cap_w)
	target_node := tape.Node_Index(1) if count == 1 else tape.ROOT
	if to_render != .None {
		ro := render_opts
		ro.node = target_node
		werr = write_doc_render_to(out_w, doc, to_render, ro, balloc)
		return werr, cap_w.exceeded, false
	}
	to_e, has_te := engine.entry_of_spec(to_spec)
	if multi_doc_loop && count > 1 {
		r := tape.Reader{doc = doc}
		it, _, cerr := tape.children(r, tape.ROOT, balloc)
		if cerr != nil {
			return nil, false, true
		}
		defer tape.destroy_children(&it)
		idx := 0
		for {
			_, elem, p := tape.next_child(r, &it, .All)
			if p != .Found { break }
			if idx > 0 && has_te && to_e.family == .Yaml {
				_, _ = io.write_string(out_w, "---\n")
			}
			wo := write_opts
			wo.node = elem
			before := len(out_buf^)
			_, werr = engine.write_to(out_w, doc, to_spec, wo, balloc)
			if werr != nil || cap_w.exceeded { break }
			if (!has_te || !to_e.binary) && len(out_buf^) > before && out_buf^[len(out_buf^) - 1] != '\n' {
				_ = io.write_byte(out_w, '\n')
			}
			idx += 1
		}
		return werr, cap_w.exceeded, false
	}
	wo := write_opts
	wo.node = target_node
	before := len(out_buf^)
	_, werr = engine.write_to(out_w, doc, to_spec, wo, balloc)
	if werr == nil && !cap_w.exceeded && ensure_newline && has_te && !to_e.binary && len(out_buf^) > before && out_buf^[len(out_buf^) - 1] != '\n' {
		_ = io.write_byte(out_w, '\n')
	}
	return werr, cap_w.exceeded, false
}
