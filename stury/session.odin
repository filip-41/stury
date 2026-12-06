package stury

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:jq"
import "stury:jsonpath"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/rules"
import "stury:sql"

// Unified parallel-capable query session and worker pool shared by `stury` library calls and `cli`.
// Owns compiled sub-programs (`each`/`pred`/`tail`/`stream`), `sql.Shared_Join_Cache`, `engine.Aux_Set`,
// worker pool (`acquire`/`release`), deterministic `Order_Key` merge state, and `eval_*` callbacks.
// Zero `core:os`, zero `context.temp_allocator`, freestanding-Wasm clean.

@(private = "package")
Query_Lang :: enum u8 {
	Jq,
	Jsonpath,
	Sql,
}

Order_Key :: struct {
	file_idx: int,
	lo:       u64,
	rec_idx:  u64,
}

order_key_lt :: #force_inline proc "contextless" (a, b: Order_Key) -> bool {
	if a.file_idx != b.file_idx { return a.file_idx < b.file_idx }
	if a.lo != b.lo { return a.lo < b.lo }
	return a.rec_idx < b.rec_idx
}

order_key_of :: #force_inline proc "contextless" (meta: engine.Record_Meta) -> Order_Key {
	return {file_idx = meta.file_index, lo = meta.lo, rec_idx = meta.record_index}
}

@(private = "package")
Session_Var_Kind :: enum u8 {
	Text,
	Document,
	Doc_List,
}

// Preloaded named variable binding (caller owns underlying buffers/documents).
Session_Var :: struct {
	name:     string,
	kind:     Session_Var_Kind,
	text:     string,
	doc:      tape.Document,
	has_doc:  bool,
	doc_list: []tape.Document,
}

// Preloaded positional argument binding (caller owns underlying buffers/documents).
Session_Pos :: struct {
	text:    string,
	is_doc:  bool,
	doc:     tape.Document,
	has_doc: bool,
}

@(private = "package")
Session_Merge :: struct {
	total_emitted:  u64,
	has_last:       bool,
	last_key:       Order_Key,
	last_falsy:     bool,
	has_last_rec:   bool,
	last_rec_key:   Order_Key,
	last_rec_hi:    u64,
	last_was_err:   bool,
	has_err:        bool,
	err_key:        Order_Key,
	err_kind:       engine.Exec_Error,
	err_query_kind: Query_Error,
	read_err:       tape.Error,
	halt_code:      int,
	err_msg:        string,
	halt_msg:       string,
	nul_err:        bool,
	cancelled:      bool,
}

// Caller-injected extension hooks for custom output rendering, jq host hooks, per-doc prep,
// non-fatal per-record error recovery, and parallel wave fallback notifications.
Session_Hooks :: struct {
	ctx:           rawptr,
	value_emit:    proc(ctx: rawptr, w: ^Query_Worker, v: query.Value, meta: engine.Record_Meta, emit: engine.Emitter, norm_path: string, allow_tabular: bool, compact_override: bool) -> engine.Exec_Error,
	worker_setup:  proc(ctx: rawptr, w: ^Query_Worker) -> bool,
	worker_drop:   proc(ctx: rawptr, w: ^Query_Worker),
	worker_reset:  proc(ctx: rawptr, w: ^Query_Worker),
	worker_prep:   proc(ctx: rawptr, w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> engine.Exec_Error,
	on_record_err: proc(ctx: rawptr, w: ^Query_Worker, meta: engine.Record_Meta, count_e: bool) -> bool,
	post_eval:     proc(ctx: rawptr, w: ^Query_Worker, was_unwritten: bool, ee: ^engine.Exec_Error),
	pre_eval_mark: proc(ctx: rawptr, w: ^Query_Worker) -> bool,
	on_fallback:   proc(ctx: rawptr, discard_file_idx: int, discard_from_lo: u64),
	on_bad_record: engine.Bad_Record_Proc,
	bad_ctx:       rawptr,
}

@(private = "package")
Session_Config :: struct {
	budget:            tape.Budget,
	budget_alloc:      runtime.Allocator,
	budget_exceeded:   ^i32,
	cancel:            ^u32,
	want_paths:        bool,
	track_exit_status: bool,
	needs_overlay:     bool,
	need_stream_prog:  bool,
	fast_json:         engine.Fast_Json_Mode,
	build_config:      string,
	env_entries:       []string,
	vars:              []Session_Var,
	pos:               []Session_Pos,
	embed_host:        ^query.Embed_Host,
	xml_schema_desc:   ^rules.Description,
	hooks:             Session_Hooks,
}

// Unified immutable-after-init shared session for jq, JSONPath, and SQL queries.
Query_Session :: struct {
	lang:              Query_Lang,
	jp_prog:           ^jsonpath.Program,
	sql_prog:          ^sql.Program,
	main_prog:         ^jq.Program,
	ident_prog:        ^jq.Program,
	stream_prog:       ^jq.Program,
	each_prog:         ^jq.Program,
	pred_prog:         ^jq.Program,
	tail_prog:         ^jq.Program,
	used_globals:      []bool,
	ident_main:        bool,
	needs_overlay:     bool,
	need_record_index: bool,
	serial_flags:      jq.Serial_Flags,
	collect_each:      bool,
	fast_json:         engine.Fast_Json_Mode,
	want_paths:        bool,
	track_exit_status: bool,
	budget:            tape.Budget,
	budget_exceeded:   ^i32,
	cancel:            ^u32,
	build_config:      string,
	env_entries:       []string,
	vars:              []Session_Var,
	pos:               []Session_Pos,
	default_host:      query.Embed_Host,
	has_default_host:  bool,
	aux_set:           engine.Aux_Set,
	has_aux:           bool,
	sql_shared_joins:  ^sql.Shared_Join_Cache,
	xml_schema_desc:   ^rules.Description,
	hooks:             Session_Hooks,
	serial_worker:     ^Query_Worker,
	alloc:             runtime.Allocator,
	alloc_guard:       hook.Locked_Allocator,
	locked_alloc:      runtime.Allocator,
	budget_alloc:      runtime.Allocator,
	pool_lock:         sync.Mutex,
	free_workers:      [dynamic]^Query_Worker,
	merge_lock:        sync.Mutex,
	merge:             Session_Merge,
	had_any_err:       i32,
	init_oom:          bool,
}

@(private = "file")
Jq_Eval_Bridge :: struct {
	w:                ^Query_Worker,
	meta:             engine.Record_Meta,
	emit:             engine.Emitter,
	allow_tabular:    bool,
	compact_override: bool,
	err:              engine.Exec_Error,
}

@(private = "file")
Jp_Eval_Bridge :: struct {
	w:    ^Query_Worker,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	err:  engine.Exec_Error,
}

@(private = "file")
Sql_Eval_Bridge :: struct {
	w:    ^Query_Worker,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	err:  engine.Exec_Error,
}

// Unified per-worker evaluation state for jq, JSONPath, and SQL.
Query_Worker :: struct {
	session:            ^Query_Session,
	h:                  query.Heap,
	hooks:              jq.Hooks,
	embed_host:         query.Embed_Host,
	run:                jq.Run,
	each_run:           jq.Run,
	pred_run:           jq.Run,
	jp_run:             jsonpath.Run,
	sql_run:            sql.Run,
	sql_aux:            []sql.Aux_Table,
	sql_params:         []query.Embed_Var,
	jq_embed_aux:       []query.Embed_Var,
	sql_framed:         bool,
	sql_reset_on_taint: bool,
	has_each_run:       bool,
	has_pred_run:       bool,
	globals:            []query.Value,
	buf:                [dynamic]u8,
	jq_bridge:          Jq_Eval_Bridge,
	jp_bridge:          Jp_Eval_Bridge,
	sql_bridge:         Sql_Eval_Bridge,
	user_data:          rawptr,
	err_msg:            string,
	err_query_kind:     Query_Error,
	halt_msg:           string,
	has_halt:           bool,
	halt_code:          int,
	last_falsy:         bool,
	out_count:          u64,
	has_ok_rec:         bool,
	max_ok_key:         Order_Key,
	nul_err:            bool,
	cancelled:          bool,
	is_exclusive:       bool,
	alloc:              runtime.Allocator,
}

sql_uses_main_input :: proc "contextless" (prog: ^Sql_Program) -> bool {
	return sql.uses_main_input(prog)
}

sql_plan_for_framing :: proc "contextless" (prog: ^Sql_Program, framed: bool) -> ^query.Plan {
	return sql.plan_for_framing(prog, framed)
}

sql_is_parallel_pipeline :: proc(prog: ^Sql_Program) -> bool {
	return sql.is_parallel_algebraic_group(prog) || sql.is_parallel_stream_limit(prog)
}

@(private = "file")
is_budget_exceeded :: #force_inline proc "contextless" (s: ^Query_Session) -> bool {
	return s != nil && s.budget_exceeded != nil && intrinsics.atomic_load_explicit(s.budget_exceeded, .Relaxed) != 0
}

