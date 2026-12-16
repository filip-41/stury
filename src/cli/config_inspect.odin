package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"

// Explain and `stury config` introspection.

@(private, optimization_mode = "favor_size")
explain_print_config_header :: proc(stderr_w: io.Writer, cfg: ^Project_Config) {
	if stderr_w.procedure == nil { return }
	if cfg != nil && cfg.loaded {
		fmt.wprintf(stderr_w, "config: %s (root: %s)\n", cfg.path, cfg.root_dir)
	} else {
		fmt.wprintln(stderr_w, "config: none")
	}
}

@(private, optimization_mode = "favor_size")
explain_print_file_policy :: proc(stderr_w: io.Writer, path: string, fp: ^File_Policy, for_fmt: bool) {
	if stderr_w.procedure == nil { return }
	disp := "<stdin>" if path == "-" else path
	fmt_name := "json"
	if e, ok := engine.entry_of_spec(fp.spec); ok && e.name != "" {
		fmt_name = e.name
	}
	fmt.wprintf(stderr_w, "%s: format=%s", disp, fmt_name)
	fo := &fp.opts
	if fo.yaml_schema_set {
		ys := YAML_SCHEMA_CHOICES[int(fo.yaml_schema)] if int(fo.yaml_schema) < len(YAML_SCHEMA_CHOICES) else "core"
		fmt.wprintf(stderr_w, ", yaml_schema=%s", ys)
	}
	if fo.xml_arrays != .Auto {
		xa := XML_ARRAYS_CHOICES[int(fo.xml_arrays)] if int(fo.xml_arrays) < len(XML_ARRAYS_CHOICES) else "auto"
		fmt.wprintf(stderr_w, ", xml_arrays=%s", xa)
	}
	if fp.schema_display != "" {
		fmt.wprintf(stderr_w, ", schema=%s", fp.schema_display)
	} else if !for_fmt {
		fmt.wprint(stderr_w, ", schema=none")
	}
	if fo.dups != .Default {
		ds := DUPS_CHOICES[int(fo.dups)] if int(fo.dups) < len(DUPS_CHOICES) else "default"
		fmt.wprintf(stderr_w, ", dups=%s", ds)
	}
	if fo.encoding != .Auto {
		fmt.wprintf(stderr_w, ", encoding=%s", engine.encoding_name(fo.encoding))
	}
	if for_fmt {
		if fo.compact {
			fmt.wprint(stderr_w, ", compact=true")
		} else if fo.tab {
			fmt.wprint(stderr_w, ", tab=true")
		} else {
			fmt.wprintf(stderr_w, ", indent=%d", fo.indent)
		}
		if fo.sort_keys {
			fmt.wprint(stderr_w, ", sort_keys=true")
		}
	}
	if len(fp.matched_rules) > 0 {
		fmt.wprint(stderr_w, " (rules ")
		for rnum, i in fp.matched_rules {
			if i > 0 { fmt.wprint(stderr_w, ", ") }
			fmt.wprintf(stderr_w, "#%d", rnum)
		}
		fmt.wprint(stderr_w, ")")
	}
	fmt.wprint(stderr_w, "\n")
}

@(private = "file")
CONFIG_INIT_TEMPLATE :: `version = 1

[defaults]
# dups = "refuse"
# yaml_schema = "core"
# color = "auto"

[files]
respect_gitignore = true
# include = ["**/*.json", "**/*.yaml", "**/*.toml"]
# exclude = ["vendor/**"]

[check]
# report = "lines"
# schema_draft = "2020-12"

[fmt]
indent = 2
# sort_keys = false

# [[rules]]
# files = ["configs/**/*.json"]
# schema = "schemas/config.schema.json"
`

@(private = "file", optimization_mode = "favor_size")
write_config_stdout :: proc(stdout_w, stderr_w: io.Writer, rctx: ^Run_Ctx, data: []u8, nl := false) -> int {
	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, nil, rctx)
	ok := out_stream_bytes_nl(&osink, data) if nl else out_stream_bytes(&osink, data)
	if !ok || !out_stream_flush(&osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_OK
}

