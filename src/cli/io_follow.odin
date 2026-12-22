package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:lib/query"

// Live-tailing (`--follow`) implementation: option validation, cross-platform stop signal state,
// polling/truncation/rotation file source, and incremental record streaming across supported formats.

// Poll interval while idle at EOF or waiting on a FIFO/pipe (25 ms balances instant response with near-zero CPU).
@(private)
FOLLOW_POLL_MS :: i32(25)

// Process-wide atomic stop flag set only by the OS signal/console-ctrl handler (or tests via `follow_request_stop`).
@(private)
follow_stop_flag: i32

// Signals an active `--follow` loop to stop (primarily for tests).
@(optimization_mode = "favor_size")
follow_request_stop :: proc() {
	sync.atomic_store(&follow_stop_flag, 1)
}

// Clears the `--follow` stop flag.
@(optimization_mode = "favor_size")
follow_reset_stop :: proc() {
	sync.atomic_store(&follow_stop_flag, 0)
}

// True when a stop signal has been received for `--follow`.
@(private)
follow_is_stopped :: #force_inline proc() -> bool {
	return sync.atomic_load(&follow_stop_flag) != 0
}

@(private)
File_Identity :: struct {
	dev:   u64,
	ino:   u64,
	valid: bool,
}

@(private)
same_file_id :: #force_inline proc "contextless" (a, b: File_Identity) -> bool {
	return a.valid && b.valid && a.dev == b.dev && a.ino == b.ino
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
Follow_Source :: struct {
	path:          string,
	file:          ^os.File,
	is_regular:    bool,
	is_named_fifo: bool,
	file_offset:   i64,
	max_chunk:     int,
	id:            File_Identity,
	err:           os.Error,
}