@(private = "file")
session_init_common :: proc(s: ^Query_Session, lang: Query_Lang, cfg: Session_Config, alloc: runtime.Allocator) {
	s^ = {
		lang              = lang,
		budget            = cfg.budget,
		budget_exceeded   = cfg.budget_exceeded,
		cancel            = cfg.cancel,
		want_paths        = cfg.want_paths,
		track_exit_status = cfg.track_exit_status,
		needs_overlay     = cfg.needs_overlay,
		fast_json         = cfg.fast_json,
		build_config      = cfg.build_config,
		env_entries       = cfg.env_entries,
		vars              = cfg.vars,
		pos               = cfg.pos,
		xml_schema_desc   = cfg.xml_schema_desc,
		hooks             = cfg.hooks,
		alloc             = alloc,
	}
	if cfg.embed_host != nil {
		s.default_host = cfg.embed_host^
		s.has_default_host = true
	}
	hook.locked_allocator_init(&s.alloc_guard, alloc)
	s.locked_alloc = hook.locked_allocator(&s.alloc_guard)
	s.budget_alloc = cfg.budget_alloc if cfg.budget_alloc.procedure != nil else s.locked_alloc
	s.free_workers = make([dynamic]^Query_Worker, s.locked_alloc)
}

session_init_jq :: proc(s: ^Query_Session, prog: ^jq.Program, plan: ^jq.Plan, cfg: Session_Config, alloc: runtime.Allocator) {
	session_init_common(s, .Jq, cfg, alloc)
	s.main_prog = prog
	if len(prog.globals) > 0 {
		s.used_globals = jq.used_globals_of(prog, alloc)
		if len(s.used_globals) == 0 {
			s.init_oom = true
			return
		}
	}
	s.ident_main = jq.is_identity(prog)
	if plan != nil {
		s.needs_overlay = cfg.needs_overlay || plan.main.facts
		s.need_record_index = .Position in plan.serial
		s.serial_flags = plan.serial
		s.collect_each = plan.hints.split.kind == .Collect
	}
	clone_body :: proc(s: ^Query_Session, base: ^jq.Program, body: $T, a: runtime.Allocator) -> ^jq.Program {
		p, err := new_clone(base^, a)
		if err != nil || p == nil {
			s.init_oom = true
			return nil
		}
		p.body = body
		return p
	}
	if cfg.need_stream_prog {
		if sp, serrs := jq.compile("tostream", {}, alloc); len(serrs) == 0 && sp != nil {
			s.stream_prog = sp
		} else {
			if sp == nil { s.init_oom = true }
			jq.destroy_program(sp)
		}
	}
	if plan != nil {
		sp_h := &plan.hints.split
		if ((sp_h.kind == .Stream || sp_h.kind == .Collect) && !sp_h.has_each) || (sp_h.kind == .Collect && (!sp_h.has_tail || plan.tail_body == nil)) {
			if ip, ierrs := jq.compile(".", {}, alloc); len(ierrs) == 0 && ip != nil {
				s.ident_prog = ip
			} else {
				if ip == nil { s.init_oom = true }
				jq.destroy_program(ip)
			}
		}
		if (sp_h.kind == .Stream || sp_h.kind == .Collect || (sp_h.kind == .Length && sp_h.has_each)) && (!sp_h.has_each || plan.each_body != nil) {
			if sp_h.has_each {
				s.each_prog = clone_body(s, prog, plan.each_body, alloc)
			} else if s.ident_prog != nil {
				if ep, eerr := new_clone(s.ident_prog^, alloc); eerr == nil && ep != nil {
					s.each_prog = ep
				} else {
					s.init_oom = true
				}
			}
		}
		if sp_h.kind == .Collect {
			if sp_h.has_tail && plan.tail_body != nil {
				s.tail_prog = clone_body(s, prog, plan.tail_body, alloc)
			} else if s.ident_prog != nil {
				if tp, terr := new_clone(s.ident_prog^, alloc); terr == nil && tp != nil {
					s.tail_prog = tp
				} else {
					s.init_oom = true
				}
			}
		}
		if plan.hints.conditional.active && plan.hints.conditional.cmp.op == .None && plan.pred_body != nil {
			s.pred_prog = clone_body(s, prog, plan.pred_body, alloc)
		}
	}
}

session_init_jsonpath :: proc(s: ^Query_Session, prog: ^Jsonpath_Program, cfg: Session_Config, alloc: runtime.Allocator) {
	session_init_common(s, .Jsonpath, cfg, alloc)
	s.jp_prog = prog
}

session_init_sql :: proc(s: ^Query_Session, prog: ^Sql_Program, cfg: Session_Config, alloc: runtime.Allocator) {
	session_init_common(s, .Sql, cfg, alloc)
	s.sql_prog = prog
}

