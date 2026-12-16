package capi

import "base:runtime"
import "core:c"
import "core:strings"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import ops_diff "stury:lib/ops/diff"
import "stury:lib/ops/edit"
import "stury:lib/query"
import "stury:lib/schema/rules"
import schema_pkg "stury:lib/schema/schema"
import "stury:stury"

// Sandboxed cross-file query evaluation (`stury_sql_eval_ex`, `stury_jq_eval_ex`),
// extended overlay commit & jq update (`stury_overlay_commit_ex`, `stury_overlay_apply_jq`),
// and multi-mode document diffing (`stury_diff`).

Source_Resolve_Fn :: #type proc "c" (
	ctx: rawptr,
	name: [^]u8,
	name_len: c.size_t,
	out_bytes: ^[^]u8,
	out_len: ^c.size_t,
	out_fmt: ^u32,
	out_build_opts: ^Build_Opts,
) -> bool

Eval_Opts :: struct {
	struct_size:  u32,
	flags:        u32,
	budget:       Budget,
	resolve:      Source_Resolve_Fn,
	resolve_ctx:  rawptr,
	primary_opts: ^Build_Opts,
}

when size_of(rawptr) == 8 {
	#assert(size_of(Eval_Opts) == 64)
	#assert(offset_of(Eval_Opts, struct_size) == 0)
	#assert(offset_of(Eval_Opts, flags) == 4)
	#assert(offset_of(Eval_Opts, budget) == 8)
	#assert(offset_of(Eval_Opts, resolve) == 40)
	#assert(offset_of(Eval_Opts, resolve_ctx) == 48)
	#assert(offset_of(Eval_Opts, primary_opts) == 56)
}

STURY_EVAL_WHERE :: u32(1) << 0

STURY_COMMIT_REFLOW             :: u32(1) << 0
STURY_COMMIT_EDIT_ANCHORS       :: u32(1) << 1
STURY_COMMIT_OVERWRITE_FORMULAS :: u32(1) << 2

STURY_DIFF_VALUE      :: u32(0)
STURY_DIFF_SHAPE      :: u32(1)
STURY_DIFF_JSON_PATCH :: u32(2)

@(private = "file")
Prepared_Eval :: struct {
	want_where:    bool,
	primary_opts:  tape.Options,
	eff_budget:    tape.Budget,
	aux_sources:   [dynamic]engine.Aux_Source,
	owned_strings: [dynamic]string,
	alloc:         runtime.Allocator,
}

@(private = "file")
destroy_prepared_eval :: proc(p: ^Prepared_Eval) {
	for s in p.owned_strings { delete(s, p.alloc) }
	delete(p.owned_strings)
	delete(p.aux_sources)
	p^ = {}
}