@(private)
Follow_Run_Ctx :: struct {
	o:             ^Options,
	sh:            ^Shared_Query_State,
	worker:        ^Query_Worker,
	osink:         ^Out_Stream,
	emit:          engine.Emitter,
	qw:            ^Quarantine_Writer,
	dsv_comb:      [dynamic]u8,
	total_rec_idx: u64,
	bad_cnt:       u64,
	track_active:  bool,
	last_active:   string,
	stderr_w:      io.Writer,
	alloc:         runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
follow_format_supported :: proc "contextless" (fe: engine.Format_Entry) -> bool {
	return (.Concat_Promote in fe.caps && .Concat_Try_Single not_in fe.caps) || .Tabular_Header in fe.caps
}

// Returns true when `path` contains glob metacharacters (`*`, `?`, or `[`).
@(private, optimization_mode = "favor_size")
follow_is_glob_pattern :: proc "contextless" (path: string) -> bool {
	for b in transmute([]u8)path {
		if b == '*' || b == '?' || b == '[' {
			return true
		}
	}
	return false
}

// Validates `--follow` flag combinations, file/dir/glob targets, compression, and input format.
@(private, optimization_mode = "favor_size")
validate_follow_options :: proc(o: ^Options) -> string {
	a := o.allocator
	cannot_combine :: proc(what: string, a: runtime.Allocator) -> string {
		return fmt.aprintf("--follow answers each record of a file as it is appended: it cannot be combined with %s", what, allocator = a)
	}
	if o.command != .Run {
		return cannot_combine(CMD_NAMES[o.command], a)
	}
	other := "--each" if o.each else
		"--repl" if o.repl else
		"--slurp" if o.slurp else
		"--null-input" if o.null_input else
		"--stream" if o.stream else
		"--grow-header" if o.grow_header else
		"--files-from" if o.files_from != "" else ""
	if other != "" {
		return cannot_combine(other, a)
	}
	te, tok := engine.entry_of_spec(o.to_spec)
	if o.to_render != .None || (o.has_to && tok && .Columnar_Buffered_Write in te.caps) {
		return fmt.aprintf("--follow answers each record of a file as it is appended: it cannot be combined with --to %s", o.to_name, allocator = a)
	}
	if len(o.files) == 0 && !o.from_file && !o.sql && !o.sq && !o.jsonpath && !o.xpath && !o.css {
		if f, has_f := o.filter.?; has_f && f != "" && f != "." && f != ".." && f != "-" && !o.skip_fs && os.exists(f) {
			append(&o.files, f)
			o.filter = "."
		}
	}
	if len(o.files) == 0 {
		return strings.clone("--follow follows named files, directories, or globs, and none was given", a)
	}
	if !o.raw_input && o.has_from {
		if fe, _ := engine.entry_of_spec(o.from_spec); !follow_format_supported(fe) {
			return fmt.aprintf("--follow reads records: %s makes one text of a file", fe.name, allocator = a)
		}
	}
	for p in o.files {
		if p == "-" {
			return strings.clone("--follow follows named files, directories, or globs, not stdin", a)
		}
		if follow_is_glob_pattern(p) || (!o.skip_fs && os.is_dir(p)) {
			continue
		}
		if _, comp := engine.strip_compression_suffix(p); comp != .None {
			return strings.clone("--follow cannot follow a compressed file", a)
		}
		if !o.raw_input && !o.has_from {
			sp, _ := detect_file_spec(o, p)
			if fe, _ := engine.entry_of_spec(sp); !follow_format_supported(fe) {
				return fmt.aprintf("--follow reads records: %s makes one text of a file", fe.name, allocator = a)
			}
		}
	}
	return ""
}

@(private, optimization_mode = "favor_size")
follow_open_classified :: proc(path: string, alloc: runtime.Allocator) -> (fs: Follow_Source, is_dir: bool, err: os.Error) {
	f, ferr := open_input_path(path, alloc)
	if ferr != nil {
		return {}, false, ferr
	}
	is_reg := false
	if fi, serr := os.fstat(f, alloc); serr == nil {
		defer os.file_info_delete(fi, alloc)
		if fi.type == .Directory {
			os.close(f)
			return {}, true, nil
		}
		is_reg = fi.type == .Regular
	}
	id := fd_identity(f) if is_reg else {}
	is_fifo := !is_reg && follow_is_named_fifo(path, f)
	return {path = path, file = f, is_regular = is_reg, is_named_fifo = is_fifo, id = id}, false, nil
}

@(private, optimization_mode = "favor_size")
follow_source_close :: proc(fs: ^Follow_Source) {
	if fs != nil && fs.file != nil {
		os.close(fs.file)
		fs.file = nil
	}
}

@(private, optimization_mode = "favor_size")
follow_flush_outputs :: proc(worker: ^Query_Worker, osink: ^Out_Stream, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if osink.failed {
		return report_out_stream_error(osink, stderr_w)
	}
	if code := flush_pipe_tab(worker, osink, stderr_w, alloc); code != EXIT_OK {
		return code
	}
	if osink.cursor > 0 && !out_stream_flush(osink) {
		return report_out_stream_error(osink, stderr_w)
	}
	return EXIT_OK
}

@(private, optimization_mode = "favor_size")
follow_try_read_chunk :: proc(fs: ^Follow_Source, buf: ^[dynamic]u8, chunk: []u8, osink: ^Out_Stream) -> (got: bool, eof: bool, status: Follow_Fill_Status) {
	for {
		n, err := os.read(fs.file, chunk)
		if n > 0 {
			fs.file_offset += i64(n)
			if _, aerr := append(buf, ..chunk[:n]); aerr != nil {
				fs.err = aerr
				return false, false, .Out_Of_Memory
			}
			out_stream_note_input(osink, u64(n))
			return true, false, .Got_Bytes
		}
		if err == nil || err == io.Error.EOF || err == os.General_Error.Broken_Pipe {
			return false, true, .Got_Bytes
		}
		if follow_is_stopped() {
			return false, false, .Stopped
		}
		if os_is_eintr(err) {
			continue
		}
		fs.err = err
		return false, false, .Io_Error
	}
}

@(private, optimization_mode = "favor_size")
follow_source_fill :: proc(
	fs: ^Follow_Source,
	buf: ^[dynamic]u8,
	chunk: []u8,
	worker: ^Query_Worker,
	osink: ^Out_Stream,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (Follow_Fill_Status, int) {
	read_buf := chunk[:fs.max_chunk] if (fs.max_chunk > 0 && fs.max_chunk < len(chunk)) else chunk[:]
	if fs.is_regular {
		got, eof, st := follow_try_read_chunk(fs, buf, read_buf, osink)
		if got { return .Got_Bytes, EXIT_OK }
		if !eof { return st, EXIT_OK }

		if fcode := follow_flush_outputs(worker, osink, stderr_w, alloc); fcode != EXIT_OK {
			return .Stopped, fcode
		}
		for {
			if follow_is_stopped() {
				return .Stopped, EXIT_OK
			}
			if follow_check_truncated(fs, osink, stderr_w) {
				return .Truncated, EXIT_OK
			}
			if fs.id.valid {
				cur_id := path_identity(fs.path, alloc)
				if cur_id.valid && !same_file_id(cur_id, fs.id) {
					// Drain any final bytes written to the old inode before switching.
					dgot, deof, dst := follow_try_read_chunk(fs, buf, read_buf, osink)
					if dgot { return .Got_Bytes, EXIT_OK }
					if !deof { return dst, EXIT_OK }
					if nfs, is_dir, nerr := follow_open_classified(fs.path, alloc); nerr == nil && !is_dir {
						nfs.max_chunk = fs.max_chunk
						os.close(fs.file)
						fs^ = nfs
						return .Rotated, EXIT_OK
					}
				}
			}
			follow_sleep_poll(FOLLOW_POLL_MS)
			if follow_is_stopped() {
				return .Stopped, EXIT_OK
			}
			got, eof, st = follow_try_read_chunk(fs, buf, read_buf, osink)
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
		got, eof, st := follow_try_read_chunk(fs, buf, read_buf, osink)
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

@(private, optimization_mode = "favor_size")
follow_eval_outcome :: proc(rc: ^Follow_Run_Ctx, ee: engine.Exec_Error, disp: string, raw: []u8, sp: engine.Spec) -> (stop: bool, code: int) {
	if ee == .Halted {
		return true, emit_halt_outcome(rc.sh, rc.worker, rc.osink, rc.stderr_w)
	}
	if rc.osink.failed {
		return true, report_out_stream_error(rc.osink, rc.stderr_w)
	}
	if ee == .Stopped {
		return true, EXIT_OK
	}
	if ee != .None {
		_ = out_stream_flush(rc.osink)
		return true, handle_shared_result(rc.o, rc.sh, {err = ee}, disp, raw, sp, rc.stderr_w, rc.alloc)
	}
	return false, EXIT_OK
}

// Allocates the next follow record index, builds `Record_Meta`, and sets per-record worker hook metadata.
@(private, optimization_mode = "favor_size")
follow_begin_record :: proc(
	rc: ^Follow_Run_Ctx, disp: string, raw: []u8, lo, hi: u64, line_no: i64, gen_idx: int,
) -> (meta: engine.Record_Meta, ex: ^Cli_Worker_Extra) {
	rec_i := rc.total_rec_idx
	rc.total_rec_idx += 1
	meta = engine.Record_Meta{file_index = gen_idx, file_path = disp, lo = lo, hi = hi, record_index = rec_i, raw_bytes = raw}
	ex = cw_extra(rc.worker)
	ex.file_name, ex.hook_ctx.file_path, ex.hook_ctx.line_number = disp, disp, line_no
	return meta, ex
}

// Evaluates a single owned `val` across JQ, JSONPath, or SQL under `--follow` and handles outcomes.
@(private, optimization_mode = "favor_size")
follow_eval_value :: proc(
	rc: ^Follow_Run_Ctx,
	val: query.Value,
	disp: string,
	raw: []u8,
	sp: engine.Spec,
	lo, hi: u64,
	line_no: i64,
	gen_idx: int,
) -> (stop: bool, code: int) {
	meta, ex := follow_begin_record(rc, disp, raw, lo, hi, line_no, gen_idx)
	ex.rec_index, ex.rec_is_framed = meta.record_index, true
	if needs_provenance(rc.o) {
		ex.rec_place, _ = query.value_place(val)
		if ex.rec_place.ok && !ex.first_rec_place.ok { ex.first_rec_place = ex.rec_place }
	}
	ee, jq_failed := eval_session_value_owned(rc.sh, rc.worker, val, true, meta, rc.emit)
	if jq_failed { return false, EXIT_OK }
	return follow_eval_outcome(rc, ee, disp, raw, sp)
}
