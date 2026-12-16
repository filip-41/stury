package cli

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"

@(private, optimization_mode = "favor_size")
compile_key_rules :: proc(o: ^Options) -> string {
	for spec in o.diff_keys_raw {
		at, member := "", spec
		if eq := strings.index_byte(spec, '='); eq >= 0 {
			at, member = spec[:eq], spec[eq + 1:]
		}
		if member == "" {
			return fmt.aprintf("--key %s names no member", spec, allocator = o.allocator)
		}
		rule := engine.Diff_Key_Rule{member = member}
		if at != "" {
			steps, ok := parse_key_path(at, o.allocator)
			if !ok {
				return fmt.aprintf("--key %s: invalid path %s", spec, at, allocator = o.allocator)
			}
			rule.at = steps
		}
		append(&o.diff_keys, rule)
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
parse_key_path :: proc(at: string, alloc: runtime.Allocator) -> ([]tape.Step, bool) {
	steps := make([dynamic]tape.Step, alloc)
	s := at[1:] if len(at) > 0 && at[0] == '$' else at
	for len(s) > 0 {
		if s[0] == '[' {
			c := strings.index_byte(s, ']')
			if c < 0 { delete(steps); return nil, false }
			in_s := s[1:c]
			if in_s == "" {
				append(&steps, tape.Step(tape.All{}))
			} else if n, ok := strconv.parse_int(in_s, 10); ok {
				append(&steps, tape.Step(tape.Index(n)))
			} else {
				append(&steps, tape.Step(tape.Name(strings.trim(in_s, `"'`))))
			}
			s = s[c + 1:]
		} else {
			if s[0] == '.' { s = s[1:] }
			if len(s) == 0 { delete(steps); return nil, false }
			e := 0
			for e < len(s) && s[e] != '.' && s[e] != '[' { e += 1 }
			if e == 0 {
				if len(steps) == 0 && s[0] == '[' { continue }
				delete(steps)
				return nil, false
			}
			append(&steps, tape.Step(tape.Name(s[:e])))
			s = s[e:]
		}
	}
	return steps[:], true
}

@(private = "file", optimization_mode = "favor_size")
validate_input_families :: proc(o: ^Options, flag: string, fams: bit_set[engine.Family], label, from_hint: string, allow_null: bool, skip_globs := false) -> string {
	a := o.allocator
	if o.null_input {
		return "" if allow_null else fmt.aprintf("%s cannot be used with --null-input", flag, allocator = a)
	}
	if o.has_from {
		if fe, ok := engine.entry_of_spec(o.from_spec); ok && fe.family not_in fams {
			return fmt.aprintf("%s applies to %s input, not --from %s", flag, label, fe.name, allocator = a)
		}
		return ""
	}
	if !o.walked && o.project_config == nil {
		if o.files_from != "" || o.config_file != "" || (skip_globs && len(o.globs) > 0) {
			return ""
		}
		if !o.skip_fs {
			for p in o.files {
				if p != "-" && os.is_dir(p) {
					return ""
				}
			}
		}
	}
	if len(o.files) == 0 {
		if o.walked {
			return ""
		}
		if o.old_schema != "" || o.new_schema != "" {
			schema_paths := [2]string{o.old_schema, o.new_schema}
			first_bad_path := ""
			first_bad_name := ""
			for p in schema_paths {
				if p == "" { continue }
				sp, _ := detect_file_spec(o, p)
				if fe, ok := engine.entry_of_spec(sp); ok {
					if fe.family in fams { return "" }
					if first_bad_path == "" { first_bad_path, first_bad_name = p, fe.name }
				}
			}
			if first_bad_path != "" {
				return fmt.aprintf("%s applies to %s input, not %s (%s)", flag, label, first_bad_path, first_bad_name, allocator = a)
			}
			return ""
		}
		if .Json in fams {
			return ""
		}
		return fmt.aprintf("%s applies to %s input; pass --from %s for stdin", flag, label, from_hint, allocator = a)
	}
	first_bad_path := ""
	first_bad_name := ""
	for p in o.files {
		if walk_is_unlisted(o, p) {
			continue
		}
		chk_p := p
		if fp, _, has_frag := split_sheet_fragment(p, false); has_frag {
			chk_p = fp
		}
		if chk_p != "-" && ((o.xpath && .Xml in fams) || (o.css && .Html in fams) || .Sheet in fams) {
			if _, _, ext_ok := detect_path_format(chk_p); !ext_ok {
				return ""
			}
		}
		sp, _ := detect_file_spec(o, chk_p)
		if fe, ok := engine.entry_of_spec(sp); ok {
			if fe.family in fams {
				return ""
			}
			if first_bad_path == "" {
				first_bad_path, first_bad_name = chk_p, fe.name
			}
		}
	}
	if first_bad_path != "" {
		return fmt.aprintf("%s applies to %s input, not %s (%s)", flag, label, first_bad_path, first_bad_name, allocator = a)
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
validate_input_family :: proc(o: ^Options, flag: string, fam: engine.Family, label, from_hint: string, allow_null: bool) -> string {
	return validate_input_families(o, flag, {fam}, label, from_hint, allow_null)
}

@(private = "file")
to_is_family :: #force_inline proc "contextless" (o: ^Options, fam: engine.Family) -> bool {
	if !o.has_to || o.to_render != .None { return false }
	te, tok := engine.entry_of_spec(o.to_spec)
	return tok && te.family == fam
}

@(private = "file")
sheet_selector_flag :: proc "contextless" (sel: tape.Sheet_Selector) -> string {
	switch sel {
	case .Sheet:        return "--sheet"
	case .Table:        return "--table"
	case .Range:        return "--range"
	case .Defined_Name: return "--defined-name"
	}
	return "--sheet"
}

@(private = "file", optimization_mode = "favor_size")
validate_sheet_input_families :: proc(o: ^Options, cli_only: bool) -> string {
	Sheet_Check :: struct { flag: Cli_Flag, set: bool, name: string }
	for sc in ([?]Sheet_Check{
		{.All_Sheets,         o.sheet_in.all_sheets,                   "--all-sheets"},
		{.Header_Row,         o.sheet_in.header_row != 0,              "--header-row"},
		{.Skip_Hidden_Sheets, .Skip_Hidden_Sheets in o.sheet_in.flags, "--skip-hidden-sheets"},
		{.Skip_Hidden_Rows,   .Skip_Hidden_Rows in o.sheet_in.flags,   "--skip-hidden-rows"},
		{.Skip_Hidden_Cols,   .Skip_Hidden_Cols in o.sheet_in.flags,   "--skip-hidden-cols"},
		{.Fill_Merged,        .Fill_Merged in o.sheet_in.flags,        "--fill-merged"},
	}) {
		if (sc.flag in o.cli_set) if cli_only else sc.set {
			if e := validate_input_family(o, sc.name, .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
		}
	}
	if cli_only {
		for sc in ([?]Sheet_Check{
			{.Defined_Name, true,                          "--defined-name"},
			{.Table,        o.sheet_in.selector == .Table, "--table"},
			{.Sheet,        !to_is_family(o, .Sheet),      "--sheet"},
			{.Sheet_Range,  true,                          "--range"},
		}) {
			if sc.flag in o.cli_set && sc.set {
				if e := validate_input_family(o, sc.name, .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
			}
		}
	} else if o.sheet_in.sheet != "" && (!to_is_family(o, .Sheet) || o.sheet_in.selector != .Sheet) {
		if e := validate_input_family(o, sheet_selector_flag(o.sheet_in.selector), .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
validate_markup_yaml_input_families :: proc(o: ^Options, cli_only: bool) -> string {
	if .Xml_Arrays in o.cli_set {
		if e := validate_input_family(o, "--xml-arrays", .Xml, "XML", "xml", allow_null = true); e != "" { return e }
	}
	if o.with_attrs {
		if e := validate_input_families(o, "--with-attrs", {.Xml, .Html}, "XML/HTML", "xml or --from html", allow_null = true, skip_globs = true); e != "" { return e }
	}
	if .Unread_Entities in o.cli_set {
		if e := validate_input_family(o, "--unread-entities", .Xml, "XML", "xml", allow_null = false); e != "" { return e }
	}
	if ((.Yaml_Schema in o.cli_set) if cli_only else o.yaml_schema_set) && !to_is_family(o, .Yaml) {
		if e := validate_input_family(o, "--yaml-schema", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
	}
	if o.out_yaml_schema_set && (cli_only || !o.has_to) && !to_is_family(o, .Yaml) {
		if e := validate_input_family(o, "--out-yaml-schema", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
	}
	if o.xinclude {
		if e := validate_input_family(o, "--xinclude", .Xml, "XML", "xml", allow_null = false); e != "" { return e }
	}
	if o.xml_root != "" && o.command == .Fmt && !o.has_to {
		if e := validate_input_family(o, "--root", .Xml, "XML", "xml", allow_null = false); e != "" { return e }
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
output_matches_sheet :: proc(o: ^Options, xlsx_only: bool) -> bool {
	matches :: proc "contextless" (e: engine.Format_Entry, xlsx_only: bool) -> bool {
		return e.id == .Xlsx if xlsx_only else e.family == .Sheet
	}
	if o.has_to {
		if o.to_render != .None { return false }
		te, tok := engine.entry_of_spec(o.to_spec)
		return tok && matches(te, xlsx_only)
	}
	if o.output_file != "" {
		if oe, _, ok := engine.format_of_path(o.output_file); ok && matches(oe, xlsx_only) { return true }
	}
	if o.command == .Fmt {
		if o.has_from {
			fe, ok := engine.entry_of_spec(o.from_spec)
			return ok && matches(fe, xlsx_only)
		}
		if len(o.files) > 0 {
			fe, _, ok := engine.format_of_path(o.files[0])
			return ok && matches(fe, xlsx_only)
		}
		return true // stdin fmt may probe as .Sheet
	}
	return false
}

@(private, optimization_mode = "favor_size")
validate_resolved_input_families :: proc(o: ^Options) -> string {
	if !o.walked && o.project_config == nil { return "" }
	if e := validate_markup_yaml_input_families(o, cli_only = true); e != "" { return e }
	return validate_sheet_input_families(o, cli_only = true)
}

@(private, optimization_mode = "favor_size")
validate_options :: proc(o: ^Options, used_pos_args := false) -> string {
	a := o.allocator
	cmd, sv := o.command, o.schema_verb
	if o.stream_errors && !o.stream && cmd == .Run {
		is_framed := o.has_from && (o.from_framing == .Lines || o.from_framing == .Seq)
		if !is_framed && !o.has_from && !o.seq && len(o.files) > 0 {
			for p in o.files {
				if p == "-" { continue }
				if fe, ffr, ok := engine.format_of_path(p); ok && fe.id == .Json && (ffr == .Lines || ffr == .Seq) {
					is_framed = true
					break
				}
			}
		}
		if o.skip_bad || o.follow || is_framed {
			o.skip_bad = true
		} else {
			o.stream = true
		}
	}
	if o.follow {
		if fe := validate_follow_options(o); fe != "" { return fe }
		o.skip_bad = true
		o.unbuffered = true
	}
	is_sample := cmd == .Schema && sv == .Sample
	is_diff := cmd == .Diff || (cmd == .Schema && sv == .Diff)
	is_check := cmd == .Check || (cmd == .Schema && sv == .Check)
	has_edit_patch := o.patch_file != "" || o.merge_patch_file != ""
	if cmd == .Completions {
		if o.any_flag_seen {
			return strings.clone("completions takes no options (only <bash|zsh|fish> or --help)", a)
		}
		if len(o.files) != 1 {
			return strings.clone("usage: stury completions <bash|zsh|fish>", a)
		}
		if _, ok := choice_idx(o.files[0], SHELL_CHOICES[:]); !ok {
			return invalid_choice_err("unknown shell", o.files[0], SHELL_CHOICES[:], a)
		}
	}
	if cmd == .Config {
		if o.non_config_flag_seen {
			return strings.clone("config only accepts --check, --json, -o/--output, --config, --no-config, and --help", a)
		}
		if o.config_action != .Show {
			if o.check || o.config_json {
				return strings.clone("--check and --json only apply to 'stury config' (not 'schema' or 'init')", a)
			}
			if len(o.files) > 0 || o.filter != nil {
				return strings.clone("config schema/init takes no extra positional arguments", a)
			}
		} else {
			if o.check && o.config_json {
				return strings.clone("--check and --json are mutually exclusive for config", a)
			}
			if o.check && o.output_file != "" {
				return strings.clone("--check and -o/--output are mutually exclusive for config", a)
			}
			if len(o.files) > 0 || o.filter != nil {
				return strings.clone("config takes no positional arguments", a)
			}
		}
	}
	if o.serve_flag_seen && cmd != .Serve {
		return strings.clone("--socket, --stdio, --max-cache, --max-request-bytes, --idle-timeout, --conn-timeout, --request-timeout, --max-conns, and --allow-files only apply to serve", a)
	}
	if cmd == .Serve {
		if !o.serve_stdio && !serve_platform_supported() {
			return strings.clone("serve --socket is only supported on Unix (domain sockets) and Windows (named pipes); use --stdio instead", a)
		}
		if o.non_serve_flag_seen {
			return strings.clone("serve only accepts --socket, --stdio, --max-cache, --max-request-bytes, --idle-timeout, --conn-timeout, --request-timeout, --max-conns, --allow-files, --dups, --max-steps, --max-memory, --max-depth, --max-nodes, --expansion-limit, --schema-ref, --schema-draft, --format-assert, --no-format, -L/--library-path, --config, --no-config, and --help", a)
		}
		if len(o.files) > 0 || o.filter != nil {
			return strings.clone("serve takes no positional arguments", a)
		}
		if !o.serve_allow_files && (o.schema_ref != "" || len(o.schema_ref_maps) > 0 || len(o.lib_dirs) > 0) {
			return strings.clone("--schema-ref and -L/--library-path require --allow-files in serve", a)
		}
		if o.serve_stdio && o.serve_socket != "" {
			return strings.clone("--stdio and --socket are mutually exclusive", a)
		}
		if !o.serve_stdio && o.serve_socket == "" {
			return strings.clone("serve requires --socket <path> or --stdio", a)
		}
		if !o.serve_stdio {
			if strings.index_byte(o.serve_socket, 0) >= 0 {
				return strings.clone("--socket path must not contain NUL bytes", a)
			}
			max_len := serve_max_socket_path_len()
			if len(o.serve_socket) > max_len {
				return fmt.aprintf("--socket path exceeds maximum socket path length (%d bytes)", max_len, allocator = a)
			}
			when ODIN_OS == .Windows {
				if norm, nok := serve_normalize_pipe_name(o.serve_socket, a); !nok {
					return fmt.aprintf("invalid Windows named pipe --socket %q (expected \\\\.\\pipe\\<name> or a local name)", o.serve_socket, allocator = a)
				} else {
					delete(norm, a)
				}
			}
		}
	}
	has_cf := o.check_filter != nil
	Rule :: struct { bad: bool, msg: string }
	xc_bad := o.null_input || o.raw_input || o.slurp || o.seq || o.stream || o.stream_errors || o.follow || o.sample > 0 || o.skip_bad || o.quarantine != "" || len(o.vars) > 0 || len(o.lib_dirs) > 0 || len(o.with_sources) > 0 || o.explain || o.plan_out != "" || o.plan_file != ""
	rules := [?]Rule{
		{o.config_file != "" && o.no_config, "--config and --no-config are mutually exclusive"},
		{o.no_baseline && !is_check, "--no-baseline only applies to check"},
		{o.no_baseline && o.baseline_file != "", "--baseline and --no-baseline are mutually exclusive"},
		{o.no_baseline && o.update_baseline_file != "", "--update-baseline and --no-baseline are mutually exclusive"},
		{o.baseline_root != "" && !(is_check || ((cmd == .Fmt || cmd == .Edit) && o.check)), "--baseline-root only applies to check, fmt --check, and edit --check"},
		{has_cf && !is_check, "--filter only applies to check"},
		{has_cf && o.schema_file == "", "check --filter requires --schema <file>"},
		{has_cf && o.from_file && len(o.files) > 0, "check --filter takes no input files (with -f, pass the filter file path to --filter <file>)"},
		{has_cf && len(o.files) > 0, "check --filter checks a filter against a schema and takes no input files"},
		{has_cf && o.quarantine != "", "--quarantine cannot be combined with check --filter"},
		{has_cf && o.skip_bad, "--skip-bad cannot be combined with check --filter"},
		{has_cf && len(o.redact_paths) > 0, "--redact cannot be combined with check --filter"},
		{has_cf && len(o.globs) > 0, "--glob cannot be combined with check --filter"},
		{has_cf && o.files_from != "", "--files-from cannot be combined with check --filter"},
		{has_cf && o.no_ignore, "--no-ignore cannot be combined with check --filter"},
		{has_cf && o.explain, "--explain cannot be combined with check --filter"},
		{has_cf && o.explain_config, "--explain-config cannot be combined with check --filter"},
		{has_cf && (.Threads in o.cli_set), "--threads cannot be combined with check --filter"},
		{has_cf && o.seq, "--seq cannot be combined with check --filter"},
		{has_cf && (.Unread_Entities in o.cli_set), "--unread-entities cannot be combined with check --filter"},
		{has_cf && (.Non_Finite in o.cli_set), "--non-finite cannot be combined with check --filter"},
		{has_cf && .Xml_Arrays in o.cli_set, "--xml-arrays cannot be combined with check --filter"},
		{has_cf && (o.sheet_in.sheet != "" || o.sheet_in.all_sheets || o.sheet_in.header_row != 0 || o.sheet_in.flags != {}), "--sheet/--all-sheets/--header-row/--skip-hidden-* cannot be combined with check --filter"},
		{has_cf && o.report == .Basic, "--report basic does not apply to check --filter; use lines, problem, json, sarif, github, gitlab, or junit"},
		{is_check && o.quarantine != "" && is_ci_report(o.report), "--quarantine cannot be combined with --report json, sarif, github, gitlab, or junit"},
		{(o.baseline_file != "" || o.update_baseline_file != "") && !is_check, "--baseline and --update-baseline only apply to check"},
		{o.baseline_file != "" && o.update_baseline_file != "", "--baseline and --update-baseline are mutually exclusive"},
		{(o.baseline_file != "" || o.update_baseline_file != "") && o.quarantine != "", "--quarantine cannot be combined with --baseline or --update-baseline"},
		{o.update_baseline_file != "" && o.report_set, "--update-baseline cannot be combined with --report"},
		{o.report == .Ndjson && !is_diff, "--report ndjson only applies to diff"},
		{(o.emit_patch || o.emit_merge_patch) && o.report == .Ndjson, "--emit-patch/--emit-merge-patch cannot be combined with --report ndjson"},
		{is_diff && o.schema_file != "", "--schema is not a diff flag; use 'stury schema diff OLD NEW' or --old-schema/--new-schema"},
		{o.report_set && !is_check && cmd != .Fmt && cmd != .Edit && !is_diff, "--report only applies to check, diff --compat, fmt --check, and edit --check"},
		{o.report_set && cmd == .Fmt && !o.check, "--report only applies to fmt --check"},
		{o.report_set && cmd == .Fmt && (o.report == .Basic || o.report == .Problem), "--report basic and problem do not apply to fmt --check; use lines, json, sarif, github, gitlab, or junit"},
		{o.report_set && cmd == .Edit && !o.check, "--report only applies to edit --check"},
		{o.report_set && cmd == .Edit && (o.report == .Basic || o.report == .Problem), "--report basic and problem do not apply to edit --check; use lines, json, sarif, github, gitlab, or junit"},
		{(cmd == .Edit || cmd == .Fmt) && o.diff_preview && is_ci_report(o.report), "--diff cannot be combined with --report json, sarif, github, gitlab, or junit"},
		{o.report_set && is_diff && o.compat == .None && o.report != .Ndjson, "--report only applies to diff --compat (use --report ndjson for machine-readable diff)"},
		{o.report_set && is_diff && (o.report == .Basic || o.report == .Problem), "--report basic and problem do not apply to diff --compat; use lines, json, sarif, github, gitlab, junit, or ndjson"},
		{o.report_set && is_diff && o.compat != .None && !((cmd == .Schema && sv == .Diff) || o.diff_shape || (o.old_schema != "" && o.new_schema != "")), "--report on diff --compat requires two schemas (--old-schema/--new-schema, --shape, or schema diff)"},
		{is_diff && o.compat != .None && !((cmd == .Schema && sv == .Diff) || o.diff_shape || (o.old_schema != "" && o.new_schema != "")), "--compat requires two schemas (--old-schema/--new-schema, --shape, or schema diff)"},
		{o.config_json && cmd != .Config, "--json only applies to config; use --report json for check and --report ndjson for diff"},
		{o.facts && cmd != .Diff && cmd != .Fmt && cmd != .Run && !(cmd == .Edit && has_edit_patch), "--facts only applies to queries, diff, fmt, and edit --patch/--merge-patch"},
		{o.records && !is_check && !(cmd == .Schema && sv == .Infer), "--records only applies to check and schema infer"},
		{o.records && o.slurp, "--records and -s/--slurp are mutually exclusive"},
		{o.with_attrs && cmd != .Run && cmd != .Fmt && !(cmd == .Schema && sv == .Infer), "--with-attrs only applies to queries, fmt, and schema infer"},
		{(.Xml_Mixed in o.cli_set) && cmd != .Run && cmd != .Fmt, "--xml-mixed only applies to queries and fmt"},
		{o.with_attrs && (o.xpath || o.css), "--with-attrs cannot be combined with --xpath or --css"},
		{(o.old_schema != "" || o.new_schema != "") && !is_diff, "--old-schema and --new-schema only apply to diff and schema diff"},
		{o.max_errors > 0 && !is_check && cmd != .Fmt && !(is_diff && (o.old_schema != "" || o.new_schema != "") && len(o.files) == 1), "--max-errors only applies to check, fmt, and single-file diff drift"},
		{o.jsonpath && cmd != .Run && !(is_check && has_cf), "--jsonpath can only be used with query execution or check --filter"},
		{o.sql && cmd != .Run && !(is_check && has_cf), "--sql can only be used with query execution or check --filter"},
		{o.xpath && cmd != .Run, "--xpath can only be used with query execution"},
		{o.css && cmd != .Run, "--css can only be used with query execution"},
		{len(o.xpath_ns) > 0 && !o.xpath, "--xpath-ns requires --xpath"},
		{(int(o.jsonpath) + int(o.sql) + int(o.xpath) + int(o.css)) > 1, "--jsonpath, --sql, --xpath, and --css are mutually exclusive"},
		{o.xpath && xc_bad, "--xpath cannot be combined with -n, -R, -s, --seq, --stream, --follow, --sample, --skip-bad, --quarantine, --with, -L, --explain, --plan-out, or --arg variables"},
		{o.css && xc_bad, "--css cannot be combined with -n, -R, -s, --seq, --stream, --follow, --sample, --skip-bad, --quarantine, --with, -L, --explain, --plan-out, or --arg variables"},
		{o.sql && o.stream, "--sql cannot be combined with --stream"},
		{o.sql && o.raw_input, "--sql cannot be combined with --raw-input"},
		{o.sql && len(o.lib_dirs) > 0, "-L/--library-path cannot be combined with --sql"},
		{o.null_missing_columns && !o.sql, "--null-missing-columns requires --sql"},
		{o.dups == .All && (cmd == .Run || (is_check && has_cf)), "--dups all is not supported in query mode or check --filter (duplicates would be lost); use fmt, check, or edit to preserve them"},
		{cmd == .Run && o.jsonpath && (o.null_input || (o.raw_input && !o.follow) || o.slurp || o.stream || (o.stream_errors && !o.follow)), "--jsonpath cannot be combined with -n, -R, -s, or --stream"},
		{cmd == .Run && o.jsonpath && !o.follow && (o.skip_bad || o.quarantine != ""), "--skip-bad and --quarantine cannot be combined with --jsonpath (except with --follow)"},
		{o.jsonpath && (len(o.vars) > 0 || len(o.lib_dirs) > 0), "--arg/--argjson/--rawfile/--slurpfile and -L cannot be combined with --jsonpath"},
		{o.xinclude_base != "" && !o.xinclude, "--xinclude-base requires --xinclude"},
		{o.xinclude && cmd == .Edit, "--xinclude cannot be combined with edit (expanding external includes would flatten them into one output)"},
		{o.xinclude && (has_cf || cmd == .Completions || cmd == .Config || cmd == .Serve || is_sample || cmd == .Inspect || (cmd == .Schema && sv == .Odin)), "--xinclude does not apply to this command"},
		{o.compress_level > 0 && o.compress == .None, "--compress-level requires --compress"},
		{o.compress != .None && (is_check || cmd == .Config || cmd == .Serve || cmd == .Completions), "--compress does not apply to this command"},
		{o.compress != .None && (o.check || o.diff_preview), "--compress cannot be combined with --check or --diff"},
		{o.compress == .Auto && !o.in_place, "--compress auto requires --in-place"},
		{len(o.with_sources) > 0 && cmd != .Run && !(is_check && has_cf), "--with can only be used with query execution or check --filter"},
		{len(o.with_sources) > 0 && o.jsonpath, "--with cannot be combined with --jsonpath"},
		{len(o.with_sources) > 0 && o.stream, "--with cannot be combined with --stream"},
		{o.canonical_jcs && !is_check, "--canonical-jcs only applies to check"},
		{o.canonical_jcs && o.schema_file != "", "--canonical-jcs cannot be combined with --schema"},
		{o.canonical_jcs && has_cf, "--canonical-jcs cannot be combined with --filter"},
		{o.canonical_jcs && o.records, "--canonical-jcs cannot be combined with --records"},
		{o.canonical_jcs && o.seq, "--canonical-jcs cannot be combined with --seq"},
		{o.canonical_jcs && (.Non_Finite in o.cli_set), "--canonical-jcs cannot be combined with --non-finite"},
		{o.canonical_jcs && (.Dups in o.cli_set), "--canonical-jcs cannot be combined with --dups"},
		{o.canonical_jcs && (o.skip_bad || o.quarantine != ""), "--canonical-jcs cannot be combined with --skip-bad or --quarantine"},
		{o.canonical_jcs && o.slurp, "--canonical-jcs cannot be combined with -s/--slurp"},
		{o.canonical_jcs && (.Encoding in o.cli_set || o.encoding != .Auto || o.encoding_lossy), "--canonical-jcs cannot be combined with --encoding or --encoding-lossy"},
	}
	for r in rules { if r.bad { return strings.clone(r.msg, a) } }
	if o.canonical_jcs && o.has_from {
		fe, fok := engine.entry_of_spec(o.from_spec)
		if !fok || fe.id != .Json || o.from_framing != .Single {
			return strings.clone("--canonical-jcs only validates JSON input", a)
		}
	}
	to_col_schema := to_is_family(o, .Parquet) || to_is_family(o, .Arrow)
	allow_run_schema := o.xml_arrays == .Schema || to_col_schema
	if cmd == .Run && o.schema_file != "" && !allow_run_schema {
		return strings.clone("--schema on query runs requires --to parquet|arrow or --xml-arrays schema (use check --schema to validate)", a)
	}
	if cmd == .Run && (o.schema_ref != "" || len(o.schema_ref_maps) > 0 || o.schema_draft != nil || o.format_assert || o.no_formats != {}) && !allow_run_schema {
		return strings.clone("--schema-ref, --schema-draft, --format-assert, and --no-format on query runs require --to parquet|arrow or --xml-arrays schema with --schema <file>", a)
	}
	for ws in o.with_sources {
		if has_named(o.vars[:], ws.name) {
			return fmt.aprintf("--with variable %q conflicts with --arg/--argjson/--rawfile/--slurpfile", ws.name, allocator = a)
		}
	}
	is_infer := cmd == .Schema && sv == .Infer
	is_odin := cmd == .Schema && sv == .Odin
	is_diff_two_schema := is_diff && ((cmd == .Schema && sv == .Diff && !o.diff_shape && !(len(o.files) == 1 && (o.old_schema != "" || o.new_schema != ""))) || (o.old_schema != "" && o.new_schema != ""))
	single_schema_drift := is_diff && ((o.old_schema != "") != (o.new_schema != ""))
	has_layout_opt := o.compact || o.indent_set || o.tab || o.sort_keys || o.ascii
	// Per-source sheet fragments (`book.xlsx#Sheet`, `book.xlsx#A1:D10`, `book.xlsx#table:Name`).
	// Single-file commands normalize into `o.sheet_in`; multi-file commands validate conflicts upfront
	// and resolve each file's fragment via `resolve_file_sheet_fragment` at open time.
	// `diff` handles per-side fragments in `verb_diff.odin`; `--with` / SQL URIs handle theirs in `query_preload.odin`.
	if len(o.files) > 0 && cmd != .Diff {
		sheet_table_conflict := o.schema_table != "" && !(o.schema_file != "" && is_ddl_schema_path(o.schema_file))
		for p in o.files {
			if fpath, frag, has_frag := split_sheet_fragment_for_spec(p, o.has_from, o.from_spec); has_frag {
				if o.sheet_in.sheet != "" || o.sheet_in.all_sheets || sheet_table_conflict {
					return strings.clone(SHEET_FRAG_CONFLICT_MSG, a)
				}
				if len(o.files) == 1 {
					fso := sheet_opts_from_fragment(frag)
					o.files[0], o.sheet_in.sheet, o.sheet_in.selector = fpath, fso.sheet, fso.selector
					o.cli_set += {SHEET_SEL_FLAGS[fso.selector]}
				}
				break
			}
		}
	}

	// Route `--table NAME` to Excel Table selection when not paired with a SQL DDL schema
	// and either the command is Run/Edit/schema infer or the input format is a spreadsheet (`.Sheet`).
	if o.schema_table != "" && o.old_schema == "" && o.new_schema == "" && (cmd != .Schema || is_infer) {
		is_ddl_schema := o.schema_file != "" && is_ddl_schema_path(o.schema_file)
		if !is_ddl_schema {
			is_sheet_in := false
			if o.has_from {
				if fe, ok := engine.entry_of_spec(o.from_spec); ok && fe.family == .Sheet {
					is_sheet_in = true
				}
			} else if len(o.files) > 0 {
				if fe, _, ok := engine.format_of_path(o.files[0]); ok && fe.family == .Sheet {
					is_sheet_in = true
				}
			}
			if ((cmd == .Run || cmd == .Edit || is_infer) && o.schema_file == "") || is_sheet_in {
				if o.sheet_in.sheet != "" {
					return strings.clone("--table cannot be combined with --sheet, --range, or --defined-name", a)
				}
				o.sheet_in.sheet = o.schema_table
				o.sheet_in.selector = .Table
				o.schema_table = ""
			}
		}
	}

	has_dw := o.doc_where != nil
	rules2 := [?]Rule{
		{used_pos_args && !((cmd == .Run && !o.sql && !o.jsonpath && !o.xpath && !o.css) || (cmd == .Edit && !has_edit_patch)), "--args and --jsonargs only apply to jq query and jq edit"},
		{(o.plan_out != "" || o.plan_file != "") && cmd != .Run, "--plan-out/--plan-file can only be used with query execution"},
		{len(o.redact_paths) > 0 && !is_check && cmd != .Fmt && cmd != .Edit && !is_diff, "--redact only applies to check, fmt, edit, and diff"},
		{len(o.redact_paths) > 0 && is_check && o.report == .Basic && o.quarantine == "", "--redact does not apply to --report basic without --quarantine"},
		{o.in_place && cmd != .Fmt && cmd != .Edit, "--in-place only applies to fmt and edit"},
		{o.recursive && cmd != .Fmt && cmd != .Edit, "--recursive only applies to fmt and edit"},
		{o.recursive && !o.in_place, "--recursive requires --in-place"},
		{o.yes && cmd != .Fmt && cmd != .Edit, "--yes only applies to fmt and edit"},
		{o.yes && (!o.in_place || !o.recursive), "--yes requires --in-place --recursive"},
		{o.explain && (is_check || cmd == .Fmt), "--explain is for query execution; use --explain-config with check and fmt"},
		{o.explain_config && !is_check && cmd != .Fmt, "--explain-config only applies to check and fmt (use --explain for queries)"},
		{o.check && cmd != .Fmt && cmd != .Edit && cmd != .Config, "--check only applies to fmt, edit, and config"},
		{o.reflow && cmd != .Edit, "--reflow only applies to edit"},
		{o.edit_anchors && cmd != .Edit, "--edit-anchors only applies to edit"},
		{o.overwrite_formulas && cmd != .Edit, "--overwrite-formulas only applies to edit"},
		{o.edit_docs_mode != .Default && cmd != .Edit, "--edit-docs only applies to edit"},
		{cmd == .Edit && o.edit_docs_mode != .Default && o.slurp, "--edit-docs cannot be combined with --slurp"},
		{cmd == .Edit && o.edit_docs_mode != .Default && o.raw_input, "--edit-docs cannot be combined with --raw-input"},
		{has_dw && cmd != .Edit, "--doc-where only applies to edit"},
		{cmd == .Edit && has_dw && o.slurp, "--doc-where cannot be combined with --slurp"},
		{cmd == .Edit && has_dw && o.raw_input, "--doc-where cannot be combined with --raw-input"},
		{o.has_range && cmd != .Fmt, "--range only applies to fmt"},
		{cmd == .Fmt && o.has_range && o.to_render != .None, "--range cannot be combined with --to table or --to markdown"},
		{cmd == .Fmt && o.has_range && o.has_to, "--range cannot be combined with --to format conversion"},
		{o.diff_preview && cmd != .Edit && cmd != .Fmt, "--diff only applies to fmt and edit"},
		{o.emit_patch && cmd != .Diff && !(cmd == .Schema && sv == .Diff), "--emit-patch only applies to diff"},
		{o.emit_merge_patch && cmd != .Diff && !(cmd == .Schema && sv == .Diff), "--emit-merge-patch only applies to diff"},
		{o.emit_patch && o.emit_merge_patch, "--emit-patch and --emit-merge-patch are mutually exclusive"},
		{(o.emit_patch || o.emit_merge_patch) && (o.diff_arrays != .Sequence || len(o.diff_keys_raw) > 0 || o.facts), "--set, --position, --key, --facts, and --report ndjson cannot be combined with --emit-patch or --emit-merge-patch"},
		{is_diff_two_schema && (o.emit_patch || o.emit_merge_patch || o.diff_arrays != .Sequence || len(o.diff_keys_raw) > 0 || o.facts || o.diff_shape || o.ranges || o.seq), "--emit-patch, --emit-merge-patch, --set, --position, --key, --facts, --shape, --ranges, and --seq cannot be combined with two-schema diff"},
		{o.diff_shape && (o.emit_patch || o.emit_merge_patch || o.diff_arrays != .Sequence || len(o.diff_keys_raw) > 0 || o.old_schema != "" || o.new_schema != ""), "--shape cannot be combined with --emit-patch, --emit-merge-patch, --set, --position, --key, --old-schema or --new-schema"},
		{single_schema_drift && (o.emit_patch || o.emit_merge_patch || o.diff_arrays != .Sequence || len(o.diff_keys_raw) > 0 || o.facts), "--emit-patch, --emit-merge-patch, --set, --position, --key and --facts cannot be combined with single-schema drift"},
		{single_schema_drift && len(o.files) != 1, "--old-schema/--new-schema drift takes exactly one data file"},
		{o.old_schema != "" && o.new_schema != "" && len(o.files) != 0, "--old-schema/--new-schema takes no positional files"},
		{o.patch_file != "" && o.merge_patch_file != "", "--patch and --merge-patch are mutually exclusive"},
		{(o.patch_file != "" || o.merge_patch_file != "") && (o.filter != nil || o.from_file), "--patch/--merge-patch cannot be combined with a jq filter"},
		{o.diff_arrays != .Sequence && cmd != .Diff, "--set only applies to diff" if o.diff_arrays == .Set else "--position only applies to diff"},
		{len(o.diff_keys_raw) > 0 && cmd != .Diff, "--key only applies to diff"},
		{len(o.diff_ignore_paths) > 0 && cmd != .Diff, "--ignore-path only applies to diff"},
		{len(o.diff_ignore_paths) > 0 && (is_diff_two_schema || o.diff_shape || single_schema_drift || o.emit_merge_patch), "--ignore-path cannot be combined with schema diff, --shape, or --emit-merge-patch"},
		{o.max_width > 0 && cmd != .Run && cmd != .Fmt && cmd != .Inspect, "--max-width only applies to --to table and --to markdown"},
		{o.max_width > 0 && o.to_render == .None, "--max-width requires --to table or --to markdown"},
		{o.diff_shape && !is_diff, "--shape only applies to diff"},
		{o.diff_shape && o.facts, "--facts cannot be combined with diff --shape"},
		{o.compat != .None && !is_diff, "--compat only applies to diff and schema diff"},
		{o.allow_unknown && !is_diff, "--allow-unknown only applies to diff and schema diff"},
		{o.allow_unknown && is_diff && o.compat == .None, "--allow-unknown requires --compat"},
		{o.ranges && !(is_diff || is_infer), "--ranges only applies to schema infer and diff"},
		{o.count > 0 && !is_sample, "--count only applies to schema sample"},
		{o.sample > 0 && cmd != .Run, "--sample only applies to query execution"},
		{o.sample > 0 && o.follow, "--sample cannot be combined with --follow"},
		{o.repl && cmd != .Run, "--repl only applies to query execution"},
		{o.repl && (o.stream || o.stream_errors), "--repl cannot be combined with --stream"},
		{o.repl && o.each, "--repl cannot be combined with --each"},
		{o.repl && o.from_file, "--repl cannot be combined with -f/--from-file"},
		{o.repl && o.sample > 0, "--repl cannot be combined with --sample"},
		{o.repl && (o.xpath || o.css), "--repl cannot be combined with --xpath or --css"},
		{o.repl && (o.explain || o.plan_out != "" || o.plan_file != ""), "--repl cannot be combined with --explain, --plan-out, or --plan-file"},
		{o.repl && (o.where_mode || o.path_out != .None), "--repl cannot be combined with --where or --path-out"},
		{o.sample > 0 && o.null_input, "--sample cannot be combined with -n/--null-input"},
		{o.sample > 0 && o.stream, "--sample cannot be combined with --stream"},
		{o.sample > 0 && o.where_mode, "--sample cannot be combined with --where"},
		{o.sample > 0 && o.path_out != .None, "--sample cannot be combined with --path-out"},
		{o.sample > 0 && o.each, "--sample cannot be combined with --each"},
		{o.sample > 0 && (o.explain || o.plan_out != "" || o.plan_file != ""), "--sample cannot be combined with --explain, --plan-out, or --plan-file"},
		{o.seed_set && !is_sample && !(cmd == .Run && o.sample > 0), "--seed only applies to schema sample and --sample"},
		{o.invalid && !is_sample, "--invalid only applies to schema sample"},
		{o.schema_package != "" && !is_odin, "--package only applies to schema odin"},
		{cmd == .Fmt && o.color_mode != .Auto && !o.diff_preview && o.to_render != .Table, "--color-output/--monochrome-output only apply to fmt with --diff or --to table"},
		{cmd == .Edit && has_edit_patch && (o.seq || len(o.vars) > 0 || len(o.lib_dirs) > 0), "--seq, -L, and --arg/--argjson/--rawfile/--slurpfile cannot be combined with edit --patch/--merge-patch"},
		{o.schema_table != "" && !is_check && cmd != .Fmt && cmd != .Diff && !(cmd == .Schema && (sv == .Sample || sv == .Odin || sv == .Diff)) && !(cmd == .Run && o.schema_file != "" && is_ddl_schema_path(o.schema_file)), "--table only applies to check, fmt, diff, schema sample/odin/diff, and query --to parquet|arrow with a SQL DDL schema"},
		{o.schema_table != "" && is_diff && o.old_schema == "" && o.new_schema == "" && !(cmd == .Schema && sv == .Diff && !o.diff_shape), "--table requires a schema (--schema, --old-schema/--new-schema, or schema diff files)"},
		{(cmd == .Edit || cmd == .Fmt) && o.in_place && o.check, "--in-place rewrites each file; --check only reads it"},
		{(cmd == .Edit || cmd == .Fmt) && o.in_place && o.diff_preview, "--in-place and --diff are mutually exclusive"},
		{o.output_file != "" && o.in_place, "--output and --in-place are mutually exclusive"},
		{o.in_place && len(o.files) == 0 && o.files_from == "", "--in-place requires at least one file"},
		{len(o.globs) > 0 && !can_walk_command(cmd, sv), "--glob only applies to filter runs, check, fmt, edit, inspect, and schema infer"},
		{o.no_ignore && !can_walk_command(cmd, sv), "--no-ignore only applies to filter runs, check, fmt, edit, inspect, and schema infer"},
		{o.files_from != "" && !can_walk_command(cmd, sv), "--files-from only applies to filter runs, check, fmt, edit, inspect, and schema infer"},
	}
	for r in rules2 { if r.bad { return strings.clone(r.msg, a) } }
	if cmd != .Run && cmd != .Config && cmd != .Serve && cmd != .Completions && !(cmd == .Schema && sv == .None) {
		scope := comp_scope_of(cmd, sv)
		Scope_Opt :: struct { label: string, set: bool, scopes: Comp_Scopes }
		// Priority-ordered command-scope flag checks (aligned with COMP_FLAGS scopes; Edit's custom messages stay in tail_rules).
		scope_opts := [?]Scope_Opt{
			{"--raw-output0",                         o.raw0,                                                       {.Root, .Edit}},
			{"-j/--join-output",                      o.join,                                                       {.Root, .Edit}},
			{"-r/--raw-output",                       o.raw,                                                        {.Root, .Edit}},
			{"-n/--null-input",                       o.null_input,                                                 {.Root, .Check, .Edit}},
			{"-R/--raw-input",                        o.raw_input,                                                  {.Root, .Check, .Edit}},
			{"-s/--slurp",                            o.slurp,                                                      {.Root, .Check, .Edit, .Infer}},
			{"-f/--from-file",                        o.from_file,                                                  {.Root, .Edit} + (Comp_Scopes{.Check} if has_cf else Comp_Scopes{})},
			{"-e/--exit-status",                      o.exit_status,                                                {.Root, .Edit}},
			{"--stream",                              o.stream,                                                     {.Root, .Edit}},
			{"--stream-errors",                       o.stream_errors,                                              {.Root, .Edit}},
			{"--each",                                o.each,                                                       {.Root, .Check}},
			{"--where",                               o.where_mode,                                                 {.Root}},
			{"--path-out",                            o.path_out != .None,                                          {.Root}},
			{"--explain",                             o.explain,                                                    {.Root, .Check, .Fmt}},
			{"--skip-bad",                            o.skip_bad,                                                   {.Root, .Check, .Fmt, .Infer}},
			{"--quarantine",                          o.quarantine != "",                                           {.Root, .Check, .Fmt, .Infer}},
			{"--max-steps",                           o.budget.steps > 0,                                           {.Root, .Check, .Edit}},
			{"--arg/--argjson/--rawfile/--slurpfile", len(o.vars) > 0,                                              {.Root, .Check, .Edit}},
			{"-L/--library-path",                     len(o.lib_dirs) > 0,                                          {.Root, .Check, .Edit}},
			{"--to",                                  o.has_to,                                                     {.Root, .Fmt, .Edit, .Inspect, .Infer, .Sample}},
			{"-C/-M",                                 o.color_mode != .Auto && !(cmd == .Edit && (o.color_mode != .Never || o.diff_preview)) && !(cmd == .Inspect && o.to_render == .Table), {.Root, .Fmt, .Diff, .Schema_Diff}},
			{"--schema",                              o.schema_file != "",                                          {.Root, .Check, .Fmt, .Diff, .Schema_Diff, .Sample, .Odin}},
			{"--schema-ref",                          o.schema_ref != "" || len(o.schema_ref_maps) > 0,             SC_SCHEMA_OPTS},
			{"--schema-draft",                        o.schema_draft != nil,                                        SC_SCHEMA_OPTS},
			{"--format-assert",                       o.format_assert,                                              SC_SCHEMA_OPTS},
			{"--no-format",                           o.no_formats != {},                                           SC_SCHEMA_OPTS},
			{"--seq",                                 o.seq,                                                        {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer}},
			{"--xml-arrays",                          .Xml_Arrays in o.cli_set,                                       {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}},
			{"--unread-entities",                     .Unread_Entities in o.cli_set,                                {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer}},
			{"--non-finite",                          .Non_Finite in o.cli_set,                                     {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer}},
			{"--yaml-schema",                         o.yaml_schema_set,                                            {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}},
			{"--out-yaml-schema",                     o.out_yaml_schema_set,                                        {.Root, .Fmt, .Edit, .Infer, .Sample}},
			{"--sheet/--table/--range/--defined-name", o.sheet_in.selector != .Sheet,                               {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}},
			{"--out-sheet",                           o.out_sheet != "",                                            {.Root, .Fmt}},
			{"--xlsx-*",                              o.sheet_out_flags != {},                                      {.Root, .Fmt}},
			{"--all-sheets",                          o.sheet_in.all_sheets,                                        {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}},
			{"--fill-merged",                         .Fill_Merged in o.sheet_in.flags,                             {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}},
			{"--grow-header",                         o.grow_header,                                                {.Root, .Fmt, .Edit}},
			{"DSV output options",                    o.dsv_out_set,                                                {.Root, .Fmt, .Edit, .Infer, .Sample, .Inspect}},
			{"output layout options",                 has_layout_opt,                                               {.Root, .Fmt, .Edit, .Diff, .Schema_Diff, .Inspect, .Infer, .Sample}},
		}
		verb_msg: string
		switch scope {
		case .Fmt:                 verb_msg = "cannot be combined with fmt"
		case .Check:               verb_msg = "cannot be combined with check"
		case .Edit:                verb_msg = "does not apply to edit"
		case .Diff, .Schema_Diff:  verb_msg = "does not apply to diff"
		case .Infer:               verb_msg = "does not apply to schema infer"
		case .Sample:              verb_msg = "does not apply to schema sample"
		case .Odin:                verb_msg = "does not apply to schema odin"
		case .Inspect:             verb_msg = "does not apply to inspect"
		case .Root, .Config, .Serve:
		}
		if verb_msg != "" {
			for so in scope_opts {
				if so.set && scope not_in so.scopes {
					return fmt.aprintf("%s %s", so.label, verb_msg, allocator = a)
				}
			}
		}
	}
	filter_from_stdin := o.from_file && ((is_check && o.check_filter == "-") || (!is_check && o.filter == "-"))
	if filter_from_stdin {
		if o.schema_file == "-" { return strings.clone("-f - and --schema - cannot both read from standard input", a) }
		if o.files_from == "-" { return strings.clone("-f - and --files-from - cannot both read from standard input", a) }
		if !is_check && !o.null_input && len(o.files) == 0 && o.files_from == "" {
			return strings.clone("-f - reads the filter from standard input; pass input files or -n/--null-input", a)
		}
	}
	if (cmd == .Run || (cmd == .Edit && !has_edit_patch)) && o.from_file && o.filter == nil {
		return strings.clone("-f/--from-file requires a filter file path", a)
	}
	for p in o.files {
		if o.in_place && p == "-" { return strings.clone("--in-place cannot rewrite stdin (-)", a) }
		if o.files_from == "-" && p == "-" { return strings.clone("--files-from - reads the list of files from standard input, which then holds no input", a) }
		if filter_from_stdin && p == "-" { return strings.clone("-f - reads the filter from standard input, which then holds no input", a) }
	}
	if cmd == .Edit && !has_edit_patch && o.filter == nil && !o.from_file { return strings.clone("edit needs a filter", a) }
	if o.no_filename && !o.each { return strings.clone("--no-filename has no use without --each", a) }
	if o.each && !o.no_filename {
		if o.to_render != .None {
			return fmt.aprintf("--each labels output lines, which corrupts --to %s output: add --no-filename", o.to_name, allocator = a)
		}
		if o.has_to {
			if te, ok := engine.entry_of_spec(o.to_spec); ok && (te.binary || te.tabular) {
				if te.binary {
					return strings.clone("--each labels the lines of its output, and binary output writes none: add --no-filename", a)
				}
				return fmt.aprintf("--each labels output lines, which corrupts --to %s tabular output: add --no-filename", o.to_name, allocator = a)
			}
		}
	}
	if o.seq && o.has_from {
		if fe, ok := engine.entry_of_spec(o.from_spec); ok && fe.family != .Json {
			return fmt.aprintf("--seq applies to JSON text sequences, not --from %s", fe.name, allocator = a)
		}
	}
	if o.sheet_in.sheet != "" && o.sheet_in.all_sheets {
		return fmt.aprintf("%s and --all-sheets are mutually exclusive", sheet_selector_flag(o.sheet_in.selector), allocator = a)
	}
	if o.dsv_in_set && o.has_from {
		if fe, ok := engine.entry_of_spec(o.from_spec); ok && !fe.tabular {
			flag := "--no-header" if (fe.family != .Sheet && o.dsv_in.no_header) else
				"--delimiter" if o.dsv_in.delimiter != 0 else
				"--comment" if o.dsv_in.comment != 0 else
				"--ragged" if .Ragged in o.dsv_tolerate else
				"--lazy-quotes" if .Bare_Quote in o.dsv_tolerate else ""
			if flag != "" {
				return fmt.aprintf("%s applies to CSV/TSV/DSV input, not --from %s", flag, fe.name, allocator = a)
			}
		}
	}
	if e := validate_sheet_input_families(o, cli_only = false); e != "" { return e }
	if o.out_sheet != "" {
		if o.sheet_in.all_sheets {
			return strings.clone("--out-sheet and --all-sheets are mutually exclusive", a)
		}
		if !output_matches_sheet(o, xlsx_only = false) {
			return strings.clone("--out-sheet requires XLSX/ODS output (--to xlsx, --to ods, or -o *.xlsx/*.ods)", a)
		}
	}
	if o.sheet_out_flags != {} && !output_matches_sheet(o, xlsx_only = true) {
		return strings.clone("--xlsx-* options require XLSX output (--to xlsx or -o *.xlsx)", a)
	}
	if .Xml_Arrays in o.cli_set {
		has_one_diff_schema := (o.old_schema != "") != (o.new_schema != "")
		diff_single_schema := is_diff && o.xml_arrays == .Schema && has_one_diff_schema && len(o.files) == 1
		if (cmd == .Diff && !diff_single_schema) || cmd == .Edit || (cmd == .Schema && sv != .Check && !diff_single_schema) {
			return strings.clone("--xml-arrays cannot be used with diff, edit, or schema", a)
		}
		if o.xml_arrays == .Schema && o.schema_file == "" && !diff_single_schema {
			return strings.clone("--xml-arrays=schema requires --schema <file>", a)
		}
	}
	if o.out_yaml_schema_set {
		if o.to_render != .None || (o.has_to && !to_is_family(o, .Yaml)) {
			return strings.clone("--out-yaml-schema requires YAML output (--to yaml or YAML input)", a)
		}
		if !o.has_to && cmd != .Fmt && cmd != .Edit {
			return strings.clone("--out-yaml-schema requires YAML output (--to yaml)", a)
		}
	}
	if o.xml_root != "" {
		if !engine.xml_is_valid_name(o.xml_root) {
			return fmt.aprintf("invalid --root name %q: must be a valid XML element name", o.xml_root, allocator = a)
		}
		if cmd != .Run && cmd != .Fmt && cmd != .Inspect && !is_sample && !(cmd == .Edit && has_edit_patch) {
			return strings.clone("--root only applies to XML output (query, fmt, inspect, edit --patch, or schema sample)", a)
		}
		if o.has_to {
			if !to_is_family(o, .Xml) {
				return fmt.aprintf("--root only applies to XML output, not --to %s", o.to_name, allocator = a)
			}
		} else if cmd != .Fmt {
			return strings.clone("--root requires XML output (--to xml)", a)
		}
	}
	if e := validate_markup_yaml_input_families(o, cli_only = false); e != "" { return e }
	if o.encoding != .Auto || o.encoding_lossy {
		if o.has_from {
			if fe, ok := engine.entry_of_spec(o.from_spec); ok && fe.binary {
				if o.encoding != .Auto {
					return fmt.aprintf("--encoding %s cannot be combined with binary format --from %s", engine.encoding_name(o.encoding), fe.name, allocator = a)
				}
				return fmt.aprintf("--encoding-lossy cannot be combined with binary format --from %s", fe.name, allocator = a)
			}
		} else {
			for p in o.files {
				if p == "-" || walk_is_unlisted(o, p) { continue }
				chk_p := p
				if fp, _, has_frag := split_sheet_fragment(p, false); has_frag { chk_p = fp }
				if fe, _, ok := engine.format_of_path(chk_p); ok && fe.binary {
					if o.encoding != .Auto {
						return fmt.aprintf("--encoding %s cannot be combined with binary file %s (%s)", engine.encoding_name(o.encoding), p, fe.name, allocator = a)
					}
					return fmt.aprintf("--encoding-lossy cannot be combined with binary file %s (%s)", p, fe.name, allocator = a)
				}
			}
		}
	}
	if o.has_from {
		o.from_spec = promote_yaml_spec(o, o.from_spec)
	}
	if o.comments {
		if !is_sample { return strings.clone("--comments only applies to schema sample", a) }
		holds_comment := false
		if o.to_render == .None {
			if te, tok := engine.entry_of_spec(o.to_spec); tok {
				holds_comment = (.Comment in te.format.facts) if !te.tabular else (o.dsv_out.comment != 0)
			} else {
				holds_comment = true
			}
		}
		if !holds_comment {
			return fmt.aprintf("--comments writes a description as a comment, and %s holds no comment", o.to_name, allocator = a)
		}
	}
	tail_rules := [?]Rule{
		{o.quarantine != "" && o.stream && o.stream_errors, "--stream-errors tells a bad record as an event, so --quarantine cannot go with it"},
		{o.skip_bad && o.stream && o.stream_errors, "--stream-errors with --stream cannot be combined with --skip-bad"},
		{cmd == .Edit && o.has_to && !has_edit_patch, "edit rewrites each file in its own format, so --to cannot be used"},
		{cmd == .Edit && (o.raw || o.join || o.raw0), "--raw-output, --join-output, and --raw-output0 cannot be combined with edit"},
		{cmd == .Edit && o.color_mode == .Always && !o.diff_preview, "--color-output with edit requires --diff"},
		{cmd == .Edit && o.null_input, "--null-input cannot be combined with edit"},
		{cmd == .Edit && (o.stream || o.stream_errors), "--stream and --stream-errors cannot be combined with edit"},
		{cmd == .Edit && has_edit_patch && (o.raw_input || o.slurp), "--raw-input and --slurp cannot be combined with edit --patch/--merge-patch"},
	}
	for r in tail_rules { if r.bad { return strings.clone(r.msg, a) } }
	first_raw_out_flag :: proc "contextless" (o: ^Options) -> string {
		return "-r" if (o.raw && !o.join && !o.raw0) else "-j" if (o.join && !o.raw0) else "--raw-output0" if o.raw0 else ""
	}
	first_text_out_flag :: proc "contextless" (o: ^Options, allow_color, forbid_compact: bool) -> string {
		if f := first_raw_out_flag(o); f != "" { return f }
		return "-a" if o.ascii else "-C" if (o.color_mode == .Always && !allow_color) else "--tab" if o.tab else "--indent" if o.indent_set else "-c" if (forbid_compact && o.compact) else "--seq" if o.seq else ""
	}
	first_dsv_out_flag :: proc "contextless" (o: ^Options) -> string {
		return "--out-delimiter" if o.dsv_out.delimiter != 0 else "--out-comment" if o.dsv_out.comment != 0 else "--crlf" if o.dsv_out.crlf else "--grow-header" if o.grow_header else ""
	}
	if o.has_to {
		if o.to_render != .None {
			if o.where_mode { return fmt.aprintf("--where cannot be combined with --to %s", o.to_name, allocator = a) }
			if o.path_out != .None { return fmt.aprintf("--path-out cannot be combined with --to %s", o.to_name, allocator = a) }
			bad_r := first_text_out_flag(o, allow_color = o.to_render == .Table, forbid_compact = false)
			if bad_r == "" { bad_r = first_dsv_out_flag(o) }
			if bad_r != "" { return fmt.aprintf("%s cannot be combined with --to %s", bad_r, o.to_name, allocator = a) }
		} else if te, tok := engine.entry_of_spec(o.to_spec); tok {
			is_single_json := te.id == .Json && o.to_framing == .Single && !o.to_jcs
			if o.to_jcs {
				bad_jcs := "--indent" if o.indent_set else "--tab" if o.tab else "-a/--ascii-output" if o.ascii else "--seq" if o.seq else "-C/--color-output" if (o.color_mode == .Always && !(cmd == .Fmt && o.diff_preview)) else ""
				if bad_jcs != "" { return fmt.aprintf("%s cannot be combined with --to json:jcs", bad_jcs, allocator = a) }
			}
			if o.where_mode && !is_single_json {
				return fmt.aprintf("--where cannot be combined with --to %s", o.to_name, allocator = a)
			}
			if o.seq && !(te.id == .Json && (o.to_framing == .Single || o.to_framing == .Seq)) {
				return fmt.aprintf("--seq cannot be combined with --to %s (RFC 7464 only supports JSON output; use --from json-seq --to %s to convert)", o.to_name, o.to_name, allocator = a)
			}
			if o.path_out != .None && !is_single_json {
				return fmt.aprintf("--path-out cannot be combined with --to %s", o.to_name, allocator = a)
			}
			if te.tabular {
				if bad := first_text_out_flag(o, allow_color = false, forbid_compact = true); bad != "" {
					return fmt.aprintf("%s cannot be combined with --to %s", bad, o.to_name, allocator = a)
				}
			} else if te.binary {
				if first_text_out_flag(o, allow_color = false, forbid_compact = true) != "" {
					return fmt.aprintf("text formatting options cannot be combined with --to %s", o.to_name, allocator = a)
				}
			} else {
				if !is_single_json {
					bad_nj := first_raw_out_flag(o)
					if bad_nj == "" && o.color_mode == .Always && !(cmd == .Fmt && o.diff_preview) { bad_nj = "-C" }
					if bad_nj != "" { return fmt.aprintf("%s cannot be combined with --to %s", bad_nj, o.to_name, allocator = a) }
				}
				if te.id == .Json && o.to_framing == .Lines && (o.tab || (o.indent_set && o.indent > 0)) {
					return fmt.aprintf("--tab/--indent cannot be combined with --to %s", o.to_name, allocator = a)
				}
			}
			if !te.tabular {
				if bad_dsv := first_dsv_out_flag(o); bad_dsv != "" {
					return fmt.aprintf("%s applies to CSV/TSV/DSV output, not --to %s", bad_dsv, o.to_name, allocator = a)
				}
				if o.dsv_out.no_header && te.family != .Sheet {
					return fmt.aprintf("--out-no-header applies to CSV/TSV/DSV/XLSX/ODS/table output, not --to %s", o.to_name, allocator = a)
				}
			}
		}
	} else if cmd == .Run {
		if bad_dsv := first_dsv_out_flag(o); bad_dsv != "" {
			return fmt.aprintf("%s applies to CSV/TSV/DSV output (pass --to csv/tsv/dsv)", bad_dsv, allocator = a)
		}
		if o.dsv_out.no_header {
			return strings.clone("--out-no-header applies to CSV/TSV/DSV/XLSX/ODS/table output (pass --to csv/tsv/dsv/xlsx/ods/table)", a)
		}
	}
	return ""
}

@(private, optimization_mode = "favor_size")
has_named :: proc(items: []$T, name: string) -> bool {
	for it in items {
		if it.name == name { return true }
	}
	return false
}

@(private, optimization_mode = "favor_size")
parse_with_spec :: proc(raw: string, a: runtime.Allocator, skip_fs := false) -> (ws: With_Spec, err: string) {
	eq := strings.index_byte(raw, '=')
	if eq <= 0 || eq + 1 >= len(raw) {
		return {}, fmt.aprintf("invalid --with %q (expected NAME=[FORMAT:]PATH)", raw, allocator = a)
	}
	name, rhs := raw[:eq], raw[eq + 1:]
	if !engine.is_simple_ident(name) {
		return {}, fmt.aprintf("invalid --with variable name %q (must be a valid jq identifier)", name, allocator = a)
	}
	if name == "ARGS" || name == "ENV" || name == "JQ_BUILD_CONFIGURATION" || name == "__prog_args" {
		return {}, fmt.aprintf("--with variable name %q conflicts with built-in jq variable", name, allocator = a)
	}

	hash_pos := strings.index_byte(rhs, '#')
	colon_search := rhs[:hash_pos] if hash_pos >= 0 else rhs
	colon1 := strings.index_byte(colon_search, ':')
	is_win_drive := colon1 == 1 && len(rhs) >= 2 && ((rhs[0] >= 'a' && rhs[0] <= 'z') || (rhs[0] >= 'A' && rhs[0] <= 'Z'))
	if colon1 == 0 {
		if !skip_fs && os.exists(rhs) { return {name = name, path = rhs}, "" }
		return {}, fmt.aprintf("invalid --with %q: empty format prefix", raw, allocator = a)
	}
	if colon1 > 0 && !is_win_drive && !strings.contains_any(rhs[:colon1], "/\\") {
		// Check multi-colon format specifiers first (e.g. `yaml:merge:file.yaml`, `cbor:preferred:file.cbor`).
		if colon2_rel := strings.index_byte(colon_search[colon1 + 1:], ':'); colon2_rel > 0 {
			colon2 := colon1 + 1 + colon2_rel
			if !strings.contains_any(rhs[colon1 + 1:colon2], "/\\") {
				if sp2, fr2, ok2 := parse_format(rhs[:colon2]); ok2 {
					p2 := rhs[colon2 + 1:]
					if p2 == "" { return {}, fmt.aprintf("invalid --with %q: missing file path", raw, allocator = a) }
					return {name = name, path = p2, has_fmt = true, spec = sp2, framing = fr2}, ""
				}
			}
		}
		fmt1, p1 := rhs[:colon1], rhs[colon1 + 1:]
		if p1 == "" {
			if !skip_fs && os.exists(rhs) { return {name = name, path = rhs}, "" }
			return {}, fmt.aprintf("invalid --with %q: missing file path", raw, allocator = a)
		}
		if sp1, fr1, ok1 := parse_format(fmt1); ok1 {
			return {name = name, path = p1, has_fmt = true, spec = sp1, framing = fr1}, ""
		}
		if !skip_fs && os.exists(rhs) { return {name = name, path = rhs}, "" }
		return {}, fmt.aprintf("invalid --with %q: unknown format %q", raw, fmt1, allocator = a)
	}
	return {name = name, path = rhs}, ""
}
