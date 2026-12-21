package capi

import "base:runtime"
import "core:c"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import ops_diff "stury:lib/ops/diff"
import "stury:lib/query"
import "stury:lib/schema/rules"
import schema_pkg "stury:lib/schema/schema"
import "stury:stury"

// Unified query evaluation (`stury_query_eval`) across jq, RFC 9535 JSONPath,
// stateless SQL, W3C XPath 1.0, and sq, and multi-mode document diffing (`stury_diff`).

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
	flags:        u32,
	budget:       Budget,
	resolve:      Source_Resolve_Fn,
	resolve_ctx:  rawptr,
	primary_opts: ^Build_Opts,
}

STURY_EVAL_WHERE :: u32(1) << 0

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
	wctx:          Where_Emit_Ctx,
	alloc:         runtime.Allocator,
}

@(private = "file")
destroy_prepared_eval :: proc(p: ^Prepared_Eval) {
	if p.want_where { where_emit_ctx_destroy(&p.wctx) }
	for s in p.owned_strings { delete(s, p.alloc) }
	delete(p.owned_strings)
	delete(p.aux_sources)
	p^ = {}
}

@(private = "file")
parse_eval_primary_opts :: proc(
	opts: ^Eval_Opts,
	id: engine.Format_Id,
	eff_budget: tape.Budget,
	heap_alloc: runtime.Allocator,
) -> (primary_opts: tape.Options, err: Err) {
	if opts != nil && opts.primary_opts != nil {
		primary_opts, err = parse_build_opts(opts.primary_opts, id, heap_alloc)
		if err.code != .Ok {
			return {}, err
		}
	} else {
		primary_opts.scratch = heap_alloc
	}
	primary_opts.budget = tape.merge_budget(eff_budget, primary_opts.budget)
	return primary_opts, err_ok()
}

