package cli

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"

// Live-tailing (`--follow`) implementation: option validation, cross-platform stop signal state,
// polling/truncation/rotation file source, and incremental record streaming across supported formats.

// Poll interval while idle at EOF or waiting on a FIFO/pipe (25 ms balances instant response with near-zero CPU).
@(private = "file")
FOLLOW_POLL_MS :: i32(25)

// Process-wide atomic stop flag set only by the OS signal/console-ctrl handler (or tests via `follow_request_stop`).
@(private)
follow_stop_flag: i32

// Signals an active `--follow` loop to stop cleanly (primarily for deterministic tests).
follow_request_stop :: proc() {
	sync.atomic_store(&follow_stop_flag, 1)
}

// Clears the `--follow` stop flag.
follow_reset_stop :: proc() {
	sync.atomic_store(&follow_stop_flag, 0)
}

// Reports whether a stop signal has been received for `--follow`.
follow_is_stopped :: #force_inline proc() -> bool {
	return sync.atomic_load(&follow_stop_flag) != 0
}

@(private)
Follow_File_Id :: struct {
	dev:   u64,
	ino:   u64,
	valid: bool,
}

@(private = "file")
Follow_Fill_Status :: enum u8 {
	Got_Bytes,
	Truncated,
	Rotated,
	Stopped,
	Io_Error,
	Out_Of_Memory,
}

@(private = "file")
Follow_Pos :: struct {
	line: u64, // 0-based count of '\n'
	col:  u64, // 0-based UTF-8 codepoint count since last '\n'
}

@(private = "file")
Follow_Source :: struct {
	path:          string,
	file:          ^os.File,
	is_regular:    bool,
	is_named_fifo: bool,
	file_offset:   i64,
	max_chunk:     int,
	id:            Follow_File_Id,
	err:           os.Error,
	alloc:         runtime.Allocator,
}

@(private = "file")
follow_format_supported :: proc "contextless" (fe: engine.Format_Entry) -> bool {
	return .Concat_Promote in fe.caps || .Tabular_Header in fe.caps
}

// Validates `--follow` flag combinations, file count, compression, and input format.
@(private)
validate_follow_options :: proc(o: ^Options) -> string {
	a := o.allocator
	if o.command != .Run {
		cmd_name: string
		#partial switch o.command {
		case .Check:  cmd_name = "check"
		case .Fmt:    cmd_name = "fmt"
		case .Edit:   cmd_name = "edit"
		case .Diff:        cmd_name = "diff"
		case .Schema:      cmd_name = "schema"
		case .Completions: cmd_name = "completions"
		case .Config:      cmd_name = "config"
		case .Serve:       cmd_name = "serve"
		}
		return fmt.aprintf("--follow answers each record of a file as it is appended: it cannot be combined with %s", cmd_name, allocator = a)
	}
	other := "--each" if o.each else
		"--slurp" if o.slurp else
		"--null-input" if o.null_input else
		"--stream-errors" if o.stream_errors else
		"--stream" if o.stream else
		"--grow-header" if o.grow_header else
		"--glob" if len(o.globs) > 0 else
		"--files-from" if o.files_from != "" else
		"--no-ignore" if o.no_ignore else ""
	if other != "" {
		return fmt.aprintf("--follow answers each record of a file as it is appended: it cannot be combined with %s", other, allocator = a)
	}
	if o.to_render != .None {
		return fmt.aprintf("--follow answers each record of a file as it is appended: it cannot be combined with --to %s", o.to_name, allocator = a)
	}
	if o.has_to {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && .Columnar_Buffered_Write in te.caps {
			return fmt.aprintf("--follow answers each record of a file as it is appended: it cannot be combined with --to %s", o.to_name, allocator = a)
		}
	}
	switch {
	case len(o.files) == 0:
		return strings.clone("--follow follows one named file, and none was given", a)
	case len(o.files) > 1:
		return fmt.aprintf("--follow follows one named file, not %d files", len(o.files), allocator = a)
	case o.files[0] == "-":
		return strings.clone("--follow follows one named file, not stdin", a)
	}
	if _, comp := engine.strip_compression_suffix(o.files[0]); comp != .None {
		return strings.clone("--follow cannot follow a compressed file", a)
	}
	if !o.raw_input {
		sp, _ := detect_file_spec(o, o.files[0])
		fe, _ := engine.entry_of_spec(sp)
		if !follow_format_supported(fe) {
			return fmt.aprintf("--follow reads records: %s makes one text of a file", fe.name, allocator = a)
		}
	}
	return ""
}

