package cli

import "core:fmt"
import "core:io"
import "core:strconv"
import "core:strings"
import "stury:engine"

@(private = "file", optimization_mode = "favor_size")
flag_value_hint :: proc "contextless" (f: Comp_Flag) -> string {
	if f.hint != "" {
		return f.hint
	}
	switch f.val {
	case .None:                            return ""
	case .File:                            return "<file>"
	case .Dir:                             return "<dir>"
	case .Format_In, .Format_Out, .Report: return "<fmt>"
	case .Compat, .Xml_Arrays:             return "<mode>"
	case .Xml_Mixed:                       return "<reject|allow>"
	case .Yaml_Schema, .Out_Yaml_Schema:   return "<schema>"
	case .Dups:                            return "<policy>"
	case .Schema_Draft:                    return "<draft>"
	case .Compress, .Decompress:           return "<codec>"
	case .Encoding:                        return "<enc>"
	case .Path_Out:                        return "<dialect>"
	case .Sq_Shadowing:                    return "<mode>"
	case .Pair_Any:                        return "<k> <v>"
	case .Pair_File:                       return "<k> <file>"
	case .Any:                             return "<val>"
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

@(private = "file", optimization_mode = "favor_size")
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
write_wrapped :: proc(w: io.Writer, text: string, indent, width: int) -> bool {
	col := indent
	s := text
	for len(s) > 0 {
		for len(s) > 0 && s[0] == ' ' { s = s[1:] }
		if len(s) == 0 { break }
		end := 0
		for end < len(s) && s[end] != ' ' { end += 1 }
		word := s[:end]
		s = s[end:]
		if col > indent {
			if col + 1 + len(word) > width {
				if err := io.write_byte(w, '\n'); err != .None { return false }
				if !write_spaces(w, indent) { return false }
				col = indent
			} else {
				if err := io.write_byte(w, ' '); err != .None { return false }
				col += 1
			}
		}
		if _, err := io.write_string(w, word); err != .None { return false }
		col += len(word)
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
			if !write_wrapped(w, line[indent:], indent, width) { return false }
		}
		if has_nl {
			if err := io.write_byte(w, '\n'); err != .None { return false }
		}
	}
	return true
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
	.Db         = "Store (db):\n",
	.General    = "General:\n",
}

@(private = "file", optimization_mode = "favor_size")
write_table_row :: proc(w: io.Writer, lhs, desc: string, col, width: int) -> bool {
	if _, err := io.write_string(w, lhs); err != .None { return false }
	if len(lhs) + 2 <= col {
		if !write_spaces(w, col - len(lhs)) { return false }
	} else {
		if err := io.write_byte(w, '\n'); err != .None { return false }
		if !write_spaces(w, col) { return false }
	}
	if !write_wrapped(w, desc, col, width) { return false }
	return io.write_byte(w, '\n') == .None
}

@(private = "file", optimization_mode = "favor_size")
write_flag_row :: proc(w: io.Writer, f: Comp_Flag, col, width: int) -> bool {
	if f.long == "" { return true }
	buf: [64]u8
	vh := flag_value_hint(f)
	sep := " " if vh != "" else ""
	lhs: string
	if f.short != "" {
		lhs = fmt.bprintf(buf[:], "  -%s, --%s%s%s", f.short, f.long, sep, vh)
	} else {
		lhs = fmt.bprintf(buf[:], "      --%s%s%s", f.long, sep, vh)
	}
	return write_table_row(w, lhs, f.desc, col, width)
}

@(private = "file", optimization_mode = "favor_size")
write_scope_flags :: proc(w: io.Writer, scope: Comp_Scope, width: int, topic := Help_Topic.None) -> bool {
	col := min(30, max(20, width / 2))
	for g in Root_Help_Group {
		wrote_head := false
		for f in COMP_FLAGS {
			if f.hidden || f.group != g { continue }
			if topic != .None {
				if !topic_flag_relevant(topic, f.long) { continue }
			} else if scope not_in f.scopes {
				continue
			}
			if !wrote_head {
				if _, err := io.write_string(w, ROOT_GROUP_TITLES[g]); err != .None { return false }
				wrote_head = true
			}
			if !write_flag_row(w, f, col, width) { return false }
		}
	}
	return true
}

@(private = "file", optimization_mode = "favor_size")
topic_flag_relevant :: proc "contextless" (topic: Help_Topic, long: string) -> bool {
	switch long {
	case "from", "to", "output", "dups", "config", "no-config", "decompress", "zstd-dict", "encoding",
	     "glob", "files-from", "no-ignore", "compress", "compress-level",
	     "where", "path-out",
	     "threads", "max-depth", "max-memory", "max-nodes", "expansion-limit", "help":
		return true
	case "encoding-lossy":
		return topic in (bit_set[Help_Topic]{.Json, .Csv, .Yaml, .Xml, .Html, .Toml, .Dotenv, .Ini, .Hcl, .Properties, .Lua})
	case "compact-output", "indent", "tab", "sort-keys", "ascii-output":
		return topic in (bit_set[Help_Topic]{.Json, .Yaml, .Xml, .Html, .Toml, .Dotenv, .Ini, .Hcl, .Properties, .Lua})
	case "facts":
		return topic in (bit_set[Help_Topic]{.Csv, .Yaml, .Xml, .Html, .Toml, .Dotenv, .Ini, .Hcl, .Properties, .Lua, .Cbor, .Msgpack, .Columnar, .Bstury})
	}
	#partial switch topic {
	case .Json:
		switch long {
		case "seq", "non-finite", "color-output", "monochrome-output", "raw-output",
		     "join-output", "raw-output0", "unbuffered", "with", "stream", "stream-errors", "canonical-jcs", "warn":
			return true
		}
	case .Csv:
		switch long {
		case "delimiter", "comment", "no-header", "infer", "ragged", "lazy-quotes",
		     "out-delimiter", "out-comment", "out-no-header", "crlf", "grow-header":
			return true
		}
	case .Yaml:
		return long == "yaml-schema" || long == "out-yaml-schema"
	case .Xml:
		switch long {
		case "xml-arrays", "with-attrs", "xinclude", "xinclude-base", "unread-entities", "infer", "root", "xml-mixed":
			return true
		}
	case .Html:
		return long == "with-attrs" || long == "infer"
	case .Sheet:
		switch long {
		case "out-sheet", "all-sheets", "header-row", "overwrite-formulas", "skip-hidden-sheets", "skip-hidden-rows", "skip-hidden-cols", "fill-merged", "xlsx-freeze-header", "xlsx-autofilter", "xlsx-auto-width", "xlsx-shared-strings", "no-header", "out-no-header":
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
write_format_topic :: proc(w: io.Writer, topic: Help_Topic, width: int) -> bool {
	head := ""
	#partial switch topic {
	case .Json:     head = "JSON / JSONC / JSON5 / NDJSON / JSON-seq / JCS input and output\n"
	case .Csv:      head = "CSV / TSV / plain delimited input and output\n"
	case .Yaml:     head = "YAML 1.2 input and output (merge keys via --from yaml:merge or --yaml-schema 1.1)\n"
	case .Xml:      head = "XML 1.0 input and output\n"
	case .Html:     head = "HTML5 input and output\n"
	case .Toml:     head = "TOML 1.0 / 1.1 input and output\n"
	case .Dotenv:   head = "dotenv (.env) key-value input and output\n"
	case .Ini:      head = "INI (.ini / .cfg) section/key-value input and output\n"
	case .Hcl:        head = "HCL2 / Terraform (.hcl / .tf / .tfvars) input and output\n"
	case .Properties: head = "Java Properties (.properties) key-value input and output\n"
	case .Lua:        head = "Data-only Lua 5.4 (.lua) config table input and output\n"
	case .Cbor:     head = "CBOR (RFC 8949: cbor, cbor:preferred, cbor:deterministic, cbor:length_first) binary input and output\n"
	case .Msgpack:  head = "MessagePack (msgpack, msgpack:compact) binary input and output\n"
	case .Columnar: head = "Parquet / Arrow IPC input and output\n"
	case .Sheet:    head = "XLSX / ODS (and XLSM) spreadsheet input and output\nSelect a sheet, table, range, or defined name per source via path#Sheet, path#table:Name, path#A1:D10, or path#name:Name.\n"
	case .Bstury:   head = "Native .bstury canonical binary container input and output (lossless across all formats; supports internal --compress zstd)\n"
	}
	if head == "" { return true }
	if !write_wrapped_lines(w, head, width) { return false }
	if !write_scope_flags(w, .Root, width, topic) { return false }
	return write_wrapped_lines(w, "Note: per-format options are accepted by query, check, fmt, edit, and diff where applicable; run 'stury <subcommand> --help' for the full list.\n", width)
}

@(private = "file", optimization_mode = "favor_size")
write_formats_topic :: proc(w: io.Writer, width: int) -> bool {
	if !write_wrapped_lines(w, "Input and output formats (--from / --to):\n", width) { return false }
	col := min(24, max(20, width / 2))
	buf: [64]u8
	abuf: [192]u8
	for id in engine.Format_Id {
		e, ok := engine.entry_of_id(id)
		if !ok || e.name == "" { continue }
		lhs := fmt.bprintf(buf[:], "  %s", e.name)
		desc := e.title
		if len(e.aliases) > 0 {
			sb := strings.builder_from_bytes(abuf[:])
			strings.write_string(&sb, e.title)
			strings.write_string(&sb, " (aliases: ")
			first := true
			for al in e.aliases {
				if al == e.name { continue }
				if !first { strings.write_string(&sb, ", ") }
				strings.write_string(&sb, al)
				first = false
			}
			if !first {
				strings.write_byte(&sb, ')')
				desc = strings.to_string(sb)
			}
		}
		if !write_table_row(w, lhs, desc, col, width) { return false }
	}
	if !write_wrapped_lines(w, "\nOutput-only renderers (--to):\n", width) { return false }
	if !write_table_row(w, "  json:jcs", "RFC 8785 canonical JSON (single doc, no trailing newline)", col, width) { return false }
	if !write_table_row(w, "  table", "Aligned terminal table (auto-fits TTY; --max-width N)", col, width) { return false }
	if !write_table_row(w, "  markdown", "GitHub-flavored Markdown pipe table (alias: md)", col, width) { return false }
	return write_wrapped_lines(w, "\nRun 'stury help <format>' (e.g. 'stury help csv') for format-specific flags.\n", width)
}

@(private = "file", optimization_mode = "favor_size")
write_cmd_table :: proc(w: io.Writer, heading: string, cmds: []Comp_Cmd, width: int) -> bool {
	if _, err := io.write_string(w, heading); err != .None { return false }
	buf: [32]u8
	for c in cmds {
		if !write_table_row(w, fmt.bprintf(buf[:], "  %s", c.name), c.desc, 16, width) { return false }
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
		     "from-file", "sq", "sql", "jsonpath", "xpath", "css", "repl", "follow", "each",
		     "where", "explain", "sort-keys", "color-output", "monochrome-output",
		     "exit-status", "threads", "version", "help":
			if !write_flag_row(w, f, col, width) { return false }
		}
	}
	return true
}

@(optimization_mode = "favor_size")
write_help :: proc(w: io.Writer, cmd: Command, short := false, schema_verb := Schema_Verb.None, width := 0, use_tty := false, topic := Help_Topic.None, concise := false, db_action := Db_Action.None) -> bool {
	if short {
		sub := ""
		#partial switch cmd {
		case .Check: sub = "check"
		case .Fmt:   sub = "fmt"
		case .Schema:
			if schema_verb == .Infer {
				sub = "schema infer"
			}
		}
		buf: [256]u8
		msg := "stury - data processor [" + VERSION + "]\nUsage: stury [options] <jq filter> [file...]\nUse stury --help or stury help <subcommand>.\n"
		if sub != "" {
			msg = fmt.bprintf(buf[:], "Usage: stury %s [options] [file...]\nPass files/directories, pipe input, or use '-' to read from stdin.\nRun 'stury %s --help' for all options.\n", sub, sub)
		}
		_, err := io.write_string(w, msg)
		return err == .None
	}
	write_scoped_help :: proc(w: io.Writer, head: string, scope: Comp_Scope, foot: string, width: int) -> bool {
		if !write_wrapped_lines(w, head, width) { return false }
		if !write_scope_flags(w, scope, width) { return false }
		return foot == "" || write_wrapped_lines(w, foot, width)
	}
	eff_w := resolve_help_width(width, use_tty)
	switch cmd {
	case .Check:       return write_scoped_help(w, HELP_CHECK_HEAD, .Check, HELP_CHECK_FOOT, eff_w)
	case .Fmt:         return write_scoped_help(w, HELP_FMT_HEAD, .Fmt, "", eff_w)
	case .Edit:        return write_scoped_help(w, HELP_EDIT_HEAD, .Edit, HELP_EDIT_FOOT, eff_w)
	case .Diff:        return write_scoped_help(w, HELP_DIFF_HEAD, .Diff, HELP_DIFF_FOOT, eff_w)
	case .Merge:       return write_scoped_help(w, HELP_MERGE_HEAD, .Merge, HELP_MERGE_FOOT, eff_w)
	case .Inspect:     return write_scoped_help(w, HELP_INSPECT_HEAD, .Inspect, "", eff_w)
	case .Completions: return write_wrapped_lines(w, HELP_COMPLETIONS, eff_w)
	case .Config:      return write_scoped_help(w, HELP_CONFIG_HEAD, .Config, "", eff_w)
	case .Serve:       return write_scoped_help(w, HELP_SERVE_HEAD, .Serve, HELP_SERVE_FOOT, eff_w)
	case .Db:
		if db_action == .Index {
			if !write_wrapped_lines(w, HELP_DB_INDEX_HEAD, eff_w) { return false }
			if !write_cmd_table(w, "Index actions:\n", COMP_DB_INDEX_ACTIONS[:], eff_w) { return false }
			return write_wrapped_lines(w, HELP_DB_INDEX_FOOT, eff_w)
		}
		if !write_wrapped_lines(w, HELP_DB_HEAD, eff_w) { return false }
		if !write_cmd_table(w, "Actions:\n", COMP_DB_ACTIONS[:], eff_w) { return false }
		if !write_scope_flags(w, .Db, eff_w) { return false }
		return write_wrapped_lines(w, HELP_DB_FOOT, eff_w)
	case .Schema:
		switch schema_verb {
		case .None:
			if !write_wrapped_lines(w, "Usage: stury schema <infer|sample|odin|diff> [options] ...\n", eff_w) { return false }
			if !write_cmd_table(w, "Subcommands:\n", COMP_SCHEMA_VERBS[:], eff_w) { return false }
			return write_wrapped_lines(w, "Use stury help schema <subcommand> or stury schema <subcommand> --help.\n", eff_w)
		case .Infer:  return write_scoped_help(w, HELP_SCHEMA_INFER_HEAD, .Infer, HELP_CSV_NOTE, eff_w)
		case .Sample: return write_scoped_help(w, HELP_SCHEMA_SAMPLE_HEAD, .Sample, "", eff_w)
		case .Odin:   return write_scoped_help(w, HELP_SCHEMA_ODIN_HEAD, .Odin, "", eff_w)
		case .Diff:   return write_scoped_help(w, HELP_SCHEMA_DIFF_HEAD, .Schema_Diff, HELP_SCHEMA_DIFF_FOOT, eff_w)
		}
	case .Run:
		switch topic {
		case .None:
		case .Jq:       return write_wrapped_lines(w, HELP_JQ, eff_w)
		case .Sql:      return write_wrapped_lines(w, HELP_SQL, eff_w)
		case .Sq:       return write_wrapped_lines(w, HELP_SQ, eff_w)
		case .Jsonpath: return write_wrapped_lines(w, HELP_JSONPATH, eff_w)
		case .Xpath:    return write_wrapped_lines(w, HELP_XPATH, eff_w)
		case .Css:      return write_wrapped_lines(w, HELP_CSS, eff_w)
		case .Formats:  return write_formats_topic(w, eff_w)
		case .Table:    return write_wrapped_lines(w, HELP_TABLE, eff_w)
		case .Json, .Csv, .Yaml, .Xml, .Html, .Toml, .Dotenv, .Ini, .Hcl, .Properties, .Lua, .Cbor, .Msgpack, .Columnar, .Sheet, .Bstury:
			return write_format_topic(w, topic, eff_w)
		}
		if !write_wrapped_lines(w, HELP_MAIN_HEAD, eff_w) { return false }
		if !write_cmd_table(w, "Subcommands:\n", COMP_SUBCOMMANDS[:], eff_w) { return false }
		if concise {
			if !write_concise_root_flags(w, eff_w) { return false }
			return write_wrapped_lines(w, "Run 'stury --help' for all options, or 'stury help <subcommand|topic>' for focused help.\nDocs: man stury  |  docs/cli.md\n", eff_w)
		}
		if !write_scope_flags(w, .Root, eff_w) { return false }
		return write_wrapped_lines(w, HELP_MAIN_FOOT, eff_w)
	}
	return true
}

