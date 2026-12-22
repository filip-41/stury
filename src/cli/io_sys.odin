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

@(private)
EXIT_OK :: 0
@(private)
EXIT_FALSY :: 1
@(private)
EXIT_USAGE :: 2
@(private)
EXIT_COMPILE :: 3
@(private)
EXIT_NO_OUTPUT :: 4
@(private)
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
	wrote_flag:      ^bool,
	budget_exceeded: ^i32,
	// Query-output amplification cap (0 = unlimited; only `run_query` arms it). Mirrors the
	// `fmt` cap: at most `max(100x input bytes, 64 MiB)` of pretty-printed output, with the
	// 64 MiB floor lowered to `--max-memory` when that is smaller (so a small document is
	// also bounded by the memory budget, while streaming output can still grow with input,
	// as in `fmt`'s per-record reset). `input_bytes` grows via `out_stream_note_input` as
	// input is consumed; `input_preloaded` is the upfront-known total (file sizes / stdin
	// override), so the effective input is `max(input_bytes, input_preloaded)`.
	output_limit:     u64,
	output_mem_cap:  u64,
	output_from_mem: bool,
	output_exceeded: bool,
	input_bytes:     u64,
	input_preloaded: u64,
	file_label:      string,
	color_label:     bool,
	open_line:       bool,
	// Test injection: pretend the sink is stdout redirected to a regular
	// file so the streaming columnar lane engages against a captured
	// buffer. Production (`run_process`) never sets this; the real sink
	// kind comes from `fstat(os.stdout)` in `out_stream_is_regular_file`.
	force_regular_file: bool,
}

out_stream_init :: proc(s: ^Out_Stream, w: io.Writer, unbuffered := false, color_label := false, wrote_flag: ^bool = nil, force_regular_file := false) {
	s^ = {
		w           = w,
		no_io_flush = (w.data == rawptr(os.stdout) || w.data == rawptr(os.stderr)),
		is_stdout   = (w.data == rawptr(os.stdout)),
		unbuffered  = unbuffered,
		wrote_flag  = wrote_flag,
		color_label = color_label,
		force_regular_file = force_regular_file,
	}
}

@(private)
out_stream_init_stdout :: proc(s: ^Out_Stream, stdout_w: io.Writer, o: ^Options, rctx: ^Run_Ctx, color_label := false) {
	out_stream_init(s, stdout_w, o.unbuffered if o != nil else false, color_label, rctx_wrote_ptr(rctx), rctx_force_regular(rctx))
}

// True when the sink is stdout redirected to a regular file, where a
// streaming writer may leave a partial file behind on a late error.
@(private)
out_stream_is_regular_file :: proc(s: ^Out_Stream, alloc: runtime.Allocator) -> bool {
	if s == nil {
		return false
	}
	if s.force_regular_file {
		return true
	}
	if !s.is_stdout {
		return false
	}
	fi, ferr := os.fstat(os.stdout, alloc)
	if ferr != nil {
		return false
	}
	defer os.file_info_delete(fi, alloc)
	return fi.type == .Regular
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

@(private)
Cap_Writer :: struct {
	dst:      io.Writer,
	written:  u64,
	limit:    u64,
	armed:    bool,
	exceeded: bool,
}

@(private)
cap_writer :: proc(cw: ^Cap_Writer) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		c := (^Cap_Writer)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write})
		case .Write:
			if c.exceeded || (c.armed && len(p) > 0 && u64(len(p)) > c.limit - min(c.written, c.limit)) {
				c.exceeded = true
				return 0, .Short_Write
			}
			for left := p; len(left) > 0; {
				wrote, err := io.write(c.dst, left)
				if err != .None { return 0, err }
				if wrote <= 0 { return 0, .Short_Write }
				c.written += u64(wrote)
				left = left[wrote:]
			}
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = cw}
}

@(private)
Count_Writer :: struct {
	count:    u64,
	limit:    u64,
	exceeded: bool,
}

