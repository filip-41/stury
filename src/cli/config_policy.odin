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
	if d.has_dups && .Dups not_in o.cli_set {
		// `--dups all` is not allowed in query mode (jq/SQL/JSONPath/XPath/CSS have unique-key last-wins semantics).
		if !(o.command == .Run && d.dups == .All) {
			o.dups = d.dups
			o.config_affected = true
		}
	}
	if d.has_yaml_schema && .Yaml_Schema not_in o.cli_set { o.yaml_schema, o.yaml_schema_set = d.yaml_schema, true; o.config_affected = true }
	if d.has_xml_arrays && .Xml_Arrays not_in o.cli_set { o.xml_arrays, o.xml_arrays_set = d.xml_arrays, true; o.config_affected = true }
	if d.has_unread_entities && .Unread_Entities not_in o.cli_set {
		if d.unread_entities { o.xml_tolerate += {.Unread_Entity} }
		o.config_affected = true
	}
	if d.has_non_finite && .Non_Finite not_in o.cli_set {
		if d.non_finite { o.json_tolerate += {.Non_Finite} }
		o.config_affected = true
	}
	if d.has_infer && .Infer not_in o.cli_set { o.infer, o.dsv_in.infer = d.infer, d.infer; o.config_affected = true }
	if d.has_delimiter && .Delimiter not_in o.cli_set { o.dsv_in.delimiter, o.dsv_in_set = d.delimiter, true; o.config_affected = true }
	if d.has_comment && .Comment not_in o.cli_set { o.dsv_in.comment, o.dsv_in_set = d.comment, true; o.config_affected = true }
	if d.has_no_header && .No_Header not_in o.cli_set {
		o.dsv_in.no_header = d.no_header
		if d.no_header { o.dsv_in_set = true }
		o.config_affected = true
	}
	if d.has_ragged && .Ragged not_in o.cli_set {
		if d.ragged { o.dsv_tolerate += {.Ragged}; o.dsv_in_set = true }
		o.config_affected = true
	}
	if d.has_lazy_quotes && .Lazy_Quotes not_in o.cli_set {
		if d.lazy_quotes { o.dsv_tolerate += {.Bare_Quote}; o.dsv_in_set = true }
		o.config_affected = true
	}
	if d.has_encoding && .Encoding not_in o.cli_set {
		o.encoding, o.encoding_set = d.encoding, d.encoding != .Auto
		o.config_affected = true
	}
	if d.has_encoding_lossy && .Encoding_Lossy not_in o.cli_set {
		o.encoding_lossy = d.encoding_lossy
		o.config_affected = true
	}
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
		if ck.has_schema_ref && .Schema_Ref not_in o.cli_set { o.schema_ref = ck.schema_ref; o.config_affected = true }
		if ck.has_schema_draft && .Schema_Draft not_in o.cli_set { o.schema_draft = ck.schema_draft; o.config_affected = true }
		if ck.has_format_assert && .Format_Assert not_in o.cli_set { o.format_assert = ck.format_assert; o.config_affected = true }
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
		cli_layout := (o.cli_set & {.Indent, .Tab, .Compact}) != {}
		if !cli_layout {
			if fm.has_compact && fm.compact {
				o.compact, o.tab, o.indent_set = true, false, false
				o.config_affected = true
			} else if fm.has_tab && fm.tab {
				o.compact, o.tab, o.indent, o.indent_set = false, true, -1, true
				o.config_affected = true
			} else if fm.has_indent {
				o.compact, o.tab, o.indent, o.indent_set = false, false, fm.indent, true
				o.config_affected = true
			}
		}
		if fm.has_sort_keys && .Sort_Keys not_in o.cli_set { o.sort_keys = fm.sort_keys; o.config_affected = true }
		if fm.has_ascii && .Ascii not_in o.cli_set { o.ascii = fm.ascii; o.config_affected = true }
		if o.check && fm.has_report && .Report not_in o.cli_set && !(o.diff_preview && is_ci_report(fm.report)) {
			o.report, o.report_set = fm.report, true
			o.config_affected = true
		}
		if is_fmt {
			if fm.has_out_delimiter && .Out_Delimiter not_in o.cli_set { o.dsv_out.delimiter, o.dsv_out_set = fm.out_delimiter, true; o.config_affected = true }
			if fm.has_out_comment && .Out_Comment not_in o.cli_set { o.dsv_out.comment, o.dsv_out_set = fm.out_comment, true; o.config_affected = true }
			if fm.has_out_no_header && .Out_No_Header not_in o.cli_set { o.dsv_out.no_header, o.dsv_out_set = fm.out_no_header, true; o.config_affected = true }
			if fm.has_crlf && .Crlf not_in o.cli_set { o.dsv_out.crlf, o.dsv_out_set = fm.crlf, true; o.config_affected = true }
			if fm.has_grow_header && .Grow_Header not_in o.cli_set { o.grow_header = fm.grow_header; o.config_affected = true }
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
		schema_path    = o.schema_file,
		schema_display = o.schema_file,
		schema_ref     = o.schema_ref,
		schema_draft   = o.schema_draft,
		format_assert  = o.format_assert,
		dups           = o.dups,
		yaml_schema    = o.yaml_schema,
		yaml_set       = o.yaml_schema_set,
		xml_arrays     = o.xml_arrays,
		xml_tolerate   = o.xml_tolerate,
		json_tolerate  = o.json_tolerate,
		dsv_in         = o.dsv_in,
		dsv_in_set     = o.dsv_in_set,
		dsv_tolerate   = o.dsv_tolerate,
		infer          = o.infer,
		skip_bad       = o.skip_bad,
		encoding       = o.encoding,
		encoding_set   = o.encoding_set,
		encoding_lossy = o.encoding_lossy,
		redact_paths   = make([dynamic]string, 0, len(o.redact_paths), alloc),
		indent         = o.indent,
		indent_set     = o.indent_set,
		tab            = o.tab,
		compact        = o.compact,
		sort_keys      = o.sort_keys,
		ascii          = o.ascii,
		dsv_out        = o.dsv_out,
		dsv_out_set    = o.dsv_out_set,
		grow_header    = o.grow_header,
		sheet_in       = o.sheet_in,
		matched_rules  = make([dynamic]int, 0, 4 if track_rules else 0, alloc),
		alloc          = alloc,
	}
	for rp in o.redact_paths {
		append_unique_str(&fp.redact_paths, rp)
	}

	cfg := o.project_config
	is_fmt_or_edit := o.command == .Fmt || o.command == .Edit
	cli_layout := (o.cli_set & {.Indent, .Tab, .Compact}) != {}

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
						fp.schema_path = r.schema_path
						fp.schema_display = r.schema_raw
					}
					if r.has_schema_ref && .Schema_Ref not_in o.cli_set { fp.schema_ref = r.schema_ref }
					if r.has_schema_draft && .Schema_Draft not_in o.cli_set { fp.schema_draft = r.schema_draft }
					if r.has_format_assert && .Format_Assert not_in o.cli_set { fp.format_assert = r.format_assert }
					if r.has_dups && .Dups not_in o.cli_set { fp.dups = r.dups }
					if r.has_yaml_schema && .Yaml_Schema not_in o.cli_set { fp.yaml_schema, fp.yaml_set = r.yaml_schema, true }
					if r.has_xml_arrays && .Xml_Arrays not_in o.cli_set { fp.xml_arrays = r.xml_arrays }
					if r.has_unread_entities && .Unread_Entities not_in o.cli_set {
						if r.unread_entities { fp.xml_tolerate += {.Unread_Entity} } else { fp.xml_tolerate -= {.Unread_Entity} }
					}
					if r.has_non_finite && .Non_Finite not_in o.cli_set {
						if r.non_finite { fp.json_tolerate += {.Non_Finite} } else { fp.json_tolerate -= {.Non_Finite} }
					}
					if r.has_infer && .Infer not_in o.cli_set { fp.infer, fp.dsv_in.infer = r.infer, r.infer }
					if r.has_delimiter && .Delimiter not_in o.cli_set { fp.dsv_in.delimiter, fp.dsv_in_set = r.delimiter, true }
					if r.has_comment && .Comment not_in o.cli_set { fp.dsv_in.comment, fp.dsv_in_set = r.comment, true }
					if r.has_no_header && .No_Header not_in o.cli_set {
						fp.dsv_in.no_header = r.no_header
						if r.no_header { fp.dsv_in_set = true }
					}
					if r.has_ragged && .Ragged not_in o.cli_set {
						if r.ragged { fp.dsv_tolerate += {.Ragged}; fp.dsv_in_set = true } else { fp.dsv_tolerate -= {.Ragged} }
					}
					if r.has_lazy_quotes && .Lazy_Quotes not_in o.cli_set {
						if r.lazy_quotes { fp.dsv_tolerate += {.Bare_Quote}; fp.dsv_in_set = true } else { fp.dsv_tolerate -= {.Bare_Quote} }
					}
					if r.has_encoding && .Encoding not_in o.cli_set {
						fp.encoding, fp.encoding_set, fp.encoding_from_rule = r.encoding, r.encoding != .Auto, true
					}
					if r.has_encoding_lossy && .Encoding_Lossy not_in o.cli_set {
						fp.encoding_lossy = r.encoding_lossy
					}
					for rp in r.redact { append_unique_str(&fp.redact_paths, rp) }
					if r.has_skip_bad && .Skip_Bad not_in o.cli_set { fp.skip_bad = r.skip_bad }
					cli_sheet_sel := (o.cli_set & {.Sheet, .Table, .Sheet_Range, .Defined_Name, .All_Sheets}) != {}
					if !cli_sheet_sel {
						if r.has_sheet {
							fp.sheet_in.sheet = r.sheet
							fp.sheet_in.selector = r.sheet_selector
							fp.sheet_in.all_sheets = false
						}
						if r.has_all_sheets {
							fp.sheet_in.all_sheets = r.all_sheets
							if r.all_sheets { fp.sheet_in.sheet, fp.sheet_in.selector = "", .Sheet }
						}
					}
					if r.has_header_row && .Header_Row not_in o.cli_set { fp.sheet_in.header_row = r.header_row }
					if r.has_skip_hidden_sheets && .Skip_Hidden_Sheets not_in o.cli_set {
						if r.skip_hidden_sheets { fp.sheet_in.flags += {.Skip_Hidden_Sheets} } else { fp.sheet_in.flags -= {.Skip_Hidden_Sheets} }
					}
					if r.has_skip_hidden_rows && .Skip_Hidden_Rows not_in o.cli_set {
						if r.skip_hidden_rows { fp.sheet_in.flags += {.Skip_Hidden_Rows} } else { fp.sheet_in.flags -= {.Skip_Hidden_Rows} }
					}
					if r.has_skip_hidden_cols && .Skip_Hidden_Cols not_in o.cli_set {
						if r.skip_hidden_cols { fp.sheet_in.flags += {.Skip_Hidden_Cols} } else { fp.sheet_in.flags -= {.Skip_Hidden_Cols} }
					}
					if r.has_fill_merged && .Fill_Merged not_in o.cli_set {
						if r.fill_merged { fp.sheet_in.flags += {.Fill_Merged} } else { fp.sheet_in.flags -= {.Fill_Merged} }
					}
					if is_fmt_or_edit {
						if !cli_layout {
							if r.has_compact {
								fp.compact = r.compact
								if r.compact { fp.tab, fp.indent_set = false, false }
							}
							if r.has_tab {
								fp.tab = r.tab
								if r.tab {
									fp.compact, fp.indent, fp.indent_set = false, -1, true
								} else if fp.indent < 0 {
									fp.indent, fp.indent_set = 2, false
								}
							}
							if r.has_indent {
								fp.compact, fp.tab, fp.indent, fp.indent_set = false, false, r.indent, true
							}
						}
						if r.has_sort_keys && .Sort_Keys not_in o.cli_set { fp.sort_keys = r.sort_keys }
						if r.has_ascii && .Ascii not_in o.cli_set { fp.ascii = r.ascii }
						if o.command == .Fmt {
							if r.has_out_delimiter && .Out_Delimiter not_in o.cli_set { fp.dsv_out.delimiter, fp.dsv_out_set = r.out_delimiter, true }
							if r.has_out_comment && .Out_Comment not_in o.cli_set { fp.dsv_out.comment, fp.dsv_out_set = r.out_comment, true }
							if r.has_out_no_header && .Out_No_Header not_in o.cli_set { fp.dsv_out.no_header, fp.dsv_out_set = r.out_no_header, true }
							if r.has_crlf && .Crlf not_in o.cli_set { fp.dsv_out.crlf, fp.dsv_out_set = r.crlf, true }
							if r.has_grow_header && .Grow_Header not_in o.cli_set { fp.grow_header = r.grow_header }
						}
					}
				}
			}
		}
	}

	if !fp.has_format {
		tmp := o^
		tmp.project_config = nil
		tmp.yaml_schema = fp.yaml_schema
		tmp.yaml_schema_set = fp.yaml_set
		tmp.sheet_in = fp.sheet_in
		fp.spec, fp.framing = detect_file_spec(&tmp, path, alloc)
	} else {
		tmp := Options{yaml_schema = fp.yaml_schema, yaml_schema_set = fp.yaml_set}
		fp.spec = promote_yaml_spec(&tmp, fp.spec)
		if fp.sheet_in.all_sheets {
			if se, sok := engine.entry_of_spec(fp.spec); sok && se.family == .Sheet {
				fp.framing = .Single
			}
		}
	}
	if !fp.encoding_from_rule && .Encoding not_in o.cli_set && .Encoding_Lossy not_in o.cli_set {
		if fe, fe_ok := engine.entry_of_spec(fp.spec); fe_ok && fe.binary {
			fp.encoding, fp.encoding_set, fp.encoding_lossy = .Auto, false, false
		}
	}
	return fp
}

