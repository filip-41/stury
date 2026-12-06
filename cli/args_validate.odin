package cli

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"

@(private)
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

@(private = "file")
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
			append(&steps, tape.Step(tape.Name(s[:e])))
			s = s[e:]
		}
	}
	return steps[:], true
}

@(private = "file")
validate_input_family :: proc(o: ^Options, flag: string, fam: engine.Family, label, from_hint: string, allow_null: bool) -> string {
	a := o.allocator
	if o.null_input {
		return "" if allow_null else fmt.aprintf("%s cannot be used with --null-input", flag, allocator = a)
	}
	if o.has_from {
		if fe, ok := engine.entry_of_spec(o.from_spec); ok && fe.family != fam {
			return fmt.aprintf("%s applies to %s input, not --from %s", flag, label, fe.name, allocator = a)
		}
		return ""
	}
	if !o.walked && o.project_config == nil {
		if o.files_from != "" || o.config_file != "" {
			return ""
		}
		for p in o.files {
			if p != "-" && os.is_dir(p) {
				return ""
			}
		}
	}
	if len(o.files) == 0 {
		if o.walked {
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
		sp, _ := detect_file_spec(o, p)
		if fe, ok := engine.entry_of_spec(sp); ok {
			if fe.family == fam {
				return ""
			}
			if first_bad_path == "" {
				first_bad_path, first_bad_name = p, fe.name
			}
		}
	}
	if first_bad_path != "" {
		return fmt.aprintf("%s applies to %s input, not %s (%s)", flag, label, first_bad_path, first_bad_name, allocator = a)
	}
	return ""
}

@(private = "file")
to_is_family :: #force_inline proc "contextless" (o: ^Options, fam: engine.Family) -> bool {
	if !o.has_to || o.to_render != .None { return false }
	te, tok := engine.entry_of_spec(o.to_spec)
	return tok && te.family == fam
}

