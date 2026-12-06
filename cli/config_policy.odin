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

// ---- Glob & Rule Matching Helpers ----

@(private = "file")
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

@(private)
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

@(private = "file")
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
@(private)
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
@(private)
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

// ---- Invocation-Level Config Application ----

// Applies invocation-wide `[defaults]`, `[files]`, `[check]`, `[fmt]` settings onto `o`
// for any option not explicitly set via CLI flags (`o.cli_set`).
@(private)
apply_config_to_options :: proc(o: ^Options, cfg: ^Project_Config) {
	if o == nil || cfg == nil || !cfg.loaded { return }
	is_check := o.command == .Check || (o.command == .Schema && o.schema_verb == .Check)
	is_fmt := o.command == .Fmt
	is_edit := o.command == .Edit

	// [defaults]
	d := &cfg.defaults
	if d.has_dups && .Dups not_in o.cli_set { o.dups = d.dups; o.config_affected = true }
	if d.has_yaml_schema && .Yaml_Schema not_in o.cli_set { o.yaml_schema, o.yaml_schema_set = d.yaml_schema, true; o.config_affected = true }
	if d.has_merge_keys && .Merge_Keys not_in o.cli_set { o.merge_keys = d.merge_keys; o.config_affected = true }
	if d.has_xml_arrays && .Xml_Arrays not_in o.cli_set { o.xml_arrays, o.xml_arrays_set = d.xml_arrays, true; o.config_affected = true }
	if d.has_unread_entities && .Unread_Entities not_in o.cli_set {
		if d.unread_entities { o.xml_tolerate += {.Unread_Entity} }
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
	if d.has_expansion_limit && .Expansion_Limit not_in o.cli_set && .Alias_Limit not_in o.cli_set {
		o.budget.expansion = d.expansion_limit
		o.config_affected = true
	}
	if d.has_alias_limit && .Alias_Limit not_in o.cli_set && .Expansion_Limit not_in o.cli_set {
		o.budget.expansion = d.alias_limit
		o.config_affected = true
	}

	// [files]
	if cfg.files.has_respect_gitignore && !cfg.files.respect_gitignore && .No_Ignore not_in o.cli_set {
		o.no_ignore = true
		o.config_affected = true
	}

	// Schema compiler options in [check] (`schema_ref`, `schema_draft`, `format_assert`) also apply
	// when compiling schemas for `fmt`, `run` (`xml_arrays = "schema"`), or `serve`.
	ck := &cfg.check
	if is_check || is_fmt || o.command == .Run || o.command == .Serve {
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

	// [fmt] — applies to `fmt` and newly inserted values in `edit`, never plain `run` queries.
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
		if is_fmt {
			if fm.has_out_delimiter && .Out_Delimiter not_in o.cli_set { o.dsv_out.delimiter, o.dsv_out_set = fm.out_delimiter, true; o.config_affected = true }
			if fm.has_out_comment && .Out_Comment not_in o.cli_set { o.dsv_out.comment, o.dsv_out_set = fm.out_comment, true; o.config_affected = true }
			if fm.has_out_no_header && .Out_No_Header not_in o.cli_set { o.dsv_out.no_header, o.dsv_out_set = fm.out_no_header, true; o.config_affected = true }
			if fm.has_crlf && .Crlf not_in o.cli_set { o.dsv_out.crlf, o.dsv_out_set = fm.crlf, true; o.config_affected = true }
			if fm.has_grow_header && .Grow_Header not_in o.cli_set { o.grow_header = fm.grow_header; o.config_affected = true }
			if o.check && fm.has_report && .Report not_in o.cli_set && !(o.diff_preview && is_ci_report(fm.report)) {
				o.report, o.report_set = fm.report, true
				o.config_affected = true
			}
		}
	}
}

// ---- Per-File Policy Resolution (CLI > matching [[rules]] > section defaults > built-in defaults) ----

@(private = "file")
append_unique_str :: proc(list: ^[dynamic]string, val: string) {
	for s in list^ {
		if s == val { return }
	}
	append(list, val)
}

@(private)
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
		merge_keys     = o.merge_keys,
		xml_arrays     = o.xml_arrays,
		xml_tolerate   = o.xml_tolerate,
		dsv_in         = o.dsv_in,
		dsv_in_set     = o.dsv_in_set,
		dsv_tolerate   = o.dsv_tolerate,
		infer          = o.infer,
		skip_bad       = o.skip_bad,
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
					if r.has_merge_keys && .Merge_Keys not_in o.cli_set { fp.merge_keys = r.merge_keys }
					if r.has_xml_arrays && .Xml_Arrays not_in o.cli_set { fp.xml_arrays = r.xml_arrays }
					if r.has_unread_entities && .Unread_Entities not_in o.cli_set {
						if r.unread_entities { fp.xml_tolerate += {.Unread_Entity} } else { fp.xml_tolerate -= {.Unread_Entity} }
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
					for rp in r.redact { append_unique_str(&fp.redact_paths, rp) }
					if r.has_skip_bad && .Skip_Bad not_in o.cli_set { fp.skip_bad = r.skip_bad }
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
		tmp.merge_keys = fp.merge_keys
		tmp.yaml_schema = fp.yaml_schema
		tmp.yaml_schema_set = fp.yaml_set
		fp.spec, fp.framing = detect_file_spec(&tmp, path, alloc)
	} else {
		tmp := Options{merge_keys = fp.merge_keys, yaml_schema = fp.yaml_schema, yaml_schema_set = fp.yaml_set}
		fp.spec = promote_yaml_spec(&tmp, fp.spec)
	}
	return fp
}

