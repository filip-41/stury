package cli

import "base:runtime"
import "core:fmt"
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
	Inspect,
	Schema_Diff,
	Infer,
	Sample,
	Odin,
	Config,
	Serve,
}

@(private = "file")
Comp_Scopes :: bit_set[Comp_Scope]

@(private = "file")
SC_ALL :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Inspect, .Schema_Diff, .Infer, .Sample, .Odin}
@(private = "file")
SC_WALK :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Inspect, .Infer}
@(private = "file")
SC_DSV_IN :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Inspect, .Infer}
@(private = "file")
SC_DSV_OUT :: Comp_Scopes{.Root, .Fmt, .Sample}
@(private = "file")
SC_YAML_IN :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}
@(private = "file")
SC_LAYOUT :: Comp_Scopes{.Root, .Fmt, .Edit, .Inspect, .Infer, .Sample}
@(private = "file")
SC_BUDGET :: Comp_Scopes{.Root, .Check, .Fmt, .Edit, .Diff, .Inspect, .Schema_Diff, .Infer, .Sample, .Odin}
@(private = "file")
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
	Dups,
	Schema_Draft,
	Compress,
	Decompress,
	Encoding,
	Path_Out,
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
	{"validate",    "Alias for check"},
	{"fmt",         "Format or convert structured data files"},
	{"edit",        "Edit structured data files in place or via patch"},
	{"diff",        "Compare structured documents or schemas"},
	{"inspect",     "Inspect schema and metadata of any supported format"},
	{"schema",      "Infer, sample, emit Odin (odin), check, or diff schemas"},
	{"config",      "Print, validate, initialize, or export schema for project configuration"},
	{"serve",       "Run persistent NDJSON server over a socket, named pipe, or --stdio"},
	{"completions", "Generate shell completion scripts"},
	{"help",        "Show help for stury or a subcommand"},
}

@(private, rodata)
COMP_SCHEMA_VERBS := [?]Comp_Cmd{
	{"infer",  "Infer a JSON Schema from input documents"},
	{"sample", "Generate valid or invalid sample documents from a schema"},
	{"odin",   "Generate Odin struct types from a schema"},
	{"check",  "Validate input documents or filters against a schema"},
	{"diff",   "Compare two schemas for compatibility"},
}

