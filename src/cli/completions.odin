package cli

import "base:runtime"
import "core:io"
import "core:strings"
import "stury:engine"

// Shell completions (`stury completions bash|zsh|fish`).

@(private)
Comp_Scope :: enum u8 {
	Root,
	Check,
	Fmt,
	Edit,
	Diff,
	Merge,
	Inspect,
	Schema_Diff,
	Infer,
	Sample,
	Odin,
	Config,
	Serve,
	Db,
}

@(private)
Comp_Scopes :: bit_set[Comp_Scope]

@(private)
Root_Help_Group :: enum u8 {
	Input,
	Tolerances,
	Output,
	Query,
	Budgets,
	Checks_CI,
	Modes,
	Serve,
	Db,
	General,
}

@(private = "file")
SC_ALL :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Inspect, .Schema_Diff, .Infer, .Sample, .Odin}
@(private = "file")
SC_WALK :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Inspect, .Infer}
@(private = "file")
SC_DSV_IN :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Inspect, .Infer}
@(private = "file")
SC_DSV_OUT :: Comp_Scopes{.Root, .Fmt, .Edit, .Inspect, .Infer, .Sample}
@(private = "file")
SC_YAML_IN :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}
@(private = "file")
SC_LAYOUT :: Comp_Scopes{.Root, .Fmt, .Edit, .Diff, .Inspect, .Infer, .Sample, .Db}
@(private)
SC_SCHEMA_OPTS :: Comp_Scopes{.Root, .Check, .Fmt, .Diff, .Schema_Diff, .Sample, .Odin}
@(private = "file")
SC_COMPRESS_OUT :: Comp_Scopes{.Root, .Fmt, .Edit, .Diff, .Inspect, .Schema_Diff, .Infer, .Sample, .Odin}

@(private)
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
	Xml_Mixed,
	Yaml_Schema,
	Out_Yaml_Schema,
	Dups,
	Schema_Draft,
	Compress,
	Decompress,
	Encoding,
	Path_Out,
	Sq_Shadowing,
	Pair_Any,  // arity 2: NAME VALUE
	Pair_File, // arity 2: NAME FILE
}

@(private)
Comp_Flag :: struct {
	long:       string,
	short:      string,
	desc:       string,
	val:        Comp_Val,
	scopes:     Comp_Scopes,
	group:      Root_Help_Group,
	hint:       string,
	repeatable: bool,
	hidden:     bool,
}

@(private)
Comp_Cmd :: struct {
	name: string,
	desc: string,
}

@(private, rodata)
COMP_SUBCOMMANDS := [?]Comp_Cmd{
	{"check",       "Validate syntax, duplicate keys, schemas, or filters"},
	{"fmt",         "Format or convert structured data files"},
	{"edit",        "Edit structured data files in place or via patch"},
	{"diff",        "Compare structured documents or schemas"},
	{"merge",       "Perform 3-way syntax- and schema-aware structural merge"},
	{"inspect",     "Inspect schema and metadata of any supported format"},
	{"schema",      "Infer, sample, emit Odin (odin), or diff schemas"},
	{"config",      "Print, validate, or export schema for project configuration"},
	{"serve",       "Run persistent NDJSON server over a socket, named pipe, or --stdio"},
	{"db",          "Manage a directory-backed indexed multi-format filestore (.stdb/)"},
	{"completions", "Generate shell completion scripts"},
	{"help",        "Show help for stury or a subcommand"},
}

@(private, rodata)
COMP_SCHEMA_VERBS := [?]Comp_Cmd{
	{"infer",  "Infer a JSON Schema from input documents"},
	{"sample", "Generate valid or invalid sample documents from a schema"},
	{"odin",   "Generate Odin struct types from a schema"},
	{"diff",   "Compare two schemas for compatibility"},
}

@(private, rodata)
COMP_DB_ACTIONS := [?]Comp_Cmd{
	{"init",    "Initialize a store directory, LOCK, and manifest.stdb"},
	{"put",     "Insert or replace a document from any supported format"},
	{"get",     "Retrieve a stored document (verbatim or converted via --to)"},
	{"edit",    "Edit a stored document in place with jq or --sq"},
	{"rm",      "Remove a document entry from the catalog"},
	{"mv",      "Rename a logical path and optionally update its alias"},
	{"ls",      "List stored entries from manifest.stdb"},
	{"stat",    "Show store-wide or per-file statistics"},
	{"compact", "Merge index deltas and garbage-collect unreferenced files"},
	{"sync",    "Incrementally sync a directory tree into the store"},
	{"export",  "Export stored documents back to a directory tree"},
	{"index",   "Manage persistent equality hash indexes (add, rm, ls)"},
	{"query",   "Query stored documents with jq, --sql, or --sq"},
	{"search",  "Fuzzy-search keys and string values across stored files"},
}

@(private, rodata)
COMP_DB_INDEX_ACTIONS := [?]Comp_Cmd{
	{"add", "Build and register an equality hash index on a stored file"},
	{"rm",  "Remove a registered index from the catalog"},
	{"ls",  "List registered indexes from manifest.stdb"},
}