@(private = "file")
prepare_eval_ex :: proc(
	a: ^Arena,
	id: engine.Format_Id,
	demands: []query.Named_Demand,
	opts: ^Eval_Opts,
	heap_alloc: runtime.Allocator,
) -> (prep: Prepared_Eval, err: Err) {
	prep.alloc = heap_alloc
	defer if err.code != .Ok { destroy_prepared_eval(&prep) }

	if opts != nil {
		if opts.struct_size != 0 && opts.struct_size != u32(size_of(Eval_Opts)) {
			return prep, err_static(.Invalid_Arg, "invalid stury_eval_opts_t struct_size")
		}
		if opts.flags & ~STURY_EVAL_WHERE != 0 {
			return prep, err_static(.Invalid_Arg, "unknown eval flags")
		}
		prep.want_where = (opts.flags & STURY_EVAL_WHERE) != 0
		prep.eff_budget = budget_from_c(&opts.budget)
	}

	primary_parsed: Parsed_Build_Opts
	if opts != nil && opts.primary_opts != nil {
		if oerr := parse_build_opts(opts.primary_opts, id, heap_alloc, &primary_parsed); oerr.code != .Ok {
			return prep, oerr
		}
	} else {
		primary_parsed.tape_opts.scratch = heap_alloc
	}
	primary_parsed.tape_opts.budget = merge_budget(prep.eff_budget, primary_parsed.tape_opts.budget)
	prep.primary_opts = primary_parsed.tape_opts

	if len(demands) == 0 {
		return prep, err_ok()
	}

	prep.aux_sources = make([dynamic]engine.Aux_Source, 0, len(demands), heap_alloc)
	prep.owned_strings = make([dynamic]string, 0, 4, heap_alloc)

	for d in demands {
		if len(d.name) == 0 { continue }
		dup := false
		for existing in prep.aux_sources {
			if existing.name == d.name { dup = true; break }
		}
		if dup { continue }
		if opts == nil || opts.resolve == nil {
			parts := [2]string{"external source requires resolver callback: ", d.name}
			return prep, {code = .Query_Runtime, at = tape.NO_BYTE, message = arena_cstring_parts(a, parts[:], "external source requires resolver callback")}
		}

		out_ptr: [^]u8 = nil
		out_len: c.size_t = 0
		out_fmt: u32 = FORMAT_UNKNOWN
		out_bopts := Build_Opts{struct_size = u32(size_of(Build_Opts))}

		if !opts.resolve(opts.resolve_ctx, raw_data(d.name), c.size_t(len(d.name)), &out_ptr, &out_len, &out_fmt, &out_bopts) {
			parts := [2]string{"unresolved external source: ", d.name}
			return prep, {code = .Query_Runtime, at = tape.NO_BYTE, message = arena_cstring_parts(a, parts[:], "unresolved external source")}
		}
		ab_bytes, bok := c_bytes(out_ptr, out_len)
		if !bok {
			return prep, err_static(.Invalid_Arg, "resolver returned invalid buffer or length")
		}

		path_entry, path_framing, path_found := engine.format_of_path(d.name)
		aux_id := engine.Format_Id.Json
		aux_framing := engine.Framing.Single
		if out_fmt != FORMAT_UNKNOWN {
			fid, fok := format_id_from_c(out_fmt)
			if !fok {
				return prep, err_static(.Invalid_Arg, "resolver returned unknown format id")
			}
			aux_id = fid
			if path_found && path_entry.id == fid {
				aux_framing = path_framing
			} else if e, eok := engine.entry_of_id(fid); eok && (e.tabular || .Columnar_Buffered_Write in e.caps) {
				aux_framing = e.default_framing
			}
		} else if path_found {
			aux_id, aux_framing = path_entry.id, path_framing
		} else if len(ab_bytes) > 0 {
			if det_entry, det_framing, dfound := engine.detect_format(ab_bytes, heap_alloc); dfound {
				aux_id, aux_framing = det_entry.id, det_framing
			}
		}

		parsed: Parsed_Build_Opts
		if oerr := parse_build_opts(&out_bopts, aux_id, heap_alloc, &parsed); oerr.code != .Ok {
			return prep, oerr
		}
		// Clone host-supplied sheet_name so callback stack/temp buffers never dangle after `resolve` returns.
		if so, is_sheet := parsed.tape_opts.format.(tape.Sheet_Options); is_sheet && len(so.sheet) > 0 {
			cloned, cerr := strings.clone(so.sheet, heap_alloc)
			if cerr != nil { return prep, err_static(.No_Memory, "out of memory") }
			if _, aerr := append(&prep.owned_strings, cloned); aerr != nil {
				delete(cloned, heap_alloc)
				return prep, err_static(.No_Memory, "out of memory")
			}
			so.sheet = cloned
			parsed.tape_opts.format = so
		}
		// Enforce eval-level budget across all resolved external sources for any zero budget field.
		parsed.tape_opts.budget = merge_budget(prep.eff_budget, parsed.tape_opts.budget)

		if _, aerr := append(&prep.aux_sources, engine.Aux_Source{
			name    = d.name,
			src     = ab_bytes,
			spec    = engine.spec_of_id(aux_id),
			opts    = parsed.tape_opts,
			framing = aux_framing,
		}); aerr != nil {
			return prep, err_static(.No_Memory, "out of memory")
		}
	}
	return prep, err_ok()
}

