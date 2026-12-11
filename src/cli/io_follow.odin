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
@(private)
FOLLOW_POLL_MS :: i32(25)

// Process-wide atomic stop flag set only by the OS signal/console-ctrl handler (or tests via `follow_request_stop`).
@(private)
follow_stop_flag: i32

// Signals an active `--follow` loop to stop (primarily for tests).
follow_request_stop :: proc() {
	sync.atomic_store(&follow_stop_flag, 1)
}

// Clears the `--follow` stop flag.
follow_reset_stop :: proc() {
	sync.atomic_store(&follow_stop_flag, 0)
}

// True when a stop signal has been received for `--follow`.
follow_is_stopped :: #force_inline proc() -> bool {
	return sync.atomic_load(&follow_stop_flag) != 0
}

@(private)
Follow_File_Id :: struct {
	dev:   u64,
	ino:   u64,
	valid: bool,
}

@(private)
Follow_Fill_Status :: enum u8 {
	Got_Bytes,
	Truncated,
	Rotated,
	Stopped,
	Io_Error,
	Out_Of_Memory,
}

@(private)
Follow_Pos :: struct {
	line: u64, // 0-based count of '\n'
	col:  u64, // 0-based UTF-8 codepoint count since last '\n'
}

@(private)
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

@(private)
follow_format_supported :: proc "contextless" (fe: engine.Format_Entry) -> bool {
	return .Concat_Promote in fe.caps || .Tabular_Header in fe.caps
}

// Returns true when `path` contains glob metacharacters (`*`, `?`, or `[`).
@(private)
follow_is_glob_pattern :: proc "contextless" (path: string) -> bool {
	for b in transmute([]u8)path {
		if b == '*' || b == '?' || b == '[' {
			return true
		}
	}
	return false
}

// Validates `--follow` flag combinations, file/dir/glob targets, compression, and input format.
@(private)
validate_follow_options :: proc(o: ^Options) -> string {
	a := o.allocator
	if o.command != .Run {
		cmd_name: string
		#partial switch o.command {
		case .Check:       cmd_name = "check"
		case .Fmt:         cmd_name = "fmt"
		case .Edit:        cmd_name = "edit"
		case .Diff:        cmd_name = "diff"
		case .Schema:      cmd_name = "schema"
		case .Completions: cmd_name = "completions"
		case .Config:      cmd_name = "config"
		case .Serve:       cmd_name = "serve"
		}
		return fmt.aprintf("--follow answers each record of a file as it is appended: it cannot be combined with %s", cmd_name, allocator = a)
	}
	other := "--each" if o.each else
		"--repl" if o.repl else
		"--slurp" if o.slurp else
		"--null-input" if o.null_input else
		"--stream-errors" if o.stream_errors else
		"--stream" if o.stream else
		"--grow-header" if o.grow_header else
		"--files-from" if o.files_from != "" else ""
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
	if len(o.files) == 0 {
		return strings.clone("--follow follows named files, directories, or globs, and none was given", a)
	}
	if !o.raw_input && o.has_from {
		fe, _ := engine.entry_of_spec(o.from_spec)
		if !follow_format_supported(fe) {
			return fmt.aprintf("--follow reads records: %s makes one text of a file", fe.name, allocator = a)
		}
	}
	for p in o.files {
		if p == "-" {
			return strings.clone("--follow follows named files, directories, or globs, not stdin", a)
		}
		if follow_is_glob_pattern(p) || os.is_dir(p) {
			continue
		}
		if _, comp := engine.strip_compression_suffix(p); comp != .None {
			return strings.clone("--follow cannot follow a compressed file", a)
		}
		if !o.raw_input && !o.has_from {
			sp, _ := detect_file_spec(o, p)
			fe, _ := engine.entry_of_spec(sp)
			if !follow_format_supported(fe) {
				return fmt.aprintf("--follow reads records: %s makes one text of a file", fe.name, allocator = a)
			}
		}
	}
	return ""
}

@(private)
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

