//! Static help texts, help topics, and topic lookup for the `stury` CLI.

#![forbid(unsafe_code)]

#[cfg(not(target_family = "wasm"))]
use crate::cli::completions::{HELP_COMPLETIONS, HELP_FOLLOW, HELP_MCP, HELP_REPL, HELP_SERVE};

#[cfg(target_family = "wasm")]
const HELP_REPL: &str =
    "stury repl - interactive query REPL (not available in WebAssembly/WASI builds)\n";
#[cfg(target_family = "wasm")]
const HELP_FOLLOW: &str =
    "stury --follow - incremental file tailing (not available in WebAssembly/WASI builds)\n";
#[cfg(target_family = "wasm")]
const HELP_SERVE: &str =
    "stury serve - persistent daemon (not available in WebAssembly/WASI builds)\n";
#[cfg(target_family = "wasm")]
const HELP_MCP: &str = "stury mcp - MCP server (not available in WebAssembly/WASI builds)\n";
#[cfg(target_family = "wasm")]
const HELP_LSP: &str =
    "stury lsp - Language Server Protocol server (not available in WebAssembly/WASI builds)\n";
#[cfg(target_family = "wasm")]
const HELP_COMPLETIONS: &str =
    "stury completions - shell completion scripts (not available in WebAssembly/WASI builds)\n";

pub(crate) const HELP_FORMATS: &str = "\
stury help formats - supported structured data formats (--from / --to)

TEXT & DOCUMENT FORMATS:
  json          Strict RFC 8259 JSON
  jsonc         JSON with comments and trailing commas
  json5         JSON5 (unquoted keys, single quotes, trailing commas)
  ndjson        Newline-delimited JSON (alias: jsonl)
  logfmt        Structured logfmt & CLF/Combined access logs (aliases: clf, combined-log, access-log)
  json-seq      RFC 7464 RS-delimited JSON text sequences (--seq)
  yaml          YAML 1.2 (multi-doc, anchors/aliases, comments, --yaml-schema)
  toml          TOML 1.1 (use --from toml:1.0 for strict TOML 1.0)
  hcl           HCL2 / Terraform (.hcl, .tf, .tfvars)
  xml           XML 1.0 (--xinclude, --xml-arrays, --xml-mixed, --with-attrs, --dtd)
  html          HTML5 (also streaming 'stury rewrite --html')
  markdown      CommonMark / GitHub-Flavored Markdown (alias: md)
  ini           INI sections & key-values
  dotenv        .env key-values (--expand-env)
  properties    Java .properties
  lua           Data-only Lua 5.4 tables

TABULAR, COLUMNAR & BINARY FORMATS:
  csv / tsv     Delimited tables (--header/--no-header, --delimiter, --quote, --ragged)
  parquet       Apache Parquet columnar files
  orc           Apache ORC v0.12 columnar files
  arrow         Apache Arrow IPC file (--to arrow:stream for IPC stream)
  avro          Apache Avro 1.11.1 Object Container File (.avro)
  sty           Native stury columnar container (.sty)
  sqlite        SQLite 3 database (read/write; --sheet / --out-sheet selects table)
  xlsx / ods    Excel & OpenDocument spreadsheets (--sheet, --all-sheets, --eval-formulas)
  cbor          RFC 8949 CBOR binary
  msgpack       MessagePack binary
  protobuf      Protocol Buffers wire binary (.pb, .binpb; --proto, --proto-message)
  textproto     Protocol Buffers TextFormat (.textproto, .txtpb, .pbtxt)

OUTPUT-ONLY RENDERERS (--to):
  table         Aligned terminal table (--table)
  raw           Unquoted raw scalar strings (-r)
  (Note: --to markdown / md renders GFM tables for tabular data or full Markdown for markup.)

COMPRESSION & ENCODING:
  Input:  auto-decompresses .gz/.zst/.lz4/.bz2/.xz (or --decompress) and UTF-16/32,
          Latin-1, or Windows-1252 (--encoding)
  Output: --compress none|gzip|zstd|lz4 with optional --compress-level N
";

pub(crate) const HELP_LANGUAGES: &str = "\
stury help languages - query languages (mutually exclusive; default: --jq)
  Override the project default via defaults.query_lang in stury.toml.

  --jq        jq 1.8.2 compatible filters (default), exact 64-bit ints, --stream, -L modules
              Example: stury '.items[] | select(.n > 0) | .name' data.json
              Note: NDJSON/CSV/Parquet emit one object per row; pass -s/--slurp for an array.
  --sq        Stury Query: readable pipelines, joins (--with -> sources.<name>), update {}, check {}
              Example: stury --sq 'for x in input.items where x.n > 0 { yield x.name }' data.json
  --sql       Stateless SQL over any format (table name: _ or input; --with NAME=[FORMAT:]PATH)
              Example: stury --sql 'SELECT team, COUNT(*) FROM _ GROUP BY team' data.csv
  --jsonpath  RFC 9535 JSONPath navigation
              Example: stury --jsonpath '$.items[?@.n > 0].name' data.json
  --xpath     W3C XPath 1.0 over XML/HTML (--xpath-ns PREFIX=URI)
              Example: stury --xpath '//item[@active=\"true\"]/text()' feed.xml
  --css       CSS selectors with display suffixes: text{}, attr{name}, html{}, json{}, table{}
              Example: stury --css 'a[href] attr{href}' page.html
  --peg       PEG grammar extraction over raw text (-R) or documents

Run 'stury help <jq|sq|sql|jsonpath|xpath|css|peg>' for syntax & examples of a specific language.
";

pub(crate) const HELP_EXIT_CODES: &str = "\
stury help exit-codes - CLI exit status codes

  0    Success (or valid / documents equal / clean under --check)
  1    Falsy result under -e, differences found (diff/merge conflict),
       schema/check findings, or dirty files under --check / --diff
  2    CLI usage error, invalid flag/option, config error, or I/O open error
  3    Query, edit, or grammar compile error
  4    No output produced under -e
  5    Runtime, parse, validation, or resource-budget limit error
  130  Interrupted by SIGINT / Ctrl-C
  143  Terminated by SIGTERM
";

pub(crate) const HELP_TEXT: &str = "\
stury - multi-format structured data query, validation, and lossless edit CLI

USAGE:
  stury [OPTIONS] [FILTER] [FILE...]
  stury <SUBCOMMAND> [OPTIONS] ...

QUICK EXAMPLES:
  stury '.items[] | select(.active) | .name' data.json
  stury --sql --with teams=teams.csv \\
    'SELECT u.name, t.owner FROM _ u JOIN teams t ON u.team = t.id' users.parquet
  stury edit -i '.server.port = 9090' config.yaml
  stury validate --schema schema.json --report sarif config/
  stury --sql 'SELECT * FROM users WHERE score > 80' app.dbsty

QUERY & CONVERT:
  (default)            Query with --jq, --sq, --sql, --jsonpath, --xpath, --css, or --peg
  inspect|outline|fmt  O(1) metadata inspect, budget-bounded outline, format/convert
EDIT & MERGE:
  edit | patch      Lossless byte-preserving CST edit and RFC 6902/7396 patch
  rewrite           Streaming constant-RAM HTML5 rewriter (--html)
  diff | merge      Semantic/keyed diff and guarded 3-way CST merge
VALIDATE & SCHEMA:
  validate | check  Validate syntax, --schema, or declarative --sq assertions
  schema            Infer, impact, migrate, codegen, or convert schemas
LOCAL DB & SERVERS:
  db                Manage .dbsty/ DBs (init, import, export, search, get, delete, drop, ...)
  repl              Interactive cancellable query REPL (also: stury --repl)
  serve|mcp|lsp     JSON-RPC daemon (--stdio/--socket), MCP (--mcp), and stdio LSP
TOOLING:
  anonymize|synth|pipeline  Keyed pseudonymization, synthetic data, and declarative pipelines
  config            Inspect, validate, or emit JSON Schema for stury.toml
  completions|help  Generate shell completions or show focused help for any topic

COMMON OPTIONS:
  --jq | --sq | --sql | --jsonpath | --xpath | --css | --peg  Select query language (default: jq)
  --from FMT / --to FMT / --table  Force input/output format or render aligned table
  --with NAME=[FMT:]PATH           Join auxiliary file or .dbsty/ table (SQL / sq)
  --schema PATH                    Validate against JSON Schema, SQL DDL, XSD, or DTD
  --quarantine FILE / --skip-bad   Route malformed NDJSON/CSV rows to NDJSON & keep going
  --encoding / --compress CODEC    Transcode input encoding or compress output (gzip/zstd/lz4)
  --explain / --explain-analyze    Print compiled query plan (or plan with timings)
  -o/--output FILE, -i/--in-place  Write atomically to FILE or rewrite files in place
  --check / --diff                 Check cleanliness or preview unified diff (exit 1 if dirty)
  -c/-r/-S/-C/-M/--color           Compact, raw, sort-keys, and ANSI color controls
  -n/-R/-s/-e/-f FILE              Null/raw/slurp input, exit-status, and filter file
  -F/--follow [--from-start]       Tail growing NDJSON, JSON-seq, or line files
  --key COLS, --budget-bytes N     Keyed diff/merge/db import & db compact byte budget
  --threads/--max-depth/steps/nodes/memory  Parallelism and execution resource limits
  -h/--help, -V/--version          Show help or print version and ISA tier

MORE HELP: Run 'stury <subcommand> --help' (or 'stury help <db|schema> <subcmd>').
  Subcommands: validate|check fmt edit patch rewrite diff merge inspect outline anonymize synth
               pipeline schema config db repl serve mcp lsp completions
  Languages:   languages jq sq sql jsonpath xpath css peg
  Topics:      formats follow ci streaming joins exit-codes all
";

const HELP_ALL_TEXT: &str = "\
stury - multi-format structured data query, validation, and lossless edit CLI

USAGE:
  stury [OPTIONS] [FILTER] [FILE...]
  stury validate|check [OPTIONS] [FILE...]
  stury check --schema SCHEMA [OPTIONS] [FILE...]
  stury check --sq [OPTIONS] FILTER [FILE...]
  stury schema <infer|impact|migrate|codegen|convert> [OPTIONS] ...
  stury fmt [OPTIONS] [FILE...]
  stury edit [OPTIONS] [FILTER] [FILE...]
  stury patch [OPTIONS] PATCH [FILE...]
  stury rewrite --html [RULE...] [FILE...]
  stury diff [OPTIONS] OLD NEW
  stury merge [OPTIONS] BASE OURS THEIRS
  stury inspect [OPTIONS] [FILE...]
  stury outline [OPTIONS] [FILE...]
  stury anonymize [OPTIONS] [FILE]
  stury synth [OPTIONS]
  stury pipeline <run|check> [OPTIONS] SPEC
  stury config [show|validate|schema] [OPTIONS]
  stury db <init|import|export|search|get|delete|drop|compact|verify|status|index> [OPTIONS] ...
  stury repl [OPTIONS] [FILE]
  stury serve <--stdio|--socket PATH> [OPTIONS]
  stury mcp [OPTIONS]
  stury lsp [--stdio] [--schema PATH] [OPTIONS]
  stury completions <bash|zsh|fish|powershell|elvish>
  stury help [SUBCOMMAND|TOPIC|all]
  stury help <db|schema> <SUBCMD>

QUERY, JOINS & LANGUAGES:
  --jq                         jq 1.8.2 compatible filter language (default)
  --sq                         Stury Query language (pipelines, update {}, check {})
  --sq-shadowing-keywords MODE warn, disabled, enforce, strict-enforce
  --sql / --jsonpath / --xpath / --css / --peg
                               Select SQL, RFC 9535 JSONPath, XPath 1.0, CSS, or PEG
  --xpath-ns PREFIX=URI        Bind XML namespace prefix (repeatable)
  CSS display suffixes:        text{}, attr{name}, html{}, json{}, table{}
  --with NAME=[FORMAT:]PATH    Register auxiliary table/variable or .dbsty/ DB (repeatable)
  --with-filename              Include _filename provenance column on SQL/relational queries
  --null-missing-columns       Treat missing SQL/union columns as NULL
  --partition-by COL[,COL...]  Write Hive-partitioned Parquet/Arrow output to -o <dir>
  --each / --no-filename       Evaluate per file (with FILE: prefix) / omit filename prefixes
  -n/--null-input              Evaluate once with null as input
  -R/--raw-input               Read input lines as raw strings
  -s/--slurp                   Read all inputs into a single JSON array
  -e/--exit-status             Exit 1 on false/null or 4 on no output
  -f/--from-file FILE          Load filter, edit script, or patch from FILE
  -L/--library-path DIR        Add module search directory (repeatable)
  --arg / --argjson / --rawfile / --slurpfile
                               Bind named string, JSON, raw-file, or slurped-file variable
  --args / --jsonargs          Pass remaining positional args as strings or JSON
  --seq                        Read and write RFC 7464 JSON text sequences
  --stream / --stream-errors   Emit jq [path, leaf] stream events (--jq only)
  --repl                       Interactive cancellable REPL (same as 'stury repl')