@(private = "file")
Where_Emit_Ctx :: struct {
	is_sql:       bool,
	path_scratch: tape.Node_Path,
	ptr_buf:      [dynamic]u8,
	env_buf:      [dynamic]u8,
	alloc:        runtime.Allocator,
}

@(private = "file")
where_emit_ctx_init :: proc(c: ^Where_Emit_Ctx, is_sql: bool, alloc: runtime.Allocator) {
	c^ = {
		is_sql       = is_sql,
		path_scratch = {allocator = alloc},
		ptr_buf      = make([dynamic]u8, alloc),
		env_buf      = make([dynamic]u8, alloc),
		alloc        = alloc,
	}
}

@(private = "file")
where_emit_ctx_destroy :: proc(c: ^Where_Emit_Ctx) {
	tape.destroy_node_path(&c.path_scratch)
	delete(c.ptr_buf)
	delete(c.env_buf)
	c^ = {}
}

@(private = "file")
where_mem_ok :: #force_inline proc "contextless" (limit, used, add: u64) -> bool {
	return limit == 0 || (used <= limit && add <= limit - used)
}

@(private = "file")
node_path_pointer_len :: proc "contextless" (p: ^tape.Node_Path) -> u64 {
	total := u64(0)
	for seg in p.segs {
		switch seg.kind {
		case .Index:
			total += 1 + 20
		case .Key, .Text:
			key := tape.node_path_seg_key(p, seg)
			total += 1 + u64(spell.token_escaped_len(key))
			if p.same_keys_grouped && seg.same_key_total > 1 && seg.same_key_index > 0 {
				total += 1 + 20
			}
		case .Attribute:
			key := tape.node_path_seg_key(p, seg)
			total += 2 + u64(spell.token_escaped_len(key))
		}
	}
	return total
}

@(private = "file")
json_string_encoded_len :: proc "contextless" (b: []u8) -> u64 {
	total := u64(2) // quotes
	for ch in b {
		switch ch {
		case '"', '\\', '\b', '\f', '\n', '\r', '\t':
			total += 2
		case:
			total += 6 if ch < 0x20 else 1
		}
	}
	return total
}

@(private = "file")
format_node_path_pointer :: proc(dst: ^[dynamic]u8, p: ^tape.Node_Path) -> runtime.Allocator_Error {
	clear(dst)
	for seg in p.segs {
		switch seg.kind {
		case .Index:
			engine.jb_byte(dst, '/') or_return
			engine.jb_i64(dst, i64(seg.index)) or_return
		case .Key, .Text:
			engine.jb_byte(dst, '/') or_return
			jb_rfc6901_segment(dst, tape.node_path_seg_key(p, seg)) or_return
			if p.same_keys_grouped && seg.same_key_total > 1 && seg.same_key_index > 0 {
				engine.jb_byte(dst, '/') or_return
				engine.jb_i64(dst, i64(seg.same_key_index - 1)) or_return
			}
		case .Attribute:
			engine.jb_str(dst, "/@") or_return
			jb_rfc6901_segment(dst, tape.node_path_seg_key(p, seg)) or_return
		}
	}
	return nil
}