session_destroy :: proc(s: ^Query_Session) {
	if s == nil { return }
	a := s.alloc
	for w in s.free_workers {
		session_free_worker(w)
	}
	delete(s.free_workers)
	if s.sql_shared_joins != nil {
		sql.shared_join_cache_destroy(s.sql_shared_joins)
	}
	if s.has_aux {
		engine.destroy_aux_set(&s.aux_set)
	}
	if s.merge.err_msg != "" {
		delete(s.merge.err_msg, s.locked_alloc)
	}
	if s.merge.halt_msg != "" {
		delete(s.merge.halt_msg, s.locked_alloc)
	}
	free(s.each_prog, a)
	free(s.pred_prog, a)
	free(s.tail_prog, a)
	jq.destroy_program(s.stream_prog)
	jq.destroy_program(s.ident_prog)
	delete(s.used_globals, a)
	s^ = {}
}

session_build_sql_join_cache :: proc(s: ^Query_Session, alloc: runtime.Allocator) {
	if s == nil || s.lang != .Sql || s.sql_prog == nil || !s.has_aux || len(s.aux_set.bindings) == 0 {
		return
	}
	load_aux :: proc(ctx: rawptr, h: ^query.Heap, a: runtime.Allocator) -> ([]sql.Aux_Table, bool) {
		aset := (^engine.Aux_Set)(ctx)
		tbls, terr := make([]sql.Aux_Table, len(aset.bindings), a)
		if terr != nil {
			return nil, false
		}
		for &b, i in aset.bindings {
			v, vs := engine.aux_binding_to_value(&b, h)
			if vs != .Ok {
				for j in 0 ..< i { query.release(h, tbls[j].value) }
				delete(tbls, a)
				return nil, false
			}
			tbls[i] = {name = b.name, value = v}
		}
		return tbls, true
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

@(private = "file")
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
	if len(prog.globals) == 0 {
		return nil, true
	}
	globals, gerr := make([]query.Value, len(prog.globals), alloc)
	if gerr != nil { return nil, false }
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
	} else if global_needed(s.used_globals, 0) && len(s.env_entries) == 0 && s.build_config != "" {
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
	need_prog_args := len(prog.globals) > 1 && global_needed(s.used_globals, 1)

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
				if ex, _ := query.member(h, named_obj, pv.name); ex.kind == .Absent {
					if ks, kok := query.text_value(h, pv.name); kok == .Ok {
						_ = query.object_put(h, &named_obj, ks, query.retain(val))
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
		if k1, s1 := query.text_value(h, "positional"); s1 == .Ok { _ = query.object_put(h, &args_obj, k1, query.retain(prog_args)) }
		if k2, s2 := query.text_value(h, "named"); s2 == .Ok { _ = query.object_put(h, &args_obj, k2, query.retain(named_obj)) }
		query.release(h, globals[args_slot])
		globals[args_slot] = args_obj
	}
	if build_cfg_slot >= 0 && s.build_config != "" && !has_session_var(s.vars, "JQ_BUILD_CONFIGURATION") {
		if bv, bs := query.text_value(h, s.build_config); bs == .Ok {
			query.release(h, globals[build_cfg_slot])
			globals[build_cfg_slot] = bv
		}
	}
	ok = true
	return globals, true
}

session_new_worker :: proc(s: ^Query_Session, alloc: runtime.Allocator, exclusive: bool) -> (^Query_Worker, bool) {
	if s == nil || s.init_oom || is_budget_exceeded(s) { return nil, false }
	w, werr := new(Query_Worker, alloc)
	if werr != nil || w == nil { return nil, false }
	buf, berr := make([dynamic]u8, 0, 256, alloc)
	if berr != nil {
		free(w, alloc)
		return nil, false
	}
	w^ = {
		session      = s,
		buf          = buf,
		is_exclusive = exclusive,
		alloc        = alloc,
	}
	heap_alloc := s.budget_alloc if s.budget_alloc.procedure != nil else alloc
	query.heap_init(&w.h, heap_alloc, memory_limit = s.budget.memory, depth = clamp_depth(s.budget.depth))

	w.hooks = {
		data       = w,
		markup     = engine.markup_hook,
		parse_json = engine.parse_json_hook,
	}
	if s.has_default_host {
		w.embed_host = s.default_host
	} else {
		w.embed_host = {parse_json = engine.parse_json_hook}
	}

	cleanup_base :: proc(w: ^Query_Worker, s: ^Query_Session, alloc: runtime.Allocator) {
		if s.hooks.worker_drop != nil {
			s.hooks.worker_drop(s.hooks.ctx, w)
		}
		delete(w.buf)
		query.heap_destroy(&w.h)
		free(w, alloc)
	}

	if s.hooks.worker_setup != nil {
		if !s.hooks.worker_setup(s.hooks.ctx, w) {
			delete(w.buf)
			query.heap_destroy(&w.h)
			free(w, alloc)
			return nil, false
		}
	}

	switch s.lang {
	case .Jsonpath:
		jsonpath.run_init(&w.jp_run, s.jp_prog, &w.h, {want_paths = s.want_paths, budget = s.budget})
		return w, true

	case .Sql:
		if len(s.vars) > 0 {
			params, perr := make([]query.Embed_Var, len(s.vars), alloc)
			if perr != nil {
				cleanup_base(w, s, alloc)
				return nil, false
			}
			for pv, i in s.vars {
				val, st := session_var_to_value(&w.h, pv)
				if st != .Ok {
					for j in 0 ..< i { query.release(&w.h, params[j].value) }
					delete(params, alloc)
					cleanup_base(w, s, alloc)
					return nil, false
				}
				params[i] = {name = pv.name, value = val}
			}
			w.sql_params = params
		}
		if s.has_aux && len(s.aux_set.bindings) > 0 {
			tbls, terr := make([]sql.Aux_Table, len(s.aux_set.bindings), alloc)
			if terr != nil {
				for p in w.sql_params { query.release(&w.h, p.value) }
				delete(w.sql_params, alloc)
				cleanup_base(w, s, alloc)
				return nil, false
			}
			for &b, i in s.aux_set.bindings {
				v, vs := engine.aux_binding_to_value(&b, &w.h)
				if vs != .Ok {
					for j in 0 ..< i { query.release(&w.h, tbls[j].value) }
					delete(tbls, alloc)
					for p in w.sql_params { query.release(&w.h, p.value) }
					delete(w.sql_params, alloc)
					cleanup_base(w, s, alloc)
					return nil, false
				}
				tbls[i] = {name = b.name, value = v}
			}
			w.sql_aux = tbls
		}
		if end := sql.run_init(&w.sql_run, s.sql_prog, &w.h, w.sql_aux, {
			budget       = s.budget,
			params       = w.sql_params,
			shared_joins = s.sql_shared_joins,
			cancel       = s.cancel,
			embed_host   = &w.embed_host,
		}); end != .Done {
			msg := sql.run_error_message(&w.sql_run)
			sync.mutex_lock(&s.merge_lock)
			if !s.merge.has_err {
				s.merge.has_err = true
				s.merge.err_kind = .Failed
				s.merge.err_query_kind = .Exceeded if end == .Exceeded else .Failed
				if msg != "" {
					s.merge.err_msg = strings.clone(msg, s.locked_alloc)
				}
			}
			sync.mutex_unlock(&s.merge_lock)
			sql.run_destroy(&w.sql_run)
			for a in w.sql_aux { query.release(&w.h, a.value) }
			delete(w.sql_aux, alloc)
			for p in w.sql_params { query.release(&w.h, p.value) }
			delete(w.sql_params, alloc)
			cleanup_base(w, s, alloc)
			return nil, false
		}
		return w, true

	case .Jq:
		globs, gok := session_build_globals(&w.h, s.main_prog, s, alloc)
		if !gok {
			cleanup_base(w, s, alloc)
			return nil, false
		}
		w.globals = globs
		if s.has_aux && len(s.aux_set.bindings) > 0 && (len(s.main_prog.embeds) > 0 || (s.tail_prog != nil && len(s.tail_prog.embeds) > 0)) {
			eaux, earr_err := make([]query.Embed_Var, len(s.aux_set.bindings), alloc)
			if earr_err != nil {
				for g in w.globals { query.release(&w.h, g) }
				delete(w.globals, alloc)
				cleanup_base(w, s, alloc)
				return nil, false
			}
			for &b, i in s.aux_set.bindings {
				v, vs := engine.aux_binding_to_value(&b, &w.h)
				if vs != .Ok {
					for j in 0 ..< i { query.release(&w.h, eaux[j].value) }
					delete(eaux, alloc)
					for g in w.globals { query.release(&w.h, g) }
					delete(w.globals, alloc)
					cleanup_base(w, s, alloc)
					return nil, false
				}
				eaux[i] = {name = b.name, value = v, is_aux = true}
			}
			w.jq_embed_aux = eaux
		}
		steps := int(min(s.budget.steps, u64(max(int))))
		jq_ropts := jq.Run_Options{hooks = &w.hooks, steps = steps, cancel = s.cancel, embed_vars = w.jq_embed_aux}
		jq.run_init(&w.run, s.main_prog, &w.h, globs, jq_ropts)
		if s.each_prog != nil {
			jq.run_init(&w.each_run, s.each_prog, &w.h, globs, jq_ropts)
			w.has_each_run = true
		}
		if s.pred_prog != nil {
			jq.run_init(&w.pred_run, s.pred_prog, &w.h, globs, jq_ropts)
			w.has_pred_run = true
		}
		return w, true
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
			for aux_t in w.sql_aux { query.release(&w.h, aux_t.value) }
			delete(w.sql_aux, a)
			for p in w.sql_params { query.release(&w.h, p.value) }
			delete(w.sql_params, a)
		case .Jq:
			if w.has_each_run { jq.run_destroy(&w.each_run) }
			if w.has_pred_run { jq.run_destroy(&w.pred_run) }
			jq.run_destroy(&w.run)
			for ea in w.jq_embed_aux { query.release(&w.h, ea.value) }
			delete(w.jq_embed_aux, a)
			for g in w.globals { query.release(&w.h, g) }
			delete(w.globals, a)
		}
	}
	delete(w.buf)
	if w.err_msg != "" { delete(w.err_msg, a) }
	if w.halt_msg != "" { delete(w.halt_msg, a) }
	query.heap_destroy(&w.h)
	free(w, a)
}

@(private = "package")
session_reset_worker_errs :: #force_inline proc(w: ^Query_Worker) {
	w.out_count, w.last_falsy, w.has_halt, w.halt_code, w.nul_err, w.cancelled = 0, false, false, 0, false, false
	w.err_query_kind = .None
	if w.err_msg != "" { delete(w.err_msg, w.alloc); w.err_msg = "" }
	if w.halt_msg != "" { delete(w.halt_msg, w.alloc); w.halt_msg = "" }
}

