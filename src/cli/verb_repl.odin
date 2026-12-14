package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Interactive TTY-gated pipeline REPL (`stury --repl`):
// Reads input once into memory (respecting `--max-memory`), reads filter lines from the
// controlling terminal (`/dev/tty` on Unix, `CONIN$` on Windows, or `repl_input_override` in tests),
// caches compiled filters via `serve`'s LRU compile cache, previews results on stderr, and emits
// the final successful filter's evaluated output to stdout on clean exit (`:quit` / EOF).

@(private = "file")
Repl_Input :: struct {
	disp:       string,
	raw:        []u8,
	sp:         engine.Spec,
	fr:         engine.Framing,
	view:       Input_View,
	has_view:   bool,
	owned_raw:  bool,
	raw_alloc:  runtime.Allocator,
}

@(private = "file")
repl_input_destroy :: proc(ri: ^Repl_Input) {
	if ri.has_view {
		input_view_release(&ri.view)
		ri.has_view = false
	}
	if ri.owned_raw && len(ri.raw) > 0 {
		delete(ri.raw, ri.raw_alloc)
		ri.owned_raw = false
	}
	ri.raw = nil
}

@(private = "file")
REPL_MAX_LINE_BYTES :: 1 << 20 // 1 MiB cap on interactive filter lines

@(private = "file")
Repl_Read_Status :: enum u8 {
	Ok,
	Eof,
	Too_Long,
	Out_Of_Memory,
}

@(private = "file")
Repl_Cmd_Reader :: struct {
	file:       ^os.File,
	close_file: bool,
	mem:        []u8,
	pos:        int,
	from_mem:   bool,
	buf:        [4096]u8,
	buf_pos:    int,
	buf_len:    int,
}

@(private = "file")
repl_cmd_reader_close :: proc(r: ^Repl_Cmd_Reader) {
	if r != nil && r.close_file && r.file != nil {
		os.close(r.file)
		r.file = nil
		r.close_file = false
	}
}

@(private = "file")
repl_open_controlling_tty :: proc() -> (f: ^os.File, ok: bool) {
	when ODIN_OS == .WASI {
		return nil, false
	} else when ODIN_OS == .Windows {
		tf, err := os.open("CONIN$", {.Read})
		if err != nil {
			return nil, false
		}
		if !os.is_tty(tf) {
			os.close(tf)
			return nil, false
		}
		return tf, true
	} else {
		tf, err := os.open("/dev/tty", {.Read})
		if err != nil {
			return nil, false
		}
		if !os.is_tty(tf) {
			os.close(tf)
			return nil, false
		}
		return tf, true
	}
}

@(private = "file")
repl_read_line :: proc(r: ^Repl_Cmd_Reader, line_buf: ^[dynamic]u8) -> (line: string, st: Repl_Read_Status) {
	clear(line_buf)
	if r.from_mem {
		if r.pos >= len(r.mem) {
			return "", .Eof
		}
		start := r.pos
		rel := bytes.index_byte(r.mem[start:], '\n')
		end: int
		if rel >= 0 {
			end = start + rel
			r.pos = end + 1
		} else {
			end = len(r.mem)
			r.pos = end
		}
		if end > start && r.mem[end - 1] == '\r' {
			end -= 1
		}
		if end - start > REPL_MAX_LINE_BYTES {
			return "", .Too_Long
		}
		return string(r.mem[start:end]), .Ok
	}

	got_any := false
	too_long := false
	oom := false
	for {
		if r.buf_pos >= r.buf_len {
			n, err := os.read(r.file, r.buf[:])
			if n > 0 {
				r.buf_pos = 0
				r.buf_len = n
			} else if err != nil || n == 0 {
				if !got_any {
					return "", .Eof
				}
				break
			}
		}
		got_any = true
		avail := r.buf[r.buf_pos:r.buf_len]
		nl := bytes.index_byte(avail, '\n')
		chunk := avail[:nl] if nl >= 0 else avail
		if !too_long && !oom {
			if len(line_buf^) + len(chunk) > REPL_MAX_LINE_BYTES {
				too_long = true
				clear(line_buf)
			} else if len(chunk) > 0 {
				if _, aerr := append(line_buf, ..chunk); aerr != nil {
					oom = true
					clear(line_buf)
				}
			}
		}
		if nl >= 0 {
			r.buf_pos += nl + 1
			break
		}
		r.buf_pos = r.buf_len
	}
	if too_long {
		return "", .Too_Long
	}
	if oom {
		return "", .Out_Of_Memory
	}
	if len(line_buf^) > 0 && line_buf^[len(line_buf^) - 1] == '\r' {
		pop(line_buf)
	}
	return string(line_buf^[:]), .Ok
}

@(private = "file")
repl_flush_writer :: proc(w: io.Writer) {
	if w.procedure == nil {
		return
	}
	if f, has_f := io.to_flusher(w); has_f {
		_ = io.flush(f)
	}
}

