package stury

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lang/sql"

// Query session worker pool, globals/aux/join-cache construction, engine worker hooks,
// and per-document worker preparation.

@(private)
session_sql_run_init :: proc(w: ^Query_Worker) -> query.Run_End {
	s := w.session
	return sql.run_init(&w.sql_run, s.sql_prog, &w.h, w.sql_aux, {
		budget       = s.budget,
		params       = w.sql_params,
		shared_joins = s.sql_shared_joins,
		cancel       = s.cancel,
		embed_host   = &w.embed_host,
		keep_origins = s.want_paths,
	})
}

@(private = "file")
load_aux_entries :: proc($T: typeid, aset: ^engine.Aux_Set, h: ^query.Heap, a: runtime.Allocator, $make_entry: proc(name: string, v: query.Value) -> T, $entry_val: proc(e: T) -> query.Value) -> ([]T, bool) {
	n := len(aset.bindings)
	out, err := make([]T, n, a)
	if err != nil || len(out) < n { return nil, false }
	for &b, i in aset.bindings {
		v, vs := engine.aux_binding_to_value(&b, h)
		if vs != .Ok {
			for j in 0 ..< i { query.release(h, entry_val(out[j])) }
			delete(out, a)
			return nil, false
		}
		out[i] = make_entry(b.name, v)
	}
	return out, true
}

@(private = "file")
load_sql_aux_tables :: proc(aset: ^engine.Aux_Set, h: ^query.Heap, a: runtime.Allocator) -> ([]sql.Aux_Table, bool) {
	return load_aux_entries(sql.Aux_Table, aset, h, a, proc(name: string, v: query.Value) -> sql.Aux_Table { return {name = name, value = v} }, proc(e: sql.Aux_Table) -> query.Value { return e.value })
}

session_build_sql_join_cache :: proc(s: ^Query_Session, alloc: runtime.Allocator) {
	if s == nil || s.lang != .Sql || s.sql_prog == nil || !s.has_aux || len(s.aux_set.bindings) == 0 {
		return
	}
	load_aux :: proc(ctx: rawptr, h: ^query.Heap, a: runtime.Allocator) -> ([]sql.Aux_Table, bool) {
		return load_sql_aux_tables((^engine.Aux_Set)(ctx), h, a)
	}
	cache, cend := sql.shared_join_cache_build(s.sql_prog, load_aux, &s.aux_set, s.budget, alloc)
	if cend == .Done && cache != nil {
		s.sql_shared_joins = cache
	}
}

@(private = "file")
global_needed :: #force_inline proc "contextless" (used: []bool, idx: int) -> bool {
	return len(used) == 0 || (idx < len(used) && used[idx])
}

@(private = "file")
find_global_slot :: proc "contextless" (prog: ^jq.Program, target: string) -> int {
	for name, idx in prog.globals {
		if idx >= 2 && name == target { return idx }
	}
	return -1
}

@(private = "file")
has_session_var :: proc "contextless" (vars: []Session_Var, name: string) -> bool {
	for v in vars {
		if v.name == name { return true }
	}
	return false
}

@(private)
session_var_to_value :: proc(h: ^query.Heap, pv: Session_Var) -> (val: query.Value, st: query.Status) {
	switch pv.kind {
	case .Text:
		return query.text_value(h, pv.text)
	case .Document:
		return query.document_value(h, pv.doc, owned = false)
	case .Doc_List:
		val, st = query.make_array(h, len(pv.doc_list))
		if st != .Ok { return {}, st }
		for sd in pv.doc_list {
			dv, dst := query.document_value(h, sd, owned = false)
			if dst != .Ok || query.append_owned(h, &val, dv) != .Ok {
				query.release(h, val)
				return {}, .Error
			}
		}
		return val, .Ok
	}
	return query.NULL, .Ok
}

