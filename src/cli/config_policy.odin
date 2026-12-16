package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

// Glob and rule matching helpers.

@(private = "file", optimization_mode = "favor_size")
cfg_glob_matches_path :: proc(g: Glob, rel: string, outside_explicit: bool) -> bool {
	if outside_explicit {
		if g.anchored || g.dir_only { return false }
		return glob_matches(g, rel, false, DEFAULT_IGNORE_CASE)
	}
	if glob_matches(g, rel, false, DEFAULT_IGNORE_CASE) {
		return true
	}
	return g.dir_only && glob_matches_dir_ancestor(g, rel, DEFAULT_IGNORE_CASE)
}

@(private, optimization_mode = "favor_size")
config_path_rel :: proc(cfg: ^Project_Config, path: string, alloc: runtime.Allocator) -> (rel: string, outside: bool, ok: bool) {
	if cfg == nil || !cfg.loaded || path == "" || path == "-" || path == "<stdin>" {
		return "", true, false
	}
	abs_p, aerr := ci_resolve_abs_clean(path, alloc)
	if aerr != nil { return "", true, false }
	defer delete(abs_p, alloc)
	r, rerr := ci_rel_path(cfg.root_dir, abs_p, alloc)
	if rerr != nil { return "", true, false }
	is_out := r == ".." || strings.has_prefix(r, "../") || filepath.is_abs(r)
	if !is_out {
		when ODIN_OS == .Windows {
			if len(r) >= 2 && r[1] == ':' { is_out = true }
		}
	}
	return r, is_out, true
}

@(private = "file", optimization_mode = "favor_size")
rule_matches_rel :: proc(files, exclude: []Glob, rel: string, outside_explicit: bool) -> bool {
	matched := false
	for g in files {
		if cfg_glob_matches_path(g, rel, outside_explicit) {
			matched = true
			break
		}
	}
	if !matched { return false }
	for g in exclude {
		if cfg_glob_matches_path(g, rel, outside_explicit) {
			return false
		}
	}
	return true
}

// Returns the last matching `[[rules]].format` for `path`, if any.
@(private, optimization_mode = "favor_size")
config_rule_format_for_path :: proc(cfg: ^Project_Config, path: string, alloc: runtime.Allocator) -> (sp: engine.Spec, fr: engine.Framing, ok: bool) {
	if cfg == nil || !cfg.loaded || len(cfg.rules) == 0 { return nil, .Single, false }
	rel, outside, rok := config_path_rel(cfg, path, alloc)
	if !rok { return nil, .Single, false }
	defer delete(rel, alloc)
	if outside && !cfg.explicit { return nil, .Single, false }
	for &r in cfg.rules {
		if !r.has_format { continue }
		if rule_matches_rel(r.files, r.exclude, rel, outside) {
			sp, fr, ok = r.spec, r.framing, true
		}
	}
	return sp, fr, ok
}

// Returns the last matching `[[rules]].format` for `rel_from_root` (normalized relative to `cfg.root_dir`).
@(private, optimization_mode = "favor_size")
config_rule_format_for_rel :: proc(cfg: ^Project_Config, rel_from_root: string) -> (sp: engine.Spec, fr: engine.Framing, ok: bool) {
	if cfg == nil || !cfg.loaded || len(cfg.rules) == 0 || rel_from_root == "" { return nil, .Single, false }
	for &r in cfg.rules {
		if !r.has_format { continue }
		if rule_matches_rel(r.files, r.exclude, rel_from_root, false) {
			sp, fr, ok = r.spec, r.framing, true
		}
	}
	return sp, fr, ok
}

// ---- Shared option-group application (defaults + per-file rules)