@(private)
validate_resolved_input_families :: proc(o: ^Options) -> string {
	if !o.walked && o.project_config == nil {
		return ""
	}
	if .Xml_Arrays in o.cli_set {
		if e := validate_input_family(o, "--xml-arrays", .Xml, "XML", "xml", allow_null = true); e != "" { return e }
	}
	if .Yaml_Schema in o.cli_set && !to_is_family(o, .Yaml) {
		if e := validate_input_family(o, "--yaml-schema", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
	}
	if .Merge_Keys in o.cli_set || .Alias_Limit in o.cli_set {
		if e := validate_input_family(o, "--merge-keys" if (.Merge_Keys in o.cli_set) else "--alias-limit", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
	}
	if .All_Sheets in o.cli_set {
		if e := validate_input_family(o, "--all-sheets", .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
	}
	if .Sheet in o.cli_set && !to_is_family(o, .Sheet) {
		if e := validate_input_family(o, "--sheet", .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
	}
	return ""
}

@(private)
validate_options :: proc(o: ^Options) -> string {
	a := o.allocator
	cmd, sv := o.command, o.schema_verb
	if o.follow {
		if fe := validate_follow_options(o); fe != "" { return fe }
		o.skip_bad = true
		o.unbuffered = true
	}
	is_sample := cmd == .Schema && sv == .Sample
	is_diff := cmd == .Diff || (cmd == .Schema && sv == .Diff)
	is_check := cmd == .Check || (cmd == .Schema && sv == .Check)
	if cmd == .Completions {
		if o.any_flag_seen {
			return strings.clone("completions takes no options (only <bash|zsh|fish> or --help)", a)
		}
		if len(o.files) != 1 {
			return strings.clone("usage: stury completions <bash|zsh|fish>", a)
		}
		if o.files[0] != "bash" && o.files[0] != "zsh" && o.files[0] != "fish" {
			return fmt.aprintf("unknown shell %q (expected bash, zsh, or fish)", o.files[0], allocator = a)
		}
	}
	if cmd == .Config {
		if o.non_config_flag_seen {
			return strings.clone("config only accepts --check, --json, --config, --no-config, and --help", a)
		}
		if o.check && o.diff_json {
			return strings.clone("--check and --json are mutually exclusive for config", a)
		}
		if len(o.files) > 0 || o.filter != nil {
			return strings.clone("config takes no positional arguments", a)
		}
	}
	if o.serve_flag_seen && cmd != .Serve {
		return strings.clone("--socket, --max-cache, --max-request-bytes, --idle-timeout, --conn-timeout, --max-conns, and --allow-files only apply to serve", a)
	}
	if cmd == .Serve {
		if !serve_platform_supported() {
			return strings.clone("serve is only supported on Unix platforms (Unix domain sockets)", a)
		}
		if o.non_serve_flag_seen {
			return strings.clone("serve only accepts --socket, --max-cache, --max-request-bytes, --idle-timeout, --conn-timeout, --max-conns, --allow-files, --dups, --max-steps, --max-memory, --max-depth, --max-nodes, --expansion-limit, --schema-ref, --schema-draft, --format-assert, -L/--library-path, --config, --no-config, and --help", a)
		}
		if len(o.files) > 0 || o.filter != nil {
			return strings.clone("serve takes no positional arguments", a)
		}
		if o.serve_socket == "" {
			return strings.clone("serve requires --socket <path>", a)
		}
		for b in transmute([]u8)o.serve_socket {
			if b == 0 {
				return strings.clone("--socket path must not contain NUL bytes", a)
			}
		}
		max_len := serve_max_socket_path_len()
		if len(o.serve_socket) > max_len {
			return fmt.aprintf("--socket path exceeds maximum Unix socket path length (%d bytes)", max_len, allocator = a)
		}
	}
	has_cf := o.check_filter != nil
	Rule :: struct { bad: bool, msg: string }
	rules := [?]Rule{
		{o.config_file != "" && o.no_config, "--config and --no-config are mutually exclusive"},
		{o.no_baseline && !is_check, "--no-baseline only applies to check"},
		{o.no_baseline && o.baseline_file != "", "--baseline and --no-baseline are mutually exclusive"},
		{o.no_baseline && o.update_baseline_file != "", "--update-baseline and --no-baseline are mutually exclusive"},
		{o.baseline_root != "" && !(is_check || ((cmd == .Fmt || cmd == .Edit) && o.check)), "--baseline-root only applies to check, fmt --check, and edit --check"},
		{has_cf && !is_check, "--filter only applies to check"},
		{has_cf && o.schema_file == "", "check --filter requires --schema <file>"},
		{has_cf && len(o.files) > 0, "check --filter checks a filter against a schema and takes no input files"},
		{has_cf && o.quarantine != "", "--quarantine cannot be combined with check --filter"},
		{has_cf && o.skip_bad, "--skip-bad cannot be combined with check --filter"},
		{has_cf && len(o.redact_paths) > 0, "--redact cannot be combined with check --filter"},
		{has_cf && len(o.globs) > 0, "--glob cannot be combined with check --filter"},
		{has_cf && o.files_from != "", "--files-from cannot be combined with check --filter"},
		{has_cf && o.no_ignore, "--no-ignore cannot be combined with check --filter"},
		{has_cf && o.report == .Basic, "--report basic does not apply to check --filter; use lines, problem, json, sarif, github, gitlab, or junit"},
		{is_check && o.quarantine != "" && is_ci_report(o.report), "--quarantine cannot be combined with --report json, sarif, github, gitlab, or junit"},
		{(o.baseline_file != "" || o.update_baseline_file != "") && !is_check, "--baseline and --update-baseline only apply to check"},
		{o.baseline_file != "" && o.update_baseline_file != "", "--baseline and --update-baseline are mutually exclusive"},
		{(o.baseline_file != "" || o.update_baseline_file != "") && o.quarantine != "", "--quarantine cannot be combined with --baseline or --update-baseline"},
		{o.update_baseline_file != "" && o.report_set, "--update-baseline cannot be combined with --report"},
		{o.report_set && !is_check && cmd != .Fmt && cmd != .Edit && !is_diff, "--report only applies to check, diff --compat, fmt --check, and edit --check"},
		{o.report_set && cmd == .Fmt && !o.check, "--report only applies to fmt --check"},
		{o.report_set && cmd == .Fmt && (o.report == .Basic || o.report == .Problem), "--report basic and problem do not apply to fmt --check; use lines, json, sarif, github, gitlab, or junit"},
		{o.report_set && cmd == .Edit && !o.check, "--report only applies to edit --check"},
		{o.report_set && cmd == .Edit && (o.report == .Basic || o.report == .Problem), "--report basic and problem do not apply to edit --check; use lines, json, sarif, github, gitlab, or junit"},
		{(cmd == .Edit || cmd == .Fmt) && o.diff_preview && is_ci_report(o.report), "--diff cannot be combined with --report json, sarif, github, gitlab, or junit"},
		{o.report_set && is_diff && o.compat == .None, "--report only applies to diff --compat"},
		{o.report_set && is_diff && (o.report == .Basic || o.report == .Problem), "--report basic and problem do not apply to diff --compat; use lines, json, sarif, github, gitlab, or junit"},
		{is_diff && o.diff_json && is_ci_report(o.report), "--json cannot be combined with --report json, sarif, github, gitlab, or junit"},
		{o.report_set && is_diff && o.compat != .None && !((cmd == .Schema && sv == .Diff) || o.diff_shape || (o.old_schema != "" && o.new_schema != "") || ((o.schema_file != "" || o.schema_flag_set) && len(o.files) == 2 && o.old_schema == "" && o.new_schema == "")), "--report on diff --compat requires two schemas (--schema, --old-schema/--new-schema, --shape, or schema diff)"},
		{o.jsonpath && cmd != .Run && !(is_check && has_cf), "--jsonpath can only be used with query execution or check --filter"},
		{o.sql && cmd != .Run && !(is_check && has_cf), "--sql can only be used with query execution or check --filter"},
		{o.sql && o.jsonpath, "--sql and --jsonpath are mutually exclusive"},
		{o.sql && (o.stream || o.stream_errors), "--sql cannot be combined with --stream"},
		{o.sql && o.raw_input, "--sql cannot be combined with --raw-input"},
		{o.sql && o.each, "--sql cannot be combined with --each"},
		{len(o.with_sources) > 0 && cmd != .Run, "--with can only be used with query execution"},
		{len(o.with_sources) > 0 && o.jsonpath, "--with cannot be combined with --jsonpath"},
		{len(o.with_sources) > 0 && (o.stream || o.stream_errors), "--with cannot be combined with --stream"},
	}
	for r in rules { if r.bad { return strings.clone(r.msg, a) } }
	for ws in o.with_sources {
		if has_var_spec(o.vars[:], ws.name) {
			return fmt.aprintf("--with variable %q conflicts with --arg/--argjson/--rawfile/--slurpfile", ws.name, allocator = a)
		}
	}
	rules2 := [?]Rule{
		{(o.plan_out != "" || o.plan_file != "") && cmd != .Run, "--plan-out/--plan-file can only be used with query execution"},
		{len(o.redact_paths) > 0 && !(cmd == .Check || (cmd == .Schema && sv == .Check)), "--redact only applies to check (--report problem|json|sarif|github|gitlab|junit or --quarantine)"},
		{o.in_place && cmd != .Fmt && cmd != .Edit, "--in-place only applies to fmt and edit"},
		{o.check && cmd != .Fmt && cmd != .Edit && cmd != .Config, "--check only applies to fmt, edit, and config"},
		{o.reflow && cmd != .Edit, "--reflow only applies to edit"},
		{o.diff_preview && cmd != .Edit && cmd != .Fmt, "--diff only applies to fmt and edit"},
		{o.diff_patch && cmd != .Diff, "--patch only applies to diff"},
		{o.diff_merge_patch && cmd != .Diff, "--merge-patch only applies to diff"},
		{o.diff_patch && o.diff_merge_patch, "--patch and --merge-patch are mutually exclusive"},
		{(o.patch_file != "" || o.merge_patch_file != "") && cmd != .Edit, "--patch/--merge-patch file only applies to edit"},
		{o.patch_file != "" && o.merge_patch_file != "", "--patch and --merge-patch are mutually exclusive"},
		{(o.patch_file != "" || o.merge_patch_file != "") && (o.filter != nil || o.from_file), "--patch/--merge-patch cannot be combined with a jq filter"},
		{o.diff_arrays != .Sequence && cmd != .Diff, "--set only applies to diff" if o.diff_arrays == .Set else "--position only applies to diff"},
		{len(o.diff_keys_raw) > 0 && cmd != .Diff, "--key only applies to diff"},
		{o.diff_shape && !is_diff, "--shape only applies to diff"},
		{o.compat != .None && !is_diff, "--compat only applies to diff and schema diff"},
		{o.ranges && !(is_diff || (cmd == .Schema && sv == .Infer)), "--ranges only applies to schema infer and diff"},
		{o.count > 0 && !is_sample, "--count only applies to schema sample"},
		{o.seed_set && !is_sample, "--seed only applies to schema sample"},
		{o.invalid && !is_sample, "--invalid only applies to schema sample"},
		{o.schema_package_set && !(cmd == .Schema && sv == .Odin), "--package only applies to schema odin"},
		{(cmd == .Edit || cmd == .Fmt) && o.in_place && o.check, "--in-place rewrites each file; --check only reads it"},
		{(cmd == .Edit || cmd == .Fmt) && o.in_place && o.diff_preview, "--in-place and --diff are mutually exclusive"},
		{o.in_place && len(o.files) == 0 && o.files_from == "", "--in-place requires at least one file"},
		{len(o.globs) > 0 && !can_walk_command(cmd, sv), "--glob only applies to filter runs, check, fmt, edit, and schema infer"},
		{o.no_ignore && !can_walk_command(cmd, sv), "--no-ignore only applies to filter runs, check, fmt, edit, and schema infer"},
		{o.files_from != "" && !can_walk_command(cmd, sv), "--files-from only applies to filter runs, check, fmt, edit, and schema infer"},
	}
	for r in rules2 { if r.bad { return strings.clone(r.msg, a) } }
	for p in o.files {
		if o.in_place && p == "-" { return strings.clone("--in-place cannot rewrite stdin (-)", a) }
		if o.files_from == "-" && p == "-" { return strings.clone("--files-from - reads the list of files from standard input, which then holds no input", a) }
	}
	has_edit_patch := o.patch_file != "" || o.merge_patch_file != ""
	if cmd == .Edit && !has_edit_patch && o.filter == nil && !o.from_file { return strings.clone("edit needs a filter", a) }
	if o.no_filename && !o.each { return strings.clone("--no-filename has no use without --each", a) }
	if o.each && !o.no_filename && o.has_to {
		if te, ok := engine.entry_of_spec(o.to_spec); ok && te.binary {
			return strings.clone("--each labels the lines of its output, and binary output writes none: add --no-filename", a)
		}
	}
	if o.seq && o.has_from {
		if fe, ok := engine.entry_of_spec(o.from_spec); ok && fe.family != .Json {
			return fmt.aprintf("--seq applies to JSON text sequences, not --from %s", fe.name, allocator = a)
		}
	}
	if o.sheet_in.sheet != "" && o.sheet_in.all_sheets {
		return strings.clone("--sheet and --all-sheets are mutually exclusive", a)
	}
	if o.dsv_in_set && o.has_from {
		if fe, ok := engine.entry_of_spec(o.from_spec); ok && !fe.tabular {
			if fe.family == .Sheet {
				dsv_only := "--delimiter" if o.dsv_in.delimiter != 0 else
					"--comment" if o.dsv_in.comment != 0 else
					"--ragged" if .Ragged in o.dsv_tolerate else
					"--lazy-quotes" if .Bare_Quote in o.dsv_tolerate else ""
				if dsv_only != "" {
					return fmt.aprintf("%s applies to CSV/TSV/DSV input, not --from %s", dsv_only, fe.name, allocator = a)
				}
			} else {
				flag := "--no-header" if o.dsv_in.no_header else
					"--delimiter" if o.dsv_in.delimiter != 0 else
					"--comment" if o.dsv_in.comment != 0 else
					"--ragged" if .Ragged in o.dsv_tolerate else
					"--lazy-quotes"
				return fmt.aprintf("%s applies to CSV/TSV/DSV input, not --from %s", flag, fe.name, allocator = a)
			}
		}
	}
	if o.sheet_in.all_sheets {
		if e := validate_input_family(o, "--all-sheets", .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
	}
	if o.sheet_in.sheet != "" && !to_is_family(o, .Sheet) {
		if e := validate_input_family(o, "--sheet", .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
	}
	if o.xml_arrays_set {
		has_one_diff_schema := (o.old_schema != "") != (o.new_schema != "")
		diff_single_schema := is_diff && o.xml_arrays == .Schema && has_one_diff_schema && len(o.files) == 1
		if (cmd == .Diff && !diff_single_schema) || cmd == .Edit || (cmd == .Schema && sv != .Check && !diff_single_schema) {
			return strings.clone("--xml-arrays cannot be used with diff, edit, or schema", a)
		}
		if o.xml_arrays == .Schema && o.schema_file == "" && !diff_single_schema {
			return strings.clone("--xml-arrays=schema requires --schema <file>", a)
		}
		if e := validate_input_family(o, "--xml-arrays", .Xml, "XML", "xml", allow_null = true); e != "" { return e }
	}
	if o.yaml_schema_set && !to_is_family(o, .Yaml) {
		if e := validate_input_family(o, "--yaml-schema", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
	}
	if o.merge_keys || o.alias_limit_set {
		if e := validate_input_family(o, "--merge-keys" if o.merge_keys else "--alias-limit", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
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
		{o.quarantine != "" && o.stream_errors, "--stream-errors tells a bad record as an event, so --quarantine cannot go with it"},
		{o.skip_bad && o.stream_errors, "--stream-errors tells a bad record as an event, so --skip-bad cannot go with it"},
		{cmd == .Edit && o.has_to && !has_edit_patch, "edit rewrites each file in its own format, so --to cannot be used"},
		{cmd == .Edit && (o.raw || o.join || o.raw0 || o.color_mode == .Always || o.null_input || o.stream || o.stream_errors || (has_edit_patch && (o.raw_input || o.slurp))), "invalid option combination with edit"},
	}
	for r in tail_rules { if r.bad { return strings.clone(r.msg, a) } }
	if o.has_to {
		if o.to_render != .None {
			if o.raw0 { return fmt.aprintf("--raw-output0 cannot be combined with --to %s", o.to_name, allocator = a) }
		} else if te, tok := engine.entry_of_spec(o.to_spec); tok {
			if o.raw0 && te.family != .Json { return fmt.aprintf("--raw-output0 cannot be combined with --to %s", o.to_name, allocator = a) }
			if te.tabular {
				bad := "-r" if (o.raw && !o.join && !o.raw0) else "-j" if (o.join && !o.raw0) else "--raw-output0" if o.raw0 else "-a" if o.ascii else "-C" if o.color_mode == .Always else "--tab" if o.tab else "--indent" if o.indent_set else "-c" if o.compact else "--seq" if o.seq else ""
				if bad != "" { return fmt.aprintf("%s cannot be combined with --to %s", bad, o.to_name, allocator = a) }
			} else if te.binary {
				if o.raw || o.join || o.raw0 || o.ascii || o.color_mode == .Always || o.tab || o.indent_set || o.compact || o.seq {
					return fmt.aprintf("text formatting options cannot be combined with --to %s", o.to_name, allocator = a)
				}
			} else if te.id == .Json && o.to_framing == .Lines && (o.tab || (o.indent_set && o.indent > 0)) {
				return fmt.aprintf("--tab/--indent cannot be combined with --to %s", o.to_name, allocator = a)
			}
		}
	}
	return ""
}

@(private)
has_var_spec :: proc(vars: []Var_Spec, name: string) -> bool {
	for vs in vars {
		if vs.name == name { return true }
	}
	return false
}

@(private)
has_with_source :: proc(sources: []With_Spec, name: string) -> bool {
	for ws in sources {
		if ws.name == name { return true }
	}
	return false
}

@(private)
is_jq_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 { return false }
	c0 := s[0]
	if !((c0 >= 'a' && c0 <= 'z') || (c0 >= 'A' && c0 <= 'Z') || c0 == '_') { return false }
	for c in transmute([]u8)s[1:] {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') { return false }
	}
	return true
}

@(private = "file")
has_path_sep :: proc "contextless" (s: string) -> bool {
	for c in transmute([]u8)s {
		if c == '/' || c == '\\' { return true }
	}
	return false
}

@(private)
parse_with_spec :: proc(raw: string, a: runtime.Allocator) -> (ws: With_Spec, err: string) {
	eq := strings.index_byte(raw, '=')
	if eq <= 0 || eq + 1 >= len(raw) {
		return {}, fmt.aprintf("invalid --with %q (expected NAME=[FORMAT:]PATH)", raw, allocator = a)
	}
	name, rhs := raw[:eq], raw[eq + 1:]
	if !is_jq_ident(name) {
		return {}, fmt.aprintf("invalid --with variable name %q (must be a valid jq identifier)", name, allocator = a)
	}
	if name == "ARGS" || name == "ENV" || name == "JQ_BUILD_CONFIGURATION" || name == "__prog_args" {
		return {}, fmt.aprintf("--with variable name %q conflicts with built-in jq variable", name, allocator = a)
	}

	colon1 := strings.index_byte(rhs, ':')
	is_win_drive := colon1 == 1 && len(rhs) >= 2 && ((rhs[0] >= 'a' && rhs[0] <= 'z') || (rhs[0] >= 'A' && rhs[0] <= 'Z'))
	if colon1 == 0 {
		if os.exists(rhs) { return {name = name, path = rhs}, "" }
		return {}, fmt.aprintf("invalid --with %q: empty format prefix", raw, allocator = a)
	}
	if colon1 > 0 && !is_win_drive && !has_path_sep(rhs[:colon1]) {
		// Check multi-colon format specifiers first (e.g. `yaml:merge:file.yaml`, `cbor:preferred:file.cbor`).
		if colon2_rel := strings.index_byte(rhs[colon1 + 1:], ':'); colon2_rel > 0 {
			colon2 := colon1 + 1 + colon2_rel
			if !has_path_sep(rhs[colon1 + 1:colon2]) {
				if sp2, fr2, ok2 := parse_format(rhs[:colon2]); ok2 {
					p2 := rhs[colon2 + 1:]
					if p2 == "" { return {}, fmt.aprintf("invalid --with %q: missing file path", raw, allocator = a) }
					return {name = name, path = p2, has_fmt = true, spec = sp2, framing = fr2}, ""
				}
			}
		}
		fmt1, p1 := rhs[:colon1], rhs[colon1 + 1:]
		if p1 == "" {
			if os.exists(rhs) { return {name = name, path = rhs}, "" }
			return {}, fmt.aprintf("invalid --with %q: missing file path", raw, allocator = a)
		}
		if sp1, fr1, ok1 := parse_format(fmt1); ok1 {
			return {name = name, path = p1, has_fmt = true, spec = sp1, framing = fr1}, ""
		}
		if os.exists(rhs) { return {name = name, path = rhs}, "" }
		return {}, fmt.aprintf("invalid --with %q: unknown format %q", raw, fmt1, allocator = a)
	}
	return {name = name, path = rhs}, ""
}
