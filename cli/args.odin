package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

VERSION_DEFINE :: #config(STURY_VERSION, "0.3.0")
VERSION :: VERSION_DEFINE[1:len(VERSION_DEFINE) - 1] when len(VERSION_DEFINE) >= 2 && (VERSION_DEFINE[0] == '"' || VERSION_DEFINE[0] == '\'') && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == VERSION_DEFINE[0] else VERSION_DEFINE
BUILD_CONFIG :: "odin " + ODIN_VERSION + " -target:" + ODIN_OS_STRING + "_" + ODIN_ARCH_STRING + " " + OPT_MODE
@(private)
VERSION_LINE :: "stury-" + VERSION + "\n"
@(private)
BUILD_CONFIG_LINE :: BUILD_CONFIG + "\n"

@(private)
SERVE_MAX_TIMEOUT_MS :: u64(max(i64)) / 1_000_000
@(private)
SERVE_MAX_CONNS_CAP :: 4096

@(private = "file")
OPT_MODE :: "-o:speed" when ODIN_OPTIMIZATION_MODE == .Speed else "-o:aggressive" when ODIN_OPTIMIZATION_MODE == .Aggressive else "-o:size" when ODIN_OPTIMIZATION_MODE == .Size else "-o:minimal" when ODIN_OPTIMIZATION_MODE == .Minimal else "-o:none"

Command :: enum u8 { Run, Check, Fmt, Edit, Schema, Diff, Completions, Config, Serve }
Schema_Verb :: enum u8 { None, Infer, Sample, Odin, Check, Diff }
Compat :: enum u8 { None, Backward, Forward, Full }
Report_Kind :: enum u8 { Lines, Basic, Problem, Json, Sarif, Github, Gitlab, Junit }
Color_Mode :: enum u8 { Auto, Always, Never }
Output_Render :: enum u8 { None, Table, Markdown }
Var_Kind :: enum u8 { Arg, Arg_Json, Raw_File, Slurp_File }
Rest_Mode :: enum u8 { Files, Args, Json_Args }

@(private, rodata)
REPORT_CHOICES := [?]string{"lines", "basic", "problem", "json", "sarif", "github", "gitlab", "junit"}
@(private, rodata)
COMPAT_CHOICES := [?]string{"backward", "forward", "full"}
@(private, rodata)
XML_ARRAYS_CHOICES := [?]string{"auto", "always", "schema"}
@(private, rodata)
YAML_SCHEMA_CHOICES := [?]string{"core", "json", "failsafe", "1.1"}
@(private, rodata)
DUPS_CHOICES := [?]string{"default", "last", "first", "all", "refuse"}
@(private, rodata)
SCHEMA_DRAFT_CHOICES := [?]string{"4", "6", "7", "2019-09", "2020-12"}
@(private, rodata)
SHELL_CHOICES := [?]string{"bash", "zsh", "fish"}

Var_Spec :: struct {
	name: string,
	raw:  string,
	kind: Var_Kind,
}

Pos_Spec :: struct {
	raw:     string,
	is_json: bool,
}

With_Spec :: struct {
	name:    string,
	path:    string,
	has_fmt: bool,
	spec:    engine.Spec,
	framing: engine.Framing,
}

@(private)
Cli_Flag :: enum u8 {
	Dups,
	Indent,
	Tab,
	Compact,
	Sort_Keys,
	Ascii,
	Color,
	From,
	To,
	Report,
	Baseline,
	Baseline_Root,
	Max_Errors,
	Schema,
	Schema_Ref,
	Schema_Draft,
	Format_Assert,
	Skip_Bad,
	No_Ignore,
	Threads,
	Max_Depth,
	Max_Memory,
	Max_Steps,
	Max_Nodes,
	Expansion_Limit,
	Alias_Limit,
	Yaml_Schema,
	Merge_Keys,
	Xml_Arrays,
	Unread_Entities,
	Infer,
	Delimiter,
	Comment,
	No_Header,
	Ragged,
	Lazy_Quotes,
	Out_Delimiter,
	Out_Comment,
	Out_No_Header,
	Crlf,
	Grow_Header,
	Sheet,
	All_Sheets,
}