@(private)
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

@(private)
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

@(private)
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

@(private)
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

@(private)
follow_source_close :: proc(fs: ^Follow_Source) {
	if fs != nil && fs.file != nil {
		os.close(fs.file)
		fs.file = nil
	}
}

@(private)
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

@(private)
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

@(private)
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
		// Non-FIFO stream (anonymous pipe, socket) reached permanent EOF: stop instead of spinning.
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

@(private)
follow_eval_outcome :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	ee: engine.Exec_Error,
	disp: string,
	raw: []u8,
	sp: engine.Spec,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (stop: bool, code: int) {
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

// Evaluates a single owned `val` across JQ, JSONPath, or SQL under `--follow` and handles outcomes.
@(private)
follow_eval_value :: proc(
	o: ^Options,
	sh: ^Shared_Query_State,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	emit: engine.Emitter,
	val: query.Value,
	disp: string,
	raw: []u8,
	sp: engine.Spec,
	lo, hi: u64,
	line_no: i64,
	gen_idx: int,
	total_rec_idx: ^u64,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (stop: bool, code: int) {
	rec_i := total_rec_idx^
	total_rec_idx^ += 1
	meta := engine.Record_Meta{file_index = gen_idx, file_path = disp, lo = lo, hi = hi, record_index = rec_i, raw_bytes = raw}
	ex := cw_extra(worker)
	ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, line_no
	ex.rec_index, ex.rec_is_framed = rec_i, true
	if needs_provenance(o) {
		ex.rec_place, _ = query.value_place(&worker.h, val)
		if ex.rec_place.ok && !ex.first_rec_place.ok { ex.first_rec_place = ex.rec_place }
	}
	ee: engine.Exec_Error
	if sh.lang == .Jsonpath {
		ee = stury.session_eval_jp_value(worker, val, meta, emit)
		query.release(&worker.h, val)
	} else if sh.lang == .Sql {
		ee = stury.session_eval_sql_value(worker, val, true, meta, emit)
		query.release(&worker.h, val)
	} else {
		ee = stury.session_run_jq_value(worker, &worker.run, val, meta, emit, true)
		if ee == .Failed {
			report_jq_record_error(sh, worker, meta, true)
			return false, EXIT_OK
		}
		stury.session_merge_outcome(&sh.session, worker, stury.order_key_of(meta), ee, true, rec_failed = false)
	}
	return follow_eval_outcome(o, sh, worker, osink, ee, disp, raw, sp, stderr_w, alloc)
}

@(private)
follow_eval_raw_line :: proc(
	o: ^Options,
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
	return follow_eval_value(o, sh, worker, osink, emit, sv, disp, line_bytes, engine.spec_of_id(.Json), 0, 0, line_no, gen_idx, total_rec_idx, stderr_w, alloc)
}

@(private)
run_follow_raw :: proc(
	o: ^Options,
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
		dec := engine.decide(plan, engine.spec_of_id(.Json), .Lines, {raw_input = true, dups = o.dups, where_mode = needs_provenance(o)})
		if o.explain { explain_decision(stderr_w, plan, &dec, alloc) }
		if pcode := plan_pin_apply(pin, &dec, stderr_w, alloc); pcode != EXIT_OK { return pcode }
	}
	if sh.lang == .Sql && worker.sql_run.stream_limit && sh.sql_prog != nil && sh.sql_prog.stmt != nil && sh.sql_prog.stmt.has_limit && sh.sql_prog.stmt.limit == 0 {
		worker.sql_run.limit_reached = true
		return finalize_shared_status(o, sh, osink, stderr_w)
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
			if stop, scode := follow_eval_raw_line(o, sh, worker, osink, emit, disp, buf[off:line_end], line_no, gen_idx, &total_rec_idx, stderr_w, alloc); stop {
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
				if stop, scode := follow_eval_raw_line(o, sh, worker, osink, emit, disp, buf[off:], line_no, gen_idx, &total_rec_idx, stderr_w, alloc); stop {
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
