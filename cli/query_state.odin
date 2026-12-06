package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

MAX_FILES_PARALLEL_BYTES :: 128 * 1024 * 1024

Order_Key :: stury.Order_Key
Query_Worker :: stury.Query_Worker

// CLI thread-safe allocator wrapper with optional hard byte-budget tracking.
@(private)
Locked_Allocator :: struct {
	lock:     sync.Mutex,
	inner:    runtime.Allocator,
	limit:    u64,
	used:     u64,
	exceeded: i32,
	sizes:    map[rawptr]int,
}

@(private)
locked_allocator_destroy :: proc(l: ^Locked_Allocator) {
	if l == nil { return }
	delete(l.sizes)
	l.sizes = nil
}

@(private)
locked_allocator_of :: proc(l: ^Locked_Allocator, inner: runtime.Allocator, memory_limit: u64 = 0) -> runtime.Allocator {
	l.inner = inner
	l.limit = memory_limit
	l.used = 0
	l.exceeded = 0
	if memory_limit == 0 && inner.procedure == runtime.heap_allocator().procedure {
		return inner
	}
	if memory_limit > 0 {
		l.sizes = make(map[rawptr]int, 64, inner)
	}
	alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_ptr: rawptr, old_size: int, loc := #caller_location) -> ([]u8, runtime.Allocator_Error) {
		g := (^Locked_Allocator)(data)
		sync.mutex_guard(&g.lock)
		if g.limit == 0 {
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		}
		switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			req := u64(max(size, 0))
			if req > 0 && (g.used > g.limit || req > g.limit - g.used) {
				sync.atomic_store(&g.exceeded, 1)
				return nil, .Out_Of_Memory
			}
			res, err := g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
			if err == nil && len(res) > 0 {
				g.sizes[raw_data(res)] = len(res)
				g.used += u64(len(res))
			}
			return res, err
		case .Resize, .Resize_Non_Zeroed:
			prev := u64(0)
			if old_ptr != nil {
				if sz, ok := g.sizes[old_ptr]; ok {
					prev = u64(max(sz, 0))
				} else if old_size > 0 {
					prev = u64(old_size)
				}
			}
			req := u64(max(size, 0))
			if req > prev {
				delta := req - prev
				if g.used > g.limit || delta > g.limit - g.used {
					sync.atomic_store(&g.exceeded, 1)
					return nil, .Out_Of_Memory
				}
			}
			res, err := g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
			if err == nil {
				if old_ptr != nil {
					if sz, ok := g.sizes[old_ptr]; ok {
						delete_key(&g.sizes, old_ptr)
						g.used -= min(g.used, u64(max(sz, 0)))
					}
				}
				if len(res) > 0 {
					g.sizes[raw_data(res)] = len(res)
					g.used += u64(len(res))
				}
			}
			return res, err
		case .Free:
			if old_ptr != nil {
				if sz, ok := g.sizes[old_ptr]; ok {
					delete_key(&g.sizes, old_ptr)
					g.used -= min(g.used, u64(max(sz, 0)))
				}
			}
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		case .Free_All:
			clear(&g.sizes)
			g.used = 0
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		case .Query_Features, .Query_Info:
			return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
		}
		return g.inner.procedure(g.inner.data, mode, size, alignment, old_ptr, old_size, loc)
	}
	return {procedure = alloc_proc, data = l}
}

@(private)
Deferred_Err :: struct {
	key: Order_Key,
	msg: string,
}

@(private)
Direct_Tab_Sink :: struct {
	osink:             ^Out_Stream,
	suppress_next_hdr: bool,
}

@(private)
Quarantine_Bad_Ctx :: struct {
	qw:          ^Quarantine_Writer,
	osink:       ^Out_Stream,
	display:     string,
	src:         []u8,
	sp:          engine.Spec,
	fr:          engine.Framing,
	ignoring:    bool,
	skip_active: bool,
	bad_cnt:     i64,
	scan_off:    u64,
	rec_seen:    i64,
	stderr_w:    io.Writer,
	alloc:       runtime.Allocator,
}

