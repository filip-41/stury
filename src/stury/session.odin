package stury

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lang/jq"
import "stury:lang/jsonpath"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:lib/schema/rules"
import "stury:lang/sql"
import "stury:lang/sq"

// Parallel-capable query session types, lifecycle (`session_init_*`, `session_destroy`),
// deterministic `Order_Key` merge/fallback state, and `session_eval_doc` dispatch.

@(private)
Query_Lang :: enum u8 {
	Jq,
	Jsonpath,
	Sql,
	Sq,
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

@(private)
Session_Var_Kind :: enum u8 {
	Text,
	Document,
	Doc_List,
}

// Preloaded named variable binding (caller owns underlying buffers/documents).
Session_Var :: struct {
	name:     string,
	text:     string,
	doc:      tape.Document,
	doc_list: []tape.Document,
	kind:     Session_Var_Kind,
	has_doc:  bool,
}

// Preloaded positional argument binding (caller owns underlying buffers/documents).
Session_Pos :: struct {
	text:    string,
	doc:     tape.Document,
	is_doc:  bool,
	has_doc: bool,
}

@(private)
Session_Merge :: struct {
	total_emitted:  u64,
	last_key:       Order_Key,
	last_rec_key:   Order_Key,
	last_rec_hi:    u64,
	err_key:        Order_Key,
	read_err:       tape.Error,
	halt_code:      int,
	err_msg:        string,
	halt_msg:       string,
	err_kind:       engine.Exec_Error,
	err_query_kind: Query_Error,
	err_not_string: bool,
	has_last:       bool,
	last_falsy:     bool,
	has_last_rec:   bool,
	last_was_err:   bool,
	has_err:        bool,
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
}

Session_Config :: struct {
	budget:            tape.Budget,
	budget_alloc:      runtime.Allocator,
	budget_exceeded:   ^i32,
	cancel:            ^u32,
	build_config:      string,
	env_entries:       []string,
	vars:              []Session_Var,
	pos:               []Session_Pos,
	embed_host:        ^query.Embed_Host,
	xml_schema_desc:   ^rules.Description,
	hooks:             Session_Hooks,
	fast_json:         engine.Fast_Json_Mode,
	want_paths:        bool,
	track_exit_status: bool,
	needs_overlay:     bool,
	need_stream_prog:  bool,
	with_attrs:        bool,
	seed:              u64,
	sq_slurp:          bool,
	sq_source_file:    string,
}

// Unified immutable-after-init shared session for jq, JSONPath, and SQL queries.
Query_Session :: struct {
	jp_prog:           ^jsonpath.Program,
	sql_prog:          ^sql.Program,
	sq_prog:           ^Sq_Program,
	main_prog:         ^jq.Program,
	ident_prog:        ^jq.Program,
	stream_prog:       ^jq.Program,
	each_prog:         ^jq.Program,
	pred_prog:         ^jq.Program,
	tail_prog:         ^jq.Program,
	used_globals:      []bool,
	budget:            tape.Budget,
	budget_exceeded:   ^i32,
	cancel:            ^u32,
	build_config:      string,
	env_entries:       []string,
	vars:              []Session_Var,
	pos:               []Session_Pos,
	default_host:      query.Embed_Host,
	aux_set:           engine.Aux_Set,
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
	lang:              Query_Lang,
	serial_flags:      jq.Serial_Flags,
	fast_json:         engine.Fast_Json_Mode,
	ident_main:        bool,
	needs_overlay:     bool,
	need_record_index: bool,
	collect_each:      bool,
	pred_is_fold:      bool,
	want_paths:        bool,
	track_exit_status: bool,
	has_default_host:  bool,
	has_aux:           bool,
	init_oom:          bool,
	with_attrs:        bool,
	seed:              u64,
	sq_slurp:            bool,
	sq_source_file:      string,
	sq_exec_gen:         u64,
}

@(private)
Sq_Exec_Origin :: struct {
	src:      []u8,
	finputs:  []engine.File_Input,
	file_idx: int,
	gen:      u64,
	active:   bool,
}

@(private)
Eval_Bridge :: struct {
	w:    ^Query_Worker,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	err:  engine.Exec_Error,
}

@(private)
Jq_Eval_Bridge :: struct {
	w:                ^Query_Worker,
	meta:             engine.Record_Meta,
	emit:             engine.Emitter,
	allow_tabular:    bool,
	compact_override: bool,
	err:              engine.Exec_Error,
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
	sq_run:             sq.Run,
	sql_aux:            []sql.Aux_Table,
	sql_params:         []query.Embed_Var,
	jq_embed_aux:       []query.Embed_Var,
	globals:            []query.Value,
	buf:                [dynamic]u8,
	jq_bridge:          Jq_Eval_Bridge,
	jp_bridge:          Eval_Bridge,
	sql_bridge:         Eval_Bridge,
	user_data:          rawptr,
	err_msg:            string,
	halt_msg:           string,
	halt_code:          int,
	out_count:          u64,
	max_ok_key:         Order_Key,
	alloc:              runtime.Allocator,
	err_query_kind:     Query_Error,
	err_not_string:     bool,
	sql_framed:         bool,
	sql_reset_on_taint: bool,
	sq_args:            query.Value,
	sq_sources:         map[string]query.Value,
	sq_source_files:    map[string]string,
	sq_steps:           query.Step_Budget,
	sq_doc_ext:         tape.Doc_Ext,
	sq_src_lines:       tape.Line_Index,
	sq_origin:          Sq_Exec_Origin,
	sq_chunk_ptr:       rawptr,
	sq_chunk_len:       int,
	sq_chunk_gen:       u64,
	sq_chunk_file_idx:  int,
	sq_chunk_origin:    tape.Origin,
	has_each_run:       bool,
	has_pred_run:       bool,
	has_halt:           bool,
	last_falsy:         bool,
	has_ok_rec:         bool,
	nul_err:            bool,
	cancelled:          bool,
}

sql_uses_main_input :: sql.uses_main_input
sql_plan_for_framing :: sql.plan_for_framing
sql_static_select_columns :: sql.static_select_columns
sql_has_field_num_cmp :: sql.program_has_field_num_cmp

sql_is_parallel_pipeline :: proc(prog: ^Sql_Program) -> bool {
	return sql_is_parallel_merge_pipeline(prog) || sql.is_parallel_stream_limit(prog)
}

sql_is_parallel_merge_pipeline :: proc(prog: ^Sql_Program) -> bool {
	return sql.is_parallel_algebraic_group(prog) || sql.is_parallel_topk(prog)
}

@(private)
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
		with_attrs        = cfg.with_attrs,
		hooks             = cfg.hooks,
		alloc             = alloc,
		seed              = cfg.seed,
		sq_slurp          = cfg.sq_slurp,
		sq_source_file    = cfg.sq_source_file,
	}
	if cfg.embed_host != nil {
		s.default_host = cfg.embed_host^
		s.has_default_host = true
	}
	hook.locked_allocator_init(&s.alloc_guard, alloc)
	s.locked_alloc = hook.locked_allocator(&s.alloc_guard)
	s.budget_alloc = cfg.budget_alloc if cfg.budget_alloc.procedure != nil else s.locked_alloc
	s.free_workers = make([dynamic]^Query_Worker, s.locked_alloc)
	if cfg.need_stream_prog {
		if sp, serrs := jq.compile("tostream", {}, alloc); len(serrs) == 0 && sp != nil {
			s.stream_prog = sp
		} else {
			s.init_oom = true
			jq.destroy_program(sp)
		}
	}
}

