package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "stury:engine"
import "stury:lang/jq"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

MAX_FILES_PARALLEL_BYTES :: 128 * 1024 * 1024

Order_Key :: stury.Order_Key
Query_Worker :: stury.Query_Worker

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
Static_Tab_Sink :: struct {
	osink:          ^Out_Stream,
	header:         []u8,
	header_emitted: bool,
}

@(private)
Quarantine_Bad_Ctx :: struct {
	qw:            ^Quarantine_Writer,
	osink:         ^Out_Stream,
	display:       string,
	src:           []u8,
	sp:            engine.Spec,
	fr:            engine.Framing,
	ignoring:      bool,
	skip_active:   bool,
	stream_errors: bool,
	seq:           bool,
	redact:        bool,
	bad_cnt:       i64,
	scan_off:      u64,
	rec_seen:      i64,
	stderr_w:      io.Writer,
	alloc:         runtime.Allocator,
}

// CLI-specific per-worker state attached to `stury.Query_Worker.user_data`.
@(private)
Cli_Worker_Extra :: struct {
	hook_ctx:        Hook_Ctx,
	each_file_o:     Options,
	render_scratch:    Render_Scratch,
	where_sb:          strings.Builder,
	path_sb:           strings.Builder,
	path_scratch:      tape.Node_Path,
	rec_place:         tape.Place,
	first_rec_place:   tape.Place,
	rec_index:         u64,
	rec_is_framed:     bool,
	rec_lines:         tape.Line_Index,
	rec_lines_src_ptr: rawptr,
	rec_lines_src_len: int,
	tw:                ^engine.Dsv_Writer,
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
	line_offset:     i64,
	mmap_releaser:   ^Mmap_Releaser,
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
	static_tab_cols:   []string,
	static_tab_header: []u8,
	static_tab_delim:  u8,
	static_tab_sink:   Static_Tab_Sink,
	static_tab_active: bool,
	stderr_w:          io.Writer,
	stderr_lock:       sync.Mutex,
	deferred_errs:       [dynamic]Deferred_Err,
	budget_guard:        Locked_Allocator,
	where_used_fallback: i32,
}

@(private)
Hook_Ctx :: struct {
	o:                  ^Options,
	paths:              []string,
	stdin_override:     Maybe([]u8),
	file_idx:           int,
	base_file_index:    int,
	cur_file_index:     i64,
	doc_index:          i64,
	next_doc_index:     i64,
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
	js_prev_bytes:      u64,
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
	xml_sc_cache:       ^Schema_Cache,
	cur_o:              Options,
	cur_fp:             File_Policy,
	has_cur_fp:         bool,
	cur_xml_desc:       ^engine.Schema_Description,
	stderr_w:           io.Writer,
	alloc:              runtime.Allocator,
}

@(private)
needs_provenance :: #force_inline proc "contextless" (o: ^Options) -> bool {
	return o.where_mode || o.path_out != .None
}

@(private)
is_plain_json_output :: proc "contextless" (o: ^Options, cfg: ^Render_Config) -> bool {
	return !o.join && !o.raw0 && !o.sort_keys && !o.ascii && !cfg.color && !cfg.seq &&
		!cfg.to_tabular && !cfg.to_columnar && !cfg.to_non_json && cfg.to_render == .None && !needs_provenance(o) && !o.exit_status
}