INPUT, I/O, COMPRESSION & ENCODING:
  --from FORMAT                Force input format (json, jsonc, json5, ndjson, json-seq, logfmt,
                               clf, csv, tsv, yaml, toml, toml:1.0, hcl, xml, html, markdown,
                               ini, dotenv, properties, lua, cbor, msgpack, protobuf, textproto,
                               sqlite, parquet, orc, arrow, avro, sty, xlsx, ods)
  --to FORMAT                  Any writable format above, arrow:stream, raw, or table
  --encoding ENC               Input text encoding (auto, utf-8, utf-16le/be, utf-32le/be,
                               latin1, windows-1252)
  --encoding-lossy             Replace invalid input bytes with U+FFFD during transcoding
  --decompress                 Decompress gzip, zstd, lz4, bzip2, or xz input streams
  --compress CODEC             Compress output stream (none, gzip, zstd, lz4)
  --compress-level N           Output compression level (requires --compress)
  -o/--output/--out FILE       Write output to FILE instead of stdout (atomic on overwrite)
  --force                      Allow writing binary formats to an interactive terminal
  -F/--follow                  Incrementally tail NDJSON/JSON-seq/line files
  --follow-poll-ms N           Poll interval in ms for --follow (default: 25)
  --from-start                 Read followed files from byte 0
  --follow-max-events N        Stop --follow/--every cleanly after N records/windows
  --every DUR                  Aggregate into tumbling windows (e.g. 500ms, 5s, 1m30s)
  --window DUR                 Sliding window span (integer multiple of --every, max 360 panes)
  --emit-empty                 Emit empty windows on idle ticks (catch-up capped at 10)
  --no-window-meta             Suppress _window_start, _window_end, _window_count fields
  -g/--glob PAT, --include PAT, --exclude PAT
                               Filter directory walk with gitignore-style globs
  --no-ignore, --hidden, -r/--recursive, --files-from FILE
                               Directory walk & ignore controls

FORMAT OPTIONS:
  JSON / NDJSON / YAML:
    --canonical-jcs            Validate or emit RFC 8785 Canonical JSON (also --to json:jcs)
    --dups POLICY              Duplicate key handling: default, last, first, all, refuse
    --yaml-schema / --out-yaml-schema MODE
                               YAML schema dialect: core, json, failsafe, 1.1
    --binary-format MODE       Binary byte encoding in text output: base64 (default), hex
    --show-tags                Emit CBOR/YAML/MsgPack tags as JSON wrapper objects
    --facts-policy MODE        Cross-format facts policy: preserve, drop, strict, warn
  XML / HTML:
    --root NAME                Wrap XML output in root element <NAME>
    --xml-arrays TAG[,TAG...]  Force XML element tags to project as arrays
    --xml-mixed MODE           XML mixed content mode: preserve, text, structured
    --with-attrs               Materialize XML attributes as @name keys
    --xinclude, --xinclude-base DIR
                               Safe sandboxed XML XInclude 1.0 expansion
    --dtd                      Validate XML against external/internal DTD
  Markdown:
    --md-view VIEW             Markdown tabular view: sections, tables, code, links, tasks, frontmatter, chunks
  CSV / TSV:
    --header / --no-header     Force CSV/TSV header row on or off
    --delimiter CHAR           CSV/TSV field delimiter (e.g. ',', ';', '\\t', tab)
    --out-delimiter CHAR       CSV/TSV output field delimiter override
    --out-no-header            Omit header row on CSV/TSV/sheet/table output
    --crlf                     Emit CRLF (\\r\\n) line endings on CSV/TSV output
    --quote CHAR               CSV/TSV quote byte (default: '\"')
    --all-strings              Disable CSV/TSV type inference (read all columns as strings)
    --comment CHAR             CSV/TSV line comment prefix (e.g. '#')
    --ragged                   Allow ragged CSV/TSV rows (pad/truncate instead of error)
  Spreadsheets (XLSX / ODS):
    --sheet NAME_OR_INDEX      Select worksheet (XLSX/ODS) or table (SQLite)
    --all-sheets               Read all worksheets instead of only the active/selected sheet
    --header-row N             Zero-based spreadsheet header row index
    --values-only              Strip formulas, read cached sheet values
    --fill-merged              Propagate merged cell anchor values into covered cells
    --eval-formulas            Re-evaluate spreadsheet formulas instead of cached values
    --skip-hidden-sheets, --skip-hidden-rows, --skip-hidden-cols
                               Skip hidden worksheets, rows, or columns
    --out-sheet NAME           Output worksheet name override
    --xlsx-auto-width, --xlsx-autofilter, --xlsx-freeze-header, --xlsx-shared-strings
                               XLSX writer layout and shared-string table options
  Dotenv:
    --expand-env               Expand $VAR / ${VAR} references in Dotenv inputs
  Protobuf:
    --proto FILE               .proto schema file for typed protobuf wire decoding/encoding
    --proto-message NAME       Root message name inside --proto schema

OUTPUT & FORMATTING:
  --table                      Aligned terminal table (--to table; SQL table name in 'schema')
  --max-width N                Cap line width for --to table / --to markdown (N >= 1)
  -c/--compact-output          Compact single-line output
  -r/--raw-output              Emit raw unquoted strings (-r is --recursive on fmt/edit)
  -j/--join-output             Raw output without trailing newline
  --raw-output0                Raw output terminated by NUL byte
  -S/--sort-keys               Sort object/map keys lexicographically
  -a/--ascii-output            Escape non-ASCII characters in output
  -C/--color-output, -M/--monochrome-output
                               Force or disable ANSI color output
  --color auto|always|never    Set explicit color mode (default: auto)
  --tab                        Indent with tabs (shorthand for --indent -1)
  --indent N                   Indent width -1..7 (-1 = tab)
  --unbuffered                 Flush stdout after each emitted value
  --redact /PTR                Redact RFC 6901 JSON Pointer fields as \"[REDACTED]\" (repeatable)

EDIT, PATCH, DIFF, MERGE & REWRITE:
  -i/--in-place                Atomically update file(s) in place (refuses compressed files)
  --check                      Exit 1 if any file would change (fmt/edit/patch; validate for config)
  --diff                       Preview unified diff without writing changes (fmt/edit/patch)
  --create / --upsert          Create missing keys/paths during edit
  --verify                     Run post-commit CST verifier (edit/patch)
  --atomic                     Stage & verify all files before atomic commit (implies -i)
  --verify-schema FILE         Validate every staged output against JSON Schema, DDL, or XSD
  --verify-query EXPR          Verify every staged output via query (edit/patch)
  --verify-lang LANG           Language for --verify-query (default: jq)
  --edit-anchors               Allow unsharing YAML anchors/aliases during edit/patch
  --merge-patch FILE           Apply RFC 7396 JSON Merge Patch losslessly (edit/patch)
  --emit-patch                 Emit RFC 6902 JSON Patch (diff)
  --emit-merge-patch           Emit RFC 7396 JSON Merge Patch (diff)
  --stat / --no-moves          Show summary counts / disable move detection (diff)
  --key COLS                   Primary key column(s) for diff/merge/db import
  --ignore-path PTR            Ignore path during diff (repeatable)
  --strategy MODE              ours, theirs, strict, conflict-markers (merge)
  --diff3                      Emit git diff3 base section in merge conflicts
  --base-label/--ours-label/--theirs-label LABEL
                               Custom conflict marker headers (merge)
  --marker-size N              Conflict marker repeat width 1..=64 (default: 7)
  --ours / --theirs            Auto-resolve merge conflicts favoring ours or theirs
  --git                        Git merge driver mode (write OURS in place; exit 0/1)
  --install-git / --uninstall-git
                               Register or remove stury as a git merge driver
  --global / --repo-attributes Target global git config or tracked .gitattributes
  --dry-run / --enable-xml / --enable-lua
                               Preview git driver changes; opt in to XML/Lua patterns
  --formats LIST / --driver-name NAME / --stury-bin PATH
                               Allowlist, driver name, and binary path for --install-git
  --html                       Enable streaming HTML5 rewriter ('rewrite')
  --remove / --remove-keep SEL Remove matching element (or strip tags only)
  --set-attr SEL K=V           Set attribute on matching elements
  --remove-attr SEL K          Remove attribute from matching elements
  --set-text SEL TEXT          Replace element inner content with escaped text
  --replace / --before / --after / --prepend / --append SEL CONTENT
                               Insert/replace HTML (or literal text via 'text:' prefix)
  --rename SEL TAG             Rename matching elements

VALIDATION, SCHEMA & CI:
  --schema PATH                Validate against JSON Schema, SQL DDL, XSD 1.0, or XML DTD
  --schema-draft VER           JSON Schema draft (4, 6, 7, 2019-09, 2020-12)
  --allow-files / --no-file-refs
                               Enable or forbid external local $ref file resolution
  --format-assert / --no-format
                               Force JSON Schema format assertions on or off
  --dialect NAME               Schema dialect for 'infer' (json-schema, sql-ddl)
  --two-pass                   Re-validate and widen constraints ('schema infer')
  --mode MODE                  Compatibility direction ('schema impact': backward/forward/full)
  --format text|json           Output format for 'check --schema', 'impact', 'migrate'
  --target TARGET              Codegen target (rust, ts, python, sql, json-schema)
  --name NAME                  Root type/schema name ('schema infer|codegen')
  --serde / --no-serde         Enable/disable Rust serde derives ('schema codegen')
  --python-style MODE          dataclass or typeddict ('schema codegen --target python')
  --report/--ci-format FORMAT  CI report: lines, json, sarif, github, gitlab, junit
  --baseline FILE, --update-baseline/--write-baseline FILE, --baseline-root DIR, --no-baseline
                               Baseline drift tracking (--baseline-root also jails serve/mcp paths)
  --max-errors N               Cap emitted findings per file
  --quarantine FILE, --skip-bad, --max-bad-rows N, --max-bad-ratio R
                               Quarantine bad rows as NDJSON & circuit-breaker thresholds
  --config FILE, --no-config, --explain-config
                               Project stury.toml discovery & policy tracing

OUTLINE, ANONYMIZE & SYNTH:
  --budget N / --budget-tokens N
                               Output byte or approximate token budget (outline)
  --path-style STYLE           Copyable path notation: jq, sq, json-pointer (outline)
  --json                       Emit structured JSON outline (outline)
  --key-env VAR / --key-file PATH / --secret-key VAL / --seed N
                               Key sources (anonymize) or deterministic PRNG seed (synth)
  --rule PATH=CLASS / --rules FILE / --detect / --detect-only
                               Pseudonymization rules and heuristic detection (anonymize)
  --per-field / --preserve-prefix N / --full-ip-space / --phone-full-hash
                               IP, phone, and HMAC scoping options (anonymize)
  --per-entity-shift COL / --salt-key TAG / --report-file PATH
                               Date-shift column, salt rotation, and report output (anonymize)
  --sketch FILE / --sample FILE / --emit-sketch FILE
                               STSP sketch profile source or output (synth)
  --include-kll / --include-categories
                               Opt in to raw quantile/category samples in STSP (synth)
  --rows N / --fallback-pattern STR
                               Row count and regex fallback string (synth)
  --max-rows N / --max-output-bytes N / --max-array-len N / --max-map-entries N
                               Output volume and container caps (synth)
  --max-string-len N / --max-pattern-steps N / --max-ref-expansions N
                               String, pattern, and $ref expansion caps (synth)

