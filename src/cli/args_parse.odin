package cli

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"
import "stury:stury"

@(private = "file")
SCHEMA_FORMAT_LIST :: "date-time, date, time, duration, email, idn-email, hostname, idn-hostname, ipv4, ipv6, uri, uri-reference, iri, iri-reference, uri-template, uuid, json-pointer, relative-json-pointer, regex"

@(private = "file", optimization_mode = "favor_size")
parse_no_format_list :: proc(raw: string, out: ^schema.String_Formats, a: runtime.Allocator) -> string {
	s := strings.trim_space(raw)
	if s == "" {
		return fmt.aprintf("--no-format takes a comma-separated list of format names (valid: %s)", SCHEMA_FORMAT_LIST, allocator = a)
	}
	rest := s
	for {
		comma := strings.index_byte(rest, ',')
		part := strings.trim_space(rest if comma < 0 else rest[:comma])
		if part == "" {
			return fmt.aprintf("empty format name in --no-format %q (valid: %s)", raw, SCHEMA_FORMAT_LIST, allocator = a)
		}
		fm := schema.format_of(part)
		if fm == .None {
			return invalid_choice_err("unknown --no-format", part, SCHEMA_FORMAT_LIST, schema.format_names(), a)
		}
		out^ += {fm}
		if comma < 0 { break }
		rest = rest[comma + 1:]
	}
	return ""
}

@(private, optimization_mode = "favor_size")
choice_idx :: proc(val: string, choices: []string) -> (int, bool) {
	for c, i in choices {
		if val == c { return i, true }
	}
	return -1, false
}

@(private, optimization_mode = "favor_size")
parse_char_arg :: proc(s: string) -> (u8, bool) {
	switch s {
	case `\t`: return '\t', true
	case `\r`: return '\r', true
	case `\n`: return '\n', true
	}
	if len(s) == 1 && s[0] < 0x80 && s[0] != 0 { return s[0], true }
	return 0, false
}

@(private = "file", optimization_mode = "favor_size")
is_option :: proc "contextless" (a: string) -> bool {
	return len(a) >= 2 && a[0] == '-' && (a[1] == '-' || ('a' <= a[1] && a[1] <= 'z') || ('A' <= a[1] && a[1] <= 'Z'))
}

@(private = "file", optimization_mode = "favor_size")
opt_arity :: proc(flag: string, cmd := Command.Run, schema_verb := Schema_Verb.None) -> int {
	if flag == "--patch" || flag == "--merge-patch" {
		return 0 if (cmd == .Diff || (cmd == .Schema && schema_verb == .Diff)) else 1
	}
	if len(flag) == 2 && flag[0] == '-' {
		sh := flag[1:]
		for cf in COMP_FLAGS {
			if cf.short == sh {
				return 2 if (cf.val == .Pair_Any || cf.val == .Pair_File) else (0 if cf.val == .None else 1)
			}
		}
		return 0
	}
	if strings.has_prefix(flag, "--") {
		name := flag[2:]
		for cf in COMP_FLAGS {
			if cf.long == name {
				return 2 if (cf.val == .Pair_Any || cf.val == .Pair_File) else (0 if cf.val == .None else 1)
			}
		}
	}
	return 0
}