@(private = "file")
HELP_MAIN_HEAD :: "stury - JSON, JSONC, JSON5, TOML, dotenv, INI, HCL, properties, Lua, XML, CSV/TSV, CBOR, YAML, HTML, MessagePack, Arrow, Parquet, XLSX, ODS, and .bstury processor [version " + VERSION + "]\n" +
`Usage:  stury [options] <jq filter> [file...]
        stury --repl [options] [file...]
        stury --sq [options] <sq> [file...]
        stury --sql [options] <sql> [file...]
        stury --jsonpath [options] <jsonpath> [file...]
        stury --xpath [options] <xpath> [file...]
        stury --css [options] <selector> [file...]
        stury <subcommand> [options] ...
        stury help [subcommand]
        stury help <jq|sq|sql|jsonpath|xpath|css>
        stury help <formats|table|markdown>
        stury help <json|csv|yaml|xml|html|toml|columnar|sheet>
        stury help <dotenv|ini|hcl|properties|lua|cbor|msgpack|bstury>
        stury help schema <infer|sample|odin|diff>
        stury help db index
`

@(private = "file")
HELP_CSV_LINE :: "CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.\n"

@(private = "file")
HELP_EXIT_CODES :: `Exit codes:
  0  ok / valid / clean
  1  check/diff/schema findings, or falsy under -e
  2  usage, flag, config, or I/O error
  3  filter / query compile error
  4  no output produced under -e
  5  parse, runtime, or budget error
`