// Creates a shallow per-file `Options` copy with `File_Policy` fields applied (borrowing slices from `fp`).
@(private)
options_with_policy :: proc(o: ^Options, fp: ^File_Policy) -> Options {
	eff := o^
	eff.has_from = true
	eff.from_spec = fp.spec
	eff.from_framing = fp.framing
	eff.schema_file = fp.schema_path
	eff.schema_ref = fp.schema_ref
	eff.schema_draft = fp.schema_draft
	eff.format_assert = fp.format_assert
	eff.dups = fp.dups
	eff.yaml_schema = fp.yaml_schema
	eff.yaml_schema_set = fp.yaml_set
	eff.merge_keys = fp.merge_keys
	eff.xml_arrays = fp.xml_arrays
	eff.xml_tolerate = fp.xml_tolerate
	eff.dsv_in = fp.dsv_in
	eff.dsv_in_set = fp.dsv_in_set
	eff.dsv_tolerate = fp.dsv_tolerate
	eff.infer = fp.infer
	eff.skip_bad = fp.skip_bad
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
	return eff
}

// ---- Lazy Multi-Schema Cache ----

@(private)
Schema_Cache_Key :: struct {
	path:          string,
	ref_dir:       string,
	has_draft:     bool,
	draft:         schema.Draft,
	format_assert: bool,
	dups:          tape.Duplicates,
}

@(private)
Schema_Cache :: struct {
	entries:        map[Schema_Cache_Key]^schema.Compiled,
	stdin_compiled: ^schema.Compiled,
	alloc:          runtime.Allocator,
}

@(private)
schema_cache_init :: proc(sc: ^Schema_Cache, alloc: runtime.Allocator) {
	sc^ = {alloc = alloc}
	sc.entries.allocator = alloc
}

@(private)
schema_cache_destroy :: proc(sc: ^Schema_Cache) {
	if sc == nil { return }
	for k, v in sc.entries {
		delete(k.path, sc.alloc)
		delete(k.ref_dir, sc.alloc)
		schema.destroy(v)
	}
	delete(sc.entries)
	if sc.stdin_compiled != nil {
		schema.destroy(sc.stdin_compiled)
	}
	sc^ = {}
}

@(private)
schema_cache_get :: proc(
	cache: ^Schema_Cache,
	o: ^Options,
	schema_path: string,
	stderr_w: io.Writer,
	stdin_override: Maybe([]u8) = nil,
) -> (^schema.Compiled, bool) {
	if schema_path == "" { return nil, true }
	if schema_path == "-" {
		if cache.stdin_compiled != nil {
			return cache.stdin_compiled, true
		}
		compiled, _, ok := compile_schema_file(o, schema_path, stderr_w, cache.alloc, stdin_override)
		if !ok { return nil, false }
		cache.stdin_compiled = compiled
		return compiled, true
	}
	dr, has_dr := o.schema_draft.?
	lookup := Schema_Cache_Key{
		path          = schema_path,
		ref_dir       = o.schema_ref,
		has_draft     = has_dr,
		draft         = dr if has_dr else .D2020_12,
		format_assert = o.format_assert,
		dups          = o.dups,
	}
	if cached, found := cache.entries[lookup]; found {
		return cached, true
	}
	compiled, _, ok := compile_schema_file(o, schema_path, stderr_w, cache.alloc, stdin_override)
	if !ok { return nil, false }
	kp, kperr := strings.clone(schema_path, cache.alloc)
	kr, krerr := strings.clone(o.schema_ref, cache.alloc)
	if kperr != nil || krerr != nil {
		delete(kp, cache.alloc)
		delete(kr, cache.alloc)
		schema.destroy(compiled)
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return nil, false
	}
	owned_key := lookup
	owned_key.path = kp
	owned_key.ref_dir = kr
	if rerr := reserve(&cache.entries, len(cache.entries) + 1); rerr != nil {
		delete(kp, cache.alloc)
		delete(kr, cache.alloc)
		schema.destroy(compiled)
		if stderr_w.procedure != nil { fmt.wprintln(stderr_w, "stury: error: out of memory") }
		return nil, false
	}
	cache.entries[owned_key] = compiled
	return compiled, true
}

