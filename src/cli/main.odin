package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:host"

@(private)
Stdin_Kind :: enum u8 {
	Stream,
	Tty,
	Null,
}

@(private)
Run_Ctx :: struct {
	fast_exit:            bool,
	stdout_wrote:         bool,
	repl_input_override:  Maybe([]u8),
	// Test-only sink-kind injection (see `Out_Stream.force_regular_file`).
	force_regular_stdout: bool,
	// Set when a command returns EXIT_RUNTIME solely because `--skip-bad` skipped bad records
	// after producing valid output (so atomic `-o` and `--compress` still commit the valid output).
	commit_on_skip_bad:   bool,
	// Set when a command fails output schema validation with EXIT_FALSY and wrote no output,
	// so atomic `-o` must be aborted rather than committing an empty file.
	abort_output:         bool,
}

@(private)
rctx_fast_exit :: #force_inline proc "contextless" (rctx: ^Run_Ctx) -> bool {
	return rctx != nil && rctx.fast_exit
}

@(private)
rctx_wrote_ptr :: #force_inline proc "contextless" (rctx: ^Run_Ctx) -> ^bool {
	return &rctx.stdout_wrote if rctx != nil else nil
}

@(private)
rctx_force_regular :: #force_inline proc "contextless" (rctx: ^Run_Ctx) -> bool {
	return rctx != nil && rctx.force_regular_stdout
}

@(private)
rctx_commit_on_skip_bad :: #force_inline proc "contextless" (rctx: ^Run_Ctx) -> bool {
	return rctx != nil && rctx.commit_on_skip_bad
}

@(private)
rctx_set_commit_on_skip_bad :: #force_inline proc "contextless" (rctx: ^Run_Ctx) {
	if rctx != nil { rctx.commit_on_skip_bad = true }
}

@(private)
rctx_abort_output :: #force_inline proc "contextless" (rctx: ^Run_Ctx) -> bool {
	return rctx != nil && rctx.abort_output
}

@(private)
rctx_set_abort_output :: #force_inline proc "contextless" (rctx: ^Run_Ctx) {
	if rctx != nil { rctx.abort_output = true }
}

@(private, optimization_mode = "favor_size")
auto_pool_workers :: proc(opts_threads: int, input_bytes: i64) -> int {
	if opts_threads > 0 || input_bytes <= 0 || input_bytes >= 24 << 20 {
		return opts_threads
	}
	cores := host.effective_core_count()
	if cores <= 2 {
		return opts_threads
	}
	want := int(input_bytes / (1 << 20)) + 3
	return clamp(want, 2, cores)
}

@(private = "file", optimization_mode = "favor_size")
same_file_path :: proc(a, b: string, alloc: runtime.Allocator) -> bool {
	if a == "" || b == "" { return false }
	if ida, idb := follow_path_identity(a, alloc), follow_path_identity(b, alloc); ida.valid && idb.valid {
		return ida.dev == idb.dev && ida.ino == idb.ino
	}
	paths_equal :: proc(x, y: string) -> bool {
		when ODIN_OS == .Windows {
			return strings.equal_fold(x, y)
		} else {
			return x == y
		}
	}
	ca, oka := canonical_path_of(a, alloc)
	cb, okb := canonical_path_of(b, alloc)
	if oka && okb {
		defer delete(ca, alloc)
		defer delete(cb, alloc)
		return paths_equal(ca, cb)
	}
	if oka { delete(ca, alloc) }
	if okb { delete(cb, alloc) }
	aa, ea := os.get_absolute_path(a, alloc)
	bb, eb := os.get_absolute_path(b, alloc)
	if ea == nil && eb == nil {
		defer delete(aa, alloc)
		defer delete(bb, alloc)
		return paths_equal(aa, bb)
	}
	if ea == nil { delete(aa, alloc) }
	if eb == nil { delete(bb, alloc) }
	return paths_equal(a, b)
}

