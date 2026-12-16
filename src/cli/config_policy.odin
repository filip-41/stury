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

@(private, optimization_mode = "favor_size")
cfg_glob_matches_path :: proc(g: Glob, rel: string, outside_explicit: bool) -> bool {
	if outside_explicit {
		if g.anchored || g.dir_only { return false }
		return glob_matches(g, rel, false, DEFAULT_IGNORE_CASE)
	}
	return glob_matches(g, rel, false, DEFAULT_IGNORE_CASE) || (g.dir_only && glob_matches_dir_ancestor(g, rel, DEFAULT_IGNORE_CASE))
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

@(private, optimization_mode = "favor_size")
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
	return config_rule_format_for_rel(cfg, rel, outside)
}

// Returns the last matching `[[rules]].format` for `rel_from_root` (normalized relative to `cfg.root_dir`).
@(private, optimization_mode = "favor_size")
config_rule_format_for_rel :: proc(cfg: ^Project_Config, rel_from_root: string, outside := false) -> (sp: engine.Spec, fr: engine.Framing, ok: bool) {
	if cfg == nil || !cfg.loaded || len(cfg.rules) == 0 || rel_from_root == "" { return nil, .Single, false }
	for &r in cfg.rules {
		if !r.has_format { continue }
		if rule_matches_rel(r.files, r.exclude, rel_from_root, outside) {
			sp, fr, ok = r.spec, r.framing, true
		}
	}
	return sp, fr, ok
}

// ---- Shared option-group application (defaults + per-file rules)

@(private = "file", optimization_mode = "favor_size")
apply_compiled_read_opts :: proc(o: ^Options, ro: ^Compiled_Read_Opts, cli_set: Cli_Flags, is_rule: bool) -> (enc_set: bool) {
	if ro.has_dups && .Dups not_in cli_set && (is_rule || !(o.command == .Run && ro.dups == .All)) {
		o.dups, o.config_affected = ro.dups, true
	}
	if ro.has_yaml_schema && .Yaml_Schema not_in cli_set { o.yaml_schema, o.yaml_schema_set, o.config_affected = ro.yaml_schema, true, true }
	if ro.has_xml_arrays && .Xml_Arrays not_in cli_set { o.xml_arrays, o.config_affected = ro.xml_arrays, true }
	if ro.has_unread_entities && .Unread_Entities not_in cli_set {
		if ro.unread_entities { o.xml_tolerate += {.Unread_Entity} } else { o.xml_tolerate -= {.Unread_Entity} }
		o.config_affected = true
	}
	if ro.has_non_finite && .Non_Finite not_in cli_set {
		if ro.non_finite { o.json_tolerate += {.Non_Finite} } else { o.json_tolerate -= {.Non_Finite} }
		o.config_affected = true
	}
	if ro.has_infer && .Infer not_in cli_set { o.infer, o.dsv_in.infer, o.dsv_out.infer, o.config_affected = ro.infer, ro.infer, ro.infer, true }
	if ro.has_delimiter && .Delimiter not_in cli_set { o.dsv_in.delimiter, o.dsv_in_set, o.config_affected = ro.delimiter, true, true }
	if ro.has_comment && .Comment not_in cli_set { o.dsv_in.comment, o.dsv_in_set, o.config_affected = ro.comment, true, true }
	if ro.has_no_header && .No_Header not_in cli_set {
		o.dsv_in.no_header, o.config_affected = ro.no_header, true
		if ro.no_header { o.dsv_in_set = true }
	}
	if ro.has_ragged && .Ragged not_in cli_set {
		if ro.ragged { o.dsv_tolerate += {.Ragged}; o.dsv_in_set = true } else { o.dsv_tolerate -= {.Ragged} }
		o.config_affected = true
	}
	if ro.has_lazy_quotes && .Lazy_Quotes not_in cli_set {
		if ro.lazy_quotes { o.dsv_tolerate += {.Bare_Quote}; o.dsv_in_set = true } else { o.dsv_tolerate -= {.Bare_Quote} }
		o.config_affected = true
	}
	if ro.has_encoding && .Encoding not_in cli_set {
		o.encoding, o.config_affected = ro.encoding, true
		enc_set = true
	}
	if ro.has_encoding_lossy && .Encoding_Lossy not_in cli_set {
		o.encoding_lossy, o.config_affected = ro.encoding_lossy, true
		enc_set = true
	}
	return enc_set
}