session_build_globals :: proc(h: ^query.Heap, prog: ^jq.Program, s: ^Query_Session, alloc: runtime.Allocator) -> ([]query.Value, bool) {
	n := len(prog.globals)
	if n == 0 {
		return nil, true
	}
	globals, gerr := make([]query.Value, n, alloc)
	if gerr != nil || len(globals) < n { return nil, false }
	for &g in globals { g = query.NULL }
	ok := false
	defer if !ok {
		for g in globals { query.release(h, g) }
		delete(globals, alloc)
	}

	if len(s.env_entries) > 0 && global_needed(s.used_globals, 0) {
		env_obj, eok := query.make_object(h, len(s.env_entries))
		if eok != .Ok { return nil, false }
		for entry in s.env_entries {
			eq := strings.index_byte(entry, '=')
			ks, s1 := query.text_value(h, entry[:eq] if eq >= 0 else entry)
			vs, s2 := query.text_value(h, entry[eq + 1:] if eq >= 0 else "")
			if s1 != .Ok || s2 != .Ok || query.object_put(h, &env_obj, ks, vs) != .Ok {
				if s1 != .Ok || s2 != .Ok { query.release(h, ks); query.release(h, vs) }
				query.release(h, env_obj)
				return nil, false
			}
		}
		globals[0] = env_obj
	} else if global_needed(s.used_globals, 0) && len(s.env_entries) == 0 {
		env_obj, eok := query.make_object(h, 0)
		if eok != .Ok { return nil, false }
		globals[0] = env_obj
	}

	args_slot, build_cfg_slot := -1, -1
	need_any_var := false
	for name, idx in prog.globals {
		if !global_needed(s.used_globals, idx) { continue }
		if name == "ARGS" {
			args_slot = idx
		} else if name == "JQ_BUILD_CONFIGURATION" {
			build_cfg_slot = idx
			if has_session_var(s.vars, "JQ_BUILD_CONFIGURATION") { need_any_var = true }
		} else if idx >= 2 {
			need_any_var = true
		}
	}
	need_prog_args := n > 1 && global_needed(s.used_globals, 1)

	prog_args, named_obj := query.ABSENT, query.ABSENT
	defer {
		if prog_args.kind != .Absent { query.release(h, prog_args) }
		if named_obj.kind != .Absent { query.release(h, named_obj) }
	}
	if need_prog_args || args_slot >= 0 {
		ps: query.Status
		prog_args, ps = query.make_array(h, len(s.pos))
		if ps != .Ok { return nil, false }
		for pp in s.pos {
			v: query.Value
			st: query.Status
			if pp.is_doc {
				v, st = query.document_value(h, pp.doc, owned = false)
			} else {
				v, st = query.text_value(h, pp.text)
			}
			if st != .Ok || query.append_owned(h, &prog_args, v) != .Ok { return nil, false }
		}
		if need_prog_args { globals[1] = query.retain(prog_args) }
	}
	if args_slot >= 0 {
		ns: query.Status
		named_obj, ns = query.make_object(h, len(s.vars))
		if ns != .Ok { return nil, false }
	}
	if need_any_var || args_slot >= 0 {
		for pv in s.vars {
			slot := find_global_slot(prog, pv.name)
			if slot < 0 || (args_slot < 0 && !global_needed(s.used_globals, slot)) { continue }
			val, st := session_var_to_value(h, pv)
			if st != .Ok { return nil, false }
			if global_needed(s.used_globals, slot) && (globals[slot].kind == .Null || globals[slot].kind == .Absent) {
				query.release(h, globals[slot])
				globals[slot] = query.retain(val)
			}
			if named_obj.kind != .Absent {
				ex, mst := query.member(h, named_obj, pv.name)
				if mst != .Ok {
					query.release(h, val)
					return nil, false
				}
				if ex.kind == .Absent {
					ks, kok := query.text_value(h, pv.name)
					if kok != .Ok || query.object_put(h, &named_obj, ks, query.retain(val)) != .Ok {
						query.release(h, val)
						return nil, false
					}
				} else {
					query.release(h, ex)
				}
			}
			query.release(h, val)
		}
	}
	if s.has_aux && need_any_var {
		for &b in s.aux_set.bindings {
			slot := find_global_slot(prog, b.name)
			if slot < 0 || !global_needed(s.used_globals, slot) { continue }
			val, st := engine.aux_binding_to_value(&b, h)
			if st != .Ok { return nil, false }
			query.release(h, globals[slot])
			globals[slot] = val
		}
	}
	if args_slot >= 0 {
		args_obj, as := query.make_object(h, 2)
		if as != .Ok { return nil, false }
		k1, s1 := query.text_value(h, "positional")
		if s1 != .Ok || query.object_put(h, &args_obj, k1, query.retain(prog_args)) != .Ok {
			query.release(h, args_obj)
			return nil, false
		}
		k2, s2 := query.text_value(h, "named")
		if s2 != .Ok || query.object_put(h, &args_obj, k2, query.retain(named_obj)) != .Ok {
			query.release(h, args_obj)
			return nil, false
		}
		query.release(h, globals[args_slot])
		globals[args_slot] = args_obj
	}
	if build_cfg_slot >= 0 && s.build_config != "" && !has_session_var(s.vars, "JQ_BUILD_CONFIGURATION") {
		bv, bs := query.text_value(h, s.build_config)
		if bs != .Ok { return nil, false }
		query.release(h, globals[build_cfg_slot])
		globals[build_cfg_slot] = bv
	}
	ok = true
	return globals, true
}