@(private = "file")
prepare_eval :: proc(
	a: ^Arena,
	id: engine.Format_Id,
	demands: []query.Named_Demand,
	opts: ^Eval_Opts,
	is_sql: bool,
	heap_alloc: runtime.Allocator,
) -> (prep: Prepared_Eval, err: Err) {
	prep.alloc = heap_alloc
	defer if err.code != .Ok { destroy_prepared_eval(&prep) }

	if opts != nil {
		if (opts.flags & ~STURY_EVAL_WHERE) != 0 {
			return prep, err_static(.Invalid_Arg, "unknown eval flags")
		}
		prep.want_where = (opts.flags & STURY_EVAL_WHERE) != 0
		if prep.want_where {
			where_emit_ctx_init(&prep.wctx, is_sql = is_sql, alloc = heap_alloc)
		}
		prep.eff_budget = budget_from_c(&opts.budget)
	}

	primary_opts, poerr := parse_eval_primary_opts(opts, id, prep.eff_budget, heap_alloc)
	if poerr.code != .Ok {
		return prep, poerr
	}
	prep.primary_opts = primary_opts

	if len(demands) == 0 {
		return prep, err_ok()
	}

	prep.aux_sources = make([dynamic]engine.Aux_Source, 0, len(demands), heap_alloc)
	prep.owned_strings.allocator = heap_alloc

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
		out_bopts: Build_Opts

		if !opts.resolve(opts.resolve_ctx, raw_data(d.name), c.size_t(len(d.name)), &out_ptr, &out_len, &out_fmt, &out_bopts) {
			parts := [2]string{"unresolved external source: ", d.name}
			return prep, {code = .Query_Runtime, at = tape.NO_BYTE, message = arena_cstring_parts(a, parts[:], "unresolved external source")}
		}
		ab_bytes, bok := c_bytes(out_ptr, out_len, allow_null = true)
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

		aux_opts, oerr := parse_build_opts(&out_bopts, aux_id, heap_alloc)
		if oerr.code != .Ok {
			return prep, oerr
		}
		// Clone host-supplied sheet_name so callback stack/temp buffers never dangle after `resolve` returns.
		if so, is_sheet := aux_opts.format.(tape.Sheet_Options); is_sheet && len(so.sheet) > 0 {
			cloned, cerr := strings.clone(so.sheet, heap_alloc)
			if cerr != nil { return prep, err_static(.No_Memory, "out of memory") }
			if _, aerr := append(&prep.owned_strings, cloned); aerr != nil {
				delete(cloned, heap_alloc)
				return prep, err_static(.No_Memory, "out of memory")
			}
			so.sheet = cloned
			aux_opts.format = so
		}
		// Enforce eval-level budget across all resolved external sources for any zero budget field.
		aux_opts.budget = tape.merge_budget(prep.eff_budget, aux_opts.budget)

		if _, aerr := append(&prep.aux_sources, engine.Aux_Source{
			name    = d.name,
			src     = ab_bytes,
			spec    = engine.spec_of_id(aux_id),
			opts    = aux_opts,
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
}

@(private = "file")
where_emit_ctx_init :: proc(c: ^Where_Emit_Ctx, is_sql: bool, alloc: runtime.Allocator) {
	c^ = {
		is_sql       = is_sql,
		path_scratch = {allocator = alloc},
		ptr_buf      = make([dynamic]u8, alloc),
		env_buf      = make([dynamic]u8, alloc),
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
format_node_path_pointer :: proc(dst: ^[dynamic]u8, p: ^tape.Node_Path, max_bytes := u64(0)) -> (exceeded: bool, err: runtime.Allocator_Error) {
	clear(dst)
	return tape.append_node_path_pointer(dst, p, max_bytes)
}

@(private = "file")
write_where_envelope :: proc(dst: ^[dynamic]u8, val_json, ptr: []u8, has_path: bool, pl: tape.Place, has_place: bool) -> runtime.Allocator_Error {
	clear(dst)
	engine.jb_str(dst, `{"value":`) or_return
	engine.jb_str(dst, string(val_json)) or_return
	if has_path {
		engine.jb_str(dst, `,"path":`) or_return
		engine.jb_json_string(dst, string(ptr)) or_return
	}
	// Binary formats (e.g. XLSX, ODS, CBOR, Arrow, Parquet) set `line = 0, col = 0`; emit text coords only when placed in text.
	if has_place && pl.line > 0 {
		engine.jb_str(dst, `,"line":`) or_return
		engine.jb_u64(dst, pl.line) or_return
		engine.jb_str(dst, `,"col":`) or_return
		engine.jb_u64(dst, pl.col) or_return
		engine.jb_str(dst, `,"at":`) or_return
		engine.jb_u64(dst, pl.byte) or_return
	}
	return engine.jb_byte(dst, '}')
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
	if ee := stury.worker_write_json(w, v); ee != .None {
		return ee
	}
	val_len := u64(len(w.buf))
	if !where_mem_ok(mem_limit, val_len, u64(len(`{"value":}`))) {
		w.err_query_kind = .Exceeded
		return .Failed
	}

	prov_v, has_origin := stury.worker_origin_value(w, v, wc.is_sql)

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
		pl, pl_ok = query.value_place(prov_v)
	}

	ptr_len := u64(0)
	if has_origin && path_ok {
		ptr_cap := (mem_limit - val_len) if (mem_limit > 0 && val_len <= mem_limit) else u64(0)
		ptr_exc, perr := format_node_path_pointer(&wc.ptr_buf, &wc.path_scratch, ptr_cap)
		if ptr_exc {
			w.err_query_kind = .Exceeded
			return .Failed
		}
		if perr != nil {
			w.err_query_kind = .No_Memory
			return .No_Memory
		}
		ptr_len = u64(len(wc.ptr_buf))
	}

	if mem_limit > 0 {
		env_est := u64(len(`{"value":}`)) + val_len
		if has_origin && path_ok {
			env_est += u64(len(`,"path":`)) + engine.jb_json_string_len(string(wc.ptr_buf[:]))
		}
		if has_origin && pl_ok && pl.line > 0 {
			env_est += u64(len(`,"line":,"col":,"at":`)) + 60
		}
		if !where_mem_ok(mem_limit, val_len + ptr_len, env_est) {
			w.err_query_kind = .Exceeded
			return .Failed
		}
	}

	if write_where_envelope(&wc.env_buf, w.buf[:], wc.ptr_buf[:], has_origin && path_ok, pl, has_origin && pl_ok) != nil {
		w.err_query_kind = .No_Memory
		return .No_Memory
	}
	if !engine.emit_bytes(emit, wc.env_buf[:]) {
		return .Stopped
	}
	return .None
}

@(private = "file")
run_prepared_eval :: proc(
	a: ^Arena,
	id: engine.Format_Id,
	bytes: []u8,
	aux_names: []query.Named_Demand,
	opts: ^Eval_Opts,
	is_sql: bool,
	emit: Emit_Fn,
	emit_ctx: rawptr,
	sql_prog: ^stury.Sql_Program,
	jq_prog: ^stury.Jq_Program,
	sq_prog: ^stury.Sq_Program = nil,
	has_primary := true,
) -> Err {
	heap_alloc := runtime.default_allocator()
	prep, perr := prepare_eval(a, id, aux_names, opts, is_sql = is_sql, heap_alloc = heap_alloc)
	if perr.code != .Ok { return perr }
	defer destroy_prepared_eval(&prep)

	bridge := Emit_Bridge{fn = emit, ctx = emit_ctx}
	spec := engine.spec_of_id(id)
	hooks := stury.Session_Hooks{ctx = &prep.wctx, value_emit = where_value_emit} if prep.want_where else {}
	qopts := stury.Query_Options{
		want_paths = prep.want_where,
		slurp      = stury.sq_uses_inputs(sq_prog) if sq_prog != nil else false,
		read       = prep.primary_opts,
		budget     = prep.eff_budget,
		aux        = prep.aux_sources[:],
		hooks      = hooks,
	}
	res: stury.Query_Result
	if sq_prog != nil {
		res = stury.sq_eval(sq_prog, bytes, spec, c_emit_bridge, &bridge, qopts, heap_alloc)
	} else if is_sql {
		res = stury.sql_eval(sql_prog, bytes, spec, c_emit_bridge, &bridge, qopts, heap_alloc)
	} else {
		res = stury.jq_run(jq_prog, bytes, spec, c_emit_bridge, &bridge, qopts, heap_alloc)
	}
	defer stury.query_result_destroy(&res)
	if sq_prog != nil {
		return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "sq program halted", "sq runtime error", has_primary)
	}
	if is_sql {
		return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "SQL evaluation halted", "SQL runtime error", has_primary)
	}
	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "jq program halted", "jq runtime error")
}