@(private = "file")
HELP_MAIN_FOOT :: `Examples:
  stury '.items[] | .name' data.json
  stury --infer --sql 'SELECT country, COUNT(*) FROM _ GROUP BY country' --to table cities.csv
  stury --sq 'for s in input.services where s.replicas < 2 { yield s.name }' services.yaml
  stury edit -i '.port = 9090' config.toml
  stury check --schema schema.json data.yaml

` + HELP_EXIT_CODES + `
Notes:
  --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
  ` + HELP_CSV_LINE + "Docs: man stury  |  docs/cli.md\n"

@(private = "file")
HELP_CHECK_HEAD :: `Usage: stury check [options] [file...]
       stury check --sq [options] <sq> [file...]
       stury check --filter <expr> [--jsonpath|--sql] --schema <file>
       stury check --filter -f FILTER_FILE [--jsonpath|--sql] --schema FILE
       stury check -f --filter FILTER_FILE [--jsonpath|--sql] --schema FILE
`

@(private = "file")
HELP_CHECK_FOOT :: `Examples:
  stury check data.json
  stury check --schema schema.json data.yaml
  stury check --canonical-jcs payload.json
  stury check --sq 'assert on input.port: input.port > 0' config.toml
  stury check --filter '.user.name' --schema user.schema.json

` + HELP_EXIT_CODES + `
Notes:
  --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
  With -f / --from-file (--filter -f FILE or -f --filter FILE), --filter reads the filter from a file (or - for stdin).
  ` + HELP_CSV_LINE

