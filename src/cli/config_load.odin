package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/model"

@(private)
cfg_oom :: proc(w: io.Writer) -> bool {
	if w.procedure != nil { fmt.wprintln(w, "stury: error: out of memory") }
	return false
}

@(private = "file", optimization_mode = "favor_size")
load_rule_globs :: proc(
	lc: ^Config_Load_Ctx,
	m: ^model.Model(Config_File),
	r: ^Config_Rule,
	base_ptr: string,
	out_files, out_exclude: ^[]Glob,
	out_files_raw, out_exclude_raw: ^[]string,
) -> bool {
	fgl, fok := compile_glob_list(lc, r.files, base_ptr, "files")
	if !fok { return false }
	out_files^, out_files_raw^ = fgl, r.files
	if model.was_set(m, Config_Rule, r.set, "exclude") {
		egl, eok := compile_glob_list(lc, r.exclude, base_ptr, "exclude")
		if !eok { return false }
		out_exclude^, out_exclude_raw^ = egl, r.exclude
	}
	return true
}

@(private, optimization_mode = "favor_size")
probe_dir_entry :: proc(dir, name: string, alloc: runtime.Allocator) -> bool {
	sep := path_join_sep(dir)
	buf: [4096]u8 = ---
	if len(dir) + len(sep) + len(name) <= len(buf) {
		n := copy(buf[:], dir)
		n += copy(buf[n:], sep)
		n += copy(buf[n:], name)
		return path_exists_fast(string(buf[:n]), alloc)
	}
	full, err := strings.concatenate({dir, sep, name}, alloc)
	if err != nil { return false }
	defer delete(full, alloc)
	return path_exists_fast(full, alloc)
}

@(private = "file", optimization_mode = "favor_size")
discover_config_path :: proc(
	o: ^Options,
	allow_discover: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	start_dir := "",
	env_config: Maybe(string) = nil,
) -> (path: string, explicit: bool, found: bool, ok: bool) {
	clone_explicit :: proc(s: string, stderr_w: io.Writer, alloc: runtime.Allocator) -> (string, bool, bool, bool) {
		cp, err := strings.clone(s, alloc)
		if err != nil {
			_ = cfg_oom(stderr_w)
			return "", true, false, false
		}
		return cp, true, true, true
	}

	if o.no_config { return "", false, false, true }
	if o.config_file != "" { return clone_explicit(o.config_file, stderr_w, alloc) }
	if !allow_discover { return "", false, false, true }
	if ov, has_ov := env_config.?; has_ov {
		if ov != "" { return clone_explicit(ov, stderr_w, alloc) }
	} else if env_cfg, env_owned, has_env := env_lookup_fast("STURY_CONFIG", alloc); has_env {
		if env_cfg != "" {
			if env_owned { return env_cfg, true, true, true }
			return clone_explicit(env_cfg, stderr_w, alloc)
		}
		if env_owned { delete(env_cfg, alloc) }
	}

	// Use stack-buffered getcwd on startup so discovery avoids initializing core:os's 4 MiB temp arena.
	cwd_buf: [4096]u8 = ---
	cwd: string
	cwd_owned := false
	if start_dir == "" {
		if fast_cwd, fast_ok := cwd_into_buf(cwd_buf[:]); fast_ok && fast_cwd != "" {
			cwd = fast_cwd
		}
	}
	if cwd == "" {
		cwerr: runtime.Allocator_Error
		cwd, cwerr = ci_resolve_abs_clean(start_dir if start_dir != "" else ".", alloc)
		if cwerr != nil || cwd == "" {
			if cwd != "" { delete(cwd, alloc) }
			return "", false, false, true
		}
		cwd_owned = true
	}
	defer if cwd_owned { delete(cwd, alloc) }

	dir := cwd
	for {
		if probe_dir_entry(dir, "stury.toml", alloc) {
			full, cerr := strings.concatenate({dir, path_join_sep(dir), "stury.toml"}, alloc)
			if cerr != nil {
				_ = cfg_oom(stderr_w)
				return "", false, false, false
			}
			return full, false, true, true
		}
		if probe_dir_entry(dir, ".git", alloc) { return "", false, false, true }
		parent := os.dir(dir)
		if parent == "" || parent == dir { return "", false, false, true }
		dir = parent
	}
}