@(private = "file", optimization_mode = "favor_size")
apply_compiled_read_opts :: proc(o: ^Options, ro: ^Compiled_Read_Opts, cli_set: bit_set[Cli_Flag; u128], is_rule: bool) -> (enc_set: bool) {
	mark :: proc "contextless" (o: ^Options, is_rule: bool) {
		if !is_rule { o.config_affected = true }
	}
	if ro.has_dups && .Dups not_in cli_set && (is_rule || !(o.command == .Run && ro.dups == .All)) {
		o.dups = ro.dups
		mark(o, is_rule)
	}
	if ro.has_yaml_schema && .Yaml_Schema not_in cli_set { o.yaml_schema, o.yaml_schema_set = ro.yaml_schema, true; mark(o, is_rule) }
	if ro.has_xml_arrays && .Xml_Arrays not_in cli_set { o.xml_arrays = ro.xml_arrays; if !is_rule { o.xml_arrays_set = true }; mark(o, is_rule) }
	if ro.has_unread_entities && .Unread_Entities not_in cli_set {
		if ro.unread_entities { o.xml_tolerate += {.Unread_Entity} } else { o.xml_tolerate -= {.Unread_Entity} }
		mark(o, is_rule)
	}
	if ro.has_non_finite && .Non_Finite not_in cli_set {
		if ro.non_finite { o.json_tolerate += {.Non_Finite} } else { o.json_tolerate -= {.Non_Finite} }
		mark(o, is_rule)
	}
	if ro.has_infer && .Infer not_in cli_set { o.infer, o.dsv_in.infer, o.dsv_out.infer = ro.infer, ro.infer, ro.infer; mark(o, is_rule) }
	if ro.has_delimiter && .Delimiter not_in cli_set { o.dsv_in.delimiter, o.dsv_in_set = ro.delimiter, true; mark(o, is_rule) }
	if ro.has_comment && .Comment not_in cli_set { o.dsv_in.comment, o.dsv_in_set = ro.comment, true; mark(o, is_rule) }
	if ro.has_no_header && .No_Header not_in cli_set {
		o.dsv_in.no_header = ro.no_header
		if ro.no_header { o.dsv_in_set = true }
		mark(o, is_rule)
	}
	if ro.has_ragged && .Ragged not_in cli_set {
		if ro.ragged { o.dsv_tolerate += {.Ragged}; o.dsv_in_set = true } else { o.dsv_tolerate -= {.Ragged} }
		mark(o, is_rule)
	}
	if ro.has_lazy_quotes && .Lazy_Quotes not_in cli_set {
		if ro.lazy_quotes { o.dsv_tolerate += {.Bare_Quote}; o.dsv_in_set = true } else { o.dsv_tolerate -= {.Bare_Quote} }
		mark(o, is_rule)
	}
	if ro.has_encoding && .Encoding not_in cli_set {
		o.encoding, o.encoding_set = ro.encoding, ro.encoding != .Auto
		enc_set = true
		mark(o, is_rule)
	}
	if ro.has_encoding_lossy && .Encoding_Lossy not_in cli_set {
		o.encoding_lossy = ro.encoding_lossy
		mark(o, is_rule)
	}
	return enc_set
}

@(private = "file", optimization_mode = "favor_size")
apply_compiled_schema_opts :: proc(o: ^Options, so: ^Compiled_Schema_Opts, cli_set: bit_set[Cli_Flag; u128], is_rule: bool) {
	if so.has_schema_ref && .Schema_Ref not_in cli_set { o.schema_ref = so.schema_ref; if !is_rule { o.config_affected = true } }
	if so.has_schema_draft && .Schema_Draft not_in cli_set { o.schema_draft = so.schema_draft; if !is_rule { o.config_affected = true } }
	if so.has_format_assert && .Format_Assert not_in cli_set { o.format_assert = so.format_assert; if !is_rule { o.config_affected = true } }
}