@(private)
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
	if sh.o.path_out != .None {
		ex.path_sb = strings.builder_make(w.alloc)
	}
	render_scratch_init(&ex.render_scratch, w.alloc)
	w.user_data = ex

	w.embed_host = {
		data       = w,
		debug      = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg(sh_of((^Query_Worker)(d)), v, h, true) },
		stderr     = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg(sh_of((^Query_Worker)(d)), v, h, false) },
		now        = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
		random     = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
		parse_json = engine.parse_json_hook,
		decode     = engine.decode_hook,
		encode     = engine.encode_hook,
	}
	if sh.lang == .Jq {
		w.hooks = {
			data              = w,
			markup            = engine.markup_hook,
			parse_json        = w.embed_host.parse_json,
			now               = w.embed_host.now,
			random            = w.embed_host.random,
			debug             = w.embed_host.debug,
			stderr            = w.embed_host.stderr,
			input             = proc(d: rawptr, h: ^query.Heap) -> (query.Value, bool, query.Status) { return hook_next_input(&cw_extra((^Query_Worker)(d)).hook_ctx, h) },
			input_filename    = proc(d: rawptr, h: ^query.Heap) -> (query.Value, query.Status) {
				fp := cw_extra((^Query_Worker)(d)).hook_ctx.file_path
				if fp == "" || fp == "<null>" { return query.NULL, .Ok }
				return query.text_value(h, fp)
			},
			input_line_number = proc(d: rawptr) -> i64 { return cw_extra((^Query_Worker)(d)).hook_ctx.line_number },
			doc_index         = proc(d: rawptr) -> i64 { return cw_extra((^Query_Worker)(d)).hook_ctx.doc_index },
			file_index        = proc(d: rawptr) -> i64 { return cw_extra((^Query_Worker)(d)).hook_ctx.cur_file_index },
			zone              = proc(d: rawptr, secs: i64) -> (jq.Zone, bool) { return local_zone_at(&sh_of((^Query_Worker)(d)).zones, secs) },
			embed_host        = &w.embed_host,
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
	strings.builder_destroy(&ex.path_sb)
	tape.destroy_node_path(&ex.path_scratch)
	tape.destroy_line_index(&ex.rec_lines)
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
	ex.hook_ctx.doc_index, ex.hook_ctx.cur_file_index, ex.hook_ctx.next_doc_index, ex.hook_ctx.base_file_index = 0, 0, 0, 0
	ex.rec_place, ex.first_rec_place, ex.rec_index, ex.rec_is_framed = {}, {}, 0, false
	tape.destroy_line_index(&ex.rec_lines)
	ex.rec_lines_src_ptr, ex.rec_lines_src_len = nil, 0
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

@(private = "file")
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

@(private = "file")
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
		want_paths        = needs_provenance(o),
		track_exit_status = o.exit_status,
		with_attrs        = o.with_attrs,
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
		fast_json = .Compact if cfg.compact else (.Pretty2 if (!cfg.tab && cfg.indent == 2) else .None)
	}
	stury.session_init_sql(&sh.session, prog, {
		budget            = o.budget,
		budget_alloc      = balloc,
		budget_exceeded   = &sh.budget_guard.exceeded if o.budget.memory > 0 else nil,
		want_paths        = needs_provenance(o),
		track_exit_status = o.exit_status,
		fast_json         = fast_json,
		with_attrs        = o.with_attrs,
		vars              = sh.cli_vars,
		hooks             = cli_session_hooks(sh),
	}, alloc)
	zone_cache_init(&sh.zones, sh.locked_alloc)
	if cfg.to_tabular && can_direct_tabular(o, cfg, cfg.to_spec) {
		if cols, cok := stury.sql_static_select_columns(prog, alloc); cok {
			delim := u8('\t')
			if te, tok := engine.entry_of_spec(cfg.to_spec); tok && te.id == .Csv {
				delim = ','
			}
			sh.static_tab_cols = cols
			sh.static_tab_delim = delim
			if !o.dsv_out.no_header {
				hbuf := make([dynamic]u8, 0, 64, alloc)
				hok := true
				for cname, ci in cols {
					if ci > 0 {
						if _, aerr := append(&hbuf, delim); aerr != nil { hok = false; break }
					}
					if cerr := engine.append_dsv_cell_text(&hbuf, cname, delim, is_hdr = true, at_start = ci == 0); cerr != nil {
						hok = false
						break
					}
				}
				if hok {
					if _, aerr := append(&hbuf, '\n'); aerr != nil { hok = false }
				}
				if hok {
					sh.static_tab_header = hbuf[:]
				} else {
					delete(hbuf)
					delete(sh.static_tab_cols, alloc)
					sh.static_tab_cols = nil
				}
			}
		}
	}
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
		fast_json = .Compact if cfg.compact else (.Pretty2 if (!cfg.tab && cfg.indent == 2) else .None)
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
		want_paths        = needs_provenance(o),
		track_exit_status = o.exit_status,
		needs_overlay     = to_needs_overlay,
		need_stream_prog  = o.stream,
		with_attrs        = o.with_attrs,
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
		fast_json = .Compact if cfg.compact else (.Pretty2 if (!cfg.tab && cfg.indent == 2) else .None)
	}
	stury.session_init_jq(&sh.session, parent.main_prog, plan, {
		budget            = o.budget,
		budget_alloc      = balloc,
		budget_exceeded   = &sh.budget_guard.exceeded if o.budget.memory > 0 else nil,
		want_paths        = needs_provenance(o),
		track_exit_status = o.exit_status,
		needs_overlay     = to_needs_overlay,
		need_stream_prog  = o.stream,
		with_attrs        = o.with_attrs,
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
	delete(sh.static_tab_cols, a)
	delete(sh.static_tab_header, a)
	destroy_cli_preloaded(sh, a)
	free(sh, a)
}

new_query_worker :: proc(sh: ^Shared_Query_State, alloc: runtime.Allocator, exclusive: bool) -> (^Query_Worker, bool) {
	return stury.session_new_worker(&sh.session, alloc, exclusive)
}

free_query_worker :: proc(w: ^Query_Worker) {
	stury.session_free_worker(w)
}