// Loads and validates a project config file into `cfg`.
// Returns `ok = false` on read, syntax, schema, or semantic errors (already printed to `stderr_w`).
@(private, optimization_mode = "favor_size")
project_config_load :: proc(
	cfg: ^Project_Config,
	o: ^Options,
	allow_discover: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	start_dir := "",
	env_config: Maybe(string) = nil,
) -> (ok: bool) {
	cfg^ = {}
	found_path, explicit, found, dok := discover_config_path(o, allow_discover, stderr_w, alloc, start_dir, env_config)
	if !dok { return false }
	if !found { return true }
	defer delete(found_path, alloc)
	return project_config_load_path(cfg, found_path, explicit, stderr_w, alloc)
}

@(private = "file", optimization_mode = "favor_size")
project_config_load_path :: proc(
	cfg: ^Project_Config,
	config_path: string,
	explicit: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (ok: bool) {
	f, oerr := os.open(config_path)
	if oerr != nil {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: config error: Could not open %s: %s\n", config_path, format_os_error(oerr))
		}
		return false
	}
	defer os.close(f)
	size_hint := 0
	if fi, ferr := os.fstat(f, alloc); ferr == nil {
		defer os.file_info_delete(fi, alloc)
		if fi.type != .Regular {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error: %s: config must be a regular file\n", config_path)
			}
			return false
		}
		if fi.size > 0 && u64(fi.size) > CONFIG_BUDGET.memory {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error: %s: Exceeds config size limit\n", config_path)
			}
			return false
		}
		if fi.size > 0 && fi.size <= i64(max(int)) {
			size_hint = int(fi.size)
		}
	}
	exceeded := false
	raw, rok := read_open_file_heap(f, config_path, size_hint, stderr_w, alloc, max_bytes = CONFIG_BUDGET.memory, budget_exceeded = &exceeded)
	if !rok {
		if exceeded && stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: config error: %s: Exceeds config size limit\n", config_path)
		}
		return false
	}
	defer delete(raw, alloc)
	return project_config_load_bytes_into(cfg, raw, config_path, explicit, stderr_w, alloc)
}

// Parses and validates a `stury.toml` configuration directly from in-memory bytes without probing disk.
@(optimization_mode = "favor_size")
check_config_bytes :: proc(raw: []u8, config_path: string, stderr_w: io.Writer, alloc := context.allocator) -> bool {
	cfg: Project_Config
	ok := project_config_load_bytes_into(&cfg, raw, config_path, true, stderr_w, alloc, skip_fs = true)
	project_config_destroy(&cfg)
	return ok
}