Options :: struct {
	command:           Command,
	schema_verb:       Schema_Verb,
	jsonpath:          bool,
	sql:               bool,
	compact:           bool,
	indent_set:        bool,
	tab:               bool,
	raw:               bool,
	join:              bool,
	raw0:              bool,
	ascii:             bool,
	sort_keys:         bool,
	unbuffered:        bool,
	null_input:        bool,
	slurp:             bool,
	raw_input:         bool,
	from_file:         bool,
	seq:               bool,
	stream:            bool,
	stream_errors:     bool,
	exit_status:       bool,
	where_mode:        bool,
	explain:           bool,
	in_place:          bool,
	check:             bool,
	reflow:            bool,
	diff_preview:      bool,
	follow:            bool,
	each:              bool,
	no_filename:       bool,
	no_ignore:         bool,
	walked:            bool,
	walked_dir:        bool,
	has_from:          bool,
	has_to:            bool,
	skip_bad:          bool,
	infer:             bool,
	grow_header:       bool,
	dsv_in_set:        bool,
	dsv_out_set:       bool,
	schema_flag_set:   bool,
	format_assert:     bool,
	ranges:            bool,
	invalid:           bool,
	comments:          bool,
	diff_patch:        bool,
	diff_merge_patch:  bool,
	diff_json:         bool,
	diff_facts:        bool,
	diff_shape:        bool,
	show_help:         bool,
	show_version:      bool,
	show_build_config:    bool,
	any_flag_seen:        bool,
	non_config_flag_seen: bool,
	serve_flag_seen:      bool,
	non_serve_flag_seen:  bool,
	no_config:            bool,
	no_baseline:          bool,
	config_affected:      bool,
	stderr_is_tty:        bool,
	serve_allow_files:    bool,
	serve_socket:         string,
	serve_max_cache:      int,
	serve_max_request_bytes: u64,
	serve_idle_timeout_ms:   u64,
	serve_conn_timeout_ms:   u64,
	serve_max_conns:      int,
	cli_set:              bit_set[Cli_Flag; u64],
	config_file:          string,
	baseline_root:        string,
	project_config:       ^Project_Config,
	indent:               i8,
	color_mode:        Color_Mode,
	from_spec:         engine.Spec,
	to_spec:           engine.Spec,
	from_framing:      engine.Framing,
	to_framing:        engine.Framing,
	to_name:           string,
	to_render:         Output_Render,
	dups:              tape.Duplicates,
	budget:            tape.Budget,
	threads:           int,
	max_errors:        int,
	count:             int,
	seed:              u64,
	seed_set:          bool,
	quarantine:        string,
	patch_file:        string,
	merge_patch_file:  string,
	plan_out:          string,
	plan_file:         string,
	schema_file:       string,
	schema_ref:        string,
	schema_package:    string,
	schema_package_set: bool,
	old_schema:        string,
	new_schema:        string,
	schema_draft:      Maybe(schema.Draft),
	report:               Report_Kind,
	report_set:           bool,
	baseline_file:        string,
	update_baseline_file: string,
	compat:               Compat,
	dsv_in:            tape.Dsv_Options,
	dsv_out:           tape.Dsv_Options,
	sheet_in:          tape.Sheet_Options,
	dsv_tolerate:      tape.Tolerances,
	xml_tolerate:      tape.Tolerances,
	xml_arrays:        tape.Xml_Arrays,
	xml_arrays_set:    bool,
	yaml_schema:       tape.Yaml_Dialect,
	yaml_schema_set:   bool,
	merge_keys:        bool,
	alias_limit_set:   bool,
	redact_paths:      [dynamic]string,
	diff_arrays:       engine.Diff_Arrays,
	diff_keys_raw:     [dynamic]string,
	diff_keys:         [dynamic]engine.Diff_Key_Rule,
	filter:            Maybe(string),
	check_filter:      Maybe(string),
	files:             [dynamic]string,
	filter_files:      []Walk_Filter_Hit,
	files_from:        string,
	globs:             [dynamic]Glob,
	unlisted:          ^map[string]os.Error,
	vars:              [dynamic]Var_Spec,
	with_sources:      [dynamic]With_Spec,
	positional:        [dynamic]Pos_Spec,
	lib_dirs:          [dynamic]string,
	allocator:         runtime.Allocator,
}