// CLI-specific per-worker state attached to `stury.Query_Worker.user_data`.
@(private)
Cli_Worker_Extra :: struct {
	hook_ctx:        Hook_Ctx,
	render_scratch:  Render_Scratch,
	where_sb:        strings.Builder,
	tw:              ^engine.Dsv_Writer,
	tw_alloc:        runtime.Allocator,
	tw_stage:        ^[dynamic]u8,
	pipe_tab_header: [dynamic]string,
	pipe_tab_headed: bool,
	pipe_tab_dirty:  bool,
	rtw:             ^Render_Table_Writer,
	cw:              ^Columnar_Writer,
	file_name:       string,
	cur_src:         []u8,
	cur_src_last_nl: int,
	line_scan_pos:   u64,
	line_scan_nl:    i64,
	has_pipe_line:   bool,
}

@(private)
cw_extra :: #force_inline proc "contextless" (w: ^Query_Worker) -> ^Cli_Worker_Extra {
	return (^Cli_Worker_Extra)(w.user_data)
}

@(private)
sh_of :: #force_inline proc "contextless" (w: ^Query_Worker) -> ^Shared_Query_State {
	return (^Shared_Query_State)(w.session.hooks.ctx) if (w != nil && w.session != nil) else nil
}

// Unified CLI query state embedding `stury.Query_Session` plus CLI-only rendering, I/O, and stderr state.
Shared_Query_State :: struct {
	using session:     stury.Query_Session,
	o:                 ^Options,
	cfg:               ^Render_Config,
	compact_cfg:       Render_Config,
	cli_vars:           []stury.Session_Var,
	cli_var_owned:      []bool,
	cli_pos:            []stury.Session_Pos,
	cli_env:            []string,
	preloaded_borrowed: bool,
	aux_views:         []Input_View,
	zones:             Zone_Cache,
	osink:             ^Out_Stream,
	each_join_label:   string,
	direct_tab:        Direct_Tab_Sink,
	direct_tab_bytes:  u64,
	direct_tab_active: bool,
	stderr_w:          io.Writer,
	stderr_lock:       sync.Mutex,
	deferred_errs:     [dynamic]Deferred_Err,
	budget_guard:      Locked_Allocator,
}

@(private)
Hook_Ctx :: struct {
	o:                  ^Options,
	paths:              []string,
	stdin_override:     Maybe([]u8),
	file_idx:           int,
	file_path:          string,
	line_number:        i64,
	raw_lines:          bool,
	raw_stream:         Byte_Stream,
	stream_open:        bool,
	pending_raw:        [dynamic]u8,
	pending_raw_file:   string,
	pending_raw_line:   i64,
	pipe_json:          bool,
	pipe_lines_prev:    i64,
	pipe_col_prev:      i64,
	pipe_buf:           [dynamic]u8,
	slurp_inputs:       bool,
	slurp_done:         bool,
	quiet_parse_err:    bool,
	has_data_err:       bool,
	open_err_msg:       string,
	json_streamer:      Json_Streamer,
	json_streamer_open: bool,
	osink:              ^Out_Stream,
	file_buf:           []u8,
	file_view:          Input_View,
	file_last_nl:       int,
	file_scan_pos:      u64,
	file_scan_nl:       i64,
	cur_spec:           engine.Spec,
	cur_framing:        engine.Framing,
	cur_tabular:        bool,
	dsv_header:         []u8,
	recs_open:          bool,
	rec_loop:           Rec_Loop,
	single_done:        bool,
	has_open_err:       bool,
	bad_cnt:            i64,
	qw:                 ^Quarantine_Writer,
	stream_prog:        ^jq.Program,
	stream_heap:        ^query.Heap,
	stream_events:      [dynamic]query.Value,
	stream_idx:         int,
	runner:             ^tape.Runner,
	xml_schema_desc:    ^engine.Schema_Description,
	stderr_w:           io.Writer,
	alloc:              runtime.Allocator,
}

