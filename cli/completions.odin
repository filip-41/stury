package cli

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:strings"
import "stury:engine"

// ---- Shell Completions (`stury completions bash|zsh|fish`) ----

@(private = "file")
Comp_Scope :: enum u8 {
	Root,
	Check,
	Fmt,
	Edit,
	Diff,
	Infer,
	Sample,
	Odin,
	Config,
	Serve,
}

@(private = "file")
Comp_Scopes :: bit_set[Comp_Scope]

@(private = "file")
SC_ALL :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Sample, .Odin}
@(private = "file")
SC_WALK :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Infer}
@(private = "file")
SC_DSV_IN :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Infer}
@(private = "file")
SC_DSV_OUT :: Comp_Scopes{.Root, .Fmt, .Sample}
@(private = "file")
SC_YAML_IN :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Infer}
@(private = "file")
SC_LAYOUT :: Comp_Scopes{.Root, .Fmt, .Edit, .Infer, .Sample}
@(private = "file")
SC_BUDGET :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Infer}
@(private = "file")
SC_SCHEMA_OPTS :: Comp_Scopes{.Root, .Check, .Fmt, .Diff, .Sample, .Odin}

@(private = "file")
Comp_Val :: enum u8 {
	None,
	Any,
	File,
	Dir,
	Format_In,
	Format_Out,
	Report,
	Compat,
	Xml_Arrays,
	Yaml_Schema,
	Dups,
	Schema_Draft,
	Pair_Any,  // arity 2: NAME VALUE
	Pair_File, // arity 2: NAME FILE
}

@(private = "file")
Comp_Flag :: struct {
	long:       string,
	short:      string,
	desc:       string,
	val:        Comp_Val,
	scopes:     Comp_Scopes,
	repeatable: bool,
}

@(private = "file")
Comp_Cmd :: struct {
	name: string,
	desc: string,
}

@(private = "file", rodata)
COMP_SUBCOMMANDS := [?]Comp_Cmd{
	{"check",       "Validate syntax, duplicate keys, schemas, or filters"},
	{"validate",    "Alias for check"},
	{"fmt",         "Format or convert structured data files"},
	{"edit",        "Edit structured data files in place or via patch"},
	{"diff",        "Compare structured documents or schemas"},
	{"schema",      "Infer, sample, generate, check, or diff schemas"},
	{"config",      "Print or validate the active project configuration"},
	{"serve",       "Run persistent NDJSON server over a Unix domain socket"},
	{"completions", "Generate shell completion scripts"},
}

@(private = "file", rodata)
COMP_SCHEMA_VERBS := [?]Comp_Cmd{
	{"infer",  "Infer a JSON Schema from input documents"},
	{"sample", "Generate valid or invalid sample documents from a schema"},
	{"odin",   "Generate Odin struct types from a schema"},
	{"gen",    "Alias for schema odin"},
	{"check",  "Validate input documents or filters against a schema"},
	{"diff",   "Compare two schemas for compatibility"},
}