@(private, optimization_mode = "favor_size")
run_config :: proc(
	o: ^Options,
	stdout_w, stderr_w: io.Writer,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
	config_cwd := "",
) -> int {
	if o.config_action == .Schema {
		schema_bytes, ok := config_schema_json(alloc)
		if !ok {
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: config error: failed to generate stury.toml JSON Schema")
			}
			return EXIT_RUNTIME
		}
		defer delete(schema_bytes, alloc)
		return write_config_stdout(stdout_w, stderr_w, rctx, schema_bytes, nl = true)
	}
	if o.config_action == .Init {
		if o.output_file != "" {
			return write_config_stdout(stdout_w, stderr_w, rctx, transmute([]u8)string(CONFIG_INIT_TEMPLATE))
		}
		dir := config_cwd if config_cwd != "" else "."
		sep := path_join_sep(dir)
		target := "stury.toml" if dir == "." else strings.concatenate({dir, sep, "stury.toml"}, alloc)
		defer if dir != "." { delete(target, alloc) }
		if os.exists(target) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error: %s already exists\n", target)
			}
			return EXIT_USAGE
		}
		if !write_atomic_artifact(target, transmute([]u8)string(CONFIG_INIT_TEMPLATE), ".stury-out-", "output file", stderr_w, alloc) {
			return EXIT_USAGE
		}
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "created %s\n", target)
		}
		return EXIT_OK
	}

	cfg := o.project_config
	loaded := cfg != nil && cfg.loaded
	if o.check {
		if !loaded {
			if stderr_w.procedure != nil {
				fmt.wprintln(stderr_w, "stury: config error: no stury.toml found")
			}
			return EXIT_USAGE
		}
		if cfg.check.has_baseline && !os.exists(cfg.check.baseline) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error: baseline file %q not found (resolved to %s)\n", cfg.check.baseline_raw, cfg.check.baseline)
			}
			return EXIT_USAGE
		}
		cache: Schema_Cache
		schema_cache_init(&cache, alloc)
		defer schema_cache_destroy(&cache)
		base_ro := o^
		apply_compiled_schema_opts(&base_ro, &cfg.check.schema_opts, {})
		for &r in cfg.rules {
			if !r.has_schema || r.schema_path == "" { continue }
			ro := base_ro
			if r.has_dups { ro.dups = r.dups }
			if r.has_yaml_schema { ro.yaml_schema, ro.yaml_schema_set = r.yaml_schema, true }
			apply_compiled_schema_opts(&ro, &r.schema_opts, {})
			if _, ok := schema_cache_get(&cache, &ro, r.schema_path, stderr_w); !ok { return EXIT_USAGE }
		}
		for &fl in cfg.filters {
			ro := base_ro
			apply_compiled_schema_opts(&ro, &fl.schema_opts, {})
			if _, ok := schema_cache_get(&cache, &ro, fl.schema_path, stderr_w); !ok { return EXIT_USAGE }
		}
		return EXIT_OK
	}

	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)
	if o.config_json { write_config_json(&sb, cfg) } else { write_config_text(&sb, cfg) }
	return write_config_stdout(stdout_w, stderr_w, rctx, transmute([]u8)strings.to_string(sb))
}

@(private = "file", optimization_mode = "favor_size")
format_cfg_byte :: proc(b: u8, buf: ^[2]u8) -> string {
	switch b {
	case '\t': return `\t`
	case '\r': return `\r`
	case '\n': return `\n`
	}
	buf[0] = b
	return string(buf[:1])
}

@(private = "file", optimization_mode = "favor_size")
sheet_selector_key :: proc "contextless" (sel: tape.Sheet_Selector) -> string {
	switch sel {
	case .Sheet:        return "sheet"
	case .Table:        return "table"
	case .Range:        return "range"
	case .Defined_Name: return "defined_name"
	}
	return "sheet"
}

@(private = "file")
Cfg_Emit_Mode :: enum u8 {
	Text_Lines,
	Text_Inline,
	Json,
}

@(private = "file")
Cfg_Emitter :: struct {
	sb:     ^strings.Builder,
	mode:   Cfg_Emit_Mode,
	prefix: string,
	first:  bool,
}