@(private = "file")
free_sql_worker_tables :: proc(w: ^Query_Worker, a: runtime.Allocator) {
	for aux_t in w.sql_aux { query.release(&w.h, aux_t.value) }
	delete(w.sql_aux, a)
	w.sql_aux = nil
	for p in w.sql_params { query.release(&w.h, p.value) }
	delete(w.sql_params, a)
	w.sql_params = nil
}

@(private = "file")
init_sql_worker :: proc(w: ^Query_Worker, s: ^Query_Session, alloc: runtime.Allocator) -> bool {
	ok := false
	defer if !ok { free_sql_worker_tables(w, alloc) }

	if nv := len(s.vars); nv > 0 {
		params, perr := make([]query.Embed_Var, nv, alloc)
		if perr != nil || len(params) < nv {
			return false
		}
		for pv, i in s.vars {
			val, st := session_var_to_value(&w.h, pv)
			if st != .Ok {
				for j in 0 ..< i { query.release(&w.h, params[j].value) }
				delete(params, alloc)
				return false
			}
			params[i] = {name = pv.name, value = val}
		}
		w.sql_params = params
	}
	if s.has_aux && len(s.aux_set.bindings) > 0 {
		tbls, tok := load_sql_aux_tables(&s.aux_set, &w.h, alloc)
		if !tok {
			return false
		}
		w.sql_aux = tbls
	}
	if end := session_sql_run_init(w); end != .Done {
		msg := sql.run_error_message(&w.sql_run)
		sync.mutex_lock(&s.merge_lock)
		if !s.merge.has_err {
			session_set_merge_err_locked(s, {}, .Failed, .Exceeded if end == .Exceeded else .Failed, msg, "", false, 0)
		}
		sync.mutex_unlock(&s.merge_lock)
		sql.run_destroy(&w.sql_run)
		return false
	}
	ok = true
	return true
}

@(private = "file")
init_jq_worker :: proc(w: ^Query_Worker, s: ^Query_Session, alloc: runtime.Allocator) -> bool {
	globs, gok := session_build_globals(&w.h, s.main_prog, s, alloc)
	if !gok { return false }
	w.globals = globs
	ok := false
	defer if !ok {
		for g in w.globals { query.release(&w.h, g) }
		delete(w.globals, alloc)
		w.globals = nil
	}
	if s.has_aux && len(s.aux_set.bindings) > 0 && (len(s.main_prog.embeds) > 0 || (s.tail_prog != nil && len(s.tail_prog.embeds) > 0)) {
		eaux, eok := load_aux_entries(query.Embed_Var, &s.aux_set, &w.h, alloc, proc(name: string, v: query.Value) -> query.Embed_Var { return {name = name, value = v, is_aux = true} }, proc(e: query.Embed_Var) -> query.Value { return e.value })
		if !eok { return false }
		w.jq_embed_aux = eaux
	}
	steps := int(min(s.budget.steps, u64(max(int))))
	jq_ropts := jq.Run_Options{hooks = &w.hooks, steps = steps, cumulative_steps = steps > 0, cancel = s.cancel, keep_origins = s.want_paths, embed_vars = w.jq_embed_aux}
	jq.run_init(&w.run, s.main_prog, &w.h, globs, jq_ropts)
	if s.each_prog != nil {
		jq.run_init(&w.each_run, s.each_prog, &w.h, globs, jq_ropts)
		w.has_each_run = true
	}
	if s.pred_prog != nil {
		jq.run_init(&w.pred_run, s.pred_prog, &w.h, globs, jq_ropts)
		w.has_pred_run = true
	}
	ok = true
	return true
}

@(private)
default_embed_host :: proc "contextless" (override: ^query.Embed_Host) -> query.Embed_Host {
	h := override^ if override != nil else query.Embed_Host{}
	if h.parse_json == nil { h.parse_json = engine.parse_json_hook }
	if h.decode == nil     { h.decode = engine.decode_hook }
	if h.encode == nil     { h.encode = engine.encode_hook }
	return h
}

