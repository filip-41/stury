package cli

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "stury:engine"
import "stury:lib/core/tape"
import "stury:lib/schema/schema"

@(private)
choice_idx :: proc(val: string, choices: []string) -> (int, bool) {
	for c, i in choices {
		if val == c { return i, true }
	}
	return -1, false
}

@(private)
parse_char_arg :: proc(s: string) -> (u8, bool) {
	switch s {
	case `\t`: return '\t', true
	case `\r`: return '\r', true
	case `\n`: return '\n', true
	}
	if len(s) == 1 && s[0] < 0x80 && s[0] != 0 { return s[0], true }
	return 0, false
}

@(private = "file")
is_option :: proc "contextless" (a: string) -> bool {
	return len(a) >= 2 && a[0] == '-' && (a[1] == '-' || ('a' <= a[1] && a[1] <= 'z') || ('A' <= a[1] && a[1] <= 'Z'))
}

@(private = "file")
opt_arity :: proc(flag: string, cmd := Command.Run, schema_verb := Schema_Verb.None) -> int {
	if (cmd == .Diff || (cmd == .Schema && schema_verb == .Diff)) && flag == "--schema" {
		return 0
	}
	if cmd == .Edit && (flag == "--patch" || flag == "--merge-patch") {
		return 1
	}
	switch flag {
	case "--indent", "--max-depth", "--max-memory", "--max-steps", "--max-nodes", "--expansion-limit", "--alias-limit", "--threads",
	     "--from", "--in", "--to", "--out", "--dups", "--quarantine", "--plan-out", "--plan-file", "-L", "--library-path",
	     "-g", "--glob", "--files-from", "--config", "--baseline-root",
	     "--schema", "--schema-ref", "--schema-draft", "--max-errors", "--report", "--baseline", "--update-baseline", "--package", "--redact",
	     "--filter", "--seed", "--count", "--old-schema", "--new-schema", "--compat", "--key", "--with",
	     "--delimiter", "--comment", "--out-delimiter", "--out-comment", "--xml-arrays", "--yaml-schema", "--sheet",
	     "--socket", "--max-cache", "--max-request-bytes", "--idle-timeout", "--conn-timeout", "--max-conns":
		return 1
	case "--arg", "--argjson", "--rawfile", "--slurpfile":
		return 2
	}
	return 0
}

@(private = "file")
split_long_eq :: proc(a: string, cmd := Command.Run, schema_verb := Schema_Verb.None) -> (flag, val: string, has_eq: bool) {
	if strings.has_prefix(a, "--") {
		if eq := strings.index_byte(a, '='); eq > 2 && opt_arity(a[:eq], cmd, schema_verb) == 1 {
			return a[:eq], a[eq + 1:], true
		}
	}
	return a, "", false
}