// Emits `{"value":<v>,"path"?:...,"line"?:N,"col"?:M,"at"?:B}` when `STURY_EVAL_WHERE` is enabled.
@(private = "file")
where_value_emit :: proc(
	ctx: rawptr,
	w: ^stury.Query_Worker,
	v: query.Value,
	_: engine.Record_Meta,
	emit: engine.Emitter,
	_: string,
	_: bool,
	_: bool,
) -> engine.Exec_Error {
	wc := (^Where_Emit_Ctx)(ctx)
	mem_limit := w.session.budget.memory if w.session != nil else u64(0)
	clear(&w.buf)
	if query.write_json(&w.h, &w.buf, v) != .Ok {
		if w.h.tainted {
			return .Tainted
		}
		e := query.take_error(&w.h)
		defer query.destroy_error(&w.h, &e)
		if e.kind == .Memory {
			if mem_limit > 0 {
				w.err_query_kind = .Exceeded
				return .Failed
			}
			w.err_query_kind = .No_Memory
			return .No_Memory
		}
		if e.kind == .Depth || e.kind == .Budget {
			w.err_query_kind = .Exceeded
			return .Failed
		}
		w.err_query_kind = .Write_Error
		return .Write_Error
	}
	val_len := u64(len(w.buf))
	if !where_mem_ok(mem_limit, 0, val_len) {
		w.err_query_kind = .Exceeded
		return .Failed
	}

	prov_v := v
	has_origin := query.has_doc_origin(v)
	// SQL projected rows (`SELECT col FROM _`) construct fresh row objects; fall back to the active input row.
	if !has_origin && wc.is_sql && !w.sql_run.finished && len(w.sql_run.ec.rows) > 0 {
		if query.has_doc_origin(w.sql_run.ec.rows[0]) {
			prov_v = w.sql_run.ec.rows[0]
			has_origin = true
		}
	}

	path_ok := false
	pl: tape.Place
	pl_ok := false
	if has_origin {
		perr: runtime.Allocator_Error
		path_ok, perr = query.value_origin_path(&w.h, prov_v, &wc.path_scratch, count_siblings = true)
		if perr != nil {
			w.err_query_kind = .No_Memory
			return .No_Memory
		}
		if mem_limit > 0 && u64(len(wc.path_scratch.text)) > mem_limit {
			w.err_query_kind = .Exceeded
			return .Failed
		}
		pl, pl_ok = query.value_place(&w.h, prov_v)
	}

	ptr_len := u64(0)
	if has_origin && path_ok {
		ptr_est := node_path_pointer_len(&wc.path_scratch)
		if !where_mem_ok(mem_limit, val_len, ptr_est) {
			w.err_query_kind = .Exceeded
			return .Failed
		}
		if format_node_path_pointer(&wc.ptr_buf, &wc.path_scratch) != nil {
			w.err_query_kind = .No_Memory
			return .No_Memory
		}
		ptr_len = u64(len(wc.ptr_buf))
	}

	env_est := u64(len(`{"value":}`)) + val_len
	if has_origin && path_ok {
		env_est += u64(len(`,"path":`)) + json_string_encoded_len(wc.ptr_buf[:])
	}
	if has_origin && pl_ok && pl.line > 0 {
		env_est += u64(len(`,"line":,"col":,"at":`)) + 60
	}
	if !where_mem_ok(mem_limit, val_len + ptr_len, env_est) {
		w.err_query_kind = .Exceeded
		return .Failed
	}

	clear(&wc.env_buf)
	if engine.jb_str(&wc.env_buf, `{"value":`) != nil ||
	   engine.jb_str(&wc.env_buf, string(w.buf[:])) != nil {
		w.err_query_kind = .No_Memory
		return .No_Memory
	}
	if has_origin && path_ok {
		if engine.jb_str(&wc.env_buf, `,"path":`) != nil ||
		   engine.jb_json_string(&wc.env_buf, string(wc.ptr_buf[:])) != nil {
			w.err_query_kind = .No_Memory
			return .No_Memory
		}
	}
	// Binary formats (e.g. XLSX, ODS, CBOR, Arrow, Parquet) set `line = 0, col = 0`; emit text coords only when placed in text.
	if has_origin && pl_ok && pl.line > 0 {
		if engine.jb_str(&wc.env_buf, `,"line":`) != nil ||
		   engine.jb_u64(&wc.env_buf, pl.line) != nil ||
		   engine.jb_str(&wc.env_buf, `,"col":`) != nil ||
		   engine.jb_u64(&wc.env_buf, pl.col) != nil ||
		   engine.jb_str(&wc.env_buf, `,"at":`) != nil ||
		   engine.jb_u64(&wc.env_buf, pl.byte) != nil {
			w.err_query_kind = .No_Memory
			return .No_Memory
		}
	}
	if engine.jb_byte(&wc.env_buf, '}') != nil {
		w.err_query_kind = .No_Memory
		return .No_Memory
	}
	if !engine.emit_bytes(emit, wc.env_buf[:]) {
		return .Stopped
	}
	return .None
}