// An auxiliary output (`--quarantine`, `--plan-out`) must never point at an input:
// the output is opened before the input is read, so a same-path typo destroys the source.
@(private = "file", optimization_mode = "favor_size")
auxiliary_output_conflict :: proc(o: ^Options, path, flag: string, alloc: runtime.Allocator) -> string {
	if path == "" || path == "-" || path == "/dev/stdout" || path == "/dev/stderr" { return "" }
	for p in o.files {
		if p == "-" { continue }
		open_p, _, _ := resolve_file_sheet_fragment(o, p)
		if same_file_path(open_p, path, alloc) {
			return fmt.aprintf("%s would overwrite input file %s", flag, open_p, allocator = alloc)
		}
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
check_stdout_write :: proc(ok: bool, w: io.Writer, stderr_w: io.Writer, wrote_flag: ^bool = nil) -> int {
	if !ok {
		return report_stdout_error(stderr_w, .Short_Write)
	}
	if w.data != rawptr(os.stdout) && w.data != rawptr(os.stderr) {
		if f, has_f := io.to_flusher(w); has_f {
			if ferr := io.flush(f); ferr != .None {
				return report_stdout_error(stderr_w, ferr)
			}
		}
	}
	if wrote_flag != nil {
		wrote_flag^ = true
	}
	return EXIT_OK
}

@(private = "file", optimization_mode = "favor_size")
should_init_verb_pool :: proc(opts: ^Options, alloc: runtime.Allocator) -> (use_pool: bool, size_hint: i64) {
	if opts.threads == 1 || opts.check_filter != nil || opts.command == .Completions || opts.command == .Config || opts.command == .Serve || opts.command == .Inspect {
		return false, 0
	}
	if opts.command == .Schema && (opts.schema_verb == .Sample || opts.schema_verb == .Odin) {
		return false, 0
	}
	if opts.threads > 1 {
		return true, 0
	}
	is_check := opts.command == .Check || (opts.command == .Schema && opts.schema_verb == .Check)
	if (is_check || opts.command == .Fmt) && len(opts.files) >= 4 && !opts.unbuffered && !opts.explain_config && opts.budget.memory == 0 && opts.budget.steps == 0 && !paths_contain_stdin(opts.files[:]) {
		return true, 0
	}
	max_sz := i64(0)
	limit := min(len(opts.files), 64)
	for p in opts.files[:limit] {
		if p == "-" || walk_is_unlisted(opts, p) {
			continue
		}
		fi, err := os.stat(p, alloc)
		if err != nil {
			continue
		}
		sz := fi.size
		is_reg := fi.type == .Regular
		os.file_info_delete(fi, alloc)
		if !is_reg {
			continue
		}
		thresh := i64(4 << 20)
		if is_check {
			_, fr := detect_file_spec(opts, p)
			if fr == .Lines || fr == .Seq {
				thresh = 128 << 10
			}
		}
		if sz >= thresh && sz > max_sz {
			max_sz = sz
		}
	}
	return max_sz > 0, max_sz
}

@(private = "file", optimization_mode = "favor_size")
confirm_in_place_recursive :: proc(files: []string, stdin_kind: Stdin_Kind, stderr_w: io.Writer) -> bool {
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: --in-place --recursive targets %d %s:\n", len(files), "file" if len(files) == 1 else "files")
		for fp in files {
			fmt.wprintf(stderr_w, "  %s\n", fp)
		}
	}
	if stdin_kind != .Tty {
		if stderr_w.procedure != nil {
			fmt.wprintln(stderr_w, "stury: error: pass --yes to confirm --in-place --recursive without a terminal")
		}
		return false
	}
	if stderr_w.procedure != nil {
		_, _ = io.write_string(stderr_w, "Proceed? [y/N] ")
		if f, has_f := io.to_flusher(stderr_w); has_f { _ = io.flush(f) }
	}
	buf: [64]u8
	n := 0
	for n < len(buf) {
		b: [1]u8
		rn, rerr := os.read(os.stdin, b[:])
		if rn <= 0 || rerr != nil { break }
		if b[0] == '\n' { break }
		buf[n] = b[0]
		n += 1
	}
	ans := strings.trim_space(string(buf[:n]))
	if strings.equal_fold(ans, "y") || strings.equal_fold(ans, "yes") {
		return true
	}
	if stderr_w.procedure != nil {
		fmt.wprintln(stderr_w, "stury: aborted")
	}
	return false
}

@(private, optimization_mode = "favor_size")
apply_output_file_inferences :: proc(opts: ^Options) {
	if opts.output_file == "" || opts.output_file == "-" { return }
	stripped, comp := engine.strip_compression_suffix(opts.output_file)
	if opts.compress == .None && comp != .None && opts.command != .Check && opts.command != .Config && opts.command != .Serve && opts.command != .Completions && !opts.check && !opts.diff_preview {
		#partial switch comp {
		case .Gzip: opts.compress = .Gzip
		case .Zstd: opts.compress = .Zstd
		case .Lz4:  opts.compress = .Lz4
		}
	}
	if opts.has_to || opts.to_render != .None || opts.raw || opts.check || opts.diff_preview || opts.where_mode || opts.path_out != .None {
		return
	}
	can_infer_to := opts.command == .Run || (opts.command == .Fmt && !opts.has_range) || opts.command == .Inspect || (opts.command == .Schema && (opts.schema_verb == .Infer || opts.schema_verb == .Sample))
	if !can_infer_to { return }
	if opts.command != .Schema {
		if dot := strings.last_index_byte(stripped, '.'); dot >= 0 && dot + 1 < len(stripped) {
			ext := stripped[dot + 1:]
			if strings.equal_fold(ext, "md") || strings.equal_fold(ext, "markdown") {
				if !opts.ascii && opts.color_mode != .Always && !opts.tab && !opts.indent_set && !opts.seq && opts.dsv_out.delimiter == 0 && opts.dsv_out.comment == 0 && !opts.dsv_out.crlf && !opts.grow_header {
					opts.has_to = true
					opts.to_render = .Markdown
					opts.to_name = "markdown"
					return
				}
			}
		}
	}
	if e, fr, ok := engine.format_of_path(stripped); ok {
		if (e.binary || e.tabular) && (opts.ascii || opts.color_mode == .Always || opts.tab || opts.indent_set || opts.compact || opts.seq) {
			return
		}
		if opts.seq && !(e.id == .Json && (fr == .Single || fr == .Seq)) {
			return
		}
		if e.id == .Json && fr == .Lines && (opts.tab || (opts.indent_set && opts.indent > 0)) {
			return
		}
		opts.has_to = true
		opts.to_spec = e.spec
		opts.to_framing = fr
		opts.to_name = "ndjson" if (e.id == .Json && fr == .Lines) else "json-seq" if (e.id == .Json && fr == .Seq) else e.name
	}
}