@(private = "file")
follow_pos_advance :: proc "contextless" (pos: Follow_Pos, span: []u8) -> Follow_Pos {
	p := pos
	for b in span {
		if b == '\n' {
			p.line += 1
			p.col = 0
		} else if b & 0xC0 != 0x80 {
			p.col += 1
		}
	}
	return p
}

@(private = "file")
follow_record_line :: proc "contextless" (win_pos: Follow_Pos, buf: []u8, rel_hi: int) -> i64 {
	if rel_hi <= 0 {
		return i64(win_pos.line) + 1
	}
	clamped := min(rel_hi, len(buf))
	end_pos := follow_pos_advance(win_pos, buf[:clamped])
	if clamped > 0 && buf[clamped - 1] == '\n' {
		return max(i64(end_pos.line), 1)
	}
	return i64(end_pos.line) + 1
}

@(private = "file")
adjust_window_err :: proc "contextless" (err: tape.Error, win_from: u64) -> tape.Error {
	if f, is_f := err.(tape.Fault); is_f && f.at != tape.NO_BYTE && f.at >= win_from {
		f.at -= win_from
		return f
	}
	if ex, is_ex := err.(tape.Exceeded); is_ex && ex.at != tape.NO_BYTE && ex.at >= win_from {
		ex.at -= win_from
		return ex
	}
	return err
}

@(private = "file")
set_doc_origin :: proc(doc: ^tape.Document, origin: tape.Origin) {
	if doc.ext == nil {
		ext, err := tape.ext_make({}, doc.allocator)
		if err != nil {
			return
		}
		doc.ext = ext
	}
	doc.ext.origin = origin
}

@(private = "file")
follow_source_open :: proc(path: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (fs: Follow_Source, stopped, ok: bool) {
	f, ferr := open_input_path(path, alloc)
	if ferr != nil {
		if follow_is_stopped() {
			return {}, true, false
		}
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not open %s: %s\n", path, format_os_error(ferr))
		}
		return {}, false, false
	}
	is_reg := false
	if fi, serr := os.fstat(f, alloc); serr == nil {
		defer os.file_info_delete(fi, alloc)
		if fi.type == .Directory {
			os.close(f)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: %s: Is a directory\n", path)
			}
			return {}, false, false
		}
		is_reg = fi.type == .Regular
	}
	id := follow_fd_identity(f) if is_reg else {}
	is_fifo := !is_reg && follow_is_named_fifo(path, f)
	return {path = path, file = f, is_regular = is_reg, is_named_fifo = is_fifo, id = id, alloc = alloc}, false, true
}

@(private = "file")
follow_source_close :: proc(fs: ^Follow_Source) {
	if fs != nil && fs.file != nil {
		os.close(fs.file)
		fs.file = nil
	}
}

@(private = "file")
follow_flush_outputs :: proc(worker: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if osink.failed {
		return report_out_stream_error(osink, stderr_w)
	}
	ex := cw_extra(worker)
	if ex.tw != nil && ex.pipe_tab_dirty {
		code := finish_tab_writer(worker, osink, stderr_w, alloc)
		ex.pipe_tab_dirty = false
		if code != EXIT_OK {
			return code
		}
		ex.pipe_tab_headed = true
	}
	if osink.cursor > 0 && !out_stream_flush(osink) {
		return report_out_stream_error(osink, stderr_w)
	}
	return EXIT_OK
}

@(private = "file")
follow_try_read_chunk :: proc(fs: ^Follow_Source, buf: ^[dynamic]u8, chunk: []u8) -> (got: bool, eof: bool, status: Follow_Fill_Status) {
	for {
		n, err := os.read(fs.file, chunk)
		if n > 0 {
			fs.file_offset += i64(n)
			if _, aerr := append(buf, ..chunk[:n]); aerr != nil {
				fs.err = aerr
				return false, false, .Out_Of_Memory
			}
			return true, false, .Got_Bytes
		}
		if err == nil || err == io.Error.EOF || err == os.General_Error.Broken_Pipe {
			return false, true, .Got_Bytes
		}
		if follow_is_stopped() {
			return false, false, .Stopped
		}
		if follow_is_eintr(err) {
			continue
		}
		fs.err = err
		return false, false, .Io_Error
	}
}