@(private = "package")
session_acquire_worker :: proc(s: ^Query_Session) -> (^Query_Worker, bool) {
	sync.mutex_lock(&s.pool_lock)
	if len(s.free_workers) > 0 {
		w := pop(&s.free_workers)
		sync.mutex_unlock(&s.pool_lock)
		return w, true
	}
	sync.mutex_unlock(&s.pool_lock)
	return session_new_worker(s, s.locked_alloc, true)
}

@(private = "package")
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
	if s.lang == .Sql && s.sql_prog != nil && (sql.is_parallel_algebraic_group(s.sql_prog) || sql.is_parallel_stream_limit(s.sql_prog)) {
		sql.run_reset_groups(&w.sql_run)
		w.sql_run.parallel_limit_mode = false
		w.sql_run.parallel_limit_cap = 0
	}
	w.sql_reset_on_taint = false
	if s.hooks.worker_reset != nil {
		s.hooks.worker_reset(s.hooks.ctx, w)
	}
	sync.mutex_guard(&s.pool_lock)
	append(&s.free_workers, w)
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
	end := sql.run_merge_groups(&parent.sql_run, &child.sql_run)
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

@(private = "package")
session_discard_from :: proc(s: ^Query_Session, discard_file_idx: int, discard_from_lo: u64) {
	if s == nil { return }
	cutoff := Order_Key{file_idx = discard_file_idx, lo = discard_from_lo, rec_idx = 0}
	sync.mutex_lock(&s.merge_lock)
	m := &s.merge
	if discard_file_idx == 0 && discard_from_lo == 0 {
		if m.err_msg != "" { delete(m.err_msg, s.locked_alloc) }
		if m.halt_msg != "" { delete(m.halt_msg, s.locked_alloc) }
		m^ = {}
		sync.atomic_store(&s.had_any_err, 0)
	} else {
		if m.has_err && !order_key_lt(m.err_key, cutoff) {
			if m.err_msg != "" { delete(m.err_msg, s.locked_alloc); m.err_msg = "" }
			if m.halt_msg != "" { delete(m.halt_msg, s.locked_alloc); m.halt_msg = "" }
			m.has_err, m.err_kind, m.err_query_kind, m.read_err, m.halt_code = false, .None, .None, nil, 0
		}
		if m.has_last && !order_key_lt(m.last_key, cutoff) {
			m.has_last, m.last_falsy = false, false
		}
		if m.has_last_rec && !order_key_lt(m.last_rec_key, cutoff) {
			m.has_last_rec, m.last_was_err, m.last_rec_hi = false, false, 0
		}
	}
	if s.serial_worker != nil && s.serial_worker.has_ok_rec && !order_key_lt(s.serial_worker.max_ok_key, cutoff) {
		s.serial_worker.has_ok_rec = false
	}
	sync.mutex_unlock(&s.merge_lock)
	if s.hooks.on_fallback != nil {
		s.hooks.on_fallback(s.hooks.ctx, discard_file_idx, discard_from_lo)
	}
}

@(private)
session_worker_hook_fallback :: proc(pctx: rawptr, discard_file_idx: int, discard_from_lo: u64) {
	if p := (^Query_Worker)(pctx); p != nil && p.session != nil {
		session_discard_from(p.session, discard_file_idx, discard_from_lo)
	}
}