@(export)
stury_sql_eval_ex :: proc "c" (
	a: ^Arena,
	prog: ^stury.Sql_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	opts: ^Eval_Opts,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if prog == nil {
		return err_static(.Invalid_Arg, "null SQL program")
	}
	bytes: []u8
	id: engine.Format_Id
	has_primary := true
	if src == nil && n == 0 {
		has_primary = false
		if fmt_id == FORMAT_UNKNOWN {
			if stury.sql_uses_main_input(prog) {
				return err_static(.Invalid_Arg, "SQL query references main input but src is NULL")
			}
			id = .Json
		} else {
			fid, ok := format_id_from_c(fmt_id)
			if !ok { return err_static(.Invalid_Arg, "unknown format id") }
			id = fid
		}
	} else {
		b, fid, arg_err := parse_input_and_format(src, n, fmt_id)
		if arg_err.code != .Ok { return arg_err }
		bytes, id = b, fid
	}

	heap_alloc := runtime.default_allocator()
	prep, perr := prepare_eval_ex(a, id, prog.plan.aux, opts, heap_alloc)
	if perr.code != .Ok { return perr }
	defer destroy_prepared_eval(&prep)

	wctx: Where_Emit_Ctx
	hooks: stury.Session_Hooks
	if prep.want_where {
		where_emit_ctx_init(&wctx, is_sql = true, alloc = heap_alloc)
		hooks = {ctx = &wctx, value_emit = where_value_emit}
	}
	defer if prep.want_where { where_emit_ctx_destroy(&wctx) }

	bridge := Emit_Bridge{fn = emit, ctx = emit_ctx}
	res := stury.sql_eval(
		prog,
		bytes,
		engine.spec_of_id(id),
		c_emit_bridge,
		&bridge,
		{
			want_paths = prep.want_where,
			read       = prep.primary_opts,
			budget     = prep.eff_budget,
			aux        = prep.aux_sources[:],
			hooks      = hooks,
		},
		heap_alloc,
	)
	defer stury.sql_eval_result_destroy(&res)

	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "SQL evaluation halted", "SQL runtime error", has_primary)
}

@(export)
stury_jq_eval_ex :: proc "c" (
	a: ^Arena,
	prog: ^stury.Jq_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	opts: ^Eval_Opts,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if prog == nil {
		return err_static(.Invalid_Arg, "null jq program")
	}
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok { return arg_err }

	heap_alloc := runtime.default_allocator()
	prep, perr := prepare_eval_ex(a, id, prog.plan.contract.aux, opts, heap_alloc)
	if perr.code != .Ok { return perr }
	defer destroy_prepared_eval(&prep)

	wctx: Where_Emit_Ctx
	hooks: stury.Session_Hooks
	if prep.want_where {
		where_emit_ctx_init(&wctx, is_sql = false, alloc = heap_alloc)
		hooks = {ctx = &wctx, value_emit = where_value_emit}
	}
	defer if prep.want_where { where_emit_ctx_destroy(&wctx) }

	bridge := Emit_Bridge{fn = emit, ctx = emit_ctx}
	res := stury.jq_run(
		prog,
		bytes,
		engine.spec_of_id(id),
		c_emit_bridge,
		&bridge,
		{
			want_paths = prep.want_where,
			read       = prep.primary_opts,
			budget     = prep.eff_budget,
			aux        = prep.aux_sources[:],
			hooks      = hooks,
		},
		heap_alloc,
	)
	defer stury.jq_run_result_destroy(&res)

	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "jq program halted", "jq runtime error")
}