@(private)
count_writer :: proc(cw: ^Count_Writer) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		c := (^Count_Writer)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write})
		case .Write:
			if c.exceeded || (c.limit > 0 && u64(len(p)) > c.limit - min(c.count, c.limit)) {
				c.exceeded = true
				return 0, .Short_Write
			}
			c.count += u64(len(p))
			return i64(len(p)), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = cw}
}

@(private)
out_stream_cap_room :: proc "contextless" (s: ^Out_Stream) -> (room: u64, active: bool) {
	if s == nil || s.output_limit == 0 {
		return 0, false
	}
	return s.output_limit - min(s.total_written, s.output_limit), true
}

@(private)
out_stream_trip_cap :: proc "contextless" (s: ^Out_Stream) {
	if s == nil { return }
	s.output_exceeded = true
	s.cursor = 0
	s.failed = true
	if s.io_err == .None {
		s.io_err = .Short_Write
	}
}

@(private)
query_output_cap_msg :: proc "contextless" (from_mem: bool) -> string {
	return "query output exceeds memory limit (--max-memory)" if from_mem else "query output exceeds amplification limit"
}

@(private)
out_stream_cap_exceeded_msg :: proc(from_mem: bool, limit: u64, alloc: runtime.Allocator) -> string {
	if from_mem {
		return fmt.aprintf("query output exceeds memory limit of %d bytes (--max-memory)", limit, allocator = alloc)
	}
	return fmt.aprintf("query output exceeds amplification limit of %d bytes", limit, allocator = alloc)
}

// The query-output limit for `input_bytes` of consumed input, analogous to `fmt_output_cap`.
@(private)
query_output_limit_for :: proc "contextless" (mem_cap, input_bytes: u64) -> (limit: u64, from_mem: bool) {
	amp := input_bytes * FMT_AMPLIFY_FACTOR if input_bytes <= max(u64) / FMT_AMPLIFY_FACTOR else max(u64)
	mem_floor := FMT_AMPLIFY_FLOOR
	if mem_cap > 0 && mem_cap < mem_floor {
		mem_floor = mem_cap
	}
	limit = max(amp, mem_floor)
	from_mem = mem_cap > 0 && limit == mem_cap
	return limit, from_mem
}

// Arms the query-output amplification cap on `s` (see `Out_Stream.output_limit`).
@(private)
out_stream_query_cap_init :: proc(s: ^Out_Stream, mem_cap, preloaded_input: u64) {
	s.output_mem_cap = mem_cap
	s.input_bytes = 0
	s.input_preloaded = preloaded_input
	s.output_limit, s.output_from_mem = query_output_limit_for(mem_cap, preloaded_input)
}

// Records `n` more bytes of query input so the output limit can grow with the input actually
// consumed (streaming stdin, `--sample`, hook-driven `inputs`, ...). No-op when unarmed.
@(private)
out_stream_note_input :: proc(s: ^Out_Stream, n: u64) {
	if s == nil || s.output_limit == 0 || n == 0 {
		return
	}
	s.input_bytes = max(u64) if n > max(u64) - s.input_bytes else s.input_bytes + n
	s.output_limit, s.output_from_mem = query_output_limit_for(s.output_mem_cap, max(s.input_bytes, s.input_preloaded))
}

@(private = "file")
out_stream_write_raw :: proc(s: ^Out_Stream, p: []u8) -> bool {
	if s.failed {
		return false
	}
	if s.output_limit > 0 {
		room := s.output_limit - min(s.total_written, s.output_limit)
		if u64(len(p)) > room {
			// Stop immediately without flushing the overflowing chunk or buffered partial output.
			s.output_exceeded = true
			s.cursor = 0
			s.failed = true
			if s.io_err == .None {
				s.io_err = .Short_Write
			}
			return false
		}
	}
	return out_stream_write_raw_inner(s, p)
}