// Single source of truth for CLI flag metadata across --help and bash, zsh, and fish completions.
// Hidden flags (binary, plan-out, plan-file) stay in COMP_FLAGS for arity/pattern generation but are skipped in help and completion candidates.
@(private, rodata)
COMP_FLAGS := [?]Comp_Flag{
	// Formats & framing
	{"from",            "",  "Input format", .Format_In, SC_ALL, false, false},
	{"to",              "",  "Output format", .Format_Out, {.Root, .Fmt, .Edit, .Inspect, .Infer, .Sample}, false, false},
	{"output",          "o", "Write output atomically to file (infers format/compression from extension)", .File, SC_COMPRESS_OUT + {.Check, .Config}, false, false},
	{"seq",             "",  "Use RFC 7464 JSON text sequences", .None, {.Root, .Check, .Fmt, .Edit, .Diff}, false, false},
	{"dups",            "",  "Duplicate object key policy (default, last, first, all, refuse)", .Dups, SC_BUDGET + {.Serve}, false, false},
	// Query & input modes
	{"null-input",      "n", "Use null as single input", .None, {.Root, .Check}, false, false},
	{"raw-input",       "R", "Read lines as raw strings", .None, {.Root, .Check, .Edit}, false, false},
	{"slurp",           "s", "Read all inputs into an array", .None, {.Root, .Check, .Edit, .Infer}, false, false},
	{"records",         "",  "Treat tabular/array input as per-record rows for check and schema infer", .None, {.Check, .Infer}, false, false},
	{"from-file",       "f", "Read filter from file", .None, {.Root, .Check, .Edit}, false, false},
	{"library-path",    "L", "Search directory for jq modules", .Dir, {.Root, .Check, .Edit, .Serve}, true, false},
	{"arg",             "",  "Bind string variable", .Pair_Any, {.Root, .Check, .Edit}, true, false},
	{"argjson",         "",  "Bind JSON value variable", .Pair_Any, {.Root, .Check, .Edit}, true, false},
	{"rawfile",         "",  "Bind file contents as string variable", .Pair_File, {.Root, .Check, .Edit}, true, false},
	{"slurpfile",       "",  "Bind file values as array variable", .Pair_File, {.Root, .Check, .Edit}, true, false},
	{"with",            "",  "Bind named auxiliary input source", .Any, {.Root, .Check}, true, false},
	{"args",            "",  "Remaining arguments as string array", .None, {.Root, .Edit}, false, false},
	{"jsonargs",        "",  "Remaining arguments as JSON array", .None, {.Root, .Edit}, false, false},
	{"jsonpath",        "",  "Evaluate filter as RFC 9535 JSONPath", .None, {.Root, .Check}, false, false},
	{"sql",             "",  "Evaluate filter as stateless SQL", .None, {.Root, .Check}, false, false},
	{"null-missing-columns", "", "Treat missing SQL columns as NULL instead of errors", .None, {.Root, .Check}, false, false},
	{"xpath",           "",  "Evaluate filter as W3C XPath 1.0", .None, {.Root}, false, false},
	{"xpath-ns",        "",  "Bind XML namespace prefix=uri for --xpath", .Any, {.Root}, true, false},
	{"css",             "",  "Evaluate filter as CSS selector with optional display function", .None, {.Root}, false, false},
	{"exit-status",     "e", "Set exit status based on last output", .None, {.Root, .Edit}, false, false},
	{"stream",          "",  "Parse input in streaming mode", .None, {.Root}, false, false},
	{"stream-errors",   "",  "Emit in-band structured error envelopes for bad records (or error events with --stream)", .None, {.Root}, false, false},
	{"follow",          "",  "Follow growing record-framed files, directories, or globs", .None, {.Root}, false, false},
	{"repl",            "",  "Interactive TTY-gated filter REPL for pipelines", .None, {.Root}, false, false},
	{"sample",          "",  "Reservoir-sample N records uniformly", .Any, {.Root}, false, false},
	{"each",            "",  "Run filter per file with filename labels", .None, {.Root, .Check}, false, false},
	{"no-filename",     "",  "Omit filename labels with --each", .None, {.Root, .Check}, false, false},
	{"where",           "",  "Annotate output with source locations (record fallback for computed values)", .None, {.Root}, false, false},
	{"path-out",        "",  "Emit origin paths in dialect (jq, jsonpath, xpath, css); standalone or with --where", .Path_Out, {.Root}, false, false},
	{"explain",         "",  "Print execution plan to stderr", .None, {.Root}, false, false},
	{"explain-analyze", "",  "Print execution plan and runtime actuals to stderr", .None, {.Root}, false, false},
	{"explain-config",  "",  "Print matched project-config rules to stderr", .None, {.Check, .Fmt}, false, false},
	{"plan-out",        "",  "Write execution plan pin file", .File, {.Root}, false, true},
	{"plan-file",       "",  "Verify execution against plan pin file", .File, {.Root}, false, true},
	// Output layout & rendering
	{"compact-output",  "c", "Compact output", .None, SC_LAYOUT, false, false},
	{"indent",          "",  "Spaces per indent level (0..7, or -1 for tabs)", .Any, SC_LAYOUT, false, false},
	{"tab",             "",  "Use tabs for indentation", .None, SC_LAYOUT, false, false},
	{"sort-keys",       "S", "Sort object keys on output", .None, {.Root, .Fmt, .Edit, .Inspect, .Infer, .Sample}, false, false},
	{"ascii-output",    "a", "Escape non-ASCII characters in output", .None, {.Root, .Fmt, .Edit, .Inspect, .Infer, .Sample}, false, false},
	{"color-output",    "C", "Colorize output (JSON, diff, --diff, --to table)", .None, {.Root, .Fmt, .Edit, .Diff, .Inspect}, false, false},
	{"monochrome-output", "M", "Disable colored output", .None, {.Root, .Fmt, .Edit, .Diff, .Inspect}, false, false},
	{"max-width",       "",  "Maximum display width for --to table and --to markdown", .Any, {.Root, .Fmt, .Inspect}, false, false},
	{"raw-output",      "r", "Output raw strings without JSON quotes", .None, {.Root}, false, false},
	{"join-output",     "j", "Raw output without trailing newline", .None, {.Root}, false, false},
	{"raw-output0",     "",  "Raw output terminated by NUL byte", .None, {.Root}, false, false},
	{"unbuffered",      "",  "Flush output after each value", .None, {.Root, .Inspect}, false, false},
	{"binary",          "b", "No-op compatibility flag", .None, {.Root}, false, true},
	// Compression & character encoding
	{"compress",        "",  "Compress output stream (none, auto, gz, zst, lz4)", .Compress, SC_COMPRESS_OUT, false, false},
	{"compress-level",  "",  "Output compression level (1..9)", .Any, SC_COMPRESS_OUT, false, false},
	{"decompress",      "",  "Input decompression mode (auto, none, gz, zst, zlib, lz4, bz2, xz)", .Decompress, SC_ALL, false, false},
	{"zstd-dict",       "",  "Zstandard dictionary file for compress/decompress", .File, SC_ALL, false, false},
	{"encoding",        "",  "Input character encoding (auto, utf-8, utf-16le/be, utf-32le/be, latin1, windows-1252)", .Encoding, SC_ALL, false, false},
	{"encoding-lossy",  "",  "Replace invalid byte sequences with U+FFFD during transcoding", .None, SC_ALL, false, false},
	// Project config
	{"config",          "",  "Load explicit project configuration file", .File, SC_ALL + {.Config, .Serve}, false, false},
	{"no-config",       "",  "Disable project configuration discovery", .None, SC_ALL + {.Config, .Serve}, false, false},
	{"no-file-refs",    "",  "Disable SQL quoted file URI table loads", .None, {.Root}, false, false},
	// Walking
	{"glob",            "g", "Filter walked directory files by glob", .Any, SC_WALK, true, false},
	{"files-from",      "",  "Read input file paths from file", .File, SC_WALK, false, false},
	{"no-ignore",       "",  "Do not honor .gitignore, .ignore, or .sturyignore when walking", .None, SC_WALK, false, false},
	// Format-specific options
	{"non-finite",      "",  "Tolerate NaN and Infinity in JSON/JSONC input", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, false, false},
	{"xml-arrays",      "",  "XML repeated-element array policy (auto, always, schema)", .Xml_Arrays, {.Root, .Check, .Fmt, .Diff, .Infer}, false, false},
	{"with-attrs",      "",  "Materialize XML/HTML attributes as @attr object keys", .None, {.Root, .Fmt, .Infer}, false, false},
	{"root",            "",  "Wrap XML output in synthetic <NAME> root element", .Any, {.Root, .Fmt, .Edit, .Inspect, .Sample}, false, false},
	{"xml-mixed",       "",  "Allow lossy mixed-content projection (reject, allow)", .Xml_Mixed, {.Root, .Fmt}, false, false},
	{"xinclude",        "",  "Expand W3C XInclude 1.0 directives in XML input", .None, {.Root, .Check, .Fmt, .Diff, .Schema_Diff, .Infer}, false, false},
	{"xinclude-base",   "",  "Sandbox root directory for --xinclude resolution", .Dir, {.Root, .Check, .Fmt, .Diff, .Schema_Diff, .Infer}, false, false},
	{"unread-entities", "",  "Tolerate unknown XML entities", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, false, false},
	{"yaml-schema",     "",  "YAML tag resolution dialect (core, json, failsafe, 1.1)", .Yaml_Schema, SC_YAML_IN, false, false},
	{"delimiter",       "",  "Input DSV field delimiter", .Any, SC_DSV_IN, false, false},
	{"comment",         "",  "Input DSV comment character", .Any, SC_DSV_IN, false, false},
	{"no-header",       "",  "Treat CSV/TSV/XLSX/ODS input as headerless", .None, SC_DSV_IN, false, false},
	{"sheet",           "",  "Select worksheet by name or 0-based index (XLSX/ODS)", .Any, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, false, false},
	{"defined-name",    "",  "Select workbook defined name / named range (XLSX/ODS)", .Any, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, false, false},
	{"out-sheet",       "",  "Worksheet name for single-sheet XLSX/ODS output", .Any, {.Root, .Fmt}, false, false},
	{"all-sheets",      "",  "Read all worksheets as an object (XLSX/ODS)", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, false, false},
	{"header-row",      "",  "1-based worksheet row holding the header (XLSX/ODS)", .Any, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, false, false},
	{"skip-hidden-sheets", "", "Omit hidden/veryHidden sheets on XLSX/ODS reads", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, false, false},
	{"skip-hidden-rows", "", "Omit hidden rows on XLSX/ODS reads", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, false, false},
	{"skip-hidden-cols", "", "Omit hidden columns on XLSX/ODS reads", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer, .Inspect}, false, false},
	{"fill-merged",     "",  "Fill covered merged cells with top-left value (XLSX/ODS)", .None, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, false, false},
	{"xlsx-freeze-header", "", "Freeze row 1 header pane on XLSX output", .None, {.Root, .Fmt}, false, false},
	{"xlsx-autofilter", "",  "Add Excel autoFilter covering written table on XLSX output", .None, {.Root, .Fmt}, false, false},
	{"xlsx-auto-width", "",  "Auto-size column widths on XLSX output", .None, {.Root, .Fmt}, false, false},
	{"xlsx-shared-strings", "", "Deduplicate strings via xl/sharedStrings.xml on XLSX output", .None, {.Root, .Fmt}, false, false},
	{"infer",           "",  "Infer scalar types in CSV/TSV/XML/HTML", .None, SC_DSV_IN, false, false},
	{"ragged",          "",  "Tolerate ragged CSV/TSV rows", .None, SC_DSV_IN, false, false},
	{"lazy-quotes",     "",  "Tolerate bare quotes in CSV/TSV", .None, SC_DSV_IN, false, false},
	{"out-delimiter",   "",  "Output DSV field delimiter", .Any, SC_DSV_OUT, false, false},
	{"out-comment",     "",  "Output DSV comment character", .Any, SC_DSV_OUT, false, false},
	{"out-no-header",   "",  "Omit header row on CSV/TSV/table output", .None, SC_DSV_OUT, false, false},
	{"crlf",            "",  "Use CRLF line endings on CSV/TSV output", .None, SC_DSV_OUT, false, false},
	{"grow-header",     "",  "Allow new CSV/TSV columns while streaming", .None, {.Root, .Fmt}, false, false},
	// Schema, check, baselines & CI reporting
	{"filter",          "",  "Statically check filter against --schema", .Any, {.Check}, false, false},
	{"canonical-jcs",   "",  "Validate strict RFC 8785 canonical JSON (JCS)", .None, {.Check}, false, false},
	{"schema",          "",  "Schema file (JSON Schema, SQL DDL, XSD, DTD)", .File, {.Root, .Check, .Fmt, .Sample, .Odin}, false, false},
	{"old-schema",      "",  "Old schema file for comparison", .File, {.Diff, .Schema_Diff}, false, false},
	{"new-schema",      "",  "New schema file for comparison", .File, {.Diff, .Schema_Diff}, false, false},
	{"table",           "",  "Select SQL DDL schema table or Excel Table name", .Any, {.Root, .Check, .Fmt, .Edit, .Diff, .Schema_Diff, .Infer, .Sample, .Odin}, false, false},
	{"schema-ref",      "",  "Base directory for external schema references", .Dir, SC_SCHEMA_OPTS + {.Serve}, false, false},
	{"schema-draft",    "",  "JSON Schema draft version (4, 6, 7, 2019-09, 2020-12)", .Schema_Draft, SC_SCHEMA_OPTS + {.Serve}, false, false},
	{"format-assert",   "",  "Enforce JSON Schema format assertions", .None, SC_SCHEMA_OPTS + {.Serve}, false, false},
	{"no-format",       "",  "Disable assertion for listed JSON Schema format(s)", .Any, SC_SCHEMA_OPTS + {.Serve}, true, false},
	{"max-errors",      "",  "Maximum validation errors to report", .Any, {.Check, .Fmt, .Diff, .Schema_Diff}, false, false},
	{"report",          "",  "Diagnostic report format (lines, basic, problem, json, sarif, github, gitlab, junit; ndjson on diff)", .Report, {.Check, .Fmt, .Edit, .Diff, .Schema_Diff}, false, false},
	{"redact",          "",  "Redact values at RFC 6901 JSON Pointer", .Any, {.Check, .Fmt, .Edit, .Diff}, true, false},
	{"baseline",        "",  "Suppress findings recorded in baseline file", .File, {.Check}, false, false},
	{"update-baseline", "",  "Write current findings to baseline file", .File, {.Check}, false, false},
	{"no-baseline",     "",  "Ignore configured baseline for this run", .None, {.Check}, false, false},
	{"baseline-root",   "",  "Root directory anchoring baseline and report paths", .Dir, {.Check, .Fmt, .Edit}, false, false},
	// Format, edit, diff & schema subverbs
	{"in-place",        "i", "Rewrite files in place atomically", .None, {.Fmt, .Edit}, false, false},
	{"recursive",       "",  "Allow --in-place to walk and rewrite directories", .None, {.Fmt, .Edit}, false, false},
	{"yes",             "y", "Skip confirmation prompt for --in-place --recursive", .None, {.Fmt, .Edit}, false, false},
	{"check",           "",  "Exit 1 if any file would change", .None, {.Fmt, .Edit}, false, false},
	{"check",           "",  "Validate the active config", .None, {.Config}, false, false},
	{"diff",            "d", "Preview changes without modifying files", .None, {.Fmt, .Edit}, false, false},
	{"range",           "",  "Format 1-based L:C-L:C range (fmt) or select Excel A1 range (XLSX)", .Any, {.Root, .Fmt, .Edit, .Check, .Diff, .Infer}, false, false},
	{"reflow",          "",  "Reflow layout on edit conflicts or alias unshare", .None, {.Edit}, false, false},
	{"edit-anchors",    "",  "Edit YAML anchor definitions in place so aliases follow", .None, {.Edit}, false, false},
	{"overwrite-formulas", "", "Allow overwriting spreadsheet formula cells with literal values", .None, {.Edit}, false, false},
	{"edit-docs",       "",  "Select multi-doc targets (all, N, or A-B,C); 'all' permits doc-count changes", .Any, {.Edit}, false, false},
	{"patch",           "",  "Apply RFC 6902 JSON Patch file", .File, {.Edit}, false, false},
	{"merge-patch",     "",  "Apply RFC 7396 JSON Merge Patch file", .File, {.Edit}, false, false},
	{"emit-patch",      "",  "Emit RFC 6902 JSON Patch", .None, {.Diff}, false, false},
	{"emit-merge-patch","",  "Emit RFC 7396 JSON Merge Patch", .None, {.Diff}, false, false},
	{"json",            "",  "Emit structured JSON output (config)", .None, {.Config}, false, false},
	{"facts",           "",  "Include comments/tags/anchors or report dropped facts", .None, {.Root, .Fmt, .Edit, .Diff}, false, false},
	{"set",             "",  "Compare arrays as unordered sets", .None, {.Diff}, false, false},
	{"position",        "",  "Compare arrays strictly by index", .None, {.Diff}, false, false},
	{"key",             "",  "Match array objects by member key", .Any, {.Diff}, true, false},
	{"ignore-path",     "",  "Ignore differences at RFC 6901 JSON Pointer (supports * wildcard)", .Any, {.Diff}, true, false},
	{"shape",           "",  "Compare inferred schemas of two documents", .None, {.Diff, .Schema_Diff}, false, false},
	{"compat",          "",  "Schema compatibility check mode (backward, forward, full)", .Compat, {.Diff, .Schema_Diff}, false, false},
	{"allow-unknown",   "",  "Exit 0 when --compat verdict is Unknown (fail only on Incompatible)", .None, {.Diff, .Schema_Diff}, false, false},
	{"ranges",          "",  "Record observed numeric and string bounds", .None, {.Diff, .Schema_Diff, .Infer}, false, false},
	{"seed",            "",  "Deterministic RNG seed", .Any, {.Root, .Sample}, false, false},
	{"count",           "",  "Number of samples to generate", .Any, {.Sample}, false, false},
	{"invalid",         "",  "Generate schema-violating samples", .None, {.Sample}, false, false},
	{"comments",        "",  "Emit schema descriptions as comments", .None, {.Sample}, false, false},
	{"package",         "",  "Generated Odin package name", .Any, {.Odin}, false, false},
	// Persistent server (`serve`)
	{"socket",            "",  "Unix domain socket path or Windows named pipe (\\\\.\\pipe\\<name>) to listen on", .File, {.Serve}, false, false},
	{"stdio",             "",  "Serve NDJSON requests over stdin/stdout instead of a socket/pipe", .None, {.Serve}, false, false},
	{"max-cache",         "",  "Maximum cached compiled filters and schemas (0 disables)", .Any, {.Serve}, false, false},
	{"max-request-bytes", "",  "Maximum NDJSON request line size in bytes", .Any, {.Serve}, false, false},
	{"idle-timeout",      "",  "Exit after milliseconds with no active connections (0 disables)", .Any, {.Serve}, false, false},
	{"conn-timeout",      "",  "Per-connection read idle timeout in milliseconds (0 disables)", .Any, {.Serve}, false, false},
	{"request-timeout",   "",  "Per-request evaluation timeout in milliseconds (0 disables)", .Any, {.Serve}, false, false},
	{"max-conns",         "",  "Maximum concurrent client connections", .Any, {.Serve}, false, false},
	{"allow-files",       "",  "Allow contained file paths, jq imports, and external $ref loads", .None, {.Serve}, false, false},
	// Resilience & resource budgets
	{"skip-bad",        "",  "Skip malformed records", .None, {.Root, .Check, .Fmt, .Infer}, false, false},
	{"quarantine",      "",  "Write bad or invalid records to JSONL file", .File, {.Root, .Check, .Fmt, .Infer}, false, false},
	{"threads",         "",  "Number of worker threads", .Any, {.Root, .Check, .Fmt, .Edit, .Diff, .Infer}, false, false},
	{"max-depth",       "",  "Maximum container nesting depth", .Any, SC_BUDGET + {.Serve}, false, false},
	{"max-memory",      "",  "Maximum memory budget in bytes", .Any, SC_BUDGET + {.Serve}, false, false},
	{"max-steps",       "",  "Maximum jq execution steps", .Any, {.Root, .Check, .Edit, .Serve}, false, false},
	{"max-nodes",       "",  "Maximum tape node budget", .Any, SC_BUDGET + {.Serve}, false, false},
	{"expansion-limit", "",  "Maximum YAML alias or XML entity expansion budget", .Any, SC_BUDGET + {.Serve}, false, false},
	// Meta
	{"build-configuration", "", "Print build configuration", .None, {.Root}, false, false},
	{"version",         "V", "Print version", .None, {.Root}, false, false},
	{"help",            "h", "Show help", .None, SC_ALL + {.Config, .Serve}, false, false},
}

