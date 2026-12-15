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
import "stury:lib/schema/schema"

@(private = "file", optimization_mode = "favor_size")
map_fmt_report :: proc "contextless" (r: Config_Fmt_Report) -> Report_Kind {
	switch r {
	case .Lines:  return .Lines
	case .Json:   return .Json
	case .Sarif:  return .Sarif
	case .Github: return .Github
	case .Gitlab: return .Gitlab
	case .Junit:  return .Junit
	}
	return .Lines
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
	cfg^ = {alloc = alloc}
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
	cfg^ = {alloc = alloc}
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
	cfg^ = {alloc = alloc}
	toml_spec := engine.spec_of_id(.Toml_1_1)
	doc, berr := engine.build(raw, toml_spec, {dups = .Refuse, budget = CONFIG_BUDGET}, alloc)
	if berr != nil {
		err_buf: [512]u8
		e, _ := engine.entry_of_spec(toml_spec)
		at, sent := tape.NO_BYTE, ""
		if f, is_f := berr.(tape.Fault); is_f && f.at != tape.NO_BYTE {
			at = f.at
			full := tape.error_message(err_buf[:], f, raw, e.format)
			sent = full
			if c1 := strings.index_byte(full, ':'); c1 >= 0 {
				rest := full[c1 + 1:]
				if c2 := strings.index_byte(rest, ':'); c2 >= 0 {
					if t := strings.trim_left_space(rest[c2 + 1:]); t != "" { sent = t }
				}
			}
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
	if !mok {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return false
	}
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

	resolve_path :: proc(path: string, skip_fs: bool, a: runtime.Allocator) -> (string, runtime.Allocator_Error) {
		if skip_fs {
			return filepath.clean(path, a)
		}
		return ci_resolve_abs_clean(path, a)
	}
	abs_path, aperr := resolve_path(config_path, skip_fs, aa)
	if aperr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return false
	}
	raw_dir := filepath.dir(abs_path)
	if raw_dir == "" { raw_dir = "." }
	root_dir, rderr := resolve_path(raw_dir, skip_fs, aa)
	if rderr != nil {
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return false
	}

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
	cfg.version = int(cf.version) if model.was_set(&m, Config_File, cf.set, "version") else 1
	if cfg.version != 1 {
		msg := fmt.aprintf("unsupported config version %d (expected 1)", cfg.version, allocator = alloc)
		print_config_error_at(&lc, "/version", msg)
		delete(msg, alloc)
		return false
	}

	if !load_config_defaults(&lc, &m, &cf, &cfg.defaults) { return false }
	if !load_config_files(&lc, &m, &cf, &cfg.files) { return false }
	if !load_config_check(&lc, &m, &cf, &cfg.check) { return false }
	if !load_config_fmt(&lc, &m, &cf, &cfg.fmt) { return false }
	if !load_config_rules(&lc, &m, cf.rules, &cfg.rules) { return false }
	if !load_config_filters(&lc, &m, cf.filters, &cfg.filters) { return false }

	keep = true
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_defaults :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cd: ^Compiled_Defaults) -> bool {
	if !model.was_set(m, Config_File, cf.set, "defaults") { return true }
	d := &cf.defaults
	if model.was_set(m, Config_Defaults, d.set, "dups") { cd.has_dups, cd.dups = true, tape.Duplicates(d.dups) }
	if model.was_set(m, Config_Defaults, d.set, "yaml_schema") { cd.has_yaml_schema, cd.yaml_schema = true, tape.Yaml_Dialect(d.yaml_schema) }
	if model.was_set(m, Config_Defaults, d.set, "xml_arrays") { cd.has_xml_arrays, cd.xml_arrays = true, tape.Xml_Arrays(d.xml_arrays) }
	if model.was_set(m, Config_Defaults, d.set, "unread_entities") { cd.has_unread_entities, cd.unread_entities = true, d.unread_entities }
	if model.was_set(m, Config_Defaults, d.set, "non_finite") { cd.has_non_finite, cd.non_finite = true, d.non_finite }
	if model.was_set(m, Config_Defaults, d.set, "infer") { cd.has_infer, cd.infer = true, d.infer }
	if model.was_set(m, Config_Defaults, d.set, "delimiter") {
		b, bok := validate_char_field(lc, "/defaults", "delimiter", d.delimiter)
		if !bok { return false }
		cd.has_delimiter, cd.delimiter = true, b
	}
	if model.was_set(m, Config_Defaults, d.set, "comment") {
		b, bok := validate_char_field(lc, "/defaults", "comment", d.comment)
		if !bok { return false }
		cd.has_comment, cd.comment = true, b
	}
	if model.was_set(m, Config_Defaults, d.set, "no_header") { cd.has_no_header, cd.no_header = true, d.no_header }
	if model.was_set(m, Config_Defaults, d.set, "ragged") { cd.has_ragged, cd.ragged = true, d.ragged }
	if model.was_set(m, Config_Defaults, d.set, "lazy_quotes") { cd.has_lazy_quotes, cd.lazy_quotes = true, d.lazy_quotes }
	if model.was_set(m, Config_Defaults, d.set, "encoding") { cd.has_encoding, cd.encoding = true, engine.Encoding(d.encoding) }
	if model.was_set(m, Config_Defaults, d.set, "encoding_lossy") { cd.has_encoding_lossy, cd.encoding_lossy = true, d.encoding_lossy }
	if model.was_set(m, Config_Defaults, d.set, "color") { cd.has_color, cd.color = true, Color_Mode(d.color) }
	if model.was_set(m, Config_Defaults, d.set, "lib_dirs") && len(d.lib_dirs) > 0 {
		dirs, derr := make([]string, len(d.lib_dirs), lc.aa)
		if derr != nil {
			if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
			return false
		}
		for raw_ld, li in d.lib_dirs {
			if raw_ld == "" || strings.index_byte(raw_ld, 0) >= 0 {
				ptr := fmt.aprintf("/defaults/lib_dirs/%d", li, allocator = lc.alloc)
				print_config_error_at(lc, ptr, "lib_dirs entry must be a non-empty path")
				delete(ptr, lc.alloc)
				return false
			}
			res_ld, rlerr := resolve_config_rel_path(lc.root_dir, raw_ld, lc.aa, lc.skip_fs)
			if rlerr != nil {
				if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
				return false
			}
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
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_files :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, out: ^Compiled_Files) -> bool {
	out.respect_gitignore = true
	if !model.was_set(m, Config_File, cf.set, "files") { return true }
	f := &cf.files
	if model.was_set(m, Config_Files, f.set, "include") {
		gl, rc, gok := compile_glob_list(lc, f.include, "/files/include")
		if !gok { return false }
		out.include, out.include_raw = gl, rc
	}
	if model.was_set(m, Config_Files, f.set, "exclude") {
		gl, rc, gok := compile_glob_list(lc, f.exclude, "/files/exclude")
		if !gok { return false }
		out.exclude, out.exclude_raw = gl, rc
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
		if ck.baseline == "" || strings.index_byte(ck.baseline, 0) >= 0 {
			print_config_error_field(lc, "/check", "baseline", "baseline path must be a non-empty local file path")
			return false
		}
		if is_remote_schema_uri(ck.baseline) {
			print_config_error_field(lc, "/check", "baseline", "baseline must be a local file path, not a URI")
			return false
		}
		res_bl, blerr := resolve_config_rel_path(lc.root_dir, ck.baseline, lc.aa, lc.skip_fs)
		if blerr != nil {
			if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
			return false
		}
		if !lc.skip_fs && os.is_dir(res_bl) {
			msg := fmt.aprintf("baseline %q resolves to a directory (%s)", ck.baseline, res_bl, allocator = lc.alloc)
			print_config_error_field(lc, "/check", "baseline", msg)
			delete(msg, lc.alloc)
			return false
		}
		cc.has_baseline, cc.baseline, cc.baseline_raw = true, res_bl, ck.baseline
	}
	if model.was_set(m, Config_Check, ck.set, "max_errors") { cc.has_max_errors, cc.max_errors = true, int(ck.max_errors) }
	if model.was_set(m, Config_Check, ck.set, "schema_ref") {
		res_ref, rok := validate_schema_ref_field(lc, "/check", ck.schema_ref)
		if !rok { return false }
		cc.has_schema_ref, cc.schema_ref = true, res_ref
	}
	if model.was_set(m, Config_Check, ck.set, "schema_draft") { cc.has_schema_draft, cc.schema_draft = true, schema.Draft(ck.schema_draft) }
	if model.was_set(m, Config_Check, ck.set, "format_assert") { cc.has_format_assert, cc.format_assert = true, ck.format_assert }
	if model.was_set(m, Config_Check, ck.set, "redact") && len(ck.redact) > 0 {
		if !validate_redact_list(lc, "/check", ck.redact) { return false }
		cc.redact = ck.redact
	}
	if model.was_set(m, Config_Check, ck.set, "skip_bad") { cc.has_skip_bad, cc.skip_bad = true, ck.skip_bad }
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_fmt :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), cf: ^Config_File, cfm: ^Compiled_Fmt) -> bool {
	if !model.was_set(m, Config_File, cf.set, "fmt") { return true }
	fm := &cf.fmt
	if model.was_set(m, Config_Fmt, fm.set, "indent") { cfm.has_indent, cfm.indent = true, fm.indent }
	if model.was_set(m, Config_Fmt, fm.set, "tab") { cfm.has_tab, cfm.tab = true, fm.tab }
	if model.was_set(m, Config_Fmt, fm.set, "compact") { cfm.has_compact, cfm.compact = true, fm.compact }
	if !validate_layout_combo(lc, "/fmt", "[fmt]", cfm.has_indent, cfm.has_tab, cfm.tab, cfm.has_compact, cfm.compact) { return false }
	if model.was_set(m, Config_Fmt, fm.set, "sort_keys") { cfm.has_sort_keys, cfm.sort_keys = true, fm.sort_keys }
	if model.was_set(m, Config_Fmt, fm.set, "ascii") { cfm.has_ascii, cfm.ascii = true, fm.ascii }
	if model.was_set(m, Config_Fmt, fm.set, "out_delimiter") {
		b, bok := validate_char_field(lc, "/fmt", "out_delimiter", fm.out_delimiter)
		if !bok { return false }
		cfm.has_out_delimiter, cfm.out_delimiter = true, b
	}
	if model.was_set(m, Config_Fmt, fm.set, "out_comment") {
		b, bok := validate_char_field(lc, "/fmt", "out_comment", fm.out_comment)
		if !bok { return false }
		cfm.has_out_comment, cfm.out_comment = true, b
	}
	if model.was_set(m, Config_Fmt, fm.set, "out_no_header") { cfm.has_out_no_header, cfm.out_no_header = true, fm.out_no_header }
	if model.was_set(m, Config_Fmt, fm.set, "crlf") { cfm.has_crlf, cfm.crlf = true, fm.crlf }
	if model.was_set(m, Config_Fmt, fm.set, "grow_header") { cfm.has_grow_header, cfm.grow_header = true, fm.grow_header }
	if model.was_set(m, Config_Fmt, fm.set, "report") { cfm.has_report, cfm.report = true, map_fmt_report(fm.report) }
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_rules :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), raw_rules: []Config_Rule, out: ^[]Compiled_Rule) -> bool {
	if len(raw_rules) == 0 { return true }
	rules_out, rerr := make([]Compiled_Rule, len(raw_rules), lc.aa)
	if rerr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return false
	}
	any_prior_schema := false
	for &r, ri in raw_rules {
		cr := &rules_out[ri]
		base_ptr := fmt.aprintf("/rules/%d", ri, allocator = lc.alloc)
		defer delete(base_ptr, lc.alloc)

		files_ptr := fmt.aprintf("%s/files", base_ptr, allocator = lc.alloc)
		fgl, frc, fok := compile_glob_list(lc, r.files, files_ptr)
		delete(files_ptr, lc.alloc)
		if !fok { return false }
		cr.files, cr.files_raw = fgl, frc

		if model.was_set(m, Config_Rule, r.set, "exclude") {
			ex_ptr := fmt.aprintf("%s/exclude", base_ptr, allocator = lc.alloc)
			egl, erc, eok := compile_glob_list(lc, r.exclude, ex_ptr)
			delete(ex_ptr, lc.alloc)
			if !eok { return false }
			cr.exclude, cr.exclude_raw = egl, erc
		}
		if model.was_set(m, Config_Rule, r.set, "format") {
			sp, fr, ok_fmt := validate_format_field(lc, base_ptr, "format", r.format)
			if !ok_fmt { return false }
			cr.has_format, cr.format_name, cr.spec, cr.framing = true, r.format, sp, fr
		}
		if model.was_set(m, Config_Rule, r.set, "schema") {
			cr.has_schema, cr.schema_raw = true, r.schema
			if r.schema != "" {
				res_sc, sok := validate_schema_path_field(lc, base_ptr, r.schema)
				if !sok { return false }
				cr.schema_path = res_sc
				any_prior_schema = true
			}
		}
		if model.was_set(m, Config_Rule, r.set, "schema_ref") {
			res_ref, rok := validate_schema_ref_field(lc, base_ptr, r.schema_ref)
			if !rok { return false }
			cr.has_schema_ref, cr.schema_ref = true, res_ref
		}
		if model.was_set(m, Config_Rule, r.set, "schema_draft") { cr.has_schema_draft, cr.schema_draft = true, schema.Draft(r.schema_draft) }
		if model.was_set(m, Config_Rule, r.set, "format_assert") { cr.has_format_assert, cr.format_assert = true, r.format_assert }
		if model.was_set(m, Config_Rule, r.set, "dups") { cr.has_dups, cr.dups = true, tape.Duplicates(r.dups) }
		if model.was_set(m, Config_Rule, r.set, "yaml_schema") { cr.has_yaml_schema, cr.yaml_schema = true, tape.Yaml_Dialect(r.yaml_schema) }
		if model.was_set(m, Config_Rule, r.set, "xml_arrays") { cr.has_xml_arrays, cr.xml_arrays = true, tape.Xml_Arrays(r.xml_arrays) }
		if model.was_set(m, Config_Rule, r.set, "unread_entities") { cr.has_unread_entities, cr.unread_entities = true, r.unread_entities }
		if model.was_set(m, Config_Rule, r.set, "non_finite") { cr.has_non_finite, cr.non_finite = true, r.non_finite }
		if model.was_set(m, Config_Rule, r.set, "infer") { cr.has_infer, cr.infer = true, r.infer }
		if model.was_set(m, Config_Rule, r.set, "delimiter") {
			b, bok := validate_char_field(lc, base_ptr, "delimiter", r.delimiter)
			if !bok { return false }
			cr.has_delimiter, cr.delimiter = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "comment") {
			b, bok := validate_char_field(lc, base_ptr, "comment", r.comment)
			if !bok { return false }
			cr.has_comment, cr.comment = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "no_header") { cr.has_no_header, cr.no_header = true, r.no_header }
		if model.was_set(m, Config_Rule, r.set, "ragged") { cr.has_ragged, cr.ragged = true, r.ragged }
		if model.was_set(m, Config_Rule, r.set, "lazy_quotes") { cr.has_lazy_quotes, cr.lazy_quotes = true, r.lazy_quotes }
		if model.was_set(m, Config_Rule, r.set, "encoding") { cr.has_encoding, cr.encoding = true, engine.Encoding(r.encoding) }
		if model.was_set(m, Config_Rule, r.set, "encoding_lossy") { cr.has_encoding_lossy, cr.encoding_lossy = true, r.encoding_lossy }
		if model.was_set(m, Config_Rule, r.set, "redact") && len(r.redact) > 0 {
			if !validate_redact_list(lc, base_ptr, r.redact) { return false }
			cr.redact = r.redact
		}
		if model.was_set(m, Config_Rule, r.set, "skip_bad") { cr.has_skip_bad, cr.skip_bad = true, r.skip_bad }
		if model.was_set(m, Config_Rule, r.set, "indent") { cr.has_indent, cr.indent = true, r.indent }
		if model.was_set(m, Config_Rule, r.set, "tab") { cr.has_tab, cr.tab = true, r.tab }
		if model.was_set(m, Config_Rule, r.set, "compact") { cr.has_compact, cr.compact = true, r.compact }
		if !validate_layout_combo(lc, base_ptr, "the same rule", cr.has_indent, cr.has_tab, cr.tab, cr.has_compact, cr.compact) { return false }
		if model.was_set(m, Config_Rule, r.set, "sort_keys") { cr.has_sort_keys, cr.sort_keys = true, r.sort_keys }
		if model.was_set(m, Config_Rule, r.set, "ascii") { cr.has_ascii, cr.ascii = true, r.ascii }
		if model.was_set(m, Config_Rule, r.set, "out_delimiter") {
			b, bok := validate_char_field(lc, base_ptr, "out_delimiter", r.out_delimiter)
			if !bok { return false }
			cr.has_out_delimiter, cr.out_delimiter = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "out_comment") {
			b, bok := validate_char_field(lc, base_ptr, "out_comment", r.out_comment)
			if !bok { return false }
			cr.has_out_comment, cr.out_comment = true, b
		}
		if model.was_set(m, Config_Rule, r.set, "out_no_header") { cr.has_out_no_header, cr.out_no_header = true, r.out_no_header }
		if model.was_set(m, Config_Rule, r.set, "crlf") { cr.has_crlf, cr.crlf = true, r.crlf }
		if model.was_set(m, Config_Rule, r.set, "grow_header") { cr.has_grow_header, cr.grow_header = true, r.grow_header }

		sel_cnt := 0
		if model.was_set(m, Config_Rule, r.set, "sheet") {
			if r.sheet == "" { print_config_error_field(lc, base_ptr, "sheet", "sheet must not be empty"); return false }
			cr.has_sheet, cr.sheet, cr.sheet_selector = true, r.sheet, .Sheet
			sel_cnt += 1
		}
		if model.was_set(m, Config_Rule, r.set, "table") {
			if r.table == "" { print_config_error_field(lc, base_ptr, "table", "table must not be empty"); return false }
			cr.has_sheet, cr.sheet, cr.sheet_selector = true, r.table, .Table
			sel_cnt += 1
		}
		if model.was_set(m, Config_Rule, r.set, "range") {
			if !engine.is_valid_a1_range(r.range) { print_config_error_field(lc, base_ptr, "range", "invalid A1 range syntax"); return false }
			cr.has_sheet, cr.sheet, cr.sheet_selector = true, r.range, .Range
			sel_cnt += 1
		}
		if model.was_set(m, Config_Rule, r.set, "defined_name") {
			if r.defined_name == "" { print_config_error_field(lc, base_ptr, "defined_name", "defined_name must not be empty"); return false }
			cr.has_sheet, cr.sheet, cr.sheet_selector = true, r.defined_name, .Defined_Name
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
		if model.was_set(m, Config_Rule, r.set, "skip_hidden_sheets") { cr.has_skip_hidden_sheets, cr.skip_hidden_sheets = true, r.skip_hidden_sheets }
		if model.was_set(m, Config_Rule, r.set, "skip_hidden_rows") { cr.has_skip_hidden_rows, cr.skip_hidden_rows = true, r.skip_hidden_rows }
		if model.was_set(m, Config_Rule, r.set, "skip_hidden_cols") { cr.has_skip_hidden_cols, cr.skip_hidden_cols = true, r.skip_hidden_cols }
		if model.was_set(m, Config_Rule, r.set, "fill_merged") { cr.has_fill_merged, cr.fill_merged = true, r.fill_merged }

		if cr.has_format {
			if fe, fe_ok := engine.entry_of_spec(cr.spec); fe_ok {
				if fe.family != .Yaml && cr.has_yaml_schema {
					bad_k := "yaml_schema"
					msg := fmt.aprintf("%s applies only to YAML format, not format %q", bad_k, cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, bad_k, msg)
					delete(msg, lc.alloc)
					return false
				}
				if fe.family != .Xml && (cr.has_xml_arrays || cr.has_unread_entities) {
					bad_k := "xml_arrays" if cr.has_xml_arrays else "unread_entities"
					msg := fmt.aprintf("%s applies only to XML format, not format %q", bad_k, cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, bad_k, msg)
					delete(msg, lc.alloc)
					return false
				}
				if fe.family != .Json && cr.has_non_finite {
					msg := fmt.aprintf("non_finite applies only to JSON format, not format %q", cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, "non_finite", msg)
					delete(msg, lc.alloc)
					return false
				}
				has_dsv_only := cr.has_delimiter || cr.has_comment || cr.has_ragged || cr.has_lazy_quotes || cr.has_out_delimiter || cr.has_out_comment || cr.has_crlf || cr.has_grow_header
				has_sheet_dsv := cr.has_no_header || cr.has_out_no_header
				if !fe.tabular && (has_dsv_only || (has_sheet_dsv && fe.family != .Sheet)) {
					msg := fmt.aprintf("DSV options apply only to CSV/TSV/Plain format, not format %q", cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, "format", msg)
					delete(msg, lc.alloc)
					return false
				}
				has_sheet_only := cr.has_sheet || cr.has_all_sheets || cr.has_header_row || cr.has_skip_hidden_sheets || cr.has_skip_hidden_rows || cr.has_skip_hidden_cols || cr.has_fill_merged
				if fe.family != .Sheet && has_sheet_only {
					msg := fmt.aprintf("spreadsheet options apply only to XLSX/ODS format, not format %q", cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, "format", msg)
					delete(msg, lc.alloc)
					return false
				}
				if fe.binary && ((cr.has_encoding && cr.encoding != .Auto) || (cr.has_encoding_lossy && cr.encoding_lossy)) {
					bad_k := "encoding" if (cr.has_encoding && cr.encoding != .Auto) else "encoding_lossy"
					msg := fmt.aprintf("%s applies only to text formats, not binary format %q", bad_k, cr.format_name, allocator = lc.alloc)
					print_config_error_field(lc, base_ptr, bad_k, msg)
					delete(msg, lc.alloc)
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
	out^ = rules_out
	return true
}

@(private = "file", optimization_mode = "favor_size")
load_config_filters :: proc(lc: ^Config_Load_Ctx, m: ^model.Model(Config_File), raw_filters: []Config_Filter, out: ^[]Compiled_Filter) -> bool {
	if len(raw_filters) == 0 { return true }
	filters_out, ferr := make([]Compiled_Filter, len(raw_filters), lc.aa)
	if ferr != nil {
		if lc.stderr_w.procedure != nil { fmt.wprintln(lc.stderr_w, "stury: error: out of memory") }
		return false
	}
	for &fl, fi in raw_filters {
		cfl := &filters_out[fi]
		base_ptr := fmt.aprintf("/filters/%d", fi, allocator = lc.alloc)
		defer delete(base_ptr, lc.alloc)

		files_ptr := fmt.aprintf("%s/files", base_ptr, allocator = lc.alloc)
		fgl, frc, fok := compile_glob_list(lc, fl.files, files_ptr)
		delete(files_ptr, lc.alloc)
		if !fok { return false }
		cfl.files, cfl.files_raw = fgl, frc

		if model.was_set(m, Config_Filter, fl.set, "exclude") {
			ex_ptr := fmt.aprintf("%s/exclude", base_ptr, allocator = lc.alloc)
			egl, erc, eok := compile_glob_list(lc, fl.exclude, ex_ptr)
			delete(ex_ptr, lc.alloc)
			if !eok { return false }
			cfl.exclude, cfl.exclude_raw = egl, erc
		}
		res_sc, sok := validate_schema_path_field(lc, base_ptr, fl.schema)
		if !sok { return false }
		cfl.schema_path, cfl.schema_raw = res_sc, fl.schema

		if model.was_set(m, Config_Filter, fl.set, "schema_ref") {
			res_ref, rok := validate_schema_ref_field(lc, base_ptr, fl.schema_ref)
			if !rok { return false }
			cfl.has_schema_ref, cfl.schema_ref = true, res_ref
		}
		if model.was_set(m, Config_Filter, fl.set, "schema_draft") { cfl.has_schema_draft, cfl.schema_draft = true, schema.Draft(fl.schema_draft) }
		if model.was_set(m, Config_Filter, fl.set, "format_assert") { cfl.has_format_assert, cfl.format_assert = true, fl.format_assert }
		if model.was_set(m, Config_Filter, fl.set, "lang") { cfl.lang = fl.lang }
		if model.was_set(m, Config_Filter, fl.set, "from") {
			sp, fr, ok_fmt := validate_format_field(lc, base_ptr, "from", fl.from)
			if !ok_fmt { return false }
			cfl.has_from, cfl.from_spec, cfl.from_framing = true, sp, fr
		}
		if model.was_set(m, Config_Filter, fl.set, "infer") { cfl.has_infer, cfl.infer = true, fl.infer }
		if model.was_set(m, Config_Filter, fl.set, "no_header") { cfl.has_no_header, cfl.no_header = true, fl.no_header }
		if model.was_set(m, Config_Filter, fl.set, "slurp") { cfl.has_slurp, cfl.slurp = true, fl.slurp }
		if model.was_set(m, Config_Filter, fl.set, "raw_input") { cfl.has_raw_input, cfl.raw_input = true, fl.raw_input }
		if model.was_set(m, Config_Filter, fl.set, "null_input") { cfl.has_null_input, cfl.null_input = true, fl.null_input }
		if cfl.lang == .Jsonpath {
			if cfl.slurp {
				print_config_error_field(lc, base_ptr, "slurp", "slurp cannot be combined with lang = \"jsonpath\"")
				return false
			}
			if cfl.raw_input {
				print_config_error_field(lc, base_ptr, "raw_input", "raw_input cannot be combined with lang = \"jsonpath\"")
				return false
			}
			if cfl.null_input {
				print_config_error_field(lc, base_ptr, "null_input", "null_input cannot be combined with lang = \"jsonpath\"")
				return false
			}
		} else if cfl.lang == .Sql && cfl.raw_input {
			print_config_error_field(lc, base_ptr, "raw_input", "raw_input cannot be combined with lang = \"sql\"")
			return false
		}
	}
	out^ = filters_out
	return true
}