// ---- Extended surgical overlay commit & jq update

@(export)
stury_overlay_commit_ex :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	target: u32,
	flags: u32,
	out: ^[^]u8,
	out_len: ^c.size_t,
	dropped: ^u32,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out, out_len, dropped); perr.code != .Ok {
		return perr
	}
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	known_flags := STURY_COMMIT_REFLOW | STURY_COMMIT_EDIT_ANCHORS | STURY_COMMIT_OVERWRITE_FORMULAS
	if flags & ~known_flags != 0 {
		return err_static(.Invalid_Arg, "unknown commit flags")
	}
	target_spec: engine.Spec = nil
	if target != FORMAT_UNKNOWN {
		id, fmt_ok := format_id_from_c(target)
		if !fmt_ok { return err_static(.Invalid_Arg, "unknown target format id") }
		target_spec = engine.spec_of_id(id)
	}
	eopts := edit.Options {
		reflow             = (flags & STURY_COMMIT_REFLOW) != 0,
		edit_anchors       = (flags & STURY_COMMIT_EDIT_ANCHORS) != 0,
		overwrite_formulas = (flags & STURY_COMMIT_OVERWRITE_FORMULAS) != 0,
	}
	cres, cerr := engine.edit_commit(ov, target_spec, eopts, runtime.default_allocator())
	if cerr != nil {
		return err_from_edit(a, cerr)
	}
	defer edit.destroy_commit_result(&cres)

	return finish_arena_out(a, cres.bytes, cres.dropped, out, out_len, dropped)
}

@(export)
stury_overlay_apply_jq :: proc "c" (
	a: ^Arena,
	ov: ^edit.Overlay,
	prog: ^stury.Jq_Program,
	budget: ^Budget,
) -> Err {
	context = runtime.default_context()
	if ov == nil {
		return err_static(.Invalid_Arg, "null overlay")
	}
	if prog == nil {
		return err_static(.Invalid_Arg, "null jq program")
	}
	res := stury.overlay_apply_jq(ov, prog, budget_from_c(budget), runtime.default_allocator())
	defer stury.overlay_apply_jq_result_destroy(&res)

	if res.edit_err != nil {
		return err_from_edit(a, res.edit_err)
	}
	if res.qerr != .None {
		return err_from_query(a, res.qerr, nil, res.message, nil, .Json, "jq update program halted", "jq update runtime error", false)
	}
	return err_ok()
}

// ---- Multi-mode document diff (`stury_diff`)

@(private = "file", rodata)
DIFF_OP_NAMES := [ops_diff.Op]string {
	.Added   = "added",
	.Removed = "removed",
	.Changed = "changed",
	.Fact    = "fact",
}

@(private = "file", rodata)
PATCH_OP_NAMES := [ops_diff.Patch_Op_Kind]string {
	.Add     = "add",
	.Remove  = "remove",
	.Replace = "replace",
	.Move    = "move",
	.Copy    = "copy",
	.Test    = "test",
}

