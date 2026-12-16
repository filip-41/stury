package cli

import "core:fmt"
import "core:io"
import "core:strconv"
import "core:strings"

@(private, optimization_mode = "favor_size")
write_version :: proc(w: io.Writer) -> bool {
	_, err := io.write_string(w, VERSION_LINE)
	return err == .None
}

@(private = "file", optimization_mode = "favor_size")
flag_value_hint :: proc "contextless" (f: Comp_Flag, scope := Comp_Scope.Root) -> string {
	switch f.val {
	case .None:         return ""
	case .File:         return "<file>"
	case .Dir:          return "<dir>"
	case .Format_In, .Format_Out: return "<fmt>"
	case .Report:       return "<fmt>"
	case .Compat:       return "<mode>"
	case .Xml_Arrays:   return "<mode>"
	case .Xml_Mixed:    return "<reject|allow>"
	case .Yaml_Schema:  return "<schema>"
	case .Dups:         return "<policy>"
	case .Schema_Draft: return "<draft>"
	case .Compress:     return "<codec>"
	case .Decompress:   return "<codec>"
	case .Encoding:     return "<enc>"
	case .Path_Out:     return "<dialect>"
	case .Pair_Any:     return "<k> <v>"
	case .Pair_File:    return "<k> <file>"
	case .Any:
		switch f.long {
		case "indent", "threads", "max-errors", "count", "seed", "sample", "header-row",
		     "max-depth", "max-memory", "max-steps", "max-nodes", "expansion-limit",
		     "max-cache", "max-request-bytes", "max-conns", "compress-level":
			return "<N>"
		case "idle-timeout", "conn-timeout", "request-timeout":
			return "<ms>"
		case "delimiter", "comment", "out-delimiter", "out-comment":
			return "<c>"
		case "glob":       return "<pat>"
		case "with":       return "<k=[fmt:]f>"
		case "sheet":      return "<name|idx>"
		case "table":      return "<name>"
		case "filter":     return "<expr>"
		case "redact":     return "</ptr>"
		case "key":        return "<[path=]k>"
		case "package":    return "<name>"
		case "root":       return "<name>"
		case "xpath-ns":   return "<p=uri>"
		case "edit-docs":  return "<spec>"
		case "no-format":  return "<fmt,...>"
		case "range":      return "<L:C-L:C>" if scope == .Fmt else "<A1:Z9>"
		}
		return "<val>"
	}
	return ""
}

@(private = "file")
HELP_DEFAULT_WIDTH :: 80

@(private = "file")
HELP_SPACES :: "                                        "

@(private = "file", optimization_mode = "favor_size")
write_spaces :: proc(w: io.Writer, n: int) -> bool {
	rem := n
	spaces := HELP_SPACES
	for rem > 0 {
		take := min(rem, len(spaces))
		if _, err := io.write_string(w, spaces[:take]); err != .None {
			return false
		}
		rem -= take
	}
	return true
}

@(private, optimization_mode = "favor_size")
resolve_help_width :: proc(width := 0, use_tty := false) -> int {
	if width > 0 {
		return clamp(width, 40, 240)
	}
	if env_cols, cols_own, ok := env_lookup_fast("COLUMNS", context.allocator); ok {
		defer if cols_own { delete(env_cols) }
		if n, pok := strconv.parse_int(strings.trim_space(env_cols), 10); pok && n > 0 {
			return clamp(n, 40, 240)
		}
	}
	if use_tty {
		if tw := stdout_terminal_width(); tw > 0 {
			return clamp(tw, 40, 240)
		}
	}
	return HELP_DEFAULT_WIDTH
}