@(private = "file", optimization_mode = "favor_size")
apply_compiled_fmt_opts :: proc(o: ^Options, fo: ^Compiled_Fmt_Opts, cli_set: bit_set[Cli_Flag; u128], is_fmt, is_rule: bool) {
	mark :: proc "contextless" (o: ^Options, is_rule: bool) {
		if !is_rule { o.config_affected = true }
	}
	if (cli_set & bit_set[Cli_Flag; u128]{.Indent, .Tab, .Compact}) == {} {
		if is_rule {
			if fo.has_compact {
				o.compact = fo.compact
				if fo.compact { o.tab, o.indent_set = false, false }
			}
			if fo.has_tab {
				o.tab = fo.tab
				if fo.tab {
					o.compact, o.indent, o.indent_set = false, -1, true
				} else if o.indent < 0 {
					o.indent, o.indent_set = 2, false
				}
			}
			if fo.has_indent {
				o.compact, o.tab, o.indent, o.indent_set = false, false, fo.indent, true
			}
		} else {
			if fo.has_compact && fo.compact {
				o.compact, o.tab, o.indent_set = true, false, false
				o.config_affected = true
			} else if fo.has_tab && fo.tab {
				o.compact, o.tab, o.indent, o.indent_set = false, true, -1, true
				o.config_affected = true
			} else if fo.has_indent {
				o.compact, o.tab, o.indent, o.indent_set = false, false, fo.indent, true
				o.config_affected = true
			}
		}
	}
	if fo.has_sort_keys && .Sort_Keys not_in cli_set { o.sort_keys = fo.sort_keys; mark(o, is_rule) }
	if fo.has_ascii && .Ascii not_in cli_set { o.ascii = fo.ascii; mark(o, is_rule) }
	if is_fmt {
		if fo.has_out_delimiter && .Out_Delimiter not_in cli_set { o.dsv_out.delimiter, o.dsv_out_set = fo.out_delimiter, true; mark(o, is_rule) }
		if fo.has_out_comment && .Out_Comment not_in cli_set { o.dsv_out.comment, o.dsv_out_set = fo.out_comment, true; mark(o, is_rule) }
		if fo.has_out_no_header && .Out_No_Header not_in cli_set { o.dsv_out.no_header, o.dsv_out_set = fo.out_no_header, true; mark(o, is_rule) }
		if fo.has_crlf && .Crlf not_in cli_set { o.dsv_out.crlf, o.dsv_out_set = fo.crlf, true; mark(o, is_rule) }
		if fo.has_grow_header && .Grow_Header not_in cli_set { o.grow_header = fo.grow_header; mark(o, is_rule) }
	}
}

// ---- Invocation-level config application

// Applies invocation-wide `[defaults]`, `[files]`, `[check]`, `[fmt]` settings onto `o`
// for any option not explicitly set via CLI flags (`o.cli_set`).
@(private, optimization_mode = "favor_size")
apply_config_to_options :: proc(o: ^Options, cfg: ^Project_Config) {
	if o == nil || cfg == nil || !cfg.loaded { return }
	is_check := o.command == .Check || (o.command == .Schema && o.schema_verb == .Check)
	is_fmt := o.command == .Fmt
	is_edit := o.command == .Edit

	// [defaults]
	d := &cfg.defaults
	_ = apply_compiled_read_opts(o, &d.read, o.cli_set, is_rule = false)
	if d.has_color && .Color not_in o.cli_set { o.color_mode = d.color; o.config_affected = true }
	if len(d.lib_dirs) > 0 {
		for ld in d.lib_dirs { append(&o.lib_dirs, ld) }
		o.config_affected = true
	}
	if d.has_threads && .Threads not_in o.cli_set { o.threads = d.threads; o.config_affected = true }
	if d.has_max_depth && .Max_Depth not_in o.cli_set { o.budget.depth = d.max_depth; o.config_affected = true }
	if d.has_max_memory && .Max_Memory not_in o.cli_set { o.budget.memory = d.max_memory; o.config_affected = true }
	if d.has_max_steps && .Max_Steps not_in o.cli_set { o.budget.steps = d.max_steps; o.config_affected = true }
	if d.has_max_nodes && .Max_Nodes not_in o.cli_set { o.budget.nodes = d.max_nodes; o.config_affected = true }
	if d.has_expansion_limit && .Expansion_Limit not_in o.cli_set {
		o.budget.expansion = d.expansion_limit
		o.config_affected = true
	}

	// [files]
	if cfg.files.has_respect_gitignore && !cfg.files.respect_gitignore && .No_Ignore not_in o.cli_set {
		o.no_ignore = true
		o.config_affected = true
	}

	// Schema compiler options in [check] (`schema_ref`, `schema_draft`, `format_assert`) also apply
	// when compiling schemas for `fmt`, `run` (`xml_arrays = "schema"`), `diff`, `schema`, or `serve`.
	ck := &cfg.check
	if is_check || is_fmt || o.command == .Run || o.command == .Diff || o.command == .Schema || o.command == .Serve {
		apply_compiled_schema_opts(o, &ck.schema_opts, o.cli_set, is_rule = false)
	}
	if is_check {
		if ck.has_report && .Report not_in o.cli_set && o.update_baseline_file == "" {
			if !(o.check_filter != nil && ck.report == .Basic) && !(o.quarantine != "" && is_ci_report(ck.report)) {
				o.report, o.report_set = ck.report, true
				o.config_affected = true
			}
		}
		if ck.has_baseline && .Baseline not_in o.cli_set && !o.no_baseline && o.update_baseline_file == "" && o.quarantine == "" {
			o.baseline_file = ck.baseline
			o.config_affected = true
		}
		if ck.has_max_errors && .Max_Errors not_in o.cli_set { o.max_errors = ck.max_errors; o.config_affected = true }
		if len(ck.redact) > 0 && o.check_filter == nil {
			for rp in ck.redact { append(&o.redact_paths, rp) }
			o.config_affected = true
		}
		if ck.has_skip_bad && .Skip_Bad not_in o.cli_set && o.check_filter == nil {
			o.skip_bad = ck.skip_bad
			o.config_affected = true
		}
	}

	// [fmt]: applies to `fmt` and newly inserted values in `edit`, never plain `run` queries.
	if is_fmt || is_edit {
		fm := &cfg.fmt
		apply_compiled_fmt_opts(o, &fm.fmt_opts, o.cli_set, is_fmt, is_rule = false)
		if o.check && fm.has_report && .Report not_in o.cli_set && !(o.diff_preview && is_ci_report(fm.report)) {
			o.report, o.report_set = fm.report, true
			o.config_affected = true
		}
	}
}