@(private = "file")
clone_jq_program_shallow :: proc(s: ^Query_Session, base: ^jq.Program, a: runtime.Allocator) -> ^jq.Program {
	p, err := new_clone(base^, a)
	if err != nil || p == nil {
		s.init_oom = true
		return nil
	}
	return p
}

@(private = "file")
clone_jq_program_body :: proc(s: ^Query_Session, base: ^jq.Program, body: $T, a: runtime.Allocator) -> ^jq.Program {
	p := clone_jq_program_shallow(s, base, a)
	if p != nil { p.body = body }
	return p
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
	if plan != nil {
		has_each, _, has_pred, fold_pred := jq_plan_needs(plan)
		sp_h := &plan.hints.split
		each_from_body := has_each && sp_h.has_each && plan.each_body != nil
		tail_from_body := sp_h.kind == .Collect && sp_h.has_tail && plan.tail_body != nil
		need_ident := (has_each && !each_from_body) || (sp_h.kind == .Collect && !tail_from_body)
		if need_ident {
			if ip, ierrs := jq.compile(".", {}, alloc); len(ierrs) == 0 && ip != nil {
				s.ident_prog = ip
			} else {
				s.init_oom = true
				jq.destroy_program(ip)
			}
		}
		if has_each {
			if each_from_body {
				s.each_prog = clone_jq_program_body(s, prog, plan.each_body, alloc)
			} else if s.ident_prog != nil {
				s.each_prog = clone_jq_program_shallow(s, s.ident_prog, alloc)
			}
		}
		if sp_h.kind == .Collect {
			if tail_from_body {
				s.tail_prog = clone_jq_program_body(s, prog, plan.tail_body, alloc)
			} else if s.ident_prog != nil {
				s.tail_prog = clone_jq_program_shallow(s, s.ident_prog, alloc)
			}
		}
		if has_pred {
			s.pred_prog = clone_jq_program_body(s, prog, plan.pred_body, alloc)
			s.pred_is_fold = fold_pred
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

session_init_sq :: proc(s: ^Query_Session, prog: ^Sq_Program, cfg: Session_Config, alloc: runtime.Allocator) {
	session_init_common(s, .Sq, cfg, alloc)
	s.sq_prog = prog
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
	// `each_prog`, `pred_prog`, and `tail_prog` are shallow header clones sharing AST arenas owned by `main_prog`/`ident_prog`.
	free(s.each_prog, a)
	free(s.pred_prog, a)
	free(s.tail_prog, a)
	jq.destroy_program(s.stream_prog)
	jq.destroy_program(s.ident_prog)
	delete(s.used_globals, a)
	s^ = {}
}

@(private)
session_clear_merge_err :: proc(s: ^Query_Session) {
	m := &s.merge
	if m.err_msg != "" { delete(m.err_msg, s.locked_alloc); m.err_msg = "" }
	if m.halt_msg != "" { delete(m.halt_msg, s.locked_alloc); m.halt_msg = "" }
	m.has_err, m.err_kind, m.err_query_kind, m.err_not_string, m.read_err, m.halt_code = false, .None, .None, false, nil, 0
}

@(private)
session_discard_from :: proc(s: ^Query_Session, discard_file_idx: int, discard_from_lo: u64) {
	if s == nil { return }
	cutoff := Order_Key{file_idx = discard_file_idx, lo = discard_from_lo, rec_idx = 0}
	sync.mutex_lock(&s.merge_lock)
	m := &s.merge
	if discard_file_idx == 0 && discard_from_lo == 0 {
		session_clear_merge_err(s)
		m^ = {}
		sync.atomic_store(&s.had_any_err, 0)
	} else {
		if m.has_err && !order_key_lt(m.err_key, cutoff) {
			session_clear_merge_err(s)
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
session_set_merge_err_locked :: proc(s: ^Query_Session, key: Order_Key, ee: engine.Exec_Error, qkind: Query_Error, err_msg, halt_msg: string, has_halt: bool, halt_code: int, err_not_string := false) {
	m := &s.merge
	m.has_err, m.err_key, m.err_kind, m.err_query_kind, m.err_not_string = true, key, ee, qkind, err_not_string
	if m.err_msg != "" { delete(m.err_msg, s.locked_alloc); m.err_msg = "" }
	if err_msg != "" { m.err_msg = strings.clone(err_msg, s.locked_alloc) }
	if m.halt_msg != "" { delete(m.halt_msg, s.locked_alloc); m.halt_msg = "" }
	if halt_msg != "" { m.halt_msg = strings.clone(halt_msg, s.locked_alloc) }
	if has_halt { m.halt_code = halt_code }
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
		if !rec_failed && (ee == .None || ee == .Stopped) && m.has_err && m.err_kind == .Failed && m.err_query_kind == .Failed && order_key_lt(m.err_key, key) {
			session_clear_merge_err(s)
		}
	}
	if w.cancelled { m.cancelled = true }
	if ee != .None && ee != .Stopped && (!m.has_err || order_key_lt(key, m.err_key)) {
		session_set_merge_err_locked(s, key, ee, w.err_query_kind, w.err_msg, w.halt_msg, w.has_halt, w.halt_code, w.err_not_string)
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

@(private)
classify_query_heap_err :: proc "contextless" (
	e: ^query.Error,
	mem_budget: u64,
	budget_hit := false,
	fallback_qerr := Query_Error.Failed,
	fallback_exec := engine.Exec_Error.Failed,
) -> (qerr: Query_Error, exec_err: engine.Exec_Error) {
	if e.kind == .Memory || budget_hit {
		if mem_budget > 0 {
			return .Exceeded, .Failed
		}
		return .No_Memory, .No_Memory
	}
	if e.kind == .Depth || e.kind == .Budget {
		return .Exceeded, .Failed
	}
	return fallback_qerr, fallback_exec
}

worker_write_json :: proc(w: ^Query_Worker, v: query.Value) -> engine.Exec_Error {
	clear(&w.buf)
	if query.write_json(&w.h, &w.buf, v) != .Ok || w.h.tainted {
		if w.h.tainted {
			return .Tainted
		}
		e := query.take_error(&w.h)
		defer query.destroy_error(&w.h, &e)
		mem_budget := w.session.budget.memory if w.session != nil else 0
		qerr, exec_err := classify_query_heap_err(&e, mem_budget, fallback_qerr = .Write_Error, fallback_exec = .Write_Error)
		w.err_query_kind = qerr
		return exec_err
	}
	return .None
}

// Returns the value carrying document-origin provenance for `v`, falling back to the
// active SQL input row when SQL projection constructed a fresh row object.
worker_origin_value :: proc "contextless" (w: ^Query_Worker, v: query.Value, is_sql: bool) -> (query.Value, bool) {
	if query.has_doc_origin(v) {
		return v, true
	}
	if is_sql && !w.sql_run.finished && len(w.sql_run.ec.rows) > 0 && query.has_doc_origin(w.sql_run.ec.rows[0]) {
		return w.sql_run.ec.rows[0], true
	}
	return v, false
}

@(private)
emit_compact_json_value :: proc(w: ^Query_Worker, v: query.Value, emit: engine.Emitter) -> engine.Exec_Error {
	if ee := worker_write_json(w, v); ee != .None {
		return ee
	}
	if !engine.emit_bytes(emit, w.buf[:]) {
		return .Stopped
	}
	return .None
}

@(private)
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

@(private)
eval_bridge_sink :: #force_inline proc(d: rawptr, val: query.Value, norm_path: string, $count_before: bool) -> bool {
	b := (^Eval_Bridge)(d)
	defer query.release(&b.w.h, val)
	if err := emit_bridge_value(b.w, val, b.meta, b.emit, norm_path, true, false, count_before = count_before); err != .None {
		b.err = err
		return false
	}
	return true
}

@(private)
emit_bridge_value :: proc(
	w: ^Query_Worker,
	v: query.Value,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	norm_path := "",
	allow_tabular := true,
	compact_override := false,
	count_before := false,
) -> engine.Exec_Error {
	vt := query.type_of(v)
	if count_before {
		w.out_count += 1
		w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
	}
	if err := emit_session_value(w, v, meta, emit, norm_path, allow_tabular, compact_override); err != .None {
		return err
	}
	if !count_before {
		w.out_count += 1
		w.last_falsy = (vt == .Null || vt == .False || vt == .Absent)
	}
	return .None
}

session_eval_doc :: proc(w: ^Query_Worker, doc: ^tape.Document, meta: engine.Record_Meta, emit: engine.Emitter) -> engine.Exec_Error {
	if w == nil || w.session == nil { return .No_Memory }
	switch w.session.lang {
	case .Jq:       return session_eval_jq_doc(w, doc, meta, emit)
	case .Jsonpath: return session_eval_jp_doc(w, doc, meta, emit)
	case .Sql:      return session_eval_sql_doc(w, doc, meta, emit)
	case .Sq:       return session_eval_sq_doc(w, doc, meta, emit)
	}
	return .Unsupported
}