@(private = "file")
serialize_diff_changes_json :: proc(
	buf: ^[dynamic]u8,
	old_doc, new_doc: ^tape.Document,
	changes: []ops_diff.Change,
	alloc: runtime.Allocator,
) -> runtime.Allocator_Error {
	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)
	old_val, ost := query.document_value(&h, old_doc^, owned = false)
	if ost != .Ok { return .Out_Of_Memory }
	defer query.release(&h, old_val)
	new_val, nst := query.document_value(&h, new_doc^, owned = false)
	if nst != .Ok { return .Out_Of_Memory }
	defer query.release(&h, new_val)

	engine.jb_byte(buf, '[') or_return
	for ch, i in changes {
		if i > 0 { engine.jb_byte(buf, ',') or_return }
		engine.jb_byte(buf, '{') or_return
		first := true
		engine.jb_key(buf, &first, "path") or_return
		jb_steps(buf, ch.path) or_return
		engine.jb_key(buf, &first, "op") or_return
		engine.jb_json_string(buf, DIFF_OP_NAMES[ch.op]) or_return
		if ch.op != .Added {
			engine.jb_key(buf, &first, "old") or_return
			if ch.op == .Fact {
				engine.jb_json_string(buf, ch.old_text) or_return
			} else if query.write_document_node_json(&h, buf, old_val, ch.old_node) != .Ok {
				return .Out_Of_Memory
			}
		}
		if ch.op != .Removed {
			engine.jb_key(buf, &first, "new") or_return
			if ch.op == .Fact {
				engine.jb_json_string(buf, ch.new_text) or_return
			} else if query.write_document_node_json(&h, buf, new_val, ch.new_node) != .Ok {
				return .Out_Of_Memory
			}
		}
		engine.jb_byte(buf, '}') or_return
	}
	return engine.jb_byte(buf, ']')
}

@(private = "file")
serialize_json_patch :: proc(
	buf: ^[dynamic]u8,
	old_doc, new_doc: ^tape.Document,
	ops: []ops_diff.Patch_Op,
	alloc: runtime.Allocator,
) -> runtime.Allocator_Error {
	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)
	old_val, ost := query.document_value(&h, old_doc^, owned = false)
	if ost != .Ok { return .Out_Of_Memory }
	defer query.release(&h, old_val)
	new_val, nst := query.document_value(&h, new_doc^, owned = false)
	if nst != .Ok { return .Out_Of_Memory }
	defer query.release(&h, new_val)

	write_patch_node :: proc(
		h: ^query.Heap,
		buf: ^[dynamic]u8,
		op_doc, old_doc, new_doc: ^tape.Document,
		old_val, new_val: query.Value,
		node: tape.Node_Index,
	) -> runtime.Allocator_Error {
		if op_doc == nil {
			return engine.jb_str(buf, "null")
		}
		if op_doc == new_doc {
			if query.write_document_node_json(h, buf, new_val, node) != .Ok {
				return .Out_Of_Memory
			}
			return nil
		}
		if op_doc == old_doc {
			if query.write_document_node_json(h, buf, old_val, node) != .Ok {
				return .Out_Of_Memory
			}
			return nil
		}
		tmp_val, tst := query.document_value(h, op_doc^, owned = false)
		if tst != .Ok { return .Out_Of_Memory }
		defer query.release(h, tmp_val)
		if query.write_document_node_json(h, buf, tmp_val, node) != .Ok {
			return .Out_Of_Memory
		}
		return nil
	}

	engine.jb_byte(buf, '[') or_return
	for op, i in ops {
		if i > 0 { engine.jb_byte(buf, ',') or_return }
		engine.jb_byte(buf, '{') or_return
		first := true
		engine.jb_key(buf, &first, "op") or_return
		engine.jb_json_string(buf, PATCH_OP_NAMES[op.op]) or_return
		engine.jb_key(buf, &first, "path") or_return
		engine.jb_json_string(buf, op.path) or_return
		if len(op.from) > 0 {
			engine.jb_key(buf, &first, "from") or_return
			engine.jb_json_string(buf, op.from) or_return
		}
		if op.op == .Add || op.op == .Replace || op.op == .Test {
			engine.jb_key(buf, &first, "value") or_return
			if len(op.nodes) > 0 {
				engine.jb_byte(buf, '[') or_return
				for gn, gi in op.nodes {
					if gi > 0 { engine.jb_byte(buf, ',') or_return }
					write_patch_node(&h, buf, op.doc, old_doc, new_doc, old_val, new_val, gn) or_return
				}
				engine.jb_byte(buf, ']') or_return
			} else {
				write_patch_node(&h, buf, op.doc, old_doc, new_doc, old_val, new_val, op.node) or_return
			}
		}
		engine.jb_byte(buf, '}') or_return
	}
	return engine.jb_byte(buf, ']')
}

