package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "core:sync"
import "core:time"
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
Repl_Mode :: enum u8 {
	Jq,
	Sql,
	Jsonpath,
}

@(private = "file")
REPL_PREVIEW_MAX_LINES :: 40

@(private = "file")
Repl_Input :: struct {
	disp:       string,
	raw:        []u8,
	sp:         engine.Spec,
	fr:         engine.Framing,
	transcoded: bool,
	view:       Input_View,
	has_view:     bool,
	owned_raw:    bool,
	raw_alloc:    runtime.Allocator,
	sheet_in:     tape.Sheet_Options,
	has_sheet_in: bool,
}

@(private = "file", optimization_mode = "favor_size")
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

@(private)
REPL_MAX_LINE_BYTES :: 1 << 20 // 1 MiB cap on interactive filter lines

@(private)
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

@(private = "file", optimization_mode = "favor_size")
repl_cmd_reader_close :: proc(r: ^Repl_Cmd_Reader) {
	if r != nil && r.close_file && r.file != nil {
		os.close(r.file)
		r.file = nil
		r.close_file = false
	}
}

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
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

@(private, optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
repl_json_is_falsy :: proc(b: []u8) -> bool {
	s := bytes.trim_space(b)
	return string(s) == "false" || string(s) == "null"
}

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
repl_jp_emit_cb :: proc(ctx: rawptr, json_bytes: []u8, _: string) -> bool {
	return repl_emit_collect_cb(ctx, json_bytes)
}

// Budget diagnostic for a query-output amplification-cap exceed in preview/final
// rendering (mirrors the CLI `report_out_stream_error` wording).
@(private = "file", optimization_mode = "favor_size")
repl_query_output_cap_msg :: proc(from_mem: bool, alloc: runtime.Allocator) -> string {
	return fmt.aprintf("budget exceeded: %s", query_output_cap_msg(from_mem), allocator = alloc)
}

// Formats a parsed array document of emitted values (`doc`) according to `cfg` into `out_buf`.
@(private = "file", optimization_mode = "favor_size")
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
		out_limit, from_mem := query_output_limit_for(eval_budget.memory, input_bytes)
		cap_w := Cap_Writer{dst = dyn_bytes_writer(out_buf), limit = out_limit, armed = out_limit > 0}
		w := cap_writer(&cap_w)
		werr: engine.Write_Error
		if o.to_render != .None {
			target_node := tape.Node_Index(1) if count == 1 else tape.ROOT
			ropts := cli_render_opts(o, target_node)
			ropts.color = cfg.color && o.to_render == .Table
			werr = write_doc_render_to(w, doc, o.to_render, ropts, balloc)
		} else if count > 1 && cfg.to_non_json {
			to_e, _ := engine.entry_of_spec(o.to_spec)
			r := tape.Reader{doc = doc}
			it, _, cerr := tape.children(r, tape.ROOT, balloc)
			if cerr != nil {
				return strings.clone("memory limit exceeded (--max-memory)", alloc)
			}
			defer tape.destroy_children(&it)
			idx := 0
			for {
				_, elem, p := tape.next_child(r, &it, .All)
				if p != .Found { break }
				if idx > 0 && to_e.family == .Yaml {
					_, _ = io.write_string(w, "---\n")
				}
				wopts := cfg.write_opts
				wopts.node = elem
				before := len(out_buf^)
				_, werr = engine.write_to(w, doc, o.to_spec, wopts, balloc)
				if werr != nil || cap_w.exceeded { break }
				if !to_e.binary && len(out_buf^) > before && out_buf^[len(out_buf^) - 1] != '\n' {
					_ = io.write_byte(w, '\n')
				}
				idx += 1
			}
		} else {
			target_node := tape.Node_Index(1) if count == 1 else tape.ROOT
			wopts := cfg.write_opts
			wopts.node = target_node
			before := len(out_buf^)
			_, werr = engine.write_to(w, doc, o.to_spec, wopts, balloc)
			if werr == nil && !cap_w.exceeded {
				if to_e, tok := engine.entry_of_spec(o.to_spec); tok && !to_e.binary && len(out_buf^) > before && out_buf^[len(out_buf^) - 1] != '\n' {
					_ = io.write_byte(w, '\n')
				}
			}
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
@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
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

	has_cfg_rules := has_project_rules(o)
	for raw_p in paths {
		p, frag_o, has_frag := resolve_file_sheet_fragment(o, raw_p)
		if walk_report_unlisted(&frag_o, p, stderr_w) {
			return inputs, EXIT_USAGE
		}
		fpc := file_policy_ctx_init(&frag_o, p, alloc)
		defer file_policy_ctx_destroy(&fpc)
		file_o := fpc.opts

		explicit_spec := file_spec_is_explicit(&file_o, p, alloc)
		sp, fr := detect_file_spec(&file_o, p, alloc)
		fe, _ := engine.entry_of_spec(sp)
		disp := "<stdin>" if p == "-" else p
		view, vok := read_input_view(p, stdin_override, stderr_w, load_alloc, allow_mmap = false, max_memory = file_o.budget.memory, allow_compressed = true, is_binary = entry_skips_magic_decomp(fe), opts = &file_o, spec_hint = sp if explicit_spec else nil)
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
		if !explicit_spec {
			sp, fr, _ = resolve_input_spec(&file_o, p, view.data, alloc)
			fe, _ = engine.entry_of_spec(sp)
		}
		append(&inputs, Repl_Input{
			disp         = disp,
			raw          = view.data,
			sp           = sp,
			fr           = promote_single_framing(fe, fr),
			transcoded   = view.transcoded,
			view         = view,
			has_view     = true,
			sheet_in     = file_o.sheet_in,
			has_sheet_in = has_frag || has_cfg_rules,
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
			inp_o := o^
			if inp.has_sheet_in { inp_o.sheet_in = inp.sheet_in }
			ro := read_opts_of(&inp_o, inp.sp, nil)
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

@(private = "file", optimization_mode = "favor_size")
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

@(private = "file", optimization_mode = "favor_size")
repl_route_opts_for :: proc(
	o: ^Options,
	entry: ^Serve_Cache_Entry,
	plan: ^query.Plan,
	input_bytes: int,
	ro: tape.Options,
) -> engine.Route_Options {
	guard_json_out := !o.has_to || (o.to_render == .None && o.to_spec == engine.spec_of_id(.Json))
	has_vars_or_aux := len(o.vars) > 0 || len(o.with_sources) > 0
	serial_eval := ro.budget.memory > 0 || ro.budget.steps > 0 || (entry.kind != .Jsonpath && has_vars_or_aux)
	if entry.kind == .Sql && entry.sql_prog != nil && entry.sql_prog.exec_mode == .Pipeline {
		serial_eval = true
	}
	has_pred_cb := entry.kind == .Sql || (entry.kind == .Jq && plan != nil && plan.hints.conditional.active && !query.conditional_has_fast_pred(&plan.hints.conditional) && entry.jq_prog.plan.pred_body != nil)
	return {
		runner                    = ro.runner,
		dups                      = ro.dups,
		input_bytes               = input_bytes,
		serial_eval_ctx           = serial_eval,
		allow_rerun_whole         = true,
		disable_projection_direct = guard_json_out || ro.budget.steps > 0 || ro.budget.memory > 0 || (entry.kind != .Jsonpath && has_vars_or_aux),
		disable_spine_parallel    = entry.kind != .Sql,
		disable_conditional_whole = !has_pred_cb && plan != nil && !query.conditional_has_fast_pred(&plan.hints.conditional),
	}
}

@(private = "file", optimization_mode = "favor_size")
repl_compile_entry :: proc(
	eff_o: ^Options,
	srv: ^Serve_State,
	mode: Repl_Mode,
	expr: string,
	var_names, aux_names: []string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (entry: ^Serve_Cache_Entry, ok: bool) {
	ec, em: string
	el, ecol: u64
	cached: bool
	switch mode {
	case .Jsonpath:
		entry, cached, ec, em, el, ecol = serve_compile_or_get_jsonpath(srv, expr, alloc)
	case .Sql:
		entry, cached, ec, em, el, ecol = serve_compile_or_get_sql(srv, expr, alloc, null_missing_columns = eff_o.null_missing_columns, var_names = var_names, aux_names = aux_names)
	case .Jq:
		entry, cached, ec, em, el, ecol = serve_compile_or_get_jq(srv, expr, var_names, alloc)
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
		return nil, false
	}
	return entry, true
}

@(private = "file", optimization_mode = "favor_size")
repl_build_explain :: proc(
	o: ^Options,
	entry: ^Serve_Cache_Entry,
	inputs: []Repl_Input,
	alloc: runtime.Allocator,
) -> string {
	eb := strings.builder_make_len_cap(0, 256, alloc)
	for &inp in inputs {
		if len(inputs) > 1 {
			fmt.sbprintf(&eb, "== %s ==\n", inp.disp)
		}
		plan: ^query.Plan
		switch entry.kind {
		case .Jq:
			plan = &entry.jq_prog.plan.contract
		case .Jsonpath:
			plan = &entry.jp_prog.plan
		case .Sql:
			is_fr := inp.fr == .Lines || inp.fr == .Seq || inp.fr == .Elements || inp.fr == .Members
			plan = stury.sql_plan_for_framing(entry.sql_prog, is_fr)
		case .Schema:
		}
		inp_o := o^
		if inp.has_sheet_in { inp_o.sheet_in = inp.sheet_in }
		ro := read_opts_of(&inp_o, inp.sp, nil, xml_transcoded = inp.transcoded)
		ro.budget = o.budget
		dec := engine.decide(plan, inp.sp, inp.fr, repl_route_opts_for(&inp_o, entry, plan, len(inp.raw), ro))
		engine.explain_to(&eb, plan, &dec)
	}
	return strings.to_string(eb)
}

@(private = "file", optimization_mode = "favor_size")
repl_eval_cached_entry :: proc(
	o: ^Options,
	entry: ^Serve_Cache_Entry,
	inputs: []Repl_Input,
	svars: []stury.Session_Var,
	spos: []stury.Session_Pos,
	aux: []engine.Aux_Source,
	col: ^Repl_Emit_Collector,
	eval_budget: tape.Budget,
	bguard: ^Locked_Allocator,
	balloc: runtime.Allocator,
	alloc: runtime.Allocator,
	stats_out: ^engine.Exec_Stats = nil,
) -> (err_msg: string) {
	guard_json_out := !o.has_to || (o.to_render == .None && o.to_spec == engine.spec_of_id(.Json))
	guard_nf := guard_json_out && (.Non_Finite not_in o.json_tolerate)
	gctx := Repl_Emit_Guard_Ctx{
		cfg       = {compact = true, join = true, guard_non_finite = guard_nf},
		err_alloc = alloc,
	}
	agg_stats: engine.Exec_Stats
	for &inp in inputs {
		inp_o := o^
		if inp.has_sheet_in { inp_o.sheet_in = inp.sheet_in }
		ro := read_opts_of(&inp_o, inp.sp, nil, xml_transcoded = inp.transcoded)
		if eval_budget.memory > 0 {
			ro.scratch = balloc
		}
		qerr := stury.Query_Error.None
		halt_code := 0
		read_err: tape.Error
		msg := ""
		msg_owned := false
		inp_stats: engine.Exec_Stats
		inp_stats_ptr := &inp_stats if stats_out != nil else nil

		switch entry.kind {
		case .Jq:
			jres := stury.jq_run(entry.jq_prog, inp.raw, inp.sp, repl_emit_collect_cb, col, {
				read            = ro,
				budget          = eval_budget,
				framing         = inp.fr,
				budget_exceeded = &bguard.exceeded if bguard != nil else nil,
				vars            = svars,
				pos             = spos,
				aux             = aux,
				build_config    = BUILD_CONFIG,
				hooks           = {ctx = &gctx, worker_setup = serve_jq_worker_setup, value_emit = repl_guarded_value_emit if guard_json_out else nil},
				stats           = inp_stats_ptr,
			}, balloc)
			defer stury.jq_run_result_destroy(&jres)
			qerr = jres.err
			halt_code = jres.halt_code
			read_err = jres.read_err
			if jres.message != "" {
				msg = strings.clone(jres.message, alloc)
				msg_owned = true
			}
		case .Jsonpath:
			jpres := stury.jsonpath_eval(entry.jp_prog, inp.raw, inp.sp, repl_jp_emit_cb, col, {
				read            = ro,
				budget          = eval_budget,
				framing         = inp.fr,
				budget_exceeded = &bguard.exceeded if bguard != nil else nil,
				hooks           = {ctx = &gctx, value_emit = repl_guarded_value_emit if guard_json_out else nil},
				stats           = inp_stats_ptr,
			}, balloc)
			qerr = jpres.err
			read_err = jpres.read_err
		case .Sql:
			sres := stury.sql_eval(entry.sql_prog, inp.raw, inp.sp, repl_emit_collect_cb, col, {
				read            = ro,
				budget          = eval_budget,
				framing         = inp.fr,
				vars            = svars,
				aux             = aux,
				budget_exceeded = &bguard.exceeded if bguard != nil else nil,
				hooks           = {ctx = &gctx, value_emit = repl_guarded_value_emit if guard_json_out else nil},
				stats           = inp_stats_ptr,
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
		if stats_out != nil {
			engine.stats_merge(&agg_stats, inp_stats)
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
		if qerr != .None && qerr != .Stopped && !(qerr == .Halted && halt_code == 0) {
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
	if stats_out != nil {
		if len(inputs) == 1 {
			agg_stats.source = inputs[0].disp
		} else if len(inputs) > 1 {
			agg_stats.source = "<files>"
		}
		stats_out^ = agg_stats
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
repl_write_preview :: proc(w: io.Writer, preview: []u8, cap_lines: int) {
	if w.procedure == nil || len(preview) == 0 { return }
	if cap_lines <= 0 {
		_, _ = io.write(w, preview)
		repl_flush_writer(w)
		return
	}
	nl_count := 0
	cut := -1
	for b, i in preview {
		if b == '\n' {
			nl_count += 1
			if nl_count == cap_lines && i + 1 < len(preview) {
				cut = i + 1
			}
		}
	}
	if cut >= 0 {
		total_lines := nl_count + (1 if preview[len(preview) - 1] != '\n' else 0)
		more_lines := total_lines - cap_lines
		_, _ = io.write(w, preview[:cut])
		fmt.wprintf(w, "... (%d more line%s; :more to show all, full output written on :quit)\n", more_lines, "" if more_lines == 1 else "s")
	} else {
		_, _ = io.write(w, preview)
	}
	repl_flush_writer(w)
}

@(private = "file")
REPL_HELP_TEXT :: `REPL commands:
  <filter>             Evaluate filter live against cached input and preview results
  :mode [jq|sql|jsonpath]  Show or switch query language mode
  :raw                 Toggle raw string output (-r)
  :compact             Toggle compact output (-c)
  :filter              Show the last successful filter expression
  :history             Show evaluated filter history
  :more                Show full output of the last preview
  :save <file>         Write the last successful output atomically to <file>
  :cache               Show compile cache statistics
  :explain [filter]    Show execution plan and route (for last or given filter)
  :analyze [filter]    Show execution actuals and stage timings
  :help, :h            Show this help
  :quit, :q            Exit and emit last successful result to stdout (or Ctrl-D)
`

@(private = "file")
Repl_Ctx :: struct {
	eff_o:        ^Options,
	inputs:       []Repl_Input,
	var_sh:       ^Shared_Query_State,
	aux_sources:  []engine.Aux_Source,
	preview_cfg:  ^Render_Config,
	stdout_cfg:   ^Render_Config,
	load_guard:   ^Locked_Allocator,
	load_alloc:   runtime.Allocator,
	input_bytes:  u64,
	stderr_w:     io.Writer,
	alloc:        runtime.Allocator,
	preview_cap:  int,
	last_stdout:  ^[]u8,
	last_preview: ^[]u8,
}

@(private = "file", optimization_mode = "favor_size")
repl_run_filter :: proc(
	rc: ^Repl_Ctx,
	entry: ^Serve_Cache_Entry,
	compile_ms: f64,
	commit_outputs: bool,
	out_count: ^u64 = nil,
	out_falsy: ^bool = nil,
	stats_out: ^engine.Exec_Stats = nil,
) -> bool {
	t_all := time.tick_now()
	eval_budget := rc.eff_o.budget
	eval_guard: Locked_Allocator
	eval_alloc := rc.alloc
	eval_guard_ptr: ^Locked_Allocator = nil
	if rc.eff_o.budget.memory > 0 {
		used_persist := locked_allocator_used(rc.load_guard)
		if used_persist >= rc.eff_o.budget.memory {
			if rc.stderr_w.procedure != nil {
				fmt.wprintln(rc.stderr_w, "stury: error: memory limit exceeded (--max-memory)")
				repl_flush_writer(rc.stderr_w)
			}
			return false
		}
		rem_mem := rc.eff_o.budget.memory - used_persist
		eval_budget.memory = rem_mem
		eval_alloc = locked_allocator_of(&eval_guard, rc.alloc, rem_mem)
		eval_guard_ptr = &eval_guard
	}
	defer if rc.eff_o.budget.memory > 0 { locked_allocator_destroy(&eval_guard) }

	out_limit, out_from_mem := query_output_limit_for(eval_budget.memory, rc.input_bytes)
	col := Repl_Emit_Collector{
		output_limit    = out_limit,
		output_from_mem = out_from_mem,
		bguard          = eval_guard_ptr,
		balloc          = eval_alloc,
	}
	col.items_buf.allocator = eval_alloc
	defer delete(col.items_buf)

	eval_stats: engine.Exec_Stats
	eval_err := repl_eval_cached_entry(rc.eff_o, entry, rc.inputs, rc.var_sh.cli_vars, rc.var_sh.cli_pos, rc.aux_sources, &col, eval_budget, eval_guard_ptr, eval_alloc, rc.alloc, &eval_stats)
	if eval_err != "" {
		if rc.stderr_w.procedure != nil {
			fmt.wprintf(rc.stderr_w, "stury: error: %s\n", eval_err)
			repl_flush_writer(rc.stderr_w)
		}
		delete(eval_err, rc.alloc)
		return false
	}

	preview_buf := make([dynamic]u8, 0, 0 if eval_budget.memory > 0 else 1024, eval_alloc)
	defer delete(preview_buf)
	next_stdout := make([dynamic]u8, 0, 0 if eval_budget.memory > 0 else 1024, eval_alloc)
	defer delete(next_stdout)
	t_write := time.tick_now()
	rerr := repl_render_outputs(rc.eff_o, rc.preview_cfg, rc.stdout_cfg, col.items_buf[:], col.count, &preview_buf, &next_stdout, eval_budget, eval_guard_ptr, eval_alloc, rc.input_bytes, rc.alloc)
	write_ms := time.duration_milliseconds(time.tick_since(t_write))
	if rerr != "" {
		if rc.stderr_w.procedure != nil {
			fmt.wprintf(rc.stderr_w, "stury: error: %s\n", rerr)
			repl_flush_writer(rc.stderr_w)
		}
		delete(rerr, rc.alloc)
		return false
	}
	if commit_outputs {
		src_stdout := preview_buf[:] if rc.preview_cfg.color == rc.stdout_cfg.color else next_stdout[:]
		new_stdout: []u8
		if len(src_stdout) > 0 {
			nerr: runtime.Allocator_Error
			new_stdout, nerr = make([]u8, len(src_stdout), rc.load_alloc)
			if nerr != nil {
				if rc.eff_o.budget.memory > 0 {
					sync.atomic_store(&rc.load_guard.exceeded, 0)
				}
				if rc.stderr_w.procedure != nil {
					fmt.wprintln(rc.stderr_w, "stury: error: memory limit exceeded (--max-memory)")
					repl_flush_writer(rc.stderr_w)
				}
				return false
			}
			copy(new_stdout, src_stdout)
		}
		delete(rc.last_stdout^, rc.load_alloc)
		rc.last_stdout^ = new_stdout

		delete(rc.last_preview^, rc.load_alloc)
		rc.last_preview^ = nil
		if len(preview_buf) > 0 && (rc.eff_o.budget.memory == 0 || u64(len(preview_buf)) <= rc.eff_o.budget.memory) {
			if np, nperr := make([]u8, len(preview_buf), rc.load_alloc); nperr == nil {
				copy(np, preview_buf[:])
				rc.last_preview^ = np
			} else if rc.eff_o.budget.memory > 0 {
				sync.atomic_store(&rc.load_guard.exceeded, 0)
			}
		}
		repl_write_preview(rc.stderr_w, preview_buf[:], rc.preview_cap)
	}
	eval_stats.plan_ms += compile_ms
	eval_stats.write_ms += write_ms
	eval_stats.elapsed_ms = compile_ms + time.duration_milliseconds(time.tick_since(t_all))
	if out_count != nil { out_count^ = col.count }
	if out_falsy != nil { out_falsy^ = col.last_falsy }
	if stats_out != nil { stats_out^ = eval_stats }
	return true
}

@(private, optimization_mode = "favor_size")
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

	// Prepare CLI variable bindings (`--arg`, `--argjson`, `--rawfile`, `--slurpfile`, `--args`, `--jsonargs`).
	var_sh: Shared_Query_State
	defer destroy_cli_preloaded(&var_sh, alloc)
	if verr := preload_shared_vars(&var_sh, o, alloc); verr != "" {
		defer delete(verr, alloc)
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: %s\n", verr)
		}
		return EXIT_USAGE
	}
	if perr := preload_shared_pos(&var_sh, o, alloc); perr != "" {
		defer delete(perr, alloc)
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: %s\n", perr)
		}
		return EXIT_USAGE
	}
	aux_views := make([dynamic]Input_View, 0, len(o.with_sources), alloc)
	aux_sources := make([dynamic]engine.Aux_Source, 0, len(o.with_sources), alloc)
	defer {
		for &av in aux_views { input_view_release(&av) }
		delete(aux_views)
		delete(aux_sources)
	}
	for ws in o.with_sources {
		if ws.path == "-" {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: --with %s=- cannot read stdin in --repl mode\n", ws.name)
			}
			return EXIT_USAGE
		}
		av, aux, acode := load_one_aux_source(o, ws.name, ws.path, ws.has_fmt, ws.spec, ws.framing, nil, false, stderr_w, load_alloc, alloc)
		if acode != EXIT_OK {
			return acode
		}
		append(&aux_views, av)
		append(&aux_sources, aux)
		repl_input_bytes += u64(len(av.data))
	}

	aux_names := make([dynamic]string, 0, len(o.with_sources), alloc)
	defer delete(aux_names)
	for ws in o.with_sources {
		append(&aux_names, ws.name)
	}
	base_sort.ordered(aux_names[:])

	var_names := make([dynamic]string, 0, len(o.vars) + len(o.with_sources), alloc)
	defer delete(var_names)
	for vs in o.vars {
		append(&var_names, vs.name)
	}
	for ws in o.with_sources {
		if !slice.contains(var_names[:], ws.name) {
			append(&var_names, ws.name)
		}
	}
	base_sort.ordered(var_names[:])

	// Initialize `Serve_State` to reuse its thread-safe LRU compile cache for jq/JSONPath/SQL filters.
	srv: Serve_State
	serve_state_init(&srv, o, alloc, allow_files_override = true, budget_override = o.budget)
	defer serve_state_destroy(&srv)

	eff_o := o^
	mode := Repl_Mode.Sql if eff_o.sql else (.Jsonpath if eff_o.jsonpath else .Jq)
	rebuild_cfgs :: proc(eo: ^Options, stderr_is_tty: bool, stderr_w: io.Writer, pcfg, scfg: ^Render_Config, alloc: runtime.Allocator) {
		render_config_destroy(pcfg, alloc)
		render_config_destroy(scfg, alloc)
		preview_color := eo.color_mode == .Always || (eo.color_mode == .Auto && stderr_is_tty && !eo.raw && (!eo.has_to || eo.to_render == .Table))
		pcfg^ = build_render_config(eo, preview_color, stderr_w, alloc)
		scfg^ = build_render_config(eo, eo.color_mode == .Always, io.Writer{} if pcfg.color else stderr_w, alloc)
	}
	preview_cfg: Render_Config
	stdout_cfg: Render_Config
	rebuild_cfgs(&eff_o, stderr_is_tty, stderr_w, &preview_cfg, &stdout_cfg, alloc)
	defer render_config_destroy(&preview_cfg, alloc)
	defer render_config_destroy(&stdout_cfg, alloc)

	line_buf := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else 256, load_alloc)
	defer delete(line_buf)
	expr_buf := make([dynamic]u8, 0, 0 if o.budget.memory > 0 else 256, load_alloc)
	defer delete(expr_buf)
	last_stdout: []u8
	defer delete(last_stdout, load_alloc)
	last_preview: []u8
	defer delete(last_preview, load_alloc)

	history := make([dynamic]string, 0, 16, alloc)
	defer {
		for h in history { delete(h, alloc) }
		delete(history)
	}

	last_filter := ""
	defer if last_filter != "" { delete(last_filter, alloc) }
	last_mode := mode
	last_stats: engine.Exec_Stats
	has_last_stats := false
	has_last_ok := false
	last_count := u64(0)
	last_falsy := false
	preview_cap := REPL_PREVIEW_MAX_LINES if (stderr_is_tty && !has_override) else 0
	rctx_eval := Repl_Ctx{
		eff_o        = &eff_o,
		inputs       = inputs[:],
		var_sh       = &var_sh,
		aux_sources  = aux_sources[:],
		preview_cfg  = &preview_cfg,
		stdout_cfg   = &stdout_cfg,
		load_guard   = &load_guard,
		load_alloc   = load_alloc,
		input_bytes  = repl_input_bytes,
		stderr_w     = stderr_w,
		alloc        = alloc,
		preview_cap  = preview_cap,
		last_stdout  = &last_stdout,
		last_preview = &last_preview,
	}

	for {
		clear(&expr_buf)
		prompt := "stury> "
		eof_hit := false
		line_err := false
		for {
			raw_line: string
			read_st: Repl_Read_Status
			used_tty := false
			if !cmd_reader.from_mem && cmd_reader.file != nil {
				raw_line, read_st, used_tty = repl_read_line_tty(cmd_reader.file, stderr_w, prompt, history[:], &line_buf)
			}
			if !used_tty {
				if stderr_w.procedure != nil {
					_, _ = io.write_string(stderr_w, prompt)
					repl_flush_writer(stderr_w)
				}
				raw_line, read_st = repl_read_line(&cmd_reader, &line_buf)
			}
			switch read_st {
			case .Eof:
				if stderr_w.procedure != nil && !has_override && !used_tty {
					_, _ = io.write_string(stderr_w, "\n")
					repl_flush_writer(stderr_w)
				}
				eof_hit = true
			case .Too_Long:
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: error: input line exceeds maximum length")
					repl_flush_writer(stderr_w)
				}
				line_err = true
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
				line_err = true
			case .Ok:
			}
			if eof_hit || line_err { break }
			if len(expr_buf) == 0 && len(strings.trim_space(raw_line)) == 0 {
				break
			}
			if len(expr_buf) > 0 {
				if _, aerr := append(&expr_buf, '\n'); aerr != nil { line_err = true; break }
			}
			// Strip trailing line-continuation backslash when continuing a line.
			chunk := raw_line
			has_bs := false
			if tr := strings.trim_right(chunk, " \t\r"); len(tr) > 0 && tr[len(tr) - 1] == '\\' && !strings.has_prefix(strings.trim_left_space(tr), ":") {
				has_bs = true
				chunk = tr[:len(tr) - 1]
			}
			if len(expr_buf) + len(chunk) > REPL_MAX_LINE_BYTES {
				if stderr_w.procedure != nil {
					fmt.wprintln(stderr_w, "stury: error: input line exceeds maximum length")
					repl_flush_writer(stderr_w)
				}
				line_err = true
				break
			}
			if len(chunk) > 0 {
				if _, aerr := append(&expr_buf, ..transmute([]u8)chunk); aerr != nil {
					if o.budget.memory > 0 { sync.atomic_store(&load_guard.exceeded, 0) }
					if stderr_w.procedure != nil {
						fmt.wprintln(stderr_w, "stury: error: memory limit exceeded (--max-memory)" if o.budget.memory > 0 else "stury: error: out of memory")
						repl_flush_writer(stderr_w)
					}
					line_err = true
					break
				}
			}
			if !has_bs {
				break
			}
			prompt = "... "
		}
		if eof_hit && len(expr_buf) == 0 {
			break
		}
		if line_err {
			continue
		}
		expr := strings.trim_space(string(expr_buf[:]))
		if expr == "" {
			if eof_hit { break }
			continue
		}

		if strings.has_prefix(expr, ":") {
			cmd_name := expr
			cmd_arg := ""
			if sp := strings.index_any(expr, " \t"); sp >= 0 {
				cmd_name = expr[:sp]
				cmd_arg = strings.trim_space(expr[sp + 1:])
			}
			switch cmd_name {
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
			case ":mode":
				if cmd_arg == "" {
					if stderr_w.procedure != nil {
						mname := "sql" if mode == .Sql else ("jsonpath" if mode == .Jsonpath else "jq")
						fmt.wprintf(stderr_w, "mode: %s\n", mname)
						repl_flush_writer(stderr_w)
					}
					continue
				}
				switch cmd_arg {
				case "jq":       mode = .Jq
				case "sql":      mode = .Sql
				case "jsonpath": mode = .Jsonpath
				case:
					if stderr_w.procedure != nil {
						fmt.wprintf(stderr_w, "stury: repl: unknown mode %q (expected jq, sql, or jsonpath)\n", cmd_arg)
						repl_flush_writer(stderr_w)
					}
					continue
				}
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "mode: %s\n", cmd_arg)
					repl_flush_writer(stderr_w)
				}
				continue
			case ":raw":
				eff_o.raw = !eff_o.raw
				rebuild_cfgs(&eff_o, stderr_is_tty, stderr_w, &preview_cfg, &stdout_cfg, alloc)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "raw: %s\n", "on" if eff_o.raw else "off")
					repl_flush_writer(stderr_w)
				}
				continue
			case ":compact":
				eff_o.compact = !eff_o.compact
				rebuild_cfgs(&eff_o, stderr_is_tty, stderr_w, &preview_cfg, &stdout_cfg, alloc)
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "compact: %s\n", "on" if eff_o.compact else "off")
					repl_flush_writer(stderr_w)
				}
				continue
			case ":history":
				if stderr_w.procedure != nil {
					if len(history) == 0 {
						fmt.wprintln(stderr_w, "(empty)")
					} else {
						for h, hi in history {
							fmt.wprintf(stderr_w, "%3d  %s\n", hi + 1, h)
						}
					}
					repl_flush_writer(stderr_w)
				}
				continue
			case ":more":
				if stderr_w.procedure != nil {
					if !has_last_ok || len(last_preview) == 0 {
						fmt.wprintln(stderr_w, "(none)")
					} else {
						_, _ = io.write(stderr_w, last_preview[:])
					}
					repl_flush_writer(stderr_w)
				}
				continue
			case ":save":
				if cmd_arg == "" {
					if stderr_w.procedure != nil {
						fmt.wprintln(stderr_w, "stury: repl: usage: :save <file>")
						repl_flush_writer(stderr_w)
					}
					continue
				}
				if !has_last_ok {
					if stderr_w.procedure != nil {
						fmt.wprintln(stderr_w, "stury: repl: no evaluated output to save")
						repl_flush_writer(stderr_w)
					}
					continue
				}
				af, aok := atomic_output_open(cmd_arg, stderr_w, alloc)
				if aok {
					if werr := write_all_os_file(af.file, last_stdout); werr != nil {
						atomic_output_abort(&af)
						if stderr_w.procedure != nil {
							fmt.wprintf(stderr_w, "stury: error: Could not write %s: %s\n", cmd_arg, os.error_string(werr))
						}
					} else if atomic_output_commit(&af, stderr_w) && stderr_w.procedure != nil {
						fmt.wprintf(stderr_w, "saved %d bytes to %s\n", len(last_stdout), cmd_arg)
					}
				}
				repl_flush_writer(stderr_w)
				continue
			case ":cache":
				if stderr_w.procedure != nil {
					sync.mutex_lock(&srv.cache.lock)
					hits, misses, entries := srv.cache.hits, srv.cache.misses, srv.cache.s3.count
					sync.mutex_unlock(&srv.cache.lock)
					fmt.wprintf(stderr_w, "cache: hits=%d misses=%d entries=%d\n", hits, misses, entries)
					repl_flush_writer(stderr_w)
				}
				continue
			case ":explain":
				target_expr := cmd_arg if cmd_arg != "" else last_filter
				target_mode := mode if cmd_arg != "" else last_mode
				if cmd_arg == "" && !has_last_ok {
					if stderr_w.procedure != nil {
						fmt.wprintln(stderr_w, "(none)")
						repl_flush_writer(stderr_w)
					}
					continue
				}
				if exp_entry, eok := repl_compile_entry(&eff_o, &srv, target_mode, target_expr, var_names[:], aux_names[:], stderr_w, alloc); eok {
					exp_str := repl_build_explain(&eff_o, exp_entry, inputs[:], alloc)
					serve_cache_entry_release(exp_entry)
					if stderr_w.procedure != nil {
						_, _ = io.write_string(stderr_w, exp_str)
						repl_flush_writer(stderr_w)
					}
					delete(exp_str, alloc)
				}
				continue
			case ":analyze":
				if cmd_arg == "" {
					if stderr_w.procedure != nil {
						if !has_last_ok || !has_last_stats {
							fmt.wprintln(stderr_w, "(none)")
						} else {
							explain_analyze_print(stderr_w, &last_stats, alloc)
						}
						repl_flush_writer(stderr_w)
					}
					continue
				}
				t_comp := time.tick_now()
				if ana_entry, aok := repl_compile_entry(&eff_o, &srv, mode, cmd_arg, var_names[:], aux_names[:], stderr_w, alloc); aok {
					comp_ms := time.duration_milliseconds(time.tick_since(t_comp))
					ana_stats: engine.Exec_Stats
					run_ok := repl_run_filter(&rctx_eval, ana_entry, comp_ms, false, stats_out = &ana_stats)
					serve_cache_entry_release(ana_entry)
					if run_ok {
						explain_analyze_print(stderr_w, &ana_stats, alloc)
						repl_flush_writer(stderr_w)
					}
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

		// Record in session history (skip consecutive duplicate).
		if len(history) == 0 || history[len(history) - 1] != expr {
			if cl, cerr := strings.clone(expr, alloc); cerr == nil {
				append(&history, cl)
			}
		}

		// Compile or retrieve filter from `serve`'s LRU compile cache.
		t_compile := time.tick_now()
		entry, cok := repl_compile_entry(&eff_o, &srv, mode, expr, var_names[:], aux_names[:], stderr_w, alloc)
		compile_ms := time.duration_milliseconds(time.tick_since(t_compile))
		if !cok {
			if eof_hit { break }
			continue
		}

		run_count := u64(0)
		run_falsy := false
		run_stats: engine.Exec_Stats
		if !repl_run_filter(&rctx_eval, entry, compile_ms, true, &run_count, &run_falsy, &run_stats) {
			serve_cache_entry_release(entry)
			if eof_hit { break }
			continue
		}

		last_count = run_count
		last_falsy = run_falsy

		if last_filter != "" {
			delete(last_filter, alloc)
		}
		last_filter = strings.clone(expr, alloc)
		last_mode = mode
		last_stats = run_stats
		has_last_stats = true
		serve_cache_entry_release(entry)
		has_last_ok = true
		if eof_hit { break }
	}

	// On clean exit, emit the final evaluated value(s) of the last successful filter to stdout.
	if has_last_ok && len(last_stdout) > 0 {
		osink: Out_Stream
		out_stream_init_stdout(&osink, stdout_w, &eff_o, rctx, stdout_cfg.color)
		out_stream_query_cap_init(&osink, eff_o.budget.memory, repl_input_bytes)
		if !out_stream_bytes(&osink, last_stdout[:]) || !out_stream_flush(&osink) {
			return report_out_stream_error(&osink, stderr_w)
		}
	}

	if eff_o.exit_status {
		if !has_last_ok || last_count == 0 {
			return EXIT_NO_OUTPUT
		}
		if last_falsy {
			return EXIT_FALSY
		}
	}
	return EXIT_OK
}
