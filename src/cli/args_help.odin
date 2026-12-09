package cli

import "core:fmt"
import "core:io"

write_version :: proc(w: io.Writer) -> bool {
	_, err := io.write_string(w, VERSION_LINE)
	return err == .None
}

@(private = "file")
flag_value_hint :: proc "contextless" (f: Comp_Flag) -> string {
	switch f.val {
	case .None:         return ""
	case .File:         return "<file>"
	case .Dir:          return "<dir>"
	case .Format_In, .Format_Out: return "<fmt>"
	case .Report:       return "<fmt>"
	case .Compat:       return "<mode>"
	case .Xml_Arrays:   return "<mode>"
	case .Yaml_Schema:  return "<schema>"
	case .Dups:         return "<policy>"
	case .Schema_Draft: return "<draft>"
	case .Compress:     return "<codec>"
	case .Decompress:   return "<codec>"
	case .Encoding:     return "<enc>"
	case .Pair_Any:     return "<k> <v>"
	case .Pair_File:    return "<k> <file>"
	case .Any:
		switch f.long {
		case "indent", "threads", "max-errors", "count", "seed", "sample",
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
		case "filter":     return "<expr>"
		case "redact":     return "</ptr>"
		case "key":        return "<[path=]k>"
		case "package":    return "<name>"
		case "root":       return "<name>"
		case "xpath-ns":   return "<p=uri>"
		}
		return "<val>"
	}
	return ""
}

@(private = "file")
HELP_SPACES :: "                                  "

@(private = "file")
write_scope_flags :: proc(w: io.Writer, scope: Comp_Scope) -> bool {
	if _, err := io.write_string(w, "Options:\n"); err != .None {
		return false
	}
	buf: [64]u8
	for f in COMP_FLAGS {
		if scope not_in f.scopes {
			continue
		}
		vh := flag_value_hint(f)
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
			continue
		}
		if _, err := io.write_string(w, lhs); err != .None {
			return false
		}
		COL :: 34
		pad := COL - len(lhs) if len(lhs) + 2 <= COL else 2
		spaces := HELP_SPACES
		if _, err := io.write_string(w, spaces[:pad]); err != .None {
			return false
		}
		if _, err := io.write_string(w, f.desc); err != .None {
			return false
		}
		if err := io.write_byte(w, '\n'); err != .None {
			return false
		}
	}
	return true
}

@(private = "file")
write_cmd_table :: proc(w: io.Writer, heading: string, cmds: []Comp_Cmd) -> bool {
	if _, err := io.write_string(w, heading); err != .None {
		return false
	}
	for c in cmds {
		if _, err := io.write_string(w, "  "); err != .None { return false }
		if _, err := io.write_string(w, c.name); err != .None { return false }
		pad := 14 - len(c.name) if len(c.name) + 2 <= 14 else 2
		spaces := HELP_SPACES
		if _, err := io.write_string(w, spaces[:pad]); err != .None { return false }
		if _, err := io.write_string(w, c.desc); err != .None { return false }
		if err := io.write_byte(w, '\n'); err != .None { return false }
	}
	return true
}