@(private = "file")
Repl_Emit_Collector :: struct {
	items_buf:       [dynamic]u8,
	count:           u64,
	last_falsy:      bool,
	oom:             bool,
	output_limit:    u64,
	output_from_mem: bool,
	output_exceeded: bool,
	bguard:          ^Locked_Allocator,
	balloc:          runtime.Allocator,
}

@(private = "file")
repl_json_is_falsy :: proc(b: []u8) -> bool {
	s := bytes.trim_space(b)
	return string(s) == "false" || string(s) == "null"
}

@(private = "file")
repl_emit_collect_cb :: proc(ctx: rawptr, json_bytes: []u8) -> bool {
	c := (^Repl_Emit_Collector)(ctx)
	if c.oom || c.output_exceeded || (c.bguard != nil && sync.atomic_load(&c.bguard.exceeded) != 0) {
		if !c.output_exceeded { c.oom = true }
		return false
	}
	if c.output_limit > 0 {
		add := u64(len(json_bytes)) + (1 if c.count > 0 else 0)
		cur := u64(len(c.items_buf))
		if add > c.output_limit - min(cur, c.output_limit) {
			c.output_exceeded = true
			return false
		}
	}
	if c.count > 0 {
		if _, err := append(&c.items_buf, ','); err != nil {
			c.oom = true
			return false
		}
	}
	if _, err := append(&c.items_buf, ..json_bytes); err != nil {
		c.oom = true
		return false
	}
	c.count += 1
	c.last_falsy = repl_json_is_falsy(json_bytes)
	return true
}

@(private = "file")
repl_jp_emit_cb :: proc(ctx: rawptr, json_bytes: []u8, _: string) -> bool {
	return repl_emit_collect_cb(ctx, json_bytes)
}

// Budget diagnostic for a query-output amplification-cap exceed in preview/final
// rendering (mirrors the CLI `report_out_stream_error` wording).
@(private = "file")
repl_query_output_cap_msg :: proc(from_mem: bool, alloc: runtime.Allocator) -> string {
	return fmt.aprintf("budget exceeded: %s", query_output_cap_msg(from_mem), allocator = alloc)
}

// Formats a parsed array document of emitted values (`doc`) according to `cfg` into `out_buf`.
@(private = "file")
repl_render_doc :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	doc: ^tape.Document,
	count: u64,
	out_buf: ^[dynamic]u8,
	eval_budget: tape.Budget,
	bguard: ^Locked_Allocator,
	balloc: runtime.Allocator,
	input_bytes: u64,
	alloc: runtime.Allocator,
) -> (err_msg: string) {
	clear(out_buf)
	if count == 0 {
		return ""
	}

	// Table / Markdown or non-JSON `--to` formats.
	if o.has_to && (o.to_render != .None || cfg.to_non_json || cfg.to_tabular || cfg.to_columnar) {
		target_node := tape.Node_Index(1) if count == 1 else tape.ROOT
		out_limit, from_mem := query_output_limit_for(eval_budget.memory, input_bytes)
		cap_w := Cap_Writer{dst = dyn_bytes_writer(out_buf), limit = out_limit, armed = out_limit > 0}
		w := cap_writer(&cap_w)
		werr: engine.Write_Error
		if o.to_render != .None {
			ropts := cli_render_opts(o, target_node)
			ropts.color = cfg.color && o.to_render == .Table
			werr = write_doc_render_to(w, doc, o.to_render, ropts, balloc)
		} else {
			wopts := cfg.write_opts
			wopts.node = target_node
			_, werr = engine.write_to(w, doc, o.to_spec, wopts, balloc)
		}
		if cap_w.exceeded {
			return repl_query_output_cap_msg(from_mem, alloc)
		}
		if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
			return strings.clone("memory limit exceeded (--max-memory)", alloc)
		}
		if werr != nil {
			return write_error_string_ctx(werr, doc, o.to_spec, alloc)
		}
		return ""
	}

	// Standard JSON / NDJSON / JSON-seq / raw-output formatting per emitted value via `render_value_to_emitter`.
	h: query.Heap
	query.heap_init(&h, balloc, memory_limit = eval_budget.memory, depth = int(eval_budget.depth))
	defer query.heap_destroy(&h)
	dv, ds := query.document_value(&h, doc^, owned = false)
	if ds != .Ok {
		return strings.clone("memory limit exceeded (--max-memory)", alloc)
	}
	defer query.release(&h, dv)

	cur, cs := query.cursor_open(&h, dv)
	if cs != .Ok {
		if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
			return strings.clone("memory limit exceeded (--max-memory)", alloc)
		}
		return strings.clone("failed to iterate output values", alloc)
	}
	defer query.cursor_close(&cur)

	osink: Out_Stream
	out_stream_init(&osink, dyn_bytes_writer(out_buf), false, cfg.color)
	out_stream_query_cap_init(&osink, eval_budget.memory, input_bytes)
	emit := engine.Emitter{data = &osink, fn = out_sink_emit}
	init_scratch := 0 if eval_budget.memory > 0 else 256
	scratch, serr := make([dynamic]u8, 0, init_scratch, balloc)
	if serr != nil {
		return strings.clone("memory limit exceeded (--max-memory)", alloc)
	}
	defer delete(scratch)
	rs: Render_Scratch
	render_scratch_init(&rs, balloc)
	rs.err_alloc = alloc
	defer render_scratch_destroy(&rs)

	repl_stream_fail :: proc(s: ^Out_Stream, bg: ^Locked_Allocator, a: runtime.Allocator) -> string {
		if s.output_exceeded {
			return repl_query_output_cap_msg(s.output_from_mem, a)
		}
		if bg != nil && sync.atomic_load(&bg.exceeded) != 0 {
			return strings.clone("memory limit exceeded (--max-memory)", a)
		}
		return strings.clone("failed to format output value", a)
	}

	for {
		_, item, more, ns := query.cursor_next(&h, &cur)
		if ns != .Ok {
			if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
				return strings.clone("memory limit exceeded (--max-memory)", alloc)
			}
			return strings.clone("failed to iterate output values", alloc)
		}
		if !more {
			break
		}
		nul_err := false
		rst, _ := render_value_to_emitter(&h, item, cfg, nil, &scratch, emit, false, &nul_err, &rs)
		query.release(&h, item)
		if rst != .Ok {
			if osink.output_exceeded || (bguard != nil && sync.atomic_load(&bguard.exceeded) != 0) {
				return repl_stream_fail(&osink, bguard, alloc)
			}
			if rs.nf_err != "" {
				err := rs.nf_err
				rs.nf_err = ""
				return err
			}
			if nul_err {
				return strings.clone("Cannot output string containing NUL byte with --raw-output0", alloc)
			}
			return strings.clone("failed to format output value", alloc)
		}
		if osink.failed {
			return repl_stream_fail(&osink, bguard, alloc)
		}
	}
	if !out_stream_flush(&osink) || (bguard != nil && sync.atomic_load(&bguard.exceeded) != 0) {
		return repl_stream_fail(&osink, bguard, alloc)
	}
	return ""
}