// Single source of truth for CLI flag metadata across --help and bash, zsh, and fish completions.
// Hidden flags (binary) stay in COMP_FLAGS for arity/pattern generation but are skipped in help and completion candidates.
@(private, rodata)
COMP_FLAGS := [?]Comp_Flag{
	// Formats & framing
	{"from",            "",  "Input format", .Format_In, SC_ALL + {.Merge, .Db}, .Input, "", false, false},
	{"to",              "",  "Output format", .Format_Out, {.Root, .Fmt, .Edit, .Inspect, .Infer, .Sample, .Config, .Db}, .Output, "", false, false},
	{"output",          "o", "Write output atomically to file (infers format/compression from extension)", .File, SC_COMPRESS_OUT + {.Check, .Config, .Merge, .Db}, .Output, "", false, false},
	{"seq",             "",  "Use RFC 7464 JSON text sequences", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer}, .Input, "", false, false},
	{"dups",            "",  "Duplicate object key policy (default, last, first, all, refuse)", .Dups, SC_ALL + {.Serve, .Merge, .Db}, .Input, "", false, false},
	// Query & input modes
	{"null-input",      "n", "Use null as single input", .None, {.Root, .Check}, .Input, "", false, false},
	{"raw-input",       "R", "Read lines as raw strings", .None, {.Root, .Check, .Edit}, .Input, "", false, false},
	{"slurp",           "s", "Read all inputs into an array", .None, {.Root, .Check, .Edit, .Infer}, .Input, "", false, false},
	{"records",         "",  "Treat tabular/array input as per-record rows for check and schema infer", .None, {.Check, .Infer}, .General, "", false, false},
	{"from-file",       "f", "Read filter from file", .None, {.Root, .Check, .Edit, .Db}, .Query, "", false, false},
	{"library-path",    "L", "Search directory for jq modules", .Dir, {.Root, .Check, .Edit, .Serve}, .Query, "", true, false},
	{"arg",             "",  "Bind string variable", .Pair_Any, {.Root, .Check, .Edit}, .Query, "", true, false},
	{"argjson",         "",  "Bind JSON value variable", .Pair_Any, {.Root, .Check, .Edit}, .Query, "", true, false},
	{"rawfile",         "",  "Bind file contents as string variable", .Pair_File, {.Root, .Check, .Edit}, .Query, "", true, false},
	{"slurpfile",       "",  "Bind file values as array variable", .Pair_File, {.Root, .Check, .Edit}, .Query, "", true, false},
	{"with",            "",  "Bind named auxiliary input source", .Any, {.Root, .Check}, .Query, "<k=[fmt:]f>", true, false},
	{"args",            "",  "Remaining arguments as string array", .None, {.Root, .Edit}, .Query, "", false, false},
	{"jsonargs",        "",  "Remaining arguments as JSON array", .None, {.Root, .Edit}, .Query, "", false, false},
	{"jsonpath",        "",  "Evaluate filter as RFC 9535 JSONPath", .None, {.Root, .Check}, .Query, "", false, false},
	{"sql",             "",  "Evaluate filter as stateless SQL", .None, {.Root, .Check, .Db}, .Query, "", false, false},
	{"sq",              "",  "Evaluate filter as Stury Query (sq)", .None, {.Root, .Check, .Edit, .Db}, .Query, "", false, false},
	{"sq-shadowing-keywords", "", "sq keyword/builtin shadowing policy (disabled, warn, enforce, strict-enforce)", .Sq_Shadowing, {.Root, .Check, .Edit}, .Query, "", false, false},
	{"null-missing-columns", "", "Treat missing SQL columns as NULL instead of errors", .None, {.Root, .Check, .Db}, .Query, "", false, false},
	{"xpath",           "",  "Evaluate filter as W3C XPath 1.0", .None, {.Root}, .Query, "", false, false},
	{"xpath-ns",        "",  "Bind XML namespace prefix=uri for --xpath", .Any, {.Root}, .Query, "<p=uri>", true, false},
	{"css",             "",  "Evaluate filter as CSS selector with optional display function", .None, {.Root}, .Query, "", false, false},
	{"exit-status",     "e", "Set exit status based on last output", .None, {.Root, .Edit}, .Query, "", false, false},
	{"stream",          "",  "Parse input in streaming mode", .None, {.Root}, .Query, "", false, false},
	{"stream-errors",   "",  "Emit error events instead of stopping (requires --stream)", .None, {.Root}, .Query, "", false, false},
	{"follow",          "",  "Follow growing record-framed files, directories, or globs", .None, {.Root}, .Query, "", false, false},
	{"repl",            "",  "Interactive TTY-gated filter REPL for pipelines", .None, {.Root}, .Query, "", false, false},
	{"sample",          "",  "Reservoir-sample N records uniformly", .Any, {.Root}, .Query, "<N>", false, false},
	{"each",            "",  "Run filter per file with filename labels", .None, {.Root, .Check}, .Query, "", false, false},
	{"no-filename",     "",  "Omit filename labels with --each", .None, {.Root, .Check}, .Query, "", false, false},
	{"where",           "",  "Annotate output with source locations (record fallback for computed values)", .None, {.Root}, .Query, "", false, false},
	{"path-out",        "",  "Emit origin paths in dialect (jq, jsonpath, xpath, css); standalone or with --where", .Path_Out, {.Root}, .Query, "", false, false},
	{"explain",         "",  "Print execution plan to stderr", .None, {.Root}, .Query, "", false, false},
	{"explain-analyze", "",  "Print execution plan and runtime actuals to stderr", .None, {.Root}, .Query, "", false, false},
	{"explain-config",  "",  "Print matched project-config rules to stderr", .None, {.Check, .Fmt}, .Checks_CI, "", false, false},
	// Output layout & rendering
	{"compact-output",  "c", "Compact output", .None, SC_LAYOUT, .Output, "", false, false},
	{"indent",          "",  "Spaces per indent level (0..7, or -1 for tabs)", .Any, SC_LAYOUT, .Output, "<N>", false, false},
	{"tab",             "",  "Use tabs for indentation", .None, SC_LAYOUT, .Output, "", false, false},
	{"sort-keys",       "S", "Sort object keys on output", .None, SC_LAYOUT, .Output, "", false, false},
	{"ascii-output",    "a", "Escape non-ASCII characters in output", .None, SC_LAYOUT, .Output, "", false, false},
	{"color-output",    "C", "Colorize output (JSON, diff, --diff, --to table)", .None, {.Root, .Fmt, .Edit, .Diff, .Inspect, .Db}, .Output, "", false, false},
	{"monochrome-output", "M", "Disable colored output", .None, {.Root, .Fmt, .Edit, .Diff, .Inspect, .Db}, .Output, "", false, false},
	{"max-width",       "",  "Maximum display width for --to table and --to markdown", .Any, {.Root, .Fmt, .Inspect, .Db}, .Output, "<N>", false, false},
	{"raw-output",      "r", "Output raw strings without JSON quotes", .None, {.Root, .Db}, .Output, "", false, false},
	{"join-output",     "j", "Raw output without trailing newline", .None, {.Root}, .Output, "", false, false},
	{"raw-output0",     "",  "Raw output terminated by NUL byte", .None, {.Root}, .Output, "", false, false},
	{"unbuffered",      "",  "Flush output after each value", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Inspect}, .Output, "", false, false},
	{"binary",          "b", "No-op compatibility flag", .None, {.Root}, .General, "", false, true},
	// Compression & character encoding
	{"compress",        "",  "Compress output stream (none, auto, gz, zst, lz4)", .Compress, SC_COMPRESS_OUT, .Output, "", false, false},
	{"compress-level",  "",  "Output compression level (1..9)", .Any, SC_COMPRESS_OUT, .Output, "<N>", false, false},
	{"decompress",      "",  "Input decompression mode (auto, none, gz, zst, zlib, lz4, bz2, xz)", .Decompress, SC_ALL, .Input, "", false, false},
	{"zstd-dict",       "",  "Zstandard dictionary file for compress/decompress", .File, SC_ALL, .Input, "", false, false},
	{"encoding",        "",  "Input character encoding (auto, utf-8, utf-16le/be, utf-32le/be, latin1, windows-1252)", .Encoding, SC_ALL, .Input, "", false, false},
	{"encoding-lossy",  "",  "Replace invalid byte sequences with U+FFFD during transcoding", .None, SC_ALL, .Tolerances, "", false, false},
	// Project config
	{"config",          "",  "Load explicit project configuration file", .File, SC_ALL + {.Config, .Serve, .Merge, .Db}, .Checks_CI, "", false, false},
	{"no-config",       "",  "Disable project configuration discovery", .None, SC_ALL + {.Config, .Serve, .Merge, .Db}, .Checks_CI, "", false, false},
	{"no-file-refs",    "",  "Disable SQL quoted file URI table loads", .None, {.Root}, .Query, "", false, false},
	// Walking
	{"glob",            "g", "Filter walked directory files by glob", .Any, SC_WALK + {.Db}, .Input, "<pat>", true, false},
	{"files-from",      "",  "Read input file paths from file", .File, SC_WALK, .Input, "", false, false},
	{"no-ignore",       "",  "Do not honor .gitignore, .ignore, or .sturyignore when walking", .None, SC_WALK + {.Db}, .Input, "", false, false},
	// Format-specific options
	{"non-finite",      "",  "Tolerate NaN and Infinity in JSON/JSONC input", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Merge, .Infer}, .Tolerances, "", false, false},
	{"xml-arrays",      "",  "XML repeated-element array policy (auto, always, schema)", .Xml_Arrays, {.Root, .Check, .Fmt}, .Input, "", false, false},
	{"with-attrs",      "",  "Materialize XML/HTML attributes as @attr object keys", .None, {.Root, .Fmt, .Infer}, .Input, "", false, false},
	{"root",            "",  "Wrap XML output in synthetic <NAME> root element", .Any, {.Root, .Fmt, .Edit, .Inspect, .Sample}, .Output, "<name>", false, false},
	{"xml-mixed",       "",  "Allow lossy mixed-content projection (reject, allow)", .Xml_Mixed, {.Root, .Fmt}, .Output, "", false, false},
	{"xinclude",        "",  "Expand W3C XInclude 1.0 directives in XML input", .None, {.Root, .Check, .Fmt, .Diff, .Schema_Diff, .Infer}, .Input, "", false, false},
	{"xinclude-base",   "",  "Sandbox root directory for --xinclude resolution", .Dir, {.Root, .Check, .Fmt, .Diff, .Schema_Diff, .Infer}, .Input, "", false, false},
	{"unread-entities", "",  "Tolerate unknown XML entities", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Merge, .Infer}, .Tolerances, "", false, false},
	{"yaml-schema",     "",  "YAML tag resolution dialect (core, json, failsafe, 1.1)", .Yaml_Schema, SC_YAML_IN + {.Merge}, .Input, "", false, false},
	{"out-yaml-schema", "",  "Output YAML tag resolution dialect (core, json, 1.1)", .Out_Yaml_Schema, {.Root, .Fmt, .Edit, .Infer, .Sample}, .Output, "", false, false},
	{"delimiter",       "",  "Input DSV field delimiter", .Any, SC_DSV_IN + {.Db}, .Input, "<c>", false, false},
	{"comment",         "",  "Input DSV comment character", .Any, SC_DSV_IN, .Input, "<c>", false, false},
	{"no-header",       "",  "Treat CSV/TSV/XLSX/ODS input as headerless", .None, SC_DSV_IN + {.Db}, .Input, "", false, false},
	{"out-sheet",       "",  "Worksheet name for single-sheet XLSX/ODS output", .Any, {.Root, .Fmt}, .Output, "", false, false},
	{"all-sheets",      "",  "Read all worksheets as an object (XLSX/ODS)", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, .Input, "", false, false},
	{"header-row",      "",  "1-based worksheet row holding the header (XLSX/ODS)", .Any, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, .Input, "<N>", false, false},
	{"skip-hidden-sheets", "", "Omit hidden/veryHidden sheets on XLSX/ODS reads", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, .Input, "", false, false},
	{"skip-hidden-rows", "", "Omit hidden rows on XLSX/ODS reads", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, .Input, "", false, false},
	{"skip-hidden-cols", "", "Omit hidden columns on XLSX/ODS reads", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, .Input, "", false, false},
	{"fill-merged",     "",  "Fill covered merged cells with top-left value (XLSX/ODS)", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, .Input, "", false, false},
	{"xlsx-freeze-header", "", "Freeze row 1 header pane on XLSX output", .None, {.Root, .Fmt}, .Output, "", false, false},
	{"xlsx-autofilter", "",  "Add Excel autoFilter covering written table on XLSX output", .None, {.Root, .Fmt}, .Output, "", false, false},
	{"xlsx-auto-width", "",  "Auto-size column widths on XLSX output", .None, {.Root, .Fmt}, .Output, "", false, false},
	{"xlsx-shared-strings", "", "Deduplicate strings via xl/sharedStrings.xml on XLSX output", .None, {.Root, .Fmt}, .Output, "", false, false},
	{"infer",           "",  "Infer scalar types in CSV/TSV/XML/HTML", .None, SC_DSV_IN + {.Db}, .Input, "", false, false},
	{"ragged",          "",  "Tolerate ragged CSV/TSV rows", .None, SC_DSV_IN, .Tolerances, "", false, false},
	{"lazy-quotes",     "",  "Tolerate bare quotes in CSV/TSV", .None, SC_DSV_IN, .Tolerances, "", false, false},
	{"out-delimiter",   "",  "Output DSV field delimiter", .Any, SC_DSV_OUT, .Output, "<c>", false, false},
	{"out-comment",     "",  "Output DSV comment character", .Any, SC_DSV_OUT, .Output, "<c>", false, false},
	{"out-no-header",   "",  "Omit header row on CSV/TSV/table output", .None, SC_DSV_OUT, .Output, "", false, false},
	{"crlf",            "",  "Use CRLF line endings on CSV/TSV output", .None, SC_DSV_OUT, .Output, "", false, false},
	{"grow-header",     "",  "Allow new CSV/TSV columns while streaming", .None, {.Root, .Fmt, .Edit}, .Output, "", false, false},
	// Schema, check, baselines & CI reporting
	{"filter",          "",  "Statically check filter against --schema", .Any, {.Check}, .Modes, "<expr>", false, false},
	{"canonical-jcs",   "",  "Validate strict RFC 8785 canonical JSON (JCS)", .None, {.Check}, .Checks_CI, "", false, false},
	{"warn",            "",  "Emit HTML parse errors as warnings and exit 0", .None, {.Check}, .Checks_CI, "", false, false},
	{"schema",          "",  "Schema file (JSON Schema, SQL DDL, XSD, DTD)", .File, {.Root, .Check, .Fmt, .Merge}, .Checks_CI, "", false, false},
	{"table",           "",  "Select SQL DDL schema table name", .Any, {.Root, .Check, .Fmt, .Schema_Diff, .Sample, .Odin}, .Checks_CI, "<name>", false, false},
	{"schema-ref",      "",  "Base directory for external schema references", .Dir, SC_SCHEMA_OPTS + {.Serve, .Merge}, .Checks_CI, "", false, false},
	{"schema-draft",    "",  "JSON Schema draft version (4, 6, 7, 2019-09, 2020-12)", .Schema_Draft, SC_SCHEMA_OPTS + {.Serve, .Merge}, .Checks_CI, "", false, false},
	{"format-assert",   "",  "Enforce JSON Schema format assertions", .None, SC_SCHEMA_OPTS + {.Serve, .Merge}, .Checks_CI, "", false, false},
	{"no-format",       "",  "Disable assertion for listed JSON Schema format(s)", .Any, SC_SCHEMA_OPTS + {.Serve, .Merge}, .Checks_CI, "<fmt,...>", true, false},
	{"max-errors",      "",  "Maximum validation errors to report", .Any, {.Check, .Fmt}, .Checks_CI, "<N>", false, false},
	{"report",          "",  "Diagnostic report format (lines, json, sarif, github, gitlab, junit)", .Report, {.Check, .Fmt, .Edit, .Diff, .Schema_Diff}, .Checks_CI, "", false, false},
	{"redact",          "",  "Redact values at RFC 6901 JSON Pointer", .Any, {.Check, .Fmt, .Edit, .Diff}, .Checks_CI, "</ptr>", true, false},
	{"baseline",        "",  "Suppress findings recorded in baseline file", .File, {.Check}, .Checks_CI, "", false, false},
	{"update-baseline", "",  "Write current findings to baseline file", .File, {.Check}, .Checks_CI, "", false, false},
	{"no-baseline",     "",  "Ignore configured baseline for this run", .None, {.Check}, .Checks_CI, "", false, false},
	{"baseline-root",   "",  "Root directory anchoring baseline and report paths", .Dir, {.Check, .Fmt, .Edit}, .Checks_CI, "", false, false},
	// Format, edit, diff & schema subverbs
	{"in-place",        "i", "Rewrite files in place atomically", .None, {.Fmt, .Edit}, .Modes, "", false, false},
	{"recursive",       "",  "Allow --in-place to walk and rewrite directories", .None, {.Fmt, .Edit}, .Modes, "", false, false},
	{"yes",             "y", "Skip confirmation prompt for --in-place --recursive", .None, {.Fmt, .Edit}, .Modes, "", false, false},
	{"check",           "",  "Exit 1 if any file would change", .None, {.Fmt, .Edit}, .Modes, "", false, false},
	{"check",           "",  "Validate the active config", .None, {.Config}, .Modes, "", false, false},
	{"diff",            "d", "Preview changes without modifying files", .None, {.Fmt, .Edit}, .Modes, "", false, false},
	{"range",           "",  "Format 1-based L:C-L:C line:column range", .Any, {.Fmt}, .Modes, "<L:C-L:C>", false, false},
	{"reflow",          "",  "Reflow layout on edit conflicts or alias unshare", .None, {.Edit, .Merge}, .Modes, "", false, false},
	{"edit-anchors",    "",  "Edit YAML anchor definitions in place so aliases follow", .None, {.Edit, .Merge}, .Modes, "", false, false},
	{"overwrite-formulas", "", "Allow overwriting spreadsheet formula cells with literal values", .None, {.Edit}, .Modes, "", false, false},
	{"doc-where",       "",  "Apply edit only to documents where jq predicate EXPR is truthy", .Any, {.Edit}, .Modes, "<expr>", false, false},
	{"patch",           "",  "Apply RFC 6902 JSON Patch file", .File, {.Edit}, .Modes, "", false, false},
	{"merge-patch",     "",  "Apply RFC 7396 JSON Merge Patch file", .File, {.Edit}, .Modes, "", false, false},
	{"emit-patch",      "",  "Emit RFC 6902 JSON Patch", .None, {.Diff}, .Modes, "", false, false},
	{"emit-merge-patch","",  "Emit RFC 7396 JSON Merge Patch", .None, {.Diff}, .Modes, "", false, false},
	{"facts",           "",  "Include comments/tags/anchors or report dropped facts", .None, {.Root, .Fmt, .Edit, .Diff, .Merge}, .Output, "", false, false},
	{"set",             "",  "Compare arrays as unordered sets", .None, {.Diff}, .Modes, "", false, false},
	{"position",        "",  "Compare arrays strictly by index", .None, {.Diff}, .Modes, "", false, false},
	{"key",             "",  "Match array objects by member key", .Any, {.Diff, .Merge}, .Modes, "<[path=]k>", true, false},
	// 3-way merge (`merge`)
	{"git",             "",  "Git custom merge driver mode (atomically overwrites <ours>)", .None, {.Merge}, .Modes, "", false, false},
	{"install-git",     "",  "Print ready-to-paste gitconfig and .gitattributes snippets", .None, {.Merge}, .Modes, "", false, false},
	{"target-path",     "",  "Logical repository file path for format/config lookup (Git %P)", .File, {.Merge}, .Modes, "<path>", false, false},
	{"marker-size",     "",  "Conflict marker width in characters (Git %L, default 7)", .Any, {.Merge}, .Modes, "<N>", false, false},
	{"ours",            "",  "Resolve conflicts by favoring ours", .None, {.Merge}, .Modes, "", false, false},
	{"theirs",          "",  "Resolve conflicts by favoring theirs", .None, {.Merge}, .Modes, "", false, false},
	{"diff3",           "",  "Emit diff3 base section (|||||||) in conflict markers", .None, {.Merge}, .Modes, "", false, false},
	{"no-fallback",     "",  "Fail instead of falling back to line-based diff3", .None, {.Merge}, .Modes, "", false, false},
	{"ours-label",      "",  "Conflict marker label for ours side", .Any, {.Merge}, .Modes, "<label>", false, false},
	{"base-label",      "",  "Conflict marker label for base side", .Any, {.Merge}, .Modes, "<label>", false, false},
	{"theirs-label",    "",  "Conflict marker label for theirs side", .Any, {.Merge}, .Modes, "<label>", false, false},
	{"ignore-path",     "",  "Ignore differences at RFC 6901 JSON Pointer (supports * wildcard)", .Any, {.Diff}, .Modes, "", true, false},
	{"shape",           "",  "Compare inferred schemas of two documents", .None, {.Diff, .Schema_Diff}, .Modes, "", false, false},
	{"compat",          "",  "Schema compatibility check mode (backward, forward, full)", .Compat, {.Diff, .Schema_Diff}, .Modes, "", false, false},
	{"allow-unknown",   "",  "Exit 0 when --compat verdict is Unknown (fail only on Incompatible)", .None, {.Diff, .Schema_Diff}, .Modes, "", false, false},
	{"ranges",          "",  "Record observed numeric and string bounds", .None, {.Diff, .Schema_Diff, .Infer}, .Modes, "", false, false},
	{"seed",            "",  "Deterministic RNG seed", .Any, {.Root, .Sample}, .Query, "<N>", false, false},
	{"count",           "",  "Number of samples to generate", .Any, {.Sample}, .Modes, "<N>", false, false},
	{"depth",           "",  "Maximum sample nesting depth (1..32, default 8)", .Any, {.Sample}, .Modes, "<N>", false, false},
	{"invalid",         "",  "Generate schema-violating samples", .None, {.Sample}, .Modes, "", false, false},
	{"comments",        "",  "Emit schema descriptions as comments", .None, {.Sample}, .Modes, "", false, false},
	{"package",         "",  "Generated Odin package name", .Any, {.Odin}, .Modes, "<name>", false, false},
	// Persistent server (`serve`)
	{"socket",            "",  "Unix domain socket path or Windows named pipe (\\\\.\\pipe\\<name>) to listen on", .File, {.Serve}, .Serve, "", false, false},
	{"stdio",             "",  "Serve NDJSON requests over stdin/stdout instead of a socket/pipe", .None, {.Serve}, .Serve, "", false, false},
	{"max-cache",         "",  "Maximum cached compiled filters and schemas (0 disables)", .Any, {.Serve}, .Serve, "<N>", false, false},
	{"max-request-bytes", "",  "Maximum NDJSON request line size in bytes", .Any, {.Serve}, .Serve, "<N>", false, false},
	{"idle-timeout",      "",  "Exit after milliseconds with no active connections (0 disables)", .Any, {.Serve}, .Serve, "<ms>", false, false},
	{"conn-timeout",      "",  "Per-connection read idle timeout in milliseconds (0 disables)", .Any, {.Serve}, .Serve, "<ms>", false, false},
	{"request-timeout",   "",  "Per-request evaluation timeout in milliseconds (0 disables)", .Any, {.Serve}, .Serve, "<ms>", false, false},
	{"max-conns",         "",  "Maximum concurrent client connections", .Any, {.Serve}, .Serve, "<N>", false, false},
	{"allow-files",       "",  "Allow contained file paths, jq imports, and external $ref loads", .None, {.Serve}, .Serve, "", false, false},
	// Store (`db`)
	{"alias",             "",  "Logical short alias for a stored file", .Any, {.Db}, .Db, "<name>", false, false},
	{"tag",               "",  "Attach a tag to a stored file (repeatable)", .Any, {.Db}, .Db, "<tag>", true, false},
	{"keep-raw",          "",  "Always store Zstd raw text sidecar for byte-verbatim edits", .None, {.Db}, .Db, "", false, false},
	{"no-keep-raw",       "",  "Do not store Zstd raw text sidecar", .None, {.Db}, .Db, "", false, false},
	{"prefix",            "",  "Filter listed store paths by prefix", .Any, {.Db}, .Db, "<prefix>", false, false},
	{"delete",            "",  "Remove store entries missing from synced directory", .None, {.Db}, .Db, "", false, false},
	{"force",             "",  "Overwrite or delete locally edited entries during db sync", .None, {.Db}, .Db, "", false, false},
	{"changed",           "",  "Export only entries modified since last export", .None, {.Db}, .Db, "", false, false},
	{"file",              "",  "Target file path or alias for db index add or db query", .Any, {.Db}, .Db, "<ref>", false, false},
	{"path",              "",  "Column name or RFC 6901 JSON Pointer for db index add", .Any, {.Db}, .Db, "<path>", false, false},
	{"unique",            "",  "Enforce uniqueness on non-null indexed keys", .None, {.Db}, .Db, "", false, false},
	{"limit",             "",  "Maximum number of hits returned by db search (default 20)", .Any, {.Db}, .Db, "<N>", false, false},
	{"keys-only",         "",  "Match keys only in db search", .None, {.Db}, .Db, "", false, false},
	{"values-only",       "",  "Match string values only in db search", .None, {.Db}, .Db, "", false, false},
	// Resilience & resource budgets
	{"skip-bad",        "",  "Skip malformed records", .None, {.Root, .Check, .Fmt, .Infer}, .Budgets, "", false, false},
	{"quarantine",      "",  "Write bad or invalid records to JSONL file", .File, {.Root, .Check, .Fmt, .Infer}, .Budgets, "", false, false},
	{"threads",         "",  "Number of worker threads", .Any, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, .Budgets, "<N>", false, false},
	{"max-depth",       "",  "Maximum container nesting depth", .Any, SC_ALL + {.Serve, .Merge, .Db}, .Budgets, "<N>", false, false},
	{"max-memory",      "",  "Maximum memory budget in bytes", .Any, SC_ALL + {.Serve, .Merge, .Db}, .Budgets, "<N>", false, false},
	{"max-steps",       "",  "Maximum jq execution steps", .Any, {.Root, .Check, .Edit, .Serve, .Db}, .Budgets, "<N>", false, false},
	{"max-nodes",       "",  "Maximum tape node budget", .Any, SC_ALL + {.Serve, .Merge, .Db}, .Budgets, "<N>", false, false},
	{"expansion-limit", "",  "Maximum YAML alias or XML entity expansion budget", .Any, SC_ALL + {.Serve, .Db}, .Budgets, "<N>", false, false},
	// Meta
	{"build-configuration", "", "Print build configuration", .None, {.Root}, .General, "", false, false},
	{"version",         "V", "Print version", .None, {.Root}, .General, "", false, false},
	{"help",            "h", "Show help", .None, SC_ALL + {.Config, .Serve, .Merge, .Db}, .General, "", false, false},
}