@(private = "file", optimization_mode = "favor_size")
cfg_emit_key :: proc(em: ^Cfg_Emitter, k: string) {
	switch em.mode {
	case .Text_Lines:
		fmt.sbprintf(em.sb, "%s%s: ", em.prefix, k)
	case .Text_Inline:
		if !em.first { strings.write_byte(em.sb, ' ') }
		em.first = false
		fmt.sbprintf(em.sb, "%s=", k)
	case .Json:
		if !em.first { strings.write_string(em.sb, ", ") }
		em.first = false
		write_json_escaped_string(em.sb, k)
		strings.write_string(em.sb, ": ")
	}
}

@(private = "file", optimization_mode = "favor_size")
cfg_emit_str :: proc(em: ^Cfg_Emitter, k, v: string, quote_inline := false) {
	cfg_emit_key(em, k)
	if em.mode == .Json {
		write_json_escaped_string(em.sb, v)
	} else if em.mode == .Text_Inline && quote_inline {
		fmt.sbprintf(em.sb, "%q", v)
	} else {
		strings.write_string(em.sb, v)
	}
	if em.mode == .Text_Lines { strings.write_byte(em.sb, '\n') }
}

@(private = "file", optimization_mode = "favor_size")
cfg_emit_bool :: proc(em: ^Cfg_Emitter, k: string, v: bool) {
	cfg_emit_key(em, k)
	strings.write_string(em.sb, "true" if v else "false")
	if em.mode == .Text_Lines { strings.write_byte(em.sb, '\n') }
}

@(private = "file", optimization_mode = "favor_size")
cfg_emit_u64 :: proc(em: ^Cfg_Emitter, k: string, v: u64) {
	cfg_emit_key(em, k)
	fmt.sbprintf(em.sb, "%d", v)
	if em.mode == .Text_Lines { strings.write_byte(em.sb, '\n') }
}

@(private = "file", optimization_mode = "favor_size")
cfg_emit_str_list :: proc(em: ^Cfg_Emitter, k: string, items: []string) {
	cfg_emit_key(em, k)
	if em.mode == .Json {
		cfg_write_json_str_array(em.sb, items)
		return
	}
	if em.mode == .Text_Inline { strings.write_byte(em.sb, '[') }
	for s, i in items {
		if i > 0 { strings.write_string(em.sb, ", ") }
		strings.write_string(em.sb, s)
	}
	strings.write_byte(em.sb, ']' if em.mode == .Text_Inline else '\n')
}