@(private)
is_plain_json_output :: proc "contextless" (o: ^Options, cfg: ^Render_Config) -> bool {
	return !o.join && !o.raw0 && !o.sort_keys && !o.ascii && !cfg.color && !o.seq &&
		!cfg.to_tabular && !cfg.to_columnar && !cfg.to_non_json && cfg.to_render == .None && !o.where_mode && !o.exit_status
}

@(private = "file")
format_arg_parse_err :: proc(label: string, src: []u8, err: tape.Error, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(alloc)
	if err != nil {
		err_buf: [512]u8
		snip_buf: [1024]u8
		at, msg, snip, has_place := tape_error_parts(src, err, engine.spec_of_id(.Json), &err_buf, &snip_buf)
		if has_place && len(src) > 0 {
			pl := tape.offset_place(src, nil, at)
			fmt.sbprintf(&sb, "%s (%d:%d: %s)", label, pl.line, pl.col, msg)
			if snip != "" {
				strings.write_byte(&sb, '\n')
				strings.write_string(&sb, strings.trim_right(snip, "\n"))
			}
			return strings.to_string(sb)
		}
	}
	strings.write_string(&sb, label)
	return strings.to_string(sb)
}

@(private = "file")
hook_msg :: proc(sh: ^Shared_Query_State, v: query.Value, h: ^query.Heap, is_debug: bool) {
	if sh == nil || sh.stderr_w.procedure == nil { return }
	buf := make([dynamic]u8, 0, 64, h.allocator)
	defer delete(buf)
	if is_debug {
		append(&buf, "[\"DEBUG:\",")
		_ = query.write_json(h, &buf, v, {double = jq.jq_double, too_deep = TOO_DEEP_TEXT})
		append(&buf, "]\n")
	} else if query.type_of(v) == .String {
		append(&buf, query.text_of(v))
	} else {
		_ = query.write_json(h, &buf, v, {double = jq.jq_double, too_deep = TOO_DEEP_TEXT})
	}
	sync.mutex_guard(&sh.stderr_lock)
	_, _ = io.write(sh.stderr_w, buf[:])
}

@(private = "file")
cli_worker_setup :: proc(ctx: rawptr, w: ^Query_Worker) -> bool {
	sh := (^Shared_Query_State)(ctx)
	ex, aerr := new(Cli_Worker_Extra, w.alloc)
	if aerr != nil || ex == nil { return false }
	ex^ = {
		where_sb = strings.builder_make(w.alloc),
		hook_ctx = {o = sh.o, stderr_w = sh.stderr_w, alloc = w.alloc},
	}
	render_scratch_init(&ex.render_scratch, w.alloc)
	w.user_data = ex

	if sh.lang == .Sql {
		w.embed_host = {
			data       = w,
			debug      = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg(sh_of((^Query_Worker)(d)), v, h, true) },
			stderr     = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg(sh_of((^Query_Worker)(d)), v, h, false) },
			now        = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
			random     = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
			parse_json = engine.parse_json_hook,
		}
	} else if sh.lang == .Jq {
		w.hooks = {
			data              = w,
			markup            = engine.markup_hook,
			parse_json        = engine.parse_json_hook,
			now               = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
			random            = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
			debug             = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg(sh_of((^Query_Worker)(d)), v, h, true) },
			stderr            = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg(sh_of((^Query_Worker)(d)), v, h, false) },
			input             = proc(d: rawptr, h: ^query.Heap) -> (query.Value, bool, query.Status) { return hook_next_input(&cw_extra((^Query_Worker)(d)).hook_ctx, h) },
			input_filename    = proc(d: rawptr, h: ^query.Heap) -> (query.Value, query.Status) {
				fp := cw_extra((^Query_Worker)(d)).hook_ctx.file_path
				if fp == "" || fp == "<null>" { return query.NULL, .Ok }
				return query.text_value(h, fp)
			},
			input_line_number = proc(d: rawptr) -> i64 { return cw_extra((^Query_Worker)(d)).hook_ctx.line_number },
			zone              = proc(d: rawptr, secs: i64) -> (jq.Zone, bool) { return local_zone_at(&sh_of((^Query_Worker)(d)).zones, secs) },
		}
	}
	return true
}