@(private = "file")
detect_subcommand :: proc(args: []string) -> (Command, int) {
	seen_from_file := false
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if a == "--" {
			return .Run, -1
		}
		if a == "--from-file" {
			seen_from_file = true
		}
		if is_option(a) {
			if a[1] != '-' {
				for k := 1; k < len(a); k += 1 {
					if a[k] == 'L' || a[k] == 'g' {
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
			return .Run, -1
		}
		switch a {
		case "check", "validate": return .Check, i
		case "fmt":               return .Fmt, i
		case "edit":              return .Edit, i
		case "schema":            return .Schema, i
		case "diff":              return .Diff, i
		case "completions":       return .Completions, i
		case "config":            return .Config, i
		case "serve":             return .Serve, i
		}
		return .Run, -1
	}
	return .Run, -1
}

parse_args :: proc(args: []string, allocator := context.allocator) -> (o: Options, err: string) {
	o = {
		indent        = 2,
		from_spec     = engine.spec_of_id(.Json),
		to_spec       = engine.spec_of_id(.Json),
		from_framing  = .Single,
		to_framing    = .Single,
		to_name       = "json",
		serve_max_cache         = 128,
		serve_max_request_bytes = 16 << 20,
		serve_idle_timeout_ms   = 0,
		serve_conn_timeout_ms   = 30000,
		serve_max_conns         = 16,
		files         = make([dynamic]string, allocator),
		globs         = make([dynamic]Glob, allocator),
		vars          = make([dynamic]Var_Spec, allocator),
		with_sources  = make([dynamic]With_Spec, allocator),
		positional    = make([dynamic]Pos_Spec, allocator),
		lib_dirs      = make([dynamic]string, allocator),
		diff_keys_raw = make([dynamic]string, allocator),
		diff_keys     = make([dynamic]engine.Diff_Key_Rule, allocator),
		redact_paths  = make([dynamic]string, allocator),
		allocator     = allocator,
	}
	sub_cmd, sub_idx := detect_subcommand(args)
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
				if a == "gen" {
					o.schema_verb = .Odin
				} else if idx, ok := choice_idx(a, {"infer", "sample", "odin", "check", "diff"}); ok {
					o.schema_verb = Schema_Verb(idx + 1)
				} else {
					return o, fmt.aprintf("schema takes infer, sample, odin, check, or diff, not %s", a, allocator = allocator)
				}
			case (o.command == .Run || (o.command == .Edit && o.patch_file == "" && o.merge_patch_file == "")) && o.filter == nil:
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
			if i + arity >= len(args) {
				return o, fmt.aprintf("%s takes %d parameter%s", flag, arity, "" if arity == 1 else "s", allocator = allocator)
			}
			val = args[i + 1]
			i += arity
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
	return o, validate_options(&o)
}

@(private = "file")
apply_long_flag :: proc(o: ^Options, flag, val, val2: string, rest_mode: ^Rest_Mode) -> string {
	a := o.allocator
	if flag == "--help" {
		o.show_help = true
		return ""
	}
	o.any_flag_seen = true
	name := flag[2:]
	if name != "check" && name != "json" && name != "config" && name != "no-config" {
		o.non_config_flag_seen = true
	}
	if name != "socket" && name != "max-cache" && name != "max-request-bytes" &&
	   name != "idle-timeout" && name != "conn-timeout" && name != "max-conns" &&
	   name != "allow-files" && name != "dups" &&
	   name != "max-steps" && name != "max-memory" && name != "max-depth" &&
	   name != "max-nodes" && name != "expansion-limit" && name != "config" &&
	   name != "no-config" && name != "schema-ref" && name != "schema-draft" &&
	   name != "format-assert" && name != "library-path" {
		o.non_serve_flag_seen = true
	}
	switch name {
	case "version":             o.show_version = true
	case "build-configuration": o.show_build_config = true
	case "config":
		if val == "" { return strings.clone("--config takes a file path", a) }
		o.config_file = val
	case "no-config":           o.no_config = true
	case "no-baseline":         o.no_baseline = true
	case "baseline-root":
		if val == "" { return strings.clone("--baseline-root takes a directory path", a) }
		o.baseline_root = val
		o.cli_set += {.Baseline_Root}
	case "jsonpath", "path":    o.jsonpath = true
	case "sql":                 o.sql = true
	case "compact-output":      o.compact = true; o.cli_set += {.Compact}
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
	case "raw-input":           o.raw_input = true
	case "from-file":           o.from_file = true
	case "seq":                 o.seq = true
	case "stream":              o.stream = true
	case "stream-errors":       o.stream, o.stream_errors = true, true
	case "exit-status":         o.exit_status = true
	case "where":               o.where_mode = true
	case "explain":             o.explain = true
	case "in-place":            o.in_place = true
	case "check":               o.check = true
	case "reflow":              o.reflow = true
	case "diff":                o.diff_preview = true
	case "follow":              o.follow = true
	case "each":                o.each = true
	case "no-filename":         o.no_filename = true
	case "no-ignore":           o.no_ignore = true; o.cli_set += {.No_Ignore}
	case "glob":                append(&o.globs, glob_of(val))
	case "files-from":
		if val == "" { return strings.clone("--files-from takes a file path", a) }
		o.files_from = val
	case "skip-bad":            o.skip_bad = true; o.cli_set += {.Skip_Bad}
	case "quarantine":          o.quarantine, o.skip_bad = val, true; o.cli_set += {.Skip_Bad}
	case "library-path":
		if val == "" { return strings.clone("--library-path takes a non-empty directory", a) }
		append(&o.lib_dirs, val)
	case "args":                rest_mode^ = .Args
	case "jsonargs":            rest_mode^ = .Json_Args
	case "no-header":           o.dsv_in.no_header, o.dsv_in_set = true, true; o.cli_set += {.No_Header}
	case "sheet":
		if val == "" { return strings.clone("--sheet takes a sheet name or 0-based index", a) }
		o.sheet_in.sheet = val; o.cli_set += {.Sheet}
	case "all-sheets":          o.sheet_in.all_sheets = true; o.cli_set += {.All_Sheets}
	case "infer":               o.infer, o.dsv_in.infer = true, true; o.cli_set += {.Infer}
	case "ragged":              o.dsv_tolerate += {.Ragged}; o.dsv_in_set = true; o.cli_set += {.Ragged}
	case "lazy-quotes":         o.dsv_tolerate += {.Bare_Quote}; o.dsv_in_set = true; o.cli_set += {.Lazy_Quotes}
	case "unread-entities":     o.xml_tolerate += {.Unread_Entity}; o.cli_set += {.Unread_Entities}
	case "merge-keys":          o.merge_keys = true; o.cli_set += {.Merge_Keys}
	case "out-no-header":       o.dsv_out.no_header, o.dsv_out_set = true, true; o.cli_set += {.Out_No_Header}
	case "crlf":                o.dsv_out.crlf, o.dsv_out_set = true, true; o.cli_set += {.Crlf}
	case "grow-header":         o.grow_header = true; o.cli_set += {.Grow_Header}
	case "schema":              o.schema_file, o.schema_flag_set = val, true; o.cli_set += {.Schema}
	case "schema-ref":          o.schema_ref, o.schema_flag_set = val, true; o.cli_set += {.Schema_Ref}
	case "filter":              o.check_filter = val
	case "format-assert":       o.format_assert = true; o.cli_set += {.Format_Assert}
	case "package":             o.schema_package, o.schema_package_set = val, true
	case "ranges":              o.ranges = true
	case "invalid":             o.invalid = true
	case "comments":            o.comments = true
	case "patch":
		if o.command == .Edit {
			if val == "" { return strings.clone("--patch takes a file path", a) }
			o.patch_file = val
			if f, has_f := o.filter.?; has_f && !o.from_file && len(o.files) == 0 && (f == "-" || os.exists(f)) {
				append(&o.files, f)
				o.filter = nil
			}
		} else {
			o.diff_patch = true
		}
	case "merge-patch":
		if o.command == .Edit {
			if val == "" { return strings.clone("--merge-patch takes a file path", a) }
			o.merge_patch_file = val
			if f, has_f := o.filter.?; has_f && !o.from_file && len(o.files) == 0 && (f == "-" || os.exists(f)) {
				append(&o.files, f)
				o.filter = nil
			}
		} else {
			o.diff_merge_patch = true
		}
	case "json":                o.diff_json = true
	case "facts":               o.diff_facts = true
	case "shape":               o.diff_shape = true
	case "old-schema":          o.old_schema = val
	case "new-schema":          o.new_schema = val
	case "key":                 append(&o.diff_keys_raw, val)
	case "plan-out", "plan-file":
		if val == "" {
			return fmt.aprintf("%s takes a file path", flag, allocator = a)
		}
		if flag == "--plan-out" { o.plan_out = val } else { o.plan_file = val }
	case "xml-arrays":
		idx, ok := choice_idx(val, XML_ARRAYS_CHOICES[:])
		if !ok { return fmt.aprintf("invalid --xml-arrays %s (expected auto, always, or schema)", val, allocator = a) }
		o.xml_arrays, o.xml_arrays_set = tape.Xml_Arrays(idx), true
		o.cli_set += {.Xml_Arrays}
	case "yaml-schema":
		if val == "yaml1.1" {
			o.yaml_schema, o.yaml_schema_set = .Yaml_1_1, true
		} else {
			idx, ok := choice_idx(val, YAML_SCHEMA_CHOICES[:])
			if !ok { return fmt.aprintf("invalid --yaml-schema %s (expected core, json, failsafe, or 1.1)", val, allocator = a) }
			o.yaml_schema, o.yaml_schema_set = tape.Yaml_Dialect(idx), true
		}
		o.cli_set += {.Yaml_Schema}
	case "redact":
		if val == "" || val[0] != '/' {
			return strings.clone("--redact takes an RFC 6901 JSON Pointer starting with /", a)
		}
		for idx := 1; idx < len(val); idx += 1 {
			if val[idx] == '~' {
				if idx + 1 >= len(val) || (val[idx + 1] != '0' && val[idx + 1] != '1') {
					return fmt.aprintf("invalid --redact pointer %q: malformed RFC 6901 ~ escape", val, allocator = a)
				}
				idx += 1
			}
		}
		append(&o.redact_paths, val)
	case "with":
		ws, werr := parse_with_spec(val, a)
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
	case "from", "in", "to", "out":
		is_to := flag == "--to" || flag == "--out"
		if r, is_r := parse_output_render(val); is_r {
			if !is_to { return fmt.aprintf("--from %s is not supported (%s is output-only)", val, val, allocator = a) }
			o.has_to, o.to_spec, o.to_framing, o.to_render = true, nil, .Single, r
			o.to_name = "table" if r == .Table else "markdown"
			o.cli_set += {.To}
			return ""
		}
		sp, fr, ok := parse_format(val)
		if !ok { return fmt.aprintf("unknown format %q", val, allocator = a) }
		if is_to {
			o.has_to, o.to_spec, o.to_framing, o.to_name, o.to_render = true, sp, fr, val, .None
			o.cli_set += {.To}
		} else {
			o.has_from, o.from_spec, o.from_framing = true, sp, fr
			o.cli_set += {.From}
		}
	case "dups":
		idx, ok := choice_idx(val, DUPS_CHOICES[:])
		if !ok { return fmt.aprintf("invalid --dups %s", val, allocator = a) }
		o.dups = tape.Duplicates(idx)
		o.cli_set += {.Dups}
	case "threads", "max-errors", "count":
		n, ok := strconv.parse_int(val, 10)
		if !ok || n < 1 { return fmt.aprintf("%s takes a positive integer", flag, allocator = a) }
		switch flag {
		case "--threads":    o.threads = n; o.cli_set += {.Threads}
		case "--max-errors": o.max_errors = n; o.cli_set += {.Max_Errors}
		case "--count":      o.count = n
		}
	case "max-depth", "max-memory", "max-steps", "max-nodes", "expansion-limit", "alias-limit":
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
		case "--alias-limit":     o.budget.expansion, o.alias_limit_set = n, true; o.cli_set += {.Alias_Limit}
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
		if !ok { return fmt.aprintf("invalid --schema-draft %s", val, allocator = a) }
		o.schema_draft, o.schema_flag_set = schema.Draft(idx), true
		o.cli_set += {.Schema_Draft}
	case "seed":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok { return strings.clone("--seed takes a non-negative integer", a) }
		o.seed, o.seed_set = n, true
	case "report":
		idx, ok := choice_idx(val, REPORT_CHOICES[:])
		if !ok { return fmt.aprintf("invalid --report %s", val, allocator = a) }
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
	case "allow-files":
		o.serve_allow_files = true
		o.serve_flag_seen = true
	case "max-cache", "idle-timeout", "conn-timeout":
		n, ok := strconv.parse_u64_of_base(val, 10)
		if !ok || (flag == "--max-cache" && n > u64(max(int))) {
			return fmt.aprintf("%s takes a non-negative integer", flag, allocator = a)
		}
		if (flag == "--idle-timeout" || flag == "--conn-timeout") && n > SERVE_MAX_TIMEOUT_MS {
			return fmt.aprintf("%s exceeds maximum supported timeout (%d ms)", flag, SERVE_MAX_TIMEOUT_MS, allocator = a)
		}
		o.serve_flag_seen = true
		switch flag {
		case "--max-cache":    o.serve_max_cache = int(n)
		case "--idle-timeout": o.serve_idle_timeout_ms = n
		case "--conn-timeout": o.serve_conn_timeout_ms = n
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
		if !ok { return fmt.aprintf("invalid --compat %s", val, allocator = a) }
		o.compat = Compat(idx + 1)
	case:
		return fmt.aprintf("Unknown option %s", flag, allocator = a)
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
parse_short :: proc(o: ^Options, args: []string, idx: ^int) -> string {
	a := args[idx^]
	for k := 1; k < len(a); k += 1 {
		if a[k] != 'h' { o.any_flag_seen = true; o.non_config_flag_seen = true }
		if a[k] != 'h' && a[k] != 'L' { o.non_serve_flag_seen = true }
		switch a[k] {
		case 'h': o.show_help = true
		case 'V': o.show_version = true
		case 'r': o.raw = true
		case 'j': o.raw, o.join = true, true
		case 'c': o.compact = true; o.cli_set += {.Compact}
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
		case 'd': o.diff_preview = true
		case 'L':
			if k + 1 < len(a) {
				append(&o.lib_dirs, a[k + 1:])
				return ""
			}
			if idx^ + 1 >= len(args) {
				return strings.clone("-L takes a directory", o.allocator)
			}
			idx^ += 1
			if args[idx^] == "" {
				return strings.clone("-L takes a non-empty directory", o.allocator)
			}
			append(&o.lib_dirs, args[idx^])
			return ""
		case 'g':
			if k + 1 < len(a) {
				append(&o.globs, glob_of(a[k + 1:]))
				return ""
			}
			if idx^ + 1 >= len(args) {
				return strings.clone("-g takes a glob pattern", o.allocator)
			}
			idx^ += 1
			append(&o.globs, glob_of(args[idx^]))
			return ""
		case:
			return fmt.aprintf("Unknown option -%c", a[k], allocator = o.allocator)
		}
	}
	return ""
}