LOCAL DB, SERVERS & MCP:
  --budget-bytes N             Incremental maintenance byte budget (db compact)
  --limit N / --require-all    Result cap and AND-term matching (db search)
  --cols COLS                  Indexed column(s) (db index create)
  --unique / --secondary / --search
                               Index kind (db index create; default: --unique)
  --weights W[,W...]           Per-column BM25F weights (db index create --search)
  --stdio / --socket PATH      Transport for 'stury serve' (stdio or Unix domain socket)
  --db DIR                     Keep a warm .dbsty/ database open in 'stury serve'
  --http ADDR                  Opt-in loopback-only Streamable HTTP for 'stury mcp' (POST /mcp)
  --max-cache N                Compiled query/schema LRU cap in serve/mcp (default: 128)
  --max-request-bytes N        Max request payload bytes in serve/mcp (default: 4194304)
  --conn-timeout S, --idle-timeout S, --request-timeout S, --max-conns N
                               Connection and concurrency limits for 'stury serve'
  --mcp                        Run Model Context Protocol server (default stdio; same as 'stury mcp')
  --no-formatting/--max-doc-bytes/--max-docs
                               Options for 'stury lsp' (stdio JSON-RPC LSP server)

LIMITS, DIAGNOSTICS & MISC:
  --explain / --explain-analyze
                               Print compiled query plan (or plan with runtime timings)
  --threads N                  Worker thread count
  --max-depth N                Maximum nesting depth
  --max-steps N                Maximum evaluation steps
  --max-nodes N                Maximum tape nodes
  --max-memory N               Memory budget in bytes (plain integer, no suffix)
  -h/--help, -V/--version      Show help or print version and ISA tier

EXIT CODES:
  0    Success (or documents equal / clean under --check)
  1    Falsy under -e, diff/merge conflict, schema/check findings, impact break, or dirty --check
  2    CLI usage, invalid option, or I/O open error
  3    Query / edit / grammar compile error
  4    No output produced under -e
  5    Runtime, parse, validation, or resource-limit error
  130  Interrupted by SIGINT / Ctrl-C
";