@(private, optimization_mode = "favor_size")
apply_compiled_schema_opts :: proc(o: ^Options, so: ^Compiled_Schema_Opts, cli_set: Cli_Flags) {
	if so.has_schema_ref && .Schema_Ref not_in cli_set { o.schema_ref, o.config_affected = so.schema_ref, true }
	if so.has_schema_draft && .Schema_Draft not_in cli_set { o.schema_draft, o.config_affected = so.schema_draft, true }
	if so.has_format_assert && .Format_Assert not_in cli_set { o.format_assert, o.config_affected = so.format_assert, true }
}

@(private = "file", optimization_mode = "favor_size")
apply_compiled_fmt_opts :: proc(o: ^Options, fo: ^Compiled_Fmt_Opts, cli_set: Cli_Flags, is_fmt: bool) {
	if (cli_set & Cli_Flags{.Indent, .Tab, .Compact}) == {} {
		if fo.has_compact {
			o.compact = fo.compact
			if fo.compact {
				o.tab, o.indent_set, o.config_affected = false, false, true
				if o.indent < 0 { o.indent = 2 }
			}
		}
		if fo.has_tab {
			o.tab = fo.tab
			if fo.tab {
				o.compact, o.indent, o.indent_set, o.config_affected = false, -1, true, true
			} else if o.indent < 0 {
				o.indent, o.indent_set = 2, false
			}
		}
		if fo.has_indent {
			o.compact, o.tab, o.indent, o.indent_set, o.config_affected = false, false, fo.indent, true, true
		}
	}
	if fo.has_sort_keys && .Sort_Keys not_in cli_set { o.sort_keys, o.config_affected = fo.sort_keys, true }
	if fo.has_ascii && .Ascii not_in cli_set { o.ascii, o.config_affected = fo.ascii, true }
	if is_fmt {
		if fo.has_out_delimiter && .Out_Delimiter not_in cli_set { o.dsv_out.delimiter, o.dsv_out_set, o.config_affected = fo.out_delimiter, true, true }
		if fo.has_out_comment && .Out_Comment not_in cli_set { o.dsv_out.comment, o.dsv_out_set, o.config_affected = fo.out_comment, true, true }
		if fo.has_out_no_header && .Out_No_Header not_in cli_set { o.dsv_out.no_header, o.dsv_out_set, o.config_affected = fo.out_no_header, true, true }
		if fo.has_crlf && .Crlf not_in cli_set { o.dsv_out.crlf, o.dsv_out_set, o.config_affected = fo.crlf, true, true }
		if fo.has_grow_header && .Grow_Header not_in cli_set { o.grow_header, o.config_affected = fo.grow_header, true }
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
		apply_compiled_schema_opts(o, &ck.schema_opts, o.cli_set)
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
		apply_compiled_fmt_opts(o, &fm.fmt_opts, o.cli_set, is_fmt)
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

@(private = "file", optimization_mode = "favor_size")
resolve_file_policy :: proc(
	o: ^Options,
	path: string,
	alloc: runtime.Allocator,
	track_rules := false,
) -> (fp: File_Policy) {
	fp = {
		schema_display = o.schema_file,
		opts           = o^,
		matched_rules  = make([dynamic]int, 0, 4 if track_rules else 0, alloc),
	}
	fp.opts.redact_paths = make([dynamic]string, 0, len(o.redact_paths), alloc)
	for rp in o.redact_paths {
		append_unique_str(&fp.opts.redact_paths, rp)
	}

	cfg := o.project_config
	is_fmt_or_edit := o.command == .Fmt || o.command == .Edit
	cli_sheet_sel := (o.cli_set & {.Sheet, .Sheet_Range, .Defined_Name, .All_Sheets}) != {} || (.Table in o.cli_set && o.sheet_in.selector == .Table)
	cli_sheet_flags: tape.Sheet_Flags
	if .Skip_Hidden_Sheets in o.cli_set { cli_sheet_flags += {.Skip_Hidden_Sheets} }
	if .Skip_Hidden_Rows in o.cli_set   { cli_sheet_flags += {.Skip_Hidden_Rows} }
	if .Skip_Hidden_Cols in o.cli_set   { cli_sheet_flags += {.Skip_Hidden_Cols} }
	if .Fill_Merged in o.cli_set        { cli_sheet_flags += {.Fill_Merged} }
	encoding_from_rule := false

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
					apply_compiled_schema_opts(&fp.opts, &r.schema_opts, o.cli_set)
					if apply_compiled_read_opts(&fp.opts, &r.read, o.cli_set, is_rule = true) {
						encoding_from_rule = true
					}
					for rp in r.redact { append_unique_str(&fp.opts.redact_paths, rp) }
					if r.has_skip_bad && .Skip_Bad not_in o.cli_set { fp.opts.skip_bad = r.skip_bad }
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
					if mask := r.sheet_flags_set - cli_sheet_flags; mask != {} {
						fp.opts.sheet_in.flags = (fp.opts.sheet_in.flags - mask) + (r.sheet_flags & mask)
					}
					if is_fmt_or_edit {
						apply_compiled_fmt_opts(&fp.opts, &r.fmt_opts, o.cli_set, o.command == .Fmt)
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
	strip_binary_encoding(&fp.opts, fp.spec, o.cli_set, encoding_from_rule)
	return fp
}

@(private = "file", optimization_mode = "favor_size")
strip_binary_encoding :: proc(o: ^Options, sp: engine.Spec, cli_set: Cli_Flags, from_rule: bool) {
	if from_rule || .Encoding in cli_set || .Encoding_Lossy in cli_set { return }
	if fe, fe_ok := engine.entry_of_spec(sp); fe_ok && fe.binary {
		o.encoding, o.encoding_lossy = .Auto, false
	}
}

@(private, optimization_mode = "favor_size")
has_project_rules :: proc "contextless" (o: ^Options) -> bool {
	return o != nil && o.project_config != nil && o.project_config.loaded && len(o.project_config.rules) > 0
}

// Per-file resolved policy and derived `Options` copy; destroy via `file_policy_ctx_destroy`.
@(private)
File_Policy_Ctx :: struct {
	spec:    engine.Spec,
	opts:    Options,
	applied: bool,
}

@(private, optimization_mode = "favor_size")
file_policy_ctx_init :: proc(base: ^Options, path: string, alloc: runtime.Allocator, explain := false, explain_w: io.Writer = {}, for_fmt := false) -> (ctx: File_Policy_Ctx) {
	ctx.opts = base^
	if has_project_rules(base) || explain {
		fp := resolve_file_policy(base, path, alloc, track_rules = explain)
		defer delete(fp.matched_rules)
		if explain { explain_print_file_policy(explain_w, path, &fp, for_fmt = for_fmt) }
		ctx.spec = fp.spec
		ctx.opts = fp.opts
		if fp.has_format {
			ctx.opts.has_from = true
			ctx.opts.from_spec = fp.spec
			ctx.opts.from_framing = fp.framing
		}
		ctx.applied = true
	} else if (base.encoding != .Auto || base.encoding_lossy) && .Encoding not_in base.cli_set && .Encoding_Lossy not_in base.cli_set {
		sp, _ := detect_file_spec(&ctx.opts, path, alloc)
		strip_binary_encoding(&ctx.opts, sp, base.cli_set, false)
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
		delete(ctx.opts.redact_paths)
		ctx.opts.redact_paths = nil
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
	yaml_merge:        bool,
	as_array:          bool, // DDL compiled as an array of rows (tabular validation)
	strict_ddl_checks: bool,
}

@(private)
Schema_Cache :: struct {
	entries:     map[Schema_Cache_Key]^schema.Compiled,
	ref_indexes: map[string]^Schema_Ref_Index,
	// Bytes of the first stdin read, retained so subsequent compilations with
	// different options (e.g. mixed-shape runs or per-file rules) reuse them
	// instead of re-reading an exhausted stdin pipe.
	stdin_bytes: []u8,
	alloc:       runtime.Allocator,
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
	if dkerr != nil || reserve(&cache.ref_indexes, len(cache.ref_indexes) + 1) != nil {
		delete(dk, cache.alloc)
		schema_ref_index_destroy(idx)
		free(idx, cache.alloc)
		return nil
	}
	cache.ref_indexes[dk] = idx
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
	dr, has_dr := o.schema_draft.?
	lookup := Schema_Cache_Key{
		path            = schema_path,
		ref_dir         = o.schema_ref,
		table           = o.schema_table,
		has_draft       = has_dr,
		draft           = dr if has_dr else .D2020_12,
		format_assert   = o.format_assert,
		no_formats      = o.no_formats,
		dups            = o.dups,
		yaml_schema_set = o.yaml_schema_set,
		yaml_schema     = o.yaml_schema,
		yaml_merge        = o.has_from && o.from_spec == engine.spec_of_id(.Yaml_Merge),
		as_array          = o.schema_as_array,
		strict_ddl_checks = strict_ddl_checks,
	}
	if cached, found := cache.entries[lookup]; found {
		return cached, true
	}
	eff_override := stdin_override
	captured: []u8
	capture: ^[]u8 = nil
	if schema_path == "-" {
		if _, has_ov := stdin_override.?; !has_ov {
			if cache.stdin_bytes != nil {
				eff_override = cache.stdin_bytes
			} else {
				capture = &captured
			}
		}
	}
	compiled, _, ok := compile_schema_file(o, schema_path, stderr_w, cache.alloc, eff_override, strict_ddl_checks = strict_ddl_checks, ref_index = schema_cache_ref_index(cache, o, schema_path), stdin_capture = capture)
	if captured != nil {
		cache.stdin_bytes = captured
	}
	if !ok { return nil, false }
	kp, kperr := strings.clone(schema_path, cache.alloc)
	kr, krerr := strings.clone(o.schema_ref, cache.alloc)
	kt, kterr := strings.clone(o.schema_table, cache.alloc)
	if kperr != nil || krerr != nil || kterr != nil || reserve(&cache.entries, len(cache.entries) + 1) != nil {
		delete(kp, cache.alloc)
		delete(kr, cache.alloc)
		delete(kt, cache.alloc)
		schema.destroy(compiled)
		return nil, cfg_oom(stderr_w)
	}
	owned_key := lookup
	owned_key.path = kp
	owned_key.ref_dir = kr
	owned_key.table = kt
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
	err: runtime.Allocator_Error
	if o.baseline_root != "" {
		if !os.is_dir(o.baseline_root) {
			if stderr_w.procedure != nil {
				fmt.wprintf(stderr_w, "stury: error: --baseline-root %s is not a directory\n", o.baseline_root)
			}
			return "", false
		}
		base_dir, err = ci_resolve_abs_clean(o.baseline_root, alloc)
	} else if o.project_config != nil && o.project_config.loaded {
		base_dir, err = strings.clone(o.project_config.root_dir, alloc)
	} else if bl_path != "" {
		dir := filepath.dir(bl_path)
		if dir == "" { dir = "." }
		base_dir, err = ci_resolve_abs_clean(dir, alloc)
	} else {
		return "", true
	}
	if err != nil { return "", cfg_oom(stderr_w) }
	return base_dir, true
}