session_merge_outcome :: proc(s: ^Query_Session, w: ^Query_Worker, key: Order_Key, ee: engine.Exec_Error, count_e := true, rec_failed := false, rec_hi: u64 = 0) {
	if ee == .Tainted { return }
	sync.mutex_guard(&s.merge_lock)
	m := &s.merge
	if count_e {
		if !m.has_last_rec || !order_key_lt(key, m.last_rec_key) {
			m.has_last_rec, m.last_rec_key, m.last_rec_hi, m.last_was_err = true, key, rec_hi, rec_failed
		}
		if w.out_count > 0 {
			m.total_emitted += w.out_count
			if !m.has_last || !order_key_lt(key, m.last_key) {
				m.has_last, m.last_key, m.last_falsy = true, key, w.last_falsy
			}
		}
	}
	if w.nul_err { m.nul_err = true }
	if w.cancelled { m.cancelled = true }
	if ee != .None && ee != .Stopped && (!m.has_err || order_key_lt(key, m.err_key)) {
		m.has_err, m.err_key, m.err_kind, m.err_query_kind = true, key, ee, w.err_query_kind
		if m.err_msg != "" { delete(m.err_msg, s.locked_alloc); m.err_msg = "" }
		if w.err_msg != "" { m.err_msg = strings.clone(w.err_msg, s.locked_alloc) }
		if m.halt_msg != "" { delete(m.halt_msg, s.locked_alloc); m.halt_msg = "" }
		if w.halt_msg != "" { m.halt_msg = strings.clone(w.halt_msg, s.locked_alloc) }
		if w.has_halt { m.halt_code = w.halt_code }
	}
}

session_format_halt_text :: proc(h: ^query.Heap, hs: jq.Halt_State, alloc: runtime.Allocator, too_deep := "<too deep>") -> string {
	if hs.value.kind == .Absent || hs.value.kind == .Null { return "" }
	if query.type_of(hs.value) == .String {
		return strings.clone(query.text_of(hs.value), alloc)
	}
	buf := make([dynamic]u8, 0, 64, alloc)
	defer delete(buf)
	_ = query.write_json(h, &buf, hs.value, {double = jq.jq_double, too_deep = too_deep})
	append(&buf, '\n')
	return strings.clone(string(buf[:]), alloc)
}

@(private = "package")
emit_compact_json_value :: proc(w: ^Query_Worker, v: query.Value, emit: engine.Emitter) -> engine.Exec_Error {
	clear(&w.buf)
	if query.write_json(&w.h, &w.buf, v) != .Ok {
		e := query.take_error(&w.h)
		defer query.destroy_error(&w.h, &e)
		if e.kind == .Memory {
			if w.session != nil && w.session.budget.memory > 0 {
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
	if !engine.emit_bytes(emit, w.buf[:]) {
		return .Stopped
	}
	return .None
}

@(private = "file")
emit_session_value :: proc(
	w: ^Query_Worker,
	v: query.Value,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	norm_path := "",
	allow_tabular := true,
	compact_override := false,
) -> engine.Exec_Error {
	s := w.session
	if s != nil && s.hooks.value_emit != nil {
		return s.hooks.value_emit(s.hooks.ctx, w, v, meta, emit, norm_path, allow_tabular, compact_override)
	}
	return emit_compact_json_value(w, v, emit)
}

@(private = "file")
finish_jq_end :: proc(w: ^Query_Worker, run_ptr: ^jq.Run, end: jq.Run_End) -> engine.Exec_Error {
	if jq.run_cancelled(run_ptr) {
		w.cancelled = true
		w.err_query_kind = .Stopped
		return .Stopped
	}
	if w.h.tainted || end == .Tainted { return .Tainted }
	switch end {
	case .Done:    return .None
	case .Stopped: return .Stopped
	case .Tainted: return .Tainted
	case .Halted:
		hs := jq.run_halt(run_ptr)
		w.has_halt, w.halt_code = true, hs.code
		w.err_query_kind = .Halted
		if msg := session_format_halt_text(&w.h, hs, w.alloc); msg != "" {
			if w.halt_msg != "" { delete(w.halt_msg, w.alloc) }
			w.halt_msg = msg
		}
		return .Halted
	case .Failed:
		e := query.take_error(&w.h)
		defer query.destroy_error(&w.h, &e)
		s := w.session
		if e.kind == .Memory || is_budget_exceeded(s) {
			w.err_query_kind = .Exceeded if (s != nil && s.budget.memory > 0) else .No_Memory
			return .No_Memory
		}
		if e.kind == .Budget || e.kind == .Depth {
			w.err_query_kind = .Exceeded
		} else {
			w.err_query_kind = .Failed
		}
		if w.err_msg != "" { delete(w.err_msg, w.alloc); w.err_msg = "" }
		w.err_msg = jq.error_message(&w.h, &e, w.alloc)
		return .Failed
	}
	return .None
}

session_run_jq_value :: proc(
	w: ^Query_Worker,
	run_ptr: ^jq.Run,
	inp: query.Value,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	allow_tabular := true,
	compact_override := false,
) -> engine.Exec_Error {
	session_reset_worker_errs(w)
	w.jq_bridge = {w = w, meta = meta, emit = emit, allow_tabular = allow_tabular, compact_override = compact_override}
	defer w.jq_bridge = {}
	end := jq.run_value(run_ptr, inp, proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		b := (^Jq_Eval_Bridge)(d)
		defer query.release(h, v)
		vt := query.type_of(v)
		b.w.out_count += 1
		b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
		if err := emit_session_value(b.w, v, b.meta, b.emit, "", b.allow_tabular, b.compact_override); err != .None {
			b.err = err
			return false
		}
		return true
	}, &w.jq_bridge)
	if w.jq_bridge.err != .None { return w.jq_bridge.err }
	return finish_jq_end(w, run_ptr, end)
}

@(private = "file")
prepare_worker_doc :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta) -> (cur_w: ^Query_Worker, acquired: bool, err: engine.Exec_Error) {
	s := w.session
	cur_w = w
	if !w.is_exclusive {
		cw, ok := session_acquire_worker(s)
		if !ok { return nil, false, .No_Memory }
		cur_w, acquired = cw, true
	}
	cur_w.h.tainted = false
	query.clear_error(&cur_w.h)
	session_reset_worker_errs(cur_w)
	if s.hooks.worker_prep != nil {
		if perr := s.hooks.worker_prep(s.hooks.ctx, cur_w, doc, meta); perr != .None {
			return cur_w, acquired, perr
		}
	}
	if doc != nil && len(doc.nodes) > 0 && s.xml_schema_desc != nil && doc.format != nil && doc.format.id == tape.FORMAT_ID_XML {
		if nerr := engine.apply_xml_arrays(doc, .Schema, s.xml_schema_desc, cur_w.alloc); nerr != nil {
			cur_w.err_msg = strings.clone("XML array normalization failed", cur_w.alloc)
			return cur_w, acquired, .Failed
		}
	}
	return cur_w, acquired, .None
}

@(private = "file")
eval_jq_with :: proc(w: ^Query_Worker, use_each: bool, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }

	count_e := !(use_each && s.collect_each)
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, count_e)
		return perr
	}
	run_ptr := &cur_w.each_run if (use_each && cur_w.has_each_run) else &cur_w.run
	compact_ovr := use_each && s.collect_each
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, cur_w) if s.hooks.pre_eval_mark != nil else false

	ee: engine.Exec_Error
	if len(doc.nodes) == 0 {
		ee = session_run_jq_value(cur_w, run_ptr, query.NULL, meta, emit, count_e, compact_ovr)
	} else if !use_each && s.needs_overlay && doc.partial == nil {
		inp, _, ost := query.overlay_from_doc(&cur_w.h, doc^, doc_owned = false)
		if ost != .Ok {
			cur_w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
			ee = .No_Memory if s.budget.memory == 0 else .Failed
		} else {
			_ = query.retain(inp)
			ee = session_run_jq_value(cur_w, run_ptr, inp, meta, emit, count_e, compact_ovr)
			query.release(&cur_w.h, inp)
		}
	} else {
		inp, st := query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok {
			cur_w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
			ee = .No_Memory if s.budget.memory == 0 else .Failed
		} else {
			ee = session_run_jq_value(cur_w, run_ptr, inp, meta, emit, count_e, compact_ovr)
		}
	}
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, cur_w, was_unwritten, &ee)
	}
	if ee == .Failed && !use_each && s.lang == .Jq && s.hooks.on_record_err != nil {
		if s.hooks.on_record_err(s.hooks.ctx, cur_w, meta, count_e) {
			return .None
		}
	}
	if ee == .None && count_e {
		ok_key := order_key_of(meta)
		if !cur_w.has_ok_rec || !order_key_lt(ok_key, cur_w.max_ok_key) {
			cur_w.has_ok_rec, cur_w.max_ok_key = true, ok_key
		}
	}
	if !((ee == .None || ee == .Stopped) && !s.track_exit_status && !cur_w.nul_err && !cur_w.cancelled && sync.atomic_load(&s.had_any_err) == 0) {
		session_merge_outcome(s, cur_w, order_key_of(meta), ee, count_e, rec_failed = false)
	}
	return ee
}