// ---- Per-file policy resolution (CLI > matching [[rules]] > section defaults > built-in defaults)

@(private = "file", optimization_mode = "favor_size")
append_unique_str :: proc(list: ^[dynamic]string, val: string) {
	for s in list^ {
		if s == val { return }
	}
	append(list, val)
}

@(private, optimization_mode = "favor_size")
check_xml_arrays_schema_binding :: proc(o: ^Options, sp: engine.Spec, path: string, stderr_w: io.Writer) -> bool {
	if o.xml_arrays != .Schema || o.schema_file != "" { return true }
	if e, ok := engine.entry_of_spec(sp); ok && .Xml_Arrays in e.caps {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: %s: xml_arrays=schema requires a schema binding\n", path)
		}
		return false
	}
	return true
}

@(private, optimization_mode = "favor_size")
resolve_file_policy :: proc(
	o: ^Options,
	path: string,
	alloc: runtime.Allocator,
	track_rules := false,
) -> (fp: File_Policy) {
	fp = {
		schema_display = o.schema_file,
		opts           = o^,
		redact_paths   = make([dynamic]string, 0, len(o.redact_paths), alloc),
		matched_rules  = make([dynamic]int, 0, 4 if track_rules else 0, alloc),
		alloc          = alloc,
	}
	for rp in o.redact_paths {
		append_unique_str(&fp.redact_paths, rp)
	}

	cfg := o.project_config
	is_fmt_or_edit := o.command == .Fmt || o.command == .Edit

	if cfg != nil && cfg.loaded && len(cfg.rules) > 0 {
		if rel, outside, rok := config_path_rel(cfg, path, alloc); rok {
			defer delete(rel, alloc)
			if !outside || cfg.explicit {
				for &r, ri in cfg.rules {
					if !rule_matches_rel(r.files, r.exclude, rel, outside) { continue }
					if track_rules { append(&fp.matched_rules, ri + 1) }

					if r.has_format && .From not_in o.cli_set {
						fp.has_format, fp.spec, fp.framing = true, r.spec, r.framing
					}
					if r.has_schema && .Schema not_in o.cli_set {
						fp.opts.schema_file = r.schema_path
						fp.schema_display = r.schema_raw
					}
					apply_compiled_schema_opts(&fp.opts, &r.schema_opts, o.cli_set, is_rule = true)
					if apply_compiled_read_opts(&fp.opts, &r.read, o.cli_set, is_rule = true) {
						fp.encoding_from_rule = true
					}
					for rp in r.redact { append_unique_str(&fp.redact_paths, rp) }
					if r.has_skip_bad && .Skip_Bad not_in o.cli_set { fp.opts.skip_bad = r.skip_bad }
					cli_sheet_sel := (o.cli_set & {.Sheet, .Table, .Sheet_Range, .Defined_Name, .All_Sheets}) != {}
					if !cli_sheet_sel {
						if r.has_sheet {
							fp.opts.sheet_in.sheet = r.sheet
							fp.opts.sheet_in.selector = r.sheet_selector
							fp.opts.sheet_in.all_sheets = false
						}
						if r.has_all_sheets {
							fp.opts.sheet_in.all_sheets = r.all_sheets
							if r.all_sheets { fp.opts.sheet_in.sheet, fp.opts.sheet_in.selector = "", .Sheet }
						}
					}
					if r.has_header_row && .Header_Row not_in o.cli_set { fp.opts.sheet_in.header_row = r.header_row }
					if r.has_skip_hidden_sheets && .Skip_Hidden_Sheets not_in o.cli_set {
						if r.skip_hidden_sheets { fp.opts.sheet_in.flags += {.Skip_Hidden_Sheets} } else { fp.opts.sheet_in.flags -= {.Skip_Hidden_Sheets} }
					}
					if r.has_skip_hidden_rows && .Skip_Hidden_Rows not_in o.cli_set {
						if r.skip_hidden_rows { fp.opts.sheet_in.flags += {.Skip_Hidden_Rows} } else { fp.opts.sheet_in.flags -= {.Skip_Hidden_Rows} }
					}
					if r.has_skip_hidden_cols && .Skip_Hidden_Cols not_in o.cli_set {
						if r.skip_hidden_cols { fp.opts.sheet_in.flags += {.Skip_Hidden_Cols} } else { fp.opts.sheet_in.flags -= {.Skip_Hidden_Cols} }
					}
					if r.has_fill_merged && .Fill_Merged not_in o.cli_set {
						if r.fill_merged { fp.opts.sheet_in.flags += {.Fill_Merged} } else { fp.opts.sheet_in.flags -= {.Fill_Merged} }
					}
					if is_fmt_or_edit {
						apply_compiled_fmt_opts(&fp.opts, &r.fmt_opts, o.cli_set, o.command == .Fmt, is_rule = true)
					}
				}
			}
		}
	}

	if !fp.has_format {
		tmp := fp.opts
		tmp.project_config = nil
		fp.spec, fp.framing = detect_file_spec(&tmp, path, alloc)
	} else {
		fp.spec = promote_yaml_spec(&fp.opts, fp.spec)
		if fp.opts.sheet_in.all_sheets {
			if se, sok := engine.entry_of_spec(fp.spec); sok && se.family == .Sheet {
				fp.framing = .Single
			}
		}
	}
	if !fp.encoding_from_rule && .Encoding not_in o.cli_set && .Encoding_Lossy not_in o.cli_set {
		if fe, fe_ok := engine.entry_of_spec(fp.spec); fe_ok && fe.binary {
			fp.opts.encoding, fp.opts.encoding_set, fp.opts.encoding_lossy = .Auto, false, false
		}
	}
	return fp
}