@(private = "file", optimization_mode = "favor_size")
run_with_options :: proc(
	opts: ^Options,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	stdout_is_tty: bool,
	stdin_kind: Stdin_Kind,
	discover_config: bool,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
	config_cwd := "",
	env_config: Maybe(string) = nil,
	stderr_is_tty := false,
) -> int {
	wrote_ptr := rctx_wrote_ptr(rctx)
	if opts.show_help {
		topic := opts.help_topic
		if opts.command == .Run && topic == .None {
			switch {
			case opts.sql:      topic = .Sql
			case opts.jsonpath: topic = .Jsonpath
			case opts.xpath:    topic = .Xpath
			case opts.css:      topic = .Css
			}
		}
		return check_stdout_write(write_help(stdout_w, opts.command, false, opts.schema_verb, use_tty = stdout_is_tty, topic = topic, concise = opts.concise_help), stdout_w, stderr_w, wrote_ptr)
	}
	if opts.show_version {
		return check_stdout_write(write_version(stdout_w), stdout_w, stderr_w, wrote_ptr)
	}
	if opts.show_build_config {
		_, werr := io.write_string(stdout_w, BUILD_CONFIG_LINE)
		return check_stdout_write(werr == .None, stdout_w, stderr_w, wrote_ptr)
	}
	if opts.command == .Completions {
		return run_completions(opts, stdout_w, stderr_w, alloc, rctx)
	}

	fast_exit := rctx_fast_exit(rctx)
	cfg: Project_Config
	defer if !fast_exit { project_config_destroy(&cfg) }
	if !project_config_load(&cfg, opts, discover_config, stderr_w, alloc, config_cwd, env_config) {
		return EXIT_USAGE
	}
	if cfg.loaded {
		apply_config_to_options(opts, &cfg)
	}
	if opts.command == .Config {
		cfg_eff := opts^
		cfg_eff.project_config = &cfg if cfg.loaded else nil
		if cfg_eff.output_file != "" && cfg_eff.output_file != "-" {
			if cfg_eff.config_action == .Init && os.exists(cfg_eff.output_file) {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: config error: %s already exists\n", cfg_eff.output_file)
				}
				return EXIT_USAGE
			}
			out_af, ok := atomic_output_open(cfg_eff.output_file, stderr_w, alloc)
			if !ok { return EXIT_USAGE }
			code := run_config(&cfg_eff, os.to_writer(out_af.file), stderr_w, alloc, rctx, config_cwd)
			if code == EXIT_OK {
				if !atomic_output_commit(&out_af, stderr_w) { return EXIT_USAGE }
			} else {
				atomic_output_abort(&out_af)
			}
			return code
		}
		return run_config(&cfg_eff, stdout_w, stderr_w, alloc, rctx, config_cwd)
	}
	use_out_file := opts.output_file != "" && opts.output_file != "-"
	eff_stdout_is_tty := stdout_is_tty && !use_out_file

	if opts.command == .Run && opts.filter == nil && !opts.from_file && !opts.repl && stdin_kind == .Tty && stdout_is_tty {
		_ = write_help(stderr_w, .Run, true)
		return EXIT_USAGE
	}
	auto_walk_dir := config_cwd if config_cwd != "" else "."
	is_check_cmd := opts.command == .Check || (opts.command == .Schema && opts.schema_verb == .Check)
	if is_check_cmd && opts.check_filter == nil && len(opts.files) == 0 && opts.files_from == "" {
		if cfg.loaded && (stdin_kind == .Tty || stdin_kind == .Null) {
			append(&opts.files, auto_walk_dir)
		} else if !cfg.loaded && stdin_kind == .Tty {
			_ = write_help(stderr_w, opts.command, true, opts.schema_verb)
			return EXIT_USAGE
		}
	}
	if opts.command == .Fmt && len(opts.files) == 0 && opts.files_from == "" {
		if (opts.check || opts.diff_preview) && cfg.loaded && (stdin_kind == .Tty || stdin_kind == .Null) {
			append(&opts.files, auto_walk_dir)
		} else if stdin_kind == .Tty {
			_ = write_help(stderr_w, .Fmt, true)
			return EXIT_USAGE
		}
	}
	if opts.command == .Inspect && len(opts.files) == 0 && opts.files_from == "" && stdin_kind == .Tty && stdout_is_tty {
		_ = write_help(stderr_w, .Inspect, false)
		return EXIT_USAGE
	}
	if opts.command == .Schema && opts.schema_verb == .Infer && len(opts.files) == 0 && opts.files_from == "" && stdin_kind == .Tty {
		_ = write_help(stderr_w, .Schema, true, .Infer)
		return EXIT_USAGE
	}
	if opts.has_to {
		if te, ok := engine.entry_of_spec(opts.to_spec); ok && te.binary && eff_stdout_is_tty && !opts.in_place && !opts.check && !opts.diff_preview && opts.command != .Check {
			label := "CBOR" if te.family == .Cbor else "MessagePack" if te.family == .Msgpack else "Arrow" if te.family == .Arrow else "Parquet" if te.family == .Parquet else "XLSX" if te.id == .Xlsx else "ODS" if te.id == .Ods else te.name
			fmt.wprintf(stderr_w, "stury: refusing to write binary %s output to a terminal; redirect stdout or pipe to a file/command\n", label)
			return EXIT_USAGE
		}
	}
	out_comp := compress_mode_to_kind(opts.compress)
	compress_stdout := out_comp != .None && !opts.in_place && !opts.check && !opts.diff_preview && opts.command != .Check && opts.command != .Config && opts.command != .Serve && opts.command != .Completions
	if compress_stdout && eff_stdout_is_tty {
		fmt.wprintf(stderr_w, "stury: refusing to write compressed %s output to a terminal; redirect stdout or pipe to a file/command\n", engine.compression_name(out_comp))
		return EXIT_USAGE
	}
	if compress_stdout && opts.color_mode == .Auto {
		opts.color_mode = .Never
	}
	if opts.color_mode == .Auto && eff_stdout_is_tty && !opts.raw {
		if nc, nc_own, ok := env_lookup_fast("NO_COLOR", alloc); ok {
			defer if nc_own { delete(nc, alloc) }
			if nc == "" {
				opts.color_mode = .Always
			}
		} else {
			opts.color_mode = .Always
		}
	}

	wr: Walk_Result
	defer if !fast_exit { walk_result_destroy(&wr) }
	eff := opts^
	eff.project_config = &cfg if cfg.loaded else nil
	eff.stdout_is_tty = eff_stdout_is_tty
	eff.stderr_is_tty = stderr_is_tty
	zdict: ^engine.Zstd_Dict
	if eff.zstd_dict_path != "" {
		raw_dict, dok := read_path_or_stdin(eff.zstd_dict_path, false, stderr_w, alloc)
		if !dok {
			return EXIT_USAGE
		}
		parsed_dict, derr := engine.zstd_dict_parse(raw_dict, alloc)
		delete(raw_dict, alloc)
		if derr != .None || parsed_dict == nil {
			fmt.wprintf(stderr_w, "stury: error: Could not parse zstd dictionary %s\n", eff.zstd_dict_path)
			return EXIT_USAGE
		}
		zdict = parsed_dict
		eff.zstd_dict = zdict
	}
	defer if zdict != nil && !fast_exit {
		engine.zstd_dict_destroy(zdict)
	}
	if can_walk_command(eff.command, eff.schema_verb) && !eff.follow && eff.check_filter == nil {
		if eff.in_place && !eff.recursive {
			for p in eff.files {
				if p != "-" && os.is_dir(p) {
					fmt.wprintln(stderr_w, "stury: error: --in-place on a directory requires --recursive (pass --yes to skip confirmation)")
					return EXIT_USAGE
				}
			}
		}
		if !resolve_input_files(&eff, &wr, stdin_override, stderr_w, alloc) {
			return EXIT_USAGE
		}
		eff.files = wr.files
		eff.filter_files = wr.filter_files[:]
		eff.walked = wr.walked
		eff.walked_dir = wr.walked_dir
		eff.unlisted = &wr.unlisted
		if eff.walked && len(eff.files) == 0 && len(eff.filter_files) == 0 && stderr_w.procedure != nil {
			fmt.wprintln(stderr_w, "stury: note: no supported files matched (0 supported files)")
		}
		if ferr := validate_resolved_input_families(&eff); ferr != "" {
			fmt.wprintf(stderr_w, "stury: %s\n", ferr)
			delete(ferr, alloc)
			return EXIT_USAGE
		}
		if eff.in_place && eff.walked_dir {
			if !eff.recursive {
				fmt.wprintln(stderr_w, "stury: error: --in-place on a directory requires --recursive (pass --yes to skip confirmation)")
				return EXIT_USAGE
			}
			if !eff.yes && len(eff.files) > 0 && !confirm_in_place_recursive(eff.files[:], stdin_kind, stderr_w) {
				return EXIT_USAGE
			}
		}
	}
	for aux in ([?]struct{path, flag: string}{{eff.quarantine, "--quarantine"}, {eff.plan_out, "--plan-out"}, {eff.output_file, "-o/--output"}}) {
		if msg := auxiliary_output_conflict(&eff, aux.path, aux.flag, alloc); msg != "" {
			fmt.wprintf(stderr_w, "stury: error: %s\n", msg)
			delete(msg, alloc)
			return EXIT_USAGE
		}
	}

	pool: host.Pool
	pool_ready := false
	if eff.command != .Run {
		if use_pool, size_hint := should_init_verb_pool(&eff, alloc); use_pool {
			pool_ready = host.pool_init(&pool, auto_pool_workers(eff.threads, size_hint)) == nil
		}
	}
	defer if pool_ready && !fast_exit {
		host.pool_destroy(&pool)
	}
	runner := &pool.runner if pool_ready else nil

	out_af: Atomic_Output_File
	base_stdout_w := stdout_w
	if use_out_file {
		af_ok: bool
		out_af, af_ok = atomic_output_open(eff.output_file, stderr_w, alloc)
		if !af_ok { return EXIT_USAGE }
		base_stdout_w = os.to_writer(out_af.file)
	}
	out_committed := false
	defer if use_out_file && !out_committed {
		atomic_output_abort(&out_af)
	}

	comp_cw: engine.Compress_Writer
	eff_stdout_w := base_stdout_w
	if compress_stdout {
		if cerr := engine.compress_writer_init(&comp_cw, base_stdout_w, out_comp, compress_opts_of(&eff, out_comp), alloc); cerr != .None {
			fmt.wprintf(stderr_w, "stury: error: Could not initialize %s compressor\n", engine.compression_name(out_comp))
			return EXIT_RUNTIME
		}
		eff_stdout_w = engine.compress_writer_io(&comp_cw)
	}
	defer if compress_stdout && !fast_exit {
		engine.compress_writer_destroy(&comp_cw)
	}

	local_rctx: Run_Ctx
	eff_rctx := rctx if rctx != nil else &local_rctx
	code := EXIT_USAGE
	switch eff.command {
	case .Check:
		code = run_check(&eff, stdin_override, eff_stdout_w, stderr_w, runner, alloc, eff_rctx)
	case .Fmt:
		code = run_fmt(&eff, stdin_override, eff_stdout_w, stderr_w, runner, alloc, eff_rctx)
	case .Edit:
		code = run_edit(&eff, stdin_override, eff_stdout_w, stderr_w, runner, alloc, eff_rctx)
	case .Diff:
		code = run_diff(&eff, stdin_override, eff_stdout_w, stderr_w, runner, alloc, eff_rctx)
	case .Inspect:
		code = run_inspect(&eff, stdin_override, eff_stdout_w, stderr_w, runner, alloc, eff_rctx)
	case .Schema:
		code = run_schema(&eff, stdin_override, eff_stdout_w, stderr_w, runner, alloc, eff_rctx)
	case .Completions:
		code = run_completions(&eff, eff_stdout_w, stderr_w, alloc, eff_rctx)
	case .Config:
		code = run_config(&eff, eff_stdout_w, stderr_w, alloc, eff_rctx)
	case .Serve:
		if eff.serve_stdio {
			code = run_serve_stdio(&eff, stdin_override, eff_stdout_w, stderr_w, alloc)
		} else {
			code = run_serve(&eff, eff_stdout_w, stderr_w, alloc)
		}
	case .Run:
		if eff.repl {
			code = run_repl(&eff, stdin_override, eff_stdout_w, stderr_w, stdin_kind, stdout_is_tty, stderr_is_tty, alloc, eff_rctx)
		} else {
			code = run_query(&eff, stdin_override, eff_stdout_w, stderr_w, runner, alloc, eff_rctx)
			if eff.walked_dir && len(eff.files) > 0 && !eff.each && !eff.jsonpath && !eff.sql && !eff.xpath && !eff.css && code == EXIT_RUNTIME && stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: hint: --each runs each file on its own")
			}
		}
	}
	commit_ok := !rctx_abort_output(eff_rctx) && (code == EXIT_OK || code == EXIT_FALSY || (eff.exit_status && code == EXIT_NO_OUTPUT) || (eff.skip_bad && code == EXIT_RUNTIME && rctx_commit_on_skip_bad(eff_rctx)))
	if compress_stdout {
		if commit_ok {
			if cerr := engine.compress_writer_close(&comp_cw); cerr != .None {
				if comp_cw.io_err != nil {
					return report_stdout_error(stderr_w, comp_cw.io_err)
				}
				fmt.wprintf(stderr_w, "stury: error: Could not finish %s stream\n", engine.compression_name(out_comp))
				return EXIT_RUNTIME
			}
			if wrote_ptr != nil { wrote_ptr^ = true }
		}
	}
	if use_out_file {
		if commit_ok {
			out_committed = true
			if !atomic_output_commit(&out_af, stderr_w) {
				return EXIT_USAGE
			}
		} else {
			atomic_output_abort(&out_af)
			out_committed = true
		}
	}
	return code
}

