package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "stury:engine"

// Explain and `stury config` introspection.

@(private)
explain_print_config_header :: proc(stderr_w: io.Writer, cfg: ^Project_Config) {
	if stderr_w.procedure == nil { return }
	if cfg != nil && cfg.loaded {
		fmt.wprintf(stderr_w, "config: %s (root: %s)\n", cfg.path, cfg.root_dir)
	} else {
		fmt.wprintln(stderr_w, "config: none")
	}
}

@(private)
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

@(private)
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
		out_stream_init(&osink, stdout_w, false, false, rctx_wrote_ptr(rctx))
		if !out_stream_bytes(&osink, schema_bytes) || !out_stream_flush(&osink) {
			return report_stdout_error(stderr_w, osink.io_err)
		}
		return EXIT_OK
	}
	if o.config_action == .Init {
		if o.output_file != "" && o.output_file != "-" {
			osink: Out_Stream
			out_stream_init(&osink, stdout_w, false, false, rctx_wrote_ptr(rctx))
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
	out_stream_init(&osink, stdout_w, false, false, rctx_wrote_ptr(rctx))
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

@(private = "file")
format_cfg_byte :: proc(b: u8, buf: ^[2]u8) -> string {
	switch b {
	case '\t': return `\t`
	case '\r': return `\r`
	case '\n': return `\n`
	}
	buf[0] = b
	return string(buf[:1])
}

@(private = "file")
write_config_text :: proc(sb: ^strings.Builder, cfg: ^Project_Config) {
	if cfg == nil || !cfg.loaded {
		strings.write_string(sb, "config: none\n")
		return
	}
	ch_buf: [2]u8
	fmt.sbprintf(sb, "config: %s\n", cfg.path)
	fmt.sbprintf(sb, "root: %s\n", cfg.root_dir)
	fmt.sbprintf(sb, "version: %d\n", cfg.version)
	d := &cfg.defaults
	if d.has_dups { fmt.sbprintf(sb, "defaults.dups: %s\n", DUPS_CHOICES[int(d.dups)]) }
	if d.has_yaml_schema { fmt.sbprintf(sb, "defaults.yaml_schema: %s\n", YAML_SCHEMA_CHOICES[int(d.yaml_schema)]) }
	if d.has_xml_arrays { fmt.sbprintf(sb, "defaults.xml_arrays: %s\n", XML_ARRAYS_CHOICES[int(d.xml_arrays)]) }
	if d.has_unread_entities { fmt.sbprintf(sb, "defaults.unread_entities: %v\n", d.unread_entities) }
	if d.has_non_finite { fmt.sbprintf(sb, "defaults.non_finite: %v\n", d.non_finite) }
	if d.has_infer { fmt.sbprintf(sb, "defaults.infer: %v\n", d.infer) }
	if d.has_delimiter { fmt.sbprintf(sb, "defaults.delimiter: %s\n", format_cfg_byte(d.delimiter, &ch_buf)) }
	if d.has_comment { fmt.sbprintf(sb, "defaults.comment: %s\n", format_cfg_byte(d.comment, &ch_buf)) }
	if d.has_no_header { fmt.sbprintf(sb, "defaults.no_header: %v\n", d.no_header) }
	if d.has_ragged { fmt.sbprintf(sb, "defaults.ragged: %v\n", d.ragged) }
	if d.has_lazy_quotes { fmt.sbprintf(sb, "defaults.lazy_quotes: %v\n", d.lazy_quotes) }
	if d.has_color { fmt.sbprintf(sb, "defaults.color: %s\n", COLOR_CHOICES[int(d.color)]) }
	if d.has_threads { fmt.sbprintf(sb, "defaults.threads: %d\n", d.threads) }
	if d.has_max_depth { fmt.sbprintf(sb, "defaults.max_depth: %d\n", d.max_depth) }
	if d.has_max_memory { fmt.sbprintf(sb, "defaults.max_memory: %d\n", d.max_memory) }
	if d.has_max_steps { fmt.sbprintf(sb, "defaults.max_steps: %d\n", d.max_steps) }
	if d.has_max_nodes { fmt.sbprintf(sb, "defaults.max_nodes: %d\n", d.max_nodes) }
	if d.has_expansion_limit { fmt.sbprintf(sb, "defaults.expansion_limit: %d\n", d.expansion_limit) }
	if len(d.lib_dirs) > 0 {
		strings.write_string(sb, "defaults.lib_dirs: ")
		for ld, i in d.lib_dirs {
			if i > 0 { strings.write_string(sb, ", ") }
			strings.write_string(sb, ld)
		}
		strings.write_byte(sb, '\n')
	}

	fmt.sbprintf(sb, "files.respect_gitignore: %v\n", cfg.files.respect_gitignore)
	if len(cfg.files.include_raw) > 0 {
		strings.write_string(sb, "files.include: ")
		for p, i in cfg.files.include_raw {
			if i > 0 { strings.write_string(sb, ", ") }
			strings.write_string(sb, p)
		}
		strings.write_byte(sb, '\n')
	}
	if len(cfg.files.exclude_raw) > 0 {
		strings.write_string(sb, "files.exclude: ")
		for p, i in cfg.files.exclude_raw {
			if i > 0 { strings.write_string(sb, ", ") }
			strings.write_string(sb, p)
		}
		strings.write_byte(sb, '\n')
	}

	ck := &cfg.check
	if ck.has_report { fmt.sbprintf(sb, "check.report: %s\n", REPORT_CHOICES[int(ck.report)]) }
	if ck.has_baseline { fmt.sbprintf(sb, "check.baseline: %s\n", ck.baseline) }
	if ck.has_max_errors { fmt.sbprintf(sb, "check.max_errors: %d\n", ck.max_errors) }
	if ck.has_schema_ref { fmt.sbprintf(sb, "check.schema_ref: %s\n", ck.schema_ref) }
	if ck.has_schema_draft { fmt.sbprintf(sb, "check.schema_draft: %s\n", SCHEMA_DRAFT_CHOICES[int(ck.schema_draft)]) }
	if ck.has_format_assert { fmt.sbprintf(sb, "check.format_assert: %v\n", ck.format_assert) }
	if ck.has_skip_bad { fmt.sbprintf(sb, "check.skip_bad: %v\n", ck.skip_bad) }
	if len(ck.redact) > 0 {
		strings.write_string(sb, "check.redact: ")
		for rp, i in ck.redact {
			if i > 0 { strings.write_string(sb, ", ") }
			strings.write_string(sb, rp)
		}
		strings.write_byte(sb, '\n')
	}

	fm := &cfg.fmt
	if fm.has_indent { fmt.sbprintf(sb, "fmt.indent: %d\n", fm.indent) }
	if fm.has_tab { fmt.sbprintf(sb, "fmt.tab: %v\n", fm.tab) }
	if fm.has_compact { fmt.sbprintf(sb, "fmt.compact: %v\n", fm.compact) }
	if fm.has_sort_keys { fmt.sbprintf(sb, "fmt.sort_keys: %v\n", fm.sort_keys) }
	if fm.has_ascii { fmt.sbprintf(sb, "fmt.ascii: %v\n", fm.ascii) }
	if fm.has_out_delimiter { fmt.sbprintf(sb, "fmt.out_delimiter: %s\n", format_cfg_byte(fm.out_delimiter, &ch_buf)) }
	if fm.has_out_comment { fmt.sbprintf(sb, "fmt.out_comment: %s\n", format_cfg_byte(fm.out_comment, &ch_buf)) }
	if fm.has_out_no_header { fmt.sbprintf(sb, "fmt.out_no_header: %v\n", fm.out_no_header) }
	if fm.has_crlf { fmt.sbprintf(sb, "fmt.crlf: %v\n", fm.crlf) }
	if fm.has_grow_header { fmt.sbprintf(sb, "fmt.grow_header: %v\n", fm.grow_header) }
	if fm.has_report { fmt.sbprintf(sb, "fmt.report: %s\n", REPORT_CHOICES[int(fm.report)]) }

	fmt.sbprintf(sb, "rules: %d\n", len(cfg.rules))
	for &r, i in cfg.rules {
		fmt.sbprintf(sb, "  rule #%d: files=[", i + 1)
		for f, fi in r.files_raw {
			if fi > 0 { strings.write_string(sb, ", ") }
			strings.write_string(sb, f)
		}
		strings.write_byte(sb, ']')
		if len(r.exclude_raw) > 0 {
			strings.write_string(sb, " exclude=[")
			for ex, ei in r.exclude_raw {
				if ei > 0 { strings.write_string(sb, ", ") }
				strings.write_string(sb, ex)
			}
			strings.write_byte(sb, ']')
		}
		if r.has_format { fmt.sbprintf(sb, " format=%s", r.format_name) }
		if r.has_schema {
			if r.schema_path != "" { fmt.sbprintf(sb, " schema=%s", r.schema_raw) } else { strings.write_string(sb, " schema=<cleared>") }
		}
		if r.has_schema_ref { fmt.sbprintf(sb, " schema_ref=%s", r.schema_ref) }
		if r.has_schema_draft { fmt.sbprintf(sb, " schema_draft=%s", SCHEMA_DRAFT_CHOICES[int(r.schema_draft)]) }
		if r.has_format_assert { fmt.sbprintf(sb, " format_assert=%v", r.format_assert) }
		if r.has_dups { fmt.sbprintf(sb, " dups=%s", DUPS_CHOICES[int(r.dups)]) }
		if r.has_yaml_schema { fmt.sbprintf(sb, " yaml_schema=%s", YAML_SCHEMA_CHOICES[int(r.yaml_schema)]) }
		if r.has_xml_arrays { fmt.sbprintf(sb, " xml_arrays=%s", XML_ARRAYS_CHOICES[int(r.xml_arrays)]) }
		if r.has_unread_entities { fmt.sbprintf(sb, " unread_entities=%v", r.unread_entities) }
		if r.has_non_finite { fmt.sbprintf(sb, " non_finite=%v", r.non_finite) }
		if r.has_infer { fmt.sbprintf(sb, " infer=%v", r.infer) }
		if r.has_delimiter { fmt.sbprintf(sb, " delimiter=%s", format_cfg_byte(r.delimiter, &ch_buf)) }
		if r.has_comment { fmt.sbprintf(sb, " comment=%s", format_cfg_byte(r.comment, &ch_buf)) }
		if r.has_no_header { fmt.sbprintf(sb, " no_header=%v", r.no_header) }
		if r.has_ragged { fmt.sbprintf(sb, " ragged=%v", r.ragged) }
		if r.has_lazy_quotes { fmt.sbprintf(sb, " lazy_quotes=%v", r.lazy_quotes) }
		if len(r.redact) > 0 {
			strings.write_string(sb, " redact=[")
			for rp, ri in r.redact {
				if ri > 0 { strings.write_string(sb, ", ") }
				strings.write_string(sb, rp)
			}
			strings.write_byte(sb, ']')
		}
		if r.has_skip_bad { fmt.sbprintf(sb, " skip_bad=%v", r.skip_bad) }
		if r.has_indent { fmt.sbprintf(sb, " indent=%d", r.indent) }
		if r.has_tab { fmt.sbprintf(sb, " tab=%v", r.tab) }
		if r.has_compact { fmt.sbprintf(sb, " compact=%v", r.compact) }
		if r.has_sort_keys { fmt.sbprintf(sb, " sort_keys=%v", r.sort_keys) }
		if r.has_ascii { fmt.sbprintf(sb, " ascii=%v", r.ascii) }
		if r.has_out_delimiter { fmt.sbprintf(sb, " out_delimiter=%s", format_cfg_byte(r.out_delimiter, &ch_buf)) }
		if r.has_out_comment { fmt.sbprintf(sb, " out_comment=%s", format_cfg_byte(r.out_comment, &ch_buf)) }
		if r.has_out_no_header { fmt.sbprintf(sb, " out_no_header=%v", r.out_no_header) }
		if r.has_crlf { fmt.sbprintf(sb, " crlf=%v", r.crlf) }
		if r.has_grow_header { fmt.sbprintf(sb, " grow_header=%v", r.grow_header) }
		strings.write_byte(sb, '\n')
	}
	if len(cfg.filters) > 0 {
		fmt.sbprintf(sb, "filters: %d\n", len(cfg.filters))
		for &fl, i in cfg.filters {
			lang_s := "sql" if fl.lang == .Sql else ("jsonpath" if fl.lang == .Jsonpath else "jq")
			fmt.sbprintf(sb, "  filter #%d: lang=%s schema=%s", i + 1, lang_s, fl.schema_raw)
			if fl.has_from {
				if fe, fok := engine.entry_of_spec(fl.from_spec); fok {
					fmt.sbprintf(sb, " from=%s", fe.name)
				}
			}
			if fl.has_schema_ref { fmt.sbprintf(sb, " schema_ref=%s", fl.schema_ref) }
			if fl.has_schema_draft { fmt.sbprintf(sb, " schema_draft=%s", SCHEMA_DRAFT_CHOICES[int(fl.schema_draft)]) }
			if fl.has_format_assert { fmt.sbprintf(sb, " format_assert=%v", fl.format_assert) }
			if fl.has_infer { fmt.sbprintf(sb, " infer=%v", fl.infer) }
			if fl.has_no_header { fmt.sbprintf(sb, " no_header=%v", fl.no_header) }
			if fl.has_slurp { fmt.sbprintf(sb, " slurp=%v", fl.slurp) }
			if fl.has_raw_input { fmt.sbprintf(sb, " raw_input=%v", fl.raw_input) }
			if fl.has_null_input { fmt.sbprintf(sb, " null_input=%v", fl.null_input) }
			strings.write_byte(sb, '\n')
		}
	}
}

@(private = "file")
cfg_write_json_str_array :: proc(sb: ^strings.Builder, items: []string) {
	strings.write_byte(sb, '[')
	for s, i in items {
		if i > 0 { strings.write_string(sb, ", ") }
		write_json_escaped_string(sb, s)
	}
	strings.write_byte(sb, ']')
}

@(private = "file")
json_field_sep :: proc(sb: ^strings.Builder, first: ^bool) {
	if !first^ { strings.write_string(sb, ", ") }
	first^ = false
}

@(private = "file")
json_kv_str :: proc(sb: ^strings.Builder, first: ^bool, k, v: string) {
	json_field_sep(sb, first)
	write_json_escaped_string(sb, k)
	strings.write_string(sb, ": ")
	write_json_escaped_string(sb, v)
}

@(private = "file")
json_kv_bool :: proc(sb: ^strings.Builder, first: ^bool, k: string, v: bool) {
	json_field_sep(sb, first)
	write_json_escaped_string(sb, k)
	strings.write_string(sb, ": true" if v else ": false")
}

@(private = "file")
json_kv_u64 :: proc(sb: ^strings.Builder, first: ^bool, k: string, v: u64) {
	json_field_sep(sb, first)
	write_json_escaped_string(sb, k)
	fmt.sbprintf(sb, ": %d", v)
}

@(private = "file")
write_config_json :: proc(sb: ^strings.Builder, cfg: ^Project_Config) {
	if cfg == nil || !cfg.loaded {
		strings.write_string(sb, "{\n  \"loaded\": false,\n  \"path\": null,\n  \"root\": null\n}\n")
		return
	}
	ch_buf: [2]u8
	strings.write_string(sb, "{\n  \"loaded\": true,\n  \"path\": ")
	write_json_escaped_string(sb, cfg.path)
	strings.write_string(sb, ",\n  \"root\": ")
	write_json_escaped_string(sb, cfg.root_dir)
	fmt.sbprintf(sb, ",\n  \"version\": %d,\n  \"explicit\": %s,\n  \"defaults\": {{",
		cfg.version,
		"true" if cfg.explicit else "false",
	)
	d := &cfg.defaults
	df := true
	if d.has_dups { json_kv_str(sb, &df, "dups", DUPS_CHOICES[int(d.dups)]) }
	if d.has_yaml_schema { json_kv_str(sb, &df, "yaml_schema", YAML_SCHEMA_CHOICES[int(d.yaml_schema)]) }
	if d.has_xml_arrays { json_kv_str(sb, &df, "xml_arrays", XML_ARRAYS_CHOICES[int(d.xml_arrays)]) }
	if d.has_unread_entities { json_kv_bool(sb, &df, "unread_entities", d.unread_entities) }
	if d.has_non_finite { json_kv_bool(sb, &df, "non_finite", d.non_finite) }
	if d.has_infer { json_kv_bool(sb, &df, "infer", d.infer) }
	if d.has_delimiter { json_kv_str(sb, &df, "delimiter", format_cfg_byte(d.delimiter, &ch_buf)) }
	if d.has_comment { json_kv_str(sb, &df, "comment", format_cfg_byte(d.comment, &ch_buf)) }
	if d.has_no_header { json_kv_bool(sb, &df, "no_header", d.no_header) }
	if d.has_ragged { json_kv_bool(sb, &df, "ragged", d.ragged) }
	if d.has_lazy_quotes { json_kv_bool(sb, &df, "lazy_quotes", d.lazy_quotes) }
	if d.has_color { json_kv_str(sb, &df, "color", COLOR_CHOICES[int(d.color)]) }
	if len(d.lib_dirs) > 0 {
		json_field_sep(sb, &df)
		strings.write_string(sb, "\"lib_dirs\": ")
		cfg_write_json_str_array(sb, d.lib_dirs)
	}
	if d.has_threads { json_kv_u64(sb, &df, "threads", u64(d.threads)) }
	if d.has_max_depth { json_kv_u64(sb, &df, "max_depth", u64(d.max_depth)) }
	if d.has_max_memory { json_kv_u64(sb, &df, "max_memory", d.max_memory) }
	if d.has_max_steps { json_kv_u64(sb, &df, "max_steps", d.max_steps) }
	if d.has_max_nodes { json_kv_u64(sb, &df, "max_nodes", u64(d.max_nodes)) }
	if d.has_expansion_limit { json_kv_u64(sb, &df, "expansion_limit", d.expansion_limit) }

	fmt.sbprintf(sb, "}},\n  \"files\": {{\n    \"respect_gitignore\": %s,\n    \"include\": ",
		"true" if cfg.files.respect_gitignore else "false",
	)
	cfg_write_json_str_array(sb, cfg.files.include_raw)
	strings.write_string(sb, ",\n    \"exclude\": ")
	cfg_write_json_str_array(sb, cfg.files.exclude_raw)

	strings.write_string(sb, "\n  },\n  \"check\": {")
	ck := &cfg.check
	cf := true
	if ck.has_report { json_kv_str(sb, &cf, "report", REPORT_CHOICES[int(ck.report)]) }
	if ck.has_baseline { json_kv_str(sb, &cf, "baseline", ck.baseline) }
	if ck.has_max_errors { json_kv_u64(sb, &cf, "max_errors", u64(ck.max_errors)) }
	if ck.has_schema_ref { json_kv_str(sb, &cf, "schema_ref", ck.schema_ref) }
	if ck.has_schema_draft { json_kv_str(sb, &cf, "schema_draft", SCHEMA_DRAFT_CHOICES[int(ck.schema_draft)]) }
	if ck.has_format_assert { json_kv_bool(sb, &cf, "format_assert", ck.format_assert) }
	if len(ck.redact) > 0 {
		json_field_sep(sb, &cf)
		strings.write_string(sb, "\"redact\": ")
		cfg_write_json_str_array(sb, ck.redact)
	}
	if ck.has_skip_bad { json_kv_bool(sb, &cf, "skip_bad", ck.skip_bad) }

	strings.write_string(sb, "},\n  \"fmt\": {")
	fm := &cfg.fmt
	ff := true
	if fm.has_indent { json_kv_u64(sb, &ff, "indent", u64(fm.indent)) }
	if fm.has_tab { json_kv_bool(sb, &ff, "tab", fm.tab) }
	if fm.has_compact { json_kv_bool(sb, &ff, "compact", fm.compact) }
	if fm.has_sort_keys { json_kv_bool(sb, &ff, "sort_keys", fm.sort_keys) }
	if fm.has_ascii { json_kv_bool(sb, &ff, "ascii", fm.ascii) }
	if fm.has_out_delimiter { json_kv_str(sb, &ff, "out_delimiter", format_cfg_byte(fm.out_delimiter, &ch_buf)) }
	if fm.has_out_comment { json_kv_str(sb, &ff, "out_comment", format_cfg_byte(fm.out_comment, &ch_buf)) }
	if fm.has_out_no_header { json_kv_bool(sb, &ff, "out_no_header", fm.out_no_header) }
	if fm.has_crlf { json_kv_bool(sb, &ff, "crlf", fm.crlf) }
	if fm.has_grow_header { json_kv_bool(sb, &ff, "grow_header", fm.grow_header) }
	if fm.has_report { json_kv_str(sb, &ff, "report", REPORT_CHOICES[int(fm.report)]) }

	strings.write_string(sb, "},\n  \"rules\": [")
	for &r, i in cfg.rules {
		if i > 0 { strings.write_byte(sb, ',') }
		strings.write_string(sb, "\n    {")
		rf := true
		json_field_sep(sb, &rf)
		strings.write_string(sb, "\"files\": ")
		cfg_write_json_str_array(sb, r.files_raw)
		if len(r.exclude_raw) > 0 {
			json_field_sep(sb, &rf)
			strings.write_string(sb, "\"exclude\": ")
			cfg_write_json_str_array(sb, r.exclude_raw)
		}
		if r.has_format { json_kv_str(sb, &rf, "format", r.format_name) }
		if r.has_schema { json_kv_str(sb, &rf, "schema", r.schema_path) }
		if r.has_schema_ref { json_kv_str(sb, &rf, "schema_ref", r.schema_ref) }
		if r.has_schema_draft { json_kv_str(sb, &rf, "schema_draft", SCHEMA_DRAFT_CHOICES[int(r.schema_draft)]) }
		if r.has_format_assert { json_kv_bool(sb, &rf, "format_assert", r.format_assert) }
		if r.has_dups { json_kv_str(sb, &rf, "dups", DUPS_CHOICES[int(r.dups)]) }
		if r.has_yaml_schema { json_kv_str(sb, &rf, "yaml_schema", YAML_SCHEMA_CHOICES[int(r.yaml_schema)]) }
		if r.has_xml_arrays { json_kv_str(sb, &rf, "xml_arrays", XML_ARRAYS_CHOICES[int(r.xml_arrays)]) }
		if r.has_unread_entities { json_kv_bool(sb, &rf, "unread_entities", r.unread_entities) }
		if r.has_non_finite { json_kv_bool(sb, &rf, "non_finite", r.non_finite) }
		if r.has_infer { json_kv_bool(sb, &rf, "infer", r.infer) }
		if r.has_delimiter { json_kv_str(sb, &rf, "delimiter", format_cfg_byte(r.delimiter, &ch_buf)) }
		if r.has_comment { json_kv_str(sb, &rf, "comment", format_cfg_byte(r.comment, &ch_buf)) }
		if r.has_no_header { json_kv_bool(sb, &rf, "no_header", r.no_header) }
		if r.has_ragged { json_kv_bool(sb, &rf, "ragged", r.ragged) }
		if r.has_lazy_quotes { json_kv_bool(sb, &rf, "lazy_quotes", r.lazy_quotes) }
		if len(r.redact) > 0 {
			json_field_sep(sb, &rf)
			strings.write_string(sb, "\"redact\": ")
			cfg_write_json_str_array(sb, r.redact)
		}
		if r.has_skip_bad { json_kv_bool(sb, &rf, "skip_bad", r.skip_bad) }
		if r.has_indent { json_kv_u64(sb, &rf, "indent", u64(r.indent)) }
		if r.has_tab { json_kv_bool(sb, &rf, "tab", r.tab) }
		if r.has_compact { json_kv_bool(sb, &rf, "compact", r.compact) }
		if r.has_sort_keys { json_kv_bool(sb, &rf, "sort_keys", r.sort_keys) }
		if r.has_ascii { json_kv_bool(sb, &rf, "ascii", r.ascii) }
		if r.has_out_delimiter { json_kv_str(sb, &rf, "out_delimiter", format_cfg_byte(r.out_delimiter, &ch_buf)) }
		if r.has_out_comment { json_kv_str(sb, &rf, "out_comment", format_cfg_byte(r.out_comment, &ch_buf)) }
		if r.has_out_no_header { json_kv_bool(sb, &rf, "out_no_header", r.out_no_header) }
		if r.has_crlf { json_kv_bool(sb, &rf, "crlf", r.crlf) }
		if r.has_grow_header { json_kv_bool(sb, &rf, "grow_header", r.grow_header) }
		strings.write_byte(sb, '}')
	}
	if len(cfg.rules) > 0 { strings.write_string(sb, "\n  ") }
	strings.write_string(sb, "],\n  \"filters\": [")
	for &fl, i in cfg.filters {
		if i > 0 { strings.write_byte(sb, ',') }
		strings.write_string(sb, "\n    {")
		flf := true
		json_field_sep(sb, &flf)
		strings.write_string(sb, "\"files\": ")
		cfg_write_json_str_array(sb, fl.files_raw)
		if len(fl.exclude_raw) > 0 {
			json_field_sep(sb, &flf)
			strings.write_string(sb, "\"exclude\": ")
			cfg_write_json_str_array(sb, fl.exclude_raw)
		}
		json_kv_str(sb, &flf, "schema", fl.schema_path)
		lang_s := "sql" if fl.lang == .Sql else ("jsonpath" if fl.lang == .Jsonpath else "jq")
		json_kv_str(sb, &flf, "lang", lang_s)
		if fl.has_from {
			if fe, fok := engine.entry_of_spec(fl.from_spec); fok {
				json_kv_str(sb, &flf, "from", fe.name)
			}
		}
		if fl.has_schema_ref { json_kv_str(sb, &flf, "schema_ref", fl.schema_ref) }
		if fl.has_schema_draft { json_kv_str(sb, &flf, "schema_draft", SCHEMA_DRAFT_CHOICES[int(fl.schema_draft)]) }
		if fl.has_format_assert { json_kv_bool(sb, &flf, "format_assert", fl.format_assert) }
		if fl.has_infer { json_kv_bool(sb, &flf, "infer", fl.infer) }
		if fl.has_no_header { json_kv_bool(sb, &flf, "no_header", fl.no_header) }
		if fl.has_slurp { json_kv_bool(sb, &flf, "slurp", fl.slurp) }
		if fl.has_raw_input { json_kv_bool(sb, &flf, "raw_input", fl.raw_input) }
		if fl.has_null_input { json_kv_bool(sb, &flf, "null_input", fl.null_input) }
		strings.write_byte(sb, '}')
	}
	if len(cfg.filters) > 0 { strings.write_string(sb, "\n  ") }
	strings.write_string(sb, "]\n}\n")
}
