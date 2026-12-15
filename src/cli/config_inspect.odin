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
	if fp.yaml_set {
		ys := YAML_SCHEMA_CHOICES[int(fp.yaml_schema)] if int(fp.yaml_schema) < len(YAML_SCHEMA_CHOICES) else "core"
		fmt.wprintf(stderr_w, ", yaml_schema=%s", ys)
	}
	if fp.xml_arrays != .Auto {
		xa := XML_ARRAYS_CHOICES[int(fp.xml_arrays)] if int(fp.xml_arrays) < len(XML_ARRAYS_CHOICES) else "auto"
		fmt.wprintf(stderr_w, ", xml_arrays=%s", xa)
	}
	if fp.schema_display != "" {
		fmt.wprintf(stderr_w, ", schema=%s", fp.schema_display)
	} else if !for_fmt {
		fmt.wprint(stderr_w, ", schema=none")
	}
	if fp.dups != .Default {
		ds := DUPS_CHOICES[int(fp.dups)] if int(fp.dups) < len(DUPS_CHOICES) else "default"
		fmt.wprintf(stderr_w, ", dups=%s", ds)
	}
	if fp.encoding != .Auto {
		fmt.wprintf(stderr_w, ", encoding=%s", engine.encoding_name(fp.encoding))
	}
	if for_fmt {
		if fp.compact {
			fmt.wprint(stderr_w, ", compact=true")
		} else if fp.tab {
			fmt.wprint(stderr_w, ", tab=true")
		} else {
			fmt.wprintf(stderr_w, ", indent=%d", fp.indent)
		}
		if fp.sort_keys {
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
		osink: Out_Stream
		out_stream_init_stdout(&osink, stdout_w, nil, rctx)
		if !out_stream_bytes(&osink, schema_bytes) || !out_stream_flush(&osink) {
			return report_stdout_error(stderr_w, osink.io_err)
		}
		return EXIT_OK
	}
	if o.config_action == .Init {
		if o.output_file != "" && o.output_file != "-" {
			if os.exists(o.output_file) {
				if stderr_w.procedure != nil {
					fmt.wprintf(stderr_w, "stury: config error: %s already exists\n", o.output_file)
				}
				return EXIT_USAGE
			}
			osink: Out_Stream
			out_stream_init_stdout(&osink, stdout_w, nil, rctx)
			if !out_stream_bytes(&osink, transmute([]u8)string(CONFIG_INIT_TEMPLATE)) || !out_stream_flush(&osink) {
				return report_stdout_error(stderr_w, osink.io_err)
			}
			return EXIT_OK
		}
		dir := config_cwd if config_cwd != "" else "."
		sep := "" if (len(dir) > 0 && (dir[len(dir) - 1] == '/' || dir[len(dir) - 1] == '\\')) else "/"
		target := "stury.toml" if dir == "." else strings.concatenate({dir, sep, "stury.toml"}, alloc)
		defer if dir != "." { delete(target, alloc) }
		dot_target := ".stury.toml" if dir == "." else strings.concatenate({dir, sep, ".stury.toml"}, alloc)
		defer if dir != "." { delete(dot_target, alloc) }
		if os.exists(target) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error: %s already exists\n", target)
			}
			return EXIT_USAGE
		}
		if os.exists(dot_target) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: config error: %s already exists\n", dot_target)
			}
			return EXIT_USAGE
		}
		af, aok := atomic_output_open(target, stderr_w, alloc)
		if !aok { return EXIT_USAGE }
		if werr := write_all_os_file(af.file, transmute([]u8)string(CONFIG_INIT_TEMPLATE)); werr != nil {
			atomic_output_abort(&af)
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: Could not write %s: %s\n", target, os.error_string(werr))
			}
			return EXIT_USAGE
		}
		if !atomic_output_commit(&af, stderr_w) { return EXIT_USAGE }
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
				fmt.wprintln(stderr_w, "stury: config error: no stury.toml or .stury.toml found")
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
		for &r in cfg.rules {
			if !r.has_schema || r.schema_path == "" { continue }
			ro := o^
			if cfg.defaults.has_dups { ro.dups = cfg.defaults.dups }
			if r.has_dups { ro.dups = r.dups }
			if cfg.defaults.has_yaml_schema { ro.yaml_schema, ro.yaml_schema_set = cfg.defaults.yaml_schema, true }
			if r.has_yaml_schema { ro.yaml_schema, ro.yaml_schema_set = r.yaml_schema, true }
			if cfg.check.has_schema_ref { ro.schema_ref = cfg.check.schema_ref }
			if r.has_schema_ref { ro.schema_ref = r.schema_ref }
			if cfg.check.has_schema_draft { ro.schema_draft = cfg.check.schema_draft }
			if r.has_schema_draft { ro.schema_draft = r.schema_draft }
			if cfg.check.has_format_assert { ro.format_assert = cfg.check.format_assert }
			if r.has_format_assert { ro.format_assert = r.format_assert }
			if _, ok := schema_cache_get(&cache, &ro, r.schema_path, stderr_w); !ok {
				return EXIT_USAGE
			}
		}
		for &fl in cfg.filters {
			ro := o^
			if cfg.defaults.has_dups { ro.dups = cfg.defaults.dups }
			if cfg.check.has_schema_ref { ro.schema_ref = cfg.check.schema_ref }
			if fl.has_schema_ref { ro.schema_ref = fl.schema_ref }
			if cfg.check.has_schema_draft { ro.schema_draft = cfg.check.schema_draft }
			if fl.has_schema_draft { ro.schema_draft = fl.schema_draft }
			if cfg.check.has_format_assert { ro.format_assert = cfg.check.format_assert }
			if fl.has_format_assert { ro.format_assert = fl.format_assert }
			if _, ok := schema_cache_get(&cache, &ro, fl.schema_path, stderr_w); !ok {
				return EXIT_USAGE
			}
		}
		return EXIT_OK
	}

	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, nil, rctx)
	sb := strings.builder_make(alloc)
	defer strings.builder_destroy(&sb)

	if o.config_json {
		write_config_json(&sb, cfg)
	} else {
		write_config_text(&sb, cfg)
	}
	if !out_stream_bytes(&osink, transmute([]u8)strings.to_string(sb)) || !out_stream_flush(&osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_OK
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
	switch em.mode {
	case .Text_Lines:
		for s, i in items {
			if i > 0 { strings.write_string(em.sb, ", ") }
			strings.write_string(em.sb, s)
		}
		strings.write_byte(em.sb, '\n')
	case .Text_Inline:
		strings.write_byte(em.sb, '[')
		for s, i in items {
			if i > 0 { strings.write_string(em.sb, ", ") }
			strings.write_string(em.sb, s)
		}
		strings.write_byte(em.sb, ']')
	case .Json:
		cfg_write_json_str_array(em.sb, items)
	}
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
emit_cfg_defaults :: proc(em: ^Cfg_Emitter, d: ^Compiled_Defaults) {
	ch_buf: [2]u8
	if d.has_dups { cfg_emit_str(em, "dups", DUPS_CHOICES[int(d.dups)]) }
	if d.has_yaml_schema { cfg_emit_str(em, "yaml_schema", YAML_SCHEMA_CHOICES[int(d.yaml_schema)]) }
	if d.has_xml_arrays { cfg_emit_str(em, "xml_arrays", XML_ARRAYS_CHOICES[int(d.xml_arrays)]) }
	if d.has_unread_entities { cfg_emit_bool(em, "unread_entities", d.unread_entities) }
	if d.has_non_finite { cfg_emit_bool(em, "non_finite", d.non_finite) }
	if d.has_infer { cfg_emit_bool(em, "infer", d.infer) }
	if d.has_delimiter { cfg_emit_str(em, "delimiter", format_cfg_byte(d.delimiter, &ch_buf)) }
	if d.has_comment { cfg_emit_str(em, "comment", format_cfg_byte(d.comment, &ch_buf)) }
	if d.has_no_header { cfg_emit_bool(em, "no_header", d.no_header) }
	if d.has_ragged { cfg_emit_bool(em, "ragged", d.ragged) }
	if d.has_lazy_quotes { cfg_emit_bool(em, "lazy_quotes", d.lazy_quotes) }
	if d.has_encoding { cfg_emit_str(em, "encoding", engine.encoding_name(d.encoding)) }
	if d.has_encoding_lossy { cfg_emit_bool(em, "encoding_lossy", d.encoding_lossy) }
	if d.has_color { cfg_emit_str(em, "color", COLOR_CHOICES[int(d.color)]) }
	if em.mode == .Json && len(d.lib_dirs) > 0 { cfg_emit_str_list(em, "lib_dirs", d.lib_dirs) }
	if d.has_threads { cfg_emit_u64(em, "threads", u64(d.threads)) }
	if d.has_max_depth { cfg_emit_u64(em, "max_depth", u64(d.max_depth)) }
	if d.has_max_memory { cfg_emit_u64(em, "max_memory", d.max_memory) }
	if d.has_max_steps { cfg_emit_u64(em, "max_steps", d.max_steps) }
	if d.has_max_nodes { cfg_emit_u64(em, "max_nodes", u64(d.max_nodes)) }
	if d.has_expansion_limit { cfg_emit_u64(em, "expansion_limit", d.expansion_limit) }
	if em.mode != .Json && len(d.lib_dirs) > 0 { cfg_emit_str_list(em, "lib_dirs", d.lib_dirs) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_check :: proc(em: ^Cfg_Emitter, ck: ^Compiled_Check) {
	if ck.has_report { cfg_emit_str(em, "report", REPORT_CHOICES[int(ck.report)]) }
	if ck.has_baseline { cfg_emit_str(em, "baseline", ck.baseline) }
	if ck.has_max_errors { cfg_emit_u64(em, "max_errors", u64(ck.max_errors)) }
	if ck.has_schema_ref { cfg_emit_str(em, "schema_ref", ck.schema_ref) }
	if ck.has_schema_draft { cfg_emit_str(em, "schema_draft", SCHEMA_DRAFT_CHOICES[int(ck.schema_draft)]) }
	if ck.has_format_assert { cfg_emit_bool(em, "format_assert", ck.format_assert) }
	if em.mode == .Json && len(ck.redact) > 0 { cfg_emit_str_list(em, "redact", ck.redact) }
	if ck.has_skip_bad { cfg_emit_bool(em, "skip_bad", ck.skip_bad) }
	if em.mode != .Json && len(ck.redact) > 0 { cfg_emit_str_list(em, "redact", ck.redact) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_fmt :: proc(em: ^Cfg_Emitter, fm: ^Compiled_Fmt) {
	ch_buf: [2]u8
	if fm.has_indent { cfg_emit_u64(em, "indent", u64(fm.indent)) }
	if fm.has_tab { cfg_emit_bool(em, "tab", fm.tab) }
	if fm.has_compact { cfg_emit_bool(em, "compact", fm.compact) }
	if fm.has_sort_keys { cfg_emit_bool(em, "sort_keys", fm.sort_keys) }
	if fm.has_ascii { cfg_emit_bool(em, "ascii", fm.ascii) }
	if fm.has_out_delimiter { cfg_emit_str(em, "out_delimiter", format_cfg_byte(fm.out_delimiter, &ch_buf)) }
	if fm.has_out_comment { cfg_emit_str(em, "out_comment", format_cfg_byte(fm.out_comment, &ch_buf)) }
	if fm.has_out_no_header { cfg_emit_bool(em, "out_no_header", fm.out_no_header) }
	if fm.has_crlf { cfg_emit_bool(em, "crlf", fm.crlf) }
	if fm.has_grow_header { cfg_emit_bool(em, "grow_header", fm.grow_header) }
	if fm.has_report { cfg_emit_str(em, "report", REPORT_CHOICES[int(fm.report)]) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_rule :: proc(em: ^Cfg_Emitter, r: ^Compiled_Rule) {
	ch_buf: [2]u8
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
	if r.has_schema_ref { cfg_emit_str(em, "schema_ref", r.schema_ref) }
	if r.has_schema_draft { cfg_emit_str(em, "schema_draft", SCHEMA_DRAFT_CHOICES[int(r.schema_draft)]) }
	if r.has_format_assert { cfg_emit_bool(em, "format_assert", r.format_assert) }
	if r.has_dups { cfg_emit_str(em, "dups", DUPS_CHOICES[int(r.dups)]) }
	if r.has_yaml_schema { cfg_emit_str(em, "yaml_schema", YAML_SCHEMA_CHOICES[int(r.yaml_schema)]) }
	if r.has_xml_arrays { cfg_emit_str(em, "xml_arrays", XML_ARRAYS_CHOICES[int(r.xml_arrays)]) }
	if r.has_unread_entities { cfg_emit_bool(em, "unread_entities", r.unread_entities) }
	if r.has_non_finite { cfg_emit_bool(em, "non_finite", r.non_finite) }
	if r.has_infer { cfg_emit_bool(em, "infer", r.infer) }
	if r.has_delimiter { cfg_emit_str(em, "delimiter", format_cfg_byte(r.delimiter, &ch_buf)) }
	if r.has_comment { cfg_emit_str(em, "comment", format_cfg_byte(r.comment, &ch_buf)) }
	if r.has_no_header { cfg_emit_bool(em, "no_header", r.no_header) }
	if r.has_ragged { cfg_emit_bool(em, "ragged", r.ragged) }
	if r.has_lazy_quotes { cfg_emit_bool(em, "lazy_quotes", r.lazy_quotes) }
	if r.has_encoding { cfg_emit_str(em, "encoding", engine.encoding_name(r.encoding)) }
	if r.has_encoding_lossy { cfg_emit_bool(em, "encoding_lossy", r.encoding_lossy) }
	if len(r.redact) > 0 { cfg_emit_str_list(em, "redact", r.redact) }
	if r.has_skip_bad { cfg_emit_bool(em, "skip_bad", r.skip_bad) }
	if r.has_indent { cfg_emit_u64(em, "indent", u64(r.indent)) }
	if r.has_tab { cfg_emit_bool(em, "tab", r.tab) }
	if r.has_compact { cfg_emit_bool(em, "compact", r.compact) }
	if r.has_sort_keys { cfg_emit_bool(em, "sort_keys", r.sort_keys) }
	if r.has_ascii { cfg_emit_bool(em, "ascii", r.ascii) }
	if r.has_out_delimiter { cfg_emit_str(em, "out_delimiter", format_cfg_byte(r.out_delimiter, &ch_buf)) }
	if r.has_out_comment { cfg_emit_str(em, "out_comment", format_cfg_byte(r.out_comment, &ch_buf)) }
	if r.has_out_no_header { cfg_emit_bool(em, "out_no_header", r.out_no_header) }
	if r.has_crlf { cfg_emit_bool(em, "crlf", r.crlf) }
	if r.has_grow_header { cfg_emit_bool(em, "grow_header", r.grow_header) }
	if r.has_sheet { cfg_emit_str(em, sheet_selector_key(r.sheet_selector), r.sheet, quote_inline = true) }
	if r.has_all_sheets { cfg_emit_bool(em, "all_sheets", r.all_sheets) }
	if r.has_header_row { cfg_emit_u64(em, "header_row", u64(r.header_row)) }
	if r.has_skip_hidden_sheets { cfg_emit_bool(em, "skip_hidden_sheets", r.skip_hidden_sheets) }
	if r.has_skip_hidden_rows { cfg_emit_bool(em, "skip_hidden_rows", r.skip_hidden_rows) }
	if r.has_skip_hidden_cols { cfg_emit_bool(em, "skip_hidden_cols", r.skip_hidden_cols) }
	if r.has_fill_merged { cfg_emit_bool(em, "fill_merged", r.fill_merged) }
}

@(private = "file", optimization_mode = "favor_size")
emit_cfg_filter :: proc(em: ^Cfg_Emitter, fl: ^Compiled_Filter) {
	lang_s := "sql" if fl.lang == .Sql else ("jsonpath" if fl.lang == .Jsonpath else "jq")
	if em.mode == .Json {
		cfg_emit_str_list(em, "files", fl.files_raw)
		if len(fl.exclude_raw) > 0 { cfg_emit_str_list(em, "exclude", fl.exclude_raw) }
		cfg_emit_str(em, "schema", fl.schema_path)
		cfg_emit_str(em, "lang", lang_s)
	} else {
		cfg_emit_str(em, "lang", lang_s)
		cfg_emit_str(em, "schema", fl.schema_raw)
	}
	if fl.has_from {
		if fe, fok := engine.entry_of_spec(fl.from_spec); fok {
			cfg_emit_str(em, "from", fe.name)
		}
	}
	if fl.has_schema_ref { cfg_emit_str(em, "schema_ref", fl.schema_ref) }
	if fl.has_schema_draft { cfg_emit_str(em, "schema_draft", SCHEMA_DRAFT_CHOICES[int(fl.schema_draft)]) }
	if fl.has_format_assert { cfg_emit_bool(em, "format_assert", fl.format_assert) }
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