@(private = "file")
out_stream_write_raw_inner :: proc(s: ^Out_Stream, p: []u8) -> bool {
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
		s.total_written += u64(take)
		s.last_byte = rem[take - 1]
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

@(private)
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

@(private)
out_sink_emit :: proc(d: rawptr, b: []u8) -> bool {
	s := (^Out_Stream)(d)
	return out_stream_bytes(s, b)
}

@(private)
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

@(private)
out_stream_bytes :: proc(s: ^Out_Stream, data: []u8) -> bool {
	return out_stream_write(s, data) && (!s.unbuffered || out_stream_flush(s))
}

@(private)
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

@(private)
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

@(private)
report_out_stream_error :: proc(osink: ^Out_Stream, stderr_w: io.Writer) -> int {
	if osink == nil { return EXIT_USAGE }
	budget_hit := osink.budget_exceeded != nil && sync.atomic_load(osink.budget_exceeded) != 0
	if osink.output_exceeded || budget_hit {
		if !osink.reported {
			osink.reported = true
			if stderr_w.procedure != nil {
				if osink.output_exceeded {
					if osink.output_from_mem {
						fmt.wprintf(stderr_w, "stury: budget exceeded: query output exceeds memory limit of %d bytes (--max-memory)\n", osink.output_limit)
					} else {
						fmt.wprintf(stderr_w, "stury: budget exceeded: query output exceeds amplification limit of %d bytes\n", osink.output_limit)
					}
				} else {
					fmt.wprintln(stderr_w, "stury: budget exceeded: Exceeds the memory limit (--max-memory)")
				}
			}
		}
		return EXIT_RUNTIME
	}
	if !osink.reported {
		osink.reported = true
		if osink.os_err != nil { return report_stdout_os_error(stderr_w, osink.os_err) }
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_USAGE
}

@(private)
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
is_pure_ascii_digits :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return false }
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' { return false }
	}
	return true
}

// Splits a per-source spreadsheet address such as `book.xlsx#Orders`, `book.xlsx#A1:D10`,
// `book.xlsx#table:Sales`, or `book.ods#name:Totals` into `(file_path, frag, true)`.
// Never triggers when a literal file named `raw` already exists on disk, or when the base path
// is not a spreadsheet extension (unless `allow_any_ext` is set by an explicit `--from`/`--with`).
@(private)
split_sheet_fragment :: proc(raw: string, allow_any_ext := false, probe_fs := true) -> (file_path, frag: string, ok: bool) {
	if raw == "" || raw == "-" { return raw, "", false }
	if strings.index_byte(raw, '#') < 0 { return raw, "", false }
	if probe_fs && os.exists(raw) {
		return raw, "", false
	}
	// Scan `#` right-to-left so sheet names containing `#` (e.g. `book.xlsx#Item #1`)
	// still resolve to the spreadsheet base path.
	for i := len(raw) - 1; i > 0; i -= 1 {
		if raw[i] != '#' || i + 1 >= len(raw) { continue }
		base := raw[:i]
		if fe, _, fok := engine.format_of_path(base); fok && fe.family == .Sheet {
			return base, raw[i + 1:], true
		}
		if allow_any_ext && probe_fs && os.exists(base) && !os.is_dir(base) {
			return base, raw[i + 1:], true
		}
	}
	return raw, "", false
}

// Converts the fragment part of `path#<frag>` into `tape.Sheet_Options`.
// Supports explicit prefixes `table:NAME`, `name:NAME`, `range:REF`, `sheet:NAME`,
// bare multi-cell / sheet-qualified A1 range syntax (`A1:D10`, `A:D`, `2:100`, `A2:D`, `Sheet1!A1`),
// or bare sheet name/index (including sheet names like `Q1` or `FY2025`).
@(private)
sheet_opts_from_fragment :: proc(frag: string) -> tape.Sheet_Options {
	Prefix :: struct { tag: string, sel: tape.Sheet_Selector }
	for p in ([?]Prefix{
		{"table:",        .Table},
		{"name:",         .Defined_Name},
		{"defined_name:", .Defined_Name},
		{"range:",        .Range},
		{"sheet:",        .Sheet},
	}) {
		if len(frag) > len(p.tag) && strings.has_prefix(frag, p.tag) {
			return {sheet = frag[len(p.tag):], selector = p.sel}
		}
	}
	if (strings.index_byte(frag, ':') >= 0 || strings.index_byte(frag, '!') >= 0) && engine.is_valid_a1_range(frag) {
		return {sheet = frag, selector = .Range}
	}
	return {sheet = frag, selector = .Sheet}
}