@(private = "file")
follow_source_fill :: proc(
	fs: ^Follow_Source,
	buf: ^[dynamic]u8,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (Follow_Fill_Status, int) {
	chunk: [65536]u8 = ---
	read_buf := chunk[:fs.max_chunk] if (fs.max_chunk > 0 && fs.max_chunk < len(chunk)) else chunk[:]
	if fs.is_regular {
		got, eof, st := follow_try_read_chunk(fs, buf, read_buf)
		if got { return .Got_Bytes, EXIT_OK }
		if !eof { return st, EXIT_OK }

		if fcode := follow_flush_outputs(worker, osink, stderr_w, alloc); fcode != EXIT_OK {
			return .Stopped, fcode
		}
		for {
			if follow_is_stopped() {
				return .Stopped, EXIT_OK
			}
			if size, serr := os.file_size(fs.file); serr == nil && size < fs.file_offset {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: %s: file truncated\n", fs.path)
				}
				_, _ = os.seek(fs.file, 0, .Start)
				fs.file_offset = 0
				return .Truncated, EXIT_OK
			}
			if fs.id.valid {
				cur_id := follow_path_identity(fs.path, alloc)
				if cur_id.valid && (cur_id.dev != fs.id.dev || cur_id.ino != fs.id.ino) {
					// Drain any final bytes written to the old inode before switching.
					dgot, deof, dst := follow_try_read_chunk(fs, buf, read_buf)
					if dgot { return .Got_Bytes, EXIT_OK }
					if !deof { return dst, EXIT_OK }
					if nf, nerr := open_input_path(fs.path, alloc); nerr == nil {
						is_dir, nreg := false, false
						if nfi, nserr := os.fstat(nf, alloc); nserr == nil {
							is_dir = nfi.type == .Directory
							nreg = nfi.type == .Regular
							os.file_info_delete(nfi, alloc)
						}
						if !is_dir {
							os.close(fs.file)
							fs.file = nf
							fs.is_regular = nreg
							fs.is_named_fifo = !nreg && follow_is_named_fifo(fs.path, nf)
							fs.file_offset = 0
							fs.id = follow_fd_identity(nf) if nreg else {}
							if stderr_w.procedure != nil {
								fmt.wprintf(stderr_w, "stury: %s: file replaced\n", fs.path)
							}
							return .Rotated, EXIT_OK
						}
						os.close(nf)
					}
				}
			}
			follow_sleep_poll(FOLLOW_POLL_MS)
			if follow_is_stopped() {
				return .Stopped, EXIT_OK
			}
			got, eof, st = follow_try_read_chunk(fs, buf, read_buf)
			if got { return .Got_Bytes, EXIT_OK }
			if !eof { return st, EXIT_OK }
		}
	}

	// Non-regular input (FIFO, `/dev/stdin` pipe, socket): poll before reading so signals wake immediately.
	ready, intr := follow_fd_ready(fs.file, 0)
	if intr || follow_is_stopped() {
		return .Stopped, EXIT_OK
	}
	if !ready {
		if fcode := follow_flush_outputs(worker, osink, stderr_w, alloc); fcode != EXIT_OK {
			return .Stopped, fcode
		}
	}
	for {
		if follow_is_stopped() {
			return .Stopped, EXIT_OK
		}
		if !ready {
			ready, intr = follow_fd_ready(fs.file, FOLLOW_POLL_MS)
			if intr || follow_is_stopped() {
				return .Stopped, EXIT_OK
			}
			if !ready {
				continue
			}
		}
		got, eof, st := follow_try_read_chunk(fs, buf, read_buf)
		if got { return .Got_Bytes, EXIT_OK }
		if !eof { return st, EXIT_OK }
		// Non-FIFO stream (anonymous pipe, socket) reached permanent EOF: stop cleanly instead of spinning.
		if !fs.is_named_fifo {
			return .Stopped, EXIT_OK
		}
		// Writer closed named FIFO: flush and poll-sleep to avoid busy spin until stopped or reopened.
		if fcode := follow_flush_outputs(worker, osink, stderr_w, alloc); fcode != EXIT_OK {
			return .Stopped, fcode
		}
		follow_sleep_poll(FOLLOW_POLL_MS)
		ready = false
	}
}