@(private = "file")
HELP_FMT_HEAD :: "Usage: stury fmt [options] [file...]\n"

@(private = "file")
HELP_EDIT_HEAD :: `Usage: stury edit [options] <jq filter> [file...]
       stury edit --sq [options] <sq> [file...]
       stury edit [options] --patch <file> | --merge-patch <file> [file...]
`

@(private = "file")
HELP_EDIT_FOOT :: `Notes:
  On multi-document streams (YAML '---', concatenated JSON), edit runs per document and refuses if any document yields != 1 output.
  Use date("...") in jq filters to construct native TOML date/time literals.
  Access or edit format facts in jq and sq via .@comment, .@comment_inline, .@style, .@tag, and .&attr (XML/HTML attributes).
  --facts applies to --patch / --merge-patch only; jq and sq edits carry fact changes directly.
`

@(private = "file")
HELP_JQ :: `Usage: stury [options] <jq filter> [file...]

Default jq 1.8.2-compatible filter language across every supported format.
Strict RFC 8259 JSON by default (use --from jsonc/json5 or --non-finite for relaxed input).
Supports standard jq builtins plus date/stats/regex/hash/join extensions, fact access (.@comment, .&attr),
cross-file lookups (--with name=file), and embedded ~sq{...}, ~sql{...}, ~jsonpath{...}, ~xpath{...}, ~css{...}, ~peg{...}.

Common flags:
  -c  compact output              -n  null input
  -r  raw string output           -e  set exit code from output
  -s  slurp inputs into array     -f  read filter from file
  --arg NAME VAL                  --argjson NAME JSON

Examples:
  stury '.services[] | {name, replicas}' services.yaml
  stury -c '.a.b' data.json
  stury --with owners=owners.csv '.items[] | left_join($owners; .team; .team)' items.json

Divergences from jq: see docs/cli.md or 'man stury'.
`