// Resolves an optional per-file `path#fragment` spreadsheet address into `(open_path, eff_o, has_frag)`.
// When `has_frag` is true, `eff_o` carries the fragment's sheet selector and marks the matching
// `cli_set` bit so `stury.toml` rules cannot override an explicit CLI fragment.
@(private)
split_sheet_fragment_for_spec :: proc(raw: string, has_spec: bool, spec: engine.Spec, probe_fs := true) -> (file_path, frag: string, ok: bool) {
	allow_any := false
	if has_spec {
		if fe, fok := engine.entry_of_spec(spec); fok && fe.family == .Sheet {
			allow_any = true
		}
	}
	return split_sheet_fragment(raw, allow_any, probe_fs)
}

@(private)
resolve_file_sheet_fragment :: proc(o: ^Options, raw_path: string) -> (open_path: string, eff_o: Options, has_frag: bool) {
	eff_o = o^
	fp, frag, ok := split_sheet_fragment_for_spec(raw_path, o.has_from, o.from_spec)
	if !ok {
		return raw_path, eff_o, false
	}
	fso := sheet_opts_from_fragment(frag)
	eff_o.sheet_in.sheet = fso.sheet
	eff_o.sheet_in.selector = fso.selector
	eff_o.sheet_in.all_sheets = false
	eff_o.cli_set += {.Sheet}
	return fp, eff_o, true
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

// Reports whether a single YAML input actually holds multiple documents (`---`),
// or fails to frame cleanly (so callers fall through to the normal multi-doc path).
@(private)
yaml_has_multiple_docs :: proc(src: []u8, sp: engine.Spec, ro: tape.Options, alloc: runtime.Allocator) -> bool {
	it, ok := rec_loop_open(src, sp, .Concatenated, ro, false, "", {}, alloc)
	if !ok { return false }
	defer rec_loop_close(&it)
	count := 0
	for _, _, err in rec_loop_next(&it) {
		if err != nil { return true }
		count += 1
		if count >= 2 { return true }
	}
	return false
}

// Promotes `.Yaml` to `.Yaml_Merge` when `--yaml-schema 1.1` is active or the resolved from-spec is `yaml:merge` (covers data and schema files).
@(private)
promote_yaml_spec :: #force_inline proc "contextless" (o: ^Options, sp: engine.Spec) -> engine.Spec {
	if ((o.yaml_schema_set && o.yaml_schema == .Yaml_1_1) || (o.has_from && o.from_spec == engine.spec_of_id(.Yaml_Merge))) && sp == engine.spec_of_id(.Yaml) {
		return engine.spec_of_id(.Yaml_Merge)
	}
	return sp
}

// Resolves input `(spec, framing)` without sniffing invalid JSON as CSV/JSON5.
// `explicit` is true when `--from`, `--seq`, a project-config rule, or a recognized file extension determined the format.
@(private)
detect_file_spec_info :: proc(o: ^Options, path: string, alloc := context.allocator) -> (sp: engine.Spec, fr: engine.Framing, explicit: bool) {
	sp, fr = engine.spec_of_id(.Json), engine.Framing.Single
	if o.has_from {
		sp = o.from_spec
		fr = .Seq if (o.seq && o.from_framing == .Single) else o.from_framing
		explicit = true
	} else if o.seq {
		fr = .Seq
		explicit = true
	} else if path != "-" && path != "" {
		if o.project_config != nil && o.project_config.loaded {
			if rsp, rfr, rok := config_rule_format_for_path(o.project_config, path, alloc); rok {
				sp, fr, explicit = rsp, rfr, true
			}
		}
		if !explicit {
			if dsp, ffr, ok := detect_path_format(path); ok {
				sp, fr, explicit = dsp, ffr, true
			}
		}
	}
	sp = promote_yaml_spec(o, sp)
	if o.sheet_in.all_sheets {
		if se, sok := engine.entry_of_spec(sp); sok && se.family == .Sheet {
			fr = .Single
		}
	}
	return sp, fr, explicit
}

