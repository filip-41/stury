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
import "stury:jsonpath"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:sql"

MAX_FILES_PARALLEL_BYTES :: 128 * 1024 * 1024

@(private)
Order_Key :: struct {
	file_idx: int,
	lo:       u64,
	rec_idx:  u64,
}

@(private)
Preloaded_Var :: struct {
	name:       string,
	kind:       Var_Kind,
	raw_text:   string,
	raw_owned:  bool,
	has_doc:    bool,
	doc:        tape.Document,
	slurp_docs: []tape.Document,
}

@(private)
Preloaded_Pos :: struct {
	raw_text: string,
	is_json:  bool,
	has_doc:  bool,
	doc:      tape.Document,
}

@(private)
Deferred_Err :: struct {
	key: Order_Key,
	msg: string,
}

@(private)
Merge_State :: struct {
	total_emitted: u64,
	has_last:      bool,
	last_key:      Order_Key,
	last_falsy:    bool,
	has_last_rec:  bool,
	last_rec_key:  Order_Key,
	last_rec_hi:   u64,
	last_was_err:  bool,
	deferred_errs: [dynamic]Deferred_Err,
	has_err:       bool,
	err_key:       Order_Key,
	err_kind:      engine.Exec_Error,
	read_err:      tape.Error,
	halt_code:     int,
	err_msg:       string,
	halt_msg:      string,
	nul_err:       bool,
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

// Unified immutable per-run shared state for jq, JSONPath, and SQL queries.
Shared_Query_State :: struct {
	is_jp:             bool,
	is_sql:            bool,
	o:                 ^Options,
	cfg:               ^Render_Config,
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
	fast_json:         engine.Fast_Json_Mode,
	compact_cfg:       Render_Config,
	env_entries:       []string,
	vars:              []Preloaded_Var,
	pos:               []Preloaded_Pos,
	aux_views:         []Input_View,
	aux_set:           engine.Aux_Set,
	has_aux:           bool,
	sql_shared_joins:  ^sql.Shared_Join_Cache,
	zones:             Zone_Cache,
	needs_overlay:     bool,
	need_record_index: bool,
	serial_flags:      jq.Serial_Flags,
	where_mode:        bool,
	collect_each:      bool,
	budget:            tape.Budget,
	osink:             ^Out_Stream,
	each_join_label:   string,
	serial_worker:     ^Query_Worker,
	direct_tab:        Direct_Tab_Sink,
	direct_tab_bytes:  u64,
	direct_tab_active: bool,
	stderr_w:          io.Writer,
	stderr_lock:       sync.Mutex,
	alloc:             runtime.Allocator,
	alloc_guard:       Locked_Allocator,
	locked_alloc:      runtime.Allocator,
	budget_guard:      Locked_Allocator,
	budget_alloc:      runtime.Allocator,
	pool_lock:         sync.Mutex,
	free_workers:      [dynamic]^Query_Worker,
	merge_lock:        sync.Mutex,
	merge:             Merge_State,
	had_any_err:       i32,
	xml_schema_desc:   ^engine.Schema_Description,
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
Jq_Bridge :: struct {
	w:             ^Query_Worker,
	meta:          engine.Record_Meta,
	emit:          engine.Emitter,
	cfg:           ^Render_Config,
	allow_tabular: bool,
	err:           engine.Exec_Error,
}

@(private)
Jp_Bridge :: struct {
	w:    ^Query_Worker,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	err:  engine.Exec_Error,
}

@(private)
Sql_Bridge :: struct {
	w:    ^Query_Worker,
	meta: engine.Record_Meta,
	emit: engine.Emitter,
	err:  engine.Exec_Error,
}

// Unified per-worker state for jq, JSONPath, and SQL execution.
Query_Worker :: struct {
	shared:       ^Shared_Query_State,
	hooks:        jq.Hooks,
	hook_ctx:     Hook_Ctx,
	h:            query.Heap,
	run:          jq.Run,
	each_run:     jq.Run,
	pred_run:     jq.Run,
	jp_run:       jsonpath.Run,
	sql_run:      sql.Run,
	sql_aux:            []sql.Aux_Table,
	sql_params:         []query.Embed_Var,
	jq_embed_aux:       []query.Embed_Var,
	embed_host:         query.Embed_Host,
	sql_framed:         bool,
	sql_reset_on_taint: bool,
	jq_bridge:    Jq_Bridge,
	jp_bridge:    Jp_Bridge,
	sql_bridge:   Sql_Bridge,
	has_each_run: bool,
	has_pred_run: bool,
	globals:        []query.Value,
	scratch:        [dynamic]u8,
	render_scratch: Render_Scratch,
	where_sb:       strings.Builder,
	tw:              ^engine.Dsv_Writer,
	tw_alloc:        runtime.Allocator,
	tw_stage:        ^[dynamic]u8,
	pipe_tab_header: [dynamic]string,
	pipe_tab_headed: bool,
	pipe_tab_dirty:  bool,
	rtw:             ^Render_Table_Writer,
	cw:              ^Columnar_Writer,
	file_name:      string,
	cur_src:        []u8,
	cur_src_last_nl: int,
	line_scan_pos:  u64,
	line_scan_nl:   i64,
	err_msg:        string,
	halt_msg:     string,
	has_halt:     bool,
	halt_code:    int,
	last_falsy:   bool,
	out_count:    u64,
	has_ok_rec:   bool,
	max_ok_key:   Order_Key,
	has_pipe_line: bool,
	nul_err:      bool,
	is_exclusive: bool,
	alloc:        runtime.Allocator,
}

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
	if memory_limit == 0 && inner.procedure == runtime.heap_allocator().procedure { return inner }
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

@(private)
shared_query_init_base :: proc(o: ^Options, cfg: ^Render_Config, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> ^Shared_Query_State {
	sh := new(Shared_Query_State, alloc)
	sh^ = {
		o           = o,
		cfg         = cfg,
		compact_cfg = {compact = true, colors = DEFAULT_COLORS},
		where_mode  = o.where_mode,
		budget      = o.budget,
		osink       = osink,
		stderr_w    = stderr_w,
		alloc       = alloc,
	}
	sh.locked_alloc = locked_allocator_of(&sh.alloc_guard, alloc)
	sh.budget_alloc = locked_allocator_of(&sh.budget_guard, alloc, o.budget.memory) if o.budget.memory > 0 else sh.locked_alloc
	sh.free_workers = make([dynamic]^Query_Worker, sh.locked_alloc)
	zone_cache_init(&sh.zones, sh.locked_alloc)
	return sh
}

shared_query_init_jq :: proc(o: ^Options, cfg: ^Render_Config, prog: ^jq.Program, plan: ^jq.Plan, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> (sh: ^Shared_Query_State, err: string) {
	sh = shared_query_init_base(o, cfg, osink, stderr_w, alloc)
	sh.main_prog = prog
	sh.used_globals = jq.used_globals_of(prog, alloc)
	sh.ident_main = jq.is_identity(prog)
	to_needs_overlay := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && !te.tabular && te.format != nil && te.format.facts != {} {
			to_needs_overlay = true
		}
	}
	sh.needs_overlay = plan.main.facts || to_needs_overlay
	sh.need_record_index = .Position in plan.serial
	sh.serial_flags = plan.serial
	sh.collect_each = plan.hints.split.kind == .Collect
	if !o.raw && !o.skip_bad && o.budget == {} && (o.dups == .Default || o.dups == .Last) && is_plain_json_output(o, cfg) {
		sh.fast_json = .Compact if o.compact else (.Pretty2 if (!o.tab && o.indent == 2) else .None)
	}
	clone_body :: proc(base: ^jq.Program, body: $T, a: runtime.Allocator) -> ^jq.Program {
		p := new_clone(base^, a)
		p.body = body
		return p
	}
	if o.stream {
		if sp, serrs := jq.compile("tostream", {}, alloc); len(serrs) == 0 { sh.stream_prog = sp } else { jq.destroy_program(sp) }
	}
	sp_h := &plan.hints.split
	if ((sp_h.kind == .Stream || sp_h.kind == .Collect) && !sp_h.has_each) || (sp_h.kind == .Collect && (!sp_h.has_tail || plan.tail_body == nil)) {
		if ip, ierrs := jq.compile(".", {}, alloc); len(ierrs) == 0 { sh.ident_prog = ip } else { jq.destroy_program(ip) }
	}
	if (sp_h.kind == .Stream || sp_h.kind == .Collect || (sp_h.kind == .Length && sp_h.has_each)) && (!sp_h.has_each || plan.each_body != nil) {
		if sp_h.has_each { sh.each_prog = clone_body(prog, plan.each_body, alloc) } else if sh.ident_prog != nil { sh.each_prog = new_clone(sh.ident_prog^, alloc) }
	}
	if sp_h.kind == .Collect {
		if sp_h.has_tail && plan.tail_body != nil { sh.tail_prog = clone_body(prog, plan.tail_body, alloc) } else if sh.ident_prog != nil { sh.tail_prog = new_clone(sh.ident_prog^, alloc) }
	}
	if plan.hints.conditional.active && plan.hints.conditional.cmp.op == .None && plan.pred_body != nil {
		sh.pred_prog = clone_body(prog, plan.pred_body, alloc)
	}
	if len(sh.used_globals) == 0 || sh.used_globals[0] {
		if ev, ev_err := os.environ(alloc); ev_err == nil { sh.env_entries = ev }
	}

	if verr := preload_shared_vars(sh, o, alloc); verr != "" {
		shared_query_destroy(sh)
		return nil, verr
	}

	sh.pos = make([]Preloaded_Pos, len(o.positional), alloc)
	for ps, i in o.positional {
		pp := Preloaded_Pos{raw_text = ps.raw, is_json = ps.is_json}
		if ps.is_json {
			raw_b := transmute([]u8)ps.raw
			doc, derr := engine.build(raw_b, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
			if derr != nil {
				sh.pos[i] = pp
				shared_query_destroy(sh)
				lbl := fmt.aprintf("invalid JSON for --jsonargs: %s", ps.raw, allocator = alloc)
				defer delete(lbl, alloc)
				return nil, format_arg_parse_err(lbl, raw_b, derr, alloc)
			}
			pp.doc, pp.has_doc = doc, true
		}
		sh.pos[i] = pp
	}
	return sh, ""
}

shared_query_destroy :: proc(sh: ^Shared_Query_State) {
	if sh == nil { return }
	a := sh.alloc
	for w in sh.free_workers { free_query_worker(w) }
	delete(sh.free_workers)
	if sh.sql_shared_joins != nil { sql.shared_join_cache_destroy(sh.sql_shared_joins) }
	if sh.has_aux { engine.destroy_aux_set(&sh.aux_set) }
	for &av in sh.aux_views { input_view_release(&av) }
	delete(sh.aux_views, a)
	for &pv in sh.vars {
		if pv.has_doc { tape.destroy_document(&pv.doc) }
		for &sd in pv.slurp_docs { tape.destroy_document(&sd) }
		delete(pv.slurp_docs, a)
		if pv.raw_owned { delete(pv.raw_text, a) }
	}
	delete(sh.vars, a)
	for &pp in sh.pos {
		if pp.has_doc { tape.destroy_document(&pp.doc) }
	}
	delete(sh.pos, a)
	for e in sh.env_entries { delete(e, a) }
	delete(sh.env_entries, a)
	for de in sh.merge.deferred_errs { delete(de.msg, sh.locked_alloc) }
	delete(sh.merge.deferred_errs)
	if sh.merge.err_msg != "" { delete(sh.merge.err_msg, sh.locked_alloc) }
	if sh.merge.halt_msg != "" { delete(sh.merge.halt_msg, sh.locked_alloc) }
	free(sh.each_prog, a)
	free(sh.pred_prog, a)
	free(sh.tail_prog, a)
	jq.destroy_program(sh.stream_prog)
	jq.destroy_program(sh.ident_prog)
	delete(sh.used_globals, a)
	zone_cache_destroy(&sh.zones)
	locked_allocator_destroy(&sh.budget_guard)
	locked_allocator_destroy(&sh.alloc_guard)
	free(sh, a)
}

@(private)
preload_shared_vars :: proc(sh: ^Shared_Query_State, o: ^Options, alloc: runtime.Allocator) -> string {
	sh.vars = make([]Preloaded_Var, len(o.vars), alloc)
	for vs, i in o.vars {
		pv := Preloaded_Var{name = vs.name, kind = vs.kind}
		switch vs.kind {
		case .Arg:
			pv.raw_text = vs.raw
		case .Arg_Json:
			raw_b := transmute([]u8)vs.raw
			doc, derr := engine.build(raw_b, engine.spec_of_id(.Json), {budget = o.budget}, alloc)
			if derr != nil {
				sh.vars[i] = pv
				lbl := fmt.aprintf("invalid JSON text passed to --argjson: %s", vs.raw, allocator = alloc)
				defer delete(lbl, alloc)
				return format_arg_parse_err(lbl, raw_b, derr, alloc)
			}
			pv.doc, pv.has_doc = doc, true
		case .Raw_File, .Slurp_File:
			f_var, ferr_var := open_input_path(vs.raw, alloc)
			if ferr_var != nil {
				sh.vars[i] = pv
				flag_s := "--rawfile" if vs.kind == .Raw_File else "--slurpfile"
				return fmt.aprintf("%s %s %s: Could not open %s: %s", flag_s, vs.name, vs.raw, vs.raw, format_os_error(ferr_var), allocator = alloc)
			}
			data, rok_var := read_open_file_heap(f_var, vs.raw, 0, io.Writer{}, alloc)
			os.close(f_var)
			if !rok_var {
				sh.vars[i] = pv
				flag_s := "--rawfile" if vs.kind == .Raw_File else "--slurpfile"
				return fmt.aprintf("%s %s %s: Could not read %s", flag_s, vs.name, vs.raw, vs.raw, allocator = alloc)
			}
			pv.raw_text, pv.raw_owned = string(data), true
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
					sh.vars[i] = pv
					lbl := fmt.aprintf("parse error in --slurpfile %s", vs.raw, allocator = alloc)
					defer delete(lbl, alloc)
					return format_arg_parse_err(lbl, bad_src, bad_err, alloc)
				}
				pv.slurp_docs = docs[:]
			}
		}
		sh.vars[i] = pv
	}
	return ""
}

@(private)
build_shared_sql_join_cache :: proc(sh: ^Shared_Query_State, alloc: runtime.Allocator) {
	if sh == nil || !sh.is_sql || sh.sql_prog == nil || !sh.has_aux || len(sh.aux_set.bindings) == 0 {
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
	cache, cend := sql.shared_join_cache_build(sh.sql_prog, load_aux, &sh.aux_set, sh.budget, alloc)
	if cend == .Done && cache != nil {
		sh.sql_shared_joins = cache
	}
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
	// Collect explicit `--with` sources plus any quoted URI sources (`is_uri == true`) from `plan.aux`.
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
			if !pa.is_uri || pa.name == "" {
				continue
			}
			dup := false
			for it in items {
				if it.name == pa.name {
					dup = true
					break
				}
			}
			if !dup {
				append(&items, Aux_Spec_Item{
					name   = pa.name,
					path   = pa.name,
					is_uri = true,
				})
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
			if fe_in, ok_in := engine.entry_of_spec(sp); ok_in && (fe_in.tabular || fe_in.family == .Parquet || fe_in.family == .Arrow) {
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

build_globals_from_shared :: proc(h: ^query.Heap, prog: ^jq.Program, sh: ^Shared_Query_State, alloc: runtime.Allocator) -> ([]query.Value, bool) {
	globals := make([]query.Value, len(prog.globals), alloc)
	for &g in globals { g = query.NULL }
	ok := false
	defer if !ok {
		for g in globals { query.release(h, g) }
		delete(globals, alloc)
	}

	if global_needed(sh.used_globals, 0) {
		env_obj, eok := query.make_object(h, len(sh.env_entries))
		if eok != .Ok { return nil, false }
		for entry in sh.env_entries {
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
	}

	args_slot, build_cfg_slot := -1, -1
	need_any_var := false
	for name, idx in prog.globals {
		if !global_needed(sh.used_globals, idx) { continue }
		if name == "ARGS" {
			args_slot = idx
		} else if name == "JQ_BUILD_CONFIGURATION" {
			build_cfg_slot = idx
			if has_var_spec(sh.o.vars[:], "JQ_BUILD_CONFIGURATION") { need_any_var = true }
		} else if idx >= 2 {
			need_any_var = true
		}
	}
	need_prog_args := global_needed(sh.used_globals, 1)

	prog_args, named_obj := query.ABSENT, query.ABSENT
	defer {
		if prog_args.kind != .Absent { query.release(h, prog_args) }
		if named_obj.kind != .Absent { query.release(h, named_obj) }
	}
	if need_prog_args || args_slot >= 0 {
		ps: query.Status
		prog_args, ps = query.make_array(h, len(sh.pos))
		if ps != .Ok { return nil, false }
		for pp in sh.pos {
			v: query.Value; st: query.Status
			if pp.is_json { v, st = query.document_value(h, pp.doc, owned = false) } else { v, st = query.text_value(h, pp.raw_text) }
			if st != .Ok || query.append_owned(h, &prog_args, v) != .Ok { return nil, false }
		}
		if need_prog_args { globals[1] = query.retain(prog_args) }
	}
	if args_slot >= 0 {
		ns: query.Status
		named_obj, ns = query.make_object(h, len(sh.vars))
		if ns != .Ok { return nil, false }
	}
	if need_any_var || args_slot >= 0 {
		for pv in sh.vars {
			slot := find_global_slot(prog, pv.name)
			if slot < 0 || (args_slot < 0 && !global_needed(sh.used_globals, slot)) { continue }
			val: query.Value
			st := query.Status.Ok
			switch pv.kind {
			case .Arg, .Raw_File: val, st = query.text_value(h, pv.raw_text)
			case .Arg_Json:       val, st = query.document_value(h, pv.doc, owned = false)
			case .Slurp_File:
				val, st = query.make_array(h, len(pv.slurp_docs))
				if st == .Ok {
					for sd in pv.slurp_docs {
						dv, dst := query.document_value(h, sd, owned = false)
						if dst != .Ok || query.append_owned(h, &val, dv) != .Ok {
							query.release(h, val)
							st = .Error
							break
						}
					}
				}
			}
			if st != .Ok { return nil, false }
			if global_needed(sh.used_globals, slot) && (globals[slot].kind == .Null || globals[slot].kind == .Absent) {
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
	if sh.has_aux && need_any_var {
		for &b in sh.aux_set.bindings {
			slot := find_global_slot(prog, b.name)
			if slot < 0 || !global_needed(sh.used_globals, slot) { continue }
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
	if build_cfg_slot >= 0 && !has_var_spec(sh.o.vars[:], "JQ_BUILD_CONFIGURATION") {
		if bv, bs := query.text_value(h, BUILD_CONFIG); bs == .Ok {
			query.release(h, globals[build_cfg_slot])
			globals[build_cfg_slot] = bv
		}
	}
	ok = true
	return globals, true
}

@(private = "file")
hook_msg :: proc(sh: ^Shared_Query_State, v: query.Value, h: ^query.Heap, is_debug: bool) {
	if sh.stderr_w.procedure == nil { return }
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

new_query_worker :: proc(sh: ^Shared_Query_State, alloc: runtime.Allocator, exclusive: bool) -> (^Query_Worker, bool) {
	w, werr := new(Query_Worker, alloc)
	if werr != nil || w == nil { return nil, false }
	w^ = {
		shared       = sh,
		scratch      = make([dynamic]u8, 0, 256, alloc),
		where_sb     = strings.builder_make(alloc),
		is_exclusive = exclusive,
		alloc        = alloc,
	}
	render_scratch_init(&w.render_scratch, alloc)
	heap_alloc := sh.budget_alloc if sh.budget_alloc.procedure != nil else alloc
	query.heap_init(&w.h, heap_alloc, memory_limit = sh.budget.memory, depth = int(sh.budget.depth))
	if sh.is_jp {
		jsonpath.run_init(&w.jp_run, sh.jp_prog, &w.h, {want_paths = sh.where_mode, budget = sh.budget})
		return w, true
	}
	if sh.is_sql {
		w.embed_host = {
			data       = w,
			debug      = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg((^Query_Worker)(d).shared, v, h, true) },
			stderr     = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg((^Query_Worker)(d).shared, v, h, false) },
			now        = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
			random     = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
			parse_json = engine.parse_json_hook,
		}
		if len(sh.vars) > 0 {
			params, perr := make([]query.Embed_Var, len(sh.vars), alloc)
			if perr != nil {
				strings.builder_destroy(&w.where_sb)
				render_scratch_destroy(&w.render_scratch)
				delete(w.scratch)
				query.heap_destroy(&w.h)
				free(w, alloc)
				return nil, false
			}
			for pv, i in sh.vars {
				val: query.Value
				st := query.Status.Ok
				switch pv.kind {
				case .Arg, .Raw_File: val, st = query.text_value(&w.h, pv.raw_text)
				case .Arg_Json:       val, st = query.document_value(&w.h, pv.doc, owned = false)
				case .Slurp_File:
					val, st = query.make_array(&w.h, len(pv.slurp_docs))
					if st == .Ok {
						for sd in pv.slurp_docs {
							dv, dst := query.document_value(&w.h, sd, owned = false)
							if dst != .Ok || query.append_owned(&w.h, &val, dv) != .Ok {
								query.release(&w.h, val)
								st = .Error
								break
							}
						}
					}
				}
				if st != .Ok {
					for j in 0 ..< i { query.release(&w.h, params[j].value) }
					delete(params, alloc)
					strings.builder_destroy(&w.where_sb)
					render_scratch_destroy(&w.render_scratch)
					delete(w.scratch)
					query.heap_destroy(&w.h)
					free(w, alloc)
					return nil, false
				}
				params[i] = {name = pv.name, value = val}
			}
			w.sql_params = params
		}
		if sh.has_aux && len(sh.aux_set.bindings) > 0 {
			tbls, terr := make([]sql.Aux_Table, len(sh.aux_set.bindings), alloc)
			if terr != nil {
				for p in w.sql_params { query.release(&w.h, p.value) }
				delete(w.sql_params, alloc)
				strings.builder_destroy(&w.where_sb)
				render_scratch_destroy(&w.render_scratch)
				delete(w.scratch)
				query.heap_destroy(&w.h)
				free(w, alloc)
				return nil, false
			}
			for &b, i in sh.aux_set.bindings {
				v, vs := engine.aux_binding_to_value(&b, &w.h)
				if vs != .Ok {
					for j in 0 ..< i { query.release(&w.h, tbls[j].value) }
					delete(tbls, alloc)
					for p in w.sql_params { query.release(&w.h, p.value) }
					delete(w.sql_params, alloc)
					strings.builder_destroy(&w.where_sb)
					render_scratch_destroy(&w.render_scratch)
					delete(w.scratch)
					query.heap_destroy(&w.h)
					free(w, alloc)
					return nil, false
				}
				tbls[i] = {name = b.name, value = v}
			}
			w.sql_aux = tbls
		}
		if sql.run_init(&w.sql_run, sh.sql_prog, &w.h, w.sql_aux, {
			budget       = sh.budget,
			params       = w.sql_params,
			shared_joins = sh.sql_shared_joins,
			embed_host   = &w.embed_host,
		}) != .Done {
			sql.run_destroy(&w.sql_run)
			for a in w.sql_aux { query.release(&w.h, a.value) }
			delete(w.sql_aux, alloc)
			for p in w.sql_params { query.release(&w.h, p.value) }
			delete(w.sql_params, alloc)
			strings.builder_destroy(&w.where_sb)
			render_scratch_destroy(&w.render_scratch)
			delete(w.scratch)
			query.heap_destroy(&w.h)
			free(w, alloc)
			return nil, false
		}
		return w, true
	}
	globs, gok := build_globals_from_shared(&w.h, sh.main_prog, sh, alloc)
	if !gok {
		strings.builder_destroy(&w.where_sb)
		render_scratch_destroy(&w.render_scratch)
		delete(w.scratch)
		query.heap_destroy(&w.h)
		free(w, alloc)
		return nil, false
	}
	w.globals = globs
	if sh.has_aux && len(sh.aux_set.bindings) > 0 && (len(sh.main_prog.embeds) > 0 || (sh.tail_prog != nil && len(sh.tail_prog.embeds) > 0)) {
		eaux, earr_err := make([]query.Embed_Var, len(sh.aux_set.bindings), alloc)
		if earr_err != nil {
			for g in w.globals { query.release(&w.h, g) }
			delete(w.globals, alloc)
			strings.builder_destroy(&w.where_sb)
			render_scratch_destroy(&w.render_scratch)
			delete(w.scratch)
			query.heap_destroy(&w.h)
			free(w, alloc)
			return nil, false
		}
		for &b, i in sh.aux_set.bindings {
			v, vs := engine.aux_binding_to_value(&b, &w.h)
			if vs != .Ok {
				for j in 0 ..< i { query.release(&w.h, eaux[j].value) }
				delete(eaux, alloc)
				for g in w.globals { query.release(&w.h, g) }
				delete(w.globals, alloc)
				strings.builder_destroy(&w.where_sb)
				render_scratch_destroy(&w.render_scratch)
				delete(w.scratch)
				query.heap_destroy(&w.h)
				free(w, alloc)
				return nil, false
			}
			eaux[i] = {name = b.name, value = v, is_aux = true}
		}
		w.jq_embed_aux = eaux
	}
	w.hook_ctx = {o = sh.o, stderr_w = sh.stderr_w, alloc = alloc}
	w.hooks = {
		data              = w,
		markup            = engine.markup_hook,
		parse_json        = engine.parse_json_hook,
		now               = proc(_: rawptr) -> f64 { return f64(time.time_to_unix_nano(time.now())) / 1e9 },
		random            = proc(_: rawptr, b: []u8) { runtime.rand_bytes(b) },
		debug             = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg((^Query_Worker)(d).shared, v, h, true) },
		stderr            = proc(d: rawptr, v: query.Value, h: ^query.Heap) { hook_msg((^Query_Worker)(d).shared, v, h, false) },
		input             = proc(d: rawptr, h: ^query.Heap) -> (query.Value, bool, query.Status) { return hook_next_input(&(^Query_Worker)(d).hook_ctx, h) },
		input_filename    = proc(d: rawptr, h: ^query.Heap) -> (query.Value, query.Status) {
			fp := (^Query_Worker)(d).hook_ctx.file_path
			if fp == "" || fp == "<null>" { return query.NULL, .Ok }
			return query.text_value(h, fp)
		},
		input_line_number = proc(d: rawptr) -> i64 { return (^Query_Worker)(d).hook_ctx.line_number },
		zone              = proc(d: rawptr, secs: i64) -> (jq.Zone, bool) { return local_zone_at(&(^Query_Worker)(d).shared.zones, secs) },
	}
	jq_ropts := jq.Run_Options{hooks = &w.hooks, steps = int(min(sh.budget.steps, u64(max(int)))), embed_vars = w.jq_embed_aux}
	jq.run_init(&w.run, sh.main_prog, &w.h, globs, jq_ropts)
	if sh.each_prog != nil { jq.run_init(&w.each_run, sh.each_prog, &w.h, globs, jq_ropts); w.has_each_run = true }
	if sh.pred_prog != nil { jq.run_init(&w.pred_run, sh.pred_prog, &w.h, globs, jq_ropts); w.has_pred_run = true }
	return w, true
}

free_query_worker :: proc(w: ^Query_Worker) {
	if w == nil { return }
	a := w.alloc
	if w.shared != nil && w.shared.is_jp {
		jsonpath.run_destroy(&w.jp_run)
	} else if w.shared != nil && w.shared.is_sql {
		sql.run_destroy(&w.sql_run)
		for aux_t in w.sql_aux { query.release(&w.h, aux_t.value) }
		delete(w.sql_aux, a)
		for p in w.sql_params { query.release(&w.h, p.value) }
		delete(w.sql_params, a)
	} else {
		hook_ctx_close(&w.hook_ctx)
		if w.has_each_run { jq.run_destroy(&w.each_run) }
		if w.has_pred_run { jq.run_destroy(&w.pred_run) }
		jq.run_destroy(&w.run)
		for ea in w.jq_embed_aux { query.release(&w.h, ea.value) }
		delete(w.jq_embed_aux, a)
		for g in w.globals { query.release(&w.h, g) }
		delete(w.globals, a)
	}
	delete(w.scratch)
	render_scratch_destroy(&w.render_scratch)
	strings.builder_destroy(&w.where_sb)
	if w.err_msg != "" { delete(w.err_msg, a) }
	if w.halt_msg != "" { delete(w.halt_msg, a) }
	if w.tw != nil {
		ta := w.tw_alloc if w.tw_alloc.procedure != nil else a
		engine.dsv_writer_drop(w.tw)
		free(w.tw, ta)
	}
	if w.tw_stage != nil {
		ta := w.tw_alloc if w.tw_alloc.procedure != nil else a
		delete(w.tw_stage^)
		free(w.tw_stage, ta)
		w.tw_stage = nil
	}
	for hname in w.pipe_tab_header { delete(hname, a) }
	delete(w.pipe_tab_header)
	if w.rtw != nil {
		ra := w.rtw.allocator if w.rtw.allocator.procedure != nil else a
		render_table_writer_drop(w.rtw)
		free(w.rtw, ra)
	}
	if w.cw != nil {
		ca := w.cw.allocator if w.cw.allocator.procedure != nil else a
		columnar_writer_drop(w.cw)
		free(w.cw, ca)
	}
	query.heap_destroy(&w.h)
	free(w, a)
}