// Parses collected JSON output items once and renders preview (and separate stdout if color differs).
@(private = "file")
repl_render_outputs :: proc(
	o: ^Options,
	preview_cfg, stdout_cfg: ^Render_Config,
	items_buf: []u8,
	count: u64,
	preview_buf, next_stdout: ^[dynamic]u8,
	eval_budget: tape.Budget,
	bguard: ^Locked_Allocator,
	balloc: runtime.Allocator,
	input_bytes: u64,
	alloc: runtime.Allocator,
) -> (err_msg: string) {
	clear(preview_buf)
	clear(next_stdout)
	if count == 0 {
		return ""
	}
	arr, aerr := make([dynamic]u8, 0, len(items_buf) + 2, balloc)
	if aerr != nil {
		return strings.clone("memory limit exceeded (--max-memory)", alloc)
	}
	defer delete(arr)
	if _, e := append(&arr, '['); e != nil { return strings.clone("memory limit exceeded (--max-memory)", alloc) }
	if _, e := append(&arr, ..items_buf); e != nil { return strings.clone("memory limit exceeded (--max-memory)", alloc) }
	if _, e := append(&arr, ']'); e != nil { return strings.clone("memory limit exceeded (--max-memory)", alloc) }

	doc, berr := engine.build(arr[:], engine.spec_of_id(.Json), {budget = eval_budget}, balloc)
	if berr != nil {
		if bguard != nil && sync.atomic_load(&bguard.exceeded) != 0 {
			return strings.clone("memory limit exceeded (--max-memory)", alloc)
		}
		if _, is_ex := berr.(tape.Exceeded); is_ex {
			return strings.clone("memory limit exceeded (--max-memory)", alloc)
		}
		return strings.clone("failed to build evaluation output", alloc)
	}
	defer tape.destroy_document(&doc)

	if perr := repl_render_doc(o, preview_cfg, &doc, count, preview_buf, eval_budget, bguard, balloc, input_bytes, alloc); perr != "" {
		return perr
	}
	if preview_cfg.color != stdout_cfg.color {
		if serr := repl_render_doc(o, stdout_cfg, &doc, count, next_stdout, eval_budget, bguard, balloc, input_bytes, alloc); serr != "" {
			return serr
		}
	}
	return ""
}

