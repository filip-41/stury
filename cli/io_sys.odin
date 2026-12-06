package cli

import "base:runtime"
import "core:bytes"
import "core:c/libc"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "stury:engine"
import "stury:jq"
import "stury:lib/core/tape"

EXIT_OK :: 0
EXIT_FALSY :: 1
EXIT_USAGE :: 2
EXIT_COMPILE :: 3
EXIT_NO_OUTPUT :: 4
EXIT_RUNTIME :: 5

// Buffered streaming sink writing in fixed 64 KiB (`engine.WRITE_SINK_BYTES`) chunks with `--unbuffered`,
// `--each` line prefixing (with optional color), and write/flush error tracking.
Out_Stream :: struct {
	w:             io.Writer,
	buf:           [engine.WRITE_SINK_BYTES]u8,
	cursor:        int,
	total_written: u64,
	last_byte:     u8,
	no_io_flush:   bool,
	is_stdout:     bool,
	unbuffered:    bool,
	failed:        bool,
	reported:      bool,
	io_err:        io.Error,
	os_err:        os.Error,
	wrote_flag:    ^bool,
	file_label:    string,
	color_label:   bool,
	open_line:     bool,
}

out_stream_init :: proc(s: ^Out_Stream, w: io.Writer, unbuffered := false, color_label := false, wrote_flag: ^bool = nil) {
	s^ = {
		w           = w,
		no_io_flush = (w.data == rawptr(os.stdout) || w.data == rawptr(os.stderr)),
		is_stdout   = (w.data == rawptr(os.stdout)),
		unbuffered  = unbuffered,
		wrote_flag  = wrote_flag,
		color_label = color_label,
	}
}

@(private = "file")
out_stream_write_target :: proc(s: ^Out_Stream, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	if s.is_stdout {
		if handled, oerr := write_stdout_direct(data); handled {
			if oerr != nil {
				s.failed, s.os_err, s.io_err = true, oerr, .Unknown
				return false
			}
			if s.wrote_flag != nil {
				s.wrote_flag^ = true
			}
			return true
		}
	}
	left := data
	for len(left) > 0 {
		wrote, err := io.write(s.w, left)
		if err == .None && wrote <= 0 {
			err = .Short_Write
		}
		if err != .None {
			s.failed, s.io_err = true, err
			return false
		}
		if s.wrote_flag != nil {
			s.wrote_flag^ = true
		}
		left = left[wrote:]
	}
	return true
}

out_stream_flush :: proc(s: ^Out_Stream) -> bool {
	if s.failed {
		return false
	}
	left := s.buf[:s.cursor]
	s.cursor = 0
	if !out_stream_write_target(s, left) {
		return false
	}
	if !s.no_io_flush {
		if f, ok := io.to_flusher(s.w); ok {
			if ferr := io.flush(f); ferr != .None {
				s.failed, s.io_err = true, ferr
				return false
			}
		}
	}
	return true
}

out_stream_write_raw :: proc(s: ^Out_Stream, p: []u8) -> bool {
	if s.failed {
		return false
	}
	for rem := p; len(rem) > 0; {
		space := len(s.buf) - s.cursor
		if space == 0 {
			if !out_stream_flush(s) {
				return false
			}
			space = len(s.buf)
		}
		if s.cursor == 0 && len(rem) >= len(s.buf) {
			if !out_stream_write_target(s, rem) {
				return false
			}
			s.total_written += u64(len(rem))
			s.last_byte = rem[len(rem) - 1]
			return true
		}
		take := min(space, len(rem))
		copy(s.buf[s.cursor:], rem[:take])
		s.cursor += take
		if take > 0 {
			s.total_written += u64(take)
			s.last_byte = rem[take - 1]
		}
		rem = rem[take:]
	}
	return true
}

@(private = "file")
out_stream_write_label :: proc(s: ^Out_Stream) -> bool {
	if s.color_label {
		return out_stream_write_raw(s, transmute([]u8)string("\e[35m")) &&
			out_stream_write_raw(s, transmute([]u8)s.file_label) &&
			out_stream_write_raw(s, transmute([]u8)string("\e[0m:"))
	}
	return out_stream_write_raw(s, transmute([]u8)s.file_label) &&
		out_stream_write_raw(s, transmute([]u8)string(":"))
}