@(private = "file")
follow_eval_raw_line :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	disp: string,
	line_bytes: []u8,
	line_no: i64,
	gen_idx: int,
	total_rec_idx: ^u64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (stop: bool, code: int) {
	sv, st := make_sanitized_text_val(&worker.h, line_bytes, alloc)
	if st != .Ok {
		return true, EXIT_RUNTIME
	}
	rec_i := total_rec_idx^
	total_rec_idx^ += 1
	meta := engine.Record_Meta{file_index = gen_idx, file_path = disp, record_index = rec_i, raw_bytes = line_bytes}
	ex := cw_extra(worker)
	ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, line_no
	ee: engine.Exec_Error
	if sh.lang == .Jsonpath {
		ee = stury.session_eval_jp_value(worker, sv, meta, emit)
		query.release(&worker.h, sv)
	} else if sh.lang == .Sql {
		ee = stury.session_eval_sql_value(worker, sv, true, meta, emit)
		query.release(&worker.h, sv)
	} else {
		ee = stury.session_run_jq_value(worker, &worker.run, sv, meta, emit, true)
		if ee == .Failed {
			report_jq_record_error(sh, worker, meta, true)
			return false, EXIT_OK
		}
		stury.session_merge_outcome(&sh.session, worker, stury.order_key_of(meta), ee, true, rec_failed = false)
	}
	if ee == .Halted {
		return true, emit_halt_outcome(sh, worker, osink, stderr_w)
	}
	if osink.failed {
		return true, report_out_stream_error(osink, stderr_w)
	}
	if ee == .Stopped {
		return true, EXIT_OK
	}
	if ee != .None {
		_ = out_stream_flush(osink)
		return true, handle_shared_result(o, sh, {err = ee}, disp, line_bytes, engine.spec_of_id(.Json), stderr_w, alloc)
	}
	return false, EXIT_OK
}

@(private = "file")
run_follow_raw :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	pin: ^Plan_Pin_State,
	fs: ^Follow_Source,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if o.explain || o.plan_out != "" || o.plan_file != "" {
		dec := engine.decide(plan, engine.spec_of_id(.Json), .Lines, {raw_input = true, dups = o.dups, where_mode = o.where_mode})
		if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return pcode }
	}
	buf_alloc := sh.budget_alloc if o.budget.memory > 0 else alloc
	init_cap := 0 if o.budget.memory > 0 else 65536
	buf, berr := make([dynamic]u8, 0, init_cap, buf_alloc)
	if berr != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, fs.path, nil, engine.spec_of_id(.Json), stderr_w, alloc)
	}
	defer delete(buf)

	off := 0
	line_no := i64(0)
	gen_idx := 0
	total_rec_idx := u64(0)
	disp := fs.path
	for {
		for off < len(buf) {
			rel := bytes.index_byte(buf[off:], '\n')
			if rel < 0 {
				break
			}
			end := off + rel
			line_end := end
			when ODIN_OS == .Windows {
				if line_end > off && buf[line_end - 1] == '\r' {
					line_end -= 1
				}
			}
			line_no += 1
			if stop, scode := follow_eval_raw_line(o, cfg, sh, worker, osink, emit, disp, buf[off:line_end], line_no, gen_idx, &total_rec_idx, stderr_w, alloc); stop {
				return scode
			}
			off = end + 1
		}
		if off > 0 {
			if off == len(buf) {
				clear(&buf)
				off = 0
			} else if off >= 32 * 1024 {
				rem := len(buf) - off
				copy(buf[:rem], buf[off:])
				resize(&buf, rem)
				off = 0
			}
		}
		status, fcode := follow_source_fill(fs, &buf, worker, osink, stderr_w, alloc)
		if fcode != EXIT_OK {
			return fcode
		}
		switch status {
		case .Got_Bytes:
		case .Truncated, .Rotated:
			clear(&buf)
			off = 0
			line_no = 0
			gen_idx += 1
		case .Stopped:
			if off < len(buf) {
				line_no += 1
				if stop, scode := follow_eval_raw_line(o, cfg, sh, worker, osink, emit, disp, buf[off:], line_no, gen_idx, &total_rec_idx, stderr_w, alloc); stop {
					return scode
				}
			}
			return finalize_shared_status(o, sh, osink, stderr_w)
		case .Out_Of_Memory:
			_ = out_stream_flush(osink)
			return handle_shared_result(o, sh, {err = .No_Memory}, disp, buf[:], engine.spec_of_id(.Json), stderr_w, alloc)
		case .Io_Error:
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", disp, format_os_error(fs.err))
			}
			return EXIT_USAGE
		}
	}
}