@(private = "file")
Jsonpath_C_Bridge :: struct {
	fn:          Emit_Fn,
	ctx:         rawptr,
	want_where:  bool,
	mem_limit:   u64,
	env_buf:     [dynamic]u8,
	oom:         bool,
	budget_over: bool,
}

@(private = "file")
jsonpath_c_emit :: proc(data: rawptr, bytes: []u8, norm_path: string) -> bool {
	b := (^Jsonpath_C_Bridge)(data)
	if b.fn == nil {
		return true
	}
	if !b.want_where {
		return b.fn(b.ctx, raw_data(bytes), c.size_t(len(bytes)))
	}
	if b.mem_limit > 0 {
		env_est := u64(len(`{"value":,"path":}`)) + u64(len(bytes)) + engine.jb_json_string_len(norm_path)
		if !where_mem_ok(b.mem_limit, u64(len(bytes)), env_est) {
			b.budget_over = true
			return false
		}
	}
	clear(&b.env_buf)
	if engine.jb_str(&b.env_buf, `{"value":`) != nil ||
	   engine.jb_str(&b.env_buf, string(bytes)) != nil ||
	   engine.jb_str(&b.env_buf, `,"path":`) != nil ||
	   engine.jb_json_string(&b.env_buf, norm_path) != nil ||
	   engine.jb_byte(&b.env_buf, '}') != nil {
		b.oom = true
		return false
	}
	return b.fn(b.ctx, raw_data(b.env_buf), c.size_t(len(b.env_buf)))
}

@(private = "file")
eval_jsonpath_query :: proc(
	a: ^Arena,
	prog: ^stury.Jsonpath_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	opts: ^Eval_Opts,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	want_where := false
	eff_budget: tape.Budget
	if opts != nil {
		if (opts.flags & ~STURY_EVAL_WHERE) != 0 {
			return err_static(.Invalid_Arg, "unknown eval flags")
		}
		want_where = (opts.flags & STURY_EVAL_WHERE) != 0
		eff_budget = budget_from_c(&opts.budget)
	}
	heap_alloc := runtime.default_allocator()
	primary_opts, oerr := parse_eval_primary_opts(opts, id, eff_budget, heap_alloc)
	if oerr.code != .Ok {
		return oerr
	}
	bridge := Jsonpath_C_Bridge{
		fn         = emit,
		ctx        = emit_ctx,
		want_where = want_where,
		mem_limit  = primary_opts.budget.memory,
	}
	bridge.env_buf.allocator = heap_alloc
	defer delete(bridge.env_buf)
	res := stury.jsonpath_eval(
		prog,
		bytes,
		engine.spec_of_id(id),
		jsonpath_c_emit,
		&bridge,
		{want_paths = want_where, read = primary_opts, budget = eff_budget},
		heap_alloc,
	)
	defer stury.query_result_destroy(&res)
	if bridge.budget_over {
		return err_static(.Budget, "memory budget exceeded")
	}
	if bridge.oom {
		return err_static(.No_Memory, "out of memory")
	}
	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "evaluation halted", "JSONPath evaluation error")
}

