package cli

import "core:io"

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