@(private = "file")
follow_eval_record_doc :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	doc: ^tape.Document,
	raw: []u8,
	disp: string,
	sp: engine.Spec,
	rinfo: tape.Record,
	line_no: i64,
	gen_idx: int,
	total_rec_idx: ^u64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (stop: bool, code: int) {
	rec_i := total_rec_idx^
	total_rec_idx^ += 1
	meta := engine.Record_Meta{file_index = gen_idx, file_path = disp, lo = rinfo.lo, hi = rinfo.hi, record_index = rec_i, raw_bytes = raw}
	ex := cw_extra(worker)
	ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, line_no
	ee := stury.session_eval_doc(worker, doc, meta, emit)
	if ee == .Halted {
		return true, emit_halt_outcome(sh, worker, osink, stderr_w)
	}
	if osink.failed {
		return true, report_out_stream_error(osink, stderr_w)
	}
	if ee == .Stopped {
		return true, EXIT_OK
	}
	if ee != .None {
		_ = out_stream_flush(osink)
		return true, handle_shared_result(o, sh, {err = ee}, disp, raw, sp, stderr_w, alloc)
	}
	return false, EXIT_OK
}

@(private = "file")
follow_report_bad :: proc(
	qw: ^Quarantine_Writer,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	disp: string,
	err: tape.Error,
	src: []u8,
	place_src: []u8,
	place_off: u64,
	raw: []u8,
	sp: engine.Spec,
	file_rec_no: i64,
	win_pos: Follow_Pos,
	alloc: runtime.Allocator,
) {
	_ = out_stream_flush(osink)
	_ = print_tape_error(stderr_w, disp, err, src, sp, ignoring = true, place_src = place_src, place_off = place_off, line_offset = i64(win_pos.line), col_offset = i64(win_pos.col))
	if qw != nil && qw.active {
		_ = quarantine_write_bad(qw, file_rec_no, disp, err, raw, sp, alloc, place_src = place_src, place_off = place_off, line_offset = i64(win_pos.line), col_offset = i64(win_pos.col))
	}
}