@(private)
detect_file_spec :: proc(o: ^Options, path: string, alloc := context.allocator) -> (engine.Spec, engine.Framing) {
	sp, fr, _ := detect_file_spec_info(o, path, alloc)
	return sp, fr
}

@(private)
file_spec_is_explicit :: proc(o: ^Options, path: string, alloc := context.allocator) -> bool {
	_, _, explicit := detect_file_spec_info(o, path, alloc)
	return explicit
}

// Resolves input `(spec, framing)` with bounded content probing (first `<= 8 KiB` after BOM)
// when no explicit `--from`, `--seq`, project-config rule, or recognized extension applies.
@(private)
resolve_input_spec :: proc(o: ^Options, path: string, data: []u8, alloc := context.allocator) -> (sp: engine.Spec, fr: engine.Framing, probed: bool) {
	explicit: bool
	sp, fr, explicit = detect_file_spec_info(o, path, alloc)
	if !explicit && len(data) > 0 {
		if pe, pfr, ok := engine.probe_content_format(data, alloc); ok {
			sp = promote_yaml_spec(o, pe.spec)
			fr = pfr
			probed = true
			if o.sheet_in.all_sheets && pe.family == .Sheet {
				fr = .Single
			}
		}
	}
	return sp, fr, probed
}

// Reports whether `sp` is a text format whose scalar types are inferred by `--infer`
// (CSV/TSV/DSV, XML, HTML) rather than guaranteed native format types.
@(private)
format_supports_infer :: proc "contextless" (sp: engine.Spec) -> bool {
	if fe, ok := engine.entry_of_spec(sp); ok {
		return fe.tabular || fe.family == .Xml || fe.family == .Html
	}
	return false
}

// Emits a `--facts` note when `--infer` is active on a text format so inferred scalar types are
// clearly labeled as inferred (not guaranteed native format types).
@(private)
maybe_write_inferred_facts_note :: proc(o: ^Options, ci_rep: ^CI_Report, stderr_w: io.Writer, disp: string, sp: engine.Spec) {
	if o == nil || !o.infer || !o.facts || ci_rep != nil || stderr_w.procedure == nil {
		return
	}
	if format_supports_infer(sp) {
		fmt.wprintf(stderr_w, "stury: note (%s): scalar types are inferred (--infer; not native format types)\n", disp)
	}
}

// Attaches format-specific read options only to matching format families.
@(private)
read_opts_of :: proc(o: ^Options, sp: engine.Spec, runner: ^tape.Runner, xml_transcoded := false) -> tape.Options {
	ro := tape.Options{budget = o.budget, dups = o.dups, runner = runner, seed = tape.random_seed()}
	e, ok := engine.entry_of_spec(sp)
	if !ok {
		return ro
	}
	#partial switch e.family {
	case .Json:
		ro.tolerate = o.json_tolerate
	case .Dsv:
		if o.dsv_in_set || o.infer { ro.format = o.dsv_in }
		ro.tolerate = o.dsv_tolerate
	case .Xml:
		xo := tape.Xml_Options{infer = o.infer, arrays = .Always if o.xml_arrays == .Always else .Auto, transcoded = xml_transcoded}
		if xo.infer || xo.arrays != .Auto || xo.transcoded { ro.format = xo }
		ro.tolerate = o.xml_tolerate
	case .Html:
		if o.infer { ro.format = tape.Xml_Options{infer = true} }
	case .Yaml:
		if o.yaml_schema_set { ro.format = tape.Yaml_Options{dialect = o.yaml_schema} }
	case .Sheet:
		so := o.sheet_in
		so.no_header = o.dsv_in.no_header
		if so.sheet != "" || so.no_header || so.all_sheets || so.header_row != 0 || so.flags != {} || so.selector != .Sheet { ro.format = so }
	}
	return ro
}

