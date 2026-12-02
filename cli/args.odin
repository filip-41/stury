package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

VERSION_DEFINE :: #config(STURY_VERSION, "0.3.0")
VERSION :: VERSION_DEFINE[1:len(VERSION_DEFINE) - 1] when len(VERSION_DEFINE) >= 2 && (VERSION_DEFINE[0] == '"' || VERSION_DEFINE[0] == '\'') && VERSION_DEFINE[len(VERSION_DEFINE) - 1] == VERSION_DEFINE[0] else VERSION_DEFINE
BUILD_CONFIG :: "odin " + ODIN_VERSION + " -target:" + ODIN_OS_STRING + "_" + ODIN_ARCH_STRING + " " + OPT_MODE

@(private = "file")
OPT_MODE :: "-o:speed" when ODIN_OPTIMIZATION_MODE == .Speed else "-o:aggressive" when ODIN_OPTIMIZATION_MODE == .Aggressive else "-o:size" when ODIN_OPTIMIZATION_MODE == .Size else "-o:minimal" when ODIN_OPTIMIZATION_MODE == .Minimal else "-o:none"

Command :: enum u8 { Run, Check, Fmt, Edit, Schema, Diff }
Schema_Verb :: enum u8 { None, Infer, Sample, Odin, Check, Diff }
Compat :: enum u8 { None, Backward, Forward, Full }
Report_Kind :: enum u8 { Lines, Basic, Problem }
Color_Mode :: enum u8 { Auto, Always, Never }
Output_Render :: enum u8 { None, Table, Markdown }
Var_Kind :: enum u8 { Arg, Arg_Json, Raw_File, Slurp_File }
Rest_Mode :: enum u8 { Files, Args, Json_Args }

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

Options :: struct {
	command:           Command,
	schema_verb:       Schema_Verb,
	jsonpath:          bool,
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
	each:              bool,
	no_filename:       bool,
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
	diff_json:         bool,
	diff_facts:        bool,
	diff_shape:        bool,
	show_help:         bool,
	show_version:      bool,
	show_build_config: bool,
	indent:            i8,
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
	plan_out:          string,
	plan_file:         string,
	schema_file:       string,
	schema_ref:        string,
	schema_package:    string,
	schema_package_set: bool,
	old_schema:        string,
	new_schema:        string,
	schema_draft:      Maybe(schema.Draft),
	report:            Report_Kind,
	compat:            Compat,
	dsv_in:            tape.Dsv_Options,
	dsv_out:           tape.Dsv_Options,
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
	files:             [dynamic]string,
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
	if len(o.files) == 0 {
		return fmt.aprintf("%s applies to %s input; pass --from %s for stdin", flag, label, from_hint, allocator = a)
	}
	for p in o.files {
		sp, _ := detect_file_spec(o, p)
		if fe, ok := engine.entry_of_spec(sp); ok && fe.family != fam {
			return fmt.aprintf("%s applies to %s input, not %s (%s)", flag, label, p, fe.name, allocator = a)
		}
	}
	return ""
}