options_destroy :: proc(o: ^Options) {
	if o == nil || o.allocator.procedure == nil {
		return
	}
	for kr in o.diff_keys {
		delete(kr.at, o.allocator)
	}
	delete(o.diff_keys)
	delete(o.diff_keys_raw)
	delete(o.redact_paths)
	delete(o.files)
	delete(o.globs)
	delete(o.vars)
	delete(o.with_sources)
	delete(o.positional)
	delete(o.lib_dirs)
	o^ = {}
}

parse_format :: proc(raw: string) -> (spec: engine.Spec, framing: engine.Framing, ok: bool) {
	e, fr, found := engine.format_and_framing_by_name(raw)
	return e.spec, fr, found
}

parse_output_render :: proc(raw: string) -> (Output_Render, bool) {
	if strings.equal_fold(raw, "table") { return .Table, true }
	if strings.equal_fold(raw, "markdown") || strings.equal_fold(raw, "md") { return .Markdown, true }
	return .None, false
}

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

@(private)
validate_resolved_input_families :: proc(o: ^Options) -> string {
	if !o.walked && o.project_config == nil {
		return ""
	}
	if .Xml_Arrays in o.cli_set {
		if e := validate_input_family(o, "--xml-arrays", .Xml, "XML", "xml", allow_null = true); e != "" { return e }
	}
	to_is_yaml := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && te.family == .Yaml { to_is_yaml = true }
	}
	if .Yaml_Schema in o.cli_set && !to_is_yaml {
		if e := validate_input_family(o, "--yaml-schema", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
	}
	if .Merge_Keys in o.cli_set || .Alias_Limit in o.cli_set {
		if e := validate_input_family(o, "--merge-keys" if (.Merge_Keys in o.cli_set) else "--alias-limit", .Yaml, "YAML", "yaml", allow_null = false); e != "" { return e }
	}
	to_is_sheet := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && te.family == .Sheet { to_is_sheet = true }
	}
	if .All_Sheets in o.cli_set {
		if e := validate_input_family(o, "--all-sheets", .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
	}
	if .Sheet in o.cli_set && !to_is_sheet {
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
	to_is_sheet := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && te.family == .Sheet { to_is_sheet = true }
	}
	if o.sheet_in.all_sheets {
		if e := validate_input_family(o, "--all-sheets", .Sheet, "XLSX/ODS", "xlsx", allow_null = false); e != "" { return e }
	}
	if o.sheet_in.sheet != "" && !to_is_sheet {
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
	to_is_yaml := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && te.family == .Yaml { to_is_yaml = true }
	}
	if o.yaml_schema_set && !to_is_yaml {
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

write_version :: proc(w: io.Writer) -> bool {
	_, err := io.write_string(w, VERSION_LINE)
	return err == .None
}

write_help :: proc(w: io.Writer, cmd: Command, short := false, schema_verb := Schema_Verb.None) -> bool {
	if short {
		SHORT_HELP :: "stury - data processor [" + VERSION + "]\nUsage: stury [options] <jq filter> [file...]\nUse stury --help.\n"
		_, err := io.write_string(w, SHORT_HELP)
		return err == .None
	}
	err: io.Error
	switch cmd {
	case .Check:  _, err = io.write_string(w, HELP_CHECK)
	case .Fmt:    _, err = io.write_string(w, HELP_FMT)
	case .Edit:   _, err = io.write_string(w, HELP_EDIT)
	case .Diff:        _, err = io.write_string(w, HELP_DIFF)
	case .Completions: _, err = io.write_string(w, HELP_COMPLETIONS)
	case .Config:      _, err = io.write_string(w, HELP_CONFIG)
	case .Serve:       _, err = io.write_string(w, HELP_SERVE)
	case .Schema:
		switch schema_verb {
		case .None:   _, err = io.write_string(w, HELP_SCHEMA)
		case .Infer:  _, err = io.write_string(w, HELP_SCHEMA_INFER)
		case .Sample: _, err = io.write_string(w, HELP_SCHEMA_SAMPLE)
		case .Odin:   _, err = io.write_string(w, HELP_SCHEMA_ODIN)
		case .Check:  _, err = io.write_string(w, HELP_SCHEMA_CHECK)
		case .Diff:   _, err = io.write_string(w, HELP_SCHEMA_DIFF)
		}
	case .Run:
		_, err = io.write_string(w, HELP_MAIN)
	}
	return err == .None
}

@(private)
HELP_MAIN :: "stury - JSON, JSONC, JSON5, TOML, XML, CSV/TSV, CBOR, YAML, HTML, MessagePack, Arrow, Parquet, XLSX and ODS processor [version " + VERSION + "]\n" +
`Usage:  stury [options] <jq filter> [file...] | stury --sql [options] <sql> [file...] | stury --jsonpath [options] <jsonpath> [file...]
        stury check|fmt|edit|diff|schema|config|serve|completions [options] ...
Options: -n -R -s -c -r -j --raw-output0 -a -S -C -M -b --unbuffered --tab --indent N -e -f -L dir
         --arg k v --argjson k v --rawfile k f --slurpfile k f --with k=[fmt:]f
         --args --jsonargs --jsonpath/--path --sql --seq --stream --stream-errors --follow --each --no-filename
         -g/--glob pat --files-from f --no-ignore --config file --no-config
         --from/--in fmt --to/--out fmt --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --sheet name|idx --all-sheets
         --out-delimiter c --out-comment c --out-no-header --crlf --grow-header
         --schema file --explain --plan-out f --plan-file f --where --threads N
         --dups policy --skip-bad --quarantine f --max-depth N --max-memory N
         --max-steps N --max-nodes N --expansion-limit N --build-configuration -V -h --
Note: --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
      CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
`

@(private = "file")
HELP_CHECK :: `Usage: stury check [options] [file...]
       stury check --filter <expr> [--jsonpath|--sql] --schema <file> [options]
Options: --filter expr --jsonpath/--path --sql -f -n -s -R -L dir --arg k v --argjson k v
         --from/--in fmt --seq -g/--glob pat --files-from f --no-ignore --config file --no-config
         --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --sheet name|idx --all-sheets
         --schema file --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
         --max-errors N --report lines|basic|problem|json|sarif|github|gitlab|junit --redact /ptr
         --baseline file --update-baseline file --no-baseline --baseline-root dir --explain
         --dups policy --skip-bad --quarantine file --threads N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
Note: --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
      CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
`

@(private = "file")
HELP_FMT :: `Usage: stury fmt [options] [file...]
Options: --from/--in fmt --to/--out fmt --seq -g/--glob pat --files-from f --no-ignore --config file --no-config
         --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --sheet name|idx --all-sheets
         --out-delimiter c --out-comment c --out-no-header --crlf --grow-header
         --indent N|--tab|-c|-S|-a|-C|-M --facts -i|--in-place|--check|-d|--diff [--report lines|json|sarif|github|gitlab|junit]
         --baseline-root dir --explain --schema file --schema-ref dir --schema-draft d --format-assert --max-errors N
         --dups policy --skip-bad --quarantine file --threads N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
`

@(private = "file")
HELP_EDIT :: `Usage: stury edit [options] <jq filter> [file...]
       stury edit [options] --patch <file> | --merge-patch <file> [file...]
Options: --from/--in fmt --to/--out fmt --patch f --merge-patch f --seq -R -s -e -f -L dir
         -g/--glob pat --files-from f --no-ignore --config file --no-config
         --arg k v --argjson k v --rawfile k f --slurpfile k f
         --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N --unread-entities
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --indent N|--tab|-c|-S|-a --reflow -i|--in-place|--check|-d|--diff [--report lines|json|sarif|github|gitlab|junit]
         --baseline-root dir --dups policy --max-depth N --max-memory N --max-steps N --max-nodes N --expansion-limit N
`

@(private = "file")
HELP_DIFF :: `Usage: stury diff [options] <old> <new>
       stury diff --schema [--compat backward|forward|full] <old> <new> | --old-schema f --new-schema f
Options: --patch --merge-patch --json --facts --set|--position --key [path=]member --shape --ranges
         --schema --old-schema f --new-schema f --compat backward|forward|full --report lines|json|sarif|github|gitlab|junit
         --schema-ref dir --schema-draft d --format-assert --xml-arrays schema
         --from/--in fmt --seq --config file --no-config --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N
         --sheet name|idx --all-sheets
         --dups policy --max-depth N --max-memory N --max-nodes N --expansion-limit N
Note: --schema/--old-schema/--new-schema accept JSON Schema, SQL DDL (.sql/.ddl), XSD (.xsd), and DTD (.dtd).
`

@(private = "file")
HELP_SCHEMA :: `Usage: stury schema <infer|sample|odin|gen|check|diff> [options] ...
Subcommands:
  infer   Infer a JSON Schema from input documents
  sample  Generate valid (or --invalid) sample documents from a schema
  odin    Generate Odin struct types from a schema (alias: gen)
  check   Validate input documents against a schema
  diff    Compare two schemas for compatibility
Use stury schema <subcommand> --help for subcommand options.
`

@(private = "file")
HELP_SCHEMA_INFER :: `Usage: stury schema infer [options] [file...]
Options: --from/--in fmt --to/--out fmt --ranges --indent N|--tab|-c
         -g/--glob pat --files-from f --no-ignore --config file --no-config
         --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes --sheet name|idx --all-sheets
         --dups policy --max-depth N --max-memory N --max-nodes N --expansion-limit N
Note: CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
`

@(private = "file")
HELP_SCHEMA_SAMPLE :: `Usage: stury schema sample [options] <schema>
Options: --seed N --count N --invalid --comments --config file --no-config
         --from/--in fmt --to/--out fmt --indent N|--tab|-c|-S|-a
         --yaml-schema core|json|failsafe|1.1 --out-delimiter c --out-comment c --out-no-header --crlf
         --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
`

@(private = "file")
HELP_SCHEMA_ODIN :: `Usage: stury schema odin|gen [options] <schema>
Options: --package name --from/--in fmt --config file --no-config
         --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
`

@(private = "file")
HELP_SCHEMA_CHECK :: `Usage: stury schema check [options] [file...]
       stury schema check --filter <expr> [--jsonpath|--sql] --schema <file> [options]
Options: --filter expr --jsonpath/--path --sql -f -n -s -R -L dir --arg k v --argjson k v
         --from/--in fmt --seq -g/--glob pat --files-from f --no-ignore --config file --no-config
         --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --sheet name|idx --all-sheets
         --schema file --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
         --max-errors N --report lines|basic|problem|json|sarif|github|gitlab|junit --redact /ptr
         --baseline file --update-baseline file --no-baseline --baseline-root dir --explain
         --dups policy --skip-bad --quarantine file --threads N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
Note: --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
      CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
`

@(private = "file")
HELP_SCHEMA_DIFF :: `Usage: stury schema diff [options] <old> <new>
       stury schema diff [options] --old-schema f --new-schema f
Options: --compat backward|forward|full --report lines|json|sarif|github|gitlab|junit --json --shape --ranges --schema
         --old-schema f --new-schema f --schema-ref dir --schema-draft d --format-assert
         --from/--in fmt --config file --no-config --yaml-schema core|json|failsafe|1.1 --merge-keys --alias-limit N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
Note: Accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd).
`

@(private = "file")
HELP_COMPLETIONS :: `Usage: stury completions <bash|zsh|fish>
Generate shell completion scripts to stdout.
Examples:
  stury completions bash > ~/.local/share/bash-completion/completions/stury
  stury completions zsh  > "${fpath[1]}/_stury"
  stury completions fish > ~/.config/fish/completions/stury.fish
`

@(private = "file")
HELP_CONFIG :: `Usage: stury config [--check|--json] [options]
Print or validate the active project configuration (stury.toml / .stury.toml).
Options: --check --json --config file --no-config -h/--help
`

@(private = "file")
HELP_SERVE :: `Usage: stury serve --socket <path> [options]
Run a persistent line-delimited JSON (NDJSON) server over a local Unix domain socket.
Options: --socket path --max-cache N --max-request-bytes N
         --idle-timeout MS --conn-timeout MS --max-conns N --allow-files
         --dups policy --max-steps N --max-memory N
         --max-depth N --max-nodes N --expansion-limit N
         --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
         -L/--library-path dir --config file --no-config -h/--help
Note: Binds owner-only (0600) and denies file paths, jq imports, and external $ref loads
      unless --allow-files is passed.
`