@(private = "file")
cli_worker_drop :: proc(_: rawptr, w: ^Query_Worker) {
	ex := cw_extra(w)
	if ex == nil { return }
	a := w.alloc
	hook_ctx_close(&ex.hook_ctx)
	render_scratch_destroy(&ex.render_scratch)
	strings.builder_destroy(&ex.where_sb)
	if ex.tw != nil {
		ta := ex.tw_alloc if ex.tw_alloc.procedure != nil else a
		engine.dsv_writer_drop(ex.tw)
		free(ex.tw, ta)
	}
	if ex.tw_stage != nil {
		ta := ex.tw_alloc if ex.tw_alloc.procedure != nil else a
		delete(ex.tw_stage^)
		free(ex.tw_stage, ta)
	}
	for hname in ex.pipe_tab_header { delete(hname, a) }
	delete(ex.pipe_tab_header)
	if ex.rtw != nil {
		ra := ex.rtw.allocator if ex.rtw.allocator.procedure != nil else a
		render_table_writer_drop(ex.rtw)
		free(ex.rtw, ra)
	}
	if ex.cw != nil {
		ca := ex.cw.allocator if ex.cw.allocator.procedure != nil else a
		columnar_writer_drop(ex.cw)
		free(ex.cw, ca)
	}
	free(ex, a)
	w.user_data = nil
}

@(private = "file")
cli_worker_reset :: proc(_: rawptr, w: ^Query_Worker) {
	ex := cw_extra(w)
	if ex == nil { return }
	ex.file_name, ex.hook_ctx.file_path, ex.tw, ex.tw_alloc, ex.tw_stage, ex.rtw, ex.cw = "", "", nil, {}, nil, nil, nil
}

@(private = "file")
cli_session_hooks :: proc(sh: ^Shared_Query_State) -> stury.Session_Hooks {
	return {
		ctx           = sh,
		value_emit    = cli_value_emit,
		worker_setup  = cli_worker_setup,
		worker_drop   = cli_worker_drop,
		worker_reset  = cli_worker_reset,
		worker_prep   = cli_worker_prep,
		on_record_err = cli_on_record_err,
		pre_eval_mark = cli_pre_eval_mark,
		post_eval     = cli_post_eval,
		on_fallback   = cli_on_fallback,
	}
}

@(private)
cli_on_fallback :: proc(ctx: rawptr, discard_file_idx: int, discard_from_lo: u64) {
	sh := (^Shared_Query_State)(ctx)
	if sh == nil { return }
	cutoff := Order_Key{file_idx = discard_file_idx, lo = discard_from_lo, rec_idx = 0}
	sync.mutex_lock(&sh.merge_lock)
	if discard_file_idx == 0 && discard_from_lo == 0 {
		for d in sh.deferred_errs { delete(d.msg, sh.locked_alloc) }
		clear(&sh.deferred_errs)
	} else {
		dst := 0
		for d in sh.deferred_errs {
			if stury.order_key_lt(d.key, cutoff) {
				sh.deferred_errs[dst] = d
				dst += 1
			} else {
				delete(d.msg, sh.locked_alloc)
			}
		}
		resize(&sh.deferred_errs, dst)
	}
	sync.mutex_unlock(&sh.merge_lock)
}