@(private = "file", optimization_mode = "favor_size")
is_known_bool_long_flag :: proc(name: string) -> bool {
	for cf in COMP_FLAGS {
		if cf.val == .None && cf.long == name {
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
split_long_eq :: proc(a: string, cmd := Command.Run, schema_verb := Schema_Verb.None) -> (flag, val: string, has_eq: bool) {
	if strings.has_prefix(a, "--") {
		if eq := strings.index_byte(a, '='); eq > 2 && opt_arity(a[:eq], cmd, schema_verb) == 1 {
			return a[:eq], a[eq + 1:], true
		}
	}
	return a, "", false
}

@(private, optimization_mode = "favor_size")
comp_scope_of :: proc "contextless" (cmd: Command, sv: Schema_Verb) -> Comp_Scope {
	switch cmd {
	case .Run:         return .Root
	case .Check:       return .Check
	case .Fmt:         return .Fmt
	case .Edit:        return .Edit
	case .Diff:        return .Diff
	case .Inspect:     return .Inspect
	case .Config:      return .Config
	case .Serve:       return .Serve
	case .Completions: return .Root
	case .Schema:
		switch sv {
		case .None, .Infer: return .Infer
		case .Sample:       return .Sample
		case .Odin:         return .Odin
		case .Check:        return .Check
		case .Diff:         return .Schema_Diff
		}
	}
	return .Root
}

@(private = "file", optimization_mode = "favor_size")
suggest_flag_from_list :: proc(name: string, cands: []string) -> string {
	if len(name) == 0 || len(cands) == 0 { return "" }
	// 1. Prefer `<name>-output` (e.g. `--raw` -> `--raw-output`, `--compact` -> `--compact-output`).
	if len(name) >= 3 {
		for c in cands {
			if len(c) == len(name) + 7 && strings.equal_fold(c[:len(name)], name) && strings.equal_fold(c[len(name):], "-output") {
				return c
			}
		}
		// 2. Prefer hyphen-boundary prefix `<name>-...` (e.g. `--sort` -> `--sort-keys`, `--null` -> `--null-input`).
		best := ""
		for c in cands {
			if len(c) > len(name) && c[len(name)] == '-' && strings.equal_fold(c[:len(name)], name) {
				if best == "" || len(c) < len(best) || (len(c) == len(best) && c < best) {
					best = c
				}
			}
		}
		if best != "" { return best }
	}
	// 3. Prefer hyphen-boundary suffix `...-<name>` for longer words (e.g. `--steps` -> `--max-steps`, `--depth` -> `--max-depth`).
	if len(name) >= 4 {
		best := ""
		for c in cands {
			if len(c) > len(name) && c[len(c) - len(name) - 1] == '-' && strings.equal_fold(c[len(c) - len(name):], name) {
				if best == "" || len(c) < len(best) || (len(c) == len(best) && c < best) {
					best = c
				}
			}
		}
		if best != "" { return best }
	}
	// 4. Edit-distance match (e.g. `--form` -> `--from`).
	if cand := engine.did_you_mean(name, cands); cand != "" {
		return cand
	}
	// 5. Fallback: prefix match for >=4 chars (e.g. `--decomp` -> `--decompress`).
	if len(name) >= 4 {
		best := ""
		for c in cands {
			if len(c) >= len(name) && strings.equal_fold(c[:len(name)], name) {
				if best == "" || len(c) < len(best) || (len(c) == len(best) && c < best) {
					best = c
				}
			}
		}
		if best != "" { return best }
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
suggest_long_flag :: proc(name: string, cmd: Command, sv: Schema_Verb) -> string {
	// Tombstone: `--permissive` was removed; `--null-missing-columns` (with
	// `--sql`) replaces it, not a fuzzy near-match.
	if strings.equal_fold(name, "permissive") { return "null-missing-columns" }
	scope := comp_scope_of(cmd, sv)
	scoped_buf: [len(COMP_FLAGS)]string = ---
	scoped_n := 0
	all_buf: [len(COMP_FLAGS)]string = ---
	all_n := 0
	for f in COMP_FLAGS {
		if f.long == "" { continue }
		if f.hidden { continue }
		if (f.long == "explain" || f.long == "explain-analyze") && scope != .Root { continue }
		if f.long == "explain-config" && scope != .Check && scope != .Fmt { continue }
		// Tombstoned spellings (--patch/--merge-patch/--json) must not be suggested in diff contexts.
		if (scope == .Diff || scope == .Schema_Diff) && (f.long == "patch" || f.long == "merge-patch" || f.long == "json") { continue }
		all_buf[all_n] = f.long
		all_n += 1
		if scope in f.scopes {
			scoped_buf[scoped_n] = f.long
			scoped_n += 1
		}
	}
	if cand := suggest_flag_from_list(name, scoped_buf[:scoped_n]); cand != "" {
		return cand
	}
	if scope == .Diff {
		patch_cands := [1]string{"patch"}
		if engine.did_you_mean(name, patch_cands[:]) == "patch" { return "emit-patch" }
		merge_patch_cands := [1]string{"merge-patch"}
		if engine.did_you_mean(name, merge_patch_cands[:]) == "merge-patch" { return "emit-merge-patch" }
	}
	return suggest_flag_from_list(name, all_buf[:all_n])
}

@(private = "file", optimization_mode = "favor_size")
usage_help_hint :: proc "contextless" (cmd: Command, sv: Schema_Verb) -> string {
	switch cmd {
	case .Run:         return "Use 'stury --help' for usage."
	case .Check:       return "Use 'stury check --help' for usage."
	case .Fmt:         return "Use 'stury fmt --help' for usage."
	case .Edit:        return "Use 'stury edit --help' for usage."
	case .Diff:        return "Use 'stury diff --help' for usage."
	case .Inspect:     return "Use 'stury inspect --help' for usage."
	case .Config:      return "Use 'stury config --help' for usage."
	case .Serve:       return "Use 'stury serve --help' for usage."
	case .Completions: return "Use 'stury completions --help' for usage."
	case .Schema:
		switch sv {
		case .None:   return "Use 'stury schema --help' for usage."
		case .Infer:  return "Use 'stury schema infer --help' for usage."
		case .Sample: return "Use 'stury schema sample --help' for usage."
		case .Odin:   return "Use 'stury schema odin --help' for usage."
		case .Check:  return "Use 'stury schema check --help' for usage."
		case .Diff:   return "Use 'stury schema diff --help' for usage."
		}
	}
	return "Use 'stury --help' for usage."
}

@(private, optimization_mode = "favor_size")
suggest_format :: proc "contextless" (val: string, include_renderers: bool) -> string {
	cands: [128]string = ---
	n := collect_format_names(cands[:], include_renderers)
	return engine.did_you_mean(val, cands[:n])
}

@(private, rodata)
SUBCMD_NAMES := [?]string{"check", "validate", "fmt", "edit", "diff", "inspect", "schema", "config", "serve", "completions", "help"}

@(private = "file", rodata)
HELP_TOPIC_NAMES := [?]string{"check", "validate", "fmt", "edit", "diff", "inspect", "schema", "config", "serve", "completions", "help", "sql", "jsonpath", "xpath", "css", "json", "jsonc", "json5", "csv", "yaml", "xml", "html", "toml", "dotenv", "ini", "hcl", "cbor", "msgpack", "columnar", "sheet", "parquet", "arrow", "xlsx", "ods"}

@(private = "file", rodata)
SCHEMA_VERB_NAMES := [?]string{"infer", "sample", "odin", "check", "diff"}

@(private = "file", rodata)
CONFIG_ACTION_NAMES := [?]string{"schema", "init"}

@(private = "file", optimization_mode = "favor_size")
parse_help_args :: proc(o: ^Options, args: []string, help_idx: int) -> string {
	a := o.allocator
	topics: [2]string
	n_topics := 0
	for i := 0; i < len(args); i += 1 {
		if i == help_idx { continue }
		arg := args[i]
		if arg == "-h" || arg == "--help" { continue }
		if is_option(arg) {
			return fmt.aprintf("help does not accept option %s", arg, allocator = a)
		}
		if n_topics >= 2 {
			return strings.clone("help takes at most one subcommand (or 'schema <subcommand>')", a)
		}
		topics[n_topics] = arg
		n_topics += 1
	}
	o.show_help = true
	if n_topics == 0 {
		o.command = .Run
		return ""
	}
	switch topics[0] {
	case "check", "validate": o.command = .Check
	case "fmt":               o.command = .Fmt
	case "edit":              o.command = .Edit
	case "diff":              o.command = .Diff
	case "inspect":           o.command = .Inspect
	case "schema":            o.command = .Schema
	case "config":            o.command = .Config
	case "serve":             o.command = .Serve
	case "completions":       o.command = .Completions
	case "help":              o.command = .Run
	case "sql":               o.command = .Run; o.help_topic = .Sql
	case "jsonpath":          o.command = .Run; o.help_topic = .Jsonpath
	case "xpath":             o.command = .Run; o.help_topic = .Xpath
	case "css":               o.command = .Run; o.help_topic = .Css
	case "json":              o.command = .Run; o.help_topic = .Json
	case "csv":               o.command = .Run; o.help_topic = .Csv
	case "yaml":              o.command = .Run; o.help_topic = .Yaml
	case "xml":               o.command = .Run; o.help_topic = .Xml
	case "html":              o.command = .Run; o.help_topic = .Html
	case "toml":              o.command = .Run; o.help_topic = .Toml
	case "dotenv", "env":     o.command = .Run; o.help_topic = .Dotenv
	case "ini", "cfg":        o.command = .Run; o.help_topic = .Ini
	case "hcl", "tf", "tfvars", "hcl2": o.command = .Run; o.help_topic = .Hcl
	case "cbor":              o.command = .Run; o.help_topic = .Cbor
	case "msgpack", "mpk":    o.command = .Run; o.help_topic = .Msgpack
	case "columnar":          o.command = .Run; o.help_topic = .Columnar
	case "parquet", "arrow":  o.command = .Run; o.help_topic = .Columnar
	case "sheet", "xlsx", "xlsm", "ods": o.command = .Run; o.help_topic = .Sheet
	case "tsv":               o.command = .Run; o.help_topic = .Csv
	case "yml":               o.command = .Run; o.help_topic = .Yaml
	case "ndjson", "jsonl", "jsonc", "json5": o.command = .Run; o.help_topic = .Json
	case "htm":               o.command = .Run; o.help_topic = .Html
	case:
		if cand := engine.did_you_mean(topics[0], HELP_TOPIC_NAMES[:]); cand != "" {
			return fmt.aprintf("unknown help topic %q; did you mean %q? (topics: sql, jsonpath, xpath, css, json, csv, yaml, xml, html, toml, columnar, sheet, plus subcommands)", topics[0], cand, allocator = a)
		}
		return fmt.aprintf("unknown help topic %q (topics: sql, jsonpath, xpath, css, json, csv, yaml, xml, html, toml, columnar, sheet, plus subcommands)", topics[0], allocator = a)
	}
	if n_topics == 2 {
		if o.command != .Schema {
			return fmt.aprintf("help %s does not take a second topic %q", topics[0], topics[1], allocator = a)
		}
		if idx, ok := choice_idx(topics[1], SCHEMA_VERB_NAMES[:]); ok {
			o.schema_verb = Schema_Verb(idx + 1)
		} else if cand := engine.did_you_mean(topics[1], SCHEMA_VERB_NAMES[:]); cand != "" {
			return fmt.aprintf("schema takes infer, sample, odin, check, or diff, not %s; did you mean %q?", topics[1], cand, allocator = a)
		} else {
			return fmt.aprintf("schema takes infer, sample, odin, check, or diff, not %s", topics[1], allocator = a)
		}
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
detect_subcommand :: proc(args: []string) -> (cmd: Command, idx: int, is_help: bool) {
	seen_from_file := false
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if a == "--" {
			return .Run, -1, false
		}
		if a == "--from-file" || a == "--repl" {
			seen_from_file = true
		}
		if is_option(a) {
			if a[1] != '-' {
				for k := 1; k < len(a); k += 1 {
					if a[k] == 'L' || a[k] == 'g' || a[k] == 'o' {
						if k + 1 == len(a) { i += 1 }
						break
					}
					if a[k] == 'f' { seen_from_file = true }
				}
				continue
			}
			f, _, has_eq := split_long_eq(a)
			if !has_eq { i += opt_arity(f) }
			continue
		}
		if seen_from_file {
			return .Run, -1, false
		}
		switch a {
		case "check", "validate": return .Check, i, false
		case "fmt":               return .Fmt, i, false
		case "edit":              return .Edit, i, false
		case "schema":            return .Schema, i, false
		case "diff":              return .Diff, i, false
		case "inspect":           return .Inspect, i, false
		case "completions":       return .Completions, i, false
		case "config":            return .Config, i, false
		case "serve":             return .Serve, i, false
		case "help":              return .Run, i, true
		}
		return .Run, -1, false
	}
	return .Run, -1, false
}

// Parses and validates a CLI argument slice without executing any verb or probing the filesystem.
@(optimization_mode = "favor_size")
check_args :: proc(args: []string, allocator := context.allocator) -> bool {
	o, perr := parse_args(args, allocator, skip_fs = true)
	defer options_destroy(&o)
	if perr != "" {
		delete(perr, allocator)
		return false
	}
	return true
}

@(private, optimization_mode = "favor_size")
parse_args :: proc(args: []string, allocator := context.allocator, skip_fs := false) -> (o: Options, err: string) {
	o = {
		skip_fs       = skip_fs,
		indent        = 2,
		from_spec     = engine.spec_of_id(.Json),
		to_spec       = engine.spec_of_id(.Json),
		from_framing  = .Single,
		to_framing    = .Single,
		to_name       = "json",
		serve_max_cache         = 128,
		serve_max_request_bytes = 16 << 20,
		serve_idle_timeout_ms   = 0,
		serve_conn_timeout_ms    = 30000,
		serve_request_timeout_ms = 10000,
		serve_max_conns         = 16,
		files         = make([dynamic]string, allocator),
		globs         = make([dynamic]Glob, allocator),
		vars          = make([dynamic]Var_Spec, allocator),
		with_sources  = make([dynamic]With_Spec, allocator),
		positional    = make([dynamic]Pos_Spec, allocator),
		lib_dirs      = make([dynamic]string, allocator),
		diff_keys_raw     = make([dynamic]string, allocator),
		diff_keys         = make([dynamic]engine.Diff_Key_Rule, allocator),
		redact_paths      = make([dynamic]string, allocator),
		diff_ignore_paths = make([dynamic]string, allocator),
		xpath_ns      = make([dynamic]stury.Xpath_Ns_Binding, allocator),
		allocator     = allocator,
	}
	sub_cmd, sub_idx, is_help_cmd := detect_subcommand(args)
	if is_help_cmd {
		err = parse_help_args(&o, args, sub_idx)
		return o, err
	}
	o.command = sub_cmd
	rest_mode := Rest_Mode.Files
	args_done := false

	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if i == sub_idx {
			continue
		}
		if args_done || !is_option(a) {
			switch {
			case o.command == .Schema && o.schema_verb == .None && !args_done:
				if idx, ok := choice_idx(a, SCHEMA_VERB_NAMES[:]); ok {
					o.schema_verb = Schema_Verb(idx + 1)
				} else if cand := engine.did_you_mean(a, SCHEMA_VERB_NAMES[:]); cand != "" {
					return o, fmt.aprintf("schema takes infer, sample, odin, check, or diff, not %s; did you mean %q?", a, cand, allocator = allocator)
				} else {
					return o, fmt.aprintf("schema takes infer, sample, odin, check, or diff, not %s", a, allocator = allocator)
				}
			case o.command == .Config && o.config_action == .Show && len(o.files) == 0 && !args_done:
				if idx, ok := choice_idx(a, CONFIG_ACTION_NAMES[:]); ok {
					o.config_action = Config_Action(idx + 1)
				} else if cand := engine.did_you_mean(a, CONFIG_ACTION_NAMES[:]); cand != "" {
					return o, fmt.aprintf("config takes no positional arguments (or 'schema' / 'init'), not %s; did you mean %q?", a, cand, allocator = allocator)
				} else {
					return o, fmt.aprintf("config takes no positional arguments (or 'schema' / 'init'), not %s", a, allocator = allocator)
				}
			case ((o.command == .Run && !o.repl) || (o.command == .Edit && o.patch_file == "" && o.merge_patch_file == "")) && o.filter == nil:
				o.filter = a
			case rest_mode == .Args:
				append(&o.positional, Pos_Spec{raw = a})
			case rest_mode == .Json_Args:
				append(&o.positional, Pos_Spec{raw = a, is_json = true})
			case:
				append(&o.files, a)
			}
			continue
		}
		if a == "--" {
			args_done = true
			continue
		}
		if a[1] != '-' {
			if e := parse_short(&o, args, &i); e != "" {
				return o, e
			}
			continue
		}
		flag, val, has_eq := split_long_eq(a, o.command, o.schema_verb)
		arity := opt_arity(flag, o.command, o.schema_verb)
		if !has_eq && arity >= 1 {
			if flag == "--filter" && i + 1 < len(args) && (args[i + 1] == "-f" || args[i + 1] == "--from-file") {
				if i + 2 >= len(args) || is_option(args[i + 2]) {
					return o, fmt.aprintf("%s %s takes a filter file path", flag, args[i + 1], allocator = allocator)
				}
				o.from_file = true
				val = args[i + 2]
				i += 2
			} else {
				if i + arity >= len(args) {
					return o, fmt.aprintf("%s takes %d parameter%s", flag, arity, "" if arity == 1 else "s", allocator = allocator)
				}
				val = args[i + 1]
				i += arity
			}
		}
		if e := apply_long_flag(&o, flag, val, args[i], &rest_mode); e != "" {
			return o, e
		}
	}
	if ke := compile_key_rules(&o); ke != "" {
		return o, ke
	}
	if o.show_help || o.show_version || o.show_build_config {
		return o, ""
	}
	apply_output_file_inferences(&o)
	err = validate_options(&o, rest_mode != .Files)
	return o, err
}

@(private = "file", optimization_mode = "favor_size")
invalid_choice_err :: proc(prefix, val, expected: string, choices: []string, a: runtime.Allocator) -> string {
	if cand := engine.did_you_mean(val, choices); cand != "" {
		return fmt.aprintf("%s %q (one of %s); did you mean %q?", prefix, val, expected, cand, allocator = a)
	}
	return fmt.aprintf("%s %q (one of %s)", prefix, val, expected, allocator = a)
}

@(private = "file", optimization_mode = "favor_size")
long_flag_in_scope :: proc "contextless" (name: string, scope: Comp_Scope) -> bool {
	for f in COMP_FLAGS {
		if f.long == name && scope in f.scopes {
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
validate_rfc6901_flag :: proc(flag, val: string, a: runtime.Allocator) -> string {
	switch check_rfc6901_ptr(val) {
	case .Ok:            return ""
	case .Missing_Slash: return fmt.aprintf("%s takes an RFC 6901 JSON Pointer starting with /", flag, allocator = a)
	case .Bad_Escape:    return fmt.aprintf("invalid %s pointer %q: malformed RFC 6901 ~ escape", flag, val, allocator = a)
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
apply_long_flag :: proc(o: ^Options, flag, val, val2: string, rest_mode: ^Rest_Mode) -> string {
	a := o.allocator
	if flag == "--help" {
		o.show_help = true
		return ""
	}
	o.any_flag_seen = true
	name := flag[2:]
	if !long_flag_in_scope(name, .Config) { o.non_config_flag_seen = true }
	if !long_flag_in_scope(name, .Serve) { o.non_serve_flag_seen = true }
	switch name {
	case "version":             o.show_version = true
	case "build-configuration": o.show_build_config = true
	case "config":
		if val == "" { return strings.clone("--config takes a file path", a) }
		o.config_file = val
	case "output":
		if val == "" { return strings.clone("--output takes a file path", a) }
		o.output_file = val
	case "no-config":           o.no_config = true
	case "no-baseline":         o.no_baseline = true
	case "no-file-refs":        o.no_file_refs = true
	case "null-missing-columns": o.null_missing_columns = true; o.cli_set += {.Null_Missing_Columns}
	case "baseline-root":
		if val == "" { return strings.clone("--baseline-root takes a directory path", a) }
		o.baseline_root = val
	case "jsonpath":            o.jsonpath = true
	case "sql":                 o.sql = true
	case "xpath":               o.xpath = true
	case "css":                 o.css = true
	case "xpath-ns":
		eq := strings.index_byte(val, '=')
		if eq <= 0 || eq + 1 >= len(val) {
			return fmt.aprintf("invalid --xpath-ns %q (expected PREFIX=URI)", val, allocator = a)
		}
		prefix, uri := val[:eq], val[eq + 1:]
		if !engine.xml_is_valid_name(prefix) {
			return fmt.aprintf("invalid --xpath-ns prefix %q (must be a valid XML NCName)", prefix, allocator = a)
		}
		append(&o.xpath_ns, stury.Xpath_Ns_Binding{prefix = prefix, uri = uri})
	case "root":
		if val == "" { return strings.clone("--root takes an XML element name", a) }
		o.xml_root = val
	case "xinclude":            o.xinclude = true; o.cli_set += {.Xinclude}
	case "xinclude-base":
		if val == "" { return strings.clone("--xinclude-base takes a directory path", a) }
		o.xinclude_base = val
	case "compress":
		switch {
		case strings.equal_fold(val, "none"):                       o.compress = .None
		case strings.equal_fold(val, "auto"):                       o.compress = .Auto
		case strings.equal_fold(val, "gz") || strings.equal_fold(val, "gzip"): o.compress = .Gzip
		case strings.equal_fold(val, "zst") || strings.equal_fold(val, "zstd"): o.compress = .Zstd
		case strings.equal_fold(val, "lz4"):                        o.compress = .Lz4
		case:
			return invalid_choice_err("invalid --compress", val, "none, auto, gz, zst, lz4", COMPRESS_CHOICES[:], a)
		}
		o.cli_set += {.Compress}
	case "compress-level":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 || n > 9 {
			return strings.clone("--compress-level takes an integer in 1..9", a)
		}
		o.compress_level, o.compress_level_set = n, true
	case "decompress":
		switch {
		case strings.equal_fold(val, "auto"):                                    o.decompress = .Auto
		case strings.equal_fold(val, "none"):                                    o.decompress = .None
		case strings.equal_fold(val, "gz") || strings.equal_fold(val, "gzip"):   o.decompress = .Gzip
		case strings.equal_fold(val, "zst") || strings.equal_fold(val, "zstd"):  o.decompress = .Zstd
		case strings.equal_fold(val, "zlib"):                                    o.decompress = .Zlib
		case strings.equal_fold(val, "lz4"):                                     o.decompress = .Lz4
		case strings.equal_fold(val, "bz2") || strings.equal_fold(val, "bzip2"): o.decompress = .Bzip2
		case strings.equal_fold(val, "xz"):                                      o.decompress = .Xz
		case:
			return invalid_choice_err("invalid --decompress", val, "auto, none, gz, zst, zlib, lz4, bz2, xz", DECOMPRESS_CHOICES[:], a)
		}
		o.cli_set += {.Decompress}
	case "zstd-dict":
		if val == "" { return strings.clone("--zstd-dict takes a file path", a) }
		o.zstd_dict_path = val
		o.cli_set += {.Zstd_Dict}
	case "encoding":
		enc, ok := engine.parse_encoding(val)
		if !ok {
			return invalid_choice_err("unknown --encoding", val, "auto, utf-8, utf-16, utf-16le, utf-16be, utf-32, utf-32le, utf-32be, latin1, windows-1252", ENCODING_CHOICES[:], a)
		}
		o.encoding, o.encoding_set = enc, true
		o.cli_set += {.Encoding}
	case "encoding-lossy":      o.encoding_lossy = true; o.cli_set += {.Encoding_Lossy}
	case "compact-output":      o.compact, o.tab, o.indent_set = true, false, false; o.cli_set += {.Compact}
	case "tab":                 o.compact, o.tab, o.indent, o.indent_set = false, true, -1, true; o.cli_set += {.Tab}
	case "raw-output":          o.raw = true
	case "join-output":         o.raw, o.join = true, true
	case "raw-output0":         o.raw, o.join, o.raw0 = true, true, true
	case "ascii-output":        o.ascii = true; o.cli_set += {.Ascii}
	case "sort-keys":           o.sort_keys = true; o.cli_set += {.Sort_Keys}
	case "color-output":        if o.color_mode != .Never { o.color_mode = .Always }; o.cli_set += {.Color}
	case "monochrome-output":   o.color_mode = .Never; o.cli_set += {.Color}
	case "unbuffered":          o.unbuffered = true
	case "binary":
	case "null-input":          o.null_input = true
	case "slurp":               o.slurp = true
	case "records":             o.records = true
	case "raw-input":           o.raw_input = true
	case "from-file":           o.from_file = true
	case "seq":                 o.seq = true
	case "stream":              o.stream = true
	case "stream-errors":       o.stream_errors = true
	case "exit-status":         o.exit_status = true
	case "where":               o.where_mode = true
	case "path-out":
		switch val {
		case "jq":       o.path_out = .Jq
		case "jsonpath": o.path_out = .Jsonpath
		case "xpath":    o.path_out = .Xpath
		case "css":      o.path_out = .Css
		case:
			return invalid_choice_err("invalid --path-out", val, "jq, jsonpath, xpath, css", PATH_OUT_CHOICES[:], a)
		}
	case "explain":             o.explain = true
	case "explain-analyze":     o.explain, o.explain_analyze = true, true
	case "explain-config":      o.explain_config = true
	case "in-place":            o.in_place = true
	case "recursive":           o.recursive = true
	case "yes":                 o.yes = true
	case "check":               o.check = true
	case "canonical-jcs":       o.canonical_jcs = true
	case "reflow":              o.reflow = true
	case "edit-anchors":        o.edit_anchors = true
	case "overwrite-formulas":  o.overwrite_formulas = true
	case "edit-docs":
		o.edit_docs_ranges.allocator = a
		mode, dok := parse_edit_docs_spec(val, &o.edit_docs_ranges)
		if !dok {
			return fmt.aprintf("invalid --edit-docs %q (expected \"all\" or 0-based indices/ranges like \"0\", \"0,2\", \"1-3\")", val, allocator = a)
		}
		o.edit_docs_mode = mode
	case "doc-where":
		if val == "" { return strings.clone("--doc-where takes a non-empty jq predicate expression", a) }
		o.doc_where = val
	case "range":
		if rs, rok := parse_fmt_range_spec(val); rok {
			o.has_range = true
			o.range_spec = rs
		} else if engine.is_valid_a1_range(val) {
			if o.sheet_in.selector != .Range && o.sheet_in.sheet != "" {
				return strings.clone("--range cannot be combined with --sheet, --table, or --defined-name", a)
			}
			o.sheet_in.sheet = val
			o.sheet_in.selector = .Range
			o.cli_set += {.Sheet_Range}
		} else {
			return fmt.aprintf("invalid --range %q (expected 1-based L:C-L:C for fmt or A1 range like \"A1:D10\", \"A:D\", \"2:100\", \"A2:D\" for spreadsheets)", val, allocator = a)
		}
	case "diff":                o.diff_preview = true
	case "follow":              o.follow = true
	case "repl":
		o.repl = true
		if f, has_f := o.filter.?; has_f {
			append(&o.files, f)
			o.filter = nil
		}
	case "each":                o.each = true
	case "no-filename":         o.no_filename = true
	case "no-ignore":           o.no_ignore = true; o.cli_set += {.No_Ignore}
	case "glob":
		if val == "" { return strings.clone("--glob takes a non-empty pattern", a) }
		append(&o.globs, glob_of(val))
	case "files-from":
		if val == "" { return strings.clone("--files-from takes a file path", a) }
		o.files_from = val
	case "skip-bad":            o.skip_bad = true; o.cli_set += {.Skip_Bad}
	case "quarantine":
		if val == "" { return strings.clone("--quarantine takes a file path", a) }
		o.quarantine, o.skip_bad = val, true; o.cli_set += {.Skip_Bad}
	case "library-path":
		if val == "" { return strings.clone("--library-path takes a non-empty directory", a) }
		append(&o.lib_dirs, val)
	case "args":
		if rest_mode^ == .Json_Args {
			return strings.clone("--args and --jsonargs are mutually exclusive", a)
		}
		rest_mode^ = .Args
	case "jsonargs":
		if rest_mode^ == .Args {
			return strings.clone("--args and --jsonargs are mutually exclusive", a)
		}
		rest_mode^ = .Json_Args
	case "no-header":           o.dsv_in.no_header, o.dsv_in_set = true, true; o.cli_set += {.No_Header}
	case "sheet":
		if val == "" { return strings.clone("--sheet takes a sheet name or 0-based index", a) }
		if o.sheet_in.selector != .Sheet && o.sheet_in.sheet != "" {
			return strings.clone("--sheet cannot be combined with --table, --range, or --defined-name", a)
		}
		o.sheet_in.sheet = val; o.sheet_in.selector = .Sheet; o.cli_set += {.Sheet}
	case "defined-name":
		if val == "" { return strings.clone("--defined-name takes a workbook defined name", a) }
		if o.sheet_in.selector != .Defined_Name && o.sheet_in.sheet != "" {
			return strings.clone("--defined-name cannot be combined with --sheet, --table, or --range", a)
		}
		o.sheet_in.sheet = val; o.sheet_in.selector = .Defined_Name; o.cli_set += {.Defined_Name}
	case "out-sheet":
		if val == "" { return strings.clone("--out-sheet takes a non-empty worksheet name", a) }
		o.out_sheet = val; o.cli_set += {.Out_Sheet}
	case "all-sheets":          o.sheet_in.all_sheets = true; o.cli_set += {.All_Sheets}
	case "header-row":
		if n, ok := strconv.parse_u64_of_base(val, 10); !ok || n < 1 || n > u64(max(u16)) {
			return strings.clone("--header-row takes a 1-based worksheet row number (1..65535)", a)
		} else {
			o.sheet_in.header_row = u16(n); o.cli_set += {.Header_Row}
		}
	case "skip-hidden-sheets":  o.sheet_in.flags += {.Skip_Hidden_Sheets}; o.cli_set += {.Skip_Hidden_Sheets}
	case "skip-hidden-rows":    o.sheet_in.flags += {.Skip_Hidden_Rows}; o.cli_set += {.Skip_Hidden_Rows}
	case "skip-hidden-cols":    o.sheet_in.flags += {.Skip_Hidden_Cols}; o.cli_set += {.Skip_Hidden_Cols}
	case "fill-merged":         o.sheet_in.flags += {.Fill_Merged}; o.cli_set += {.Fill_Merged}
	case "xlsx-freeze-header":  o.sheet_out_flags += {.Freeze_Header}
	case "xlsx-autofilter":     o.sheet_out_flags += {.Auto_Filter}
	case "xlsx-auto-width":     o.sheet_out_flags += {.Auto_Width}
	case "xlsx-shared-strings": o.sheet_out_flags += {.Shared_Strings}
	case "infer":               o.infer, o.dsv_in.infer, o.dsv_out.infer = true, true, true; o.cli_set += {.Infer}
	case "ragged":              o.dsv_tolerate += {.Ragged}; o.dsv_in_set = true; o.cli_set += {.Ragged}
	case "lazy-quotes":         o.dsv_tolerate += {.Bare_Quote}; o.dsv_in_set = true; o.cli_set += {.Lazy_Quotes}
	case "unread-entities":     o.xml_tolerate += {.Unread_Entity}; o.cli_set += {.Unread_Entities}
	case "non-finite":          o.json_tolerate += {.Non_Finite}; o.cli_set += {.Non_Finite}
	case "merge-keys":          return strings.clone("--merge-keys was removed; use --from yaml:merge (or --yaml-schema 1.1)", a)
	case "out-no-header":       o.dsv_out.no_header, o.dsv_out_set = true, true; o.cli_set += {.Out_No_Header}
	case "crlf":                o.dsv_out.crlf, o.dsv_out_set = true, true; o.cli_set += {.Crlf}
	case "grow-header":         o.grow_header = true; o.cli_set += {.Grow_Header}
	case "schema":
		if o.command == .Diff || (o.command == .Schema && o.schema_verb == .Diff) {
			return strings.clone("--schema is not a diff flag; use 'stury schema diff OLD NEW' or --old-schema/--new-schema", a)
		}
		o.schema_file = val; o.cli_set += {.Schema}
	case "schema-ref":
		if val == "" { return strings.clone("--schema-ref takes a directory path or URL=DIR mapping", a) }
		if scheme := strings.index(val, "://"); scheme > 0 {
			if eq := strings.index_byte(val[scheme + 3:], '='); eq >= 0 {
				split := scheme + 3 + eq
				pref := val[:split]
				dir := val[split + 1:]
				if dir == "" { return strings.clone("--schema-ref URL=DIR requires a directory after '='", a) }
				append(&o.schema_ref_maps, Schema_Ref_Map{prefix = pref, dir = dir})
				o.cli_set += {.Schema_Ref}
				return ""
			}
		}
		o.schema_ref = val; o.cli_set += {.Schema_Ref}
	case "filter":              o.check_filter = val
	case "format-assert":       o.format_assert = true; o.cli_set += {.Format_Assert}
	case "no-format":
		if nerr := parse_no_format_list(val, &o.no_formats, a); nerr != "" {
			return nerr
		}
		o.cli_set += {.No_Format}
	case "package":
		if val == "" { return strings.clone("--package takes a non-empty package name", a) }
		o.schema_package, o.schema_package_set = val, true
	case "ranges":              o.ranges = true
	case "invalid":             o.invalid = true
	case "comments":            o.comments = true
	case "emit-patch":          o.emit_patch = true
	case "emit-merge-patch":    o.emit_merge_patch = true
	case "patch":
		if o.command == .Edit {
			if val == "" { return strings.clone("--patch takes a file path", a) }
			o.patch_file = val
			if f, has_f := o.filter.?; has_f && !o.from_file {
				inject_at(&o.files, 0, f)
				o.filter = nil
			}
		} else {
			return strings.clone("--patch in diff was renamed to --emit-patch (edit --patch FILE applies a patch file)", a) if (o.command == .Diff || (o.command == .Schema && o.schema_verb == .Diff)) else strings.clone("--patch applies to edit (as --patch FILE) or diff (as --emit-patch)", a)
		}
	case "merge-patch":
		if o.command == .Edit {
			if val == "" { return strings.clone("--merge-patch takes a file path", a) }
			o.merge_patch_file = val
			if f, has_f := o.filter.?; has_f && !o.from_file {
				inject_at(&o.files, 0, f)
				o.filter = nil
			}
		} else {
			return strings.clone("--merge-patch in diff was renamed to --emit-merge-patch (edit --merge-patch FILE applies a patch file)", a) if (o.command == .Diff || (o.command == .Schema && o.schema_verb == .Diff)) else strings.clone("--merge-patch applies to edit (as --merge-patch FILE) or diff (as --emit-merge-patch)", a)
		}
	case "json":                o.config_json = true
	case "facts":               o.facts = true
	case "with-attrs":          o.with_attrs = true; o.cli_set += {.With_Attrs}
	case "shape":               o.diff_shape = true
	case "old-schema":          o.old_schema = val
	case "new-schema":          o.new_schema = val
	case "table":
		if val == "" { return strings.clone("--table takes a table name", a) }
		o.schema_table = val; o.cli_set += {.Table}
	case "key":                 append(&o.diff_keys_raw, val)
	case "plan-out", "plan-file":
		if val == "" {
			return fmt.aprintf("%s takes a file path", flag, allocator = a)
		}
		if flag == "--plan-out" { o.plan_out = val } else { o.plan_file = val }
	case "xml-arrays":
		idx, ok := choice_idx(val, XML_ARRAYS_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --xml-arrays", val, "auto, always, schema", XML_ARRAYS_CHOICES[:], a) }
		o.xml_arrays, o.xml_arrays_set = tape.Xml_Arrays(idx), true
		o.cli_set += {.Xml_Arrays}
	case "xml-mixed":
		switch val {
		case "allow":  o.xml_mixed_allow = true
		case "reject": o.xml_mixed_allow = false
		case:          return invalid_choice_err("invalid --xml-mixed", val, "reject, allow", XML_MIXED_CHOICES[:], a)
		}
		o.cli_set += {.Xml_Mixed}
	case "yaml-schema":
		idx, ok := choice_idx(val, YAML_SCHEMA_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --yaml-schema", val, "core, json, failsafe, 1.1", YAML_SCHEMA_CHOICES[:], a) }
		o.yaml_schema, o.yaml_schema_set = tape.Yaml_Dialect(idx), true
		o.cli_set += {.Yaml_Schema}
	case "out-yaml-schema":
		idx, ok := choice_idx(val, OUT_YAML_SCHEMA_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --out-yaml-schema", val, "core, json, 1.1", OUT_YAML_SCHEMA_CHOICES[:], a) }
		o.out_yaml_schema, o.out_yaml_schema_set = OUT_YAML_SCHEMA_DIALECTS[idx], true
		o.cli_set += {.Out_Yaml_Schema}
	case "redact":
		if e := validate_rfc6901_flag("--redact", val, a); e != "" { return e }
		append(&o.redact_paths, val)
	case "ignore-path":
		if e := validate_rfc6901_flag("--ignore-path", val, a); e != "" { return e }
		append(&o.diff_ignore_paths, val)
	case "with":
		ws, werr := parse_with_spec(val, a, skip_fs = o.skip_fs)
		if werr != "" { return werr }
		if has_with_source(o.with_sources[:], ws.name) {
			return fmt.aprintf("duplicate --with source %q", ws.name, allocator = a)
		}
		append(&o.with_sources, ws)
	case "arg", "argjson", "rawfile", "slurpfile":
		k, _ := choice_idx(flag, {"--arg", "--argjson", "--rawfile", "--slurpfile"})
		if !has_var_spec(o.vars[:], val) {
			append(&o.vars, Var_Spec{name = val, raw = val2, kind = Var_Kind(k)})
		}
	case "indent":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < -1 || n > 7 { return strings.clone("--indent takes -1..7", a) }
		o.compact, o.indent, o.indent_set, o.tab = false, i8(n), true, n < 0
		o.cli_set += {.Indent}
	case "from", "to":
		is_to := flag == "--to"
		if strings.equal_fold(val, "json:jcs") {
			if !is_to {
				return strings.clone("--from json:jcs is not supported (json:jcs is output-only; use 'stury check --canonical-jcs')", a)
			}
			o.has_to, o.to_spec, o.to_framing, o.to_name, o.to_render, o.to_jcs = true, engine.spec_of_id(.Json), .Single, "json:jcs", .None, true
			return ""
		}
		if r, is_r := parse_output_render(val); is_r {
			if !is_to { return fmt.aprintf("--from %s is not supported (%s is output-only)", val, val, allocator = a) }
			o.has_to, o.to_spec, o.to_framing, o.to_render, o.to_jcs = true, nil, .Single, r, false
			o.to_name = "table" if r == .Table else "markdown"
			return ""
		}
		sp, fr, ok := parse_format(val)
		if !ok {
			if cand := suggest_format(val, is_to); cand != "" {
				return fmt.aprintf("unknown format %q; did you mean %q?", val, cand, allocator = a)
			}
			return fmt.aprintf("unknown format %q", val, allocator = a)
		}
		if is_to {
			o.has_to, o.to_spec, o.to_framing, o.to_name, o.to_render, o.to_jcs = true, sp, fr, val, .None, false
		} else {
			o.has_from, o.from_spec, o.from_framing = true, sp, fr
			o.cli_set += {.From}
		}
	case "dups":
		idx, ok := choice_idx(val, DUPS_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --dups", val, "default, last, first, all, refuse", DUPS_CHOICES[:], a) }
		o.dups = tape.Duplicates(idx)
		o.cli_set += {.Dups}
	case "threads", "max-width", "max-errors", "count", "sample":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 { return fmt.aprintf("%s takes a positive integer", flag, allocator = a) }
		switch flag {
		case "--threads":    o.threads = n; o.cli_set += {.Threads}
		case "--max-width":  o.max_width = n
		case "--max-errors": o.max_errors = n; o.cli_set += {.Max_Errors}
		case "--count":      o.count = n
		case "--sample":     o.sample = n
		}
	case "max-depth", "max-memory", "max-steps", "max-nodes", "expansion-limit":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok || n == 0 || ((flag == "--max-depth" || flag == "--max-nodes") && n > u64(max(u32))) {
			return fmt.aprintf("%s takes a positive integer", flag, allocator = a)
		}
		switch flag {
		case "--max-depth":       o.budget.depth = u32(n); o.cli_set += {.Max_Depth}
		case "--max-memory":      o.budget.memory = n; o.cli_set += {.Max_Memory}
		case "--max-steps":       o.budget.steps = n; o.cli_set += {.Max_Steps}
		case "--max-nodes":       o.budget.nodes = u32(n); o.cli_set += {.Max_Nodes}
		case "--expansion-limit": o.budget.expansion = n; o.cli_set += {.Expansion_Limit}
		}
	case "delimiter", "comment", "out-delimiter", "out-comment":
		b, ok := parse_char_arg(val)
		if !ok { return fmt.aprintf("%s takes a single ASCII byte", flag, allocator = a) }
		switch flag {
		case "--delimiter":     o.dsv_in.delimiter, o.dsv_in_set = b, true; o.cli_set += {.Delimiter}
		case "--comment":       o.dsv_in.comment, o.dsv_in_set = b, true; o.cli_set += {.Comment}
		case "--out-delimiter": o.dsv_out.delimiter, o.dsv_out_set = b, true; o.cli_set += {.Out_Delimiter}
		case "--out-comment":   o.dsv_out.comment, o.dsv_out_set = b, true; o.cli_set += {.Out_Comment}
		}
	case "schema-draft":
		idx, ok := choice_idx(val, SCHEMA_DRAFT_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --schema-draft", val, "4, 6, 7, 2019-09, 2020-12", SCHEMA_DRAFT_CHOICES[:], a) }
		o.schema_draft = schema.Draft(idx)
		o.cli_set += {.Schema_Draft}
	case "seed":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok { return strings.clone("--seed takes a non-negative integer", a) }
		o.seed, o.seed_set = n, true
	case "report":
		idx, ok := choice_idx(val, REPORT_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --report", val, "lines, basic, problem, json, sarif, github, gitlab, junit, ndjson", REPORT_CHOICES[:], a) }
		o.report, o.report_set = Report_Kind(idx), true
		o.cli_set += {.Report}
	case "baseline":
		if val == "" { return strings.clone("--baseline takes a file path", a) }
		o.baseline_file = val
		o.cli_set += {.Baseline}
	case "update-baseline":
		if val == "" { return strings.clone("--update-baseline takes a file path", a) }
		o.update_baseline_file = val
	case "set", "position":
		want := engine.Diff_Arrays.Set if flag == "--set" else .Position
		if o.diff_arrays != .Sequence && o.diff_arrays != want {
			return strings.clone("--set and --position are mutually exclusive", a)
		}
		o.diff_arrays = want
	case "socket":
		if val == "" { return strings.clone("--socket takes a non-empty path", a) }
		o.serve_socket = val
		o.serve_flag_seen = true
	case "stdio":
		o.serve_stdio = true
		o.serve_flag_seen = true
	case "allow-files":
		o.serve_allow_files = true
		o.serve_flag_seen = true
	case "max-cache", "idle-timeout", "conn-timeout", "request-timeout":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok || (flag == "--max-cache" && n > u64(max(int))) {
			return fmt.aprintf("%s takes a non-negative integer", flag, allocator = a)
		}
		if (flag == "--idle-timeout" || flag == "--conn-timeout" || flag == "--request-timeout") && n > SERVE_MAX_TIMEOUT_MS {
			return fmt.aprintf("%s exceeds maximum supported timeout (%d ms)", flag, SERVE_MAX_TIMEOUT_MS, allocator = a)
		}
		o.serve_flag_seen = true
		switch flag {
		case "--max-cache":       o.serve_max_cache = int(n)
		case "--idle-timeout":    o.serve_idle_timeout_ms = n
		case "--conn-timeout":    o.serve_conn_timeout_ms = n
		case "--request-timeout": o.serve_request_timeout_ms = n
		}
	case "max-request-bytes", "max-conns":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok || n == 0 || (flag == "--max-conns" && n > u64(SERVE_MAX_CONNS_CAP)) {
			if flag == "--max-conns" {
				return fmt.aprintf("%s takes an integer in 1..%d", flag, SERVE_MAX_CONNS_CAP, allocator = a)
			}
			return fmt.aprintf("%s takes a positive integer", flag, allocator = a)
		}
		o.serve_flag_seen = true
		if flag == "--max-request-bytes" {
			o.serve_max_request_bytes = n
		} else {
			o.serve_max_conns = int(n)
		}
	case "compat":
		idx, ok := choice_idx(val, COMPAT_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --compat", val, "backward, forward, full", COMPAT_CHOICES[:], a) }
		o.compat = Compat(idx + 1)
	case "allow-unknown":
		o.allow_unknown = true
	case:
		hint := usage_help_hint(o.command, o.schema_verb)
		base_name := name
		if eq := strings.index_byte(name, '='); eq > 0 {
			base_name = name[:eq]
			if is_known_bool_long_flag(base_name) {
				return fmt.aprintf("Option --%s does not take a value\n%s", base_name, hint, allocator = a)
			}
		}
		if cand := suggest_long_flag(base_name, o.command, o.schema_verb); cand != "" {
			if strings.equal_fold(base_name, "permissive") {
				return fmt.aprintf("Unknown option %s; did you mean --%s with --sql?\n%s", flag, cand, hint, allocator = a)
			}
			return fmt.aprintf("Unknown option %s; did you mean --%s?\n%s", flag, cand, hint, allocator = a)
		}
		return fmt.aprintf("Unknown option %s\n%s", flag, hint, allocator = a)
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
parse_short :: proc(o: ^Options, args: []string, idx: ^int) -> string {
	a := args[idx^]
	for k := 1; k < len(a); k += 1 {
		if a[k] != 'h' { o.any_flag_seen = true }
		if a[k] != 'h' && a[k] != 'o' { o.non_config_flag_seen = true }
		if a[k] != 'h' && a[k] != 'L' { o.non_serve_flag_seen = true }
		switch a[k] {
		case 'h': o.show_help = true; o.concise_help = true
		case 'V': o.show_version = true
		case 'r': o.raw = true
		case 'j': o.raw, o.join = true, true
		case 'c': o.compact, o.tab, o.indent_set = true, false, false; o.cli_set += {.Compact}
		case 'S': o.sort_keys = true; o.cli_set += {.Sort_Keys}
		case 'a': o.ascii = true; o.cli_set += {.Ascii}
		case 'n': o.null_input = true
		case 's': o.slurp = true
		case 'R': o.raw_input = true
		case 'e': o.exit_status = true
		case 'f': o.from_file = true
		case 'C': if o.color_mode != .Never { o.color_mode = .Always }; o.cli_set += {.Color}
		case 'M': o.color_mode = .Never; o.cli_set += {.Color}
		case 'b':
		case 'i': o.in_place = true
		case 'y': o.yes = true
		case 'd': o.diff_preview = true
		case 'L':
			v, verr := take_short_val(args, idx, k, "-L takes a directory", "-L takes a non-empty directory", o.allocator)
			if verr != "" { return verr }
			append(&o.lib_dirs, v)
			return ""
		case 'g':
			v, verr := take_short_val(args, idx, k, "-g takes a glob pattern", "-g takes a non-empty pattern", o.allocator)
			if verr != "" { return verr }
			append(&o.globs, glob_of(v))
			return ""
		case 'o':
			v, verr := take_short_val(args, idx, k, "-o takes a file path", "-o takes a file path", o.allocator)
			if verr != "" { return verr }
			o.output_file = v
			return ""
		case:
			return fmt.aprintf("Unknown option -%c\n%s", a[k], usage_help_hint(o.command, o.schema_verb), allocator = o.allocator)
		}
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
take_short_val :: proc(args: []string, idx: ^int, k: int, missing_msg, empty_msg: string, alloc: runtime.Allocator) -> (string, string) {
	a := args[idx^]
	if k + 1 < len(a) {
		return a[k + 1:], ""
	}
	if idx^ + 1 >= len(args) {
		return "", strings.clone(missing_msg, alloc)
	}
	idx^ += 1
	if args[idx^] == "" {
		return "", strings.clone(empty_msg, alloc)
	}
	return args[idx^], ""
}