@(private)
exceeded_message :: proc "contextless" (buf: []u8, kind: tape.Budget_Kind) -> string {
	return engine.budget_exceeded_message(buf, kind)
}

@(private)
budget_flag_hint :: proc(b: tape.Budget, msg: string) -> string {
	if strings.contains(msg, "--max-") || strings.contains(msg, "--expansion-limit") {
		return ""
	}
	Msg_Hint :: struct { needle, alt, flag: string }
	for h in ([?]Msg_Hint{
		{"memory", "Memory", " (--max-memory)"},
		{"depth", "deep", " (--max-depth)"},
		{"node", "", " (--max-nodes)"},
		{"expansion", "", " (--expansion-limit)"},
		{"step", "", " (--max-steps)"},
	}) {
		if strings.contains(msg, h.needle) || (h.alt != "" && strings.contains(msg, h.alt)) {
			return h.flag
		}
	}
	if b.steps > 0 { return " (--max-steps)" }
	if b.memory > 0 { return " (--max-memory)" }
	if b.depth > 0 { return " (--max-depth)" }
	if b.nodes > 0 { return " (--max-nodes)" }
	if b.expansion > 0 { return " (--expansion-limit)" }
	return ""
}

@(private, optimization_mode = "favor_size")
locate_error_snippet :: proc(
	psrc: []u8,
	lidx: ^tape.Line_Index,
	off: u64,
	line_offset, col_offset: i64,
	want_snip: bool,
	snip_buf: []u8,
	alloc := runtime.Allocator{},
	end_at: u64 = 0,
) -> (line, col: int, snippet: string) {
	clamped := min(off, u64(len(psrc)))
	lalloc := alloc if alloc.procedure != nil else (lidx.allocator if lidx != nil else runtime.Allocator{})
	pl := tape.offset_place(psrc, lidx, clamped, 0, 1, lalloc) if lidx != nil else tape.offset_place(psrc, nil, clamped)
	line = int(pl.line) + int(line_offset)
	col = int(pl.col) + (int(col_offset) if pl.line == 1 else 0)
	if want_snip && len(psrc) > 0 {
		if s, ok := error_snippet(snip_buf, psrc, clamped, end_at = end_at); ok {
			snippet = s
		}
	}
	return
}

@(private)
ensure_line_index :: proc(lidx, local: ^tape.Line_Index, alloc: runtime.Allocator) -> ^tape.Line_Index {
	if lidx != nil { return lidx }
	local^ = tape.Line_Index{allocator = alloc}
	return local
}

@(private)
One_Doc_Stage :: struct {
	buf:    bytes.Buffer,
	osink:  Out_Stream,
	active: bool,
}

@(private, optimization_mode = "favor_size")
one_doc_stage_init :: proc(st: ^One_Doc_Stage, alloc: runtime.Allocator, budget_mem: u64, budget_exceeded: ^i32, color: bool, query_cap := false, preloaded_input: u64 = 0) -> ^Out_Stream {
	bytes.buffer_init_allocator(&st.buf, 0, int(min(u64(256), budget_mem)) if budget_mem > 0 else 256, alloc)
	out_stream_init(&st.osink, bytes.buffer_to_stream(&st.buf), false, color)
	if query_cap { out_stream_query_cap_init(&st.osink, budget_mem, preloaded_input) }
	st.osink.budget_exceeded, st.active = budget_exceeded, true
	return &st.osink
}