@(private = "file", optimization_mode = "favor_size")
project_config_load_bytes_into :: proc(
	cfg: ^Project_Config,
	raw: []u8,
	config_path: string,
	explicit: bool,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
	skip_fs := false,
) -> (ok: bool) {
	cfg^ = {}
	toml_spec := engine.spec_of_id(.Toml_1_1)
	doc, berr := engine.build(raw, toml_spec, {dups = .Refuse, budget = CONFIG_BUDGET}, alloc)
	if berr != nil {
		err_buf: [512]u8
		e, _ := engine.entry_of_spec(toml_spec)
		at, sent := tape.NO_BYTE, ""
		if f, is_f := berr.(tape.Fault); is_f && f.at != tape.NO_BYTE {
			at = f.at
			sent = fault_sentence(err_buf[:], f, raw, e.format)
		} else if ex, is_ex := berr.(tape.Exceeded); is_ex && ex.at != tape.NO_BYTE {
			at = ex.at
			sent = "Exceeds config size or nesting limit"
		}
		if at != tape.NO_BYTE && len(raw) > 0 {
			print_located_error(stderr_w, "stury: config error", config_path, raw, at, sent)
		} else {
			msg := tape.error_message(err_buf[:], berr, raw, e.format)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error (%s): %s\n", config_path, msg if msg != "" else "TOML parse error")
			}
		}
		return false
	}
	defer tape.destroy_document(&doc)

	m, mok := compile_config_model(alloc)
	if !mok { return cfg_oom(stderr_w) }
	defer model.destroy(&m)

	mem.dynamic_arena_init(&cfg.arena, alloc, alloc, block_size = 4096)
	cfg.arena_ready = true
	keep := false
	defer if !keep { project_config_destroy(cfg) }
	aa := mem.dynamic_arena_allocator(&cfg.arena)

	sink: model.Sink
	model.sink_init(&sink, alloc)
	defer model.destroy(&sink)

	cf: Config_File
	if lerr := model.load_document(&m, &doc, &cf, &sink, {dups = .Refuse, budget = CONFIG_BUDGET}, aa); lerr != nil {
		report_model_errors(stderr_w, config_path, raw, &doc, &sink, lerr, alloc)
		model.error_destroy(lerr, aa)
		return false
	}

	abs_path: string
	aperr: runtime.Allocator_Error
	if skip_fs { abs_path, aperr = filepath.clean(config_path, aa) } else { abs_path, aperr = ci_resolve_abs_clean(config_path, aa) }
	if aperr != nil { return cfg_oom(stderr_w) }
	raw_dir := filepath.dir(abs_path)
	if raw_dir == "" { raw_dir = "." }
	root_dir, rderr := ci_clean_slashes(raw_dir, aa)
	if rderr != nil { return cfg_oom(stderr_w) }

	lc := Config_Load_Ctx{
		path     = config_path,
		root_dir = root_dir,
		raw      = raw,
		doc      = &doc,
		stderr_w = stderr_w,
		aa       = aa,
		alloc    = alloc,
		skip_fs  = skip_fs,
	}

	cfg.loaded = true
	cfg.explicit = explicit
	cfg.path = abs_path
	cfg.root_dir = root_dir
	cfg.version = 1

	if !load_config_defaults(&lc, &m, &cf, &cfg.defaults) { return false }
	if !load_config_files(&lc, &m, &cf, &cfg.files) { return false }
	if !load_config_check(&lc, &m, &cf, &cfg.check) { return false }
	if !load_config_fmt(&lc, &m, &cf, &cfg.fmt) { return false }
	if !load_config_rules(&lc, &m, cf.rules, &cfg.rules, &cfg.filters) { return false }

	keep = true
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_compiled_read_opts :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), $T: typeid, src: ^Config_Read_Fields, set: model.Fields_Set, base_ptr: string, dst: ^Compiled_Read_Opts) -> bool {
	if model.was_set(m, T, set, "dups") { dst.has_dups, dst.dups = true, tape.Duplicates(src.dups) }
	if model.was_set(m, T, set, "yaml_schema") { dst.has_yaml_schema, dst.yaml_schema = true, src.yaml_schema }
	if model.was_set(m, T, set, "xml_arrays") { dst.has_xml_arrays, dst.xml_arrays = true, src.xml_arrays }
	if model.was_set(m, T, set, "unread_entities") { dst.has_unread_entities, dst.unread_entities = true, src.unread_entities }
	if model.was_set(m, T, set, "non_finite") { dst.has_non_finite, dst.non_finite = true, src.non_finite }
	if model.was_set(m, T, set, "infer") { dst.has_infer, dst.infer = true, src.infer }
	if model.was_set(m, T, set, "delimiter") {
		b, bok := validate_char_field(lc, base_ptr, "delimiter", src.delimiter)
		if !bok { return false }
		dst.has_delimiter, dst.delimiter = true, b
	}
	if model.was_set(m, T, set, "comment") {
		b, bok := validate_char_field(lc, base_ptr, "comment", src.comment)
		if !bok { return false }
		dst.has_comment, dst.comment = true, b
	}
	if model.was_set(m, T, set, "no_header") { dst.has_no_header, dst.no_header = true, src.no_header }
	if model.was_set(m, T, set, "ragged") { dst.has_ragged, dst.ragged = true, src.ragged }
	if model.was_set(m, T, set, "lazy_quotes") { dst.has_lazy_quotes, dst.lazy_quotes = true, src.lazy_quotes }
	if model.was_set(m, T, set, "encoding") { dst.has_encoding, dst.encoding = true, src.encoding }
	if model.was_set(m, T, set, "encoding_lossy") { dst.has_encoding_lossy, dst.encoding_lossy = true, src.encoding_lossy }
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_compiled_fmt_opts :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), $T: typeid, src: ^Config_Write_Fields, set: model.Fields_Set, base_ptr, layout_ctx: string, dst: ^Compiled_Fmt_Opts) -> bool {
	if model.was_set(m, T, set, "indent") { dst.has_indent, dst.indent = true, src.indent }
	if model.was_set(m, T, set, "tab") { dst.has_tab, dst.tab = true, src.tab }
	if model.was_set(m, T, set, "compact") { dst.has_compact, dst.compact = true, src.compact }
	if !validate_layout_combo(lc, base_ptr, layout_ctx, dst.has_indent, dst.has_tab, dst.tab, dst.has_compact, dst.compact) { return false }
	if model.was_set(m, T, set, "sort_keys") { dst.has_sort_keys, dst.sort_keys = true, src.sort_keys }
	if model.was_set(m, T, set, "ascii") { dst.has_ascii, dst.ascii = true, src.ascii }
	if model.was_set(m, T, set, "out_delimiter") {
		b, bok := validate_char_field(lc, base_ptr, "out_delimiter", src.out_delimiter)
		if !bok { return false }
		dst.has_out_delimiter, dst.out_delimiter = true, b
	}
	if model.was_set(m, T, set, "out_comment") {
		b, bok := validate_char_field(lc, base_ptr, "out_comment", src.out_comment)
		if !bok { return false }
		dst.has_out_comment, dst.out_comment = true, b
	}
	if model.was_set(m, T, set, "out_no_header") { dst.has_out_no_header, dst.out_no_header = true, src.out_no_header }
	if model.was_set(m, T, set, "crlf") { dst.has_crlf, dst.crlf = true, src.crlf }
	if model.was_set(m, T, set, "grow_header") { dst.has_grow_header, dst.grow_header = true, src.grow_header }
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_compiled_schema_opts :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), $T: typeid, src: ^Config_Check_Fields, set: model.Fields_Set, base_ptr: string, dst: ^Compiled_Schema_Opts) -> bool {
	if model.was_set(m, T, set, "schema_ref") {
		res_ref, rok := validate_schema_ref_field(lc, base_ptr, src.schema_ref)
		if !rok { return false }
		dst.has_schema_ref, dst.schema_ref = true, res_ref
	}
	if model.was_set(m, T, set, "schema_draft") { dst.has_schema_draft, dst.schema_draft = true, src.schema_draft }
	if model.was_set(m, T, set, "format_assert") { dst.has_format_assert, dst.format_assert = true, src.format_assert }
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_compiled_check_extra :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), $T: typeid, src: ^Config_Check_Fields, set: model.Fields_Set, base_ptr: string, dst: ^Compiled_Check_Opts) -> bool {
	if model.was_set(m, T, set, "redact") && len(src.redact) > 0 {
		if !validate_redact_list(lc, base_ptr, src.redact) { return false }
		dst.redact = src.redact
	}
	if model.was_set(m, T, set, "skip_bad") { dst.has_skip_bad, dst.skip_bad = true, src.skip_bad }
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_defaults :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cd: ^Compiled_Defaults) -> bool {
	if !model.was_set(m, Config_File, cf.set, "defaults") { return true }
	d := &cf.defaults
	if !load_compiled_read_opts(lc, m, Config_Defaults, &d.read, d.set, "/defaults", &cd.read) { return false }
	if model.was_set(m, Config_Defaults, d.set, "color") { cd.has_color, cd.color = true, d.color }
	if model.was_set(m, Config_Defaults, d.set, "lib_dirs") && len(d.lib_dirs) > 0 {
		dirs, derr := make([]string, len(d.lib_dirs), lc.aa)
		if derr != nil { return cfg_oom(lc.stderr_w) }
		for raw_ld, li in d.lib_dirs {
			if raw_ld == "" || strings.index_byte(raw_ld, 0) >= 0 {
				ptr := fmt.aprintf("/defaults/lib_dirs/%d", li, allocator = lc.alloc)
				print_config_error_at(lc, ptr, "lib_dirs entry must be a non-empty path")
				delete(ptr, lc.alloc)
				return false
			}
			res_ld, rlerr := resolve_config_rel_path(lc.root_dir, raw_ld, lc.aa, lc.skip_fs)
			if rlerr != nil { return cfg_oom(lc.stderr_w) }
			dirs[li] = res_ld
		}
		cd.lib_dirs = dirs
	}
	if model.was_set(m, Config_Defaults, d.set, "threads") { cd.has_threads, cd.threads = true, int(d.threads) }
	if model.was_set(m, Config_Defaults, d.set, "max_depth") { cd.has_max_depth, cd.max_depth = true, d.max_depth }
	if model.was_set(m, Config_Defaults, d.set, "max_memory") { cd.has_max_memory, cd.max_memory = true, d.max_memory }
	if model.was_set(m, Config_Defaults, d.set, "max_steps") { cd.has_max_steps, cd.max_steps = true, d.max_steps }
	if model.was_set(m, Config_Defaults, d.set, "max_nodes") { cd.has_max_nodes, cd.max_nodes = true, d.max_nodes }
	if model.was_set(m, Config_Defaults, d.set, "expansion_limit") { cd.has_expansion_limit, cd.expansion_limit = true, d.expansion_limit }
	if model.was_set(m, Config_Defaults, d.set, "sq_shadowing_keywords") { cd.has_sq_shadowing_keywords, cd.sq_shadowing_keywords = true, d.sq_shadowing_keywords }
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_files :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, out: ^Compiled_Files) -> bool {
	out.respect_gitignore = true
	if !model.was_set(m, Config_File, cf.set, "files") { return true }
	f := &cf.files
	if model.was_set(m, Config_Files, f.set, "include") {
		gl, gok := compile_glob_list(lc, f.include, "/files", "include")
		if !gok { return false }
		out.include, out.include_raw = gl, f.include
	}
	if model.was_set(m, Config_Files, f.set, "exclude") {
		gl, gok := compile_glob_list(lc, f.exclude, "/files", "exclude")
		if !gok { return false }
		out.exclude, out.exclude_raw = gl, f.exclude
	}
	if model.was_set(m, Config_Files, f.set, "respect_gitignore") {
		out.has_respect_gitignore, out.respect_gitignore = true, f.respect_gitignore
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_check :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cc: ^Compiled_Check) -> bool {
	if !model.was_set(m, Config_File, cf.set, "check") { return true }
	ck := &cf.check
	if model.was_set(m, Config_Check, ck.set, "report") { cc.has_report, cc.report = true, Report_Kind(ck.report) }
	if model.was_set(m, Config_Check, ck.set, "baseline") {
		res_bl, blok := validate_local_file_path(lc, "/check", "baseline", ck.baseline, must_exist = false)
		if !blok { return false }
		cc.has_baseline, cc.baseline, cc.baseline_raw = true, res_bl, ck.baseline
	}
	if model.was_set(m, Config_Check, ck.set, "max_errors") { cc.has_max_errors, cc.max_errors = true, int(ck.max_errors) }
	if !load_compiled_schema_opts(lc, m, Config_Check, &ck.check, ck.set, "/check", &cc.schema_opts) { return false }
	return load_compiled_check_extra(lc, m, Config_Check, &ck.check, ck.set, "/check", &cc.check_opts)
}

@(private = "file", optimization_mode = "favor_size")
load_config_fmt :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cfm: ^Compiled_Fmt) -> bool {
	if !model.was_set(m, Config_File, cf.set, "fmt") { return true }
	fm := &cf.fmt
	if !load_compiled_fmt_opts(lc, m, Config_Fmt, &fm.write, fm.set, "/fmt", "[fmt]", &cfm.fmt_opts) { return false }
	if model.was_set(m, Config_Fmt, fm.set, "report") { cfm.has_report, cfm.report = true, Report_Kind(fm.report) }
	return true
}