out_stream_write :: proc(s: ^Out_Stream, b: []u8) -> bool {
	if s.failed {
		return false
	}
	if s.file_label == "" {
		return out_stream_write_raw(s, b)
	}
	from := 0
	for ch, i in b {
		if !s.open_line {
			if (i > from && !out_stream_write_raw(s, b[from:i])) || !out_stream_write_label(s) {
				return false
			}
			from = i
			s.open_line = true
		}
		s.open_line = ch != '\n'
	}
	return len(b) <= from || out_stream_write_raw(s, b[from:])
}

out_sink_emit :: proc(d: rawptr, b: []u8) -> bool {
	s := (^Out_Stream)(d)
	return out_stream_bytes(s, b)
}

out_stream_writer :: proc(s: ^Out_Stream) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		st := (^Out_Stream)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write, .Flush})
		case .Write:
			if !out_stream_write(st, p) {
				return 0, st.io_err if st.io_err != .None else io.Error.Unexpected_EOF
			}
			return i64(len(p)), .None
		case .Flush:
			if !out_stream_flush(st) {
				return 0, st.io_err if st.io_err != .None else io.Error.Unexpected_EOF
			}
			return 0, .None
		}
		return 0, .Empty
	}
	return io.Writer{procedure = stream_proc, data = s}
}

out_stream_bytes :: proc(s: ^Out_Stream, data: []u8) -> bool {
	return out_stream_write(s, data) && (!s.unbuffered || out_stream_flush(s))
}

out_stream_bytes_nl :: proc(s: ^Out_Stream, data: []u8) -> bool {
	if !out_stream_write(s, data) {
		return false
	}
	if len(data) == 0 || data[len(data) - 1] != '\n' {
		nl := [1]u8{'\n'}
		if !out_stream_write(s, nl[:]) {
			return false
		}
	}
	return !s.unbuffered || out_stream_flush(s)
}

report_stdout_error :: proc(stderr_w: io.Writer, err: io.Error) -> int {
	if stderr_w.procedure != nil {
		if err != .None {
			fmt.wprintf(stderr_w, "stury: error: writing output failed: %v\n", err)
		} else {
			fmt.wprintln(stderr_w, "stury: error: writing output failed")
		}
	}
	return EXIT_USAGE
}

report_out_stream_error :: proc(osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink != nil && !osink.reported {
		osink.reported = true
		if osink.os_err != nil {
			return report_stdout_os_error(stderr_w, osink.os_err)
		}
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_USAGE
}

report_stdout_os_error :: proc(stderr_w: io.Writer, err: os.Error) -> int {
	if stderr_w.procedure != nil {
		if err != nil {
			fmt.wprintf(stderr_w, "stury: error: writing output failed: %s\n", format_os_error(err))
		} else {
			fmt.wprintln(stderr_w, "stury: error: writing output failed")
		}
	}
	return EXIT_USAGE
}

@(private)
detect_path_format :: proc "contextless" (path: string) -> (sp: engine.Spec, fr: engine.Framing, ok: bool) {
	if e, ffr, found := engine.format_of_path(path); found {
		return e.spec, ffr, true
	}
	return nil, .Single, false
}

// Promotes single-document framing to `.Concatenated` for streamable non-tabular formats
// (strict JSON, YAML, CBOR, MessagePack).
@(private)
promote_single_framing :: proc "contextless" (e: engine.Format_Entry, fr: engine.Framing) -> engine.Framing {
	if fr != .Single || e.tabular {
		return fr
	}
	if .Concat_Promote in e.caps {
		return .Concatenated
	}
	return fr
}

// Promotes `.Yaml` to `.Yaml_Merge` when `--merge-keys` or `--yaml-schema 1.1` is active.
promote_yaml_spec :: #force_inline proc "contextless" (o: ^Options, sp: engine.Spec) -> engine.Spec {
	if (o.merge_keys || (o.yaml_schema_set && o.yaml_schema == .Yaml_1_1)) && sp == engine.spec_of_id(.Yaml) {
		return engine.spec_of_id(.Yaml_Merge)
	}
	return sp
}