@(export)
stury_diff :: proc "c" (
	a: ^Arena,
	old_doc: ^tape.Document,
	new_doc: ^tape.Document,
	mode: u32,
	out_json: ^[^]u8,
	out_json_len: ^c.size_t,
) -> Err {
	context = runtime.default_context()
	if perr := prepare_arena_out(a, out_json, out_json_len, nil); perr.code != .Ok {
		return perr
	}
	if old_doc == nil || new_doc == nil {
		return err_static(.Invalid_Arg, "null document")
	}
	heap_alloc := runtime.default_allocator()
	buf := make([dynamic]u8, 0, 256, heap_alloc)
	defer delete(buf)

	switch mode {
	case STURY_DIFF_VALUE:
		dres, derr := engine.diff_documents(old_doc, new_doc, {}, heap_alloc)
		if derr != nil { return err_static(.No_Memory, "out of memory") }
		defer ops_diff.destroy_result(&dres)
		if dres.partial  { return err_static(.Unsupported, "cannot diff partial documents") }
		if dres.too_deep { return err_static(.Budget, "document nesting exceeds diff depth limit") }
		if serialize_diff_changes_json(&buf, old_doc, new_doc, dres.changes, heap_alloc) != nil {
			return err_static(.No_Memory, "out of memory")
		}
		return finish_arena_out(a, buf[:], {}, out_json, out_json_len, nil)

	case STURY_DIFF_SHAPE:
		inf_a, inf_b: schema_pkg.Inferred
		defer schema_pkg.inferred_destroy(&inf_a)
		defer schema_pkg.inferred_destroy(&inf_b)
		if ia := schema_pkg.infer_document(&inf_a, old_doc, tape.ROOT, heap_alloc); ia != nil {
			return err_static(.Unsupported if ia == .Invalid_Argument else .No_Memory, "failed to infer old document shape")
		}
		if ib := schema_pkg.infer_document(&inf_b, new_doc, tape.ROOT, heap_alloc); ib != nil {
			return err_static(.Unsupported if ib == .Invalid_Argument else .No_Memory, "failed to infer new document shape")
		}
		da, ea := schema_pkg.inferred(&inf_a, heap_alloc)
		if ea != nil { return err_static(.No_Memory, "out of memory") }
		defer rules.description_destroy(&da)
		db, eb := schema_pkg.inferred(&inf_b, heap_alloc)
		if eb != nil { return err_static(.No_Memory, "out of memory") }
		defer rules.description_destroy(&db)

		cmp, cerr := schema_pkg.compare(&da, &db, {}, heap_alloc)
		if cerr != nil { return err_static(.No_Memory, "out of memory") }
		defer schema_pkg.comparison_destroy(&cmp)
		if serialize_schema_comparison_json(&buf, &cmp, heap_alloc) != nil {
			return err_static(.No_Memory, "out of memory")
		}
		return finish_arena_out(a, buf[:], {}, out_json, out_json_len, nil)

	case STURY_DIFF_JSON_PATCH:
		patch, perr := ops_diff.diff_to_patch(old_doc, new_doc, {}, heap_alloc)
		if perr != nil { return err_static(.No_Memory, "out of memory") }
		defer ops_diff.destroy_patch(&patch)
		if patch.partial  { return err_static(.Unsupported, "cannot generate JSON Patch for partial documents") }
		if patch.too_deep { return err_static(.Budget, "document nesting exceeds diff depth limit") }
		if serialize_json_patch(&buf, old_doc, new_doc, patch.ops, heap_alloc) != nil {
			return err_static(.No_Memory, "out of memory")
		}
		return finish_arena_out(a, buf[:], {}, out_json, out_json_len, nil)
	}
	return err_static(.Invalid_Arg, "unknown diff mode")
}