@(private = "package")
session_eval_jq_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_jq_with(w, false, doc, meta, emit) if w != nil else .No_Memory
}

@(private = "package")
session_eval_jq_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	return eval_jq_with(w, true, doc, meta, emit) if w != nil else .No_Memory
}

@(private = "package")
session_eval_jq_each_count :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (count: u64, err: engine.Exec_Error) {
	w := (^Query_Worker)(ctx)
	if w == nil { return 0, .No_Memory }
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return 0, perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, false)
		return 0, perr
	}
	inp := query.NULL
	if len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&cur_w.h, doc^, owned = false)
		if st != .Ok { return 0, .Failed }
	}
	run_ptr := &cur_w.each_run if cur_w.has_each_run else &cur_w.run
	cnt, end := jq.run_count(run_ptr, inp)
	ee := finish_jq_end(cur_w, run_ptr, end)
	if ee != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), ee, false)
		return 0, ee
	}
	return cnt, .None
}

@(private = "package")
session_emit_jq_spine_length :: proc(ctx: rawptr, total: u64, emit: engine.Emitter) -> engine.Exec_Error {
	pw := (^Query_Worker)(ctx)
	if pw == nil || pw.session == nil { return .No_Memory }
	s := pw.session
	cur_w, acquired, perr := prepare_worker_doc(pw, nil, {})
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }
	cur_w.out_count = 1
	val := query.int_value(i64(total)) if total <= u64(max(i64)) else query.double_value(f64(total))
	ee := emit_session_value(cur_w, val, {}, emit)
	if !((ee == .None || ee == .Stopped) && !s.track_exit_status && !cur_w.nul_err) {
		session_merge_outcome(s, cur_w, {file_idx = max(int), lo = max(u64), rec_idx = max(u64)}, ee, true)
	}
	return ee
}

@(private = "package")
session_eval_jq_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	s := (^Query_Session)(ctx)
	if s == nil || s.pred_prog == nil { return false, .Unsupported }
	w, ok := session_acquire_worker(s)
	if !ok { return false, .No_Memory }
	defer session_release_worker(s, w)
	_, _, perr := prepare_worker_doc(w, doc, meta)
	if perr != .None {
		session_merge_outcome(s, w, order_key_of(meta), perr, false)
		return false, perr
	}
	inp, st := query.document_value(&w.h, doc^, owned = false)
	if st != .Ok { return false, .Failed }
	Pred_State :: struct { matched: bool }
	ps := Pred_State{}
	end := jq.run_value(&w.pred_run, inp, proc(d: rawptr, v: query.Value, h: ^query.Heap) -> bool {
		p := (^Pred_State)(d)
		defer query.release(h, v)
		vt := query.type_of(v)
		if vt != .Null && vt != .False && vt != .Absent { p.matched = true }
		return !p.matched
	}, &ps)
	ee := finish_jq_end(w, &w.pred_run, end)
	if w.cancelled {
		session_merge_outcome(s, w, order_key_of(meta), .Stopped, false)
		return false, .Stopped
	}
	if ee == .None || ee == .Stopped {
		if sync.atomic_load(&s.had_any_err) != 0 {
			session_merge_outcome(s, w, order_key_of(meta), .None, true, rec_failed = false, rec_hi = meta.hi)
		}
		return ps.matched, .None
	}
	if ee == .Failed && s.lang == .Jq && s.hooks.on_record_err != nil {
		if s.hooks.on_record_err(s.hooks.ctx, w, meta, true) {
			return false, .None
		}
	}
	session_merge_outcome(s, w, order_key_of(meta), ee, false)
	return false, ee
}

@(private = "package")
session_eval_spine_collect :: proc(ctx: rawptr, _: ^tape.Document, item_outputs: [][]u8, emit: engine.Emitter) -> engine.Exec_Error {
	pw := (^Query_Worker)(ctx)
	if pw == nil || pw.session == nil || pw.session.tail_prog == nil { return .Failed }
	s := pw.session
	balloc := s.budget_alloc if s.budget_alloc.procedure != nil else s.locked_alloc
	ab := strings.builder_make(balloc)
	defer strings.builder_destroy(&ab)
	if _, werr := strings.write_byte(&ab, '['); werr != .None { return .No_Memory }
	for item, idx in item_outputs {
		if idx > 0 {
			if _, werr := strings.write_byte(&ab, ','); werr != .None { return .No_Memory }
		}
		if _, werr := strings.write_bytes(&ab, item); werr != .None { return .No_Memory }
	}
	if _, werr := strings.write_byte(&ab, ']'); werr != .None { return .No_Memory }
	ro := tape.Options{budget = s.budget}
	if s.budget_exceeded != nil && s.budget.memory > 0 { ro.scratch = balloc }
	adoc, berr := engine.build(transmute([]u8)strings.to_string(ab), engine.spec_of_id(.Json), ro, balloc)
	if berr != nil {
		sync.mutex_lock(&s.merge_lock)
		if s.merge.read_err == nil { s.merge.read_err = berr }
		sync.mutex_unlock(&s.merge_lock)
		if is_budget_exceeded(s) { return .No_Memory }
		if _, is_a := berr.(runtime.Allocator_Error); is_a { return .No_Memory }
		if ex, is_ex := berr.(tape.Exceeded); is_ex && ex.kind == .Memory { return .No_Memory }
		return .Read_Error
	}
	defer tape.destroy_document(&adoc)

	// Run tail on `pw` directly (it is exclusive and already holds any caller writer handles).
	pw.h.tainted = false
	query.clear_error(&pw.h)
	tail_run: jq.Run
	jq.run_init(&tail_run, s.tail_prog, &pw.h, pw.globals, &pw.hooks, jq.Run_Options{
		steps      = int(min(s.budget.steps, u64(max(int)))),
		cancel     = s.cancel,
		embed_vars = pw.jq_embed_aux,
	})
	defer jq.run_destroy(&tail_run)
	inp, st := query.document_value(&pw.h, adoc, owned = false)
	if st != .Ok { return .Failed }
	ee := session_run_jq_value(pw, &tail_run, inp, {}, emit, allow_tabular = true, compact_override = false)
	session_merge_outcome(s, pw, {file_idx = max(int), lo = max(u64), rec_idx = max(u64)}, ee, true)
	return ee
}