@(optimization_mode = "favor_size")
run_cli :: proc(
	args: []string,
	stdin_override: Maybe([]u8),
	stdout_w, stderr_w: io.Writer,
	stdout_is_tty := false,
	stdin_is_tty := false,
	alloc := context.allocator,
	discover_config := false,
	stdin_is_null := false,
	config_cwd := "",
	env_config: Maybe(string) = nil,
	stderr_is_tty := false,
	repl_input_override: Maybe([]u8) = nil,
	force_regular_stdout := false,
) -> int {
	opts, perr := parse_args(args, alloc)
	defer options_destroy(&opts)
	if perr != "" {
		fmt.wprintf(stderr_w, "stury: %s\n", perr)
		delete(perr, alloc)
		return EXIT_USAGE
	}
	stdin_kind := Stdin_Kind.Tty if stdin_is_tty else (Stdin_Kind.Null if stdin_is_null else Stdin_Kind.Stream)
	rctx: Run_Ctx
	rctx_ptr: ^Run_Ctx = nil
	if repl_input_override != nil || force_regular_stdout {
		rctx.repl_input_override = repl_input_override
		rctx.force_regular_stdout = force_regular_stdout
		rctx_ptr = &rctx
	}
	return run_with_options(&opts, stdin_override, stdout_w, stderr_w, stdout_is_tty, stdin_kind, discover_config, alloc, rctx_ptr, config_cwd, env_config, stderr_is_tty)
}