@(private = "file", optimization_mode = "favor_size")
write_wrapped :: proc(w: io.Writer, text: string, start_col, cont_indent, width: int) -> bool {
	col := start_col
	s := text
	first := true
	for len(s) > 0 {
		for len(s) > 0 && s[0] == ' ' { s = s[1:] }
		if len(s) == 0 { break }
		end := 0
		for end < len(s) && s[end] != ' ' { end += 1 }
		word := s[:end]
		s = s[end:]
		if first {
			if col > cont_indent && col + len(word) > width {
				if err := io.write_byte(w, '\n'); err != .None { return false }
				if !write_spaces(w, cont_indent) { return false }
				col = cont_indent
			}
			if _, err := io.write_string(w, word); err != .None { return false }
			col += len(word)
			first = false
		} else if col + 1 + len(word) > width && col > cont_indent {
			if err := io.write_byte(w, '\n'); err != .None { return false }
			if !write_spaces(w, cont_indent) { return false }
			if _, err := io.write_string(w, word); err != .None { return false }
			col = cont_indent + len(word)
		} else {
			if err := io.write_byte(w, ' '); err != .None { return false }
			if _, err := io.write_string(w, word); err != .None { return false }
			col += 1 + len(word)
		}
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
write_wrapped_lines :: proc(w: io.Writer, text: string, width: int) -> bool {
	rem := text
	for len(rem) > 0 {
		nl := strings.index_byte(rem, '\n')
		line := rem[:nl] if nl >= 0 else rem
		has_nl := nl >= 0
		rem = rem[nl + 1:] if nl >= 0 else ""
		if len(line) <= width {
			if _, err := io.write_string(w, line); err != .None { return false }
		} else {
			indent := 0
			for indent < len(line) && line[indent] == ' ' && indent < 12 { indent += 1 }
			if !write_spaces(w, indent) { return false }
			if !write_wrapped(w, line[indent:], indent, indent, width) { return false }
		}
		if has_nl {
			if err := io.write_byte(w, '\n'); err != .None { return false }
		}
	}
	return true
}

@(private = "file")
Root_Help_Group :: enum u8 {
	Input,
	Tolerances,
	Output,
	Query,
	Budgets,
	Checks_CI,
	Modes,
	Serve,
	General,
}

@(private = "file", rodata)
ROOT_GROUP_TITLES := [Root_Help_Group]string{
	.Input      = "Input:\n",
	.Tolerances = "Tolerances:\n",
	.Output     = "Output:\n",
	.Query      = "Query:\n",
	.Budgets    = "Budgets:\n",
	.Checks_CI  = "Checks/CI:\n",
	.Modes      = "Modes:\n",
	.Serve      = "Serve:\n",
	.General    = "General:\n",
}

@(private = "file", optimization_mode = "favor_size")
root_flag_group :: proc "contextless" (f: Comp_Flag) -> Root_Help_Group {
	switch f.long {
	case "from", "seq", "dups", "null-input", "raw-input", "slurp",
	     "decompress", "zstd-dict", "encoding",
	     "glob", "files-from", "no-ignore",
	     "xml-arrays", "with-attrs", "xinclude", "xinclude-base",
	     "yaml-schema", "delimiter", "comment", "no-header",
	     "sheet", "defined-name", "all-sheets", "header-row", "skip-hidden-sheets", "skip-hidden-rows", "skip-hidden-cols", "fill-merged", "infer":
		return .Input
	case "encoding-lossy", "non-finite", "unread-entities", "ragged", "lazy-quotes":
		return .Tolerances
	case "to", "output", "compact-output", "indent", "tab", "sort-keys", "ascii-output",
	     "color-output", "monochrome-output", "max-width", "raw-output", "join-output",
	     "raw-output0", "unbuffered",
	     "compress", "compress-level", "root", "xml-mixed", "facts",
	     "out-delimiter", "out-comment", "out-no-header", "out-sheet", "xlsx-freeze-header", "xlsx-autofilter", "xlsx-auto-width", "xlsx-shared-strings", "crlf", "grow-header":
		return .Output
	case "from-file", "library-path", "arg", "argjson", "rawfile", "slurpfile",
	     "with", "args", "jsonargs", "jsonpath", "sql", "null-missing-columns",
	     "xpath", "xpath-ns", "css", "exit-status", "stream", "stream-errors",
	     "follow", "repl", "sample", "each", "no-filename", "where", "path-out",
	     "explain", "explain-analyze", "no-file-refs", "seed":
		return .Query
	case "skip-bad", "quarantine", "threads",
	     "max-depth", "max-memory", "max-steps", "max-nodes", "expansion-limit":
		return .Budgets
	case "schema", "schema-ref", "schema-draft", "format-assert", "no-format", "config", "no-config",
	     "report", "redact", "baseline", "update-baseline", "no-baseline", "baseline-root",
	     "max-errors", "old-schema", "new-schema", "table", "explain-config", "canonical-jcs":
		return .Checks_CI
	case "in-place", "recursive", "yes", "check", "diff", "range", "reflow", "edit-anchors", "overwrite-formulas", "edit-docs",
	     "patch", "merge-patch", "emit-patch", "emit-merge-patch", "json",
	     "set", "position", "key", "ignore-path", "shape", "compat", "allow-unknown", "ranges", "filter",
	     "count", "invalid", "comments", "package":
		return .Modes
	case "socket", "stdio", "max-cache", "max-request-bytes", "idle-timeout",
	     "conn-timeout", "request-timeout", "max-conns", "allow-files":
		return .Serve
	}
	return .General
}

@(private = "file", optimization_mode = "favor_size")
write_flag_row :: proc(w: io.Writer, f: Comp_Flag, col, width: int, scope := Comp_Scope.Root) -> bool {
	buf: [64]u8
	vh := flag_value_hint(f, scope)
	lhs: string
	if f.short != "" && f.long != "" {
		if vh != "" {
			lhs = fmt.bprintf(buf[:], "  -%s, --%s %s", f.short, f.long, vh)
		} else {
			lhs = fmt.bprintf(buf[:], "  -%s, --%s", f.short, f.long)
		}
	} else if f.long != "" {
		if vh != "" {
			lhs = fmt.bprintf(buf[:], "      --%s %s", f.long, vh)
		} else {
			lhs = fmt.bprintf(buf[:], "      --%s", f.long)
		}
	} else {
		return true
	}
	if _, err := io.write_string(w, lhs); err != .None {
		return false
	}
	if len(lhs) + 2 <= col {
		if !write_spaces(w, col - len(lhs)) { return false }
	} else {
		if err := io.write_byte(w, '\n'); err != .None { return false }
		if !write_spaces(w, col) { return false }
	}
	if !write_wrapped(w, f.desc, col, col, width) { return false }
	return io.write_byte(w, '\n') == .None
}

@(private = "file", optimization_mode = "favor_size")
write_scope_flags :: proc(w: io.Writer, scope: Comp_Scope, width: int) -> bool {
	col := min(30, max(20, width / 2))
	for g in Root_Help_Group {
		any_in_group := false
		for f in COMP_FLAGS {
			if scope in f.scopes && !f.hidden && root_flag_group(f) == g {
				any_in_group = true
				break
			}
		}
		if !any_in_group { continue }
		if _, err := io.write_string(w, ROOT_GROUP_TITLES[g]); err != .None {
			return false
		}
		for f in COMP_FLAGS {
			if scope not_in f.scopes || f.hidden || root_flag_group(f) != g {
				continue
			}
			if !write_flag_row(w, f, col, width, scope) { return false }
		}
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
topic_flag_relevant :: proc "contextless" (topic: Help_Topic, long: string) -> bool {
	switch long {
	case "from", "to", "output", "dups", "config", "no-config", "decompress", "zstd-dict", "encoding",
	     "glob", "files-from", "no-ignore", "compress", "compress-level",
	     "threads", "max-depth", "max-memory", "max-nodes", "expansion-limit", "help":
		return true
	}
	switch topic {
	case .Json:
		switch long {
		case "seq", "non-finite", "encoding-lossy", "compact-output", "indent", "tab",
		     "sort-keys", "ascii-output", "color-output", "monochrome-output", "raw-output",
		     "join-output", "raw-output0", "unbuffered", "with", "where", "path-out", "stream", "stream-errors", "canonical-jcs":
			return true
		}
	case .Csv:
		switch long {
		case "delimiter", "comment", "no-header", "infer", "ragged", "lazy-quotes", "encoding-lossy",
		     "out-delimiter", "out-comment", "out-no-header", "crlf", "grow-header", "facts":
			return true
		}
	case .Yaml:
		switch long {
		case "yaml-schema", "encoding-lossy", "compact-output", "indent", "tab", "sort-keys", "ascii-output", "facts":
			return true
		}
	case .Xml:
		switch long {
		case "xml-arrays", "with-attrs", "xinclude", "xinclude-base", "unread-entities", "infer", "root", "xml-mixed", "encoding-lossy", "compact-output", "indent", "tab", "sort-keys", "ascii-output", "facts", "where", "path-out":
			return true
		}
	case .Html:
		switch long {
		case "with-attrs", "infer", "facts", "encoding-lossy", "compact-output", "indent", "tab", "sort-keys", "ascii-output", "where", "path-out":
			return true
		}
	case .Toml:
		switch long {
		case "indent", "tab", "compact-output", "sort-keys", "ascii-output", "encoding-lossy", "facts":
			return true
		}
	case .Dotenv, .Ini, .Hcl:
		switch long {
		case "indent", "tab", "compact-output", "sort-keys", "ascii-output", "encoding-lossy", "facts":
			return true
		}
	case .Cbor, .Msgpack:
		switch long {
		case "facts", "where", "path-out":
			return true
		}
	case .Columnar:
		switch long {
		case "facts":
			return true
		}
	case .Sheet:
		switch long {
		case "sheet", "defined-name", "out-sheet", "all-sheets", "header-row", "table", "range", "overwrite-formulas", "skip-hidden-sheets", "skip-hidden-rows", "skip-hidden-cols", "fill-merged", "xlsx-freeze-header", "xlsx-autofilter", "xlsx-auto-width", "xlsx-shared-strings", "no-header", "out-no-header":
			return true
		}
	case .None, .Sql, .Jsonpath, .Xpath, .Css:
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
write_format_topic :: proc(w: io.Writer, topic: Help_Topic, width: int) -> bool {
	head := ""
	#partial switch topic {
	case .Json:     head = "JSON / JSONC / JSON5 / NDJSON / JCS input and output\n"
	case .Csv:      head = "CSV / TSV / plain delimited input and output\n"
	case .Yaml:     head = "YAML 1.2 input and output (merge keys via --from yaml:merge or --yaml-schema 1.1)\n"
	case .Xml:      head = "XML 1.0 input and output\n"
	case .Html:     head = "HTML5 input and output\n"
	case .Toml:     head = "TOML 1.0 / 1.1 input and output\n"
	case .Dotenv:   head = "dotenv (.env) key-value input and output\n"
	case .Ini:      head = "INI (.ini / .cfg) section/key-value input and output\n"
	case .Hcl:      head = "HCL2 / Terraform (.hcl / .tf / .tfvars) input and output\n"
	case .Cbor:     head = "CBOR (RFC 8949: cbor, cbor:preferred, cbor:deterministic, cbor:length_first) binary input and output\n"
	case .Msgpack:  head = "MessagePack (msgpack, msgpack:compact) binary input and output\n"
	case .Columnar: head = "Parquet / Arrow IPC input and output\n"
	case .Sheet:    head = "XLSX / ODS (and XLSM) spreadsheet input and output\n"
	}
	if head == "" { return true }
	if !write_wrapped_lines(w, head, width) { return false }
	col := min(30, max(20, width / 2))
	for g in Root_Help_Group {
		any_in_group := false
		for f in COMP_FLAGS {
			if (.Root in f.scopes || .Edit in f.scopes) && !f.hidden && topic_flag_relevant(topic, f.long) && root_flag_group(f) == g {
				any_in_group = true
				break
			}
		}
		if !any_in_group { continue }
		if _, err := io.write_string(w, ROOT_GROUP_TITLES[g]); err != .None { return false }
		for f in COMP_FLAGS {
			if (.Root not_in f.scopes && .Edit not_in f.scopes) || f.hidden || !topic_flag_relevant(topic, f.long) || root_flag_group(f) != g { continue }
			if !write_flag_row(w, f, col, width, .Root) { return false }
		}
	}
	return write_wrapped_lines(w, "Note: per-format options are accepted by query, check, fmt, edit, and diff where applicable; run 'stury <subcommand> --help' for the full list.\n", width)
}

@(private = "file", optimization_mode = "favor_size")
write_cmd_table :: proc(w: io.Writer, heading: string, cmds: []Comp_Cmd, width: int) -> bool {
	if _, err := io.write_string(w, heading); err != .None {
		return false
	}
	col :: 16
	for c in cmds {
		if _, err := io.write_string(w, "  "); err != .None { return false }
		if _, err := io.write_string(w, c.name); err != .None { return false }
		lhs_len := 2 + len(c.name)
		if lhs_len + 2 <= col {
			if !write_spaces(w, col - lhs_len) { return false }
		} else {
			if err := io.write_byte(w, '\n'); err != .None { return false }
			if !write_spaces(w, col) { return false }
		}
		if !write_wrapped(w, c.desc, col, col, width) { return false }
		if err := io.write_byte(w, '\n'); err != .None { return false }
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
write_concise_root_flags :: proc(w: io.Writer, width: int) -> bool {
	col := min(30, max(20, width / 2))
	if _, err := io.write_string(w, "Common options:\n"); err != .None { return false }
	for f in COMP_FLAGS {
		if .Root not_in f.scopes || f.hidden { continue }
		switch f.long {
		case "from", "to", "compact-output", "raw-output", "slurp", "null-input", "raw-input",
		     "from-file", "sql", "jsonpath", "xpath", "css", "repl", "follow", "each",
		     "where", "explain", "sort-keys", "color-output", "monochrome-output",
		     "exit-status", "threads", "version", "help":
			if !write_flag_row(w, f, col, width, .Root) { return false }
		}
	}
	return true
}

@(optimization_mode = "favor_size")
write_help :: proc(w: io.Writer, cmd: Command, short := false, schema_verb := Schema_Verb.None, width := 0, use_tty := false, topic := Help_Topic.None, concise := false) -> bool {
	if short {
		#partial switch cmd {
		case .Check:
			SHORT_CHECK :: "Usage: stury check [options] [file...]\nPass files/directories, pipe input, or use '-' to read from stdin.\nRun 'stury check --help' for all options.\n"
			_, err := io.write_string(w, SHORT_CHECK)
			return err == .None
		case .Schema:
			if schema_verb == .Check {
				SHORT_SCHEMA_CHECK :: "Usage: stury schema check [options] [file...]\nPass files/directories, pipe input, or use '-' to read from stdin.\nRun 'stury schema check --help' for all options.\n"
				_, err := io.write_string(w, SHORT_SCHEMA_CHECK)
				return err == .None
			}
			if schema_verb == .Infer {
				SHORT_SCHEMA_INFER :: "Usage: stury schema infer [options] [file...]\nPass files/directories, pipe input, or use '-' to read from stdin.\nRun 'stury schema infer --help' for all options.\n"
				_, err := io.write_string(w, SHORT_SCHEMA_INFER)
				return err == .None
			}
		case .Fmt:
			SHORT_FMT :: "Usage: stury fmt [options] [file...]\nPass files/directories, pipe input, or use '-' to read from stdin.\nRun 'stury fmt --help' for all options.\n"
			_, err := io.write_string(w, SHORT_FMT)
			return err == .None
		}
		SHORT_HELP :: "stury - data processor [" + VERSION + "]\nUsage: stury [options] <jq filter> [file...]\nUse stury --help or stury help <subcommand>.\n"
		_, err := io.write_string(w, SHORT_HELP)
		return err == .None
	}
	eff_w := resolve_help_width(width, use_tty)
	switch cmd {
	case .Check:
		if !write_wrapped_lines(w, HELP_CHECK_HEAD, eff_w) { return false }
		if !write_scope_flags(w, .Check, eff_w) { return false }
		return write_wrapped_lines(w, HELP_CHECK_FOOT, eff_w)
	case .Fmt:
		if !write_wrapped_lines(w, HELP_FMT_HEAD, eff_w) { return false }
		return write_scope_flags(w, .Fmt, eff_w)
	case .Edit:
		if !write_wrapped_lines(w, HELP_EDIT_HEAD, eff_w) { return false }
		if !write_scope_flags(w, .Edit, eff_w) { return false }
		return write_wrapped_lines(w, HELP_EDIT_FOOT, eff_w)
	case .Diff:
		if !write_wrapped_lines(w, HELP_DIFF_HEAD, eff_w) { return false }
		if !write_scope_flags(w, .Diff, eff_w) { return false }
		return write_wrapped_lines(w, HELP_DIFF_FOOT, eff_w)
	case .Inspect:
		if !write_wrapped_lines(w, HELP_INSPECT_HEAD, eff_w) { return false }
		return write_scope_flags(w, .Inspect, eff_w)
	case .Completions:
		return write_wrapped_lines(w, HELP_COMPLETIONS, eff_w)
	case .Config:
		if !write_wrapped_lines(w, HELP_CONFIG_HEAD, eff_w) { return false }
		return write_scope_flags(w, .Config, eff_w)
	case .Serve:
		if !write_wrapped_lines(w, HELP_SERVE_HEAD, eff_w) { return false }
		if !write_scope_flags(w, .Serve, eff_w) { return false }
		return write_wrapped_lines(w, HELP_SERVE_FOOT, eff_w)
	case .Schema:
		switch schema_verb {
		case .None:
			if !write_wrapped_lines(w, "Usage: stury schema <infer|sample|odin|check|diff> [options] ...\n", eff_w) { return false }
			if !write_cmd_table(w, "Subcommands:\n", COMP_SCHEMA_VERBS[:], eff_w) { return false }
			return write_wrapped_lines(w, "Use stury help schema <subcommand> or stury schema <subcommand> --help.\n", eff_w)
		case .Infer:
			if !write_wrapped_lines(w, HELP_SCHEMA_INFER_HEAD, eff_w) { return false }
			if !write_scope_flags(w, .Infer, eff_w) { return false }
			return write_wrapped_lines(w, HELP_CSV_NOTE, eff_w)
		case .Sample:
			if !write_wrapped_lines(w, HELP_SCHEMA_SAMPLE_HEAD, eff_w) { return false }
			return write_scope_flags(w, .Sample, eff_w)
		case .Odin:
			if !write_wrapped_lines(w, HELP_SCHEMA_ODIN_HEAD, eff_w) { return false }
			return write_scope_flags(w, .Odin, eff_w)
		case .Check:
			if !write_wrapped_lines(w, "Alias of 'stury check'.\n", eff_w) { return false }
			if !write_wrapped_lines(w, HELP_CHECK_HEAD, eff_w) { return false }
			if !write_scope_flags(w, .Check, eff_w) { return false }
			return write_wrapped_lines(w, HELP_CHECK_FOOT, eff_w)
		case .Diff:
			if !write_wrapped_lines(w, HELP_SCHEMA_DIFF_HEAD, eff_w) { return false }
			if !write_scope_flags(w, .Schema_Diff, eff_w) { return false }
			return write_wrapped_lines(w, HELP_SCHEMA_DIFF_FOOT, eff_w)
		}
	case .Run:
		switch topic {
		case .None:
		case .Sql:      return write_wrapped_lines(w, HELP_SQL, eff_w)
		case .Jsonpath: return write_wrapped_lines(w, HELP_JSONPATH, eff_w)
		case .Xpath:    return write_wrapped_lines(w, HELP_XPATH, eff_w)
		case .Css:      return write_wrapped_lines(w, HELP_CSS, eff_w)
		case .Json, .Csv, .Yaml, .Xml, .Html, .Toml, .Dotenv, .Ini, .Hcl, .Cbor, .Msgpack, .Columnar, .Sheet:
			return write_format_topic(w, topic, eff_w)
		}
		if !write_wrapped_lines(w, HELP_MAIN_HEAD, eff_w) { return false }
		if !write_cmd_table(w, "Subcommands:\n", COMP_SUBCOMMANDS[:], eff_w) { return false }
		if concise {
			if !write_concise_root_flags(w, eff_w) { return false }
			return write_wrapped_lines(w, "Run 'stury --help' for all options, or 'stury help <subcommand|topic>' for focused help.\n", eff_w)
		}
		if !write_scope_flags(w, .Root, eff_w) { return false }
		return write_wrapped_lines(w, HELP_MAIN_FOOT, eff_w)
	}
	return true
}

@(private = "file")
HELP_MAIN_HEAD :: "stury - JSON, JSONC, JSON5, TOML, dotenv, INI, HCL, XML, CSV/TSV, CBOR, YAML, HTML, MessagePack, Arrow, Parquet, XLSX, and ODS processor [version " + VERSION + "]\n" +
`Usage:  stury [options] <jq filter> [file...]
        stury --repl [options] [file...]
        stury --sql [options] <sql> [file...]
        stury --jsonpath [options] <jsonpath> [file...]
        stury --xpath [options] <xpath> [file...]
        stury --css [options] <selector> [file...]
        stury <subcommand> [options] ...
        stury help [subcommand]
        stury help <sql|jsonpath|xpath|css>
        stury help <json|csv|yaml|xml|html|toml|columnar|sheet>
        stury help <dotenv|ini|hcl|cbor|msgpack>
        stury help schema <infer|sample|odin|check|diff>
`

@(private = "file")
HELP_MAIN_FOOT :: `Notes:
  --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
  CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
`

@(private = "file")
HELP_CHECK_HEAD :: `Usage: stury check [options] [file...]
       stury check --filter <expr> [--jsonpath|--sql] --schema <file>
       stury check --filter -f FILTER_FILE [--jsonpath|--sql] --schema FILE
       stury check -f --filter FILTER_FILE [--jsonpath|--sql] --schema FILE
`

@(private = "file")
HELP_CHECK_FOOT :: `Notes:
  --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
  CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
  With -f / --from-file (--filter -f FILE or -f --filter FILE), --filter reads the filter from a file (or - for stdin).
`

@(private = "file")
HELP_FMT_HEAD :: "Usage: stury fmt [options] [file...]\n"

@(private = "file")
HELP_EDIT_HEAD :: `Usage: stury edit [options] <jq filter> [file...]
       stury edit [options] --patch <file> | --merge-patch <file> [file...]
`

@(private = "file")
HELP_EDIT_FOOT :: `Notes:
  On multi-document streams (YAML '---', concatenated JSON), edit runs per document and refuses if any document yields != 1 output.
  Pass --edit-docs N (or A-B,C) to edit only selected 0-based documents while leaving others byte-for-byte untouched, or --edit-docs all to allow dropping/expanding documents.
  Use date("...") in jq filters to construct native TOML date/time literals.
`

@(private = "file")
HELP_DIFF_HEAD :: `Usage: stury diff [options] <old> <new>
       stury schema diff [--compat backward|forward|full] [--allow-unknown] <old> <new>   (schema compatibility)
       stury diff --old-schema <file> --new-schema <file> [options]
`

@(private = "file")
HELP_DIFF_FOOT :: "Note: --old-schema/--new-schema (and 'stury schema diff') accept JSON Schema, SQL DDL (.sql/.ddl), XSD (.xsd), and DTD (.dtd). Use --report ndjson for machine-readable (NDJSON) diff output.\n"

@(private = "file")
HELP_INSPECT_HEAD :: `Usage: stury inspect [options] [file...]
Inspect schema and metadata of any supported format (Parquet, Arrow, XLSX, ODS, CSV/TSV without full decode; JSON, YAML, TOML, XML, HTML, CBOR, MessagePack, dotenv, INI, HCL structural summary).
`

@(private = "file")
HELP_SCHEMA_INFER_HEAD :: "Usage: stury schema infer [options] [file...]\n"

@(private = "file")
HELP_CSV_NOTE :: "Note: CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.\n"

@(private = "file")
HELP_SCHEMA_SAMPLE_HEAD :: "Usage: stury schema sample [options] <schema>\n"

@(private = "file")
HELP_SCHEMA_ODIN_HEAD :: "Usage: stury schema odin [options] <schema>\n"

@(private = "file")
HELP_SCHEMA_DIFF_HEAD :: `Usage: stury schema diff [options] <old> <new>
       stury schema diff [options] --old-schema <file> --new-schema <file>
`

@(private = "file")
HELP_SCHEMA_DIFF_FOOT :: "Note: Accepts JSON Schema, SQL DDL (.sql/.ddl), XSD (.xsd), and DTD (.dtd).\n"

@(private = "file")
HELP_COMPLETIONS :: `Usage: stury completions <bash|zsh|fish>
Generate shell completion scripts to stdout.
Examples:
  stury completions bash > ~/.local/share/bash-completion/completions/stury
  stury completions zsh  > "${fpath[1]}/_stury"
  stury completions fish > ~/.config/fish/completions/stury.fish
`

@(private = "file")
HELP_CONFIG_HEAD :: `Usage: stury config [--check|--json] [options]
       stury config schema [-o <file>]
       stury config init [-o <file>]
Print, validate, initialize, or export the JSON Schema for stury.toml / .stury.toml.
`

@(private = "file")
HELP_SERVE_HEAD :: `Usage: stury serve --socket <path> [options]
       stury serve --stdio [options]
Run a persistent line-delimited JSON (NDJSON) server over a local Unix domain socket (Unix), named pipe (Windows), or stdin/stdout (--stdio).
On Windows, --socket accepts \\.\pipe\<name> directly or normalizes a plain name/path (e.g. stury.sock) to \\.\pipe\<name>.
`

@(private = "file")
HELP_SERVE_FOOT :: `
Protocol (1 UTF-8 JSON object per line):
  Ops: ping, stats, compile, query, check, convert, fmt, edit, diff, inspect
  Req: {"id":1,"op":"query","lang":"jq","filter":".a","data":{"a":42}}
       {"id":2,"op":"query","key":"<compiled-key>","data":{"a":42}}
  Res: {"id":1,"ok":true,"results":[42],"cached":false}
  Err: {"id":1,"ok":false,"error":{"code":"PARSE_ERROR","message":"..."}}

Note: Socket mode binds owner-only (0600 on Unix; current-user DACL + PIPE_REJECT_REMOTE_CLIENTS on Windows)
  and denies file paths, jq imports, and external $ref loads unless --allow-files is passed.
  See docs/cli.md for full schema.
`

@(private = "file")
HELP_SQL :: `Usage: stury --sql [options] <sql> [file...]
Run stateless SQL queries over JSON, NDJSON, CSV/TSV, Parquet, Arrow, XLSX/ODS,
YAML, TOML, dotenv, INI, HCL, XML, HTML, CBOR, and MessagePack inputs.

Tables & bindings:
  _ or input        Default input table (array of rows or record stream)
  'path/to/file'    Load another file as a table (disable with --no-file-refs)
  --with NAME=PATH  Bind a named table for JOINs and CTEs

Key options:
  --null-missing-columns  Treat missing SQL columns as NULL instead of an error
  --infer           Infer numeric/boolean/null types in CSV/TSV/XML/HTML
  --to <fmt>        Output as json, ndjson, csv, tsv, table, markdown, parquet
  --where           Annotate each row with source location (record fallback)
  --path-out <d>    Emit origin paths in jq, jsonpath, xpath, or css dialect
  --arg / --argjson Bind $name parameters in SQL expressions
  -f, --from-file   Read the SQL query from a file

Examples:
  stury --sql 'SELECT id, name FROM _ WHERE active = true' users.ndjson
  stury --sql --to table 'SELECT k, count(*) AS n FROM _ GROUP BY k' data.csv
`

@(private = "file")
HELP_JSONPATH :: `Usage: stury --jsonpath [options] <jsonpath> [file...]
Evaluate RFC 9535 JSONPath queries across any supported structured data format.

Syntax highlights:
  $.a.b, $['a']     Child member selection
  $[0], $[0:5:2]    Array index and slice selection
  $[*], $..name     Wildcard and recursive descendant search
  $[?@.price < 10]  Filter expressions with length(), count(), match(), search()

Key options:
  --from / --to     Select input and output formats (or table / markdown)
  -r, --raw-output  Print matched strings without JSON quotes
  --where           Annotate each matched value with its source location
  --path-out <d>    Emit matched paths in jq, jsonpath, xpath, or css dialect
  -f, --from-file   Read the JSONPath expression from a file

Examples:
  stury --jsonpath '$.items[?@.stock > 0].name' -r catalog.json
  stury --jsonpath '$..email' config.yaml
`

@(private = "file")
HELP_XPATH :: `Usage: stury --xpath [options] <xpath> [file...]
Evaluate W3C XPath 1.0 expressions over XML and HTML documents.

Syntax highlights:
  /root/item        Absolute and relative location paths
  //a[@href]        Descendant axis and attribute predicates
  string(.), text() Node-set, string, number, and boolean functions
  ns:elem           Prefixed names bound with --xpath-ns PREFIX=URI

Key options:
  --xpath-ns P=URI  Bind XML namespace prefix for XPath name tests (repeatable)
  --from xml|html   Force XML or HTML parsing for stdin
  -r, --raw-output  Output matched text without JSON quotes
  --where           Annotate each matched value with its source location
  --path-out <d>    Emit matched paths in jq, jsonpath, xpath, or css dialect
  --to <fmt>        Format results as json, csv, table, markdown, xml, etc.

Examples:
  stury --xpath '//item[@active="true"]/name/text()' -r catalog.xml
  stury --xpath --xpath-ns a=http://www.w3.org/2005/Atom '//a:title' feed.xml
`

@(private = "file")
HELP_CSS :: `Usage: stury --css [options] <selector> [file...]
Query HTML and XML documents with CSS selectors and optional display functions.

Syntax highlights:
  div.card > a      Type, class, ID, attribute, and combinator selectors
  li:nth-child(2n)  Structural and state pseudo-classes (:first-child, :not())
  a attr{href}      Display functions: text{}, attr{name}, json{}, html{}

Key options:
  --from html|xml   Force HTML or XML parsing for stdin
  -r, --raw-output  Output extracted strings without JSON quotes
  --where           Annotate each matched value with its source location
  --path-out <d>    Emit matched paths in jq, jsonpath, xpath, or css dialect
  --to <fmt>        Format results as json, ndjson, csv, table, markdown, etc.
  -f, --from-file   Read the CSS selector from a file

Examples:
  stury --css 'article h2 text{}' -r page.html
  stury --css 'a[href] attr{href}' -r index.html
`