@(private, optimization_mode = "favor_size")
one_doc_stage_flush_to :: proc(st: ^One_Doc_Stage, real: ^Out_Stream, mirror_cap: bool, stderr_w: io.Writer, use_stdout_err := false) -> (code: int, ok: bool) {
	if !out_stream_flush(&st.osink) { return report_out_stream_error(&st.osink, stderr_w), false }
	if mirror_cap {
		real.input_bytes, real.input_preloaded = st.osink.input_bytes, st.osink.input_preloaded
		real.output_limit, real.output_from_mem = st.osink.output_limit, st.osink.output_from_mem
	}
	if bytes.buffer_length(&st.buf) > 0 && !out_stream_bytes(real, bytes.buffer_to_bytes(&st.buf)) {
		return report_stdout_error(stderr_w, real.io_err) if use_stdout_err else report_out_stream_error(real, stderr_w), false
	}
	return EXIT_OK, true
}

@(private, optimization_mode = "favor_size")
one_doc_stage_destroy :: proc(st: ^One_Doc_Stage, fast_exit: bool) {
	if st.active && !fast_exit { bytes.buffer_destroy(&st.buf) }
}

@(private, optimization_mode = "favor_size")
report_stdin_read_error :: proc(osink: ^Out_Stream, stderr_w: io.Writer, err: os.Error) {
	if osink != nil { _ = out_stream_flush(osink) }
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: error: reading stdin: %s\n", format_os_error(err))
	}
}

@(private)
print_located_error :: proc(stderr_w: io.Writer, prefix, file: string, src: []u8, off: u64, msg: string, line_offset: i64 = 0, col_offset: i64 = 0, no_snippet := false, lidx: ^tape.Line_Index = nil, end_at: u64 = 0) {
	if stderr_w.procedure == nil {
		return
	}
	snip_buf: [1024]u8
	line, col, snip := locate_error_snippet(src, lidx, off, line_offset, col_offset, !no_snippet, snip_buf[:], end_at = end_at)
	if snip != "" {
		fmt.wprintf(stderr_w, "%s: %s:%d:%d: %s\n%s", prefix, file, line, col, msg, snip)
		return
	}
	fmt.wprintf(stderr_w, "%s: %s:%d:%d: %s\n", prefix, file, line, col, msg)
}

@(private)
tape_error_parts :: proc(src: []u8, err: tape.Error, sp: engine.Spec, err_buf: ^[512]u8, note_buf: ^[1024]u8) -> (at: u64, msg, note: string, has_place: bool) {
	e, _ := engine.entry_of_spec(sp)
	at = tape.NO_BYTE
	if f, is_f := err.(tape.Fault); is_f {
		at, has_place = f.at, f.at != tape.NO_BYTE
		msg = fault_sentence(err_buf[:], f, src, e.format)
	} else if ex, is_ex := err.(tape.Exceeded); is_ex {
		at, has_place = ex.at, ex.at != tape.NO_BYTE
		msg = exceeded_message(err_buf[:], ex.kind)
	} else if bo, is_bo := err.(tape.Bad_Option); is_bo {
		msg = fmt.bprintf(err_buf[:], "invalid option: %s", bo.option)
		return
	} else {
		msg = tape.error_message(err_buf[:], err, src, e.format, include_place = false)
		if msg == "" { msg = "parse error" }
		return
	}
	if has_place && !e.binary && len(src) > 0 {
		if snip, ok := error_snippet(note_buf[:], src, at); ok {
			note = snip
		}
	}
	return
}

@(private)
fault_sentence :: proc(buf: []u8, f: tape.Fault, src: []u8, fmt_ptr: ^tape.Format) -> string {
	full := tape.error_message(buf, f, src, fmt_ptr, include_place = false)
	return full if full != "" else "parse error"
}