@(private = "file")
repl_encode_raw_lines_json :: proc(raw: []u8, slurp: bool, load_guard: ^Locked_Allocator, alloc: runtime.Allocator) -> (out: []u8, ok: bool) {
	buf, berr := make([dynamic]u8, 0, len(raw) + 32, alloc)
	if berr != nil {
		return nil, false
	}
	sb := strings.Builder{buf = buf}
	if slurp {
		write_json_escaped_string(&sb, string(raw))
		if _, werr := strings.write_byte(&sb, '\n'); werr != nil || (load_guard != nil && sync.atomic_load(&load_guard.exceeded) != 0) {
			strings.builder_destroy(&sb)
			return nil, false
		}
		return transmute([]u8)strings.to_string(sb), true
	}
	s := string(raw)
	for len(s) > 0 {
		nl := strings.index_byte(s, '\n')
		line: string
		if nl >= 0 {
			line = s[:nl]
			s = s[nl + 1:]
		} else {
			line = s
			s = ""
		}
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		write_json_escaped_string(&sb, line)
		if _, werr := strings.write_byte(&sb, '\n'); werr != nil || (load_guard != nil && sync.atomic_load(&load_guard.exceeded) != 0) {
			strings.builder_destroy(&sb)
			return nil, false
		}
	}
	return transmute([]u8)strings.to_string(sb), true
}

@(private = "file")
repl_load_inputs :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	load_alloc: runtime.Allocator,
	load_guard: ^Locked_Allocator,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (inputs: [dynamic]Repl_Input, code: int) {
	inputs = make([dynamic]Repl_Input, alloc)
	if o.null_input {
		append(&inputs, Repl_Input{
			disp = "<null>",
			raw  = transmute([]u8)string("null"),
			sp   = engine.spec_of_id(.Json),
			fr   = .Single,
		})
		return inputs, EXIT_OK
	}

	paths_buf: [1]string
	paths := o.files[:]
	if len(paths) == 0 {
		paths_buf[0] = "-"
		paths = paths_buf[:]
	}

	for p in paths {
		if walk_report_unlisted(o, p, stderr_w) {
			return inputs, EXIT_USAGE
		}
		sp, fr := detect_file_spec(o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		disp := "<stdin>" if p == "-" else p
		view, vok := read_input_view(p, stdin_override, stderr_w, load_alloc, allow_mmap = false, max_memory = o.budget.memory, allow_compressed = true, is_binary = fe.binary, opts = o, spec_hint = sp)
		if !vok {
			if load_guard != nil && sync.atomic_load(&load_guard.exceeded) != 0 {
				if !view.data_err && stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: budget exceeded: Exceeds the memory limit (--max-memory)")
				}
				return inputs, EXIT_RUNTIME
			}
			return inputs, EXIT_RUNTIME if view.data_err else EXIT_USAGE
		}
		if o.raw_input {
			enc, eok := repl_encode_raw_lines_json(view.data, o.slurp, load_guard if o.budget.memory > 0 else nil, load_alloc)
			input_view_release(&view)
			if !eok || (load_guard != nil && sync.atomic_load(&load_guard.exceeded) != 0) {
				delete(enc, load_alloc)
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: budget exceeded: Exceeds the memory limit (--max-memory)")
				}
				return inputs, EXIT_RUNTIME
			}
			append(&inputs, Repl_Input{
				disp      = disp,
				raw       = enc,
				sp        = engine.spec_of_id(.Json),
				fr        = .Single if o.slurp else .Lines,
				owned_raw = true,
				raw_alloc = load_alloc,
			})
			continue
		}
		append(&inputs, Repl_Input{
			disp     = disp,
			raw      = view.data,
			sp       = sp,
			fr       = promote_single_framing(fe, fr),
			view     = view,
			has_view = true,
		})
	}

	// If `--slurp` (without `-R`), collect all records across inputs into one cached JSON array once.
	if o.slurp && !o.raw_input {
		bguard_ptr := load_guard if o.budget.memory > 0 else nil
		col := Repl_Emit_Collector{bguard = bguard_ptr, balloc = load_alloc}
		col.items_buf.allocator = load_alloc
		defer delete(col.items_buf)

		id_prog, id_errs := stury.jq_compile(".", {}, alloc)
		defer stury.jq_destroy(id_prog)
		if len(id_errs) > 0 || id_prog == nil {
			return inputs, EXIT_RUNTIME
		}

		for &inp in inputs {
			ro := read_opts_of(o, inp.sp, nil)
			if o.budget.memory > 0 {
				ro.scratch = load_alloc
			}
			jres := stury.jq_run(id_prog, inp.raw, inp.sp, repl_emit_collect_cb, &col, {
				read            = ro,
				budget          = o.budget,
				framing         = inp.fr,
				budget_exceeded = &load_guard.exceeded if o.budget.memory > 0 else nil,
				build_config    = BUILD_CONFIG,
			}, load_alloc)
			defer stury.jq_run_result_destroy(&jres)
			if col.oom || (load_guard != nil && sync.atomic_load(&load_guard.exceeded) != 0) {
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: budget exceeded: Exceeds the memory limit (--max-memory)")
				}
				return inputs, EXIT_RUNTIME
			}
			if jres.err != .None {
				if jres.err == .Read_Error {
					_ = print_tape_error(stderr_w, inp.disp, jres.read_err, inp.raw, inp.sp)
				} else if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: error (%s): %s\n", inp.disp, jres.message if jres.message != "" else "failed to read input")
				}
				return inputs, EXIT_RUNTIME
			}
		}

		slurped := make([dynamic]u8, 0, len(col.items_buf) + 2, load_alloc)
		_, a1 := append(&slurped, '[')
		_, a2 := append(&slurped, ..col.items_buf[:])
		_, a3 := append(&slurped, ']')
		if a1 != nil || a2 != nil || a3 != nil {
			delete(slurped)
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: budget exceeded: Exceeds the memory limit (--max-memory)")
			}
			return inputs, EXIT_RUNTIME
		}
		for &inp in inputs {
			repl_input_destroy(&inp)
		}
		clear(&inputs)
		append(&inputs, Repl_Input{
			disp      = "<slurp>",
			raw       = slurped[:],
			sp        = engine.spec_of_id(.Json),
			fr        = .Single,
			owned_raw = true,
			raw_alloc = load_alloc,
		})
	}

	return inputs, EXIT_OK
}