// Creates a shallow per-file `Options` copy with `File_Policy` fields applied (borrowing slices from `fp`).
@(private, optimization_mode = "favor_size")
options_with_policy :: proc(o: ^Options, fp: ^File_Policy) -> Options {
	_ = o
	eff := fp.opts
	eff.redact_paths = fp.redact_paths
	if fp.has_format {
		eff.has_from = true
		eff.from_spec = fp.spec
		eff.from_framing = fp.framing
	}
	return eff
}

@(private, optimization_mode = "favor_size")
has_project_rules :: proc "contextless" (o: ^Options) -> bool {
	return o != nil && o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0
}

// Per-file resolved policy and derived `Options` copy; destroy via `file_policy_ctx_destroy`.
@(private)
File_Policy_Ctx :: struct {
	fp:      File_Policy,
	opts:    Options,
	applied: bool,
}

@(private, optimization_mode = "favor_size")
file_policy_ctx_init :: proc(base: ^Options, path: string, alloc: runtime.Allocator, explain := false, explain_w: io.Writer = {}, for_fmt := false) -> (ctx: File_Policy_Ctx) {
	ctx.opts = base^
	if has_project_rules(base) || explain {
		ctx.fp = resolve_file_policy(base, path, alloc, track_rules = explain)
		ctx.applied = true
		if explain { explain_print_file_policy(explain_w, path, &ctx.fp, for_fmt = for_fmt) }
		ctx.opts = options_with_policy(base, &ctx.fp)
	}
	return
}