// Single source of truth for CLI flag metadata across bash, zsh, and fish completions.
@(private = "file", rodata)
COMP_FLAGS := [?]Comp_Flag{
	// Formats & framing
	{"from",            "",  "Input format", .Format_In, SC_ALL, false},
	{"in",              "",  "Alias for --from", .Format_In, SC_ALL, false},
	{"to",              "",  "Output format", .Format_Out, {.Root, .Fmt, .Edit, .Infer, .Sample}, false},
	{"out",             "",  "Alias for --to", .Format_Out, {.Root, .Fmt, .Edit, .Infer, .Sample}, false},
	{"seq",             "",  "Use RFC 7464 JSON text sequences", .None, {.Root, .Check, .Fmt, .Edit, .Diff}, false},
	{"dups",            "",  "Duplicate object key policy", .Dups, SC_BUDGET + {.Serve}, false},
	// Query & input modes
	{"null-input",      "n", "Use null as single input", .None, {.Root, .Check}, false},
	{"raw-input",       "R", "Read lines as raw strings", .None, {.Root, .Check, .Edit}, false},
	{"slurp",           "s", "Read all inputs into an array", .None, {.Root, .Check, .Edit}, false},
	{"from-file",       "f", "Read filter from file", .None, {.Root, .Check, .Edit}, false},
	{"library-path",    "L", "Search directory for jq modules", .Dir, {.Root, .Check, .Edit, .Serve}, true},
	{"arg",             "",  "Bind string variable", .Pair_Any, {.Root, .Check, .Edit}, true},
	{"argjson",         "",  "Bind JSON value variable", .Pair_Any, {.Root, .Check, .Edit}, true},
	{"rawfile",         "",  "Bind file contents as string variable", .Pair_File, {.Root, .Edit}, true},
	{"slurpfile",       "",  "Bind file values as array variable", .Pair_File, {.Root, .Edit}, true},
	{"with",            "",  "Bind named auxiliary input source", .Any, {.Root}, true},
	{"args",            "",  "Remaining arguments as string array", .None, {.Root}, false},
	{"jsonargs",        "",  "Remaining arguments as JSON array", .None, {.Root}, false},
	{"jsonpath",        "",  "Evaluate filter as RFC 9535 JSONPath", .None, {.Root, .Check}, false},
	{"path",            "",  "Alias for --jsonpath", .None, {.Root, .Check}, false},
	{"sql",             "",  "Evaluate filter as stateless SQL", .None, {.Root, .Check}, false},
	{"exit-status",     "e", "Set exit status based on last output", .None, {.Root, .Edit}, false},
	{"stream",          "",  "Parse input in streaming mode", .None, {.Root}, false},
	{"stream-errors",   "",  "Parse input in streaming mode with error events", .None, {.Root}, false},
	{"follow",          "",  "Follow growing record-framed file", .None, {.Root}, false},
	{"each",            "",  "Run filter per file with filename labels", .None, {.Root}, false},
	{"no-filename",     "",  "Omit filename labels with --each", .None, {.Root}, false},
	{"where",           "",  "Annotate output with source locations", .None, {.Root}, false},
	{"explain",         "",  "Print execution plan or matched config rules to stderr", .None, {.Root, .Check, .Fmt}, false},
	{"plan-out",        "",  "Write execution plan pin file", .File, {.Root}, false},
	{"plan-file",       "",  "Verify execution against plan pin file", .File, {.Root}, false},
	// Output layout & rendering
	{"compact-output",  "c", "Compact output", .None, SC_LAYOUT, false},
	{"indent",          "",  "Spaces per indentation level (-1..7)", .Any, SC_LAYOUT, false},
	{"tab",             "",  "Use tabs for indentation", .None, SC_LAYOUT, false},
	{"sort-keys",       "S", "Sort object keys on output", .None, {.Root, .Fmt, .Edit, .Sample}, false},
	{"ascii-output",    "a", "Escape non-ASCII characters in output", .None, {.Root, .Fmt, .Edit, .Sample}, false},
	{"color-output",    "C", "Colorize output", .None, {.Root, .Fmt}, false},
	{"monochrome-output", "M", "Disable colored output", .None, {.Root, .Fmt}, false},
	{"raw-output",      "r", "Output raw strings without JSON quotes", .None, {.Root}, false},
	{"join-output",     "j", "Raw output without trailing newline", .None, {.Root}, false},
	{"raw-output0",     "",  "Raw output terminated by NUL byte", .None, {.Root}, false},
	{"unbuffered",      "",  "Flush output after each value", .None, {.Root}, false},
	{"binary",          "b", "No-op compatibility flag", .None, {.Root}, false},
	// Project config
	{"config",          "",  "Load explicit project configuration file", .File, SC_ALL + {.Config, .Serve}, false},
	{"no-config",       "",  "Disable project configuration discovery", .None, SC_ALL + {.Config, .Serve}, false},
	// Walking
	{"glob",            "g", "Filter walked directory files by glob", .Any, SC_WALK, true},
	{"files-from",      "",  "Read input file paths from file", .File, SC_WALK, false},
	{"no-ignore",       "",  "Do not honor .gitignore when walking", .None, SC_WALK, false},
	// Format-specific options
	{"xml-arrays",      "",  "XML repeated-element array policy", .Xml_Arrays, {.Root, .Check, .Fmt, .Diff}, false},
	{"unread-entities", "",  "Tolerate unknown XML entities", .None, {.Root, .Check, .Fmt, .Edit}, false},
	{"yaml-schema",     "",  "YAML tag resolution dialect", .Yaml_Schema, SC_YAML_IN + {.Sample}, false},
	{"merge-keys",      "",  "Resolve YAML 1.1 merge keys", .None, SC_YAML_IN, false},
	{"alias-limit",     "",  "Limit YAML alias expansions", .Any, SC_YAML_IN, false},
	{"delimiter",       "",  "Input DSV field delimiter", .Any, SC_DSV_IN, false},
	{"comment",         "",  "Input DSV comment character", .Any, SC_DSV_IN, false},
	{"no-header",       "",  "Treat CSV/TSV/XLSX/ODS input as headerless", .None, SC_DSV_IN, false},
	{"sheet",           "",  "Select worksheet by name or 0-based index (XLSX/ODS)", .Any, {.Root, .Check, .Fmt, .Diff, .Infer}, false},
	{"all-sheets",      "",  "Read all worksheets as an object (XLSX/ODS)", .None, {.Root, .Check, .Fmt, .Diff, .Infer}, false},
	{"infer",           "",  "Infer scalar types in CSV/TSV/XML/HTML", .None, SC_DSV_IN, false},
	{"ragged",          "",  "Tolerate ragged CSV/TSV rows", .None, SC_DSV_IN, false},
	{"lazy-quotes",     "",  "Tolerate bare quotes in CSV/TSV", .None, SC_DSV_IN, false},
	{"out-delimiter",   "",  "Output DSV field delimiter", .Any, SC_DSV_OUT, false},
	{"out-comment",     "",  "Output DSV comment character", .Any, SC_DSV_OUT, false},
	{"out-no-header",   "",  "Omit header row on CSV/TSV/table output", .None, SC_DSV_OUT, false},
	{"crlf",            "",  "Use CRLF line endings on CSV/TSV output", .None, SC_DSV_OUT, false},
	{"grow-header",     "",  "Allow new CSV/TSV columns while streaming", .None, {.Root, .Fmt}, false},
	// Schema, check, baselines & CI reporting
	{"filter",          "",  "Statically check filter against --schema", .Any, {.Check}, false},
	{"schema",          "",  "Schema file (JSON Schema, SQL DDL, XSD, DTD)", .File, {.Root, .Check, .Fmt}, false},
	{"schema",          "",  "Compare two schema files", .None, {.Diff}, false},
	{"old-schema",      "",  "Old schema file for comparison", .File, {.Diff}, false},
	{"new-schema",      "",  "New schema file for comparison", .File, {.Diff}, false},
	{"schema-ref",      "",  "Base directory for external schema references", .Dir, SC_SCHEMA_OPTS + {.Serve}, false},
	{"schema-draft",    "",  "JSON Schema draft version", .Schema_Draft, SC_SCHEMA_OPTS + {.Serve}, false},
	{"format-assert",   "",  "Enforce JSON Schema format assertions", .None, SC_SCHEMA_OPTS + {.Serve}, false},
	{"max-errors",      "",  "Maximum validation errors to report", .Any, {.Check, .Fmt}, false},
	{"report",          "",  "Diagnostic report format", .Report, {.Check, .Fmt, .Edit, .Diff}, false},
	{"redact",          "",  "Redact values at RFC 6901 JSON Pointer", .Any, {.Check}, true},
	{"baseline",        "",  "Suppress findings recorded in baseline file", .File, {.Check}, false},
	{"update-baseline", "",  "Write current findings to baseline file", .File, {.Check}, false},
	{"no-baseline",     "",  "Ignore configured baseline for this run", .None, {.Check}, false},
	{"baseline-root",   "",  "Root directory anchoring baseline and report paths", .Dir, {.Check, .Fmt, .Edit}, false},
	// Format, edit, diff & schema subverbs
	{"in-place",        "i", "Rewrite files in place atomically", .None, {.Fmt, .Edit}, false},
	{"check",           "",  "Exit 1 if any file would change (or validate config)", .None, {.Fmt, .Edit, .Config}, false},
	{"diff",            "d", "Preview changes without modifying files", .None, {.Fmt, .Edit}, false},
	{"reflow",          "",  "Reflow layout on edit conflicts or alias unshare", .None, {.Edit}, false},
	{"patch",           "",  "Apply RFC 6902 JSON Patch file", .File, {.Edit}, false},
	{"merge-patch",     "",  "Apply RFC 7396 JSON Merge Patch file", .File, {.Edit}, false},
	{"patch",           "",  "Emit RFC 6902 JSON Patch", .None, {.Diff}, false},
	{"merge-patch",     "",  "Emit RFC 7396 JSON Merge Patch", .None, {.Diff}, false},
	{"json",            "",  "Emit structured JSON output", .None, {.Diff, .Config}, false},
	{"facts",           "",  "Include comments/tags/anchors or report dropped facts", .None, {.Fmt, .Diff}, false},
	{"set",             "",  "Compare arrays as unordered sets", .None, {.Diff}, false},
	{"position",        "",  "Compare arrays strictly by index", .None, {.Diff}, false},
	{"key",             "",  "Match array objects by member key", .Any, {.Diff}, true},
	{"shape",           "",  "Compare inferred schemas of two documents", .None, {.Diff}, false},
	{"compat",          "",  "Schema compatibility check mode", .Compat, {.Diff}, false},
	{"ranges",          "",  "Record observed numeric and string bounds", .None, {.Diff, .Infer}, false},
	{"seed",            "",  "Deterministic RNG seed", .Any, {.Sample}, false},
	{"count",           "",  "Number of samples to generate", .Any, {.Sample}, false},
	{"invalid",         "",  "Generate schema-violating samples", .None, {.Sample}, false},
	{"comments",        "",  "Emit schema descriptions as comments", .None, {.Sample}, false},
	{"package",         "",  "Generated Odin package name", .Any, {.Odin}, false},
	// Persistent socket server (`serve`)
	{"socket",            "",  "Unix domain socket path to listen on", .File, {.Serve}, false},
	{"max-cache",         "",  "Maximum cached compiled filters and schemas (0 disables)", .Any, {.Serve}, false},
	{"max-request-bytes", "",  "Maximum NDJSON request line size in bytes", .Any, {.Serve}, false},
	{"idle-timeout",      "",  "Exit after milliseconds with no active connections (0 disables)", .Any, {.Serve}, false},
	{"conn-timeout",      "",  "Per-connection read idle timeout in milliseconds (0 disables)", .Any, {.Serve}, false},
	{"max-conns",         "",  "Maximum concurrent client connections", .Any, {.Serve}, false},
	{"allow-files",       "",  "Allow contained file paths, jq imports, and external $ref loads", .None, {.Serve}, false},
	// Resilience & resource budgets
	{"skip-bad",        "",  "Skip malformed records", .None, {.Root, .Check, .Fmt}, false},
	{"quarantine",      "",  "Write bad or invalid records to JSONL file", .File, {.Root, .Check, .Fmt}, false},
	{"threads",         "",  "Number of worker threads", .Any, {.Root, .Check, .Fmt}, false},
	{"max-depth",       "",  "Maximum container nesting depth", .Any, SC_BUDGET + {.Serve}, false},
	{"max-memory",      "",  "Maximum memory budget in bytes", .Any, SC_BUDGET + {.Serve}, false},
	{"max-steps",       "",  "Maximum jq execution steps", .Any, {.Root, .Edit, .Serve}, false},
	{"max-nodes",       "",  "Maximum tape node budget", .Any, SC_BUDGET + {.Serve}, false},
	{"expansion-limit", "",  "Maximum alias or entity expansion budget", .Any, SC_BUDGET + {.Serve}, false},
	// Meta
	{"build-configuration", "", "Print build configuration", .None, {.Root}, false},
	{"version",         "V", "Print version", .None, {.Root}, false},
	{"help",            "h", "Show help", .None, SC_ALL + {.Config, .Serve}, false},
}