// Resolves input `(spec, framing)` without sniffing invalid JSON as CSV/JSON5.
detect_file_spec :: proc(o: ^Options, path: string, alloc := context.allocator) -> (engine.Spec, engine.Framing) {
	sp, fr := engine.spec_of_id(.Json), engine.Framing.Single
	if o.has_from {
		sp = o.from_spec
		fr = .Seq if (o.seq && o.from_framing == .Single) else o.from_framing
	} else if o.seq {
		fr = .Seq
	} else if path != "-" && path != "" {
		matched_rule := false
		if o.project_config != nil && o.project_config.loaded {
			if rsp, rfr, rok := config_rule_format_for_path(o.project_config, path, alloc); rok {
				sp, fr = rsp, rfr
				matched_rule = true
			}
		}
		if !matched_rule {
			if dsp, ffr, ok := detect_path_format(path); ok {
				sp, fr = dsp, ffr
			}
		}
	}
	sp = promote_yaml_spec(o, sp)
	if o.sheet_in.all_sheets {
		if se, sok := engine.entry_of_spec(sp); sok && se.family == .Sheet {
			fr = .Single
		}
	}
	return sp, fr
}

// Attaches format-specific read options strictly to matching format families.
read_opts_of :: proc(o: ^Options, sp: engine.Spec, runner: ^tape.Runner) -> tape.Options {
	ro := tape.Options{budget = o.budget, dups = o.dups, runner = runner}
	e, ok := engine.entry_of_spec(sp)
	if !ok {
		return ro
	}
	#partial switch e.family {
	case .Dsv:
		if o.dsv_in_set || o.infer { ro.format = o.dsv_in }
		ro.tolerate = o.dsv_tolerate
	case .Xml:
		xo := tape.Xml_Options{infer = o.infer, arrays = .Always if o.xml_arrays == .Always else .Auto}
		if xo.infer || xo.arrays != .Auto { ro.format = xo }
		ro.tolerate = o.xml_tolerate
	case .Html:
		if o.infer { ro.format = tape.Xml_Options{infer = true} }
	case .Yaml:
		if o.yaml_schema_set { ro.format = tape.Yaml_Options{dialect = o.yaml_schema} }
	case .Sheet:
		so := o.sheet_in
		so.no_header = o.dsv_in.no_header
		if so.sheet != "" || so.no_header || so.all_sheets { ro.format = so }
	}
	return ro
}

print_located_error :: proc(stderr_w: io.Writer, prefix, file: string, src: []u8, off: u64, msg: string, binary := false, line_offset: i64 = 0, col_offset: i64 = 0) {
	if stderr_w.procedure == nil {
		return
	}
	pl := tape.offset_place(src, nil, min(off, u64(len(src))))
	line := i64(pl.line) + line_offset
	col := i64(pl.col) + (col_offset if pl.line == 1 else 0)
	if !binary && len(src) > 0 {
		snip_buf: [1024]u8
		if snip, has_snip := tape.error_snippet(snip_buf[:], src, min(off, u64(len(src)))); has_snip {
			fmt.wprintf(stderr_w, "%s: %s:%d:%d: %s\n%s", prefix, file, line, col, msg, snip)
			return
		}
	}
	fmt.wprintf(stderr_w, "%s: %s:%d:%d: %s\n", prefix, file, line, col, msg)
}

tape_error_parts :: proc(src: []u8, err: tape.Error, sp: engine.Spec, err_buf: ^[512]u8, note_buf: ^[1024]u8) -> (at: u64, msg, note: string, has_place: bool) {
	e, _ := engine.entry_of_spec(sp)
	at = tape.NO_BYTE
	if f, is_f := err.(tape.Fault); is_f {
		at, has_place = f.at, f.at != tape.NO_BYTE
		msg = fault_sentence(err_buf[:], f, src, e.format)
	} else if ex, is_ex := err.(tape.Exceeded); is_ex {
		at, has_place = ex.at, ex.at != tape.NO_BYTE
		msg = tape.error_message(err_buf[:], tape.Exceeded{at = tape.NO_BYTE, kind = ex.kind}, nil, nil)
	} else if bo, is_bo := err.(tape.Bad_Option); is_bo {
		msg = fmt.bprintf(err_buf[:], "invalid option: %s", bo.option)
		return
	} else if _, is_oom := err.(runtime.Allocator_Error); is_oom {
		msg = "Out of memory"
		return
	} else {
		msg = "parse error"
		return
	}
	if has_place && !e.binary && len(src) > 0 {
		if snip, ok := tape.error_snippet(note_buf[:], src, at); ok {
			note = snip
		}
	}
	return
}