@(private = "file")
eval_xpath_query :: proc(
	a: ^Arena,
	prog: ^stury.Xpath_Program,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	opts: ^Eval_Opts,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
	if arg_err.code != .Ok {
		return arg_err
	}
	eff_budget: tape.Budget
	if opts != nil {
		if opts.flags != 0 {
			return err_static(.Invalid_Arg, "unknown eval flags")
		}
		eff_budget = budget_from_c(&opts.budget)
	}
	heap_alloc := runtime.default_allocator()
	primary_opts, oerr := parse_eval_primary_opts(opts, id, eff_budget, heap_alloc)
	if oerr.code != .Ok {
		return oerr
	}
	bridge := Emit_Bridge{fn = emit, ctx = emit_ctx}
	res := stury.xpath_eval(
		prog,
		bytes,
		engine.spec_of_id(id),
		c_emit_bridge,
		&bridge,
		{read = primary_opts, budget = eff_budget},
		heap_alloc,
	)
	defer stury.query_result_destroy(&res)
	return err_from_query(a, res.err, res.read_err, res.message, bytes, id, "XPath evaluation halted", "XPath runtime error")
}

@(export)
stury_query_eval :: proc "c" (
	a: ^Arena,
	prog: ^Query_Handle,
	src: [^]u8,
	n: c.size_t,
	fmt_id: u32,
	opts: ^Eval_Opts,
	emit: Emit_Fn,
	emit_ctx: rawptr,
) -> Err {
	context = runtime.default_context()
	if prog == nil {
		return err_static(.Invalid_Arg, "null query program")
	}
	switch p in prog.prog {
	case ^stury.Jq_Program:
		if p == nil { return err_static(.Invalid_Arg, "null query program") }
		bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
		if arg_err.code != .Ok { return arg_err }
		return run_prepared_eval(a, id, bytes, p.plan.contract.aux, opts, false, emit, emit_ctx, nil, p)
	case ^stury.Jsonpath_Program:
		if p == nil { return err_static(.Invalid_Arg, "null query program") }
		return eval_jsonpath_query(a, p, src, n, fmt_id, opts, emit, emit_ctx)
	case ^stury.Sql_Program:
		if p == nil { return err_static(.Invalid_Arg, "null query program") }
		bytes: []u8
		id: engine.Format_Id
		has_primary := true
		if src == nil && n == 0 {
			if fmt_id == FORMAT_UNKNOWN {
				if stury.sql_uses_main_input(p) {
					return err_static(.Invalid_Arg, "SQL query references main input but src is NULL")
				}
				has_primary = false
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
		return run_prepared_eval(a, id, bytes, p.plan.aux, opts, true, emit, emit_ctx, p, nil, nil, has_primary)
	case ^stury.Xpath_Program:
		if p == nil { return err_static(.Invalid_Arg, "null query program") }
		return eval_xpath_query(a, p, src, n, fmt_id, opts, emit, emit_ctx)
	case ^stury.Sq_Program:
		if p == nil { return err_static(.Invalid_Arg, "null query program") }
		bytes, id, arg_err := parse_input_and_format(src, n, fmt_id)
		if arg_err.code != .Ok { return arg_err }
		return run_prepared_eval(a, id, bytes, p.plan.aux, opts, false, emit, emit_ctx, nil, nil, p)
	}
	return err_static(.Invalid_Arg, "invalid query program")
}

// ---- Multi-mode document diff (`stury_diff`)

@(private = "file", require_results)
write_doc_node_json :: proc(h: ^query.Heap, out: ^[dynamic]u8, doc_val: query.Value, at: tape.Node_Index) -> query.Status {
	if doc_val.kind == .Node {
		d := (^query.Doc_Block)(doc_val.p)
		if at == tape.NO_NODE || uint(at) >= uint(len(d.doc.nodes)) {
			return query.write_json(h, out, query.NULL)
		}
		v := query.node_at(h, d, at) or_return
		defer query.release(h, v)
		return query.write_json(h, out, v)
	}
	if at == tape.ROOT && doc_val.kind != .Absent {
		return query.write_json(h, out, doc_val)
	}
	return query.write_json(h, out, query.NULL)
}

@(private = "file")
map_diff_heap_err :: proc(a: ^Arena, h: ^query.Heap) -> Err {
	#partial switch h.err.kind {
	case .Memory:
		return err_static(.No_Memory, "out of memory")
	case .Depth, .Budget:
		return {code = .Budget, at = tape.NO_BYTE, message = arena_cstring(a, query.error_summary(&h.err, "budget exceeded"), "budget exceeded")}
	}
	return {code = .Query_Runtime, at = tape.NO_BYTE, message = arena_cstring(a, query.error_summary(&h.err), "query failed")}
}

@(private = "file")
serialize_diff_changes_json :: proc(
	a: ^Arena,
	buf: ^[dynamic]u8,
	old_doc, new_doc: ^tape.Document,
	changes: []ops_diff.Change,
	alloc: runtime.Allocator,
) -> Err {
	h: query.Heap
	query.heap_init(&h, alloc)
	defer query.heap_destroy(&h)
	old_val, ost := query.document_value(&h, old_doc^, owned = false)
	if ost != .Ok { return map_diff_heap_err(a, &h) }
	defer query.release(&h, old_val)
	new_val, nst := query.document_value(&h, new_doc^, owned = false)
	if nst != .Ok { return map_diff_heap_err(a, &h) }
	defer query.release(&h, new_val)

	if engine.jb_byte(buf, '[') != nil { return err_static(.No_Memory, "out of memory") }
	for ch, i in changes {
		if i > 0 {
			if engine.jb_byte(buf, ',') != nil { return err_static(.No_Memory, "out of memory") }
		}
		if engine.jb_byte(buf, '{') != nil { return err_static(.No_Memory, "out of memory") }
		first := true
		if engine.jb_key(buf, &first, "path") != nil { return err_static(.No_Memory, "out of memory") }
		if engine.jb_steps(buf, ch.path) != nil { return err_static(.No_Memory, "out of memory") }
		if engine.jb_field_str(buf, &first, "op", engine.DIFF_OP_NAMES[ch.op]) != nil { return err_static(.No_Memory, "out of memory") }
		if ch.op != .Added {
			if engine.jb_key(buf, &first, "old") != nil { return err_static(.No_Memory, "out of memory") }
			if write_doc_node_json(&h, buf, old_val, ch.old_node) != .Ok {
				return map_diff_heap_err(a, &h)
			}
		}
		if ch.op != .Removed {
			if engine.jb_key(buf, &first, "new") != nil { return err_static(.No_Memory, "out of memory") }
			if write_doc_node_json(&h, buf, new_val, ch.new_node) != .Ok {
				return map_diff_heap_err(a, &h)
			}
		}
		if engine.jb_byte(buf, '}') != nil { return err_static(.No_Memory, "out of memory") }
	}
	if engine.jb_byte(buf, ']') != nil { return err_static(.No_Memory, "out of memory") }
	return err_ok()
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
	buf: [dynamic]u8
	buf.allocator = heap_alloc
	defer delete(buf)

	switch mode {
	case STURY_DIFF_VALUE:
		dres, derr := engine.diff_documents(old_doc, new_doc, {}, heap_alloc)
		if derr != nil { return err_static(.No_Memory, "out of memory") }
		defer ops_diff.destroy_result(&dres)
		if dres.partial  { return err_static(.Unsupported, "cannot diff partial documents") }
		if dres.too_deep { return err_static(.Budget, "document nesting exceeds diff depth limit") }
		if serr := serialize_diff_changes_json(a, &buf, old_doc, new_doc, dres.changes, heap_alloc); serr.code != .Ok {
			return serr
		}
		return finish_arena_out(a, buf[:], {}, out_json, out_json_len, nil)

	case STURY_DIFF_SHAPE:
		da, ea := infer_doc_description(old_doc, heap_alloc, "failed to infer old document shape")
		if ea.code != .Ok { return ea }
		defer rules.description_destroy(&da)
		db, eb := infer_doc_description(new_doc, heap_alloc, "failed to infer new document shape")
		if eb.code != .Ok { return eb }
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
		pjson, _, werr, pok := engine.write_rfc6902_patch_json(&patch, {}, heap_alloc)
		if !pok {
			if werr != nil { return err_from_write(a, werr) }
			return err_static(.No_Memory, "out of memory")
		}
		defer delete(pjson, heap_alloc)
		return finish_arena_out(a, pjson, {}, out_json, out_json_len, nil)
	}
	return err_static(.Invalid_Arg, "unknown diff mode")
}