@(private = "file")
HELP_SQ :: `Usage: stury --sq [options] <sq> [file...]
       stury edit --sq [options] <sq> [file...]
       stury check --sq [options] <sq> [file...]

Stury Query (sq) is a readable query, lossless edit, and declarative validation language.

Host bindings:
  input          current record/document
  inputs         slurped array of records (with -s/--slurp)
  args.<name>    CLI --arg / --argjson variables
  sources.<name> auxiliary files loaded via --with name=file or 'source' declarations

Syntax overview:
  for x in input.items where x.n > 0 { order by x.n desc; yield { x.name, n: x.n } }
  group x in input[*] by k = x.team into rows { yield { team: k, total: sum(rows[*].n) } }
  if a == 1 then "one" elif a == 2 then "two" else "other"
  match x { {kind: "err", msg} -> msg, _ -> "ok" }
  update { set input.port = 9090; drop input.debug }
  check  { assert on input.port: input.port > 0 else "port must be positive" }

Notes:
  Under 'stury edit --sq', top-level update statements (set, drop, insert, for, ...) work without wrapping in update { ... }.
  Under 'stury check --sq', shape-only programs, check statements (assert, warn, for, ...), and plain boolean expressions work without wrapping in check { ... }.
  Use -f/--from-file to load an .sq file (auto-selects --sq).
  Use --sq-shadowing-keywords <disabled|warn|enforce|strict-enforce> (or defaults.sq_shadowing_keywords in stury.toml) to configure builtin/keyword shadowing policy.

Examples:
  stury --sq 'for x in input.items where x.n > 0 { yield x.name }' data.json
  stury edit --sq -i 'set input.port = 9090' config.yaml
  stury check --sq 'assert on input.port: input.port > 0' config.toml
`