write_help :: proc(w: io.Writer, cmd: Command, short := false, schema_verb := Schema_Verb.None) -> bool {
	if short {
		SHORT_HELP :: "stury - data processor [" + VERSION + "]\nUsage: stury [options] <jq filter> [file...]\nUse stury --help or stury help <subcommand>.\n"
		_, err := io.write_string(w, SHORT_HELP)
		return err == .None
	}
	switch cmd {
	case .Check:
		if _, err := io.write_string(w, HELP_CHECK_HEAD); err != .None { return false }
		if !write_scope_flags(w, .Check) { return false }
		_, err := io.write_string(w, HELP_CHECK_FOOT)
		return err == .None
	case .Fmt:
		if _, err := io.write_string(w, HELP_FMT_HEAD); err != .None { return false }
		return write_scope_flags(w, .Fmt)
	case .Edit:
		if _, err := io.write_string(w, HELP_EDIT_HEAD); err != .None { return false }
		return write_scope_flags(w, .Edit)
	case .Diff:
		if _, err := io.write_string(w, HELP_DIFF_HEAD); err != .None { return false }
		if !write_scope_flags(w, .Diff) { return false }
		_, err := io.write_string(w, HELP_DIFF_FOOT)
		return err == .None
	case .Inspect:
		if _, err := io.write_string(w, HELP_INSPECT_HEAD); err != .None { return false }
		return write_scope_flags(w, .Inspect)
	case .Completions:
		_, err := io.write_string(w, HELP_COMPLETIONS)
		return err == .None
	case .Config:
		if _, err := io.write_string(w, HELP_CONFIG_HEAD); err != .None { return false }
		return write_scope_flags(w, .Config)
	case .Serve:
		if _, err := io.write_string(w, HELP_SERVE_HEAD); err != .None { return false }
		if !write_scope_flags(w, .Serve) { return false }
		_, err := io.write_string(w, HELP_SERVE_FOOT)
		return err == .None
	case .Schema:
		switch schema_verb {
		case .None:
			if _, err := io.write_string(w, "Usage: stury schema <infer|sample|odin|check|diff> [options] ...\n"); err != .None { return false }
			if !write_cmd_table(w, "Subcommands:\n", COMP_SCHEMA_VERBS[:]) { return false }
			_, err := io.write_string(w, "Use stury help schema <subcommand> or stury schema <subcommand> --help.\n")
			return err == .None
		case .Infer:
			if _, err := io.write_string(w, HELP_SCHEMA_INFER_HEAD); err != .None { return false }
			if !write_scope_flags(w, .Infer) { return false }
			_, err := io.write_string(w, HELP_CSV_NOTE)
			return err == .None
		case .Sample:
			if _, err := io.write_string(w, HELP_SCHEMA_SAMPLE_HEAD); err != .None { return false }
			return write_scope_flags(w, .Sample)
		case .Odin:
			if _, err := io.write_string(w, HELP_SCHEMA_ODIN_HEAD); err != .None { return false }
			return write_scope_flags(w, .Odin)
		case .Check:
			if _, err := io.write_string(w, HELP_CHECK_HEAD); err != .None { return false }
			if !write_scope_flags(w, .Check) { return false }
			_, err := io.write_string(w, HELP_CHECK_FOOT)
			return err == .None
		case .Diff:
			if _, err := io.write_string(w, HELP_SCHEMA_DIFF_HEAD); err != .None { return false }
			if !write_scope_flags(w, .Schema_Diff) { return false }
			_, err := io.write_string(w, HELP_SCHEMA_DIFF_FOOT)
			return err == .None
		}
	case .Run:
		if _, err := io.write_string(w, HELP_MAIN_HEAD); err != .None { return false }
		if !write_cmd_table(w, "Subcommands:\n", COMP_SUBCOMMANDS[:]) { return false }
		if !write_scope_flags(w, .Root) { return false }
		_, err := io.write_string(w, HELP_MAIN_FOOT)
		return err == .None
	}
	return true
}

@(private = "file")
HELP_MAIN_HEAD :: "stury - JSON, JSONC, JSON5, TOML, XML, CSV/TSV, CBOR, YAML, HTML, MessagePack, Arrow, Parquet, XLSX and ODS processor [version " + VERSION + "]\n" +
`Usage:  stury [options] <jq filter> [file...]
        stury --sql [options] <sql> [file...]
        stury --jsonpath [options] <jsonpath> [file...]
        stury --xpath [options] <xpath> [file...]
        stury --css [options] <selector> [file...]
        stury <subcommand> [options] ...
        stury help [subcommand [schema_verb]]
`

@(private = "file")
HELP_MAIN_FOOT :: `Notes:
  --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
  CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
`

@(private = "file")
HELP_CHECK_HEAD :: `Usage: stury check [options] [file...]
       stury check --filter <expr> [--jsonpath|--sql] --schema <file> [options]
`

@(private = "file")
HELP_CHECK_FOOT :: `Notes:
  --schema accepts JSON Schema, SQL DDL (.sql/.ddl), XML Schema (.xsd), and DTD (.dtd or .xml with internal DOCTYPE).
  CSV/TSV cells are strings by default; pass --infer for numeric/boolean/null typing.
`

@(private = "file")
HELP_FMT_HEAD :: "Usage: stury fmt [options] [file...]\n"

@(private = "file")
HELP_EDIT_HEAD :: `Usage: stury edit [options] <jq filter> [file...]
       stury edit [options] --patch <file> | --merge-patch <file> [file...]
`

@(private = "file")
HELP_DIFF_HEAD :: `Usage: stury diff [options] <old> <new>
       stury diff --schema [--compat backward|forward|full] <old> <new> | --old-schema f --new-schema f
`

@(private = "file")
HELP_DIFF_FOOT :: "Note: --schema/--old-schema/--new-schema accept JSON Schema, SQL DDL (.sql/.ddl), XSD (.xsd), and DTD (.dtd).\n"

@(private = "file")
HELP_INSPECT_HEAD :: `Usage: stury inspect [options] [file...]
Inspect schema and metadata of Parquet, Arrow IPC, XLSX, ODS, and CSV/TSV/DSV files without decoding full payloads.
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
       stury schema diff [options] --old-schema f --new-schema f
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
Print or validate the active project configuration (stury.toml / .stury.toml).
`

@(private = "file")
HELP_SERVE_HEAD :: `Usage: stury serve --socket <path> [options]
Run a persistent line-delimited JSON (NDJSON) server over a local Unix domain socket.
`

@(private = "file")
HELP_SERVE_FOOT :: `Note: Binds owner-only (0600) and denies file paths, jq imports, and external $ref loads
      unless --allow-files is passed.
`
