package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:path/filepath"
import "stury:engine"

// 3-way syntax- and schema-aware structural merge (`stury merge`).

@(private = "file")
INSTALL_GIT_SNIPPET :: `# Add to ~/.gitconfig (or run the git config commands below):
[merge "stury"]
	name = Stury syntax- and schema-aware 3-way merge
	driver = stury merge --git %O %A %B --marker-size %L --target-path %P

# Quick setup commands:
git config --global merge.stury.name "Stury syntax- and schema-aware 3-way merge"
git config --global merge.stury.driver "stury merge --git %O %A %B --marker-size %L --target-path %P"

# Add to .gitattributes:
*.json merge=stury
*.jsonc merge=stury
*.json5 merge=stury
*.yaml merge=stury
*.yml merge=stury
*.toml merge=stury
*.xml merge=stury
*.hcl merge=stury
*.properties merge=stury
*.lua merge=stury
*.tf merge=stury
*.tfvars merge=stury
*.ini merge=stury
*.env merge=stury
`

@(private = "file", optimization_mode = "favor_size")
merge_conflict_label :: proc "contextless" (k: engine.Merge_Conflict_Kind) -> string {
	switch k {
	case .Modify_Modify:    return "modify/modify"
	case .Modify_Delete:    return "modify/delete"
	case .Delete_Modify:    return "delete/modify"
	case .Add_Add:          return "add/add"
	case .Array_Insert:     return "array-insert"
	case .Fact_Conflict:    return "fact"
	case .Schema_Violation: return "schema"
	case .Text_Conflict:    return "text"
	}
	return "conflict"
}

@(private = "file", optimization_mode = "favor_size")
apply_merge_config_rules :: proc(
	eff: ^Options,
	match_path: string,
	is_repo_rel_target: bool,
	cfg_keys: ^[dynamic]engine.Diff_Key_Rule,
	alloc: runtime.Allocator,
) -> (has_rule_fmt: bool, rule_spec: engine.Spec, err_msg: string) {
	cfg := eff.project_config
	if cfg == nil || !cfg.loaded || len(cfg.rules) == 0 || match_path == "" {
		return false, nil, ""
	}
	rel: string
	outside := false
	rel_owned := false
	if is_repo_rel_target && !filepath.is_abs(match_path) {
		cleaned, cerr := ci_clean_slashes(match_path, alloc)
		if cerr != nil {
			return false, nil, ""
		}
		rel, rel_owned = cleaned, true
	} else {
		rok: bool
		rel, outside, rok = config_path_rel(cfg, match_path, alloc)
		if !rok {
			return false, nil, ""
		}
		rel_owned = true
	}
	defer if rel_owned { delete(rel, alloc) }
	if outside && !cfg.explicit {
		return false, nil, ""
	}
	for &r in cfg.rules {
		if !rule_matches_rel(r.files, r.exclude, rel, outside) {
			continue
		}
		if r.has_format && .From not_in eff.cli_set {
			has_rule_fmt, rule_spec = true, r.spec
		}
		if r.has_schema && .Schema not_in eff.cli_set {
			eff.schema_file = r.schema_path
		}
		apply_compiled_schema_opts(eff, &r.schema_opts, eff.cli_set)
		if r.has_dups && .Dups not_in eff.cli_set {
			eff.dups = r.dups
		}
		if r.has_yaml_schema && .Yaml_Schema not_in eff.cli_set {
			eff.yaml_schema, eff.yaml_schema_set = r.yaml_schema, true
		}
		if r.has_xml_arrays && .Xml_Arrays not_in eff.cli_set {
			eff.xml_arrays = r.xml_arrays
		}
		if r.has_unread_entities && .Unread_Entities not_in eff.cli_set {
			if r.unread_entities { eff.xml_tolerate += {.Unread_Entity} } else { eff.xml_tolerate -= {.Unread_Entity} }
		}
		if r.has_non_finite && .Non_Finite not_in eff.cli_set {
			if r.non_finite { eff.json_tolerate += {.Non_Finite} } else { eff.json_tolerate -= {.Non_Finite} }
		}
		for ks in r.merge_keys {
			kr, kerr := parse_single_key_rule(ks, alloc)
			if kerr != "" {
				return false, nil, kerr
			}
			append(cfg_keys, kr)
		}
	}
	return has_rule_fmt, rule_spec, ""
}

@(private = "file", optimization_mode = "favor_size")
detect_merge_spec :: proc(
	eff: ^Options,
	has_rule_fmt: bool,
	rule_spec: engine.Spec,
	target_path, ours_path: string,
	base_src, ours_src, theirs_src: []u8,
	alloc: runtime.Allocator,
) -> engine.Spec {
	if eff.has_from && eff.from_spec != nil {
		return eff.from_spec
	}
	if has_rule_fmt && rule_spec != nil {
		return rule_spec
	}
	if target_path != "" {
		if e, _, ok := engine.format_of_path(target_path); ok {
			return e.spec
		}
	}
	if ours_path != "" {
		if e, _, ok := engine.format_of_path(ours_path); ok {
			return e.spec
		}
	}
	for sample in ([3][]u8{ours_src, base_src, theirs_src}) {
		if len(sample) == 0 { continue }
		if e, _, ok := engine.detect_format(sample, alloc); ok {
			return e.spec
		}
	}
	return engine.spec_of_id(.Json)
}

@(private = "file", optimization_mode = "favor_size")
write_merge_stdout :: proc(stdout_w, stderr_w: io.Writer, rctx: ^Run_Ctx, data: []u8) -> bool {
	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, nil, rctx)
	if !out_stream_bytes(&osink, data) || !out_stream_flush(&osink) {
		_ = report_stdout_error(stderr_w, osink.io_err)
		return false
	}
	return true
}