@(private = "file")
fault_sentence :: proc(buf: []u8, f: tape.Fault, src: []u8, fmt_ptr: ^tape.Format) -> string {
	full := tape.error_message(buf, f, src, fmt_ptr)
	if f.at == tape.NO_BYTE || full == "" {
		return full if full != "" else "parse error"
	}
	if colon1 := strings.index_byte(full, ':'); colon1 >= 0 {
		rest := full[colon1 + 1:]
		if colon2 := strings.index_byte(rest, ':'); colon2 >= 0 {
			if trimmed := strings.trim_left_space(rest[colon2 + 1:]); trimmed != "" {
				return trimmed
			}
		}
	}
	return full
}

@(private = "file")
tape_error_hint :: proc "contextless" (err: tape.Error, src: []u8, sp: engine.Spec) -> string {
	f, is_f := err.(tape.Fault)
	if !is_f {
		return ""
	}
	e, ok := engine.entry_of_spec(sp)
	if f.kind == .Duplicate_Key {
		if ok && (e.id == .Cbor_Deterministic || e.id == .Cbor_Length_First) {
			return ""
		}
		return "hint: pass --dups last or --dups first to allow duplicate keys"
	}
	if !ok {
		return ""
	}
	r := tape.fault_rule(f)
	if e.id == .Json {
		if r.code == "trailing_comma" {
			return "hint: pass --from jsonc or --from json5 for comments and trailing commas"
		}
		if f.at != tape.NO_BYTE && f.at + 1 < u64(len(src)) && src[f.at] == '/' && (src[f.at + 1] == '/' || src[f.at + 1] == '*') {
			return "hint: pass --from jsonc or --from json5 for comments and trailing commas"
		}
	} else if e.family == .Dsv {
		if f.kind == .Bad_Width {
			return "hint: pass --ragged to allow rows with varying column counts"
		}
		if r.code == "bare_quote" {
			return "hint: pass --lazy-quotes to allow bare quotes inside unquoted fields"
		}
	} else if e.family == .Xml {
		if r.code == "unread_entity" {
			return "hint: pass --unread-entities to keep references to unread entities as text"
		}
	}
	return ""
}

print_tape_error :: proc(
	stderr_w: io.Writer,
	file: string,
	err: tape.Error,
	src: []u8,
	sp: engine.Spec,
	ignoring := false,
	place_src: []u8 = nil,
	place_off: u64 = 0,
	line_offset: i64 = 0,
	col_offset: i64 = 0,
) -> int {
	if stderr_w.procedure == nil {
		return EXIT_RUNTIME
	}
	err_buf: [512]u8
	e, _ := engine.entry_of_spec(sp)
	prefix := "stury: ignoring parse error" if ignoring else "stury: parse error"
	psrc := place_src if len(place_src) > 0 else src
	msg_src := src if len(src) > 0 else psrc
	hint := tape_error_hint(err, msg_src, sp) if !ignoring else ""
	at, sent := tape.NO_BYTE, ""
	if f, is_f := err.(tape.Fault); is_f && f.at != tape.NO_BYTE {
		at, sent = f.at, fault_sentence(err_buf[:], f, msg_src, e.format)
	} else if ex, is_ex := err.(tape.Exceeded); is_ex && ex.at != tape.NO_BYTE {
		at, sent = ex.at, tape.error_message(err_buf[:], tape.Exceeded{at = tape.NO_BYTE, kind = ex.kind}, nil, nil)
	}
	if at != tape.NO_BYTE && !e.binary && len(psrc) > 0 {
		print_located_error(stderr_w, prefix, file, psrc, place_off + at, sent, line_offset = line_offset, col_offset = col_offset)
		if hint != "" {
			fmt.wprintf(stderr_w, "stury: %s\n", hint)
		}
		return EXIT_RUNTIME
	}
	msg := tape.error_message(err_buf[:], err, msg_src, e.format)
	fmt.wprintf(stderr_w, "%s (%s): %s\n", prefix, file, msg if msg != "" else "parse error")
	if hint != "" {
		fmt.wprintf(stderr_w, "stury: %s\n", hint)
	}
	return EXIT_RUNTIME
}