// Collects deduplicated format (and optional renderer) names into `out`, returning the count written.
@(private, optimization_mode = "favor_size")
collect_format_names :: proc "contextless" (out: []string, include_renderers: bool) -> int {
	n := 0
	add :: proc "contextless" (buf: []string, n: ^int, w: string) {
		for k in 0 ..< n^ {
			if buf[k] == w { return }
		}
		if n^ < len(buf) {
			buf[n^] = w
			n^ += 1
		}
	}
	for id in engine.Format_Id {
		e, ok := engine.entry_of_id(id)
		if !ok || e.name == "" { continue }
		add(out, &n, e.name)
		for a in e.aliases { add(out, &n, a) }
		if id == .Json {
			add(out, &n, "ndjson")
			add(out, &n, "jsonl")
			add(out, &n, "json-seq")
			add(out, &n, "jsonseq")
			if include_renderers {
				add(out, &n, "json:jcs")
			}
		} else if id == .Plain {
			add(out, &n, "dsv")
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
	sb := strings.builder_make(0, 256, alloc)
	for w, i in names[:n] {
		if i > 0 { strings.write_byte(&sb, ' ') }
		strings.write_string(&sb, w)
	}
	return strings.to_string(sb)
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
	reports_no_ndjson: string,
	reports_ci_only:   string,
	reports_diff:      string,
	compats:           string,
	xml_arrays:        string,
	xml_mixed:         string,
	yaml_schemas:      string,
	dups:              string,
	drafts:            string,
	compress:          string,
	decompress:        string,
	encodings:         string,
	path_outs:         string,
	shells:            string,
}

@(private, optimization_mode = "favor_size")
run_completions :: proc(o: ^Options, stdout_w, stderr_w: io.Writer, alloc: runtime.Allocator, rctx: ^Run_Ctx = nil) -> int {
	if len(o.files) != 1 {
		fmt.wprintln(stderr_w, "stury: usage: stury completions <bash|zsh|fish>")
		return EXIT_USAGE
	}
	shell := o.files[0]
	reports_ci_only := strings.join(FMT_REPORT_CHOICES[:], " ", alloc)
	dom := Comp_Domains{
		from_fmts         = build_format_words(false, alloc),
		to_fmts           = build_format_words(true, alloc),
		reports           = strings.join(REPORT_CHOICES[:], " ", alloc),
		reports_no_ndjson = strings.join(REPORT_CHOICES[:len(Config_Check_Report)], " ", alloc),
		reports_ci_only   = reports_ci_only,
		reports_diff      = strings.concatenate({reports_ci_only, " ndjson"}, alloc),
		compats           = strings.join(COMPAT_CHOICES[:], " ", alloc),
		xml_arrays        = strings.join(XML_ARRAYS_CHOICES[:], " ", alloc),
		xml_mixed         = strings.join(XML_MIXED_CHOICES[:], " ", alloc),
		yaml_schemas      = strings.join(YAML_SCHEMA_CHOICES[:], " ", alloc),
		dups              = strings.join(DUPS_CHOICES[:], " ", alloc),
		drafts            = strings.join(SCHEMA_DRAFT_CHOICES[:], " ", alloc),
		compress          = strings.join(COMPRESS_CHOICES[:], " ", alloc),
		decompress        = strings.join(DECOMPRESS_CHOICES[:], " ", alloc),
		encodings         = strings.join(ENCODING_CHOICES[:], " ", alloc),
		path_outs         = strings.join(PATH_OUT_CHOICES[:], " ", alloc),
		shells            = strings.join(SHELL_CHOICES[:], " ", alloc),
	}
	defer {
		delete(dom.from_fmts, alloc)
		delete(dom.to_fmts, alloc)
		delete(dom.reports, alloc)
		delete(dom.reports_no_ndjson, alloc)
		delete(dom.reports_ci_only, alloc)
		delete(dom.reports_diff, alloc)
		delete(dom.compats, alloc)
		delete(dom.xml_arrays, alloc)
		delete(dom.xml_mixed, alloc)
		delete(dom.yaml_schemas, alloc)
		delete(dom.dups, alloc)
		delete(dom.drafts, alloc)
		delete(dom.compress, alloc)
		delete(dom.decompress, alloc)
		delete(dom.encodings, alloc)
		delete(dom.path_outs, alloc)
		delete(dom.shells, alloc)
	}

	osink: Out_Stream
	out_stream_init_stdout(&osink, stdout_w, o, rctx)
	ok := false
	switch shell {
	case "bash": ok = write_completions_bash(&osink, dom, alloc)
	case "zsh":  ok = write_completions_zsh(&osink, dom, alloc)
	case "fish": ok = write_completions_fish(&osink, dom, alloc)
	case:
		if cand := engine.did_you_mean(shell, SHELL_CHOICES[:]); cand != "" {
			fmt.wprintf(stderr_w, "stury: unknown shell %q (one of bash, zsh, fish); did you mean %q?\n", shell, cand)
		} else {
			fmt.wprintf(stderr_w, "stury: unknown shell %q (one of bash, zsh, fish)\n", shell)
		}
		return EXIT_USAGE
	}
	if !ok || !out_stream_flush(&osink) {
		return report_stdout_error(stderr_w, osink.io_err)
	}
	return EXIT_OK
}