@(private = "file")
tape_error_hint :: proc "contextless" (err: tape.Error, src: []u8, sp: engine.Spec) -> string {
	f, is_f := err.(tape.Fault)
	if !is_f {
		return ""
	}
	e, ok := engine.entry_of_spec(sp)
	if f.kind == .Duplicate_Key {
		if ok && (e.id == .Cbor_Deterministic || e.id == .Cbor_Length_First || e.id == .Hcl || e.family == .Toml) {
			return ""
		}
		return "hint: pass --dups last or --dups first to allow duplicate keys"
	}
	if !ok {
		return ""
	}
	r := tape.fault_rule(f)
	if e.id == .Json || e.id == .Jsonc {
		if r.code == "non_finite" {
			return "hint: pass --non-finite (or --from json5) to allow NaN and Infinity"
		}
		if e.id == .Json {
			if r.code == "trailing_comma" {
				return "hint: pass --from jsonc or --from json5 for comments and trailing commas"
			}
			if f.at != tape.NO_BYTE && f.at + 1 < u64(len(src)) && src[f.at] == '/' && (src[f.at + 1] == '/' || src[f.at + 1] == '*') {
				return "hint: pass --from jsonc or --from json5 for comments and trailing commas"
			}
			if f.at == 0 && len(src) > 0 && ((src[0] >= 'A' && src[0] <= 'Z') || (src[0] >= 'a' && src[0] <= 'z')) {
				for b in src[:min(len(src), 512)] {
					if b == ',' {
						return "hint: pass --from csv if this input is CSV/delimited text"
					}
					if b == '\n' { break }
				}
			}
		}
	} else if e.family == .Dsv {
		if f.kind == .Bad_Width {
			return "hint: pass --ragged to allow rows with varying column counts"
		}
		if r.code == "bare_quote" {
			return "hint: pass --lazy-quotes to allow bare quotes inside unquoted fields"
		}
	} else if e.family == .Xml {
		if r.code == "unread_entity" || r.code == "undeclared_entity" {
			return "hint: pass --unread-entities to keep references to unread entities as text"
		}
	}
	return ""
}

@(private)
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
	no_snippet := false,
	lidx: ^tape.Line_Index = nil,
) -> int {
	if stderr_w.procedure == nil {
		return EXIT_RUNTIME
	}
	err_buf: [512]u8
	e, _ := engine.entry_of_spec(sp)
	ex, is_ex := err.(tape.Exceeded)
	prefix := "stury: budget exceeded" if is_ex else ("stury: ignoring parse error" if ignoring else "stury: parse error")
	psrc := place_src if len(place_src) > 0 else src
	msg_src := src if len(src) > 0 else psrc
	hint := tape_error_hint(err, msg_src, sp) if !ignoring else ""
	at, sent := tape.NO_BYTE, ""
	if f, is_f := err.(tape.Fault); is_f && f.at != tape.NO_BYTE {
		at, sent = f.at, fault_sentence(err_buf[:], f, msg_src, e.format)
	} else if is_ex {
		at, sent = ex.at, exceeded_message(err_buf[:], ex.kind)
	}
	if at != tape.NO_BYTE && !e.binary && len(psrc) > 0 {
		print_located_error(stderr_w, prefix, file, psrc, place_off + at, sent, line_offset = line_offset, col_offset = col_offset, no_snippet = no_snippet, lidx = lidx)
	} else {
		msg := sent if is_ex else tape.error_message(err_buf[:], err, msg_src, e.format)
		fmt.wprintf(stderr_w, "%s (%s): %s\n", prefix, file, msg if msg != "" else "parse error")
	}
	if hint != "" {
		fmt.wprintf(stderr_w, "stury: %s\n", hint)
	}
	return EXIT_RUNTIME
}

@(private)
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

@(private)
format_os_error_common :: proc(err: os.Error) -> string {
	if ge, is_ge := err.(os.General_Error); is_ge {
		#partial switch ge {
		case .Broken_Pipe:  return "Broken pipe"
		case .Invalid_File: return "Bad file descriptor"
		}
	}
	return os.error_string(err)
}

when ODIN_OS != .Windows {
	@(private)
	canonical_path_of :: proc(path: string, alloc: runtime.Allocator) -> (real: string, ok: bool) {
		if path == "" || strings.index_byte(path, 0) >= 0 {
			return "", false
		}
		// Resolve symlinks before opening the target (`os.get_absolute_path` uses `realpath` / `O_PATH`,
		// never `open(O_RDONLY)` on untrusted targets).
		if ap, aerr := os.get_absolute_path(path, alloc); aerr == nil && ap != "" {
			return ap, true
		}
		return "", false
	}
}
