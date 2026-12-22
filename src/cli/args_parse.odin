package cli

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:stury"

@(private = "file", optimization_mode = "favor_size")
parse_no_format_list :: proc(raw: string, out: ^rules.String_Formats, a: runtime.Allocator) -> string {
	list_err :: proc(prefix, raw_val: string, a: runtime.Allocator) -> string {
		valid, _ := strings.join(rules.FORMAT_NAMES[:], ", ", a)
		defer delete(valid, a)
		if raw_val == "" {
			return fmt.aprintf("%s (valid: %s)", prefix, valid, allocator = a)
		}
		return fmt.aprintf("%s %q (valid: %s)", prefix, raw_val, valid, allocator = a)
	}
	s := strings.trim_space(raw)
	if s == "" {
		return list_err("--no-format takes a comma-separated list of format names", "", a)
	}
	rest := s
	for {
		comma := strings.index_byte(rest, ',')
		part := strings.trim_space(rest if comma < 0 else rest[:comma])
		if part == "" {
			return list_err("empty format name in --no-format", raw, a)
		}
		fm := rules.format_of(part)
		if fm == .None {
			return invalid_choice_err("unknown --no-format", part, rules.FORMAT_NAMES[:], a)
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
opt_arity :: proc(flag: string) -> int {
	is_short := len(flag) == 2 && flag[0] == '-' && flag[1] != '-'
	is_long := strings.has_prefix(flag, "--")
	if !is_short && !is_long { return 0 }
	key := flag[1:] if is_short else flag[2:]
	for cf in COMP_FLAGS {
		if (is_short && cf.short == key) || (is_long && cf.long == key) {
			return 2 if (cf.val == .Pair_Any || cf.val == .Pair_File) else (0 if cf.val == .None else 1)
		}
	}
	return 0
}

@(private = "file", optimization_mode = "favor_size")
split_long_eq :: proc(a: string) -> (flag, val: string, arity: int, has_eq: bool) {
	if strings.has_prefix(a, "--") {
		if eq := strings.index_byte(a, '='); eq > 2 {
			if ar := opt_arity(a[:eq]); ar == 1 {
				return a[:eq], a[eq + 1:], 1, true
			}
		}
	}
	return a, "", opt_arity(a), false
}

@(private, optimization_mode = "favor_size")
comp_scope_of :: proc "contextless" (cmd: Command, sv: Schema_Verb) -> Comp_Scope {
	switch cmd {
	case .Run:         return .Root
	case .Check:       return .Check
	case .Fmt:         return .Fmt
	case .Edit:        return .Edit
	case .Diff:        return .Diff
	case .Merge:       return .Merge
	case .Inspect:     return .Inspect
	case .Config:      return .Config
	case .Serve:       return .Serve
	case .Db:          return .Db
	case .Completions: return .Root
	case .Schema:
		switch sv {
		case .None, .Infer: return .Infer
		case .Sample:       return .Sample
		case .Odin:         return .Odin
		case .Diff:         return .Schema_Diff
		}
	}
	return .Root
}

@(private = "file", optimization_mode = "favor_size")
suggest_flag_from_list :: proc(name: string, cands: []string) -> string {
	pick :: proc(best: ^string, c: string) {
		if best^ == "" || len(c) < len(best^) || (len(c) == len(best^) && c < best^) {
			best^ = c
		}
	}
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
				pick(&best, c)
			}
		}
		if best != "" { return best }
	}
	// 3. Prefer hyphen-boundary suffix `...-<name>` for longer words (e.g. `--steps` -> `--max-steps`, `--depth` -> `--max-depth`).
	if len(name) >= 4 {
		best := ""
		for c in cands {
			if len(c) > len(name) && c[len(c) - len(name) - 1] == '-' && strings.equal_fold(c[len(c) - len(name):], name) {
				pick(&best, c)
			}
		}
		if best != "" { return best }
	}
	// 4. Edit-distance match (e.g. `--form` -> `--from`).
	if cand := spell.did_you_mean(name, cands); cand != "" {
		return cand
	}
	// 5. Edit-distance match against hyphen-suffix (e.g. `--patc` -> `--emit-patch`, `--dept` -> `--max-depth`).
	if len(name) >= 4 {
		sfx_buf: [len(COMP_FLAGS)]string = ---
		sfx_map: [len(COMP_FLAGS)]string = ---
		sfx_n := 0
		for c in cands {
			if dash := strings.index_byte(c, '-'); dash > 0 && dash + 1 < len(c) {
				sfx_buf[sfx_n] = c[dash + 1:]
				sfx_map[sfx_n] = c
				sfx_n += 1
			}
		}
		if m := spell.did_you_mean(name, sfx_buf[:sfx_n]); m != "" {
			best := ""
			for i in 0 ..< sfx_n {
				if sfx_buf[i] == m { pick(&best, sfx_map[i]) }
			}
			if best != "" { return best }
		}
	}
	// 6. Fallback: prefix match for >=4 chars (e.g. `--decomp` -> `--decompress`).
	if len(name) >= 4 {
		best := ""
		for c in cands {
			if len(c) >= len(name) && strings.equal_fold(c[:len(name)], name) {
				pick(&best, c)
			}
		}
		if best != "" { return best }
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
suggest_long_flag :: proc(name: string, cmd: Command, sv: Schema_Verb) -> string {
	scope := comp_scope_of(cmd, sv)
	scoped_buf: [len(COMP_FLAGS)]string = ---
	scoped_n := 0
	all_buf: [len(COMP_FLAGS)]string = ---
	all_n := 0
	for f in COMP_FLAGS {
		if f.long == "" || f.hidden { continue }
		if (f.long == "explain" || f.long == "explain-analyze") && scope != .Root { continue }
		if f.long == "explain-config" && scope != .Check && scope != .Fmt { continue }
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
	return suggest_flag_from_list(name, all_buf[:all_n])
}

@(private, rodata)
CMD_NAMES := [Command]string{
	.Run = "", .Check = "check", .Fmt = "fmt", .Edit = "edit", .Schema = "schema",
	.Diff = "diff", .Merge = "merge", .Inspect = "inspect", .Completions = "completions", .Config = "config", .Serve = "serve", .Db = "db",
}

@(private = "file", optimization_mode = "favor_size")
parse_subcommand :: proc "contextless" (s: string) -> (Command, bool) {
	for name, cmd in CMD_NAMES {
		if name != "" && s == name { return cmd, true }
	}
	return .Run, false
}

@(private = "file", optimization_mode = "favor_size")
usage_help_hint :: proc(buf: []u8, cmd: Command, sv: Schema_Verb, da: Db_Action = .None) -> string {
	if cmd == .Run { return "Use 'stury --help' for usage." }
	if cmd == .Schema && sv != .None {
		return fmt.bprintf(buf, "Use 'stury schema %s --help' for usage.", COMP_SCHEMA_VERBS[int(sv) - 1].name)
	}
	if cmd == .Db && da == .Index {
		return "Use 'stury help db index' for usage."
	}
	return fmt.bprintf(buf, "Use 'stury %s --help' for usage.", CMD_NAMES[cmd])
}

@(private, optimization_mode = "favor_size")
suggest_format :: proc "contextless" (val: string, include_renderers: bool) -> string {
	cands: [128]string = ---
	n := collect_format_names(cands[:], include_renderers)
	return spell.did_you_mean(val, cands[:n])
}

@(private)
Help_Topic_Entry :: struct {
	name:     string,
	topic:    Help_Topic,
	complete: bool,
}

@(private, rodata)
HELP_TOPICS := [?]Help_Topic_Entry{
	{"jq", .Jq, true}, {"sql", .Sql, true}, {"sq", .Sq, true}, {"jsonpath", .Jsonpath, true}, {"xpath", .Xpath, true}, {"css", .Css, true},
	{"formats", .Formats, true},
	{"json", .Json, true}, {"jsonc", .Json, true}, {"json5", .Json, true}, {"json:jcs", .Json, false}, {"jcs", .Json, false},
	{"ndjson", .Json, false}, {"jsonl", .Json, false}, {"json-seq", .Json, false}, {"jsonseq", .Json, false}, {"rfc7464", .Json, false},
	{"csv", .Csv, true}, {"tsv", .Csv, false}, {"plain", .Csv, false}, {"dsv", .Csv, false},
	{"yaml", .Yaml, true}, {"yml", .Yaml, false},
	{"xml", .Xml, true},
	{"html", .Html, true}, {"htm", .Html, false},
	{"toml", .Toml, true},
	{"dotenv", .Dotenv, true}, {"env", .Dotenv, false},
	{"ini", .Ini, true}, {"cfg", .Ini, false},
	{"hcl", .Hcl, true}, {"tf", .Hcl, false}, {"tfvars", .Hcl, false}, {"hcl2", .Hcl, false},
	{"properties", .Properties, true}, {"props", .Properties, false}, {"java-properties", .Properties, false},
	{"lua", .Lua, true}, {"lua5.4", .Lua, false}, {"lua-config", .Lua, false},
	{"cbor", .Cbor, true},
	{"msgpack", .Msgpack, true}, {"mpk", .Msgpack, false},
	{"columnar", .Columnar, true}, {"parquet", .Columnar, false}, {"arrow", .Columnar, false},
	{"sheet", .Sheet, true}, {"xlsx", .Sheet, false}, {"xlsm", .Sheet, false}, {"ods", .Sheet, false},
	{"bstury", .Bstury, true},
	{"table", .Table, true}, {"markdown", .Table, true}, {"md", .Table, false},
}

@(private = "file", rodata)
CONFIG_ACTION_NAMES := [?]string{"schema"}

@(private = "file")
SUPPORTED_INPUT_FORMATS :: "json, jsonc, json5, ndjson, json-seq, csv, tsv, plain, yaml, toml, xml, html, dotenv, ini, hcl, properties, lua, cbor, msgpack, parquet, arrow, xlsx, ods, bstury"

@(private, optimization_mode = "favor_size")
unknown_format_err :: proc(val: string, a: runtime.Allocator, include_renderers := false) -> string {
	if cand := suggest_format(val, include_renderers); cand != "" {
		return fmt.aprintf("unknown format %q; did you mean %q?", val, cand, allocator = a)
	}
	extra := ", json:jcs, table, markdown" if include_renderers else ""
	return fmt.aprintf("unknown format %q (supported: %s%s)", val, SUPPORTED_INPUT_FORMATS, extra, allocator = a)
}

@(private = "file", optimization_mode = "favor_size")
parse_db_action :: proc(val: string, a: runtime.Allocator) -> (Db_Action, string) {
	cands: [len(COMP_DB_ACTIONS)]string = ---
	for da, i in COMP_DB_ACTIONS {
		if val == da.name { return Db_Action(i + 1), "" }
		cands[i] = da.name
	}
	joined, _ := strings.join(cands[:], ", ", a)
	defer delete(joined, a)
	if cand := spell.did_you_mean(val, cands[:]); cand != "" {
		return .None, fmt.aprintf("db takes %s, not %s; did you mean %q?", joined, val, cand, allocator = a)
	}
	return .None, fmt.aprintf("db takes %s, not %s", joined, val, allocator = a)
}

@(private = "file", optimization_mode = "favor_size")
parse_db_index_action :: proc(val: string, a: runtime.Allocator) -> (Db_Index_Action, string) {
	cands: [len(COMP_DB_INDEX_ACTIONS)]string = ---
	for ia, i in COMP_DB_INDEX_ACTIONS {
		if val == ia.name { return Db_Index_Action(i + 1), "" }
		cands[i] = ia.name
	}
	joined, _ := strings.join(cands[:], ", ", a)
	defer delete(joined, a)
	if cand := spell.did_you_mean(val, cands[:]); cand != "" {
		return .None, fmt.aprintf("db index takes %s, not %s; did you mean %q?", joined, val, cand, allocator = a)
	}
	return .None, fmt.aprintf("db index takes %s, not %s", joined, val, allocator = a)
}

@(private = "file", optimization_mode = "favor_size")
parse_schema_verb :: proc(val: string, a: runtime.Allocator) -> (Schema_Verb, string) {
	cands: [len(COMP_SCHEMA_VERBS)]string = ---
	for sv, i in COMP_SCHEMA_VERBS {
		if val == sv.name { return Schema_Verb(i + 1), "" }
		cands[i] = sv.name
	}
	joined, _ := strings.join(cands[:], ", ", a)
	defer delete(joined, a)
	if val == "check" {
		return .None, fmt.aprintf("schema takes %s, not check; to validate data against a schema, use 'stury check --schema <schema> [file...]'", joined, allocator = a)
	}
	if cand := spell.did_you_mean(val, cands[:]); cand != "" {
		return .None, fmt.aprintf("schema takes %s, not %s; did you mean %q?", joined, val, cand, allocator = a)
	}
	return .None, fmt.aprintf("schema takes %s, not %s", joined, val, allocator = a)
}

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
			return strings.clone("help takes at most one subcommand (or 'schema <subcommand>' / 'db index')", a)
		}
		topics[n_topics] = arg
		n_topics += 1
	}
	o.show_help = true
	if n_topics == 0 {
		o.command = .Run
		return ""
	}
	matched := false
	if topics[0] == "help" {
		o.command, matched = .Run, true
	} else if cmd, ok := parse_subcommand(topics[0]); ok {
		o.command, matched = cmd, true
	} else {
		for e in HELP_TOPICS {
			if topics[0] == e.name {
				o.command, o.help_topic, matched = .Run, e.topic, true
				break
			}
		}
	}
	if !matched {
		cands: [len(COMP_SUBCOMMANDS) + len(HELP_TOPICS)]string = ---
		n := 0
		for sc in COMP_SUBCOMMANDS { cands[n] = sc.name; n += 1 }
		for e in HELP_TOPICS { cands[n] = e.name; n += 1 }
		hint := strings.builder_make(a)
		defer strings.builder_destroy(&hint)
		strings.write_string(&hint, "(topics: ")
		for e in HELP_TOPICS {
			if !e.complete { continue }
			strings.write_string(&hint, e.name)
			strings.write_string(&hint, ", ")
		}
		strings.write_string(&hint, "plus subcommands)")
		if cand := spell.did_you_mean(topics[0], cands[:n]); cand != "" {
			return fmt.aprintf("unknown help topic %q; did you mean %q? %s", topics[0], cand, strings.to_string(hint), allocator = a)
		}
		return fmt.aprintf("unknown help topic %q %s", topics[0], strings.to_string(hint), allocator = a)
	}
	if n_topics == 2 {
		if o.command == .Db {
			if topics[1] == "index" {
				o.db_action = .Index
				return ""
			}
			return fmt.aprintf("help db only supports topic \"index\", not %q", topics[1], allocator = a)
		}
		if o.command != .Schema {
			return fmt.aprintf("help %s does not take a second topic %q", topics[0], topics[1], allocator = a)
		}
		sv, serr := parse_schema_verb(topics[1], a)
		if serr != "" { return serr }
		o.schema_verb = sv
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
					sh := [2]u8{'-', a[k]}
					if opt_arity(string(sh[:])) > 0 {
						if k + 1 == len(a) { i += 1 }
						break
					}
					if a[k] == 'f' { seen_from_file = true }
				}
				continue
			}
			_, _, arity, has_eq := split_long_eq(a)
			if !has_eq { i += arity }
			continue
		}
		if seen_from_file {
			return .Run, -1, false
		}
		if a == "help" { return .Run, i, true }
		if c, ok := parse_subcommand(a); ok { return c, i, false }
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
		schema_ref_maps = make([dynamic]Schema_Ref_Map, allocator),
		db_tags       = make([dynamic]string, allocator),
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
				sv, serr := parse_schema_verb(a, allocator)
				if serr != "" { return o, serr }
				o.schema_verb = sv
			case o.command == .Db && o.db_action == .None && !args_done:
				da, derr := parse_db_action(a, allocator)
				if derr != "" { return o, derr }
				o.db_action = da
			case o.command == .Db && o.db_action == .Index && o.db_index_action == .None && !args_done:
				dia, derr := parse_db_index_action(a, allocator)
				if derr != "" { return o, derr }
				o.db_index_action = dia
			case o.command == .Config && o.config_action == .Show && len(o.files) == 0 && !args_done:
				if idx, ok := choice_idx(a, CONFIG_ACTION_NAMES[:]); ok {
					o.config_action = Config_Action(idx + 1)
				} else if cand := spell.did_you_mean(a, CONFIG_ACTION_NAMES[:]); cand != "" {
					return o, fmt.aprintf("config takes no positional arguments (or 'schema'), not %s; did you mean %q?", a, cand, allocator = allocator)
				} else {
					return o, fmt.aprintf("config takes no positional arguments (or 'schema'), not %s", a, allocator = allocator)
				}
			case (o.command == .Check && (o.sq || (o.from_file && o.check_filter == nil && strings.has_suffix(a, ".sq"))) && o.filter == nil):
				o.filter = a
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
			if e := parse_short(&o, args, &i, &rest_mode); e != "" {
				return o, e
			}
			continue
		}
		flag, val, arity, has_eq := split_long_eq(a)
		if !has_eq && arity >= 1 {
			if flag == "--filter" && i + 1 < len(args) && (args[i + 1] == "-f" || args[i + 1] == "--from-file") {
				if i + 2 >= len(args) || is_option(args[i + 2]) {
					return o, fmt.aprintf("%s %s takes a filter file path", flag, args[i + 1], allocator = allocator)
				}
				o.from_file = true
				val = args[i + 2]
				i += 2
			} else if i + arity >= len(args) {
				return o, fmt.aprintf("%s takes %d parameter%s", flag, arity, "" if arity == 1 else "s", allocator = allocator)
			} else {
				val = args[i + 1]
				i += arity
			}
		}
		if e := apply_flag(&o, flag[2:], val, args[i], &rest_mode); e != "" {
			return o, e
		}
	}
	if o.from_file && o.filter != nil && !o.jsonpath && !o.sql && !o.xpath && !o.css {
		if ft, has_f := o.filter.?; has_f && strings.has_suffix(ft, ".sq") {
			o.sq = true
		}
	}
	if o.command == .Db && o.from_file && !o.sql && !o.sq {
		if o.db_action == .Query && len(o.files) == 2 && strings.has_suffix(o.files[1], ".sq") {
			o.sq = true
		} else if o.db_action == .Edit && len(o.files) == 3 && strings.has_suffix(o.files[2], ".sq") {
			o.sq = true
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
apply_output_file_inferences :: proc(opts: ^Options) {
	if opts.output_file == "" || opts.output_file == "-" { return }
	stripped, comp := engine.strip_compression_suffix(opts.output_file)
	if .Compress not_in opts.cli_set && comp != .None && opts.command != .Check && opts.command != .Config && opts.command != .Serve && opts.command != .Db && opts.command != .Completions && !opts.check && !opts.diff_preview {
		#partial switch comp {
		case .Gzip: opts.compress = .Gzip
		case .Zstd: opts.compress = .Zstd
		case .Lz4:  opts.compress = .Lz4
		}
	}
	if opts.has_to || opts.to_render != .None || opts.raw || opts.check || opts.diff_preview || opts.where_mode || opts.path_out != .None {
		return
	}
	can_infer_to := opts.command == .Run || (opts.command == .Fmt && !opts.has_range) || opts.command == .Inspect || (opts.command == .Schema && (opts.schema_verb == .Infer || opts.schema_verb == .Sample))
	if !can_infer_to { return }
	if opts.command != .Schema && is_markdown_path(stripped) {
		if !opts.ascii && opts.color_mode != .Always && !opts.tab && !opts.indent_set && !opts.seq && opts.dsv_out.delimiter == 0 && opts.dsv_out.comment == 0 && !opts.dsv_out.crlf && !opts.grow_header {
			opts.has_to = true
			opts.to_render = .Markdown
			opts.to_name = "markdown"
			return
		}
	}
	if e, fr, ok := engine.format_of_path(stripped); ok {
		if !e.binary && !e.tabular {
			if opts.seq && !(e.id == .Json && (fr == .Single || fr == .Seq)) {
				return
			}
			if e.id == .Json && fr == .Lines && (opts.tab || (opts.indent_set && opts.indent > 0)) {
				return
			}
		}
		opts.has_to = true
		opts.to_spec = e.spec
		opts.to_framing = fr
		opts.to_name = "ndjson" if (e.id == .Json && fr == .Lines) else "json-seq" if (e.id == .Json && fr == .Seq) else e.name
	}
}

@(private, optimization_mode = "favor_size")
invalid_choice_err :: proc(prefix, val: string, choices: []string, a: runtime.Allocator) -> string {
	expected, _ := strings.join(choices, ", ", a)
	defer delete(expected, a)
	if cand := spell.did_you_mean(val, choices); cand != "" {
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
	#partial switch spell.pointer_check(val, allow_empty = false) {
	case .None:          return ""
	case .Missing_Slash: return fmt.aprintf("%s takes an RFC 6901 JSON Pointer starting with /", flag, allocator = a)
	case .Bad_Escape:    return fmt.aprintf("invalid %s pointer %q: malformed RFC 6901 ~ escape", flag, val, allocator = a)
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
apply_flag :: proc(o: ^Options, name, val, val2: string, rest_mode: ^Rest_Mode) -> string {
	a := o.allocator
	if name == "help" {
		o.show_help = true
		return ""
	}
	o.any_flag_seen = true
	if !long_flag_in_scope(name, .Config) { o.non_config_flag_seen = true }
	if !long_flag_in_scope(name, .Serve) { o.non_serve_flag_seen = true }
	if !long_flag_in_scope(name, .Db) {
		o.non_db_flag_seen = true
		if o.non_db_flag_name == "" { o.non_db_flag_name = name }
	}
	switch name {
	case "version":             o.show_version = true
	case "build-configuration": o.show_build_config = true
	case "config", "output", "zstd-dict", "files-from", "quarantine", "baseline", "update-baseline", "schema":
		if name == "schema" && (o.command == .Diff || (o.command == .Schema && o.schema_verb == .Diff)) {
			return strings.clone("--schema is not a diff flag; use 'stury schema diff OLD NEW'", a)
		}
		if val == "" { return fmt.aprintf("--%s takes a file path", name, allocator = a) }
		switch name {
		case "config":          o.config_file = val
		case "output":          o.output_file = val
		case "zstd-dict":       o.zstd_dict_path = val
		case "files-from":      o.files_from = val
		case "quarantine":      o.quarantine, o.skip_bad = val, true; o.cli_set += {.Skip_Bad}
		case "baseline":        o.baseline_file = val; o.cli_set += {.Baseline}
		case "update-baseline": o.update_baseline_file = val
		case "schema":          o.schema_file = val; o.cli_set += {.Schema}
		}
	case "baseline-root", "xinclude-base":
		if val == "" { return fmt.aprintf("--%s takes a directory path", name, allocator = a) }
		if name == "baseline-root" { o.baseline_root = val } else { o.xinclude_base = val }
	case "no-config":           o.no_config = true
	case "no-baseline":         o.no_baseline = true
	case "no-file-refs":        o.no_file_refs = true
	case "null-missing-columns": o.null_missing_columns = true
	case "jsonpath":            o.jsonpath = true
	case "sql":                 o.sql = true
	case "sq":                  o.sq = true
	case "sq-shadowing-keywords":
		idx, ok := choice_idx(val, SQ_SHADOWING_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --sq-shadowing-keywords", val, SQ_SHADOWING_CHOICES[:], a) }
		o.sq_shadowing_keywords = stury.Sq_Shadow_Policy(idx)
		o.cli_set += {.Sq_Shadowing_Keywords}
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
	case "xinclude":            o.xinclude = true
	case "compress":
		switch {
		case strings.equal_fold(val, "none"):                       o.compress = .None
		case strings.equal_fold(val, "auto"):                       o.compress = .Auto
		case strings.equal_fold(val, "gz") || strings.equal_fold(val, "gzip"): o.compress = .Gzip
		case strings.equal_fold(val, "zst") || strings.equal_fold(val, "zstd"): o.compress = .Zstd
		case strings.equal_fold(val, "lz4"):                        o.compress = .Lz4
		case:
			return invalid_choice_err("invalid --compress", val, COMPRESS_CHOICES[:], a)
		}
		o.cli_set += {.Compress}
	case "compress-level":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 || n > 9 {
			return strings.clone("--compress-level takes an integer in 1..9", a)
		}
		o.compress_level = n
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
			return invalid_choice_err("invalid --decompress", val, DECOMPRESS_CHOICES[:], a)
		}
	case "encoding":
		enc, ok := engine.parse_encoding(val)
		if !ok {
			return invalid_choice_err("unknown --encoding", val, ENCODING_CHOICES[:], a)
		}
		o.encoding = enc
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
	case "stream-errors":       o.stream = true; o.stream_errors = true
	case "exit-status":         o.exit_status = true
	case "where":               o.where_mode = true
	case "path-out":
		idx, ok := choice_idx(val, PATH_OUT_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --path-out", val, PATH_OUT_CHOICES[:], a) }
		o.path_out = Path_Out_Dialect(idx + 1)
	case "explain":             o.explain = true
	case "explain-analyze":     o.explain, o.explain_analyze = true, true
	case "explain-config":      o.explain_config = true
	case "in-place":            o.in_place = true
	case "recursive":           o.recursive = true
	case "yes":                 o.yes = true
	case "check":               o.check = true
	case "canonical-jcs":       o.canonical_jcs = true
	case "warn":                o.warn = true
	case "reflow":              o.reflow = true
	case "edit-anchors":        o.edit_anchors = true
	case "overwrite-formulas":  o.overwrite_formulas = true
	case "doc-where":
		if val == "" { return strings.clone("--doc-where takes a non-empty jq predicate expression", a) }
		o.doc_where = val
	case "range":
		if rs, rok := parse_fmt_range_spec(val); rok {
			o.has_range = true
			o.range_spec = rs
		} else {
			return fmt.aprintf("invalid --range %q (expected 1-based L:C-L:C for fmt; use path#A1:D10 for spreadsheet ranges)", val, allocator = a)
		}
	case "diff":                o.diff_preview = true
	case "follow":              o.follow = true
	case "repl":
		o.repl = true
		if f, has_f := o.filter.?; has_f {
			inject_at(&o.files, 0, f)
			o.filter = nil
		}
	case "each":                o.each = true
	case "no-filename":         o.no_filename = true
	case "no-ignore":           o.no_ignore = true; o.cli_set += {.No_Ignore}
	case "glob":
		if val == "" { return strings.clone("--glob takes a non-empty pattern", a) }
		append(&o.globs, glob_of(val))
	case "skip-bad":            o.skip_bad = true; o.cli_set += {.Skip_Bad}
	case "library-path":
		if val == "" { return strings.clone("--library-path takes a non-empty directory", a) }
		append(&o.lib_dirs, val)
	case "args":
		rest_mode^ = .Args
	case "jsonargs":
		rest_mode^ = .Json_Args
	case "no-header":           o.dsv_in.no_header, o.dsv_in_set = true, true; o.cli_set += {.No_Header}
	case "out-sheet":
		if val == "" { return strings.clone("--out-sheet takes a non-empty worksheet name", a) }
		o.out_sheet = val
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
	case "out-no-header":       o.dsv_out.no_header, o.dsv_out_set = true, true; o.cli_set += {.Out_No_Header}
	case "crlf":                o.dsv_out.crlf, o.dsv_out_set = true, true; o.cli_set += {.Crlf}
	case "grow-header":         o.grow_header = true; o.cli_set += {.Grow_Header}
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
	case "package":
		if val == "" { return strings.clone("--package takes a non-empty package name", a) }
		o.schema_package = val
	case "ranges":              o.ranges = true
	case "invalid":             o.invalid = true
	case "comments":            o.comments = true
	case "emit-patch":          o.emit_patch = true
	case "emit-merge-patch":    o.emit_merge_patch = true
	case "patch", "merge-patch":
		if o.command == .Edit {
			if val == "" { return fmt.aprintf("--%s takes a file path", name, allocator = a) }
			if name == "patch" { o.patch_file = val } else { o.merge_patch_file = val }
			if f, has_f := o.filter.?; has_f && !o.from_file {
				inject_at(&o.files, 0, f)
				o.filter = nil
			}
		} else {
			return fmt.aprintf("--%s only applies to edit", name, allocator = a)
		}
	case "facts":               o.facts = true
	case "with-attrs":          o.with_attrs = true
	case "shape":               o.diff_shape = true
	case "table":
		if val == "" { return strings.clone("--table takes a table name", a) }
		o.schema_table = val
	case "key":                 append(&o.diff_keys_raw, val)
	case "git":                 o.merge_git = true; o.merge_flag_seen = true
	case "install-git":         o.merge_install_git = true; o.merge_flag_seen = true
	case "ours":                o.merge_strategy = .Ours; o.merge_has_ours = true; o.merge_flag_seen = true
	case "theirs":              o.merge_strategy = .Theirs; o.merge_has_theirs = true; o.merge_flag_seen = true
	case "diff3":               o.merge_diff3 = true; o.merge_flag_seen = true
	case "no-fallback":         o.merge_no_fallback = true; o.merge_flag_seen = true
	case "marker-size":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 { return strings.clone("--marker-size takes a positive integer", a) }
		o.merge_marker_size = n
		o.merge_flag_seen = true
	case "target-path":
		if val == "" { return strings.clone("--target-path takes a non-empty path", a) }
		o.merge_target_path = val
		o.merge_flag_seen = true
	case "ours-label":          o.merge_ours_label = val; o.merge_flag_seen = true
	case "base-label":          o.merge_base_label = val; o.merge_flag_seen = true
	case "theirs-label":        o.merge_theirs_label = val; o.merge_flag_seen = true
	case "xml-arrays":
		idx, ok := choice_idx(val, XML_ARRAYS_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --xml-arrays", val, XML_ARRAYS_CHOICES[:], a) }
		o.xml_arrays = tape.Xml_Arrays(idx)
		o.cli_set += {.Xml_Arrays}
	case "xml-mixed":
		switch val {
		case "allow":  o.xml_mixed_allow = true
		case "reject": o.xml_mixed_allow = false
		case:          return invalid_choice_err("invalid --xml-mixed", val, XML_MIXED_CHOICES[:], a)
		}
		o.cli_set += {.Xml_Mixed}
	case "yaml-schema":
		idx, ok := choice_idx(val, YAML_SCHEMA_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --yaml-schema", val, YAML_SCHEMA_CHOICES[:], a) }
		o.yaml_schema, o.yaml_schema_set = tape.Yaml_Dialect(idx), true
		o.cli_set += {.Yaml_Schema}
	case "out-yaml-schema":
		idx, ok := choice_idx(val, OUT_YAML_SCHEMA_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --out-yaml-schema", val, OUT_YAML_SCHEMA_CHOICES[:], a) }
		o.out_yaml_schema, o.out_yaml_schema_set = OUT_YAML_SCHEMA_DIALECTS[idx], true
	case "redact":
		if e := validate_rfc6901_flag("--redact", val, a); e != "" { return e }
		append(&o.redact_paths, val)
	case "ignore-path":
		if e := validate_rfc6901_flag("--ignore-path", val, a); e != "" { return e }
		append(&o.diff_ignore_paths, val)
	case "with":
		ws, werr := parse_with_spec(val, a, skip_fs = o.skip_fs)
		if werr != "" { return werr }
		if has_named(o.with_sources[:], ws.name) {
			return fmt.aprintf("duplicate --with source %q", ws.name, allocator = a)
		}
		append(&o.with_sources, ws)
	case "arg", "argjson", "rawfile", "slurpfile":
		k, _ := choice_idx(name, {"arg", "argjson", "rawfile", "slurpfile"})
		if !has_named(o.vars[:], val) {
			append(&o.vars, Var_Spec{name = val, raw = val2, kind = Var_Kind(k)})
		}
	case "indent":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < -1 || n > 7 { return strings.clone("--indent takes -1..7", a) }
		o.compact, o.indent, o.indent_set, o.tab = false, i8(n), true, n < 0
		o.cli_set += {.Indent}
	case "from", "to":
		is_to := name == "to"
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
			return unknown_format_err(val, a, include_renderers = is_to)
		}
		if is_to {
			o.has_to, o.to_spec, o.to_framing, o.to_name, o.to_render, o.to_jcs = true, sp, fr, val, .None, false
		} else {
			o.has_from, o.from_spec, o.from_framing = true, sp, fr
			o.cli_set += {.From}
		}
	case "dups":
		idx, ok := choice_idx(val, DUPS_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --dups", val, DUPS_CHOICES[:], a) }
		o.dups = tape.Duplicates(idx)
		o.cli_set += {.Dups}
	case "threads", "max-width", "max-errors", "count", "sample":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 { return fmt.aprintf("--%s takes a positive integer", name, allocator = a) }
		switch name {
		case "threads":    o.threads = n; o.cli_set += {.Threads}
		case "max-width":  o.max_width = n
		case "max-errors": o.max_errors = n; o.cli_set += {.Max_Errors}
		case "count":      o.count = n
		case "sample":     o.sample = n
		}
	case "depth":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 || n > 32 { return strings.clone("--depth takes an integer in 1..32", a) }
		o.sample_depth = n
	case "max-depth", "max-memory", "max-steps", "max-nodes", "expansion-limit":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok || n == 0 || ((name == "max-depth" || name == "max-nodes") && n > u64(max(u32))) {
			return fmt.aprintf("--%s takes a positive integer", name, allocator = a)
		}
		switch name {
		case "max-depth":       o.budget.depth = u32(n); o.cli_set += {.Max_Depth}
		case "max-memory":      o.budget.memory = n; o.cli_set += {.Max_Memory}
		case "max-steps":       o.budget.steps = n; o.cli_set += {.Max_Steps}
		case "max-nodes":       o.budget.nodes = u32(n); o.cli_set += {.Max_Nodes}
		case "expansion-limit": o.budget.expansion = n; o.cli_set += {.Expansion_Limit}
		}
	case "delimiter", "comment", "out-delimiter", "out-comment":
		b, ok := parse_char_arg(val)
		if !ok { return fmt.aprintf("--%s takes a single ASCII byte", name, allocator = a) }
		switch name {
		case "delimiter":     o.dsv_in.delimiter, o.dsv_in_set = b, true; o.cli_set += {.Delimiter}
		case "comment":       o.dsv_in.comment, o.dsv_in_set = b, true; o.cli_set += {.Comment}
		case "out-delimiter": o.dsv_out.delimiter, o.dsv_out_set = b, true; o.cli_set += {.Out_Delimiter}
		case "out-comment":   o.dsv_out.comment, o.dsv_out_set = b, true; o.cli_set += {.Out_Comment}
		}
	case "schema-draft":
		idx, ok := choice_idx(val, SCHEMA_DRAFT_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --schema-draft", val, SCHEMA_DRAFT_CHOICES[:], a) }
		o.schema_draft = schema.Draft(idx)
		o.cli_set += {.Schema_Draft}
	case "seed":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok { return strings.clone("--seed takes a non-negative integer", a) }
		o.seed, o.seed_set = n, true
	case "report":
		idx, ok := choice_idx(val, REPORT_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --report", val, REPORT_CHOICES[:], a) }
		o.report, o.report_set = Report_Kind(idx), true
		o.cli_set += {.Report}
	case "set", "position":
		want := engine.Diff_Arrays.Set if name == "set" else .Position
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
	case "alias":
		if val == "" { return strings.clone("--alias takes a non-empty alias name", a) }
		o.db_alias = val
		o.db_alias_set = true
		o.db_flag_seen = true
	case "tag":
		if val == "" { return strings.clone("--tag takes a non-empty tag name", a) }
		append(&o.db_tags, val)
		o.db_flag_seen = true
	case "prefix":
		o.db_prefix = val
		o.db_prefix_set = true
		o.db_flag_seen = true
	case "delete":
		o.db_delete = true
		o.db_flag_seen = true
	case "force":
		o.db_force = true
		o.db_flag_seen = true
	case "changed":
		o.db_changed = true
		o.db_flag_seen = true
	case "unique":
		o.db_unique = true
		o.db_flag_seen = true
	case "file":
		if val == "" { return strings.clone("--file takes a non-empty file path or alias", a) }
		o.db_file = val
		o.db_file_set = true
		o.db_flag_seen = true
	case "path":
		if val == "" { return strings.clone("--path takes a non-empty column name or JSON Pointer", a) }
		o.db_path = val
		o.db_path_set = true
		o.db_flag_seen = true
	case "limit":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 { return strings.clone("--limit takes a positive integer", a) }
		o.db_limit = n
		o.db_limit_set = true
		o.db_flag_seen = true
	case "keys-only":
		o.db_keys_only = true
		o.db_flag_seen = true
	case "values-only":
		o.db_values_only = true
		o.db_flag_seen = true
	case "keep-raw":
		if o.db_keep_raw_set && o.db_keep_raw == .Never {
			return strings.clone("--keep-raw and --no-keep-raw are mutually exclusive", a)
		}
		o.db_keep_raw = .Always
		o.db_keep_raw_set = true
		o.db_flag_seen = true
	case "no-keep-raw":
		if o.db_keep_raw_set && o.db_keep_raw == .Always {
			return strings.clone("--keep-raw and --no-keep-raw are mutually exclusive", a)
		}
		o.db_keep_raw = .Never
		o.db_keep_raw_set = true
		o.db_flag_seen = true
	case "max-cache", "idle-timeout", "conn-timeout", "request-timeout":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok || (name == "max-cache" && n > u64(max(int))) {
			return fmt.aprintf("--%s takes a non-negative integer", name, allocator = a)
		}
		if (name == "idle-timeout" || name == "conn-timeout" || name == "request-timeout") && n > SERVE_MAX_TIMEOUT_MS {
			return fmt.aprintf("--%s exceeds maximum supported timeout (%d ms)", name, SERVE_MAX_TIMEOUT_MS, allocator = a)
		}
		o.serve_flag_seen = true
		switch name {
		case "max-cache":       o.serve_max_cache = int(n)
		case "idle-timeout":    o.serve_idle_timeout_ms = n
		case "conn-timeout":    o.serve_conn_timeout_ms = n
		case "request-timeout": o.serve_request_timeout_ms = n
		}
	case "max-request-bytes", "max-conns":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok || n == 0 || (name == "max-conns" && n > u64(SERVE_MAX_CONNS_CAP)) {
			if name == "max-conns" {
				return fmt.aprintf("--%s takes an integer in 1..%d", name, SERVE_MAX_CONNS_CAP, allocator = a)
			}
			return fmt.aprintf("--%s takes a positive integer", name, allocator = a)
		}
		o.serve_flag_seen = true
		if name == "max-request-bytes" {
			o.serve_max_request_bytes = n
		} else {
			o.serve_max_conns = int(n)
		}
	case "compat":
		idx, ok := choice_idx(val, COMPAT_CHOICES[:])
		if !ok { return invalid_choice_err("invalid --compat", val, COMPAT_CHOICES[:], a) }
		o.compat = Compat(idx + 1)
	case "allow-unknown":
		o.allow_unknown = true
	case:
		hbuf: [64]u8 = ---
		hint := usage_help_hint(hbuf[:], o.command, o.schema_verb, o.db_action)
		base_name := name
		if eq := strings.index_byte(name, '='); eq > 0 {
			base_name = name[:eq]
			for cf in COMP_FLAGS {
				if cf.val == .None && cf.long == base_name {
					return fmt.aprintf("Option --%s does not take a value\n%s", base_name, hint, allocator = a)
				}
			}
		}
		if cand := suggest_long_flag(base_name, o.command, o.schema_verb); cand != "" {
			return fmt.aprintf("Unknown option --%s; did you mean --%s?\n%s", name, cand, hint, allocator = a)
		}
		return fmt.aprintf("Unknown option --%s\n%s", name, hint, allocator = a)
	}
	return ""
}

@(private = "file", optimization_mode = "favor_size")
parse_short :: proc(o: ^Options, args: []string, idx: ^int, rest_mode: ^Rest_Mode) -> string {
	a := args[idx^]
	for k := 1; k < len(a); k += 1 {
		if a[k] == 'h' {
			o.show_help, o.concise_help = true, true
			continue
		}
		sh := a[k:k + 1]
		long_name := ""
		takes_val := false
		for cf in COMP_FLAGS {
			if cf.short == sh {
				long_name, takes_val = cf.long, cf.val != .None
				break
			}
		}
		if long_name == "" {
			hbuf: [64]u8 = ---
			return fmt.aprintf("Unknown option -%c\n%s", a[k], usage_help_hint(hbuf[:], o.command, o.schema_verb, o.db_action), allocator = o.allocator)
		}
		val := ""
		if takes_val {
			if k + 1 < len(a) {
				val = a[k + 1:]
			} else if idx^ + 1 >= len(args) {
				return fmt.aprintf("-%c takes a parameter", a[k], allocator = o.allocator)
			} else {
				idx^ += 1
				val = args[idx^]
			}
		}
		if err := apply_flag(o, long_name, val, "", rest_mode); err != "" {
			return err
		}
		if takes_val {
			return ""
		}
	}
	return ""
}