@(private = "file")
HELP_TABLE :: `Usage: stury --to table [options] [filter] [file...]
       stury --to markdown [options] [filter] [file...]
       stury fmt --to table|markdown [options] [file...]

Output-only human-readable renderers:
  table         aligned terminal table (auto-fits TTY width; override with
                --max-width N; --out-no-header omits header)
  markdown (md) GitHub-flavored Markdown pipe table (width-cappable via
                --max-width N)

A single object renders as a two-column key/value table; arrays or streams of objects render one column per field.
`

@(private = "file")
HELP_DIFF_HEAD :: `Usage: stury diff [options] <old> <new>
       stury schema diff [--compat backward|forward|full] [--allow-unknown] <old> <new>   (schema compatibility)
`

@(private = "file")
HELP_DIFF_FOOT :: "Note: 'stury schema diff' accepts JSON Schema, SQL DDL (.sql/.ddl), XSD (.xsd), and DTD (.dtd). Use --report json for machine-readable diff output.\n"

@(private = "file")
HELP_MERGE_HEAD :: `Usage: stury merge [options] <base> <ours> <theirs>
       stury merge --git %O %A %B [--marker-size %L] [--target-path %P]
       stury merge --install-git

Syntax- and schema-aware 3-way structural merge across structured formats.
Preserves untouched bytes and comments, supports keyed arrays (--key or stury.toml merge_keys),
validates post-merge invariants (--schema), and falls back to line-based diff3 on parse errors.
`

@(private = "file")
HELP_MERGE_FOOT :: `Exit codes:
  0  clean merge (or --install-git)
  1  merge conflict or post-merge schema violation (markers written to output / %A)
  2  usage or config error
  5  parse error with --no-fallback or I/O error

Example Git setup (see 'stury merge --install-git'):
  git config merge.stury.driver "stury merge --git %O %A %B --marker-size %L --target-path %P"
`

@(private = "file")
HELP_INSPECT_HEAD :: `Usage: stury inspect [options] [file...]
Inspect schema and metadata of any supported format (Parquet, Arrow, XLSX, ODS, .bstury, CSV/TSV without full decode; JSON, YAML, TOML, XML, HTML, CBOR, MessagePack, dotenv, INI, HCL, properties, Lua structural summary).
`

@(private = "file")
HELP_SCHEMA_INFER_HEAD :: "Usage: stury schema infer [options] [file...]\n"