@(private, optimization_mode = "favor_size")
file_policy_ctx_resolve :: proc(o: ^Options, raw_path: string, alloc: runtime.Allocator, explain := false, explain_w: io.Writer = {}, for_fmt := false) -> (path: string, ctx: File_Policy_Ctx) {
	frag_o: Options
	path, frag_o, _ = resolve_file_sheet_fragment(o, raw_path)
	ctx = file_policy_ctx_init(&frag_o, path, alloc, explain, explain_w, for_fmt)
	return
}

@(private, optimization_mode = "favor_size")
file_policy_ctx_destroy :: proc(ctx: ^File_Policy_Ctx) {
	if ctx != nil && ctx.applied {
		file_policy_destroy(&ctx.fp)
		ctx.applied = false
	}
}

@(private, optimization_mode = "favor_size")
resolve_file_xml_schema_desc :: proc(
	file_o, base_o: ^Options,
	caps: engine.Format_Caps,
	base_desc: ^engine.Schema_Description,
	xml_sc_cache: ^Schema_Cache,
	stdin_override: Maybe([]u8),
	stderr_w: io.Writer,
) -> (desc: ^engine.Schema_Description, ok: bool) {
	if file_o.xml_arrays != .Schema || file_o.schema_file == "" { return nil, true }
	if !has_project_rules(base_o) && base_o != nil && file_o.schema_file == base_o.schema_file && base_desc != nil {
		return base_desc, true
	}
	if .Xml_Arrays in caps && xml_sc_cache != nil {
		fsc, fsc_ok := schema_cache_get(xml_sc_cache, file_o, file_o.schema_file, stderr_w, stdin_override, strict_ddl_checks = false)
		if !fsc_ok { return nil, false }
		return fsc.description, true
	}
	return nil, true
}

// ---- Lazy multi-schema cache

@(private = "file")
Schema_Cache_Key :: struct {
	path:          string,
	ref_dir:       string,
	table:         string,
	has_draft:     bool,
	draft:         schema.Draft,
	format_assert:   bool,
	no_formats:      schema.String_Formats,
	dups:            tape.Duplicates,
	yaml_schema_set: bool,
	yaml_schema:    tape.Yaml_Dialect,
	yaml_merge:     bool,
	as_array:     bool, // DDL compiled as an array of rows (tabular validation)
}

@(private)
Schema_Cache :: struct {
	entries:             map[Schema_Cache_Key]^schema.Compiled,
	ref_indexes:         map[string]^Schema_Ref_Index,
	stdin_compiled:      ^schema.Compiled,
	stdin_array_compiled: ^schema.Compiled,
	// Bytes of the first stdin read, retained so a mixed-shape run (JSON
	// plus CSV inputs) compiles the second stdin slot from them instead of
	// re-reading an exhausted stdin pipe.
	stdin_bytes:         []u8,
	alloc:               runtime.Allocator,
}

@(private, optimization_mode = "favor_size")
schema_cache_init :: proc(sc: ^Schema_Cache, alloc: runtime.Allocator) {
	sc^ = {alloc = alloc}
	sc.entries.allocator = alloc
	sc.ref_indexes.allocator = alloc
}