@(private = "file", rodata)
FILTER_RULE_DISALLOWED := [?]string{
	"dups", "yaml_schema", "xml_arrays", "unread_entities", "non_finite",
	"delimiter", "comment", "ragged", "lazy_quotes", "encoding", "encoding_lossy",
	"redact", "skip_bad",
	"indent", "tab", "compact", "sort_keys", "ascii",
	"out_delimiter", "out_comment", "out_no_header", "crlf", "grow_header",
	"sheet", "all_sheets", "header_row", "table", "range", "defined_name",
	"skip_hidden_sheets", "skip_hidden_rows", "skip_hidden_cols", "fill_merged",
	"merge_keys",
}

@(private = "file", optimization_mode = "favor_size")
load_filter_rule :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), r: ^Config_Rule, rule_index: int, base_ptr: string, cfl: ^Compiled_Filter) -> bool {
	cfl.rule_index = rule_index
	if !load_rule_globs(lc, m, r, base_ptr, &cfl.files, &cfl.exclude, &cfl.files_raw, &cfl.exclude_raw) { return false }
	if !model.was_set(m, Config_Rule, r.set, "schema") || r.schema == "" {
		print_config_error_field(lc, base_ptr, "schema", "filter rule (with lang) requires a non-empty schema path")
		return false
	}
	for bad in FILTER_RULE_DISALLOWED {
		if model.was_set(m, Config_Rule, r.set, bad) {
			print_config_error_field(lc, base_ptr, bad, "%s cannot be used in a filter rule (with lang)", bad)
			return false
		}
	}
	res_sc, sok := validate_local_file_path(lc, base_ptr, "schema", r.schema, must_exist = true)
	if !sok { return false }
	cfl.schema_path, cfl.schema_raw = res_sc, r.schema

	if !load_compiled_schema_opts(lc, m, Config_Rule, &r.check, r.set, base_ptr, &cfl.schema_opts) { return false }
	cfl.lang = r.lang
	if model.was_set(m, Config_Rule, r.set, "format") {
		sp, fr, ok_fmt := validate_format_field(lc, base_ptr, "format", r.format)
		if !ok_fmt { return false }
		cfl.has_format, cfl.format_spec, cfl.format_framing, cfl.format_name = true, sp, fr, r.format
	}
	if model.was_set(m, Config_Rule, r.set, "infer") { cfl.has_infer, cfl.infer = true, r.infer }
	if model.was_set(m, Config_Rule, r.set, "no_header") { cfl.has_no_header, cfl.no_header = true, r.no_header }
	if model.was_set(m, Config_Rule, r.set, "slurp") { cfl.has_slurp, cfl.slurp = true, r.slurp }
	if model.was_set(m, Config_Rule, r.set, "raw_input") { cfl.has_raw_input, cfl.raw_input = true, r.raw_input }
	if model.was_set(m, Config_Rule, r.set, "null_input") { cfl.has_null_input, cfl.null_input = true, r.null_input }
	if (cfl.lang == .Jsonpath || cfl.lang == .Sql) && cfl.raw_input {
		print_config_error_field(lc, base_ptr, "raw_input", "raw_input cannot be combined with lang = %q", FILTER_LANG_CHOICES[int(cfl.lang)])
		return false
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_rules :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), raw_rules: []Config_Rule, out_rules: ^[]Compiled_Rule, out_filters: ^[]Compiled_Filter) -> bool {
	if len(raw_rules) == 0 { return true }
	n_filters := 0
	for &r in raw_rules {
		if model.was_set(m, Config_Rule, r.set, "lang") { n_filters += 1 }
	}
	n_data := len(raw_rules) - n_filters
	rules_out: []Compiled_Rule
	filters_out: []Compiled_Filter
	if n_data > 0 {
		rerr: runtime.Allocator_Error
		rules_out, rerr = make([]Compiled_Rule, n_data, lc.aa)
		if rerr != nil { return cfg_oom(lc.stderr_w) }
	}
	if n_filters > 0 {
		ferr: runtime.Allocator_Error
		filters_out, ferr = make([]Compiled_Filter, n_filters, lc.aa)
		if ferr != nil { return cfg_oom(lc.stderr_w) }
	}
	di, fi := 0, 0
	any_prior_schema := false
	for &r, ri in raw_rules {
		base_ptr := fmt.aprintf("/rules/%d", ri, allocator = lc.alloc)
		defer delete(base_ptr, lc.alloc)

		if model.was_set(m, Config_Rule, r.set, "lang") {
			if !load_filter_rule(lc, m, &r, ri + 1, base_ptr, &filters_out[fi]) { return false }
			fi += 1
			continue
		}

		for fl_only in ([?]string{"slurp", "raw_input", "null_input"}) {
			if model.was_set(m, Config_Rule, r.set, fl_only) {
				print_config_error_field(lc, base_ptr, fl_only, "%s requires lang to be set on the rule", fl_only)
				return false
			}
		}

		cr := &rules_out[di]
		di += 1
		cr.rule_index = ri + 1

		if !load_rule_globs(lc, m, &r, base_ptr, &cr.files, &cr.exclude, &cr.files_raw, &cr.exclude_raw) { return false }
		if model.was_set(m, Config_Rule, r.set, "format") {
			sp, fr, ok_fmt := validate_format_field(lc, base_ptr, "format", r.format)
			if !ok_fmt { return false }
			cr.has_format, cr.format_name, cr.spec, cr.framing = true, r.format, sp, fr
		}
		if model.was_set(m, Config_Rule, r.set, "schema") {
			cr.has_schema, cr.schema_raw = true, r.schema
			if r.schema != "" {
				res_sc, sok := validate_local_file_path(lc, base_ptr, "schema", r.schema, must_exist = true)
				if !sok { return false }
				cr.schema_path = res_sc
				any_prior_schema = true
			}
		}
		if !load_compiled_schema_opts(lc, m, Config_Rule, &r.check, r.set, base_ptr, &cr.schema_opts) { return false }
		if !load_compiled_read_opts(lc, m, Config_Rule, &r.read, r.set, base_ptr, &cr.read) { return false }
		if !load_compiled_check_extra(lc, m, Config_Rule, &r.check, r.set, base_ptr, &cr.check_opts) { return false }
		if !load_compiled_fmt_opts(lc, m, Config_Rule, &r.write, r.set, base_ptr, "the same rule", &cr.fmt_opts) { return false }

		sel_cnt := 0
		Sel_Entry :: struct { field, val: string, sel: tape.Sheet_Selector }
		for se in ([?]Sel_Entry{
			{"sheet",        r.sheet,        .Sheet},
			{"table",        r.table,        .Table},
			{"range",        r.range,        .Range},
			{"defined_name", r.defined_name, .Defined_Name},
		}) {
			if !model.was_set(m, Config_Rule, r.set, se.field) { continue }
			if se.sel == .Range {
				if !engine.is_valid_a1_range(se.val) { print_config_error_field(lc, base_ptr, "range", "invalid A1 range syntax"); return false }
			} else if se.val == "" {
				print_config_error_field(lc, base_ptr, se.field, "%s must not be empty", se.field)
				return false
			}
			cr.has_sheet, cr.sheet, cr.sheet_selector = true, se.val, se.sel
			sel_cnt += 1
		}
		if model.was_set(m, Config_Rule, r.set, "all_sheets") {
			cr.has_all_sheets, cr.all_sheets = true, r.all_sheets
			if r.all_sheets { sel_cnt += 1 }
		}
		if sel_cnt > 1 {
			print_config_error_field(lc, base_ptr, "sheet", "sheet, table, range, defined_name, and all_sheets = true are mutually exclusive")
			return false
		}
		if model.was_set(m, Config_Rule, r.set, "header_row") { cr.has_header_row, cr.header_row = true, r.header_row }
		set_sf :: proc "contextless" (set_f, val_f: ^tape.Sheet_Flags, f: tape.Sheet_Flag, on: bool) {
			set_f^ += {f}
			if on { val_f^ += {f} }
		}
		if model.was_set(m, Config_Rule, r.set, "skip_hidden_sheets") { set_sf(&cr.sheet_flags_set, &cr.sheet_flags, .Skip_Hidden_Sheets, r.skip_hidden_sheets) }
		if model.was_set(m, Config_Rule, r.set, "skip_hidden_rows")   { set_sf(&cr.sheet_flags_set, &cr.sheet_flags, .Skip_Hidden_Rows,   r.skip_hidden_rows) }
		if model.was_set(m, Config_Rule, r.set, "skip_hidden_cols")   { set_sf(&cr.sheet_flags_set, &cr.sheet_flags, .Skip_Hidden_Cols,   r.skip_hidden_cols) }
		if model.was_set(m, Config_Rule, r.set, "fill_merged")        { set_sf(&cr.sheet_flags_set, &cr.sheet_flags, .Fill_Merged,        r.fill_merged) }
		if model.was_set(m, Config_Rule, r.set, "merge_keys") && len(r.merge_keys) > 0 {
			for ks, ki in r.merge_keys {
				kr, kerr := parse_single_key_rule(ks, lc.alloc)
				if kerr != "" {
					ptr := fmt.aprintf("%s/merge_keys/%d", base_ptr, ki, allocator = lc.alloc)
					print_config_error_at(lc, ptr, kerr)
					delete(ptr, lc.alloc)
					delete(kerr, lc.alloc)
					return false
				}
				if len(kr.at) > 0 { delete(kr.at, lc.alloc) }
			}
			cr.merge_keys = r.merge_keys
		}

		if cr.has_format {
			if fe, fe_ok := engine.entry_of_spec(cr.spec); fe_ok {
				has_dsv_only := cr.has_delimiter || cr.has_comment || cr.has_ragged || cr.has_lazy_quotes || cr.has_out_delimiter || cr.has_out_comment || cr.has_crlf || cr.has_grow_header
				has_sheet_dsv := cr.has_no_header || cr.has_out_no_header
				has_sheet_only := cr.has_sheet || cr.has_all_sheets || cr.has_header_row || cr.sheet_flags_set != {}
				bad_field, bad_subj, bad_kind := "", "", ""
				switch {
				case fe.family != .Yaml && cr.has_yaml_schema:
					bad_field, bad_subj, bad_kind = "yaml_schema", "yaml_schema", "YAML format"
				case fe.family != .Xml && (cr.has_xml_arrays || cr.has_unread_entities):
					bad_field = "xml_arrays" if cr.has_xml_arrays else "unread_entities"
					bad_subj, bad_kind = bad_field, "XML format"
				case fe.family != .Json && cr.has_non_finite:
					bad_field, bad_subj, bad_kind = "non_finite", "non_finite", "JSON format"
				case !fe.tabular && (has_dsv_only || (has_sheet_dsv && fe.family != .Sheet)):
					bad_field, bad_subj, bad_kind = "format", "DSV options", "CSV/TSV/Plain format"
				case fe.family != .Sheet && has_sheet_only:
					bad_field, bad_subj, bad_kind = "format", "spreadsheet options", "XLSX/ODS format"
				case fe.binary && ((cr.has_encoding && cr.encoding != .Auto) || (cr.has_encoding_lossy && cr.encoding_lossy)):
					bad_field = "encoding" if (cr.has_encoding && cr.encoding != .Auto) else "encoding_lossy"
					bad_subj, bad_kind = bad_field, "text formats, not binary"
				}
				if bad_field != "" {
					verb := "apply" if bad_field == "format" else "applies"
					if bad_kind == "text formats, not binary" {
						print_config_error_field(lc, base_ptr, bad_field, "%s applies only to text formats, not binary format %q", bad_subj, cr.format_name)
					} else {
						print_config_error_field(lc, base_ptr, bad_field, "%s %s only to %s, not format %q", bad_subj, verb, bad_kind, cr.format_name)
					}
					return false
				}
			}
		}
		if cr.has_xml_arrays && cr.xml_arrays == .Schema {
			cleared_here := cr.has_schema && cr.schema_path == ""
			if cleared_here || (!cr.has_schema && !any_prior_schema) {
				print_config_error_field(lc, base_ptr, "xml_arrays", "xml_arrays = \"schema\" requires a schema binding")
				return false
			}
		}
	}
	out_rules^ = rules_out
	out_filters^ = filters_out
	return true
}