// Collects deduplicated format (and optional renderer) names into `out`, returning the count written.
@(private, optimization_mode = "favor_size")
collect_format_names :: proc "contextless" (out: []string, include_renderers: bool) -> int {
	n := 0
	add :: proc "contextless" (buf: []string, n: ^int, w: string) {
		for v in buf[:n^] { if v == w { return } }
		if n^ < len(buf) { buf[n^] = w; n^ += 1 }
	}
	for id in engine.Format_Id {
		e, ok := engine.entry_of_id(id)
		if !ok || e.name == "" { continue }
		add(out, &n, e.name)
		for a in e.aliases { add(out, &n, a) }
		if id == .Json && include_renderers {
			add(out, &n, "json:jcs")
		}
	}
	if include_renderers {
		add(out, &n, "table")
		add(out, &n, "markdown")
		add(out, &n, "md")
	}
	return n
}

@(private = "file", optimization_mode = "favor_size")
build_format_words :: proc(include_renderers: bool, alloc: runtime.Allocator) -> string {
	names: [128]string = ---
	n := collect_format_names(names[:], include_renderers)
	return strings.join(names[:n], " ", alloc)
}

@(private, optimization_mode = "favor_size")
scope_flag_words :: proc(scope: Comp_Scope, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 512, alloc)
	for f in COMP_FLAGS {
		if scope not_in f.scopes { continue }
		if f.hidden { continue }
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

@(private, optimization_mode = "favor_size")
flags_pattern_for_val :: proc(vals: bit_set[Comp_Val], include_short: bool, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 256, alloc)
	seen := make(map[string]bool, 32, alloc)
	defer delete(seen)
	for f in COMP_FLAGS {
		if f.val not_in vals { continue }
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

@(private)
Comp_Domains :: struct {
	from_fmts:         string,
	to_fmts:           string,
	reports:           string,
	compats:           string,
	xml_arrays:        string,
	xml_mixed:         string,
	yaml_schemas:      string,
	out_yaml_schemas:  string,
	dups:              string,
	drafts:            string,
	compress:          string,
	decompress:        string,
	encodings:         string,
	path_outs:         string,
	sq_shadowings:     string,
	shells:            string,
	subcmds:           string,
	subcmds_pat:       string,
	sverbs:            string,
	sverbs_pat:        string,
	db_actions:           string,
	db_actions_pat:       string,
	db_index_actions:     string,
	db_index_actions_pat: string,
	help_topics:          string,
}

@(private = "file", optimization_mode = "favor_size")
join_cmd_names :: proc(cmds: []Comp_Cmd, sep: u8, alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 128, alloc)
	for c in cmds {
		if strings.builder_len(sb) > 0 { strings.write_byte(&sb, sep) }
		strings.write_string(&sb, c.name)
	}
	return strings.to_string(sb)
}

@(private = "file", optimization_mode = "favor_size")
build_help_topics_words :: proc(alloc: runtime.Allocator) -> string {
	sb := strings.builder_make(0, 256, alloc)
	for c in COMP_SUBCOMMANDS {
		if c.name == "help" { continue }
		if strings.builder_len(sb) > 0 { strings.write_byte(&sb, ' ') }
		strings.write_string(&sb, c.name)
	}
	for e in HELP_TOPICS { if e.complete { strings.write_byte(&sb, ' '); strings.write_string(&sb, e.name) } }
	return strings.to_string(sb)
}

@(private, optimization_mode = "favor_size")
run_completions :: proc(o: ^Options, stdout_w, stderr_w: io.Writer, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	shell := o.files[0]
	dom := Comp_Domains{
		from_fmts         = build_format_words(false, alloc),
		to_fmts           = build_format_words(true, alloc),
		reports           = strings.join(REPORT_CHOICES[:], " ", alloc),
		compats           = strings.join(COMPAT_CHOICES[:], " ", alloc),
		xml_arrays        = strings.join(XML_ARRAYS_CHOICES[:], " ", alloc),
		xml_mixed         = strings.join(XML_MIXED_CHOICES[:], " ", alloc),
		yaml_schemas      = strings.join(YAML_SCHEMA_CHOICES[:], " ", alloc),
		out_yaml_schemas  = strings.join(OUT_YAML_SCHEMA_CHOICES[:], " ", alloc),
		dups              = strings.join(DUPS_CHOICES[:], " ", alloc),
		drafts            = strings.join(SCHEMA_DRAFT_CHOICES[:], " ", alloc),
		compress          = strings.join(COMPRESS_CHOICES[:], " ", alloc),
		decompress        = strings.join(DECOMPRESS_CHOICES[:], " ", alloc),
		encodings         = strings.join(ENCODING_CHOICES[:], " ", alloc),
		path_outs         = strings.join(PATH_OUT_CHOICES[:], " ", alloc),
		sq_shadowings     = strings.join(SQ_SHADOWING_CHOICES[:], " ", alloc),
		shells            = strings.join(SHELL_CHOICES[:], " ", alloc),
		subcmds           = join_cmd_names(COMP_SUBCOMMANDS[:], ' ', alloc),
		subcmds_pat       = join_cmd_names(COMP_SUBCOMMANDS[:], '|', alloc),
		sverbs            = join_cmd_names(COMP_SCHEMA_VERBS[:], ' ', alloc),
		sverbs_pat        = join_cmd_names(COMP_SCHEMA_VERBS[:], '|', alloc),
		db_actions           = join_cmd_names(COMP_DB_ACTIONS[:], ' ', alloc),
		db_actions_pat       = join_cmd_names(COMP_DB_ACTIONS[:], '|', alloc),
		db_index_actions     = join_cmd_names(COMP_DB_INDEX_ACTIONS[:], ' ', alloc),
		db_index_actions_pat = join_cmd_names(COMP_DB_INDEX_ACTIONS[:], '|', alloc),
		help_topics          = build_help_topics_words(alloc),
	}
	defer {
		for s in ([?]string{
			dom.from_fmts, dom.to_fmts, dom.reports,
			dom.compats, dom.xml_arrays, dom.xml_mixed, dom.yaml_schemas, dom.out_yaml_schemas,
			dom.dups, dom.drafts, dom.compress, dom.decompress, dom.encodings, dom.path_outs, dom.sq_shadowings, dom.shells,
			dom.subcmds, dom.subcmds_pat, dom.sverbs, dom.sverbs_pat, dom.db_actions, dom.db_actions_pat, dom.db_index_actions, dom.db_index_actions_pat, dom.help_topics,
		}) { delete(s, alloc) }
	}

	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)
	ok := false
	switch shell {
	case "bash": ok = write_completions_bash(&osink, dom, alloc)
	case "zsh":  ok = write_completions_zsh(&osink, dom, alloc)
	case "fish": ok = write_completions_fish(&osink, dom, alloc)
	}
	if !ok || !out_stream_flush(&osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_OK
}