@(private)
shared_query_alloc_base :: proc(o: ^Options, cfg: ^Render_Config, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (^Shared_Query_State, runtime.Allocator) {
	sh := new(Shared_Query_State, alloc)
	sh^ = {
		o           = o,
		cfg         = cfg,
		compact_cfg = {compact = true, colors = DEFAULT_COLORS},
		osink       = osink,
		stderr_w    = stderr_w,
	}
	balloc := locked_allocator_of(&sh.budget_guard, alloc, o.budget.memory) if o.budget.memory > 0 else runtime.Allocator{}
	return sh, balloc
}

@(private)
shared_query_init_jsonpath :: proc(o: ^Options, cfg: ^Render_Config, prog: ^stury.Jsonpath_Program, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> ^Shared_Query_State {
	sh, balloc := shared_query_alloc_base(o, cfg, osink, stderr_w, alloc)
	stury.session_init_jsonpath(&sh.session, prog, {
		budget            = o.budget,
		budget_alloc      = balloc,
		budget_exceeded   = &sh.budget_guard.exceeded if o.budget.memory > 0 else nil,
		want_paths        = o.where_mode,
		track_exit_status = o.exit_status,
		hooks             = cli_session_hooks(sh),
	}, alloc)
	zone_cache_init(&sh.zones, sh.locked_alloc)
	return sh
}

@(private)
shared_query_init_sql :: proc(o: ^Options, cfg: ^Render_Config, prog: ^stury.Sql_Program, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (sh: ^Shared_Query_State, err: string) {
	balloc: runtime.Allocator
	sh, balloc = shared_query_alloc_base(o, cfg, osink, stderr_w, alloc)
	if len(o.vars) > 0 {
		if verr := preload_shared_vars(sh, o, alloc); verr != "" {
			shared_query_destroy_uninit(sh, alloc)
			return nil, verr
		}
	}
	fast_json := engine.Fast_Json_Mode.None
	if prog.is_select_star && !o.raw && !o.skip_bad && o.budget == {} && (o.dups == .Default || o.dups == .Last) && is_plain_json_output(o, cfg) {
		fast_json = .Compact if o.compact else (.Pretty2 if (!o.tab && o.indent == 2) else .None)
	}
	stury.session_init_sql(&sh.session, prog, {
		budget            = o.budget,
		budget_alloc      = balloc,
		budget_exceeded   = &sh.budget_guard.exceeded if o.budget.memory > 0 else nil,
		track_exit_status = o.exit_status,
		fast_json         = fast_json,
		vars              = sh.cli_vars,
		hooks             = cli_session_hooks(sh),
	}, alloc)
	zone_cache_init(&sh.zones, sh.locked_alloc)
	return sh, ""
}

shared_query_init_jq :: proc(o: ^Options, cfg: ^Render_Config, prog: ^jq.Program, plan: ^jq.Plan, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (sh: ^Shared_Query_State, err: string) {
	balloc: runtime.Allocator
	sh, balloc = shared_query_alloc_base(o, cfg, osink, stderr_w, alloc)
	to_needs_overlay := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && !te.tabular && te.format != nil && te.format.facts != {} {
			to_needs_overlay = true
		}
	}
	fast_json := engine.Fast_Json_Mode.None
	if !o.raw && !o.skip_bad && o.budget == {} && (o.dups == .Default || o.dups == .Last) && is_plain_json_output(o, cfg) {
		fast_json = .Compact if o.compact else (.Pretty2 if (!o.tab && o.indent == 2) else .None)
	}
	used_tmp := jq.used_globals_of(prog, alloc)
	need_env := len(used_tmp) == 0 || used_tmp[0]
	delete(used_tmp, alloc)
	if need_env {
		if ev, ev_err := os.environ(alloc); ev_err == nil { sh.cli_env = ev }
	}
	if verr := preload_shared_vars(sh, o, alloc); verr != "" {
		shared_query_destroy_uninit(sh, alloc)
		return nil, verr
	}
	sh.cli_pos = make([]stury.Session_Pos, len(o.positional), alloc)
	for ps, i in o.positional {
		pp := stury.Session_Pos{text = ps.raw, is_doc = ps.is_json}
		if ps.is_json {
			raw_b := transmute([]u8)ps.raw
			doc, derr := engine.build(raw_b, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
			if derr != nil {
				sh.cli_pos[i] = pp
				shared_query_destroy_uninit(sh, alloc)
				lbl := fmt.aprintf("invalid JSON for --jsonargs: %s", ps.raw, allocator = alloc)
				defer delete(lbl, alloc)
				return nil, format_arg_parse_err(lbl, raw_b, derr, alloc)
			}
			pp.doc, pp.has_doc = doc, true
		}
		sh.cli_pos[i] = pp
	}
	stury.session_init_jq(&sh.session, prog, plan, {
		budget            = o.budget,
		budget_alloc      = balloc,
		budget_exceeded   = &sh.budget_guard.exceeded if o.budget.memory > 0 else nil,
		want_paths        = o.where_mode,
		track_exit_status = o.exit_status,
		needs_overlay     = to_needs_overlay,
		need_stream_prog  = o.stream,
		fast_json         = fast_json,
		build_config      = BUILD_CONFIG,
		env_entries       = sh.cli_env,
		vars              = sh.cli_vars,
		pos               = sh.cli_pos,
		hooks             = cli_session_hooks(sh),
	}, alloc)
	zone_cache_init(&sh.zones, sh.locked_alloc)
	return sh, ""
}

// Creates a per-worker jq session borrowing `parent`'s preloaded `--arg`/`--argjson`/`--rawfile`/
// `--slurpfile`/`--args`/`--jsonargs`/environment slices without re-opening files or re-parsing args.
@(private)
shared_query_init_jq_borrowed :: proc(
	parent: ^Shared_Query_State,
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^jq.Plan,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> ^Shared_Query_State {
	sh, balloc := shared_query_alloc_base(o, cfg, osink, stderr_w, alloc)
	sh.preloaded_borrowed = true
	sh.cli_vars = parent.cli_vars
	sh.cli_pos = parent.cli_pos
	sh.cli_env = parent.cli_env
	sh.xml_schema_desc = parent.xml_schema_desc

	to_needs_overlay := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && !te.tabular && te.format != nil && te.format.facts != {} {
			to_needs_overlay = true
		}
	}
	fast_json := engine.Fast_Json_Mode.None
	if !o.raw && !o.skip_bad && o.budget == {} && (o.dups == .Default || o.dups == .Last) && is_plain_json_output(o, cfg) {
		fast_json = .Compact if o.compact else (.Pretty2 if (!o.tab && o.indent == 2) else .None)
	}
	stury.session_init_jq(&sh.session, parent.main_prog, plan, {
		budget            = o.budget,
		budget_alloc      = balloc,
		budget_exceeded   = &sh.budget_guard.exceeded if o.budget.memory > 0 else nil,
		want_paths        = o.where_mode,
		track_exit_status = o.exit_status,
		needs_overlay     = to_needs_overlay,
		need_stream_prog  = o.stream,
		fast_json         = fast_json,
		build_config      = BUILD_CONFIG,
		env_entries       = sh.cli_env,
		vars              = sh.cli_vars,
		pos               = sh.cli_pos,
		hooks             = cli_session_hooks(sh),
	}, alloc)
	zone_cache_init(&sh.zones, sh.locked_alloc)
	return sh
}

@(private = "file")
destroy_cli_preloaded :: proc(sh: ^Shared_Query_State, a: runtime.Allocator) {
	if sh.preloaded_borrowed {
		sh.cli_vars = nil
		sh.cli_pos = nil
		sh.cli_env = nil
		return
	}
	for &pv, i in sh.cli_vars {
		if pv.has_doc { tape.destroy_document(&pv.doc) }
		for &sd in pv.doc_list { tape.destroy_document(&sd) }
		delete(pv.doc_list, a)
		if i < len(sh.cli_var_owned) && sh.cli_var_owned[i] { delete(pv.text, a) }
	}
	delete(sh.cli_vars, a)
	delete(sh.cli_var_owned, a)
	for &pp in sh.cli_pos {
		if pp.has_doc { tape.destroy_document(&pp.doc) }
	}
	delete(sh.cli_pos, a)
	for e in sh.cli_env { delete(e, a) }
	delete(sh.cli_env, a)
}

@(private = "file")
shared_query_destroy_uninit :: proc(sh: ^Shared_Query_State, a: runtime.Allocator) {
	if sh == nil { return }
	destroy_cli_preloaded(sh, a)
	locked_allocator_destroy(&sh.budget_guard)
	free(sh, a)
}

shared_query_destroy :: proc(sh: ^Shared_Query_State) {
	if sh == nil { return }
	a := sh.alloc
	lalloc := sh.locked_alloc
	for de in sh.deferred_errs { delete(de.msg, lalloc) }
	delete(sh.deferred_errs)
	zone_cache_destroy(&sh.zones)
	stury.session_destroy(&sh.session)
	locked_allocator_destroy(&sh.budget_guard)
	for &av in sh.aux_views { input_view_release(&av) }
	delete(sh.aux_views, a)
	destroy_cli_preloaded(sh, a)
	free(sh, a)
}

@(private)
preload_shared_vars :: proc(sh: ^Shared_Query_State, o: ^Options, alloc: runtime.Allocator) -> string {
	sh.cli_vars = make([]stury.Session_Var, len(o.vars), alloc)
	sh.cli_var_owned = make([]bool, len(o.vars), alloc)
	for vs, i in o.vars {
		pv := stury.Session_Var{name = vs.name}
		switch vs.kind {
		case .Arg:
			pv.kind = .Text
			pv.text = vs.raw
		case .Arg_Json:
			pv.kind = .Document
			raw_b := transmute([]u8)vs.raw
			doc, derr := engine.build(raw_b, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
			if derr != nil {
				sh.cli_vars[i] = pv
				lbl := fmt.aprintf("invalid JSON text passed to --argjson: %s", vs.raw, allocator = alloc)
				defer delete(lbl, alloc)
				return format_arg_parse_err(lbl, raw_b, derr, alloc)
			}
			pv.doc, pv.has_doc = doc, true
		case .Raw_File, .Slurp_File:
			f_var, ferr_var := open_input_path(vs.raw, alloc)
			if ferr_var != nil {
				sh.cli_vars[i] = pv
				flag_s := "--rawfile" if vs.kind == .Raw_File else "--slurpfile"
				return fmt.aprintf("%s %s %s: Could not open %s: %s", flag_s, vs.name, vs.raw, vs.raw, format_os_error(ferr_var), allocator = alloc)
			}
			data, rok_var := read_open_file_heap(f_var, vs.raw, 0, io.Writer{}, alloc)
			os.close(f_var)
			if !rok_var {
				sh.cli_vars[i] = pv
				flag_s := "--rawfile" if vs.kind == .Raw_File else "--slurpfile"
				return fmt.aprintf("%s %s %s: Could not read %s", flag_s, vs.name, vs.raw, vs.raw, allocator = alloc)
			}
			pv.kind = .Text if vs.kind == .Raw_File else .Doc_List
			pv.text = string(data)
			sh.cli_var_owned[i] = true
			if vs.kind == .Slurp_File {
				docs := make([dynamic]tape.Document, alloc)
				it, ok := rec_loop_open(data, engine.spec_of_id(.Json), .Concatenated, {budget = o.budget}, false, vs.raw, io.Writer{}, alloc)
				bad_err: tape.Error = it.open_err if !ok else nil
				bad_src: []u8 = data
				if ok {
					for rec, _, rec_err in rec_loop_next(&it) {
						if rec_err != nil { bad_err, bad_src = rec_err, data; break }
						doc, berr := engine.build(rec, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
						if berr != nil { bad_err, bad_src = berr, rec; break }
						append(&docs, doc)
					}
					if bad_err == nil && it.tail_err != nil { bad_err, bad_src = it.tail_err, data }
					rec_loop_close(&it)
				}
				if bad_err != nil {
					for &d in docs { tape.destroy_document(&d) }
					delete(docs)
					sh.cli_vars[i] = pv
					lbl := fmt.aprintf("parse error in --slurpfile %s", vs.raw, allocator = alloc)
					defer delete(lbl, alloc)
					return format_arg_parse_err(lbl, bad_src, bad_err, alloc)
				}
				pv.doc_list = docs[:]
			}
		}
		sh.cli_vars[i] = pv
	}
	return ""
}

@(private)
load_shared_aux :: proc(
	sh: ^Shared_Query_State,
	o: ^Options,
	plan: ^query.Plan,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	stdin_override: Maybe([]u8) = nil,
	main_reads_stdin := false,
) -> int {
	Aux_Spec_Item :: struct {
		name:    string,
		path:    string,
		has_fmt: bool,
		spec:    engine.Spec,
		framing: engine.Framing,
		is_uri:  bool,
	}
	items := make([dynamic]Aux_Spec_Item, 0, len(o.with_sources) + (len(plan.aux) if plan != nil else 0), alloc)
	defer delete(items)

	for ws in o.with_sources {
		append(&items, Aux_Spec_Item{
			name    = ws.name,
			path    = ws.path,
			has_fmt = ws.has_fmt,
			spec    = ws.spec,
			framing = ws.framing,
		})
	}
	if plan != nil {
		for pa in plan.aux {
			if !pa.is_uri || pa.name == "" { continue }
			dup := false
			for it in items {
				if it.name == pa.name { dup = true; break }
			}
			if !dup {
				append(&items, Aux_Spec_Item{name = pa.name, path = pa.name, is_uri = true})
			}
		}
	}
	n := len(items)
	if n == 0 { return EXIT_OK }

	views := make([]Input_View, n, alloc)
	aux_list := make([]engine.Aux_Source, n, alloc)
	defer delete(aux_list, alloc)

	for it, i in items {
		if it.path == "-" && main_reads_stdin {
			for k in 0 ..< i { input_view_release(&views[k]) }
			delete(views, alloc)
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: error: cannot read stdin '-' as both main input and external source")
			}
			return EXIT_USAGE
		}
		sp, fr := engine.spec_of_id(.Json), engine.Framing.Single
		if it.has_fmt {
			sp, fr = it.spec, it.framing
		} else if dsp, ffr, ok := detect_path_format(it.path); ok {
			sp, fr = dsp, ffr
		} else if it.path == "-" && o.has_from {
			sp = o.from_spec
			if fe_in, ok_in := engine.entry_of_spec(sp); ok_in && (fe_in.tabular || .Columnar_Buffered_Write in fe_in.caps) {
				fr = fe_in.default_framing
			}
		}
		sp = promote_yaml_spec(o, sp)
		w_entry, _ := engine.entry_of_spec(sp)
		v, rok := read_input_view(it.path, stdin_override, stderr_w, alloc, allow_mmap = true, max_memory = o.budget.memory, is_binary = entry_skips_magic_decomp(w_entry))
		if !rok {
			for k in 0 ..< i { input_view_release(&views[k]) }
			delete(views, alloc)
			return EXIT_RUNTIME if v.data_err else EXIT_USAGE
		}
		views[i] = v
		aux_list[i] = {name = it.name, src = v.data, spec = sp, opts = read_opts_of(o, sp, nil), framing = fr}
	}
	sh.aux_views = views
	aux_set, lres := engine.load_aux_sources(plan, aux_list, alloc)
	if lres.err != .None {
		fail_idx := 0
		for it, i in items {
			if it.name == lres.failed { fail_idx = i; break }
		}
		fit := items[fail_idx]
		if lres.read_err != nil {
			_ = print_tape_error(stderr_w, fit.path, lres.read_err, views[fail_idx].data, aux_list[fail_idx].spec)
		} else if stderr_w.procedure != nil {
			if fit.is_uri {
				fmt.wprintf(stderr_w, "stury: error: failed to load source '%s'\n", fit.path)
			} else {
				fmt.wprintf(stderr_w, "stury: error: failed to load --with %s=%s\n", fit.name, fit.path)
			}
		}
		return EXIT_RUNTIME
	}
	sh.aux_set, sh.has_aux = aux_set, true
	return EXIT_OK
}

new_query_worker :: proc(sh: ^Shared_Query_State, alloc: runtime.Allocator, exclusive: bool) -> (^Query_Worker, bool) {
	return stury.session_new_worker(&sh.session, alloc, exclusive)
}

free_query_worker :: proc(w: ^Query_Worker) {
	stury.session_free_worker(w)
}