// Creates a shallow per-file `Options` copy with `File_Policy` fields applied (borrowing slices from `fp`).
@(private, optimization_mode = "favor_size")
options_with_policy :: proc(o: ^Options, fp: ^File_Policy) -> Options {
	eff := o^
	if fp.has_format {
		eff.has_from = true
		eff.from_spec = fp.spec
		eff.from_framing = fp.framing
	}
	eff.schema_file = fp.schema_path
	eff.schema_ref = fp.schema_ref
	eff.schema_draft = fp.schema_draft
	eff.format_assert = fp.format_assert
	eff.dups = fp.dups
	eff.yaml_schema = fp.yaml_schema
	eff.yaml_schema_set = fp.yaml_set
	eff.xml_arrays = fp.xml_arrays
	eff.xml_tolerate = fp.xml_tolerate
	eff.json_tolerate = fp.json_tolerate
	eff.dsv_in = fp.dsv_in
	eff.dsv_in_set = fp.dsv_in_set
	eff.dsv_tolerate = fp.dsv_tolerate
	eff.infer = fp.infer
	eff.skip_bad = fp.skip_bad
	eff.encoding = fp.encoding
	eff.encoding_set = fp.encoding_set
	eff.encoding_lossy = fp.encoding_lossy
	eff.redact_paths = fp.redact_paths
	eff.indent = fp.indent
	eff.indent_set = fp.indent_set
	eff.tab = fp.tab
	eff.compact = fp.compact
	eff.sort_keys = fp.sort_keys
	eff.ascii = fp.ascii
	eff.dsv_out = fp.dsv_out
	eff.dsv_out_set = fp.dsv_out_set
	eff.grow_header = fp.grow_header
	eff.sheet_in = fp.sheet_in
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