// Atomic temp-file write + sync + close + rename. When `preserve_mode` is true, `path` must already exist as a regular file.
@(private = "file")
atomic_write_impl :: proc(path: string, data: []u8, preserve_mode: bool, tmp_prefix: string, alloc: runtime.Allocator) -> os.Error {
	fmode: os.Permissions
	if info, lerr := os.lstat(path, alloc); lerr == nil {
		ftype := info.type
		fmode = info.mode
		os.file_info_delete(info, alloc)
		if ftype != .Regular {
			return os.General_Error.Invalid_File
		}
	} else if preserve_mode || (lerr != os.General_Error.Not_Exist && lerr != .Not_Exist) {
		return lerr
	}

	dir := os.dir(path)
	if dir == "" { dir = "." }
	f: ^os.File
	tmp: string
	err: os.Error
	digits: [24]u8
	perm := os.Permissions{.Read_User, .Write_User} if preserve_mode else os.Permissions{.Read_User, .Write_User, .Read_Group, .Read_Other}
	for _ in 0 ..< 64 {
		rv: u64
		runtime.rand_bytes((^[8]u8)(&rv)[:])
		tmp = strings.concatenate({dir, "/", tmp_prefix, strconv.write_uint(digits[:], rv, 10), ".tmp"}, alloc)
		f, err = os.open(tmp, {.Read, .Write, .Create, .Excl}, perm)
		if err != os.General_Error.Exist && err != .Exist {
			break
		}
		delete(tmp, alloc)
		tmp = ""
	}
	if err != nil || f == nil {
		if tmp != "" { delete(tmp, alloc) }
		return err
	}
	defer delete(tmp, alloc)
	if n, werr := os.write(f, data); werr != nil {
		err = werr
	} else if n < len(data) {
		err = io.Error.Short_Write
	}
	if err == nil && preserve_mode {
		if cerr := os.fchmod(f, fmode); cerr != nil { err = cerr }
	}
	if err == nil {
		if syerr := os.sync(f); syerr != nil && syerr != io.Error.Unsupported { err = syerr }
	}
	if close_err := os.close(f); err == nil && close_err != nil { err = close_err }
	if err == nil { err = os.rename(tmp, path) }
	if err == nil { sync_parent_dir(dir, alloc) }
	if err != nil { _ = os.remove(tmp) }
	return err
}

atomic_write_file :: proc(path: string, data: []u8, alloc: runtime.Allocator) -> os.Error {
	return atomic_write_impl(path, data, true, ".stury-", alloc)
}

@(private)
write_atomic_artifact :: proc(path: string, data: []u8, tmp_prefix, label: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if err := atomic_write_impl(path, data, false, tmp_prefix, alloc); err != nil {
		if stderr_w.procedure != nil {
			if err == os.General_Error.Invalid_File {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s %s: not a regular file\n", label, path)
			} else {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s %s: %s\n", label, path, os.error_string(err))
			}
		}
		return false
	}
	return true
}

write_plan_pin_file :: proc(path: string, data: []u8, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if path == "/dev/stdout" || path == "/dev/stderr" {
		target := os.stdout if path == "/dev/stdout" else os.stderr
		n, werr := os.write(target, data)
		if werr != nil || n < len(data) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write plan file %s: %s\n", path, os.error_string(werr) if werr != nil else "short write")
			}
			return false
		}
		return true
	}
	return write_atomic_artifact(path, data, ".stury-plan-", "plan file", stderr_w, alloc)
}

@(private)
write_baseline_file :: proc(path: string, data: []u8, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	return write_atomic_artifact(path, data, ".stury-baseline-", "baseline file", stderr_w, alloc)
}

Plan_Pin_State :: struct {
	has_expected: bool,
	expected:     engine.Plan_Pin,
	out_path:     string,
	written:      bool,
	alloc:        runtime.Allocator,
}

plan_pin_init :: proc(ps: ^Plan_Pin_State, o: ^Options, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	ps^ = {out_path = o.plan_out, alloc = alloc}
	if o.plan_file == "" {
		return true
	}
	raw, rok := read_path_or_stdin(o.plan_file, false, stderr_w, alloc)
	if !rok { return false }
	defer delete(raw, alloc)
	pin, pok := engine.parse_plan_pin_json(string(raw), alloc)
	if !pok {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: error: invalid plan file %s\n", o.plan_file)
		}
		return false
	}
	ps.expected, ps.has_expected = pin, true
	return true
}

plan_pin_destroy :: proc(ps: ^Plan_Pin_State) {
	if ps == nil { return }
	if ps.has_expected { engine.destroy_plan_pin(&ps.expected, ps.alloc) }
	ps^ = {}
}