@(private, optimization_mode = "favor_size")
schema_cache_destroy :: proc(sc: ^Schema_Cache) {
	if sc == nil { return }
	for k, v in sc.entries {
		delete(k.path, sc.alloc)
		delete(k.ref_dir, sc.alloc)
		delete(k.table, sc.alloc)
		schema.destroy(v)
	}
	delete(sc.entries)
	for dir_k, idx in sc.ref_indexes {
		delete(dir_k, sc.alloc)
		schema_ref_index_destroy(idx)
		free(idx, sc.alloc)
	}
	delete(sc.ref_indexes)
	if sc.stdin_compiled != nil {
		schema.destroy(sc.stdin_compiled)
	}
	if sc.stdin_array_compiled != nil {
		schema.destroy(sc.stdin_array_compiled)
	}
	if sc.stdin_bytes != nil {
		delete(sc.stdin_bytes, sc.alloc)
	}
	sc^ = {}
}

@(private = "file", optimization_mode = "favor_size")
schema_cache_ref_index :: proc(cache: ^Schema_Cache, o: ^Options, schema_path: string) -> ^Schema_Ref_Index {
	dir := o.schema_ref if o.schema_ref != "" else filepath.dir(schema_path)
	if dir == "" { dir = "." }
	if existing, ok := cache.ref_indexes[dir]; ok {
		return existing
	}
	idx, err := new(Schema_Ref_Index, cache.alloc)
	if err != nil || idx == nil { return nil }
	schema_ref_index_init(idx, cache.alloc)
	dk, dkerr := strings.clone(dir, cache.alloc)
	if dkerr != nil {
		schema_ref_index_destroy(idx)
		free(idx, cache.alloc)
		return nil
	}
	if _, merr := map_insert(&cache.ref_indexes, dk, idx); merr != nil {
		delete(dk, cache.alloc)
		schema_ref_index_destroy(idx)
		free(idx, cache.alloc)
		return nil
	}
	return idx
}

@(private, optimization_mode = "favor_size")
schema_cache_get :: proc(
	cache: ^Schema_Cache,
	o: ^Options,
	schema_path: string,
	stderr_w: io.Writer,
	stdin_override: Maybe([]u8) = nil,
	strict_ddl_checks := true,
) -> (^schema.Compiled, bool) {
	if schema_path == "" { return nil, true }
	if schema_path == "-" {
		slot := &cache.stdin_array_compiled if o.schema_as_array else &cache.stdin_compiled
		if slot^ != nil {
			return slot^, true
		}
		// A mixed-shape run needs both slots, but stdin can be read once:
		// compile the second slot from the bytes retained by the first.
		eff_override := stdin_override
		captured: []u8
		capture: ^[]u8 = nil
		if _, has_ov := stdin_override.?; !has_ov {
			if cache.stdin_bytes != nil {
				eff_override = cache.stdin_bytes
			} else {
				capture = &captured
			}
		}
		compiled, _, ok := compile_schema_file(o, schema_path, stderr_w, cache.alloc, eff_override, strict_ddl_checks = strict_ddl_checks, ref_index = schema_cache_ref_index(cache, o, schema_path), stdin_capture = capture)
		if captured != nil {
			cache.stdin_bytes = captured
		}
		if !ok { return nil, false }
		slot^ = compiled
		return compiled, true
	}
	dr, has_dr := o.schema_draft.?
	lookup := Schema_Cache_Key{
		path          = schema_path,
		ref_dir       = o.schema_ref,
		table         = o.schema_table,
		has_draft     = has_dr,
		draft         = dr if has_dr else .D2020_12,
		format_assert   = o.format_assert,
		no_formats      = o.no_formats,
		dups            = o.dups,
		yaml_schema_set = o.yaml_schema_set,
		yaml_schema   = o.yaml_schema,
		yaml_merge    = o.has_from && o.from_spec == engine.spec_of_id(.Yaml_Merge),
		as_array      = o.schema_as_array,
	}
	if cached, found := cache.entries[lookup]; found {
		return cached, true
	}
	compiled, _, ok := compile_schema_file(o, schema_path, stderr_w, cache.alloc, stdin_override, strict_ddl_checks = strict_ddl_checks, ref_index = schema_cache_ref_index(cache, o, schema_path))
	if !ok { return nil, false }
	kp, kperr := strings.clone(schema_path, cache.alloc)
	kr, krerr := strings.clone(o.schema_ref, cache.alloc)
	kt, kterr := strings.clone(o.schema_table, cache.alloc)
	if kperr != nil || krerr != nil || kterr != nil {
		delete(kp, cache.alloc)
		delete(kr, cache.alloc)
		delete(kt, cache.alloc)
		schema.destroy(compiled)
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return nil, false
	}
	owned_key := lookup
	owned_key.path = kp
	owned_key.ref_dir = kr
	owned_key.table = kt
	if rerr := reserve(&cache.entries, len(cache.entries) + 1); rerr != nil {
		delete(kp, cache.alloc)
		delete(kr, cache.alloc)
		delete(kt, cache.alloc)
		schema.destroy(compiled)
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return nil, false
	}
	cache.entries[owned_key] = compiled
	return compiled, true
}