// ---- `base_dir` Resolution (CLI `--baseline-root` > `config_dir` > `baseline_root_dir`) ----

@(private)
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

// ---- Explain & `stury config` Introspection ----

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

@(private)
run_config :: proc(
	o: ^Options,
	stdout_w, stderr_w: io.Writer,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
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

	if o.diff_json {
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
	if d.has_merge_keys { fmt.sbprintf(sb, "defaults.merge_keys: %v\n", d.merge_keys) }
	if d.has_xml_arrays { fmt.sbprintf(sb, "defaults.xml_arrays: %s\n", XML_ARRAYS_CHOICES[int(d.xml_arrays)]) }
	if d.has_unread_entities { fmt.sbprintf(sb, "defaults.unread_entities: %v\n", d.unread_entities) }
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
	if d.has_alias_limit { fmt.sbprintf(sb, "defaults.alias_limit: %d\n", d.alias_limit) }
	if len(d.lib_dirs) > 0 { fmt.sbprintf(sb, "defaults.lib_dirs: %d\n", len(d.lib_dirs)) }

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
	if len(ck.redact) > 0 { fmt.sbprintf(sb, "check.redact: %d\n", len(ck.redact)) }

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
		if r.has_format { fmt.sbprintf(sb, " format=%s", r.format_name) }
		if r.has_schema {
			if r.schema_path != "" { fmt.sbprintf(sb, " schema=%s", r.schema_raw) } else { strings.write_string(sb, " schema=<cleared>") }
		}
		strings.write_byte(sb, '\n')
	}
	if len(cfg.filters) > 0 {
		fmt.sbprintf(sb, "filters: %d\n", len(cfg.filters))
		for &fl, i in cfg.filters {
			lang_s := "jsonpath" if fl.lang == .Jsonpath else "jq"
			fmt.sbprintf(sb, "  filter #%d: lang=%s schema=%s\n", i + 1, lang_s, fl.schema_raw)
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
	if d.has_merge_keys { json_kv_bool(sb, &df, "merge_keys", d.merge_keys) }
	if d.has_xml_arrays { json_kv_str(sb, &df, "xml_arrays", XML_ARRAYS_CHOICES[int(d.xml_arrays)]) }
	if d.has_unread_entities { json_kv_bool(sb, &df, "unread_entities", d.unread_entities) }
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
	if d.has_alias_limit { json_kv_u64(sb, &df, "alias_limit", d.alias_limit) }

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
		strings.write_string(sb, "\n    {\"files\": ")
		cfg_write_json_str_array(sb, r.files_raw)
		if len(r.exclude_raw) > 0 {
			strings.write_string(sb, ", \"exclude\": ")
			cfg_write_json_str_array(sb, r.exclude_raw)
		}
		if r.has_format {
			strings.write_string(sb, ", \"format\": ")
			write_json_escaped_string(sb, r.format_name)
		}
		if r.has_schema {
			strings.write_string(sb, ", \"schema\": ")
			write_json_escaped_string(sb, r.schema_path)
		}
		strings.write_byte(sb, '}')
	}
	if len(cfg.rules) > 0 { strings.write_string(sb, "\n  ") }
	strings.write_string(sb, "],\n  \"filters\": [")
	for &fl, i in cfg.filters {
		if i > 0 { strings.write_byte(sb, ',') }
		strings.write_string(sb, "\n    {\"files\": ")
		cfg_write_json_str_array(sb, fl.files_raw)
		strings.write_string(sb, ", \"schema\": ")
		write_json_escaped_string(sb, fl.schema_path)
		fmt.sbprintf(sb, ", \"lang\": \"%s\"}}", "jsonpath" if fl.lang == .Jsonpath else "jq")
	}
	if len(cfg.filters) > 0 { strings.write_string(sb, "\n  ") }
	strings.write_string(sb, "]\n}\n")
}