pub(crate) const HELP_TOPICS: &[&str] = &[
    "validate",
    "check",
    "edit",
    "patch",
    "rewrite",
    "fmt",
    "diff",
    "merge",
    "inspect",
    "outline",
    "anonymize",
    "synth",
    "pipeline",
    "config",
    "db",
    "schema",
    "repl",
    "follow",
    "serve",
    "mcp",
    "lsp",
    "completions",
    "formats",
    "languages",
    "jq",
    "sq",
    "sql",
    "jsonpath",
    "xpath",
    "css",
    "peg",
    "ci",
    "streaming",
    "joins",
    "exit-codes",
    "all",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum HelpTopic {
    Validate,
    Edit,
    Patch,
    Rewrite,
    Fmt,
    Diff,
    Merge,
    Inspect,
    Outline,
    Anonymize,
    Synth,
    Pipeline,
    Config,
    Db,
    DbInit,
    DbImport,
    DbExport,
    DbSearch,
    DbGet,
    DbDelete,
    DbDrop,
    DbCompact,
    DbVerify,
    DbStatus,
    DbIndex,
    Schema,
    SchemaInfer,
    SchemaImpact,
    SchemaMigrate,
    SchemaCodegen,
    SchemaConvert,
    Repl,
    Follow,
    Serve,
    Mcp,
    Lsp,
    Completions,
    Formats,
    Languages,
    Jq,
    Sq,
    Sql,
    JsonPath,
    XPath,
    Css,
    Peg,
    Ci,
    Streaming,
    Joins,
    ExitCodes,
    All,
}

pub(crate) fn parse_help_topic(s: &str) -> Option<HelpTopic> {
    match s {
        "validate" | "check" => Some(HelpTopic::Validate),
        "edit" => Some(HelpTopic::Edit),
        "patch" => Some(HelpTopic::Patch),
        "rewrite" => Some(HelpTopic::Rewrite),
        "fmt" => Some(HelpTopic::Fmt),
        "diff" => Some(HelpTopic::Diff),
        "merge" => Some(HelpTopic::Merge),
        "inspect" => Some(HelpTopic::Inspect),
        "outline" => Some(HelpTopic::Outline),
        "anonymize" => Some(HelpTopic::Anonymize),
        "synth" => Some(HelpTopic::Synth),
        "pipeline" => Some(HelpTopic::Pipeline),
        "config" => Some(HelpTopic::Config),
        "db" => Some(HelpTopic::Db),
        "schema" => Some(HelpTopic::Schema),
        "repl" => Some(HelpTopic::Repl),
        "follow" => Some(HelpTopic::Follow),
        "serve" => Some(HelpTopic::Serve),
        "mcp" => Some(HelpTopic::Mcp),
        "lsp" => Some(HelpTopic::Lsp),
        "completions" | "completion" => Some(HelpTopic::Completions),
        "formats" | "format" => Some(HelpTopic::Formats),
        "languages" | "language" | "lang" => Some(HelpTopic::Languages),
        "jq" => Some(HelpTopic::Jq),
        "sq" => Some(HelpTopic::Sq),
        "sql" => Some(HelpTopic::Sql),
        "jsonpath" | "jp" => Some(HelpTopic::JsonPath),
        "xpath" | "xp" => Some(HelpTopic::XPath),
        "css" => Some(HelpTopic::Css),
        "peg" => Some(HelpTopic::Peg),
        "ci" => Some(HelpTopic::Ci),
        "streaming" | "stream" => Some(HelpTopic::Streaming),
        "joins" | "join" => Some(HelpTopic::Joins),
        "exit-codes" | "exit_codes" | "exits" => Some(HelpTopic::ExitCodes),
        "all" => Some(HelpTopic::All),
        _ => None,
    }
}

pub(super) fn parse_db_help_topic(s: &str) -> Option<HelpTopic> {
    match s {
        "init" => Some(HelpTopic::DbInit),
        "import" => Some(HelpTopic::DbImport),
        "export" => Some(HelpTopic::DbExport),
        "search" => Some(HelpTopic::DbSearch),
        "get" => Some(HelpTopic::DbGet),
        "delete" => Some(HelpTopic::DbDelete),
        "drop" => Some(HelpTopic::DbDrop),
        "compact" => Some(HelpTopic::DbCompact),
        "verify" => Some(HelpTopic::DbVerify),
        "status" => Some(HelpTopic::DbStatus),
        "index" => Some(HelpTopic::DbIndex),
        _ => None,
    }
}

pub(super) fn parse_schema_help_topic(s: &str) -> Option<HelpTopic> {
    match s {
        "infer" => Some(HelpTopic::SchemaInfer),
        "impact" => Some(HelpTopic::SchemaImpact),
        "migrate" => Some(HelpTopic::SchemaMigrate),
        "codegen" => Some(HelpTopic::SchemaCodegen),
        "convert" => Some(HelpTopic::SchemaConvert),
        _ => None,
    }
}

pub(crate) fn subcommand_help(topic: Option<HelpTopic>) -> &'static str {
    match topic {
        None => HELP_TEXT,
        Some(HelpTopic::Validate) => {
            "\
stury validate|check - validate syntax, schemas, or declarative sq checks

USAGE:
  stury validate [OPTIONS] [FILE...]
  stury check [OPTIONS] [FILE...]
  stury check --schema SCHEMA [OPTIONS] [FILE...]
  stury check --sq [OPTIONS] FILTER [FILE...]

OPTIONS:
  --schema PATH       Validate input(s) against JSON Schema, SQL DDL, XSD 1.0, XML DTD, Protobuf (.proto), or Avro (.avsc)
  --schema-draft VER  JSON Schema draft override: 4, 6, 7, 2019-09, 2020-12
  --dtd               Validate XML against internal <!DOCTYPE [...]> or --schema DTD
  --canonical-jcs     Validate RFC 8785 Canonical JSON byte form
  --allow-files / --no-file-refs
                      Enable or forbid external local $ref file resolution in schemas
  --format-assert / --no-format
                      Force JSON Schema format assertions on or off
  --dups POLICY       Duplicate key handling: default, last, first, all, refuse
  --report/--ci-format FORMAT
                      CI report: lines, json, sarif, github, gitlab, junit
  --baseline FILE     Suppress findings already recorded in baseline FILE
  --update-baseline/--write-baseline FILE
                      Atomically record current findings into baseline FILE (exit 0)
  --baseline-root DIR Root dir for normalizing baseline paths
  --no-baseline       Ignore configured baseline from stury.toml
  --max-errors N      Cap emitted active findings per file
  --quarantine FILE   Write malformed NDJSON/CSV rows to FILE (implies --skip-bad)
  --skip-bad          Skip malformed records instead of aborting
  --max-bad-rows N    Abort with exit 5 when bad rows exceed N
  --max-bad-ratio R   Abort with exit 5 when bad_rows/total_rows exceeds R (0.0..=1.0)
  --redact /PTR       Redact offending values at/beneath /PTR in reports/quarantine
  --no-filename       Omit filename prefixes in text diagnostics
  --format text|json  Output format for schema validation diagnostics (default: text)
  --from FORMAT       Force input format (including toml:1.0, csv, ndjson, json-seq, ...)
  --to json           Emit structured JSON findings (with check --sq / --schema)
  -o/--output/--out   Write report to FILE instead of stdout (with --schema or --report)
  --encoding ENC, --encoding-lossy, --decompress
                      Input encoding transcoding and stream decompression
  --xinclude, --xinclude-base DIR
                      Safe sandboxed XML XInclude 1.0 expansion
  --xml-arrays TAG[,TAG...], --xml-mixed MODE, --with-attrs
                      XML projection options
  --yaml-schema MODE  YAML schema dialect: core, json, failsafe, 1.1
  --sheet NAME|IDX, --all-sheets, --header-row N, --values-only, --fill-merged
  --eval-formulas, --skip-hidden-sheets, --skip-hidden-rows, --skip-hidden-cols
                      XLSX/ODS spreadsheet read options
  --header/--no-header, --delimiter, --quote, --all-strings, --comment, --ragged
                      CSV/TSV read options
  --config FILE, --no-config, --explain-config
                      Project stury.toml discovery and policy tracing
  -g/--glob PAT, --include PAT, --exclude PAT, --no-ignore, --hidden, --files-from FILE
                      Directory walk and ignore controls
  --max-depth N, --max-nodes N, --max-memory BYTES, --threads N
  --max-steps N       Step budget for 'check --sq' / 'check --schema'
  -f/--from-file FILE Load sq check script from FILE
  -C/--color-output, -M/--monochrome-output, --color auto|always|never

EXAMPLES:
  stury validate --from toml:1.0 Cargo.toml
  stury check --schema schemas/deploy.schema.json --report sarif deploy/ > results.sarif
  stury check --sq 'assert on input.port: input.port >= 1024 else \"privileged\"' config.yaml
  stury validate --skip-bad --quarantine bad.ndjson --max-bad-rows 10 events.ndjson

EXIT CODES:
  0  Valid (or baseline updated)
  1  Validation failure ('check --schema' / 'check --sq'), or syntax error on
     'check --schema' without --report
  2  CLI usage, invalid option, config error, schema parse, or I/O open error
  3  sq check script compile error
  5  Runtime, parse ('validate' or '--report'), quarantine circuit-breaker, or limit error

SEE ALSO:
  stury help ci, stury help schema, stury help sq, stury help exit-codes
"
        }
        Some(HelpTopic::Edit) => {
            "\
stury edit - lossless byte-preserving CST editing

USAGE:
  stury edit [OPTIONS] FILTER [FILE...]
  stury edit --sq [OPTIONS] FILTER [FILE...]

EDIT GRAMMAR (default / --jq):
  .a.b = <json>              Set existing key/element
  .\"a.b\"[-1] = <json>        Quoted key and negative array index
  add(.a.b; <json>)          Add/insert member or element
  del(.a.b)                  Delete member or element
  rename(.a.b; \"new\")        Rename object/mapping key (2nd arg is new key name)
  [{\"op\":...}]               Apply RFC 6902 JSON Patch array
  Pipe multiple operations with '|' (e.g. '.a = 1 | del(.b)')

SQ UPDATE SYNTAX (--sq, -f file.sq, or auto-detected for non-'.'/'['/del/add/rename):
  Root is 'input' (write 'input.a.b', not '.a.b'). Separate statements with ';' or newlines:
  set input.a.b = <expr>                    Set value (creates missing parents)
  set? input.a.b = <expr>                   Skip if right-hand side is absent
  insert key = <expr> before|after input.a  Insert sibling key at exact position
  move input.a before|after input.b         Reorder sibling inside same container
  rename input.a.b -> new_key               Rename key preserving value & comments
  drop input.a.b                            Delete key, item, comment, or attribute
  append / prepend input.arr = <expr>       Append or prepend array item
  merge input.obj = { k: v }                Shallow-merge object keys
  for x in input.items where x.n > 0 { ... } Conditional loop updates
  Comments & XML attrs: set input.a.@comment_inline = \"...\", set input.root.&id = \"99\"

OPTIONS:
  --from FORMAT        Force input format
  -f/--from-file FILE  Load the edit script from FILE
  --merge-patch FILE   Apply an RFC 7396 JSON Merge Patch file losslessly
  --dups POLICY        Duplicate keys: enforces 'refuse' only (CST preserves duplicates in place)
  --redact /PTR        Omit raw source snippets from diagnostics (repeatable)
  -i/--in-place        Atomically update file(s) in place (refuses compressed files)
  -o/--output FILE     Write edited output to FILE (atomic on overwrite)
  --check              Exit 1 if any file would change (lists dirty files on stderr)
  --diff               Print unified diff preview without writing (exits 1 if changed)
  --create / --upsert  Create missing parent/leaf keys when setting paths
  --atomic             Stage & verify all files before atomic rename commit (implies -i)
  --verify             Run post-commit CST verification
  --verify-schema FILE Validate every staged output against JSON Schema, DDL, or XSD
  --verify-query EXPR  Validate every staged output via query (fails on error, empty, false, null)
  --verify-lang LANG   Language for --verify-query (default: jq; supports sq, sql, jsonpath, xpath, css)
  --edit-anchors       Allow unsharing YAML anchors/aliases (required to edit through *alias)
  --facts-policy MODE  preserve, drop, strict, warn
  --encoding ENC, --encoding-lossy, --decompress, --compress CODEC, --compress-level N
  --config FILE, --no-config, --explain-config
  -g/--glob PAT, --include PAT, --exclude PAT, --no-ignore, --hidden
  -r/--recursive, --files-from FILE

EXAMPLES:
  stury edit -i '.server.port = 9090 | del(.server.legacy)' config.jsonc
  stury edit --diff --create '.service.tls = true' app.yaml
  stury edit --sq 'set input.replicas = 3; rename input.env -> environment' deploy.yaml
  stury edit --merge-patch overlay.json -o out.json base.json

EXIT CODES:
  0  Success (or clean under --check / no diff under --diff)
  1  Files would change under --check or --diff
  2  CLI usage, invalid option, or I/O open error
  3  Edit script compile error
  5  Runtime, parse, anchor, or CST verification error

SEE ALSO:
  stury help patch, stury help merge, stury help sq, stury help exit-codes
"
        }
        Some(HelpTopic::Patch) => {
            "\
stury patch - apply RFC 6902 JSON Patch losslessly via CST

USAGE:
  stury patch [OPTIONS] PATCH [FILE...]
  stury patch -f PATCH_FILE [OPTIONS] [FILE...]

  PATCH may be an inline JSON Patch array '[{\"op\":...}]' or a path to a JSON Patch file.

OPTIONS:
  --from FORMAT        Force input format
  -f/--from-file FILE  Load the JSON Patch from FILE
  --merge-patch FILE   Apply an RFC 7396 JSON Merge Patch file losslessly
  -i/--in-place        Atomically update file(s) in place (refuses compressed files)
  -o/--output FILE     Write patched output to FILE
  --check              Exit 1 if any file would change
  --diff               Print unified diff preview without writing
  --atomic             Stage & verify all files before atomic rename commit (implies -i)
  --verify             Run post-commit CST verification
  --verify-schema FILE Validate every staged output against JSON Schema, DDL, or XSD
  --verify-query EXPR  Validate every staged output via query (fails on error, empty, false, null)
  --verify-lang LANG   Language for --verify-query (default: jq; supports sq, sql, jsonpath, xpath, css)
  --edit-anchors       Allow unsharing YAML anchors/aliases
  --facts-policy MODE  preserve, drop, strict, warn
  --encoding ENC, --encoding-lossy, --decompress, --compress CODEC, --compress-level N

EXAMPLES:
  stury patch '[{\"op\":\"replace\",\"path\":\"/port\",\"value\":9090}]' config.toml
  stury patch --diff -f changes.patch.json deploy.yaml
  stury diff --emit-patch old.yaml new.yaml | stury patch -i - target.yaml

EXIT CODES:
  0  Success (or clean under --check / no diff under --diff)
  1  Files would change under --check or --diff
  2  CLI usage, invalid option, or I/O open error
  3  Invalid JSON Patch document or compile error
  5  Runtime, test-op failure, parse, or CST verification error

SEE ALSO:
  stury help edit, stury help diff, stury help exit-codes
"
        }
        Some(HelpTopic::Rewrite) => {
            "\
stury rewrite - streaming constant-RAM HTML5 rewriter

USAGE:
  stury rewrite --html [RULE...] [FILE...]

OPTIONS:
  --html                    Enable streaming HTML5 rewriting (required)
  --remove SEL              Remove matching element and its content
  --remove-keep SEL         Remove matching element tags, keeping inner content
  --set-attr SEL K=V        Set attribute K to V on matching elements
  --remove-attr SEL K       Remove attribute K from matching elements
  --set-text SEL TEXT       Replace element inner content with escaped text
  --replace SEL CONTENT     Replace entire element (prefix 'text:' to escape)
  --before SEL CONTENT      Insert before matching element
  --after SEL CONTENT       Insert after matching element
  --prepend SEL CONTENT     Insert at start of element inner content
  --append SEL CONTENT      Insert at end of element inner content
  --rename SEL TAG          Rename matching element tag
  -i/--in-place             Atomically rewrite file(s) in place (refuses compressed files)
  -o/--output FILE          Write output to FILE
  --encoding ENC, --encoding-lossy, --decompress, --compress CODEC, --compress-level N

EXAMPLES:
  stury rewrite --html --remove 'script.ads' --set-attr 'a[href]' rel=noopener page.html
  stury rewrite --html --set-text 'title' 'Docs' -o out.html index.html
  stury rewrite --html --rename 'div.note' aside --compress zstd -o out.html.zst input.html

EXIT CODES:
  0  Success
  2  CLI usage, invalid option, invalid selector/rule, or I/O open error
  5  Runtime, parse, transcoding, or resource-limit error

SEE ALSO:
  stury help css, stury help streaming, stury help edit, stury help exit-codes
"
        }
        Some(HelpTopic::Fmt) => {
            "\
stury fmt - format or convert between structured formats

USAGE:
  stury fmt [OPTIONS] [FILE...]

OPTIONS:
  --from FORMAT        Force input format (e.g. jsonc, toml:1.0, csv, parquet, ...)
  --to FORMAT          Output format (arrow:stream, parquet, sty, yaml, toml, json:jcs,
                       table, markdown, ...)
  --canonical-jcs      Emit RFC 8785 Canonical JSON (also --to json:jcs)
  --encoding ENC       Input text encoding (auto, utf-8, utf-16le/be, utf-32le/be,
                       latin1, windows-1252)
  --encoding-lossy     Replace invalid input bytes with U+FFFD during transcoding
  --decompress         Decompress gzip, zstd, lz4, bzip2, or xz input streams
  --compress CODEC     Compress output stream (none, gzip, zstd, lz4)
  --compress-level N   Output compression level (requires --compress)
  --root NAME          Wrap XML output in root element <NAME>
  --xml-arrays TAG[,TAG...]  Force XML element tags to project as arrays
  --xml-mixed MODE     XML mixed content mode: preserve, text, structured
  --with-attrs         Materialize XML attributes as @name keys
  --xinclude, --xinclude-base DIR  Safe sandboxed XML XInclude 1.0 expansion
  --yaml-schema / --out-yaml-schema MODE  YAML schema dialect: core, json, failsafe, 1.1
  --md-view VIEW       Markdown tabular view: sections, tables, code, links, tasks, frontmatter, chunks
  --dups POLICY        Duplicate key handling: default, last, first, all, refuse
  --redact /PTR        Redact RFC 6901 JSON Pointer fields as \"[REDACTED]\" (repeatable)
  --out-delimiter CHAR CSV/TSV output field delimiter override
  --out-no-header      Omit header row on CSV/TSV/sheet/table output
  --crlf               Emit CRLF line endings on CSV/TSV output
  --max-width N        Cap line width for --to table / --to markdown (N >= 1)
  -i/--in-place        Atomically rewrite file(s) in place (refuses compressed files)
  -o/--output FILE     Write output to FILE (atomic on overwrite)
  --check              Exit 1 if any file would be reformatted
  --diff               Print unified diff preview without writing
  --report/--ci-format FORMAT  CI report for --check (lines, json, sarif, github, gitlab, junit)
  --baseline FILE, --update-baseline FILE, --baseline-root DIR, --no-baseline, --max-errors N
  --quarantine FILE, --skip-bad, --max-bad-rows N, --max-bad-ratio R
  -c/--compact-output, --indent -1..7, --tab, -S/--sort-keys, -a/--ascii-output
  --facts-policy MODE  preserve, drop, strict, warn
  --binary-format MODE base64, hex
  --show-tags          Surface CBOR/YAML/MsgPack tags in JSON output
  --sheet NAME|IDX, --all-sheets, --header-row N, --values-only, --fill-merged
  --eval-formulas, --skip-hidden-sheets, --skip-hidden-rows, --skip-hidden-cols
  --out-sheet NAME, --xlsx-auto-width, --xlsx-autofilter
  --xlsx-freeze-header, --xlsx-shared-strings
  --expand-env, --proto, --proto-message, --delimiter, --header/--no-header, --quote
  --all-strings, --comment CHAR, --ragged
  --config FILE, --no-config, --explain-config
  -g/--glob PAT, --include PAT, --exclude PAT, --no-ignore, --hidden
  -r/--recursive, --files-from FILE
  --threads N, --max-depth N, --max-nodes N, --max-memory BYTES

EXAMPLES:
  stury fmt --check --report sarif config/
  stury fmt --to json:jcs -o canonical.json payload.json
  stury fmt --to parquet --skip-bad --quarantine bad.ndjson -o events.parquet events.ndjson
  stury fmt --to xlsx --xlsx-auto-width --xlsx-freeze-header --xlsx-autofilter \\
    -o report.xlsx data.csv

EXIT CODES:
  0  Success (or all files already formatted under --check / no diff under --diff)
  1  Files would be reformatted under --check or --diff
  2  CLI usage, invalid option, config error, or I/O open error
  5  Runtime, parse, transcoding, quarantine circuit-breaker, or resource-limit error

SEE ALSO:
  stury help formats, stury help streaming, stury help ci, stury help exit-codes
"
        }
        Some(HelpTopic::Diff) => {
            "\
stury diff - semantic tree and keyed columnar diff

USAGE:
  stury diff [OPTIONS] OLD NEW

OPTIONS:
  --from FORMAT        Force input format for both files
  --to json            Emit structured JSON diff output
  --table              Render columnar diff as an aligned terminal table
  --emit-patch         Emit RFC 6902 JSON Patch array (pipe into 'stury patch')
  --emit-merge-patch   Emit RFC 7396 JSON Merge Patch object (pipe into 'stury edit --merge-patch')
  --dups POLICY        Duplicate key handling: default, last, first, all, refuse
  --redact /PTR        Redact targeted fields / omit raw source snippets
  --key COLS           Primary key column(s) (comma-separated for tabular diff)
  --ignore-path PTR    Ignore path/pointer during diff (repeatable)
  --stat               Print summary counts (+added, -removed, ~modified)
  --no-moves           Disable move detection on tree diffs
  --encoding ENC, --encoding-lossy, --decompress
  --xml-arrays TAG[,TAG...], --xml-mixed MODE, --with-attrs, --yaml-schema MODE
  --sheet NAME|IDX, --all-sheets, --header-row N, --values-only, --fill-merged, --eval-formulas
  --skip-hidden-sheets, --skip-hidden-rows, --skip-hidden-cols
  --expand-env, --header/--no-header, --delimiter, --quote, --all-strings, --comment, --ragged
  -C/--color-output, -M/--monochrome-output, --color auto|always|never
  -o/--output FILE     Write diff output to FILE

EXAMPLES:
  stury diff old.yaml new.yaml
  stury diff --key id --table before.csv after.csv
  stury diff --ignore-path /updated_at --emit-patch a.json b.json > patch.json
  stury diff --stat --to json old.toml new.toml

EXIT CODES:
  0  Documents are semantically equal
  1  Differences found
  2  CLI usage, invalid option, or I/O open error
  5  Runtime, parse, or resource-limit error

SEE ALSO:
  stury help merge, stury help patch, stury help exit-codes
"
        }
        Some(HelpTopic::Merge) => {
            "\
stury merge - guarded 3-way semantic CST merge

USAGE:
  stury merge [OPTIONS] BASE OURS THEIRS

OPTIONS:
  --from FORMAT        Force input format
  --strategy MODE      strict (default), ours, theirs, conflict-markers (CST formats only)
  --ours / --theirs    Auto-resolve conflicts favoring ours or theirs
  --diff3              Emit git diff3 base section in conflict markers
  --base-label/--ours-label/--theirs-label LABEL
  --marker-size N      Conflict marker repeat width (1..=64, default: 7)
  --git                Git merge driver mode (write result in-place to OURS; exit 0/1)
  --install-git        Register stury as a git merge driver (local info/attributes by default)
  --uninstall-git      Remove managed stury git merge driver config and attributes block
  --global             Target user global git config and core.attributesFile
  --repo-attributes    Target tracked .gitattributes instead of info/attributes
  --dry-run            Print planned git config and attributes changes without writing
  --enable-xml         Opt in to *.xml merge driver (auto-excludes OOXML/ODF extensions)
  --enable-lua         Opt in to *.lua merge driver
  --formats LIST       Comma-separated CST format allowlist for --install-git
  --driver-name NAME   Custom git merge driver name (default: stury)
  --stury-bin PATH     Explicit stury executable path for --install-git
  --key COL            Primary key field for keyed array merging
  --encoding ENC, --encoding-lossy, --decompress
  -i/--in-place        Atomically write merged output back to OURS (refuses compressed files)
  -o/--output FILE     Write merged output to FILE (atomic on overwrite)

EXAMPLES:
  stury merge base.yaml ours.yaml theirs.yaml -o merged.yaml
  stury merge --strategy conflict-markers --diff3 base.toml ours.toml theirs.toml
  stury merge --key name --ours base.json ours.json theirs.json
  stury merge --git %O %A %B

EXIT CODES:
  0  Clean merge (no conflicts)
  1  Conflicts found (or written as conflict markers)
  2  CLI usage, invalid option, or I/O open error
  5  Runtime, parse, or resource-limit error

SEE ALSO:
  stury help diff, stury help edit, stury help exit-codes
"
        }
        Some(HelpTopic::Inspect) => {
            "\
stury inspect - zero-scan O(1) metadata & schema inspection

USAGE:
  stury inspect [OPTIONS] [FILE...]

  Reads footers/headers only for Parquet, Arrow IPC, STY, .dbsty/ dirs, XLSX/ODS, CSV/TSV,
  and sniffed files.

OPTIONS:
  --from FORMAT        Force input format
  --to FORMAT          Output format: json (default), yaml, toml, csv, table
  --table              Shorthand for --to table
  --encoding ENC, --encoding-lossy, --decompress
  --header/--no-header, --delimiter, --quote, --all-strings, --comment (CSV/TSV)
  --max-memory BYTES   Memory budget for footer/header reads
  -c/--compact-output, -C/--color-output, -M/--monochrome-output
EXAMPLES:
  stury inspect --table events.parquet
  stury inspect app.dbsty
  stury inspect --to yaml metrics.csv

EXIT CODES:
  0  Success
  2  CLI usage, invalid option, or file open error
  5  Runtime, corrupt header/footer, or resource-limit error

SEE ALSO:
  stury help formats, stury help db, stury help schema, stury help exit-codes
"
        }
        Some(HelpTopic::Outline) => {
            "\
stury outline - budget-bounded structural outline with copyable paths

USAGE:
  stury outline [OPTIONS] [FILE...]

  Summarizes tree, stream (NDJSON/YAML/CBOR/MsgPack), and tabular/columnar formats
  (CSV/TSV/Parquet/Arrow/STY/XLSX/ODS/.dbsty/) within a strict byte or token budget.

OPTIONS:
  --budget N           Maximum output size in bytes (alias: --budget-bytes; default: 4096)
  --budget-tokens N    Approximate token budget (~4 bytes/token)
  --max-depth N        Maximum container nesting depth to expand
  --path-style STYLE   Copyable path notation: jq (default), sq, json-pointer
  --to json | --json   Emit structured JSON outline
  --from FORMAT        Force input format
  --header/--no-header, --delimiter, --quote, --all-strings, --comment (CSV/TSV)
  --sheet NAME|IDX     Select worksheet (XLSX/ODS)
  --max-memory BYTES   Memory budget for input reads

EXAMPLES:
  stury outline --budget 512 config.yaml
  stury outline --budget-tokens 200 --json events.ndjson
  stury outline --path-style sq data.json
  stury outline metrics.parquet

EXIT CODES:
  0  Success
  2  CLI usage, invalid option, or I/O open error
  5  Runtime, parse, or resource-limit error

SEE ALSO:
  stury help inspect, stury help edit, stury help formats
"
        }
        Some(HelpTopic::Config) => {
            "\
stury config - inspect, validate, or emit JSON Schema for stury.toml

USAGE:
  stury config [show] [--to json] [--config FILE]
  stury config validate [--config FILE]
  stury config schema

OPTIONS:
  --config FILE        Load an explicit stury.toml file
  --no-config          Ignore discovered stury.toml files
  --check              Alias for 'stury config validate'
  --to json            Emit effective config as JSON
  -o/--output FILE     Write output to FILE instead of stdout

EXAMPLES:
  stury config show --to json
  stury config validate --config stury.toml
  stury config schema -o stury.schema.json

EXIT CODES:
  0  Success / valid configuration
  2  CLI usage, invalid option, config parse/jail error, or missing file
  5  Runtime or referenced schema read error

SEE ALSO:
  stury help ci, stury help validate, stury help exit-codes
"
        }
        Some(HelpTopic::Db) => {
            "\
stury db - embedded ACID/MVCC .dbsty/ directory database management

USAGE:
  stury db init <DB_DIR>
  stury db import <DB_DIR> <TABLE> <FILE> [--key COL[,COL...]] [--from FORMAT]
  stury db export <DB_DIR> <TABLE> [-o FILE] [--to FORMAT]
  stury db search <DB_DIR> <TABLE> <INDEX> <QUERY> [--limit N] [--require-all]
  stury db get <DB_DIR> <TABLE> <PK_JSON>
  stury db delete <DB_DIR> <TABLE> <PK_JSON>
  stury db drop <DB_DIR> <TABLE>
  stury db compact <DB_DIR> [--budget-bytes N]
  stury db verify <DB_DIR>
  stury db status <DB_DIR>
  stury db index create <DB_DIR> <TABLE> <NAME> --cols COL[,COL...]
         [--unique | --secondary | --search] [--weights W[,W...]]
  stury db index list <DB_DIR> [TABLE]
  stury db index drop <DB_DIR> <NAME>

QUERYING A .dbsty/ DATABASE:
  Pass the .dbsty/ directory directly to --sql (all tables are attached automatically),
  or register a table with --with NAME=DB_DIR for cross-format joins.
  For multi-table .dbsty/ dirs, NAME must match the table name (case-insensitive);
  arbitrary aliases work only for single-table DBs:
    stury --sql 'SELECT * FROM users WHERE score > 80' app.dbsty
    stury --sql --with users=app.dbsty \\
      'SELECT o.id, u.email FROM _ o JOIN users u ON o.user_id = u.id' orders.parquet

OPTIONS:
  --key COLS           Primary key column(s) for new tables on import (default: first column)
  --cols COLS          Indexed column(s) for 'db index create' (comma-separated)
  --unique             Create a unique secondary index (default for 'db index create')
  --secondary          Create a non-unique secondary index
  --search             Create a full-text / trigram search index
  --weights W[,W...]   Per-column BM25F weights for 'db index create --search'
  --from FORMAT        Force input format on import (csv, parquet, arrow, ndjson, json, xlsx, ...)
  --header/--no-header, --delimiter, --quote, --all-strings, --comment, --ragged
                       CSV/TSV read options on import
  --sheet NAME|IDX, --eval-formulas
                       XLSX/ODS read options on import
  --threads N          Worker threads for import/export
  -e/--exit-status     Exit 4 if export emitted no rows
  --to FORMAT          Output format on export/status/verify/search/get (json, ndjson, csv,
                       parquet, arrow, sty, xlsx, yaml, toml, table)
  -o/--output FILE     Write output to FILE instead of stdout
  --budget-bytes N     Incremental maintenance byte budget for 'db compact' (default: full compaction)
  --limit N            Maximum ranked hits for 'db search' (default: 20)
  --require-all        Require every query term to match in 'db search'
  --table              Shorthand for --to table

EXAMPLES:
  stury db init app.dbsty
  stury db import app.dbsty users users.csv --key id
  stury --sql 'SELECT name FROM users WHERE score > 80' --table app.dbsty
  stury db export app.dbsty users --to parquet -o users.parquet

EXIT CODES:
  0  Success
  2  CLI usage, invalid option, or directory/file open error
  4  No rows emitted on export under -e/--exit-status
  5  Runtime, integrity verification failure, or resource-limit error

SEE ALSO:
  stury help db <init|import|export|search|get|delete|drop|compact|verify|status|index>, stury help joins, stury help sql
"
        }
        Some(HelpTopic::DbInit) => {
            "\
stury db init - initialize a new .dbsty/ directory database

USAGE:
  stury db init <DB_DIR>

EXAMPLES:
  stury db init app.dbsty
  stury db init /var/lib/analytics.dbsty

EXIT CODES:
  0  Database initialized
  2  CLI usage, invalid path, or directory creation error
  5  Database already initialized or open error

SEE ALSO:
  stury help db, stury help db import, stury help db status
"
        }
        Some(HelpTopic::DbImport) => {
            "\
stury db import - load a file into a .dbsty/ table

USAGE:
  stury db import <DB_DIR> <TABLE> <FILE> [--key COL[,COL...]] [--from FORMAT]

OPTIONS:
  --key COLS           Primary key column(s) for new tables (default: first column)
  --from FORMAT        Force input format (csv, parquet, arrow, ndjson, json, xlsx, sty, ...)
  --header/--no-header, --delimiter, --quote, --all-strings, --comment, --ragged
  --sheet NAME|IDX, --eval-formulas
  --threads N          Worker threads for import

EXAMPLES:
  stury db import app.dbsty users users.csv --key id
  stury db import app.dbsty events events.ndjson --key tenant,id --from ndjson
  stury db import app.dbsty sheet1 workbook.xlsx --sheet 0 --key code

EXIT CODES:
  0  Import committed
  2  CLI usage, invalid option, or input open error
  5  Runtime, duplicate key, parse, or resource-limit error

SEE ALSO:
  stury help db, stury help db export, stury help db index, stury help joins
"
        }
        Some(HelpTopic::DbExport) => {
            "\
stury db export - export a .dbsty/ table to any writable format

USAGE:
  stury db export <DB_DIR> <TABLE> [-o FILE] [--to FORMAT]

OPTIONS:
  --to FORMAT          Output format (json, ndjson, csv, parquet, arrow, sty, xlsx, yaml,
                       toml, table)
  --table              Shorthand for --to table
  -o/--output FILE     Write output to FILE instead of stdout
  --threads N          Worker threads for export
  -e/--exit-status     Exit 4 if no rows are emitted

EXAMPLES:
  stury db export app.dbsty users --to parquet -o users.parquet
  stury db export app.dbsty users --table
  stury db export app.dbsty users --to ndjson -e -o users.ndjson

EXIT CODES:
  0  Success
  2  CLI usage, invalid option, or output open error
  4  No rows emitted under -e/--exit-status
  5  Runtime or unknown table error

SEE ALSO:
  stury help db, stury help db import, stury help sql
"
        }
        Some(HelpTopic::DbSearch) => {
            "\
stury db search - run ranked BM25F full-text search on a .dbsty/ table

USAGE:
  stury db search <DB_DIR> <TABLE> <INDEX> <QUERY> [--limit N] [--require-all] [--to FORMAT]

OPTIONS:
  --limit N            Maximum ranked hits (default: 20)
  --require-all        Require every query term to match
  --to FORMAT          Output format (json, ndjson, csv, table, ...)
  --table              Shorthand for --to table
  -e/--exit-status     Exit 4 if no hits are returned

EXAMPLES:
  stury db search app.dbsty docs idx_fts 'fast parser' --limit 10 --table

EXIT CODES:
  0  Success
  2  CLI usage or invalid option error
  4  No hits returned under -e/--exit-status
  5  Runtime or unknown table/index error

SEE ALSO:
  stury help db, stury help db index, stury help db get
"
        }
        Some(HelpTopic::DbGet) => {
            "\
stury db get - look up a single row by primary key in a .dbsty/ table

USAGE:
  stury db get <DB_DIR> <TABLE> <PK_JSON> [--to FORMAT] [-e|--exit-status]

OPTIONS:
  --to FORMAT          Output format (json, ndjson, yaml, toml, table, ...)
  --table              Shorthand for --to table
  -e/--exit-status     Exit 4 when the row is not found

EXAMPLES:
  stury db get app.dbsty users 42 --to json
  stury db get app.dbsty comp '[1,\"y\"]' -e

EXIT CODES:
  0  Success (or empty output when not found without -e)
  2  CLI usage, invalid PK JSON, or invalid option error
  4  Row not found under -e/--exit-status
  5  Runtime or unknown table error

SEE ALSO:
  stury help db, stury help db delete, stury help db search
"
        }
        Some(HelpTopic::DbDelete) => {
            "\
stury db delete - delete a row by primary key from a .dbsty/ table

USAGE:
  stury db delete <DB_DIR> <TABLE> <PK_JSON>

EXAMPLES:
  stury db delete app.dbsty users 42
  stury db delete app.dbsty comp '[1,\"x\"]'

EXIT CODES:
  0  Success
  2  CLI usage, invalid PK JSON, or invalid option error
  5  Runtime or unknown table error

SEE ALSO:
  stury help db, stury help db get, stury help db drop
"
        }
        Some(HelpTopic::DbDrop) => {
            "\
stury db drop - drop a table from a .dbsty/ database

USAGE:
  stury db drop <DB_DIR> <TABLE>

EXAMPLES:
  stury db drop app.dbsty old_events

EXIT CODES:
  0  Success
  2  CLI usage or invalid option error
  5  Runtime or unknown table error

SEE ALSO:
  stury help db, stury help db status, stury help db compact
"
        }
        Some(HelpTopic::DbCompact) => {
            "\
stury db compact - compact columnar segments and reclaim space in .dbsty/

USAGE:
  stury db compact <DB_DIR> [--budget-bytes N]

OPTIONS:
  --budget-bytes N     Incremental maintenance byte budget (default: full compaction)

EXAMPLES:
  stury db compact app.dbsty
  stury db compact app.dbsty --budget-bytes 16777216

EXIT CODES:
  0  Compaction complete
  2  CLI usage or invalid option error
  5  Runtime, corruption, or I/O error

SEE ALSO:
  stury help db, stury help db status, stury help db verify
"
        }
        Some(HelpTopic::DbVerify) => {
            "\
stury db verify - verify checksums and structural integrity of .dbsty/

USAGE:
  stury db verify <DB_DIR> [--to FORMAT] [-o FILE]

OPTIONS:
  --to FORMAT          Output format (json, yaml, toml, csv, table)
  --table              Shorthand for --to table
  -o/--output FILE     Write report to FILE instead of stdout

EXAMPLES:
  stury db verify app.dbsty
  stury db verify app.dbsty --to json

EXIT CODES:
  0  Database verified clean
  2  CLI usage or invalid path argument
  5  Checksum mismatch, corruption, or I/O error

SEE ALSO:
  stury help db, stury help db status, stury help db compact
"
        }
        Some(HelpTopic::DbStatus) => {
            "\
stury db status - inspect tables, row counts, versions, and storage stats

USAGE:
  stury db status <DB_DIR> [--to FORMAT] [-o FILE]

OPTIONS:
  --to FORMAT          Output format (json, yaml, toml, csv, table)
  --table              Shorthand for --to table
  -o/--output FILE     Write status output to FILE instead of stdout

EXAMPLES:
  stury db status app.dbsty
  stury db status app.dbsty --table

EXIT CODES:
  0  Success
  2  CLI usage or invalid path argument
  5  Runtime or database open error

SEE ALSO:
  stury help db, stury help inspect, stury help db verify
"
        }
        Some(HelpTopic::DbIndex) => {
            "\
stury db index - manage unique, secondary, and full-text search indexes

USAGE:
  stury db index create <DB_DIR> <TABLE> <NAME> --cols COL[,COL...]
         [--unique | --secondary | --search] [--weights W[,W...]]
  stury db index list <DB_DIR> [TABLE]
  stury db index drop <DB_DIR> <NAME>

OPTIONS:
  --cols COLS          Indexed column(s) for 'create' (comma-separated, required)
  --unique             Create a unique secondary index (default)
  --secondary          Create a non-unique secondary index
  --search             Create a full-text / trigram search index
  --weights W[,W...]   Per-column BM25F weights in [0.03125, 4095] (1/16 steps; requires --search)

EXAMPLES:
  stury db index create app.dbsty users idx_email --cols email --unique
  stury db index create app.dbsty docs idx_fts --cols title,body --search --weights 2.0,1.0
  stury db index list app.dbsty users
  stury db index drop app.dbsty idx_email

EXIT CODES:
  0  Success
  2  CLI usage, invalid option, or missing --cols
  5  Runtime, duplicate index/value, or unknown table/index error

SEE ALSO:
  stury help db, stury help db import, stury help sql
"
        }
        Some(HelpTopic::Schema) => {
            "\
stury schema - schema inference, impact analysis, migration planning, codegen, and conversion

USAGE:
  stury schema infer [INPUT...] [--dialect json-schema|sql-ddl|proto|avro] [--two-pass]
         [--table NAME] [--name NAME] [--out PATH]
  stury schema impact <OLD> <NEW> [--mode backward|forward|full] [--format text|json] [--out PATH]
  stury schema migrate <OLD> <NEW> [--table NAME] [--format text|json] [--out PATH]
  stury schema codegen <SCHEMA> --target rust|ts|typescript|python|sql|json-schema|proto|avro
         [--name NAME] [--table NAME] [--serde|--no-serde]
         [--python-style dataclass|typeddict] [--out PATH]
  stury schema convert <SCHEMA> --to json-schema|sql-ddl|proto|avro
         [--name NAME] [--table NAME] [--proto-message NAME] [--out PATH]

OPTIONS:
  --dialect NAME      Output schema dialect for 'infer': json-schema (default), sql-ddl, proto, avro
  --two-pass          Re-validate inputs and widen constraints in 'infer'
  --mode MODE         Compatibility direction for 'impact': backward (default), forward, full
  --format text|json  Output format for 'impact' and 'migrate' (default: text; overrides --to json)
  --target TARGET     Codegen target: rust, ts|typescript, python, sql, json-schema, proto, avro
  --to TARGET         Target schema dialect for 'convert': json-schema, sql-ddl, proto, avro
  --proto-message N   Target root message name when loading a .proto schema
  --schema-draft VER  JSON Schema draft override: 4, 6, 7, 2019-09, 2020-12
  --allow-files / --no-file-refs
                      Enable or forbid external local $ref file resolution
  --format-assert / --no-format
                      Force JSON Schema format assertions on or off
  --name NAME         Root type/schema name ('infer', 'codegen', 'convert')
  --table NAME        SQL table name ('infer', 'migrate', 'codegen', 'convert')
  --serde/--no-serde  Enable/disable Rust serde derives in 'codegen' (default: off)
  --python-style MODE dataclass (default) or typeddict ('codegen --target python')
  -o/--output/--out   Write output to PATH instead of stdout
  --max-depth N, --max-nodes N, --max-steps N, --max-memory BYTES, --threads N

EXAMPLES:
  stury schema infer --two-pass events.ndjson --out events.schema.json
  stury schema impact --mode backward v1.proto v2.proto
  stury schema migrate v1.sql v2.sql --table users --format json
  stury schema codegen user.schema.json --target rust --name User --serde --out user.rs
  stury schema convert user.proto --to avro --out user.avsc

EXIT CODES:
  0  Success / compatible ('migrate' always exits 0 on valid schemas)
  1  Breaking or review-required evolution ('impact')
  2  CLI usage, invalid option, schema parse, or I/O open error
  5  Runtime, input parse, or resource-limit error

SEE ALSO:
  stury help schema <infer|impact|migrate|codegen|convert>, stury help validate, stury help ci
"
        }
        Some(HelpTopic::SchemaInfer) => {
            "\
stury schema infer - infer JSON Schema or SQL DDL from sample data

USAGE:
  stury schema infer [INPUT...] [--dialect json-schema|sql-ddl] [--two-pass]
         [--table NAME] [--name NAME] [--out PATH]

OPTIONS:
  --dialect NAME      Output schema dialect: json-schema (default), sql-ddl
  --two-pass          Re-validate inputs and widen constraints
  --name NAME         Root schema title / name
  --table NAME        SQL table name (with --dialect sql-ddl)
  -o/--output/--out   Write inferred schema to PATH instead of stdout
  --max-depth N, --max-nodes N, --max-steps N, --max-memory BYTES, --threads N

EXAMPLES:
  stury schema infer events.ndjson --two-pass -o events.schema.json
  stury schema infer --dialect sql-ddl --table orders orders.csv

EXIT CODES:
  0  Success
  2  CLI usage, invalid option, or input open error
  5  Runtime, parse, or resource-limit error

SEE ALSO:
  stury help schema, stury help schema codegen, stury help validate
"
        }
        Some(HelpTopic::SchemaImpact) => {
            "\
stury schema impact - analyze compatibility between two schema versions

USAGE:
  stury schema impact <OLD> <NEW> [--mode backward|forward|full] [--format text|json] [--out PATH]

OPTIONS:
  --mode MODE         Compatibility direction: backward (default), forward, full
  --format text|json  Output format (default: text)
  --schema-draft VER  JSON Schema draft override: 4, 6, 7, 2019-09, 2020-12
  --allow-files / --no-file-refs
  -o/--output/--out   Write report to PATH instead of stdout
  --max-depth N, --max-nodes N, --max-memory BYTES

EXAMPLES:
  stury schema impact v1.schema.json v2.schema.json
  stury schema impact --mode full --format json old.sql new.sql

EXIT CODES:
  0  Compatible evolution
  1  Breaking or review-required changes detected
  2  CLI usage, invalid option, schema parse, or I/O open error
  5  Runtime or resource-limit error

SEE ALSO:
  stury help schema, stury help schema migrate, stury help ci
"
        }
        Some(HelpTopic::SchemaMigrate) => {
            "\
stury schema migrate - generate a migration plan between two schemas

USAGE:
  stury schema migrate <OLD> <NEW> [--table NAME] [--format text|json] [--out PATH]

OPTIONS:
  --table NAME        SQL table name override
  --format text|json  Output format (default: text)
  --schema-draft VER  JSON Schema draft override: 4, 6, 7, 2019-09, 2020-12
  --allow-files / --no-file-refs
  -o/--output/--out   Write migration plan to PATH instead of stdout
  --max-depth N, --max-nodes N, --max-memory BYTES

EXAMPLES:
  stury schema migrate v1.sql v2.sql --table users
  stury schema migrate v1.schema.json v2.schema.json --format json -o plan.json

EXIT CODES:
  0  Migration plan emitted
  2  CLI usage, invalid option, schema parse, or I/O open error
  5  Runtime or resource-limit error

SEE ALSO:
  stury help schema, stury help schema impact, stury help validate
"
        }
        Some(HelpTopic::SchemaCodegen) => {
            "\
stury schema codegen - generate typed source code or schemas from a schema

USAGE:
  stury schema codegen <SCHEMA> --target rust|ts|typescript|python|sql|json-schema|proto|avro [OPTIONS]

OPTIONS:
  --target TARGET     rust, ts|typescript, python, sql, json-schema, proto, avro (required)
  --name NAME         Root generated type or schema name
  --table NAME        SQL table name (with --target sql)
  --proto-message N   Target root message name when loading a .proto schema
  --serde/--no-serde  Enable/disable Rust serde derives (default: off)
  --python-style MODE dataclass (default) or typeddict (with --target python)
  --schema-draft VER  JSON Schema draft override: 4, 6, 7, 2019-09, 2020-12
  --allow-files / --no-file-refs
  -o/--output/--out   Write generated code to PATH instead of stdout

EXAMPLES:
  stury schema codegen user.schema.json --target rust --name User --serde -o user.rs
  stury schema codegen user.proto --target ts --name User -o user.ts
  stury schema codegen event.avsc --target python --python-style typeddict

EXIT CODES:
  0  Code generated
  2  CLI usage, invalid option, schema parse, or I/O open error
  5  Runtime or resource-limit error

SEE ALSO:
  stury help schema, stury help schema convert, stury help schema infer, stury help validate
"
        }
        Some(HelpTopic::SchemaConvert) => {
            "\
stury schema convert - translate schemas across JSON Schema, SQL DDL, Protobuf, and Avro

USAGE:
  stury schema convert <SCHEMA> --to json-schema|sql-ddl|proto|avro [OPTIONS]

OPTIONS:
  --to TARGET         Target schema dialect: json-schema, sql-ddl, proto, avro (required)
  --name NAME         Root message, record, or schema name override
  --table NAME        SQL table name override (with --to sql-ddl)
  --proto-message N   Target root message name when reading a .proto schema
  --schema-draft VER  JSON Schema draft override: 4, 6, 7, 2019-09, 2020-12
  --allow-files / --no-file-refs
                      Enable or forbid external local $ref / import resolution
  -o/--output/--out   Write converted schema to PATH instead of stdout
  --max-depth N, --max-nodes N, --max-memory BYTES

EXAMPLES:
  stury schema convert user.schema.json --to proto --name User --out user.proto
  stury schema convert user.proto --to avro --out user.avsc
  stury schema convert event.avsc --to sql-ddl --table events --out events.sql
  stury schema convert users.sql --to json-schema --out users.schema.json

EXIT CODES:
  0  Schema converted
  2  CLI usage, invalid option, schema parse, or I/O open error
  5  Runtime or resource-limit error

SEE ALSO:
  stury help schema, stury help schema codegen, stury help schema impact, stury help validate
"
        }
        Some(HelpTopic::Repl) => HELP_REPL,
        Some(HelpTopic::Follow) => HELP_FOLLOW,
        Some(HelpTopic::Serve) => HELP_SERVE,
        Some(HelpTopic::Mcp) => HELP_MCP,
        #[cfg(target_family = "wasm")]
        Some(HelpTopic::Lsp) => HELP_LSP,
        #[cfg(not(target_family = "wasm"))]
        Some(HelpTopic::Lsp) => {
            "\
stury lsp - lightweight synchronous stdio Language Server Protocol server

USAGE:
  stury lsp [--stdio] [--schema PATH] [--from FMT] [--no-formatting]
            [--max-doc-bytes N] [--max-docs N] [--max-request-bytes N]

OPTIONS:
  --stdio                Use strict Content-Length JSON-RPC 2.0 over stdio (default)
  --schema PATH          Offline schema file (JSON Schema, SQL DDL, XSD, or DTD)
  --from FMT             Force document format when URI extension is absent
  --no-formatting        Disable textDocument/formatting capability
  --max-doc-bytes N      Maximum open document size in bytes (default: 8 MiB)
  --max-docs N           Maximum simultaneously open documents (default: 64)
  --max-request-bytes N  Maximum incoming JSON-RPC body size in bytes (default: 16 MiB)

EXAMPLES:
  stury lsp --stdio
  stury lsp --schema config.schema.json --from yaml
  stury lsp --no-formatting --max-docs 16

EXIT CODES:
  0    Clean shutdown after LSP 'shutdown' + 'exit'
  1    EOF or 'exit' before 'shutdown', or framing error
  2    CLI usage, invalid option, or schema load error
  5    Runtime or resource-limit error

SEE ALSO:
  stury help serve, stury help mcp, stury help validate, stury help exit-codes
"
        }
        Some(HelpTopic::Completions) => HELP_COMPLETIONS,
        Some(HelpTopic::Formats) => HELP_FORMATS,
        Some(HelpTopic::Languages) => HELP_LANGUAGES,
        Some(HelpTopic::Jq) => {
            "\
stury help jq - jq 1.8.2 query language (default)

USAGE:
  stury [OPTIONS] FILTER [FILE...]
  stury --jq [OPTIONS] FILTER [FILE...]

NOTES:
  - Strict RFC 8259 JSON parsing and exact 64-bit integer arithmetic past 2^53.
  - Works on JSON, YAML, TOML, JSONC, XML, CSV, Parquet, CBOR, etc.
  - Tabular/streaming formats (NDJSON, CSV, Parquet) emit one object per row;
    pass -s/--slurp to collect rows into a single JSON array before indexing.
  - Writing to -o FILE.ndjson automatically emits compact NDJSON (or pass -c).

EXAMPLES:
  stury '.items[] | select(.active) | .name' data.json
  stury -s 'map(select(.status >= 500)) | length' logs.ndjson
  stury -r '.service.name' app.yaml
"
        }
        Some(HelpTopic::Sq) => {
            "\
stury help sq - Stury Query language (pipelines, joins, check, lossless update)

USAGE:
  stury --sq [OPTIONS] FILTER [FILE...]
  stury edit --sq [OPTIONS] UPDATE_SCRIPT [FILE...]
  stury check --sq [OPTIONS] CHECK_SCRIPT [FILE...]

PIPELINES & JOINS:
  Root document is 'input'. Auxiliary --with NAME=[FORMAT:]PATH files live under 'sources.<name>'.
  for s in input.services where s.replicas > 1 {
    left_join t in sources.teams on s.team == t.team
    yield { name: s.name, owner: t?.owner ?? \"none\", replicas: to_int(s.replicas) }
  }
  group r in input by k = r.tier into rows {
    yield { tier: k, n: count(rows), total: sum(rows[*].amount) }
  }

LOSSLESS UPDATES ('stury edit --sq' or auto-detected by 'stury edit'):
  Always address paths via 'input.' (e.g. 'input.server.port', NOT '.server.port').
  set input.server.port = 9090
  set? input.server.region = args?.region         # skips if absent
  insert tls = true after input.server.port       # also: before
  move input.labels before input.server
  rename input.service -> app_name
  drop input.server.deprecated
  append input.pools = { name: \"backup\" }         # also: prepend, merge
  for p in input.pools where p.weight == 0 { drop p }

DECLARATIVE CHECKS ('stury check --sq'):
  assert on input.port: input.port >= 1024 else \"privileged port\"
  warn on input.host: not ends_with(input.host, \".example\") else \"placeholder\"
"
        }
        Some(HelpTopic::Sql) => {
            "\
stury help sql - stateless vectorized SQL over any format

USAGE:
  stury --sql [OPTIONS] 'SELECT ... FROM _' [FILE...]

KEY RULES:
  - Primary input file (or stdin) is bound as table '_' (or 'input').
  - Register extra files as named tables with repeatable --with NAME=[FORMAT:]PATH.
  - Expand nested JSON/YAML arrays using FROM/JOIN table-function UNNEST:
    'SELECT u.x FROM _ CROSS JOIN UNNEST(_.items) AS u(x)' (not 'SELECT UNNEST(...)'),
    or use '--sq' ('for x in input.items { ... }').
  - Output renders as JSON objects (use --table / --to markdown for tables, -c or -o out.ndjson
    for NDJSON, or pipe '-c' into 'stury -s --from ndjson \".\"' for a single JSON array).

EXAMPLES:
  stury --sql \\
    'SELECT team, COUNT(*) AS n, SUM(cost) AS total FROM _ GROUP BY team ORDER BY total DESC' \\
    --table usage.parquet
  stury --sql --with teams=teams.csv \\
    'SELECT u.service, t.owner FROM _ u JOIN teams t ON u.team = t.team' usage.parquet
  stury --sql 'SUMMARIZE _' --table cities.csv
  stury --sql 'SELECT id, ~jq(payload){.user.name} AS user FROM _' events.ndjson
  stury --skip-bad --quarantine bad.ndjson \\
    --sql 'SELECT service, COUNT(*) AS n FROM _ WHERE status >= 500 GROUP BY service' events.ndjson
"
        }
        Some(HelpTopic::JsonPath) => {
            "\
stury help jsonpath - RFC 9535 JSONPath queries

USAGE:
  stury --jsonpath [OPTIONS] '$.path' [FILE...]

NOTES:
  - Supports inline ~lang{...} embeds in filters and trailing chains (e.g. '$.html ~css{a text{}}').

EXAMPLES:
  stury --jsonpath '$.items[?@.score > 90].name' data.json
  stury --jsonpath '$..replicas' services.yaml
"
        }
        Some(HelpTopic::XPath) => {
            "\
stury help xpath - W3C XPath 1.0 queries over XML/HTML

USAGE:
  stury --xpath [--xpath-ns PREFIX=URI]... [OPTIONS] 'EXPR' [FILE...]

NOTES:
  - Pass -r/--raw-output for unquoted text/attribute strings.
  - Bind XML namespaces with repeatable --xpath-ns PREFIX=URI.
  - Supports inline ~lang{...} embeds in predicates and trailing chains.

EXAMPLES:
  stury --xpath -r '//book[@lang=\"en\"]/title/text()' books.xml
  stury --xpath --xpath-ns a=http://www.w3.org/2005/Atom -r '//a:entry/a:title/text()' feed.xml
"
        }
        Some(HelpTopic::Css) => {
            "\
stury help css - CSS selector extraction over HTML/XML

USAGE:
  stury --css [OPTIONS] 'SELECTOR [DISPLAY]' [FILE...]

DISPLAY SUFFIXES:
  text{}        Extracted text content
  attr{name}    Attribute value
  html{}        Outer HTML fragment
  json{}        Structured JSON node
  table{}       Parse HTML <table> into row objects

NOTES:
  - Supports trailing ~lang{...} embed chains (e.g. 'a.story text{} ~sq{upper(input)}').

EXAMPLES:
  stury --css 'a[href] attr{href}' page.html
  stury --css 'table table{}' report.html
"
        }
        Some(HelpTopic::Peg) => {
            "\
stury help peg - cut-bounded PEG grammar extraction

USAGE:
  stury -R --peg 'RULE' [FILE...]

NOTES:
  - Supports field-level embeds inside { ... } and trailing ~lang{...} post-match embeds
    (e.g. trailing ~sql{...} aggregates across all matched -R lines).

EXAMPLE:
  stury -R --peg \\
    'line <- { ip: [0-9.]+, \" \", method: [A-Z]+, \" \", status: [0-9]+ :int }' access.log
"
        }
        Some(HelpTopic::Ci) => {
            "\
stury help ci - stury.toml, CI reports, baselines, and quarantine workflows

CONFIG DISCOVERY:
  Precedence: --config FILE > STURY_CONFIG > upward search for stury.toml (stops at .git).
  Auto-discovered configs jail referenced paths (lib_dirs, baseline, schemas) to config root.
  Use 'stury config validate' to check stury.toml and 'stury --explain-config' to trace rules.

CI REPORTS & BASELINES:
  --report/--ci-format FORMAT  lines (default), json, sarif, github, gitlab, junit
  --baseline FILE              Suppress findings in FILE (line/col-independent SHA-256)
  --update-baseline FILE       Atomically save current findings as a version-1 baseline (exit 0)
  --baseline-root DIR          Root directory for normalizing relative finding paths
  --no-baseline                Ignore configured baseline from stury.toml
  --max-errors N               Cap emitted active findings per file
  --redact /PTR                Redact targeted values in reports and quarantine records

QUARANTINE & CIRCUIT BREAKERS (NDJSON / CSV / TSV):
  --quarantine FILE            Write bad records as NDJSON envelopes (implies --skip-bad)
  --skip-bad                   Skip malformed rows instead of aborting
  --max-bad-rows N             Abort with exit 5 when bad rows exceed N
  --max-bad-ratio R            Abort with exit 5 when bad_rows/total_rows exceeds R (0.0..=1.0)

EXAMPLES:
  stury check --schema schemas/api.schema.json --report sarif -o results.sarif configs/
  stury check --update-baseline .stury-baseline.json config/
  stury check --baseline .stury-baseline.json --report github config/
  stury fmt --check --report junit -o junit.xml manifests/

EXIT CODES:
  0  Clean / no new findings beyond baseline / baseline updated
  1  Active findings or unformatted files under --check
  2  CLI usage, config validation/jail error, or schema parse error
  5  Runtime, parse, quarantine circuit-breaker, or resource-limit error

SEE ALSO:
  stury help validate, stury help config, stury help fmt, stury help exit-codes
"
        }
        Some(HelpTopic::Streaming) => {
            "\
stury help streaming - bounded-memory streaming, follow, compression, and HTML rewriting

STREAMING MODES:
  --stream / --stream-errors   Emit jq [path, leaf] events without building a DOM (--jq only)
  -F/--follow                  Tail growing NDJSON, JSON-seq (--seq), or raw-line (-R) files
  --follow-poll-ms N           Idle poll interval in ms (default: 25)
  --from-start                 Start reading followed files from byte 0 (default: EOF)
  --follow-max-events N        Stop cleanly with exit 0 after N emitted events
  --every DUR                  Aggregate into tumbling windows (files or piped stdin)
  --window DUR                 Sliding window span (multiple of --every, max 360 panes)
  --emit-empty                 Emit empty windows on idle ticks
  --no-window-meta             Suppress _window_start/_window_end/_window_count metadata
  --seq                        Read and write RFC 7464 RS-delimited JSON text sequences
  stury rewrite --html         Constant-RAM streaming HTML5 rewriter driven by CSS selectors

COMPRESSION & ENCODING:
  --decompress                 Decompress gzip, zstd, lz4, bzip2, or xz input streams
  --compress CODEC             Compress output stream (none, gzip, zstd, lz4)
  --compress-level N           Codec compression level (requires --compress)
  --encoding ENC               Transcode input (auto, utf-8, utf-16le/be, utf-32le/be,
                               latin1, windows-1252)
  --encoding-lossy             Replace invalid byte sequences with U+FFFD

BOUNDED EXECUTION:
  --max-memory BYTES           Cap partial line buffers, decompression, and operator memory
  --skip-bad / --quarantine    Keep streaming past malformed NDJSON/CSV rows
  --max-bad-rows / --max-bad-ratio
                               Trip circuit breaker (exit 5) if bad rows exceed budget

EXAMPLES:
  stury --jq --stream 'select(length == 2)' huge.json
  stury -F --from-start --max-memory 16777216 'select(.level == \"error\")' app.ndjson
  stury fmt --decompress --encoding windows-1252 --compress zstd -o out.ndjson.zst raw.csv.gz
  stury rewrite --html --remove 'script' --set-attr 'img' loading=lazy page.html

EXIT CODES:
  0    Success (or --follow-max-events reached)
  2    CLI usage, invalid option, invalid rewrite selector/rule, or file open error
  3    Query compile error
  5    Runtime, parse, transcoding, circuit-breaker, or memory-limit error
  130  Interrupted by SIGINT / Ctrl-C

SEE ALSO:
  stury help follow, stury help rewrite, stury help formats, stury help exit-codes
"
        }
        Some(HelpTopic::Joins) => {
            "\
stury help joins - cross-format SQL and sq joins with --with and .dbsty/

ATTACHING TABLES:
  Primary input is bound as table '_' (or 'input') in --sql, and 'input' in --sq.
  Register extra files with repeatable --with NAME=[FORMAT:]PATH:
    --sql   Query registered tables directly by NAME (e.g. 'JOIN teams t ON ...')
    --sq    Access registered sources under sources.<name> (e.g. 'sources.teams')
  Pass a .dbsty/ directory directly to --sql to attach all tables, or use --with NAME=app.dbsty.
  For multi-table .dbsty/ dirs, NAME must match the table name (case-insensitive);
  arbitrary aliases work only for single-table DBs.

MULTI-FILE & SCHEMA-DRIFT FLAGS:
  --with-filename              Add _filename provenance column to SQL/relational queries
  --null-missing-columns       Fill missing columns with NULL when unioning heterogeneous files
  --partition-by COL[,COL...]  Write Hive-partitioned Parquet/Arrow directories to -o <dir>
  --explain / --explain-analyze
                               Inspect pushdown, join order, and runtime timings

EXAMPLES:
  stury --sql --with teams=teams.csv \\
    'SELECT u.service, t.owner FROM _ u JOIN teams t ON u.team = t.team' usage.parquet
  stury --sql --with meta=yaml:meta.yaml \\
    'SELECT e.id, m.env FROM _ e LEFT JOIN meta m ON e.app = m.app' events.ndjson
  stury --sq --with owners=owners.csv '
    for s in input.services {
      left_join o in sources.owners on s.team == o.team;
      yield { s: s.name, owner: o?.owner }
    }' services.yaml
  stury --sql --with users=app.dbsty \\
    'SELECT o.id, u.email FROM _ o JOIN users u ON o.user_id = u.id' orders.parquet

EXIT CODES:
  0  Success
  2  CLI usage, invalid --with spec, duplicate name, or file open error
  3  SQL or sq query compile error
  5  Runtime, parse, type, or resource-limit error

SEE ALSO:
  stury help sql, stury help sq, stury help db, stury help exit-codes
"
        }
        Some(HelpTopic::Anonymize) => {
            "\
stury anonymize - keyed deterministic pseudonymization and heuristic sanitization

USAGE:
  stury anonymize [OPTIONS] [FILE]

KEY SOURCES (required unless --detect-only; never uses ambient OS entropy):
  --key-env VAR          Read key from env var VAR ('hex:<digits>' or raw UTF-8)
  --key-file PATH        Read key from file (<= 4 KiB; warns on mode & 0o077 != 0)
  --secret-key VAL       Pass key inline (warns about shell-history/ps exposure)
  --seed N               Deterministic non-secret test key (emits mode=\"seeded-test\")

RULES & OPTIONS:
  --rule PATH=CLASS      Inline rule (repeatable; email|ipv4|ipv6|uuid|phone|phone-full|
                         string-shape|token|numeric-bucket:W|numeric-jitter:R|
                         date-shift:DAYS|redact|drop|keep)
  --rules FILE           Load [[rule]] definitions from TOML file
  --schema FILE          Derive rules from JSON Schema format annotations
  --detect / --detect-only  Opt-in heuristic detection (zero raw values emitted)
  --per-field            Scope HMAC tags to each field path
  --preserve-prefix N    Preserve top N bits of IPv4 addresses (0..=32)
  --full-ip-space        Map IPv4 across full space instead of RFC 5737 TEST-NET
  --phone-full-hash      Hash all non-country-code phone digits instead of NA 555-01xx
  --per-entity-shift COL Derive per-entity date shifts from COL
  --dups refuse          Refuse duplicate object keys
  --salt-key TAG         Rotate HMAC scope tag (breaks cross-run linkage)
  --report-file PATH|-   Write structured JSON audit report (zero raw values or keys)
  -o/--output FILE       Write anonymized output atomically to FILE

EXAMPLES:
  export STURY_ANON_KEY=\"hex:$(openssl rand -hex 32)\"
  stury anonymize --key-env STURY_ANON_KEY --rule email=email --rule user.ip=ipv4 events.ndjson
  stury anonymize --detect-only users.json
  stury anonymize --seed 42 --rules rules.toml --report-file audit.json cfg.yaml

EXIT CODES:
  0    Success
  2    CLI usage error, invalid/missing key, invalid rule, or --emit-map refusal
  5    Parse, duplicate-key (--dups refuse), CST edit, or memory-budget error
  130  Interrupted by SIGINT / Ctrl-C
"
        }
        Some(HelpTopic::Synth) => {
            "\
stury synth - deterministic synthetic data generation from schemas or sketch profiles

USAGE:
  stury synth [OPTIONS]

SOURCES:
  --schema FILE          Generate rows matching JSON Schema
  --sketch FILE          Generate rows from a privacy-aware STSP sketch profile
  --sample FILE          Infer distribution profile and generate rows
  --emit-sketch FILE     Infer from --sample/FILE and write STSP sketch profile

PRIVACY DEFAULTS (--emit-sketch):
  Omits raw numeric quantile samples and string category values by default.
  --include-kll          Opt in to embedding raw numeric quantile samples (warns on stderr)
  --include-categories   Opt in to embedding raw string category counts (warns on stderr)

GENERATION & GUARDRAILS:
  --seed N               Deterministic PRNG seed (identical across --threads)
  --rows N               Number of rows to generate (default: 10)
  --threads N            Parallel morsel threads (order-preserving deterministic)
  --to ndjson|json|csv|tsv  Output format (default: ndjson)
  --fallback-pattern STR Safe ASCII fallback when regex pattern is unsupported
  --max-rows N           Row cap (default: 10000000)
  --max-output-bytes N   Byte cap (default: 1 GiB)
  --max-depth N          Nesting depth cap (default: 32, max: 64)
  --max-array-len N      Array length cap (default: 64, max: 4096)
  --max-map-entries N    Object member cap (default: 64, max: 4096)
  --max-string-len N     String byte length cap (default: 256, max: 65536)
  --max-pattern-steps N  Pattern step cap (default: 1024)
  --max-ref-expansions N Per-row $ref expansion cap (default: 512)
  -o/--output FILE       Write output atomically to FILE

EXAMPLES:
  stury synth --schema user.schema.json --rows 1000 --seed 42 --threads 4 -o users.ndjson
  stury synth --sample events.ndjson --emit-sketch events.stsp
  stury synth --sketch events.stsp --rows 500 --to csv -o synth.csv

EXIT CODES:
  0    Success
  2    CLI usage error, invalid schema/profile, or --rows exceeding --max-rows
  5    Output byte cap, $ref expansion cap, or unsupported regex pattern error
  130  Interrupted by SIGINT / Ctrl-C
"
        }
        Some(HelpTopic::Pipeline) => {
            "\
stury pipeline - zero-serialization in-process declarative data pipelines

USAGE:
  stury pipeline <SPEC_FILE_OR_NAME> [OPTIONS]

ARGUMENTS:
  <SPEC_FILE_OR_NAME>    Path to a TOML/YAML/JSON pipeline spec file, or the name of a
                         [pipeline.<name>] section in stury.toml

OPTIONS:
  --config PATH          Explicit stury.toml configuration file
  --dry-run              Print the parsed pipeline plan without executing or writing
  --explain              Print the pipeline plan to stderr and exit
  --explain-analyze      Execute and print per-stage row/memory metrics to stderr
  --max-memory SIZE      Override shared pipeline BudgetPool memory ceiling
  -o/--output PATH       Override sink.path output destination
  --to FORMAT            Override sink.format output format

STAGES (in-process over shared VectorBatch streams):
  query                  lang = \"sql\" | \"sq\" | \"jq\", expr = \"...\", optional with tables
  anonymize              Column pseudonymization/redaction/masking via ops::anonymize
  check                  In-process SchemaDoc validation (on_error = \"fail\" | \"quarantine\")

EXAMPLES:
  stury pipeline etl.toml
  stury pipeline daily_orders --config stury.toml --dry-run
  stury pipeline etl.yaml --explain

EXIT CODES:
  0    Pipeline completed cleanly (or --dry-run / --explain succeeded)
  1    A check stage reported schema validation findings
  2    CLI usage error, invalid pipeline spec, or missing source/config file
  5    Runtime, query, I/O, or memory-budget error

SEE ALSO:
  stury help config, stury help sql, stury help check, stury help anonymize
"
        }
        Some(HelpTopic::ExitCodes) => HELP_EXIT_CODES,
        Some(HelpTopic::All) => HELP_ALL_TEXT,
    }
}