// Write-only `io.Writer` over an `*os.File` that does not advertise `.Flush`,
// preventing `core:fmt.wprintf` from invoking `fsync()` on stderr/pipes.
@(optimization_mode = "favor_size")
stderr_file_writer :: proc(f: ^os.File) -> io.Writer {
	stream_proc :: proc(data: rawptr, mode: io.Stream_Mode, p: []u8, _: i64, _: io.Seek_From) -> (i64, io.Error) {
		file := (^os.File)(data)
		#partial switch mode {
		case .Query:
			return io.query_utility({.Write})
		case .Write:
			if file == nil { return 0, .Closed }
			n, err := os.write(file, p)
			if err != nil {
				if ioe, is_io := err.(io.Error); is_io { return i64(n), ioe }
				return i64(n), .Unknown
			}
			return i64(n), .None
		}
		return 0, .Empty
	}
	return {procedure = stream_proc, data = f}
}

@(private = "file", optimization_mode = "favor_size")
write_stdout_fast :: proc(s: string) -> int {
	data := transmute([]u8)s
	for len(data) > 0 {
		n, err := os.write(os.stdout, data)
		if err != nil {
			return report_stdout_os_error(stderr_file_writer(os.stderr), err)
		}
		if n <= 0 {
			return report_stdout_error(stderr_file_writer(os.stderr), .Short_Write)
		}
		data = data[n:]
	}
	return EXIT_OK
}