@(private = "file")
Repl_Emit_Guard_Ctx :: struct {
	cfg:       Render_Config,
	nf_err:    string,
	err_alloc: runtime.Allocator,
}

@(private = "file")
repl_guarded_value_emit :: proc(
	ctx: rawptr,
	w: ^Query_Worker,
	v: query.Value,
	_: engine.Record_Meta,
	emit: engine.Emitter,
	_: string,
	_: bool,
	_: bool,
) -> engine.Exec_Error {
	gc := (^Repl_Emit_Guard_Ctx)(ctx)
	rs: Render_Scratch
	render_scratch_init(&rs, w.alloc)
	rs.err_alloc = gc.err_alloc
	defer render_scratch_destroy(&rs)
	st, stopped := render_value_to_emitter(&w.h, v, &gc.cfg, nil, &w.buf, emit, false, &w.nul_err, &rs)
	if stopped {
		return .Stopped
	}
	if st != .Ok {
		if rs.nf_err != "" {
			if gc.nf_err == "" {
				gc.nf_err = rs.nf_err
				rs.nf_err = ""
			}
			return .Write_Error
		}
		return .Tainted if w.h.tainted else .Write_Error
	}
	return .None
}

@(private = "file")
repl_eval_cached_entry :: proc(
	o: ^Options,
	entry: ^Serve_Cache_Entry,
	inputs: []Repl_Input,
	svars: []stury.Session_Var,
	col: ^Repl_Emit_Collector,
	eval_budget: tape.Budget,
	bguard: ^Locked_Allocator,
	balloc: runtime.Allocator,
	alloc: runtime.Allocator,
) -> (err_msg: string) {
	guard_json_out := !o.has_to || (o.to_render == .None && o.to_spec == engine.spec_of_id(.Json))
	guard_nf := guard_json_out && (.Non_Finite not_in o.json_tolerate)
	gctx := Repl_Emit_Guard_Ctx{
		cfg       = {compact = true, join = true, guard_non_finite = guard_nf},
		err_alloc = alloc,
	}
	for &inp in inputs {
		ro := read_opts_of(o, inp.sp, nil)
		if eval_budget.memory > 0 {
			ro.scratch = balloc
		}
		qerr := stury.Query_Error.None
		read_err: tape.Error
		msg := ""
		msg_owned := false

		switch entry.kind {
		case .Jq:
			jres := stury.jq_run(entry.jq_prog, inp.raw, inp.sp, repl_emit_collect_cb, col, {
				read            = ro,
				budget          = eval_budget,
				framing         = inp.fr,
				budget_exceeded = &bguard.exceeded if bguard != nil else nil,
				vars            = svars,
				build_config    = BUILD_CONFIG,
				hooks           = {ctx = &gctx, worker_setup = serve_jq_worker_setup, value_emit = repl_guarded_value_emit if guard_json_out else nil},
			}, balloc)
			defer stury.jq_run_result_destroy(&jres)
			qerr = jres.err
			read_err = jres.read_err
			if jres.message != "" {
				msg = strings.clone(jres.message, alloc)
				msg_owned = true
			}
		case .Jsonpath:
			jpres := stury.jsonpath_eval(entry.jp_prog, inp.raw, inp.sp, repl_jp_emit_cb, col, {
				read    = ro,
				budget  = eval_budget,
				framing = inp.fr,
				hooks   = {ctx = &gctx, value_emit = repl_guarded_value_emit if guard_json_out else nil},
			}, balloc)
			qerr = jpres.err
			read_err = jpres.read_err
		case .Sql:
			sres := stury.sql_eval(entry.sql_prog, inp.raw, inp.sp, repl_emit_collect_cb, col, {
				read    = ro,
				budget  = eval_budget,
				framing = inp.fr,
				hooks   = {ctx = &gctx, value_emit = repl_guarded_value_emit if guard_json_out else nil},
			}, balloc)
			defer stury.sql_eval_result_destroy(&sres)
			qerr = sres.err
			read_err = sres.read_err
			if sres.message != "" {
				msg = strings.clone(sres.message, alloc)
				msg_owned = true
			}
		case .Schema:
			return strings.clone("internal error: unexpected schema cache entry", alloc)
		}

		if gctx.nf_err != "" {
			if msg_owned { delete(msg, alloc) }
			return gctx.nf_err
		}

		if col.output_exceeded {
			if msg_owned { delete(msg, alloc) }
			return repl_query_output_cap_msg(col.output_from_mem, alloc)
		}
		if col.oom || (bguard != nil && sync.atomic_load(&bguard.exceeded) != 0) {
			if msg_owned { delete(msg, alloc) }
			return strings.clone("memory limit exceeded (--max-memory)", alloc)
		}
		if qerr != .None && qerr != .Stopped {
			if qerr == .Read_Error {
				if msg_owned { delete(msg, alloc) }
				_, tm, tl, tcol := format_tape_err_for_serve(inp.raw, read_err, inp.sp, alloc)
				defer delete(tm, alloc)
				if tl > 0 {
					return fmt.aprintf("parse error (%s:%d:%d): %s", inp.disp, tl, tcol, tm, allocator = alloc)
				}
				return fmt.aprintf("parse error (%s): %s", inp.disp, tm, allocator = alloc)
			}
			if qerr == .Exceeded {
				if msg_owned && msg != "" {
					return msg
				}
				return strings.clone("execution budget exceeded", alloc)
			}
			if msg_owned && msg != "" {
				return msg
			}
			return strings.clone("runtime error evaluating filter", alloc)
		}
		if msg_owned { delete(msg, alloc) }
	}
	return ""
}