session_new_worker :: proc(s: ^Query_Session, alloc: runtime.Allocator) -> (^Query_Worker, bool) {
	if s == nil || s.init_oom || is_budget_exceeded(s) { return nil, false }
	w, werr := new(Query_Worker, alloc)
	if werr != nil || w == nil { return nil, false }
	buf, berr := make([dynamic]u8, 0, 256, alloc)
	if berr != nil {
		free(w, alloc)
		return nil, false
	}
	w^ = {
		session = s,
		buf     = buf,
		alloc   = alloc,
	}
	query.heap_init(&w.h, s.budget_alloc, memory_limit = s.budget.memory, depth = clamp_depth(s.budget.depth), seed = s.seed)

	w.embed_host = default_embed_host(&s.default_host if s.has_default_host else nil)
	w.hooks = {
		host   = w.embed_host,
		markup = engine.markup_hook,
	}

	if s.hooks.worker_setup != nil && !s.hooks.worker_setup(s.hooks.ctx, w) {
		delete(w.buf)
		query.heap_destroy(&w.h)
		free(w, alloc)
		return nil, false
	}

	ok := true
	switch s.lang {
	case .Jsonpath:
		jsonpath.run_init(&w.jp_run, s.jp_prog, &w.h, {want_paths = s.want_paths, budget = s.budget, cancel = s.cancel})
	case .Sql:
		ok = init_sql_worker(w, s, alloc)
	case .Jq:
		ok = init_jq_worker(w, s, alloc)
	case .Sq:
		ok = init_sq_worker(w, s)
	}
	if !ok {
		if s.hooks.worker_drop != nil {
			s.hooks.worker_drop(s.hooks.ctx, w)
		}
		delete(w.buf)
		query.heap_destroy(&w.h)
		free(w, alloc)
		return nil, false
	}
	return w, true
}

session_free_worker :: proc(w: ^Query_Worker) {
	if w == nil { return }
	a := w.alloc
	s := w.session
	if s != nil {
		if s.hooks.worker_drop != nil {
			s.hooks.worker_drop(s.hooks.ctx, w)
		}
		switch s.lang {
		case .Jsonpath:
			jsonpath.run_destroy(&w.jp_run)
		case .Sql:
			sql.run_destroy(&w.sql_run)
			free_sql_worker_tables(w, a)
		case .Jq:
			if w.has_each_run { jq.run_destroy(&w.each_run) }
			if w.has_pred_run { jq.run_destroy(&w.pred_run) }
			jq.run_destroy(&w.run)
			for ea in w.jq_embed_aux { query.release(&w.h, ea.value) }
			delete(w.jq_embed_aux, a)
			for g in w.globals { query.release(&w.h, g) }
			delete(w.globals, a)
		case .Sq:
			free_sq_worker(w)
		}
	}
	delete(w.buf)
	free_worker_err_msgs(w)
	query.heap_destroy(&w.h)
	free(w, a)
}

@(private = "file", cold)
free_worker_err_msgs :: #force_no_inline proc(w: ^Query_Worker) {
	if len(w.err_msg) > 0 { delete(w.err_msg, w.alloc); w.err_msg = "" }
	if len(w.halt_msg) > 0 { delete(w.halt_msg, w.alloc); w.halt_msg = "" }
}

@(private)
session_reset_worker_errs :: #force_inline proc(w: ^Query_Worker) {
	w.out_count, w.last_falsy, w.has_halt, w.halt_code, w.nul_err, w.cancelled, w.err_not_string = 0, false, false, 0, false, false, false
	w.err_query_kind = .None
	if intrinsics.expect(len(w.err_msg) != 0 || len(w.halt_msg) != 0, false) {
		free_worker_err_msgs(w)
	}
}

session_acquire_worker :: proc(s: ^Query_Session) -> (^Query_Worker, bool) {
	sync.mutex_lock(&s.pool_lock)
	if len(s.free_workers) > 0 {
		w := pop(&s.free_workers)
		sync.mutex_unlock(&s.pool_lock)
		return w, true
	}
	sync.mutex_unlock(&s.pool_lock)
	return session_new_worker(s, s.locked_alloc)
}

session_release_worker :: proc(s: ^Query_Session, w: ^Query_Worker) {
	if w == nil { return }
	if w.has_ok_rec {
		sync.mutex_lock(&s.merge_lock)
		m := &s.merge
		if !m.has_last_rec || !order_key_lt(w.max_ok_key, m.last_rec_key) {
			m.has_last_rec, m.last_rec_key, m.last_was_err = true, w.max_ok_key, false
		}
		sync.mutex_unlock(&s.merge_lock)
		w.has_ok_rec = false
	}
	session_reset_worker_errs(w)
	if s.lang == .Sql && s.sql_prog != nil {
		sql.run_reset_groups(&w.sql_run)
		w.sql_run.parallel_limit_mode = false
		w.sql_run.parallel_limit_cap = 0
	}
	w.sql_reset_on_taint = false
	if s.hooks.worker_reset != nil {
		s.hooks.worker_reset(s.hooks.ctx, w)
	}
	sync.mutex_lock(&s.pool_lock)
	_, aerr := append(&s.free_workers, w)
	sync.mutex_unlock(&s.pool_lock)
	if aerr != nil {
		session_free_worker(w)
	}
}