@(private = "file", optimization_mode = "favor_size")
cfg_write_json_str_array :: proc(sb: ^strings.Builder, items: []string) {
	strings.write_byte(sb, '[')
	for s, i in items {
		if i > 0 { strings.write_string(sb, ", ") }
		write_json_escaped_string(sb, s)
	}
	strings.write_byte(sb, ']')
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_read_opts :: proc(em: ^Cfg_Emitter, ro: ^Compiled_Read_Opts) {
	ch_buf: [2]u8
	if ro.has_dups { cfg_emit_str(em, "dups", DUPS_CHOICES[int(ro.dups)]) }
	if ro.has_yaml_schema { cfg_emit_str(em, "yaml_schema", YAML_SCHEMA_CHOICES[int(ro.yaml_schema)]) }
	if ro.has_xml_arrays { cfg_emit_str(em, "xml_arrays", XML_ARRAYS_CHOICES[int(ro.xml_arrays)]) }
	if ro.has_unread_entities { cfg_emit_bool(em, "unread_entities", ro.unread_entities) }
	if ro.has_non_finite { cfg_emit_bool(em, "non_finite", ro.non_finite) }
	if ro.has_infer { cfg_emit_bool(em, "infer", ro.infer) }
	if ro.has_delimiter { cfg_emit_str(em, "delimiter", format_cfg_byte(ro.delimiter, &ch_buf)) }
	if ro.has_comment { cfg_emit_str(em, "comment", format_cfg_byte(ro.comment, &ch_buf)) }
	if ro.has_no_header { cfg_emit_bool(em, "no_header", ro.no_header) }
	if ro.has_ragged { cfg_emit_bool(em, "ragged", ro.ragged) }
	if ro.has_lazy_quotes { cfg_emit_bool(em, "lazy_quotes", ro.lazy_quotes) }
	if ro.has_encoding { cfg_emit_str(em, "encoding", engine.encoding_name(ro.encoding)) }
	if ro.has_encoding_lossy { cfg_emit_bool(em, "encoding_lossy", ro.encoding_lossy) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_schema_opts :: proc(em: ^Cfg_Emitter, so: ^Compiled_Schema_Opts) {
	if so.has_schema_ref { cfg_emit_str(em, "schema_ref", so.schema_ref) }
	if so.has_schema_draft { cfg_emit_str(em, "schema_draft", SCHEMA_DRAFT_CHOICES[int(so.schema_draft)]) }
	if so.has_format_assert { cfg_emit_bool(em, "format_assert", so.format_assert) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_fmt_opts :: proc(em: ^Cfg_Emitter, fo: ^Compiled_Fmt_Opts) {
	ch_buf: [2]u8
	if fo.has_indent { cfg_emit_u64(em, "indent", u64(fo.indent)) }
	if fo.has_tab { cfg_emit_bool(em, "tab", fo.tab) }
	if fo.has_compact { cfg_emit_bool(em, "compact", fo.compact) }
	if fo.has_sort_keys { cfg_emit_bool(em, "sort_keys", fo.sort_keys) }
	if fo.has_ascii { cfg_emit_bool(em, "ascii", fo.ascii) }
	if fo.has_out_delimiter { cfg_emit_str(em, "out_delimiter", format_cfg_byte(fo.out_delimiter, &ch_buf)) }
	if fo.has_out_comment { cfg_emit_str(em, "out_comment", format_cfg_byte(fo.out_comment, &ch_buf)) }
	if fo.has_out_no_header { cfg_emit_bool(em, "out_no_header", fo.out_no_header) }
	if fo.has_crlf { cfg_emit_bool(em, "crlf", fo.crlf) }
	if fo.has_grow_header { cfg_emit_bool(em, "grow_header", fo.grow_header) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_defaults :: proc(em: ^Cfg_Emitter, d: ^Compiled_Defaults) {
	emit_cfg_read_opts(em, &d.read)
	if d.has_color { cfg_emit_str(em, "color", COLOR_CHOICES[int(d.color)]) }
	if len(d.lib_dirs) > 0 { cfg_emit_str_list(em, "lib_dirs", d.lib_dirs) }
	if d.has_threads { cfg_emit_u64(em, "threads", u64(d.threads)) }
	if d.has_max_depth { cfg_emit_u64(em, "max_depth", u64(d.max_depth)) }
	if d.has_max_memory { cfg_emit_u64(em, "max_memory", d.max_memory) }
	if d.has_max_steps { cfg_emit_u64(em, "max_steps", d.max_steps) }
	if d.has_max_nodes { cfg_emit_u64(em, "max_nodes", u64(d.max_nodes)) }
	if d.has_expansion_limit { cfg_emit_u64(em, "expansion_limit", d.expansion_limit) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_check :: proc(em: ^Cfg_Emitter, ck: ^Compiled_Check) {
	if ck.has_report { cfg_emit_str(em, "report", REPORT_CHOICES[int(ck.report)]) }
	if ck.has_baseline { cfg_emit_str(em, "baseline", ck.baseline) }
	if ck.has_max_errors { cfg_emit_u64(em, "max_errors", u64(ck.max_errors)) }
	emit_cfg_schema_opts(em, &ck.schema_opts)
	if len(ck.redact) > 0 { cfg_emit_str_list(em, "redact", ck.redact) }
	if ck.has_skip_bad { cfg_emit_bool(em, "skip_bad", ck.skip_bad) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_fmt :: proc(em: ^Cfg_Emitter, fm: ^Compiled_Fmt) {
	emit_cfg_fmt_opts(em, &fm.fmt_opts)
	if fm.has_report { cfg_emit_str(em, "report", REPORT_CHOICES[int(fm.report)]) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_rule :: proc(em: ^Cfg_Emitter, r: ^Compiled_Rule) {
	cfg_emit_str_list(em, "files", r.files_raw)
	if len(r.exclude_raw) > 0 { cfg_emit_str_list(em, "exclude", r.exclude_raw) }
	if r.has_format { cfg_emit_str(em, "format", r.format_name) }
	if r.has_schema {
		if em.mode == .Json {
			cfg_emit_str(em, "schema", r.schema_path)
		} else {
			cfg_emit_str(em, "schema", r.schema_raw if r.schema_path != "" else "<cleared>")
		}
	}
	emit_cfg_schema_opts(em, &r.schema_opts)
	emit_cfg_read_opts(em, &r.read)
	if len(r.redact) > 0 { cfg_emit_str_list(em, "redact", r.redact) }
	if r.has_skip_bad { cfg_emit_bool(em, "skip_bad", r.skip_bad) }
	emit_cfg_fmt_opts(em, &r.fmt_opts)
	if r.has_sheet { cfg_emit_str(em, sheet_selector_key(r.sheet_selector), r.sheet, quote_inline = true) }
	if r.has_all_sheets { cfg_emit_bool(em, "all_sheets", r.all_sheets) }
	if r.has_header_row { cfg_emit_u64(em, "header_row", u64(r.header_row)) }
	if .Skip_Hidden_Sheets in r.sheet_flags_set { cfg_emit_bool(em, "skip_hidden_sheets", .Skip_Hidden_Sheets in r.sheet_flags) }
	if .Skip_Hidden_Rows   in r.sheet_flags_set { cfg_emit_bool(em, "skip_hidden_rows",   .Skip_Hidden_Rows   in r.sheet_flags) }
	if .Skip_Hidden_Cols   in r.sheet_flags_set { cfg_emit_bool(em, "skip_hidden_cols",   .Skip_Hidden_Cols   in r.sheet_flags) }
	if .Fill_Merged        in r.sheet_flags_set { cfg_emit_bool(em, "fill_merged",        .Fill_Merged        in r.sheet_flags) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_filter :: proc(em: ^Cfg_Emitter, fl: ^Compiled_Filter) {
	lang_s := FILTER_LANG_CHOICES[int(fl.lang)]
	if em.mode == .Json {
		cfg_emit_str_list(em, "files", fl.files_raw)
		if len(fl.exclude_raw) > 0 { cfg_emit_str_list(em, "exclude", fl.exclude_raw) }
		cfg_emit_str(em, "schema", fl.schema_path)
		cfg_emit_str(em, "lang", lang_s)
	} else {
		cfg_emit_str(em, "lang", lang_s)
		cfg_emit_str(em, "schema", fl.schema_raw)
	}
	if fl.has_from { cfg_emit_str(em, "from", fl.from_name) }
	emit_cfg_schema_opts(em, &fl.schema_opts)
	if fl.has_infer { cfg_emit_bool(em, "infer", fl.infer) }
	if fl.has_no_header { cfg_emit_bool(em, "no_header", fl.no_header) }
	if fl.has_slurp { cfg_emit_bool(em, "slurp", fl.slurp) }
	if fl.has_raw_input { cfg_emit_bool(em, "raw_input", fl.raw_input) }
	if fl.has_null_input { cfg_emit_bool(em, "null_input", fl.null_input) }
}

@(private = "file", optimization_mode = "favor_size")
write_config_text :: proc(sb: ^strings.Builder, cfg: ^Project_Config) {
	if cfg == nil || !cfg.loaded {
		strings.write_string(sb, "config: none\n")
		return
	}
	fmt.sbprintf(sb, "config: %s\n", cfg.path)
	fmt.sbprintf(sb, "root: %s\n", cfg.root_dir)
	fmt.sbprintf(sb, "version: %d\n", cfg.version)
	def_em := Cfg_Emitter{sb = sb, mode = .Text_Lines, prefix = "defaults."}
	emit_cfg_defaults(&def_em, &cfg.defaults)

	fmt.sbprintf(sb, "files.respect_gitignore: %v\n", cfg.files.respect_gitignore)
	files_em := Cfg_Emitter{sb = sb, mode = .Text_Lines, prefix = "files."}
	if len(cfg.files.include_raw) > 0 { cfg_emit_str_list(&files_em, "include", cfg.files.include_raw) }
	if len(cfg.files.exclude_raw) > 0 { cfg_emit_str_list(&files_em, "exclude", cfg.files.exclude_raw) }

	ck_em := Cfg_Emitter{sb = sb, mode = .Text_Lines, prefix = "check."}
	emit_cfg_check(&ck_em, &cfg.check)
	fm_em := Cfg_Emitter{sb = sb, mode = .Text_Lines, prefix = "fmt."}
	emit_cfg_fmt(&fm_em, &cfg.fmt)

	fmt.sbprintf(sb, "rules: %d\n", len(cfg.rules))
	for &r, i in cfg.rules {
		fmt.sbprintf(sb, "  rule #%d: ", i + 1)
		em := Cfg_Emitter{sb = sb, mode = .Text_Inline, first = true}
		emit_cfg_rule(&em, &r)
		strings.write_byte(sb, '\n')
	}
	if len(cfg.filters) > 0 {
		fmt.sbprintf(sb, "filters: %d\n", len(cfg.filters))
		for &fl, i in cfg.filters {
			fmt.sbprintf(sb, "  filter #%d: ", i + 1)
			em := Cfg_Emitter{sb = sb, mode = .Text_Inline, first = true}
			emit_cfg_filter(&em, &fl)
			strings.write_byte(sb, '\n')
		}
	}
}

@(private = "file", optimization_mode = "favor_size")
write_config_json :: proc(sb: ^strings.Builder, cfg: ^Project_Config) {
	if cfg == nil || !cfg.loaded {
		strings.write_string(sb, "{\n  \"loaded\": false,\n  \"path\": null,\n  \"root\": null\n}\n")
		return
	}
	strings.write_string(sb, "{\n  \"loaded\": true,\n  \"path\": ")
	write_json_escaped_string(sb, cfg.path)
	strings.write_string(sb, ",\n  \"root\": ")
	write_json_escaped_string(sb, cfg.root_dir)
	fmt.sbprintf(sb, ",\n  \"version\": %d,\n  \"explicit\": %s,\n  \"defaults\": {{",
		cfg.version,
		"true" if cfg.explicit else "false",
	)
	def_em := Cfg_Emitter{sb = sb, mode = .Json, first = true}
	emit_cfg_defaults(&def_em, &cfg.defaults)

	fmt.sbprintf(sb, "}},\n  \"files\": {{\n    \"respect_gitignore\": %s,\n    \"include\": ",
		"true" if cfg.files.respect_gitignore else "false",
	)
	cfg_write_json_str_array(sb, cfg.files.include_raw)
	strings.write_string(sb, ",\n    \"exclude\": ")
	cfg_write_json_str_array(sb, cfg.files.exclude_raw)

	strings.write_string(sb, "\n  },\n  \"check\": {")
	ck_em := Cfg_Emitter{sb = sb, mode = .Json, first = true}
	emit_cfg_check(&ck_em, &cfg.check)

	strings.write_string(sb, "},\n  \"fmt\": {")
	fm_em := Cfg_Emitter{sb = sb, mode = .Json, first = true}
	emit_cfg_fmt(&fm_em, &cfg.fmt)

	strings.write_string(sb, "},\n  \"rules\": [")
	for &r, i in cfg.rules {
		if i > 0 { strings.write_byte(sb, ',') }
		strings.write_string(sb, "\n    {")
		em := Cfg_Emitter{sb = sb, mode = .Json, first = true}
		emit_cfg_rule(&em, &r)
		strings.write_byte(sb, '}')
	}
	if len(cfg.rules) > 0 { strings.write_string(sb, "\n  ") }
	strings.write_string(sb, "],\n  \"filters\": [")
	for &fl, i in cfg.filters {
		if i > 0 { strings.write_byte(sb, ',') }
		strings.write_string(sb, "\n    {")
		em := Cfg_Emitter{sb = sb, mode = .Json, first = true}
		emit_cfg_filter(&em, &fl)
		strings.write_byte(sb, '}')
	}
	if len(cfg.filters) > 0 { strings.write_string(sb, "\n  ") }
	strings.write_string(sb, "]\n}\n")
}