@(private = "file")
join_words :: proc(words: []string, alloc: runtime.Allocator) -> string {
	return strings.join(words, " ", alloc)
}

@(private = "file")
build_format_words :: proc(include_renderers: bool, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 256, alloc)
	add_word :: proc(sb: ^strings.Builder, w: string) {
		if strings.builder_len(sb^) > 0 { strings.write_byte(sb, ' ') }
		strings.write_string(sb, w)
	}
	for id in engine.Format_Id {
		e, ok := engine.entry_of_id(id)
		if !ok || e.name == "" { continue }
		add_word(&sb, e.name)
		if id == .Json {
			add_word(&sb, "ndjson")
			add_word(&sb, "jsonl")
			add_word(&sb, "jsonseq")
		} else if id == .Plain {
			add_word(&sb, "dsv")
		}
	}
	if include_renderers {
		add_word(&sb, "table")
		add_word(&sb, "markdown")
		add_word(&sb, "md")
	}
	return strings.to_string(sb)
}

@(private = "file")
scope_flag_words :: proc(scope: Comp_Scope, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 512, alloc)
	for f in COMP_FLAGS {
		if scope not_in f.scopes { continue }
		if f.long != "" {
			if strings.builder_len(sb) > 0 { strings.write_byte(&sb, ' ') }
			strings.write_string(&sb, "--")
			strings.write_string(&sb, f.long)
		}
		if f.short != "" {
			if strings.builder_len(sb) > 0 { strings.write_byte(&sb, ' ') }
			strings.write_byte(&sb, '-')
			strings.write_string(&sb, f.short)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
flags_pattern_for_val :: proc(vals: bit_set[Comp_Val], include_short: bool, alloc: runtime.Allocator, skip_modal := false) -> string {
	sb := strings.builder_make(0, 256, alloc)
	seen := make(map[string]bool, 32, alloc)
	defer delete(seen)
	for f in COMP_FLAGS {
		if f.val not_in vals { continue }
		// `--schema`, `--patch`, and `--merge-patch` are boolean flags under `diff`, handled per-subcommand.
		if skip_modal && (f.long == "schema" || f.long == "patch" || f.long == "merge-patch") { continue }
		if f.long != "" && f.long not_in seen {
			seen[f.long] = true
			if strings.builder_len(sb) > 0 { strings.write_byte(&sb, '|') }
			strings.write_string(&sb, "--")
			strings.write_string(&sb, f.long)
		}
		if include_short && f.short != "" && f.short not_in seen {
			seen[f.short] = true
			if strings.builder_len(sb) > 0 { strings.write_byte(&sb, '|') }
			strings.write_byte(&sb, '-')
			strings.write_string(&sb, f.short)
		}
	}
	return strings.to_string(sb)
}

@(private = "file")
Comp_Domains :: struct {
	from_fmts:    string,
	to_fmts:      string,
	reports:      string,
	compats:      string,
	xml_arrays:   string,
	yaml_schemas: string,
	dups:         string,
	drafts:       string,
	shells:       string,
}

@(private = "file")
write_completions_bash :: proc(osink: ^Out_Stream, dom: Comp_Domains, alloc: runtime.Allocator) -> bool {
	arity1_pat := flags_pattern_for_val({.Any, .File, .Dir, .Format_In, .Format_Out, .Report, .Compat, .Xml_Arrays, .Yaml_Schema, .Dups, .Schema_Draft}, true, alloc, skip_modal = true)
	defer delete(arity1_pat, alloc)
	arity2_pat := flags_pattern_for_val({.Pair_Any, .Pair_File}, false, alloc)
	defer delete(arity2_pat, alloc)
	dir_pat := flags_pattern_for_val({.Dir}, true, alloc)
	defer delete(dir_pat, alloc)
	dir_eq_pat := flags_pattern_for_val({.Dir}, false, alloc)
	defer delete(dir_eq_pat, alloc)
	file_pat := flags_pattern_for_val({.File}, false, alloc, skip_modal = true)
	defer delete(file_pat, alloc)
	pair_file_pat := flags_pattern_for_val({.Pair_File}, false, alloc)
	defer delete(pair_file_pat, alloc)
	pair_any_pat := flags_pattern_for_val({.Pair_Any}, false, alloc)
	defer delete(pair_any_pat, alloc)

	scope_w: [Comp_Scope]string
	for sc in Comp_Scope { scope_w[sc] = scope_flag_words(sc, alloc) }
	defer for sc in Comp_Scope { delete(scope_w[sc], alloc) }

	sb := strings.builder_make(0, 4096, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "# bash completion for stury (generated by `stury completions bash`)\n")
	strings.write_string(&sb, "_stury_completions() {\n")
	strings.write_string(&sb, "  local cur prev prev2 subcmd schema_verb opt val\n")
	strings.write_string(&sb, "  COMPREPLY=()\n")
	strings.write_string(&sb, "  cur=\"${COMP_WORDS[COMP_CWORD]}\"\n")
	strings.write_string(&sb, "  prev=\"\"\n  prev2=\"\"\n")
	strings.write_string(&sb, "  if [ \"$COMP_CWORD\" -gt 0 ]; then prev=\"${COMP_WORDS[COMP_CWORD-1]}\"; fi\n")
	strings.write_string(&sb, "  if [ \"$COMP_CWORD\" -gt 1 ]; then prev2=\"${COMP_WORDS[COMP_CWORD-2]}\"; fi\n\n")

	fmt.sbprintf(&sb, "  local from_formats=\"%s\"\n", dom.from_fmts)
	fmt.sbprintf(&sb, "  local to_formats=\"%s\"\n", dom.to_fmts)
	fmt.sbprintf(&sb, "  local reports=\"%s\"\n", dom.reports)
	fmt.sbprintf(&sb, "  local compats=\"%s\"\n", dom.compats)
	fmt.sbprintf(&sb, "  local xml_arrays=\"%s\"\n", dom.xml_arrays)
	fmt.sbprintf(&sb, "  local yaml_schemas=\"%s\"\n", dom.yaml_schemas)
	fmt.sbprintf(&sb, "  local dups=\"%s\"\n", dom.dups)
	fmt.sbprintf(&sb, "  local drafts=\"%s\"\n", dom.drafts)
	fmt.sbprintf(&sb, "  local shells=\"%s\"\n", dom.shells)
	strings.write_string(&sb, "  local subcommands=\"check validate fmt edit diff schema config serve completions\"\n")
	strings.write_string(&sb, "  local schema_verbs=\"infer sample odin gen check diff\"\n\n")

	// Detect subcommand while skipping option arguments so `--schema diff` is not mistaken for `diff`.
	strings.write_string(&sb, "  subcmd=\"\"\n  schema_verb=\"\"\n  local i=1\n")
	strings.write_string(&sb, "  while [ \"$i\" -lt \"$COMP_CWORD\" ]; do\n")
	strings.write_string(&sb, "    local w=\"${COMP_WORDS[i]}\"\n")
	strings.write_string(&sb, "    case \"$w\" in\n")
	strings.write_string(&sb, "      --) break ;;\n")
	fmt.sbprintf(&sb, "      %s) i=$((i + 3)); continue ;;\n", arity2_pat)
	fmt.sbprintf(&sb, "      %s) i=$((i + 2)); continue ;;\n", arity1_pat)
	strings.write_string(&sb, "      --schema) if [ \"$subcmd\" != \"diff\" ] && ! { [ \"$subcmd\" = \"schema\" ] && [ \"$schema_verb\" = \"diff\" ]; }; then i=$((i + 2)); else i=$((i + 1)); fi; continue ;;\n")
	strings.write_string(&sb, "      --patch|--merge-patch) if [ \"$subcmd\" = \"edit\" ]; then i=$((i + 2)); else i=$((i + 1)); fi; continue ;;\n")
	strings.write_string(&sb, "      -*) i=$((i + 1)); continue ;;\n")
	strings.write_string(&sb, "    esac\n")
	strings.write_string(&sb, "    if [ -z \"$subcmd\" ]; then\n")
	strings.write_string(&sb, "      case \"$w\" in\n")
	strings.write_string(&sb, "        check|validate|fmt|edit|diff|schema|config|serve|completions) subcmd=\"$w\" ;;\n")
	strings.write_string(&sb, "      esac\n")
	strings.write_string(&sb, "    elif [ \"$subcmd\" = \"schema\" ] && [ -z \"$schema_verb\" ]; then\n")
	strings.write_string(&sb, "      case \"$w\" in\n")
	strings.write_string(&sb, "        infer|sample|odin|gen|check|diff) schema_verb=\"$w\" ;;\n")
	strings.write_string(&sb, "      esac\n")
	strings.write_string(&sb, "    fi\n")
	strings.write_string(&sb, "    i=$((i + 1))\n")
	strings.write_string(&sb, "  done\n\n")

	// Arity-2 second argument (`--rawfile NAME FILE`, `--slurpfile NAME FILE`).
	strings.write_string(&sb, "  case \"$prev2\" in\n")
	fmt.sbprintf(&sb, "    %s) COMPREPLY=( $(compgen -f -- \"$cur\") ); return 0 ;;\n", pair_file_pat)
	strings.write_string(&sb, "  esac\n\n")

	// Handle `--flag=value`.
	strings.write_string(&sb, "  if [[ \"$cur\" == --*=* ]]; then\n")
	strings.write_string(&sb, "    opt=\"${cur%%=*}\"\n    val=\"${cur#*=}\"\n    local choices=\"\"\n")
	strings.write_string(&sb, "    case \"$opt\" in\n")
	strings.write_string(&sb, "      --from|--in) choices=\"$from_formats\" ;;\n")
	strings.write_string(&sb, "      --to|--out) choices=\"$to_formats\" ;;\n")
	strings.write_string(&sb, "      --report) choices=\"$reports\" ;;\n")
	strings.write_string(&sb, "      --compat) choices=\"$compats\" ;;\n")
	strings.write_string(&sb, "      --xml-arrays) choices=\"$xml_arrays\" ;;\n")
	strings.write_string(&sb, "      --yaml-schema) choices=\"$yaml_schemas\" ;;\n")
	strings.write_string(&sb, "      --dups) choices=\"$dups\" ;;\n")
	strings.write_string(&sb, "      --schema-draft) choices=\"$drafts\" ;;\n")
	fmt.sbprintf(&sb, "      %s) COMPREPLY=( $(compgen -d -P \"${{opt}}=\" -- \"$val\") ); return 0 ;;\n", dir_eq_pat)
	fmt.sbprintf(&sb, "      %s) COMPREPLY=( $(compgen -f -P \"${{opt}}=\" -- \"$val\") ); return 0 ;;\n", file_pat)
	strings.write_string(&sb, "      --schema) if [ \"$subcmd\" != \"diff\" ] && ! { [ \"$subcmd\" = \"schema\" ] && [ \"$schema_verb\" = \"diff\" ]; }; then COMPREPLY=( $(compgen -f -P \"${opt}=\" -- \"$val\") ); return 0; fi ;;\n")
	strings.write_string(&sb, "      --patch|--merge-patch) if [ \"$subcmd\" = \"edit\" ]; then COMPREPLY=( $(compgen -f -P \"${opt}=\" -- \"$val\") ); return 0; fi ;;\n")
	strings.write_string(&sb, "    esac\n")
	strings.write_string(&sb, "    if [ -n \"$choices\" ]; then\n")
	strings.write_string(&sb, "      COMPREPLY=( $(compgen -W \"$choices\" -P \"${opt}=\" -- \"$val\") )\n")
	strings.write_string(&sb, "      declare -F __ltrim_colon_completions >/dev/null && __ltrim_colon_completions \"$cur\"\n")
	strings.write_string(&sb, "      return 0\n    fi\n  fi\n\n")

	// Handle `--flag value`.
	strings.write_string(&sb, "  case \"$prev\" in\n")
	strings.write_string(&sb, "    --from|--in) COMPREPLY=( $(compgen -W \"$from_formats\" -- \"$cur\") ); declare -F __ltrim_colon_completions >/dev/null && __ltrim_colon_completions \"$cur\"; return 0 ;;\n")
	strings.write_string(&sb, "    --to|--out) COMPREPLY=( $(compgen -W \"$to_formats\" -- \"$cur\") ); declare -F __ltrim_colon_completions >/dev/null && __ltrim_colon_completions \"$cur\"; return 0 ;;\n")
	strings.write_string(&sb, "    --report) COMPREPLY=( $(compgen -W \"$reports\" -- \"$cur\") ); return 0 ;;\n")
	strings.write_string(&sb, "    --compat) COMPREPLY=( $(compgen -W \"$compats\" -- \"$cur\") ); return 0 ;;\n")
	strings.write_string(&sb, "    --xml-arrays) COMPREPLY=( $(compgen -W \"$xml_arrays\" -- \"$cur\") ); return 0 ;;\n")
	strings.write_string(&sb, "    --yaml-schema) COMPREPLY=( $(compgen -W \"$yaml_schemas\" -- \"$cur\") ); return 0 ;;\n")
	strings.write_string(&sb, "    --dups) COMPREPLY=( $(compgen -W \"$dups\" -- \"$cur\") ); return 0 ;;\n")
	strings.write_string(&sb, "    --schema-draft) COMPREPLY=( $(compgen -W \"$drafts\" -- \"$cur\") ); return 0 ;;\n")
	fmt.sbprintf(&sb, "    %s|%s) return 0 ;;\n", pair_any_pat, pair_file_pat)
	fmt.sbprintf(&sb, "    %s) COMPREPLY=( $(compgen -d -- \"$cur\") ); return 0 ;;\n", dir_pat)
	fmt.sbprintf(&sb, "    %s) COMPREPLY=( $(compgen -f -- \"$cur\") ); return 0 ;;\n", file_pat)
	strings.write_string(&sb, "    --schema) if [ \"$subcmd\" != \"diff\" ] && ! { [ \"$subcmd\" = \"schema\" ] && [ \"$schema_verb\" = \"diff\" ]; }; then COMPREPLY=( $(compgen -f -- \"$cur\") ); return 0; fi ;;\n")
	strings.write_string(&sb, "    --patch|--merge-patch) if [ \"$subcmd\" = \"edit\" ]; then COMPREPLY=( $(compgen -f -- \"$cur\") ); return 0; fi ;;\n")
	strings.write_string(&sb, "  esac\n\n")

	strings.write_string(&sb, "  if [ \"$subcmd\" = \"completions\" ]; then\n")
	strings.write_string(&sb, "    if [[ \"$cur\" == -* ]]; then COMPREPLY=( $(compgen -W \"-h --help\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    elif [ \"$prev\" = \"completions\" ]; then COMPREPLY=( $(compgen -W \"$shells\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    fi; return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [ \"$subcmd\" = \"schema\" ] && [ -z \"$schema_verb\" ]; then\n")
	strings.write_string(&sb, "    if [[ \"$cur\" == -* ]]; then COMPREPLY=( $(compgen -W \"-h --help\" -- \"$cur\") )\n")
	strings.write_string(&sb, "    else COMPREPLY=( $(compgen -W \"$schema_verbs\" -- \"$cur\") ); fi; return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [ -z \"$subcmd\" ] && [ \"$COMP_CWORD\" -eq 1 ] && [[ \"$cur\" != -* ]]; then\n")
	strings.write_string(&sb, "    COMPREPLY=( $(compgen -W \"$subcommands\" -- \"$cur\") ); return 0\n  fi\n\n")

	strings.write_string(&sb, "  if [[ \"$cur\" == -* ]]; then\n    local opts=\"\"\n    case \"$subcmd\" in\n")
	fmt.sbprintf(&sb, "      check|validate) opts=\"%s\" ;;\n", scope_w[.Check])
	fmt.sbprintf(&sb, "      fmt) opts=\"%s\" ;;\n", scope_w[.Fmt])
	fmt.sbprintf(&sb, "      edit) opts=\"%s\" ;;\n", scope_w[.Edit])
	fmt.sbprintf(&sb, "      diff) opts=\"%s\" ;;\n", scope_w[.Diff])
	fmt.sbprintf(&sb, "      config) opts=\"%s\" ;;\n", scope_w[.Config])
	fmt.sbprintf(&sb, "      serve) opts=\"%s\" ;;\n", scope_w[.Serve])
	strings.write_string(&sb, "      schema)\n        case \"$schema_verb\" in\n")
	fmt.sbprintf(&sb, "          infer) opts=\"%s\" ;;\n", scope_w[.Infer])
	fmt.sbprintf(&sb, "          sample) opts=\"%s\" ;;\n", scope_w[.Sample])
	fmt.sbprintf(&sb, "          odin|gen) opts=\"%s\" ;;\n", scope_w[.Odin])
	fmt.sbprintf(&sb, "          check) opts=\"%s\" ;;\n", scope_w[.Check])
	fmt.sbprintf(&sb, "          diff) opts=\"%s\" ;;\n", scope_w[.Diff])
	strings.write_string(&sb, "        esac ;;\n")
	fmt.sbprintf(&sb, "      *) opts=\"%s\" ;;\n", scope_w[.Root])
	strings.write_string(&sb, "    esac\n    COMPREPLY=( $(compgen -W \"$opts\" -- \"$cur\") ); return 0\n  fi\n\n")
	strings.write_string(&sb, "  COMPREPLY=( $(compgen -f -- \"$cur\") )\n}\n")
	strings.write_string(&sb, "complete -o default -F _stury_completions stury\n")
	return out_stream_write(osink, transmute([]u8)strings.to_string(sb))
}

@(private = "file")
write_zsh_val_suffix :: proc(sb: ^strings.Builder, val: Comp_Val, dom: Comp_Domains) {
	switch val {
	case .None:
	case .Any:          strings.write_string(sb, ":value:")
	case .File:         strings.write_string(sb, ":file:_files")
	case .Dir:          strings.write_string(sb, ":directory:_directories")
	case .Format_In:    strings.write_string(sb, ":format:_stury_from_formats")
	case .Format_Out:   strings.write_string(sb, ":format:_stury_to_formats")
	case .Report:       fmt.sbprintf(sb, ":report:(%s)", dom.reports)
	case .Compat:       fmt.sbprintf(sb, ":compat:(%s)", dom.compats)
	case .Xml_Arrays:   fmt.sbprintf(sb, ":mode:(%s)", dom.xml_arrays)
	case .Yaml_Schema:  fmt.sbprintf(sb, ":dialect:(%s)", dom.yaml_schemas)
	case .Dups:         fmt.sbprintf(sb, ":policy:(%s)", dom.dups)
	case .Schema_Draft: fmt.sbprintf(sb, ":draft:(%s)", dom.drafts)
	case .Pair_Any:     strings.write_string(sb, ":name: :value:")
	case .Pair_File:    strings.write_string(sb, ":name: :file:_files")
	}
}

@(private = "file")
write_zsh_scope_specs :: proc(sb: ^strings.Builder, scope: Comp_Scope, dom: Comp_Domains) {
	for f in COMP_FLAGS {
		if scope not_in f.scopes { continue }
		star := "*" if f.repeatable else ""
		eq := "=" if (f.val != .None && f.val != .Pair_Any && f.val != .Pair_File) else ""
		if f.long != "" {
			fmt.sbprintf(sb, "    '%s--%s%s[%s]", star, f.long, eq, f.desc)
			write_zsh_val_suffix(sb, f.val, dom)
			strings.write_string(sb, "' \\\n")
		}
		if f.short != "" {
			fmt.sbprintf(sb, "    '%s-%s[%s]", star, f.short, f.desc)
			write_zsh_val_suffix(sb, f.val, dom)
			strings.write_string(sb, "' \\\n")
		}
	}
}

@(private = "file")
write_completions_zsh :: proc(osink: ^Out_Stream, dom: Comp_Domains, alloc: runtime.Allocator) -> bool {
	sb := strings.builder_make(0, 8192, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "#compdef stury\n")
	strings.write_string(&sb, "# zsh completion for stury (generated by `stury completions zsh`)\n\n")

	// Dedicated format helpers using `compadd -a` so colon-bearing format names (`cbor:preferred`,
	// `yaml:merge`, `html:fragment`, `msgpack:compact`) never collide with `_arguments` `:` syntax.
	fmt.sbprintf(&sb, "_stury_from_formats() {{\n  local -a fmts=(%s)\n  compadd -a fmts\n}}\n\n", dom.from_fmts)
	fmt.sbprintf(&sb, "_stury_to_formats() {{\n  local -a fmts=(%s)\n  compadd -a fmts\n}}\n\n", dom.to_fmts)

	emit_fn :: proc(sb: ^strings.Builder, fn_name: string, scope: Comp_Scope, dom: Comp_Domains) {
		strings.write_string(sb, fn_name)
		strings.write_string(sb, "() {\n  _arguments -s \\\n")
		write_zsh_scope_specs(sb, scope, dom)
		strings.write_string(sb, "    '*:file:_files'\n}\n\n")
	}

	emit_fn(&sb, "_stury_check", .Check, dom)
	emit_fn(&sb, "_stury_fmt", .Fmt, dom)
	emit_fn(&sb, "_stury_edit", .Edit, dom)
	emit_fn(&sb, "_stury_diff", .Diff, dom)
	emit_fn(&sb, "_stury_config", .Config, dom)
	emit_fn(&sb, "_stury_serve", .Serve, dom)
	emit_fn(&sb, "_stury_schema_infer", .Infer, dom)
	emit_fn(&sb, "_stury_schema_sample", .Sample, dom)
	emit_fn(&sb, "_stury_schema_odin", .Odin, dom)

	strings.write_string(&sb, "_stury_schema() {\n  local -a verbs\n  verbs=(\n")
	for sv in COMP_SCHEMA_VERBS { fmt.sbprintf(&sb, "    '%s:%s'\n", sv.name, sv.desc) }
	strings.write_string(&sb, "  )\n  _arguments -s -C \\\n    '(-h --help)'{-h,--help}'[Show help]' \\\n    '1:subcommand:->verb' \\\n    '*::arg:->args'\n")
	strings.write_string(&sb, "  case \"$state\" in\n    verb) _describe -t schema-verbs 'schema subcommand' verbs ;;\n    args)\n      case \"$line[1]\" in\n")
	strings.write_string(&sb, "        infer) _stury_schema_infer ;;\n        sample) _stury_schema_sample ;;\n        odin|gen) _stury_schema_odin ;;\n        check) _stury_check ;;\n        diff) _stury_diff ;;\n      esac ;;\n  esac\n}\n\n")

	strings.write_string(&sb, "_stury() {\n  local -a subcmds\n  subcmds=(\n")
	for sc in COMP_SUBCOMMANDS { fmt.sbprintf(&sb, "    '%s:%s'\n", sc.name, sc.desc) }
	strings.write_string(&sb, "  )\n  _arguments -s -C \\\n")
	write_zsh_scope_specs(&sb, .Root, dom)
	strings.write_string(&sb, "    '1:subcommand or filter:->cmd' \\\n    '*::arg:->args'\n")
	strings.write_string(&sb, "  case \"$state\" in\n    cmd) _describe -t subcommands 'stury subcommand' subcmds ;;\n    args)\n      case \"$line[1]\" in\n")
	strings.write_string(&sb, "        check|validate) _stury_check ;;\n        fmt) _stury_fmt ;;\n        edit) _stury_edit ;;\n        diff) _stury_diff ;;\n        schema) _stury_schema ;;\n        config) _stury_config ;;\n        serve) _stury_serve ;;\n")
	fmt.sbprintf(&sb, "        completions) _arguments -s '(-h --help)'{{-h,--help}}'[Show help]' '1:shell:(%s)' ;;\n", dom.shells)
	strings.write_string(&sb, "        *) _files ;;\n      esac ;;\n  esac\n}\n\n")
	strings.write_string(&sb, "if [[ \"$funcstack[1]\" == \"_stury\" ]]; then\n  _stury \"$@\"\nelse\n  compdef _stury stury\nfi\n")
	return out_stream_write(osink, transmute([]u8)strings.to_string(sb))
}

@(private = "file")
write_fish_scope_flags :: proc(sb: ^strings.Builder, cond: string, scope: Comp_Scope, dom: Comp_Domains) {
	for f in COMP_FLAGS {
		if scope not_in f.scopes { continue }
		strings.write_string(sb, "complete -c stury -n '")
		strings.write_string(sb, cond)
		strings.write_byte(sb, '\'')
		if f.short != "" { fmt.sbprintf(sb, " -s %s", f.short) }
		if f.long != "" { fmt.sbprintf(sb, " -l %s", f.long) }
		switch f.val {
		case .None:
		case .Any, .Pair_Any, .Pair_File: strings.write_string(sb, " -r")
		case .File:         strings.write_string(sb, " -r -F")
		case .Dir:          strings.write_string(sb, " -x -a '(__fish_complete_directories)'")
		case .Format_In:    fmt.sbprintf(sb, " -x -a '%s'", dom.from_fmts)
		case .Format_Out:   fmt.sbprintf(sb, " -x -a '%s'", dom.to_fmts)
		case .Report:       fmt.sbprintf(sb, " -x -a '%s'", dom.reports)
		case .Compat:       fmt.sbprintf(sb, " -x -a '%s'", dom.compats)
		case .Xml_Arrays:   fmt.sbprintf(sb, " -x -a '%s'", dom.xml_arrays)
		case .Yaml_Schema:  fmt.sbprintf(sb, " -x -a '%s'", dom.yaml_schemas)
		case .Dups:         fmt.sbprintf(sb, " -x -a '%s'", dom.dups)
		case .Schema_Draft: fmt.sbprintf(sb, " -x -a '%s'", dom.drafts)
		}
		fmt.sbprintf(sb, " -d '%s'\n", f.desc)
	}
}

@(private = "file")
write_completions_fish :: proc(osink: ^Out_Stream, dom: Comp_Domains, alloc: runtime.Allocator) -> bool {
	SUBCMDS :: "check validate fmt edit diff schema config serve completions"
	SVERBS :: "infer sample odin gen check diff"

	sb := strings.builder_make(0, 8192, alloc)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "# fish completion for stury (generated by `stury completions fish`)\n")
	for sc in COMP_SUBCOMMANDS {
		fmt.sbprintf(&sb, "complete -c stury -n '__fish_use_subcommand' -f -a '%s' -d '%s'\n", sc.name, sc.desc)
	}
	strings.write_byte(&sb, '\n')
	for sv in COMP_SCHEMA_VERBS {
		fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from schema; and not __fish_seen_subcommand_from " + SVERBS + "' -f -a '%s' -d '%s'\n", sv.name, sv.desc)
	}
	strings.write_byte(&sb, '\n')
	fmt.sbprintf(&sb, "complete -c stury -n '__fish_seen_subcommand_from completions; and not __fish_seen_subcommand_from %s' -f -a '%s' -d 'Target shell'\n", dom.shells, dom.shells)
	strings.write_string(&sb, "complete -c stury -n '__fish_seen_subcommand_from completions' -s h -l help -d 'Show help'\n\n")

	// Inline literal subcommand lists directly in `-n '...'` (avoiding `set -l` scoping bugs in fish).
	write_fish_scope_flags(&sb, "not __fish_seen_subcommand_from " + SUBCMDS, .Root, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from check validate; and not __fish_seen_subcommand_from schema", .Check, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from fmt", .Fmt, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from edit", .Edit, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from diff; and not __fish_seen_subcommand_from schema", .Diff, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from infer", .Infer, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from sample", .Sample, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from odin gen", .Odin, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from check", .Check, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from schema; and __fish_seen_subcommand_from diff", .Diff, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from config", .Config, dom)
	write_fish_scope_flags(&sb, "__fish_seen_subcommand_from serve", .Serve, dom)

	return out_stream_write(osink, transmute([]u8)strings.to_string(sb))
}

@(private)
run_completions :: proc(o: ^Options, stdout_w, stderr_w: io.Writer, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if len(o.files) != 1 {
		fmt.wprintln(stderr_w, "stury: usage: stury completions <bash|zsh|fish>")
		return EXIT_USAGE
	}
	shell := o.files[0]
	dom := Comp_Domains{
		from_fmts    = build_format_words(false, alloc),
		to_fmts      = build_format_words(true, alloc),
		reports      = join_words(REPORT_CHOICES[:], alloc),
		compats      = join_words(COMPAT_CHOICES[:], alloc),
		xml_arrays   = join_words(XML_ARRAYS_CHOICES[:], alloc),
		yaml_schemas = join_words(YAML_SCHEMA_CHOICES[:], alloc),
		dups         = join_words(DUPS_CHOICES[:], alloc),
		drafts       = join_words(SCHEMA_DRAFT_CHOICES[:], alloc),
		shells       = join_words(SHELL_CHOICES[:], alloc),
	}
	defer {
		delete(dom.from_fmts, alloc)
		delete(dom.to_fmts, alloc)
		delete(dom.reports, alloc)
		delete(dom.compats, alloc)
		delete(dom.xml_arrays, alloc)
		delete(dom.yaml_schemas, alloc)
		delete(dom.dups, alloc)
		delete(dom.drafts, alloc)
		delete(dom.shells, alloc)
	}

	osink: Out_Stream
	out_stream_init(&osink, stdout_w, o.unbuffered, false, rctx_wrote_ptr(rctx))
	ok := false
	switch shell {
	case "bash": ok = write_completions_bash(&osink, dom, alloc)
	case "zsh":  ok = write_completions_zsh(&osink, dom, alloc)
	case "fish": ok = write_completions_fish(&osink, dom, alloc)
	case:
		fmt.wprintf(stderr_w, "stury: unknown shell %q (expected bash, zsh, or fish)\n", shell)
		return EXIT_USAGE
	}
	if !ok || !out_stream_flush(&osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_OK
}