@(private)
session_worker_hook_init :: proc(pctx: rawptr, _: int, _: runtime.Allocator) -> rawptr {
	p := (^Query_Worker)(pctx)
	if p == nil || p.session == nil { return nil }
	c, ok := session_acquire_worker(p.session)
	if !ok { return nil }
	c.sql_framed = p.sql_framed
	c.sql_reset_on_taint = !p.sql_framed
	c.sql_run.parallel_limit_mode = p.sql_run.parallel_limit_mode
	c.sql_run.parallel_limit_cap = p.sql_run.parallel_limit_cap
	c.sql_run.parallel_worker_emitted = 0
	c.sql_run.emitted_count = 0
	c.sql_run.seen_matched = 0
	c.sql_run.limit_reached = false
	c.sq_origin = p.sq_origin
	return c
}

@(private)
session_worker_hook_merge :: proc(pctx: rawptr, _: int, wctx: rawptr) -> engine.Exec_Error {
	parent := (^Query_Worker)(pctx)
	child := (^Query_Worker)(wctx)
	if parent == nil || child == nil || parent == child {
		return .None
	}
	if parent.session == nil || parent.session.lang != .Sql || parent.session.sql_prog == nil {
		return .None
	}
	end: query.Run_End
	if parent.sql_run.use_groups {
		end = sql.run_merge_groups(&parent.sql_run, &child.sql_run)
	} else if parent.sql_run.topk_cap > 0 {
		end = sql.run_merge_topk(&parent.sql_run, &child.sql_run)
	} else {
		return .None
	}
	if end != .Done {
		ee := finish_sql_run_end(parent, end, .None)
		session_merge_outcome(parent.session, parent, {file_idx = max(int), lo = max(u64), rec_idx = max(u64)}, ee, false)
		return ee
	}
	return .None
}

@(private)
session_worker_hook_fini :: proc(_: rawptr, _: int, wctx: rawptr) {
	if w := (^Query_Worker)(wctx); w != nil && w.session != nil {
		session_release_worker(w.session, w)
	}
}

@(private)
session_worker_hook_fallback :: proc(pctx: rawptr, discard_file_idx: int, discard_from_lo: u64) {
	if p := (^Query_Worker)(pctx); p != nil && p.session != nil {
		session_discard_from(p.session, discard_file_idx, discard_from_lo)
	}
}

@(private)
prepare_worker_doc :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> engine.Exec_Error {
	s := w.session
	w.h.tainted = false
	query.clear_error(&w.h)
	session_reset_worker_errs(w)
	if s.hooks.worker_prep != nil {
		if perr := s.hooks.worker_prep(s.hooks.ctx, w, doc, meta); perr != .None {
			return perr
		}
	}
	if perr := engine.postprocess_xml_doc(doc, .Schema if s.xml_schema_desc != nil else .Auto, s.xml_schema_desc, s.with_attrs, w.alloc); perr != nil {
		w.err_msg = strings.clone("document postprocessing failed", w.alloc)
		return .No_Memory if perr == runtime.Allocator_Error.Out_Of_Memory else .Failed
	}
	return .None
}

@(private)
run_session_pred :: proc(
	s: ^Query_Session,
	has_prog: bool,
	doc: ^tape.Document,
	meta: engine.Record_Meta,
	eval_fn: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> (bool, engine.Exec_Error),
) -> (matched: bool, err: engine.Exec_Error) {
	if s == nil || !has_prog { return false, .Unsupported }
	w, ok := session_acquire_worker(s)
	if !ok { return false, .No_Memory }
	defer session_release_worker(s, w)
	return eval_fn(w, doc, meta)
}

@(private)
open_worker_doc :: proc(
	w: ^Query_Worker,
	doc: ^tape.Document,
	meta: engine.Record_Meta,
	track_last: bool,
	empty_val := query.NULL,
) -> (inp: query.Value, release_inp: bool, err: engine.Exec_Error) {
	s := w.session
	if perr := prepare_worker_doc(w, doc, meta); perr != .None {
		session_merge_outcome(s, w, order_key_of(meta), perr, track_last)
		return empty_val, false, perr
	}
	if doc != nil && len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&w.h, doc^, owned = false)
		if st != .Ok {
			return empty_val, false, doc_value_fail(s, w, order_key_of(meta), track_last)
		}
		return inp, true, .None
	}
	return empty_val, false, .None
}