session_eval_jp_value :: proc(cur_w: ^Query_Worker, inp: query.Value, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	s := cur_w.session
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, cur_w) if s.hooks.pre_eval_mark != nil else false
	cur_w.jp_bridge = {w = cur_w, meta = meta, emit = emit}
	defer cur_w.jp_bridge = {}
	end := jsonpath.run_value(&cur_w.jp_run, inp, proc(d: rawptr, val: query.Value, norm_path: string) -> bool {
		b := (^Jp_Eval_Bridge)(d)
		defer query.release(&b.w.h, val)
		vt := query.type_of(val)
		b.w.out_count += 1
		b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
		if err := emit_session_value(b.w, val, b.meta, b.emit, norm_path, true, false); err != .None {
			b.err = err
			return false
		}
		return true
	}, &cur_w.jp_bridge)
	ret := cur_w.jp_bridge.err
	if ret == .None {
		switch end {
		case .Done:
		case .Stopped: ret = .Stopped
		case .Tainted: ret = .Tainted
		case .Exceeded:
			cur_w.err_query_kind = .Exceeded
			ret = .Failed
		case .Failed:
			e := query.take_error(&cur_w.h)
			defer query.destroy_error(&cur_w.h, &e)
			if e.kind == .Memory || is_budget_exceeded(s) {
				cur_w.err_query_kind = .Exceeded if (s != nil && s.budget.memory > 0) else .No_Memory
				ret = .Failed if cur_w.err_query_kind == .Exceeded else .No_Memory
			} else {
				cur_w.err_query_kind = .Failed
				ret = .Failed
			}
		}
	}
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, cur_w, was_unwritten, &ret)
	}
	if ret == .None {
		ok_key := order_key_of(meta)
		if !cur_w.has_ok_rec || !order_key_lt(ok_key, cur_w.max_ok_key) {
			cur_w.has_ok_rec, cur_w.max_ok_key = true, ok_key
		}
	}
	if !((ret == .None || ret == .Stopped) && !s.track_exit_status && !cur_w.nul_err && sync.atomic_load(&s.had_any_err) == 0) {
		session_merge_outcome(s, cur_w, order_key_of(meta), ret, true)
	}
	return ret
}

@(private = "package")
session_eval_jp_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil { return .No_Memory }
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp, st := query.document_value(&cur_w.h, doc^, owned = false)
	if st != .Ok {
		cur_w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
		ee := engine.Exec_Error.Failed if s.budget.memory > 0 else .No_Memory
		session_merge_outcome(s, cur_w, order_key_of(meta), ee, true)
		return ee
	}
	defer query.release(&cur_w.h, inp)
	return session_eval_jp_value(cur_w, inp, meta, emit)
}

@(private = "file")
sql_bridge_sink :: proc(d: rawptr, val: query.Value) -> bool {
	b := (^Sql_Eval_Bridge)(d)
	defer query.release(&b.w.h, val)
	vt := query.type_of(val)
	if err := emit_session_value(b.w, val, b.meta, b.emit, "", true, false); err != .None {
		b.err = err
		return false
	}
	b.w.out_count += 1
	b.w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
	return true
}

@(private = "file")
finish_sql_run_end :: proc(cur_w: ^Query_Worker, end: sql.Run_End, bridge_err: engine.Exec_Error) -> engine.Exec_Error {
	if bridge_err != .None {
		return bridge_err
	}
	s := cur_w.session
	switch end {
	case .Done:
		return .None
	case .Stopped:
		return .Stopped
	case .Tainted:
		if cur_w.sql_reset_on_taint && s != nil && s.sql_prog != nil && s.sql_prog.exec_mode == .Pipeline {
			prev_par_lim := cur_w.sql_run.parallel_limit_mode
			prev_par_cap := cur_w.sql_run.parallel_limit_cap
			sql.run_destroy(&cur_w.sql_run)
			if iend := sql.run_init(&cur_w.sql_run, s.sql_prog, &cur_w.h, cur_w.sql_aux, {
				budget       = s.budget,
				params       = cur_w.sql_params,
				shared_joins = s.sql_shared_joins,
				cancel       = s.cancel,
				embed_host   = &cur_w.embed_host,
			}); iend != .Done {
				if is_budget_exceeded(s) {
					cur_w.err_query_kind = .Exceeded if s.budget.memory > 0 else .No_Memory
					return .No_Memory
				}
				if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
				msg := sql.run_error_message(&cur_w.sql_run)
				cur_w.err_msg = strings.clone(msg if msg != "" else "SQL pipeline reset failed", cur_w.alloc)
				cur_w.err_query_kind = .Exceeded if iend == .Exceeded else .Failed
				sql.run_destroy(&cur_w.sql_run)
				return .No_Memory if iend == .Exceeded else .Failed
			}
			cur_w.sql_run.parallel_limit_mode = prev_par_lim
			cur_w.sql_run.parallel_limit_cap = prev_par_cap
			cur_w.sql_run.parallel_worker_emitted = 0
		}
		return .Tainted
	case .Exceeded:
		cur_w.err_query_kind = .Exceeded
		if is_budget_exceeded(s) {
			return .No_Memory
		}
		if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
		msg := sql.run_error_message(&cur_w.sql_run)
		cur_w.err_msg = strings.clone(msg if msg != "" else "SQL budget exceeded", cur_w.alloc)
		return .Failed
	case .Failed:
		cur_w.err_query_kind = .Failed
		if cur_w.err_msg != "" { delete(cur_w.err_msg, cur_w.alloc) }
		msg := sql.run_error_message(&cur_w.sql_run)
		cur_w.err_msg = strings.clone(msg if msg != "" else "SQL runtime error", cur_w.alloc)
		return .Failed
	}
	return .None
}