@(private = "file")
REPL_HELP_TEXT :: `REPL commands:
  <filter>    Evaluate filter live against cached input and preview results
  :filter     Show the last successful filter expression
  :cache      Show compile cache statistics
  :help, :h   Show this help
  :quit, :q   Exit and emit last successful result to stdout (or Ctrl-D)
`

@(private)
run_repl :: proc(
	o: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	stdin_kind: Stdin_Kind,
	stdout_is_tty: bool,
	stderr_is_tty: bool,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	_ = stdout_is_tty

	cmd_reader: Repl_Cmd_Reader
	defer repl_cmd_reader_close(&cmd_reader)

	has_override := rctx != nil && rctx.repl_input_override != nil
	if has_override {
		cmd_reader.mem = rctx.repl_input_override.?
		cmd_reader.from_mem = true
	} else {
		if stdin_kind != .Tty && !stderr_is_tty {
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: --repl requires an interactive terminal")
			}
			return EXIT_USAGE
		}
		data_from_stdin := !o.null_input && (len(o.files) == 0 || paths_contain_stdin(o.files[:]))
		if data_from_stdin && stdin_kind == .Tty && stdin_override == nil {
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: --repl requires piped input, input files, or -n/--null-input")
			}
			return EXIT_USAGE
		}
		if data_from_stdin {
			tty_f, tok := repl_open_controlling_tty()
			if !tok {
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: --repl requires an interactive terminal")
				}
				return EXIT_USAGE
			}
			cmd_reader.file = tty_f
			cmd_reader.close_file = true
		} else if stdin_kind == .Tty {
			cmd_reader.file = os.stdin
			cmd_reader.close_file = false
		} else {
			tty_f, tok := repl_open_controlling_tty()
			if !tok {
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: --repl requires an interactive terminal")
				}
				return EXIT_USAGE
			}
			cmd_reader.file = tty_f
			cmd_reader.close_file = true
		}
	}

	// Load and cache inputs once into memory, honoring `--max-memory`.
	load_guard: Locked_Allocator
	load_alloc := alloc
	if o.budget.memory > 0 {
		load_alloc = locked_allocator_of(&load_guard, alloc, o.budget.memory)
	}
	defer if o.budget.memory > 0 { locked_allocator_destroy(&load_guard) }

	inputs, load_code := repl_load_inputs(o, stdin_override, load_alloc, &load_guard, stderr_w, alloc)
	defer {
		for &inp in inputs {
			repl_input_destroy(&inp)
		}
		delete(inputs)
	}
	if load_code != EXIT_OK {
		return load_code
	}
	// Inputs are loaded/cached whole, so their total size preloads the query-output
	// amplification cap for every evaluation (no streaming growth to note).
	repl_input_bytes: u64
	for inp in inputs {
		repl_input_bytes += u64(len(inp.raw))
	}

	// Prepare CLI variable bindings (`--arg`, `--argjson`, `--rawfile`, `--slurpfile`) via shared preloader.
	var_sh: Shared_Query_State
	defer destroy_cli_preloaded(&var_sh, alloc)
	if verr := preload_shared_vars(&var_sh, o, alloc); verr != "" {
		defer delete(verr, alloc)
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: %s\n", verr)
		}
		return EXIT_USAGE
	}
	var_names := make([dynamic]string, 0, len(o.vars), alloc)
	defer delete(var_names)
	for vs in o.vars {
		append(&var_names, vs.name)
	}
	slice.sort(var_names[:])

	// Initialize `Serve_State` to reuse its thread-safe LRU compile cache for jq/JSONPath/SQL filters.
	orig_budget := o.budget
	orig_allow := o.serve_allow_files
	o.serve_allow_files = true
	srv: Serve_State
	serve_state_init(&srv, o, alloc)
	o.budget = orig_budget
	o.serve_allow_files = orig_allow
	defer serve_state_destroy(&srv)

	preview_color := o.color_mode == .Always || (o.color_mode == .Auto && stderr_is_tty && !o.raw && !o.has_to)
	preview_cfg := build_render_config(o, preview_color, stderr_w, alloc)
	defer render_config_destroy(&preview_cfg, alloc)
	stdout_cfg := build_render_config(o, o.color_mode == .Always, io.Writer{} if preview_cfg.color else stderr_w, alloc)
	defer render_config_destroy(&stdout_cfg, alloc)

	line_buf := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else 256, load_alloc)
	defer delete(line_buf)
	last_stdout: []u8
	defer delete(last_stdout, load_alloc)

	last_filter := ""
	defer if last_filter != "" { delete(last_filter, alloc) }
	has_last_ok := false
	last_count := u64(0)
	last_falsy := false

	for {
		if stderr_w.procedure != nil {
			_, _ = io.write_string(stderr_w, "stury> ")
			repl_flush_writer(stderr_w)
		}
		raw_line, read_st := repl_read_line(&cmd_reader, &line_buf)
		switch read_st {
		case .Eof:
			if stderr_w.procedure != nil && !has_override {
				_, _ = io.write_string(stderr_w, "\n")
				repl_flush_writer(stderr_w)
			}
			break
		case .Too_Long:
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: error: input line exceeds maximum length")
				repl_flush_writer(stderr_w)
			}
			continue
		case .Out_Of_Memory:
			if o.budget.memory > 0 {
				sync.atomic_store(&load_guard.exceeded, 0)
			}
			if stderr_w.procedure != nil {
				if o.budget.memory > 0 {
					fmt.wprintln(stderr_w, "stury: error: memory limit exceeded (--max-memory)")
				} else {
					fmt.wprintln(stderr_w, "stury: error: out of memory")
				}
				repl_flush_writer(stderr_w)
			}
			continue
		case .Ok:
		}
		if read_st == .Eof {
			break
		}
		expr := strings.trim_space(raw_line)
		if expr == "" {
			continue
		}

		if strings.has_prefix(expr, ":") {
			switch expr {
			case ":quit", ":q":
				break
			case ":help", ":h":
				if stderr_w.procedure != nil {
					_, _ = io.write_string(stderr_w, REPL_HELP_TEXT)
					repl_flush_writer(stderr_w)
				}
				continue
			case ":filter":
				if stderr_w.procedure != nil {
					if has_last_ok {
						fmt.wprintf(stderr_w, "%s\n", last_filter)
					} else {
						fmt.wprintln(stderr_w, "(none)")
					}
					repl_flush_writer(stderr_w)
				}
				continue
			case ":cache":
				if stderr_w.procedure != nil {
					sync.mutex_lock(&srv.cache.lock)
					hits, misses, entries := srv.cache.hits, srv.cache.misses, srv.cache.count
					sync.mutex_unlock(&srv.cache.lock)
					fmt.wprintf(stderr_w, "cache: hits=%d misses=%d entries=%d\n", hits, misses, entries)
					repl_flush_writer(stderr_w)
				}
				continue
			case:
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: repl: unknown command %q (type :help for commands)\n", expr)
					repl_flush_writer(stderr_w)
				}
				continue
			}
			break
		}

		// Compile or retrieve filter from `serve`'s LRU compile cache.
		entry: ^Serve_Cache_Entry
		cached: bool
		ec, em: string
		el, ecol: u64
		if o.jsonpath {
			entry, cached, ec, em, el, ecol = serve_compile_or_get_jsonpath(&srv, expr, alloc)
		} else if o.sql {
			entry, cached, ec, em, el, ecol = serve_compile_or_get_sql(&srv, expr, alloc)
		} else {
			entry, cached, ec, em, el, ecol = serve_compile_or_get_jq(&srv, expr, var_names[:], alloc)
		}
		_ = cached
		if ec != "" {
			if stderr_w.procedure != nil {
				if el > 0 {
					fmt.wprintf(stderr_w, "stury: compile error (%d:%d): %s\n", el, ecol, em)
				} else {
					fmt.wprintf(stderr_w, "stury: compile error: %s\n", em)
				}
				repl_flush_writer(stderr_w)
			}
			delete(em, alloc)
			continue
		}

		// Evaluate against cached inputs under the remaining `--max-memory` budget after persistent allocations.
		eval_budget := o.budget
		eval_guard: Locked_Allocator
		eval_alloc := alloc
		eval_guard_ptr: ^Locked_Allocator = nil
		if o.budget.memory > 0 {
			used_persist := locked_allocator_used(&load_guard)
			if used_persist >= o.budget.memory {
				serve_cache_entry_release(entry)
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: error: memory limit exceeded (--max-memory)")
					repl_flush_writer(stderr_w)
				}
				continue
			}
			rem_mem := o.budget.memory - used_persist
			eval_budget.memory = rem_mem
			eval_alloc = locked_allocator_of(&eval_guard, alloc, rem_mem)
			eval_guard_ptr = &eval_guard
		}
		out_limit, out_from_mem := query_output_limit_for(eval_budget.memory, repl_input_bytes)
		col := Repl_Emit_Collector{
			output_limit    = out_limit,
			output_from_mem = out_from_mem,
			bguard          = eval_guard_ptr,
			balloc          = eval_alloc,
		}
		col.items_buf.allocator = eval_alloc

		eval_err := repl_eval_cached_entry(o, entry, inputs[:], var_sh.cli_vars, &col, eval_budget, eval_guard_ptr, eval_alloc, alloc)
		serve_cache_entry_release(entry)

		if eval_err != "" {
			delete(col.items_buf)
			if o.budget.memory > 0 { locked_allocator_destroy(&eval_guard) }
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s\n", eval_err)
				repl_flush_writer(stderr_w)
			}
			delete(eval_err, alloc)
			continue
		}

		preview_buf := make([dynamic]u8, 0, 0 if eval_budget.memory > 0 else 1024, eval_alloc)
		next_stdout := make([dynamic]u8, 0, 0 if eval_budget.memory > 0 else 1024, eval_alloc)
		rerr := repl_render_outputs(o, &preview_cfg, &stdout_cfg, col.items_buf[:], col.count, &preview_buf, &next_stdout, eval_budget, eval_guard_ptr, eval_alloc, repl_input_bytes, alloc)
		if rerr != "" {
			delete(preview_buf)
			delete(next_stdout)
			delete(col.items_buf)
			if o.budget.memory > 0 { locked_allocator_destroy(&eval_guard) }
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s\n", rerr)
				repl_flush_writer(stderr_w)
			}
			delete(rerr, alloc)
			continue
		}

		// Commit budgeted stdout bytes to persistent storage before tearing down `eval_guard`.
		src_stdout := preview_buf[:] if preview_cfg.color == stdout_cfg.color else next_stdout[:]
		new_stdout: []u8
		if len(src_stdout) > 0 {
			nerr: runtime.Allocator_Error
			new_stdout, nerr = make([]u8, len(src_stdout), load_alloc)
			if nerr != nil {
				if o.budget.memory > 0 {
					sync.atomic_store(&load_guard.exceeded, 0)
				}
				delete(preview_buf)
				delete(next_stdout)
				delete(col.items_buf)
				if o.budget.memory > 0 { locked_allocator_destroy(&eval_guard) }
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: error: memory limit exceeded (--max-memory)")
					repl_flush_writer(stderr_w)
				}
				continue
			}
			copy(new_stdout, src_stdout)
		}
		delete(last_stdout, load_alloc)
		last_stdout = new_stdout

		last_count = col.count
		last_falsy = col.last_falsy

		// Preview result to interactive terminal (stderr), keeping stdout clean until exit.
		if stderr_w.procedure != nil {
			if len(preview_buf) > 0 {
				_, _ = io.write(stderr_w, preview_buf[:])
			}
			repl_flush_writer(stderr_w)
		}

		delete(preview_buf)
		delete(next_stdout)
		delete(col.items_buf)
		if o.budget.memory > 0 { locked_allocator_destroy(&eval_guard) }

		if last_filter != "" {
			delete(last_filter, alloc)
		}
		last_filter = strings.clone(expr, alloc)
		has_last_ok = true
	}

	// On clean exit, emit the final evaluated value(s) of the last successful filter to stdout.
	if has_last_ok && len(last_stdout) > 0 {
		osink: Out_Stream
		out_stream_init(&osink, stdout_w, o.unbuffered, stdout_cfg.color, rctx_wrote_ptr(rctx))
		out_stream_query_cap_init(&osink, o.budget.memory, repl_input_bytes)
		if !out_stream_bytes(&osink, last_stdout[:]) || !out_stream_flush(&osink) {
			return report_out_stream_error(&osink, stderr_w)
		}
	}

	if o.exit_status {
		if !has_last_ok || last_count == 0 {
			return EXIT_NO_OUTPUT
		}
		if last_falsy {
			return EXIT_FALSY
		}
	}
	return EXIT_OK
}