@(private = "file", optimization_mode = "favor_size")
run_process :: proc() -> int {
	cli_args := os.args[1:] if len(os.args) > 1 else nil
	// base:runtime has no OS heap on WASI, where the default allocator grows linear memory.
	alloc := context.allocator when ODIN_OS == .WASI else runtime.heap_allocator()
	stdout_w := os.to_writer(os.stdout)
	stderr_w := stderr_file_writer(os.stderr)
	opts, perr := parse_args(cli_args, alloc)
	if perr != "" {
		fmt.wprintf(stderr_w, "stury: %s\n", perr)
		return EXIT_USAGE
	}
	is_check_cmd := opts.command == .Check || (opts.command == .Schema && opts.schema_verb == .Check)
	need_stdin_kind := !opts.show_help && !opts.show_version && !opts.show_build_config && opts.command != .Completions && opts.command != .Config && opts.command != .Serve &&
		((opts.command == .Run && (opts.repl || (opts.filter == nil && !opts.from_file))) ||
		 (is_check_cmd && opts.check_filter == nil && len(opts.files) == 0 && opts.files_from == "") ||
		 (opts.command == .Fmt && len(opts.files) == 0 && opts.files_from == "") ||
		 (opts.command == .Inspect && len(opts.files) == 0 && opts.files_from == ""))
	need_stdout_tty := opts.show_help || (!opts.show_version && !opts.show_build_config && opts.command != .Completions && opts.command != .Config && opts.command != .Serve &&
		(need_stdin_kind || opts.has_to || opts.compress != .None || (opts.color_mode == .Auto && !opts.raw)))
	stdout_tty := os.is_tty(os.stdout) if need_stdout_tty else false
	need_stderr_tty := opts.command == .Run && !opts.show_help && !opts.show_version && !opts.show_build_config && (opts.repl || (!opts.jsonpath && !opts.raw && !opts.exit_status))
	stderr_tty := os.is_tty(os.stderr) if need_stderr_tty else false
	stdin_kind := Stdin_Kind.Stream
	if need_stdin_kind {
		if os.is_tty(os.stdin) {
			stdin_kind = .Tty
		} else if stdin_is_null_device(os.stdin) {
			stdin_kind = .Null
		}
	}
	rctx := Run_Ctx{fast_exit = true}
	code := run_with_options(&opts, nil, stdout_w, stderr_w, stdout_tty, stdin_kind, true, alloc, &rctx, stderr_is_tty = stderr_tty)
	check_closed := !(opts.show_help || ((is_check_cmd || opts.check) && opts.report == .Lines) || opts.update_baseline_file != "" || opts.in_place || (opts.output_file != "" && opts.output_file != "-") || (opts.command == .Config && opts.check) || opts.command == .Serve) && !opts.show_build_config
	if check_closed && !rctx.stdout_wrote && code != EXIT_USAGE {
		if _, serr := os.fstat(os.stdout, alloc); serr != nil {
			code = report_stdout_os_error(stderr_w, serr)
		}
	}
	return code
}

@(optimization_mode = "favor_size")
main :: proc() {
	if len(os.args) == 2 {
		switch os.args[1] {
		case "--version", "-V":
			os.exit(write_stdout_fast(VERSION_LINE))
		case "--build-configuration":
			os.exit(write_stdout_fast(BUILD_CONFIG_LINE))
		case "--help", "-h", "help":
			sb := strings.builder_make(0, 8192, context.allocator)
			_ = write_help(strings.to_writer(&sb), .Run, use_tty = os.is_tty(os.stdout), concise = os.args[1] == "-h")
			os.exit(write_stdout_fast(strings.to_string(sb)))
		}
	}
	os.exit(run_process())
}