session_eval_sql_value :: proc(cur_w: ^Query_Worker, inp: query.Value, is_framed: bool, meta: engine.Record_Meta, emit: engine.Emitter, as_row := false) -> engine.Exec_Error {
	s := cur_w.session
	was_unwritten := s.hooks.pre_eval_mark(s.hooks.ctx, cur_w) if s.hooks.pre_eval_mark != nil else false
	cur_w.sql_bridge = {w = cur_w, meta = meta, emit = emit}
	defer cur_w.sql_bridge = {}
	end := sql.run_row(&cur_w.sql_run, inp, sql_bridge_sink, &cur_w.sql_bridge) if as_row else sql.run_doc(&cur_w.sql_run, inp, is_framed, sql_bridge_sink, &cur_w.sql_bridge)
	ret := finish_sql_run_end(cur_w, end, cur_w.sql_bridge.err)
	if s.hooks.post_eval != nil {
		s.hooks.post_eval(s.hooks.ctx, cur_w, was_unwritten, &ret)
	}
	if ret == .None {
		ok_key := order_key_of(meta)
		if !cur_w.has_ok_rec || !order_key_lt(ok_key, cur_w.max_ok_key) {
			cur_w.has_ok_rec, cur_w.max_ok_key = true, ok_key
		}
	}
	if !((ret == .None || ret == .Stopped) && !s.track_exit_status && !cur_w.nul_err && sync.atomic_load(&s.had_any_err) == 0) {
		session_merge_outcome(s, cur_w, order_key_of(meta), ret, true)
	}
	return ret
}

@(private = "file")
sql_doc_input :: proc(h: ^query.Heap, doc: ^tape.Document, prog: ^sql.Program) -> (inp: query.Value, err: engine.Exec_Error) {
	if doc == nil || len(doc.nodes) == 0 {
		return query.NULL, .None
	}
	if prog != nil && prog.exec_mode == .Pipeline && (prog.uses_facts || prog.plan.main.facts || prog.doc_plan.main.facts) {
		tmp := doc^
		tmp.flags -= {.Borrowed}
		tmp.flags += {.Owns_Src}
		cloned, cerr := tape.clone_document(&tmp, query.heap_allocator(h))
		if cerr != nil {
			return query.NULL, .No_Memory
		}
		v, st := query.document_value(h, cloned, owned = true)
		if st != .Ok {
			tape.destroy_document(&cloned)
			return query.NULL, .No_Memory if h.err.kind == .Memory else .Failed
		}
		return v, .None
	}
	v, st := query.document_value(h, doc^, owned = false)
	if st != .Ok {
		return query.NULL, .No_Memory if h.err.kind == .Memory else .Failed
	}
	return v, .None
}

@(private = "package")
session_eval_sql_doc :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil { return .No_Memory }
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp, ierr := sql_doc_input(&cur_w.h, doc, s.sql_prog)
	if ierr != .None {
		cur_w.err_query_kind = .Exceeded if (ierr == .No_Memory && s.budget.memory > 0) else .No_Memory if ierr == .No_Memory else .Failed
		session_merge_outcome(s, cur_w, order_key_of(meta), ierr, true)
		return ierr
	}
	defer query.release(&cur_w.h, inp)
	return session_eval_sql_value(cur_w, inp, cur_w.sql_framed, meta, emit)
}

@(private = "package")
session_eval_sql_each :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	w := (^Query_Worker)(ctx)
	if w == nil { return .No_Memory }
	s := w.session
	cur_w, acquired, perr := prepare_worker_doc(w, doc, meta)
	if cur_w == nil { return perr }
	defer if acquired { session_release_worker(s, cur_w) }
	if perr != .None {
		session_merge_outcome(s, cur_w, order_key_of(meta), perr, true)
		return perr
	}
	inp, ierr := sql_doc_input(&cur_w.h, doc, s.sql_prog)
	if ierr != .None {
		cur_w.err_query_kind = .Exceeded if (ierr == .No_Memory && s.budget.memory > 0) else .No_Memory if ierr == .No_Memory else .Failed
		session_merge_outcome(s, cur_w, order_key_of(meta), ierr, true)
		return ierr
	}
	defer query.release(&cur_w.h, inp)
	return session_eval_sql_value(cur_w, inp, true, meta, emit, as_row = true)
}

@(private = "package")
session_eval_sql_pred :: proc(ctx: rawptr, doc: ^tape.Document, meta: engine.Record_Meta) -> (matched: bool, err: engine.Exec_Error) {
	s := (^Query_Session)(ctx)
	if s == nil || s.sql_prog == nil { return false, .Unsupported }
	w, ok := session_acquire_worker(s)
	if !ok { return false, .No_Memory }
	defer session_release_worker(s, w)
	_, _, perr := prepare_worker_doc(w, doc, meta)
	if perr != .None {
		session_merge_outcome(s, w, order_key_of(meta), perr, false)
		return false, perr
	}
	inp := query.NULL
	if len(doc.nodes) > 0 {
		st: query.Status
		inp, st = query.document_value(&w.h, doc^, owned = false)
		if st != .Ok { return false, .Failed }
	}
	defer query.release(&w.h, inp)
	m, end := sql.eval_where(s.sql_prog, &w.h, inp, {
		budget     = s.budget,
		params     = w.sql_params,
		cancel     = s.cancel,
		embed_host = &w.embed_host,
	})
	if end == .Done {
		return m, .None
	}
	ee := finish_sql_run_end(w, end, .None)
	session_merge_outcome(s, w, order_key_of(meta), ee, false)
	return false, ee
}

session_finish_sql_pipeline :: proc(w: ^Query_Worker, emit: engine.Emitter, file_path := "") -> (emitted: u64, err: engine.Exec_Error) {
	if w == nil || w.session == nil || w.session.lang != .Sql || w.session.sql_prog == nil || w.session.sql_prog.exec_mode != .Pipeline {
		return 0, .None
	}
	if w.sql_run.finished {
		return 0, .None
	}
	s := w.session
	session_reset_worker_errs(w)
	end_meta := engine.Record_Meta{file_index = max(int), lo = max(u64), record_index = max(u64), file_path = file_path}
	w.sql_bridge = {w = w, meta = end_meta, emit = emit}
	defer w.sql_bridge = {}
	end := sql.run_finish(&w.sql_run, sql_bridge_sink, &w.sql_bridge)
	if end == .Stopped && w.sql_run.limit_reached && w.sql_bridge.err == .None {
		end = .Done
	}
	ret := finish_sql_run_end(w, end, w.sql_bridge.err)
	emitted = w.out_count
	session_merge_outcome(s, w, order_key_of(end_meta), ret, true)
	return emitted, ret
}

session_eval_doc :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if w == nil || w.session == nil { return .No_Memory }
	switch w.session.lang {
	case .Jq:       return session_eval_jq_doc(w, doc, meta, emit)
	case .Jsonpath: return session_eval_jp_doc(w, doc, meta, emit)
	case .Sql:      return session_eval_sql_doc(w, doc, meta, emit)
	}
	return .Unsupported
}