// Whether `path` names a SQL DDL schema by extension.
@(private, optimization_mode = "favor_size")
is_ddl_schema_path :: proc (path: string) -> bool {
	ext := filepath.ext(path)
	return strings.equal_fold(ext, ".sql") || strings.equal_fold(ext, ".ddl")
}

// Whether validating `path` under `o` reads a whole table (CSV/TSV/DSV or a
// sheet), so a SQL DDL schema for it compiles as an array of row objects:
// each row against the selected table, keys across rows. Single-object
// inputs keep the row-object schema. A sheet counts only as a single
// header-row table: `--all-sheets` (a workbook object) and `--no-header`
// (rows are arrays) do not.
@(private, optimization_mode = "favor_size")
schema_array_for_file :: proc(o: ^Options, path: string, alloc: runtime.Allocator) -> bool {
	sp, _ := detect_file_spec(o, path, alloc)
	e, ok := engine.entry_of_spec(sp)
	return ok && schema_array_for_entry(o, e)
}

// After per-file policy resolution: `--table` with no schema for this file
// (no CLI `--schema`, no config rule supplying one) would be silently
// ignored, so it is a usage error naming the file. Writes the diagnostic
// to `stderr_w` and returns true when it fires.
@(private, optimization_mode = "favor_size")
schema_table_without_schema :: proc(file_o: ^Options, path: string, stderr_w: io.Writer) -> bool {
	if file_o.schema_table == "" || file_o.schema_file != "" { return false }
	shown := path if path != "" else "-"
	if stderr_w.procedure != nil {
		fmt.wprintf(stderr_w, "stury: %s: --table %q requires a SQL DDL schema, but no schema applies to this file (pass --schema FILE or a config rule with schema)\n", shown, file_o.schema_table)
	}
	return true
}

// `schema_array_for_file` for an already-resolved entry.
@(private, optimization_mode = "favor_size")
schema_array_for_entry :: proc(o: ^Options, e: engine.Format_Entry) -> bool {
	if o.records { return false }
	if o.slurp { return true }
	if e.family == .Sheet {
		return !o.sheet_in.all_sheets && !o.dsv_in.no_header && !o.sheet_in.no_header
	}
	if e.family == .Parquet || e.family == .Arrow {
		return true
	}
	return e.tabular
}

// ---- `base_dir` resolution (CLI `--baseline-root` > `config_dir` > `baseline_root_dir`)

@(private, optimization_mode = "favor_size")
resolve_report_base_dir :: proc(
	o: ^Options,
	bl_path: string,
	stderr_w: io.Writer,
	alloc: runtime.Allocator,
) -> (base_dir: string, ok: bool) {
	if o.baseline_root != "" {
		if !os.is_dir(o.baseline_root) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: --baseline-root %s is not a directory\n", o.baseline_root)
			}
			return "", false
		}
		bd, err := ci_resolve_abs_clean(o.baseline_root, alloc)
		if err != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return "", false
		}
		return bd, true
	}
	if o.project_config != nil && o.project_config.loaded {
		bd, err := strings.clone(o.project_config.root_dir, alloc)
		if err != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return "", false
		}
		return bd, true
	}
	if bl_path != "" {
		bd, err := baseline_root_dir(bl_path, alloc)
		if err != nil {
			if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
			return "", false
		}
		return bd, true
	}
	return "", true
}