@(private = "file")
HELP_CSV_NOTE :: "Note: " + HELP_CSV_LINE

@(private = "file")
HELP_SCHEMA_SAMPLE_HEAD :: "Usage: stury schema sample [options] <schema>\n"

@(private = "file")
HELP_SCHEMA_ODIN_HEAD :: "Usage: stury schema odin [options] <schema>\n"

@(private = "file")
HELP_SCHEMA_DIFF_HEAD :: "Usage: stury schema diff [options] <old> <new>\n"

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
HELP_CONFIG_HEAD :: `Usage: stury config [--check|--to json] [options]
       stury config schema [-o <file>]
Print, validate, or export the JSON Schema for stury.toml.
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
  Ops: ping, stats, compile, query, check, fmt, edit, diff, inspect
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
YAML, TOML, dotenv, INI, HCL, properties, Lua, XML, HTML, CBOR, MessagePack, and .bstury inputs.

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

@(private = "file")
HELP_DB_HEAD :: `Usage: stury db <action> [options] ...
       stury db init    <store>
       stury db put     <store> <path> [input|-] [--from <fmt>] [--alias <name>] [--tag <t>] [--keep-raw|--no-keep-raw] [--infer]
       stury db get     <store> <path|alias> [--to <fmt>] [-o <file>]
       stury db edit    <store> <path|alias> [--sq] [-f] <expr|file>
       stury db rm      <store> <path|alias>
       stury db mv      <store> <old> <new> [--alias <name>]
       stury db ls      <store> [--prefix <p>] [-g <glob>] [--to <fmt>]
       stury db stat    <store> [path|alias] [--to <fmt>]
       stury db compact <store> [--to <fmt>]
       stury db sync    <store> <dir> [-g <glob>] [--delete] [--force] [--infer] [--no-ignore] [--keep-raw|--no-keep-raw]
       stury db export  <store> <dir> [--changed]
       stury db index   <add|rm|ls> <store> ...
       stury db query   <store> [--sql|--sq|--file <ref>|-g <glob>] [-f] <query|file> [--to <fmt>] [-r]
       stury db search  <store> <query> [--limit N] [-g <glob>] [--keys-only|--values-only] [--to <fmt>]
Directory-backed indexed multi-format filestore (.stdb/).
`

@(private = "file")
HELP_DB_FOOT :: `Examples:
  stury db init my.stdb
  stury db put my.stdb services/auth.yaml auth.yaml --tag prod
  stury db get my.stdb auth --to yaml -S
  stury db sync my.stdb ./configs -g '*.yaml' -g '*.csv' --infer
  stury db export my.stdb ./out --changed
  stury db index add my.stdb idx_user_id --file users --path id --unique
  stury db query my.stdb --sql 'SELECT u.name, e.kind FROM events e JOIN users u ON e.user_id = u.id'
  stury db query my.stdb --sq 'for e in sources.events { join u in sources.users on e.user_id == u.id; yield { u.name, e.kind } }'
  stury db query my.stdb -g 'services/*.yaml' '{file: input_filename, port: .port}'
  stury db search my.stdb timout --limit 10 --to table
  stury db edit my.stdb auth '.port = 9090'
  stury db ls my.stdb --prefix services/ --to table
  stury db compact my.stdb

` + HELP_EXIT_CODES + `
Notes:
  -o/--output writes output atomically to a file on get, ls, stat, compact, sync, export, index ls, query, and search
  (target paths inside <store> or an export target directory are rejected).
  Run 'stury help db index' for index management details.
`

@(private = "file")
HELP_DB_INDEX_HEAD :: `Usage: stury db index add <store> <name> --file <path|alias> --path <col_or_ptr> [--unique]
       stury db index rm  <store> <name>
       stury db index ls  <store> [--to table|json]
Manage persistent equality hash indexes accelerating SQL and sq joins.
`

@(private = "file")
HELP_DB_INDEX_FOOT :: `Options:
  --file <path|alias>   Target stored file (required for add)
  --path <col_or_ptr>   Plain column name (e.g. id) or RFC 6901 JSON Pointer (e.g. /meta/owner)
  --unique              Refuse duplicate non-null/non-absent keys on index add, put, edit, and sync

Examples:
  stury db index add my.stdb idx_users_id --file users --path id --unique
  stury db index add my.stdb idx_owner --file services/auth.yaml --path /meta/owner
  stury db index ls my.stdb --to table
  stury db index rm my.stdb idx_owner
`