plan_pin_apply :: proc(ps: ^Plan_Pin_State, dec: ^engine.Decision, stderr_w: io.Writer, alloc: runtime.Allocator) -> int {
	if ps == nil || dec == nil { return EXIT_OK }
	if ps.has_expected {
		diff_sb := strings.builder_make(alloc)
		defer strings.builder_destroy(&diff_sb)
		if !engine.compare_plan_pin(ps.expected, engine.plan_pin_of(dec), &diff_sb) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: plan mismatch: %s\n", strings.to_string(diff_sb))
			}
			return EXIT_FALSY
		}
	}
	if ps.out_path != "" && !ps.written {
		pin_json := engine.explain_pin_json(dec, alloc)
		defer delete(pin_json, alloc)
		if !write_plan_pin_file(ps.out_path, transmute([]u8)pin_json, stderr_w, alloc) {
			return EXIT_USAGE
		}
		ps.written = true
	}
	return EXIT_OK
}

preflight_in_place :: proc(o: ^Options, check_same_to: bool, stderr_w: io.Writer, alloc: runtime.Allocator) -> bool {
	if !o.in_place { return true }
	for p in o.files {
		if walk_is_unlisted(o, p) { continue }
		info, lerr := os.lstat(p, alloc)
		if lerr != nil {
			fmt.wprintf(stderr_w, "stury: error: Could not stat %s: %s\n", p, os.error_string(lerr))
			return false
		}
		t := info.type
		os.file_info_delete(info, alloc)
		if t != .Regular {
			fmt.wprintf(stderr_w, "stury: error: %s: not a regular file (refusing --in-place on symlink or special file)\n", p)
			return false
		}
		sp, _ := detect_file_spec(o, p)
		e, _ := engine.entry_of_spec(sp)
		_, path_comp := engine.strip_compression_suffix(p)
		if path_comp != .None {
			fmt.wprintf(stderr_w, "stury: error: %s: --in-place is not supported on compressed files\n", p)
			return false
		}
		if !e.binary {
			if f, ferr := open_input_path(p, alloc); ferr == nil {
				hdr: [16]u8
				n, _ := os.read(f, hdr[:])
				os.close(f)
				if n > 0 && engine.detect_compression(hdr[:n]) != .None {
					fmt.wprintf(stderr_w, "stury: error: %s: --in-place is not supported on compressed files\n", p)
					return false
				}
			}
		}
		if check_same_to && o.has_to {
			if o.to_render != .None || o.to_spec != sp {
				fmt.wprintf(stderr_w, "stury: --in-place cannot combine with --to %s on %s\n", o.to_name, p)
				return false
			}
		}
	}
	return true
}

// Lazy cross-platform local timezone cache initialized on first timezone lookup.
Zone_Cache :: struct {
	lock:  sync.Mutex,
	names: [dynamic]string,
	alloc: runtime.Allocator,
}

zone_cache_init :: proc(zc: ^Zone_Cache, alloc: runtime.Allocator) {
	zc^ = {alloc = alloc}
	zc.names.allocator = alloc
}

zone_cache_destroy :: proc(zc: ^Zone_Cache) {
	if zc == nil { return }
	for s in zc.names { delete(s, zc.alloc) }
	delete(zc.names)
	zc^ = {}
}

@(private = "file")
intern_zone_name_locked :: proc(zc: ^Zone_Cache, raw: string) -> string {
	for s in zc.names {
		if s == raw { return s }
	}
	c := strings.clone(raw, zc.alloc)
	append(&zc.names, c)
	return c
}