@(private, optimization_mode = "favor_size")
run_merge :: proc(
	o: ^Options,
	stdout_w, stderr_w: io.Writer,
	alloc: runtime.Allocator,
	rctx: ^Run_Ctx = nil,
) -> int {
	if o.merge_install_git {
		if !write_merge_stdout(stdout_w, stderr_w, rctx, transmute([]u8)string(INSTALL_GIT_SNIPPET)) {
			return EXIT_RUNTIME
		}
		return EXIT_OK
	}

	base_path := o.files[0]
	ours_path := o.files[1]
	theirs_path := o.files[2]
	match_path := o.merge_target_path if o.merge_target_path != "" else ours_path

	eff := o^
	cfg_keys := make([dynamic]engine.Diff_Key_Rule, alloc)
	defer {
		for kr in cfg_keys {
			if len(kr.at) > 0 { delete(kr.at, alloc) }
		}
		delete(cfg_keys)
	}
	has_rule_fmt, rule_spec, kerr := apply_merge_config_rules(&eff, match_path, o.merge_target_path != "", &cfg_keys, alloc)
	if kerr != "" {
		if stderr_w.procedure != nil {
			fmt.wprintf(stderr_w, "stury: merge error: %s\n", kerr)
		}
		delete(kerr, alloc)
		return EXIT_USAGE
	}

	// Config `merge_keys` first, then CLI `--key` rules so CLI takes precedence.
	all_keys := make([dynamic]engine.Diff_Key_Rule, 0, len(cfg_keys) + len(eff.diff_keys), alloc)
	defer delete(all_keys)
	for kr in cfg_keys { append(&all_keys, kr) }
	for kr in eff.diff_keys { append(&all_keys, kr) }

	base_src, bok := read_path_or_stdin(base_path, false, stderr_w, alloc, eff.budget.memory)
	if !bok { return EXIT_RUNTIME }
	defer delete(base_src, alloc)

	ours_src, ook := read_path_or_stdin(ours_path, false, stderr_w, alloc, eff.budget.memory)
	if !ook { return EXIT_RUNTIME }
	defer delete(ours_src, alloc)

	theirs_src, tok := read_path_or_stdin(theirs_path, false, stderr_w, alloc, eff.budget.memory)
	if !tok { return EXIT_RUNTIME }
	defer delete(theirs_src, alloc)

	spec := detect_merge_spec(&eff, has_rule_fmt, rule_spec, eff.merge_target_path, ours_path, base_src, ours_src, theirs_src, alloc)
	ro := read_opts_of(&eff, spec, nil)
	if ro.budget == {} { ro.budget = eff.budget }

	cache: Schema_Cache
	schema_cache_init(&cache, alloc)
	defer schema_cache_destroy(&cache)

	schema_plan: ^engine.Check_Plan
	if eff.schema_file != "" {
		sc, sc_ok := schema_cache_get(&cache, &eff, eff.schema_file, stderr_w)
		if !sc_ok || sc == nil {
			return EXIT_USAGE
		}
		schema_plan = &sc.plan
	}

	sopts := engine.Check_Options{
		dups         = eff.dups,
		skip_formats = eff.no_formats,
		budget       = eff.budget,
		seed         = ro.seed,
	}
	mopts := engine.Merge_Options{
		strategy       = eff.merge_strategy,
		keys           = all_keys[:],
		facts          = eff.facts,
		diff3_markers  = eff.merge_diff3,
		marker_size    = eff.merge_marker_size,
		ours_label     = eff.merge_ours_label,
		base_label     = eff.merge_base_label,
		theirs_label   = eff.merge_theirs_label,
		reflow         = eff.reflow,
		edit_anchors   = eff.edit_anchors,
		fallback_diff3 = !eff.merge_no_fallback,
		schema_plan    = schema_plan,
		schema_opts    = sopts,
		read           = ro,
		budget         = eff.budget,
		seed           = ro.seed,
	}

	res := engine.merge_bytes(base_src, ours_src, theirs_src, spec, mopts, alloc)
	defer engine.merge_result_destroy(&res)

	if res.outcome == .Error {
		if stderr_w.procedure != nil {
			msg := res.err_detail if res.err_detail != "" else "merge failed"
			fmt.wprintf(stderr_w, "stury: merge error: %s\n", msg)
		}
		return EXIT_RUNTIME
	}

	if eff.merge_git {
		if !write_atomic_artifact(ours_path, res.bytes, ".stury-merge-", "merge output", stderr_w, alloc, preserve_mode = true) {
			return EXIT_RUNTIME
		}
	} else {
		if !write_merge_stdout(stdout_w, stderr_w, rctx, res.bytes) {
			return EXIT_RUNTIME
		}
	}

	if res.outcome == .Conflict || res.outcome == .Fallback_Conflict {
		if stderr_w.procedure != nil {
			disp := eff.merge_target_path if eff.merge_target_path != "" else ours_path
			fmt.wprintf(stderr_w, "stury: merge conflict in %s (%d conflict%s)\n", disp, len(res.conflicts), "" if len(res.conflicts) == 1 else "s")
			for c in res.conflicts {
				loc := c.path if c.path != "" else "/"
				fmt.wprintf(stderr_w, "  [%s] %s: %s\n", merge_conflict_label(c.kind), loc, c.detail)
			}
			if !res.schema_res.valid && res.schema_res.err.kind != .None {
				if res.schema_res.err.keyword != "" {
					fmt.wprintf(stderr_w, "  schema keyword: %s (expected %s)\n", res.schema_res.err.keyword, res.schema_res.err.expected)
				}
			}
		}
		return EXIT_FALSY
	}

	return EXIT_OK
}