// Entry point for `stury --follow`: installs stop signals, opens the followed path, and streams records live.
@(private)
run_follow_query :: proc(
	o: ^Options,
	cfg: ^Render_Config,
	plan: ^query.Plan,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	qw: ^Quarantine_Writer,
	pin: ^Plan_Pin_State,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> int {
	if sh.lang == .Sql && sh.sql_prog != nil && sh.sql_prog.exec_mode == .Pipeline && !worker.sql_run.stream_limit {
		if stderr_w.procedure != nil {
			fmt.wprintln(stderr_w, "stury: error: --follow cannot be combined with blocking SQL clauses (GROUP BY, ORDER BY, DISTINCT, CTE, or RIGHT/FULL JOIN)")
		}
		return EXIT_USAGE
	}
	if !ensure_tab_writer(o, cfg, worker, osink, alloc) {
		return EXIT_RUNTIME
	}
	if sh.lang == .Sql {
		worker.sql_framed = true
		worker.sql_reset_on_taint = false
	}
	defer if sh.lang == .Sql {
		worker.sql_framed = false
	}
	sig_state := follow_install_stop_signals()
	defer {
		follow_restore_stop_signals(&sig_state)
		follow_reset_stop()
	}

	path := o.files[0]
	fs, open_stopped, open_ok := follow_source_open(path, stderr_w, alloc)
	if !open_ok {
		return EXIT_OK if open_stopped else EXIT_USAGE
	}
	defer follow_source_close(&fs)
	if o.budget.memory > 0 {
		fs.max_chunk = int(clamp(o.budget.memory / 4, 256, 65536))
	}

	wex := cw_extra(worker)
	wex.has_pipe_line = true
	defer wex.has_pipe_line = false

	if o.raw_input {
		code := run_follow_raw(o, cfg, plan, sh, worker, osink, emit, pin, &fs, stderr_w, alloc)
		code = flush_and_teardown(worker, osink, stderr_w, alloc, code, code == EXIT_OK || (o.exit_status && code == EXIT_FALSY))
		quarantine_close(qw, stderr_w)
		return EXIT_USAGE if (qw != nil && qw.write_failed) else code
	}

	sp, fr := detect_file_spec(o, path)
	fe, _ := engine.entry_of_spec(sp)
	eff_fr := promote_single_framing(fe, fr)
	if eff_fr == .Single && fe.tabular {
		eff_fr = .Lines
	}
	tf, _ := engine.to_tape_framing(eff_fr)

	if pcode := explain_and_pin_serial_records(o, plan, sp, eff_fr, false, pin, stderr_w, alloc); pcode != EXIT_OK {
		return flush_and_teardown(worker, osink, stderr_w, alloc, pcode, false)
	}
	if sh.lang == .Sql && worker.sql_run.stream_limit && sh.sql_prog != nil && sh.sql_prog.stmt != nil && sh.sql_prog.stmt.has_limit && sh.sql_prog.stmt.limit == 0 {
		worker.sql_run.limit_reached = true
		code := flush_and_teardown(worker, osink, stderr_w, alloc, EXIT_OK, true)
		quarantine_close(qw, stderr_w)
		if qw != nil && qw.write_failed { return EXIT_USAGE }
		if code != EXIT_OK { return code }
		return finalize_shared_status(o, sh, osink, stderr_w)
	}

	ro := read_opts_of(o, sp, nil)
	if o.budget.memory > 0 {
		ro.scratch = sh.budget_alloc
	}
	path_ok := tape.path_dups(fe.format, ro)
	need_rebuild := !path_ok || o.dups == .First || (o.where_mode && !fe.binary && !(fe.tabular && sh.needs_overlay))

	root_paths := [1][]tape.Step{{}}
	dem: tape.Demand
	dem_ready := false
	if !need_rebuild {
		derr: runtime.Allocator_Error
		dem, derr = tape.demand_of(root_paths[:], nil, nil, sh.needs_overlay, alloc)
		if derr != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return EXIT_RUNTIME
		}
		dem_ready = true
	}
	defer if dem_ready { tape.destroy_demand(&dem) }

	buf_alloc := sh.budget_alloc if o.budget.memory > 0 else alloc
	init_cap := 0 if o.budget.memory > 0 else 65536
	buf, berr := make([dynamic]u8, 0, init_cap, buf_alloc)
	if berr != nil {
		return handle_shared_result(o, sh, {err = .No_Memory}, path, nil, sp, stderr_w, alloc)
	}
	defer delete(buf)

	dsv_hdr: [dynamic]u8
	dsv_hdr.allocator = buf_alloc
	defer delete(dsv_hdr)
	dsv_comb: [dynamic]u8
	dsv_comb.allocator = buf_alloc
	defer delete(dsv_comb)

	pieces := tape.Pieces{allocator = alloc}
	recs: ^tape.Records
	defer {
		if recs != nil { tape.destroy_records(recs) }
		tape.destroy(&pieces)
	}

	win_from := u64(0)
	win_pos := Follow_Pos{}
	file_rec_no := i64(0)
	gen_idx := 0
	total_rec_idx := u64(0)
	bad_cnt := u64(0)
	draining_stop := false
	code := EXIT_OK

	out_recs: [64]tape.Record
	docs: [64]tape.Document
	ans: [64]tape.Span_Answer

	reset_stream :: proc(recs: ^^tape.Records, pieces: ^tape.Pieces, buf, dsv_hdr: ^[dynamic]u8, win_from: ^u64, win_pos: ^Follow_Pos, file_rec_no: ^i64, gen_idx: ^int, alloc: runtime.Allocator) {
		if recs^ != nil {
			tape.destroy_records(recs^)
			recs^ = nil
		}
		tape.destroy(pieces)
		pieces^ = {allocator = alloc}
		clear(buf)
		clear(dsv_hdr)
		win_from^ = 0
		win_pos^ = {}
		file_rec_no^ = 0
		gen_idx^ += 1
	}

	main_loop: for {
		if recs == nil && len(buf) > 0 {
			open_ro := ro
			open_ro.pieces = &pieces
			if !path_ok {
				open_ro.dups = .Default
			}
			pieces.from = 0
			pieces.last = draining_stop
			r, rerr := engine.records_open(buf[:], sp, tf, open_ro, nil, alloc)
			if rerr != nil {
				_ = out_stream_flush(osink)
				_ = print_tape_error(stderr_w, path, rerr, buf[:], sp)
				code = EXIT_RUNTIME
				break main_loop
			}
			r.skip_bad = true
			recs = r
			if need_rebuild && fe.tabular && len(dsv_hdr) == 0 && !o.dsv_in.no_header && recs.at != .Start && recs.pos <= u64(len(buf)) {
				if _, aerr := append(&dsv_hdr, ..buf[:recs.pos]); aerr != nil {
					_ = out_stream_flush(osink)
					code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
					break main_loop
				}
			}
		}

		if recs != nil {
			for {
				n: int
				if need_rebuild {
					n = tape.records_find(recs, nil, out_recs[:], ans[:], {}, alloc)
				} else {
					n = tape.records_scan(recs, &dem, out_recs[:], docs[:], {}, alloc)
				}
				if need_rebuild && fe.tabular && len(dsv_hdr) == 0 && !o.dsv_in.no_header && win_from == 0 {
					aerr: runtime.Allocator_Error
					if n > 0 && out_recs[0].lo <= u64(len(buf)) {
						_, aerr = append(&dsv_hdr, ..buf[:out_recs[0].lo])
					} else if recs.at != .Start && recs.pos <= u64(len(buf)) {
						_, aerr = append(&dsv_hdr, ..buf[:recs.pos])
					}
					if aerr != nil {
						_ = out_stream_flush(osink)
						code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
						break main_loop
					}
				}
				if n == 0 {
					break
				}
				for i in 0 ..< n {
					rinfo := out_recs[i]
					file_rec_no += 1
					raw_lo := int(min(rinfo.lo - win_from, u64(len(buf)))) if rinfo.lo >= win_from else 0
					raw_hi := int(min(rinfo.hi - win_from, u64(len(buf)))) if rinfo.hi >= win_from else raw_lo
					raw := buf[raw_lo:max(raw_lo, raw_hi)]
					if rinfo.err != nil {
						bad_cnt += 1
						adj := adjust_window_err(rinfo.err, win_from)
						follow_report_bad(qw, osink, stderr_w, path, adj, buf[:], buf[:], 0, raw, sp, file_rec_no, win_pos, alloc)
						continue
					}
					rec_line := follow_record_line(win_pos, buf[:], raw_hi)
					if need_rebuild {
						if fe.tabular {
							clear(&dsv_comb)
							_, aerr1 := append(&dsv_comb, ..dsv_hdr[:])
							_, aerr2 := append(&dsv_comb, ..raw)
							if aerr1 != nil || aerr2 != nil {
								_ = out_stream_flush(osink)
								code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
								break main_loop
							}
							doc, dberr := engine.build(dsv_comb[:], sp, ro, alloc)
							if dberr != nil {
								bad_cnt += 1
								adj_err, in_row := adjust_dsv_hdr_err(dberr, u64(len(dsv_hdr)))
								if in_row {
									follow_report_bad(qw, osink, stderr_w, path, adj_err, raw, buf[:], u64(raw_lo), raw, sp, file_rec_no, win_pos, alloc)
								} else {
									follow_report_bad(qw, osink, stderr_w, path, adj_err, dsv_hdr[:], dsv_hdr[:], 0, raw, sp, file_rec_no, {}, alloc)
								}
								continue
							}
							if o.where_mode {
								origin_pos := follow_pos_advance(win_pos, buf[:raw_lo])
								hdr_lines := u64(count_newlines(dsv_hdr[:]))
								hdr_len := u64(len(dsv_hdr))
								orig_byte := rinfo.lo - hdr_len if rinfo.lo >= hdr_len else 0
								orig_line := origin_pos.line - hdr_lines if origin_pos.line >= hdr_lines else 0
								orig_col := origin_pos.col if hdr_len == 0 else 0
								set_doc_origin(&doc, {byte = orig_byte, line = orig_line, col = orig_col})
							}
							dv, ds := query.document_value(&worker.h, doc, owned = true)
							if ds != .Ok {
								tape.destroy_document(&doc)
								code = EXIT_RUNTIME
								break main_loop
							}
							row_val, has_row := take_first_row(&worker.h, dv)
							if !has_row {
								continue
							}
							rec_i := total_rec_idx
							total_rec_idx += 1
							meta := engine.Record_Meta{file_index = gen_idx, file_path = path, lo = rinfo.lo, hi = rinfo.hi, record_index = rec_i, raw_bytes = raw}
							wex.file_name, wex.hook_ctx.file_path, wex.hook_ctx.line_number = path, path, rec_line
							ee: engine.Exec_Error
							if sh.lang == .Jsonpath {
								ee = stury.session_eval_jp_value(worker, row_val, meta, emit)
								query.release(&worker.h, row_val)
							} else if sh.lang == .Sql {
								ee = stury.session_eval_sql_value(worker, row_val, true, meta, emit)
								query.release(&worker.h, row_val)
							} else {
								ee = stury.session_run_jq_value(worker, &worker.run, row_val, meta, emit, true)
								if ee == .Failed {
									report_jq_record_error(sh, worker, meta, true)
									ee = .None
								} else {
									stury.session_merge_outcome(&sh.session, worker, stury.order_key_of(meta), ee, true, rec_failed = false)
								}
							}
							if ee == .Halted {
								code = emit_halt_outcome(sh, worker, osink, stderr_w)
								break main_loop
							}
							if osink.failed {
								code = report_out_stream_error(osink, stderr_w)
								break main_loop
							}
							if ee == .Stopped {
								break main_loop
							}
							if ee != .None {
								_ = out_stream_flush(osink)
								code = handle_shared_result(o, sh, {err = ee}, path, raw, sp, stderr_w, alloc)
								break main_loop
							}
							continue
						}

						doc, berr2 := engine.build(raw, sp, ro, alloc)
						if berr2 != nil {
							bad_cnt += 1
							follow_report_bad(qw, osink, stderr_w, path, berr2, raw, buf[:], u64(raw_lo), raw, sp, file_rec_no, win_pos, alloc)
							continue
						}
						if o.where_mode && !fe.binary {
							origin_pos := follow_pos_advance(win_pos, buf[:raw_lo])
							set_doc_origin(&doc, {byte = rinfo.lo, line = origin_pos.line, col = origin_pos.col})
						}
						stop, scode := follow_eval_record_doc(o, sh, worker, osink, emit, &doc, raw, path, sp, rinfo, rec_line, gen_idx, &total_rec_idx, stderr_w, alloc)
						tape.destroy_document(&doc)
						if stop {
							code = scode
							break main_loop
						}
					} else {
						doc := docs[i]
						doc.partial = nil
						if stop, scode := follow_eval_record_doc(o, sh, worker, osink, emit, &doc, raw, path, sp, rinfo, rec_line, gen_idx, &total_rec_idx, stderr_w, alloc); stop {
							code = scode
							break main_loop
						}
					}
				}
				if n < len(out_recs) {
					break
				}
			}

			if recs.err != nil {
				_ = out_stream_flush(osink)
				adj := adjust_window_err(recs.err, win_from)
				_ = print_tape_error(stderr_w, path, adj, buf[:], sp, ignoring = false, place_src = buf[:], place_off = 0, line_offset = i64(win_pos.line), col_offset = i64(win_pos.col))
				code = EXIT_RUNTIME
				break main_loop
			}
			if !pieces.more || draining_stop {
				break main_loop
			}

			// Discard already-processed prefix bytes before `pieces.keep` while keeping line/col tracking exact.
			if pieces.keep > win_from {
				drop := int(min(pieces.keep - win_from, u64(len(buf))))
				if drop > 0 {
					win_pos = follow_pos_advance(win_pos, buf[:drop])
					rem := len(buf) - drop
					if rem > 0 {
						copy(buf[:rem], buf[drop:])
					}
					resize(&buf, rem)
					win_from += u64(drop)
				}
			}
		} else if draining_stop {
			break main_loop
		}

		status, fcode := follow_source_fill(&fs, &buf, worker, osink, stderr_w, alloc)
		if fcode != EXIT_OK {
			code = fcode
			break main_loop
		}
		switch status {
		case .Got_Bytes:
			if recs != nil {
				pieces.from = win_from
				pieces.last = false
				if werr := tape.records_window(recs, buf[:]); werr != nil {
					_ = out_stream_flush(osink)
					_ = print_tape_error(stderr_w, path, werr, buf[:], sp)
					code = EXIT_RUNTIME
					break main_loop
				}
			}
		case .Truncated, .Rotated:
			reset_stream(&recs, &pieces, &buf, &dsv_hdr, &win_from, &win_pos, &file_rec_no, &gen_idx, alloc)
		case .Stopped:
			if recs != nil && len(buf) > 0 {
				draining_stop = true
				pieces.from = win_from
				pieces.last = true
				if werr := tape.records_window(recs, buf[:]); werr != nil {
					break main_loop
				}
			} else {
				break main_loop
			}
		case .Out_Of_Memory:
			_ = out_stream_flush(osink)
			code = handle_shared_result(o, sh, {err = .No_Memory}, path, buf[:], sp, stderr_w, alloc)
			break main_loop
		case .Io_Error:
			_ = out_stream_flush(osink)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not read %s: %s\n", path, format_os_error(fs.err))
			}
			code = EXIT_USAGE
			break main_loop
		}
	}

	if bad_cnt > 0 && stderr_w.procedure != nil {
		_ = out_stream_flush(osink)
		fmt.wprintf(stderr_w, "stury: %d bad record%s skipped\n", bad_cnt, "" if bad_cnt == 1 else "s")
	}
	flush_ok := code == EXIT_OK && bad_cnt == 0 && (qw == nil || !qw.write_failed)
	code = flush_and_teardown(worker, osink, stderr_w, alloc, code, flush_ok)
	quarantine_close(qw, stderr_w)
	if qw != nil && qw.write_failed {
		return EXIT_USAGE
	}
	if code != EXIT_OK {
		return code
	}
	if bad_cnt > 0 {
		return EXIT_RUNTIME
	}
	return finalize_shared_status(o, sh, osink, stderr_w)
}