when ODIN_OS == .Windows {
	foreign import win_ucrt "system:libucrt.lib"
	@(default_calling_convention = "c")
	foreign win_ucrt {
		@(link_name = "_localtime64_s")
		win_localtime64_s :: proc(tm_out: ^libc.tm, timer: ^libc.time_t) -> i32 ---
	}
	@(private = "file")
	floor_div_i64 :: proc "contextless" (a, b: i64) -> i64 {
		q := a / b
		return q - 1 if (a % b != 0 && (a < 0) != (b < 0)) else q
	}
	@(private = "file")
	floor_mod_i64 :: proc "contextless" (a, b: i64) -> i64 {
		m := a % b
		return m + b if m < 0 else m
	}
	@(private = "file")
	civil_to_unix :: proc "contextless" (y, m, d, hr, mn, sc: i64) -> i64 {
		y2 := y - 1 if m <= 2 else y
		era := floor_div_i64(y2, 400)
		yoe := y2 - era * 400
		doy := (153 * (m - 3 if m > 2 else m + 9) + 2) / 5 + d - 1
		return (era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468) * 86400 + hr * 3600 + mn * 60 + sc
	}
	@(private = "file")
	unix_to_civil :: proc "contextless" (secs: i64) -> (y, m, d, hr, mn, sc: i64) {
		z := floor_div_i64(secs, 86400)
		rem := secs - z * 86400
		hr, mn, sc = rem / 3600, (rem % 3600) / 60, rem % 60
		z += 719468
		era := floor_div_i64(z, 146097)
		doe := z - era * 146097
		yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
		y = yoe + era * 400
		doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
		mp := (5 * doy + 2) / 153
		d = doy - (153 * mp + 2) / 5 + 1
		m = mp + (3 if mp < 10 else -9)
		if m <= 2 { y += 1 }
		return
	}
} else {
	when ODIN_OS == .Darwin {
		foreign import pos_libc "system:System"
	} else {
		foreign import pos_libc "system:c"
	}
	when ODIN_OS == .NetBSD {
		@(private = "file")
		LLOCALTIME_R :: "__localtime_r50"
	} else {
		@(private = "file")
		LLOCALTIME_R :: "localtime_r"
	}
	@(default_calling_convention = "c")
	foreign pos_libc {
		@(link_name = LLOCALTIME_R)
		posix_localtime_r :: proc(timer: ^libc.time_t, result: ^libc.tm) -> ^libc.tm ---
	}
}

local_zone_at :: proc(data: rawptr, secs: i64) -> (jq.Zone, bool) {
	zc := (^Zone_Cache)(data)
	if zc == nil { return {offset = 0, name = "UTC"}, true }
	sync.mutex_guard(&zc.lock)
	when ODIN_OS == .Windows {
		WIN_MAX_TIME :: i64(32535215999)
		query_secs := secs
		if query_secs < 0 || query_secs > WIN_MAX_TIME {
			y, m, d, hr, mn, sc := unix_to_civil(secs)
			is_leap := y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
			jan1_wd := floor_mod_i64(floor_div_i64(civil_to_unix(y, 1, 1, 0, 0, 0), 86400) + 4, 7)
			eq_y := i64(1996)
			for cand := i64(1996); cand <= 2023; cand += 1 {
				if (cand % 4 == 0) == is_leap && floor_mod_i64(floor_div_i64(civil_to_unix(cand, 1, 1, 0, 0, 0), 86400) + 4, 7) == jan1_wd {
					eq_y = cand
					break
				}
			}
			query_secs = civil_to_unix(eq_y, m, d, hr, mn, sc)
		}
		t := libc.time_t(query_secs)
		tm_buf: libc.tm
		if win_localtime64_s(&tm_buf, &t) != 0 { return {}, false }
		local_secs := civil_to_unix(i64(tm_buf.tm_year) + 1900, i64(tm_buf.tm_mon) + 1, i64(tm_buf.tm_mday), i64(tm_buf.tm_hour), i64(tm_buf.tm_min), i64(tm_buf.tm_sec))
		zbuf: [64]u8
		zn := int(libc.strftime(raw_data(zbuf[:]), len(zbuf), "%Z", &tm_buf))
		zstr := intern_zone_name_locked(zc, string(zbuf[:zn])) if zn > 0 else "UTC"
		return {offset = local_secs - query_secs, name = zstr}, true
	} else {
		t := libc.time_t(secs)
		tm_buf: libc.tm
		if posix_localtime_r(&t, &tm_buf) == nil { return {}, false }
		zstr := "UTC"
		if tm_buf.tm_zone != nil {
			if zs := string(cstring(tm_buf.tm_zone)); zs != "" {
				zstr = intern_zone_name_locked(zc, zs)
			}
		}
		return {offset = i64(tm_buf.tm_gmtoff), name = zstr}, true
	}
}

count_newlines :: proc "contextless" (b: []u8) -> i64 {
	n := i64(0)
	for rem := b; len(rem) > 0; {
		rel := bytes.index_byte(rem, '\n')
		if rel < 0 { break }
		n += 1
		rem = rem[rel + 1:]
	}
	return n
}