@(private)
validate_options :: proc(o: ^Options) -> string {
	a := o.allocator
	if o.jsonpath && o.command != .Run {
		return strings.clone("--jsonpath can only be used with query execution", a)
	}
	if len(o.with_sources) > 0 {
		if o.command != .Run { return strings.clone("--with can only be used with query execution", a) }
		if o.jsonpath { return strings.clone("--with cannot be combined with --jsonpath", a) }
		if o.stream || o.stream_errors { return strings.clone("--with cannot be combined with --stream", a) }
		for ws in o.with_sources {
			if has_var_spec(o.vars[:], ws.name) {
				return fmt.aprintf("--with variable %q conflicts with --arg/--argjson/--rawfile/--slurpfile", ws.name, allocator = a)
			}
		}
	}
	if (o.plan_out != "" || o.plan_file != "") && o.command != .Run {
		return strings.clone("--plan-out/--plan-file can only be used with query execution", a)
	}
	if len(o.redact_paths) > 0 && !(o.command == .Check || (o.command == .Schema && o.schema_verb == .Check)) {
		return strings.clone("--redact only applies to check (--report problem or --quarantine)", a)
	}
	if o.in_place && o.command != .Fmt && o.command != .Edit {
		return strings.clone("--in-place only applies to fmt and edit", a)
	}
	if o.check && o.command != .Fmt && o.command != .Edit {
		return strings.clone("--check only applies to fmt and edit", a)
	}
	if o.reflow && o.command != .Edit {
		return strings.clone("--reflow only applies to edit", a)
	}
	if o.diff_preview && o.command != .Edit {
		return strings.clone("--diff only applies to edit", a)
	}
	if o.diff_patch && o.command != .Diff {
		return strings.clone("--patch only applies to diff", a)
	}
	if o.diff_arrays != .Sequence && o.command != .Diff {
		return strings.clone("--set only applies to diff" if o.diff_arrays == .Set else "--position only applies to diff", a)
	}
	if len(o.diff_keys_raw) > 0 && o.command != .Diff {
		return strings.clone("--key only applies to diff", a)
	}
	if o.diff_shape && !(o.command == .Diff || (o.command == .Schema && o.schema_verb == .Diff)) {
		return strings.clone("--shape only applies to diff", a)
	}
	if o.compat != .None && !(o.command == .Diff || (o.command == .Schema && o.schema_verb == .Diff)) {
		return strings.clone("--compat only applies to diff and schema diff", a)
	}
	if o.ranges && !(o.command == .Diff || (o.command == .Schema && (o.schema_verb == .Infer || o.schema_verb == .Diff))) {
		return strings.clone("--ranges only applies to schema infer and diff", a)
	}
	if o.count > 0 && !(o.command == .Schema && o.schema_verb == .Sample) {
		return strings.clone("--count only applies to schema sample", a)
	}
	if o.seed_set && !(o.command == .Schema && o.schema_verb == .Sample) {
		return strings.clone("--seed only applies to schema sample", a)
	}
	if o.invalid && !(o.command == .Schema && o.schema_verb == .Sample) {
		return strings.clone("--invalid only applies to schema sample", a)
	}
	if o.schema_package_set && !(o.command == .Schema && o.schema_verb == .Odin) {
		return strings.clone("--package only applies to schema odin", a)
	}
	if (o.command == .Edit || o.command == .Fmt) && o.in_place && o.check {
		return strings.clone("--in-place rewrites each file; --check only reads it", a)
	}
	if o.in_place && len(o.files) == 0 {
		return strings.clone("--in-place requires at least one file", a)
	}
	for p in o.files {
		if o.in_place && p == "-" {
			return strings.clone("--in-place cannot rewrite stdin (-)", a)
		}
	}
	if o.command == .Edit && o.filter == nil && !o.from_file {
		return strings.clone("edit needs a filter", a)
	}
	if o.no_filename && !o.each {
		return strings.clone("--no-filename has no use without --each", a)
	}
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
	if o.xml_arrays_set {
		#partial switch o.command {
		case .Diff, .Edit, .Schema:
			return strings.clone("--xml-arrays cannot be used with diff, edit, or schema", a)
		}
		if o.xml_arrays == .Schema && o.schema_file == "" {
			return strings.clone("--xml-arrays=schema requires --schema <file>", a)
		}
		if e := validate_input_family(o, "--xml-arrays", .Xml, "XML", "xml", allow_null = true); e != "" {
			return e
		}
	}
	to_is_yaml := false
	if o.has_to && o.to_render == .None {
		if te, tok := engine.entry_of_spec(o.to_spec); tok && te.family == .Yaml {
			to_is_yaml = true
		}
	}
	if o.yaml_schema_set && !to_is_yaml {
		if e := validate_input_family(o, "--yaml-schema", .Yaml, "YAML", "yaml", allow_null = false); e != "" {
			return e
		}
	}
	if o.merge_keys || o.alias_limit_set {
		yflag := "--merge-keys" if o.merge_keys else "--alias-limit"
		if e := validate_input_family(o, yflag, .Yaml, "YAML", "yaml", allow_null = false); e != "" {
			return e
		}
		if o.has_from && o.merge_keys && o.from_spec == engine.spec_of_id(.Yaml) {
			o.from_spec = engine.spec_of_id(.Yaml_Merge)
		}
	}
	if o.comments {
		if o.command != .Schema || o.schema_verb != .Sample {
			return strings.clone("--comments only applies to schema sample", a)
		}
		if o.to_render != .None {
			return fmt.aprintf("--comments writes a description as a comment, and %s holds no comment", o.to_name, allocator = a)
		}
		if te, tok := engine.entry_of_spec(o.to_spec); tok {
			holds_comment := (.Comment in te.format.facts) if !te.tabular else (o.dsv_out.comment != 0)
			if !holds_comment {
				return fmt.aprintf("--comments writes a description as a comment, and %s holds no comment", o.to_name, allocator = a)
			}
		}
	}
	if o.quarantine != "" && o.stream_errors {
		return strings.clone("--stream-errors tells a bad record as an event, so --quarantine cannot go with it", a)
	}
	if o.skip_bad && o.stream_errors {
		return strings.clone("--stream-errors tells a bad record as an event, so --skip-bad cannot go with it", a)
	}
	if o.command == .Edit {
		if o.has_to {
			return strings.clone("edit rewrites each file in its own format, so --to cannot be used", a)
		}
		if o.raw || o.join || o.raw0 || o.color_mode == .Always || o.null_input || o.stream || o.stream_errors {
			return strings.clone("invalid option combination with edit", a)
		}
	}
	if o.has_to {
		if o.to_render != .None {
			if o.raw0 { return fmt.aprintf("--raw-output0 cannot be combined with --to %s", o.to_name, allocator = a) }
		} else if te, tok := engine.entry_of_spec(o.to_spec); tok {
			if o.raw0 && te.family != .Json {
				return fmt.aprintf("--raw-output0 cannot be combined with --to %s", o.to_name, allocator = a)
			}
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
	buf: [128]u8
	_, err := io.write_string(w, fmt.bprintf(buf[:], "stury-%s\n", VERSION))
	return err == .None
}

write_help :: proc(w: io.Writer, cmd: Command, short := false, schema_verb := Schema_Verb.None) -> bool {
	if short {
		SHORT_HELP :: "stury - data processor [%s]\nUsage: stury [options] <jq filter> [file...]\nUse stury --help.\n"
		return fmt.wprintf(w, SHORT_HELP, VERSION) == len(SHORT_HELP) - 2 + len(VERSION)
	}
	err: io.Error
	switch cmd {
	case .Check:  _, err = io.write_string(w, HELP_CHECK)
	case .Fmt:    _, err = io.write_string(w, HELP_FMT)
	case .Edit:   _, err = io.write_string(w, HELP_EDIT)
	case .Diff:   _, err = io.write_string(w, HELP_DIFF)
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
		return fmt.wprintf(w, HELP_MAIN, VERSION) == len(HELP_MAIN) - 2 + len(VERSION)
	}
	return err == .None
}

@(private = "file")
HELP_MAIN :: `stury - JSON, JSONC, JSON5, TOML, XML, CSV/TSV, CBOR, YAML, HTML and MessagePack processor [version %s]
Usage:  stury [options] <jq filter> [file...] | stury --jsonpath [options] <jsonpath> [file...]
        stury check|fmt|edit|diff|schema [options] ...
Options: -n -R -s -c -r -j --raw-output0 -a -S -C -M -b --unbuffered --tab --indent N -e -f -L dir
         --arg k v --argjson k v --rawfile k f --slurpfile k f --with k=[fmt:]f
         --args --jsonargs --jsonpath/--path --seq --stream --stream-errors --each --no-filename
         --from/--in fmt --to/--out fmt --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --out-delimiter c --out-comment c --out-no-header --crlf --grow-header
         --schema file --explain --plan-out f --plan-file f --where --threads N
         --dups policy --skip-bad --quarantine f --max-depth N --max-memory N
         --max-steps N --max-nodes N --expansion-limit N --build-configuration -V -h --
`

@(private = "file")
HELP_CHECK :: `Usage: stury check [options] [file...]
Options: --from/--in fmt --seq --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --schema file --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
         --max-errors N --report lines|basic|problem --redact /ptr
         --dups policy --skip-bad --quarantine file --threads N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
`

@(private = "file")
HELP_FMT :: `Usage: stury fmt [options] [file...]
Options: --from/--in fmt --to/--out fmt --seq --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --out-delimiter c --out-comment c --out-no-header --crlf --grow-header
         --indent N|--tab|-c|-S|-a|-C|-M -i|--in-place|--check
         --schema file --schema-ref dir --schema-draft d --format-assert
         --dups policy --skip-bad --quarantine file --threads N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
`

@(private = "file")
HELP_EDIT :: `Usage: stury edit [options] <jq filter> [file...]
Options: --from/--in fmt --seq -R -s -f -L dir
         --arg k v --argjson k v --rawfile k f --slurpfile k f
         --yaml-schema core|json|failsafe --merge-keys --alias-limit N --unread-entities
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --indent N|--tab|-c|-S|-a --reflow -i|--in-place|--check|--diff
         --dups policy --max-depth N --max-memory N --max-steps N --max-nodes N --expansion-limit N
`

@(private = "file")
HELP_DIFF :: `Usage: stury diff [options] <old> <new>
       stury diff --schema [--compat backward|forward|full] <old> <new> | --old-schema f --new-schema f
Options: --patch --json --facts --set|--position --key [path=]member --shape --ranges
         --schema --old-schema f --new-schema f --compat backward|forward|full
         --schema-ref dir --schema-draft d --format-assert
         --from/--in fmt --seq --yaml-schema core|json|failsafe --merge-keys --alias-limit N
         --dups policy --max-depth N --max-memory N --max-nodes N --expansion-limit N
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
         --yaml-schema core|json|failsafe --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --dups policy --max-depth N --max-memory N --max-nodes N --expansion-limit N
`

@(private = "file")
HELP_SCHEMA_SAMPLE :: `Usage: stury schema sample [options] <schema>
Options: --seed N --count N --invalid --comments
         --from/--in fmt --to/--out fmt --indent N|--tab|-c|-S|-a
         --yaml-schema core|json|failsafe --out-delimiter c --out-comment c --out-no-header --crlf
         --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
`

@(private = "file")
HELP_SCHEMA_ODIN :: `Usage: stury schema odin|gen [options] <schema>
Options: --package name --from/--in fmt
         --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
`

@(private = "file")
HELP_SCHEMA_CHECK :: `Usage: stury schema check [options] [file...]
Options: --from/--in fmt --seq --xml-arrays auto|always|schema --unread-entities
         --yaml-schema core|json|failsafe --merge-keys --alias-limit N
         --delimiter c --comment c --no-header --infer --ragged --lazy-quotes
         --schema file --schema-ref dir --schema-draft 4|6|7|2019-09|2020-12 --format-assert
         --max-errors N --report lines|basic|problem --redact /ptr
         --dups policy --skip-bad --quarantine file --threads N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
`

@(private = "file")
HELP_SCHEMA_DIFF :: `Usage: stury schema diff [options] <old> <new>
       stury schema diff [options] --old-schema f --new-schema f
Options: --compat backward|forward|full --json --shape --ranges --schema
         --old-schema f --new-schema f --schema-ref dir --schema-draft d --format-assert
         --from/--in fmt --yaml-schema core|json|failsafe --merge-keys --alias-limit N
         --max-depth N --max-memory N --max-nodes N --expansion-limit N
`
