//! Static help texts, help topics, and topic lookup for the `stury` CLI.

#![forbid(unsafe_code)]

use crate::cli::completions::{
    HELP_COMPLETIONS, HELP_EXIT_CODES, HELP_FOLLOW, HELP_FORMATS, HELP_LANGUAGES, HELP_MCP,
    HELP_REPL, HELP_SERVE,
};

pub(crate) const HELP_TEXT: &str = "\
stury - multi-format structured data query, validation, and lossless edit CLI

USAGE:
  stury [OPTIONS] [FILTER] [FILE...]
  stury <SUBCOMMAND> [OPTIONS] ...
  stury help [SUBCOMMAND|jq|sq|sql|jsonpath|xpath|css|peg|formats|languages|config|exit-codes|all]

SUBCOMMANDS:
  validate|check  Validate syntax, schemas (--schema), or sq assertions (--sq)
  fmt             Format or convert between structured formats (--from / --to)
  edit | patch    Lossless byte-preserving CST editing and RFC 6902 patching
  rewrite         Streaming constant-RAM HTML5 rewriting (--html)
  diff | merge    Semantic tree / keyed columnar diff and guarded 3-way merge
  inspect         Zero-scan O(1) metadata and schema inspection
  schema          Infer, impact, migrate, or codegen schemas
  config          Inspect, validate, or emit JSON Schema for stury.toml
  db              Manage .dbsty/ databases (init, import, export, search, get, delete, drop, compact, verify, status, index)
  repl            Interactive cancellable query REPL (also: stury --repl)
  serve | mcp     Persistent JSON-RPC/NDJSON daemon (--stdio/--socket) & MCP server (--mcp)
  completions     Generate shell completions (bash, zsh, fish, powershell, elvish)
  help            Show focused help for a subcommand or topic

COMMON OPTIONS:
  --jq | --sq | --sql | --jsonpath | --xpath | --css | --peg
                               Select query language (default: jq; configurable via stury.toml)
  --from FORMAT / --to FORMAT  Force input or output format (run 'stury help formats')
  --table                      Render aligned terminal table (--to table)
  -o/--output FILE             Write output to FILE (atomic on overwrite)
  -i/--in-place, --check, --diff
                               Rewrite in place, check cleanliness, or preview diff
  -c/--compact-output, -r/--raw-output, -S/--sort-keys, -C/-M/--color
  -n/--null-input, -R/--raw-input, -s/--slurp, -e/--exit-status, -f/--from-file FILE
  -F/--follow                  Tail growing NDJSON/JSON-seq/line files (--from-start)
  --repl / --mcp               Start interactive REPL or Model Context Protocol server
  --key COLS, --budget-bytes N Keyed diff/merge/db import & incremental db compact budget
  --threads N, --max-depth N, --max-steps N, --max-nodes N, --max-memory N
  -h/--help, -V/--version

Run 'stury help <subcommand|formats|languages|config|exit-codes|all>' (or a language name like 'sq'/'sql') for detailed help.
";

const HELP_ALL_TEXT: &str = "\
stury - multi-format structured data query, validation, and lossless edit CLI

USAGE:
  stury [OPTIONS] [FILTER] [FILE...]
  stury validate|check [OPTIONS] [FILE...]
  stury check --schema SCHEMA [OPTIONS] [FILE...]
  stury check --sq [OPTIONS] FILTER [FILE...]
  stury schema <infer|impact|migrate|codegen> [OPTIONS] ...
  stury fmt [OPTIONS] [FILE...]
  stury edit [OPTIONS] [FILTER] [FILE...]
  stury patch [OPTIONS] PATCH [FILE...]
  stury rewrite --html [RULE...] [FILE...]
  stury diff [OPTIONS] OLD NEW
  stury merge [OPTIONS] BASE OURS THEIRS
  stury inspect [OPTIONS] [FILE...]
  stury config [show|validate|schema] [OPTIONS]
  stury db <init|import|export|search|get|delete|drop|compact|verify|status|index> [OPTIONS] ...
  stury repl [OPTIONS] [FILE]
  stury serve <--stdio|--socket PATH> [OPTIONS]
  stury mcp [OPTIONS]
  stury completions <bash|zsh|fish|powershell|elvish>
  stury help [SUBCOMMAND|jq|sq|sql|jsonpath|xpath|css|peg|formats|languages|config|exit-codes|all]

QUERY LANGUAGES (mutually exclusive; default: jq; configurable via stury.toml):
  --jq                         jq 1.8.2 compatible filter language (default)
  --sq                         Stury Query language (pipelines, update {}, check {})
  --sq-shadowing-keywords MODE warn, disabled, enforce, strict-enforce
  --sql / --jsonpath / --xpath / --css / --peg
  --xpath-ns PREFIX=URI        Bind XML namespace prefix (repeatable)
  CSS display suffixes:        text{}, attr{name}, html{}, json{}, table{}

INPUT, OUTPUT & SUBCOMMAND OPTIONS:
  --from FORMAT                json, jsonc, json5, ndjson, json-seq, csv, tsv, yaml, toml,
                               toml:1.0, hcl, xml, html, ini, dotenv, properties, lua, cbor,
                               msgpack, parquet, arrow, sty, xlsx, ods
  --to FORMAT                  Any writable format above, arrow:stream, raw, table, or markdown
  --canonical-jcs              Validate or emit RFC 8785 Canonical JSON (also --to json:jcs)
  --encoding ENC               Input text encoding (auto, utf-8, utf-16le/be, utf-32le/be, latin1, windows-1252)
  --encoding-lossy             Replace invalid input bytes with U+FFFD during transcoding
  --decompress                 Decompress gzip, zstd, lz4, bzip2, or xz input streams
  --compress CODEC             Compress output stream (none, gzip, zstd, lz4)
  --compress-level N           Output compression level (requires --compress)
  --html                       Enable streaming HTML5 rewriter ('rewrite')
  --remove / --remove-keep SEL Remove matching element (or strip tags only)
  --set-attr SEL K=V           Set attribute on matching elements
  --remove-attr SEL K          Remove attribute from matching elements
  --set-text SEL TEXT          Replace element inner content with escaped text
  --replace / --before / --after / --prepend / --append SEL CONTENT
                               Insert/replace HTML (or literal text via 'text:' prefix)
  --rename SEL TAG             Rename matching elements
  --schema-draft VER           JSON Schema draft (4, 6, 7, 2019-09, 2020-12)
  --dtd                        Validate XML against external/internal DTD
  --xml-arrays TAG[,TAG...]    Force XML element tags to project as arrays
  --xml-mixed MODE             XML mixed content mode: preserve, text, structured
  --with-attrs                 Materialize XML attributes as @name keys
  --yaml-schema / --out-yaml-schema MODE
                               YAML schema dialect: core, json, failsafe, 1.1
  --all-sheets, --header-row N, --values-only, --fill-merged
  --skip-hidden-sheets, --skip-hidden-rows, --skip-hidden-cols
  --out-sheet NAME, --xlsx-auto-width, --xlsx-autofilter, --xlsx-freeze-header, --xlsx-shared-strings
  --ignore-path PTR            Ignore path during diff (repeatable)
  --diff3, --base-label/--ours-label/--theirs-label L, --marker-size N, --ours/--theirs, --git
  --conn-timeout S, --idle-timeout S, --request-timeout S, --max-conns N
  --table                      Render aligned terminal table (shorthand for --to table)
  --max-width N                Cap line width for --to table / --to markdown (N >= 1)
  --dups POLICY                Duplicate key handling: default, last, first, all, refuse
  --each / --no-filename       Evaluate per file (with FILE: prefix) / omit filename prefixes
  --redact /PTR                Redact RFC 6901 JSON Pointer fields as \"[REDACTED]\" (repeatable)
  --root NAME                  Wrap XML output in root element <NAME>
  -o/--output FILE             Write output to FILE instead of stdout (atomic on overwrite)
  --force                      Allow writing binary formats to an interactive terminal
  --facts-policy MODE          preserve, drop, strict, warn
  --binary-format MODE         base64 (default), hex
  --show-tags                  Emit CBOR/YAML/MsgPack tags as JSON wrapper objects
  --sheet NAME_OR_INDEX        Select worksheet for XLSX/ODS inputs
  --eval-formulas              Re-evaluate spreadsheet formulas instead of cached values
  --expand-env                 Expand $VAR / ${VAR} references in Dotenv inputs
  --header / --no-header       Force CSV/TSV header row on or off
  --delimiter CHAR             CSV/TSV field delimiter (e.g. ',', ';', '\\t', tab)
  --out-delimiter CHAR         CSV/TSV output field delimiter override
  --out-no-header              Omit header row on CSV/TSV/sheet/table output
  --crlf                       Emit CRLF (\\r\\n) line endings on CSV/TSV output
  --quote CHAR                 CSV/TSV quote byte (default: '\"')
  --all-strings                Disable CSV/TSV type inference (read all columns as strings)
  --comment CHAR               CSV/TSV line comment prefix (e.g. '#')
  --ragged                     Allow ragged CSV/TSV rows (pad/truncate instead of error)
  --with NAME=[FORMAT:]PATH    Register auxiliary table/variable (repeatable)
  --with-filename              Include _filename provenance column on SQL/relational queries
  --null-missing-columns       Treat missing SQL/union columns as NULL
  --emit-patch                 Emit RFC 6902 JSON Patch (diff)
  --emit-merge-patch           Emit RFC 7396 JSON Merge Patch (diff)
  --merge-patch FILE           Apply RFC 7396 JSON Merge Patch losslessly (edit)
  --stat / --no-moves          Show summary counts / disable move detection (diff)
  --key COLS                   Primary key column(s) for diff/merge/db import
  --budget-bytes N             Incremental maintenance byte budget (db compact)
  --cols COLS                  Indexed column(s) (db index create)
  --unique / --secondary / --search
                               Index kind (db index create; default: --unique)
  --weights W[,W...]           Per-column BM25F weights (db index create --search)
  --strategy MODE              ours, theirs, strict, conflict-markers (merge)
  --diff                       Preview unified diff without writing changes (fmt/edit/patch)
  --create / --upsert          Create missing keys/paths during edit
  --verify                     Run post-commit CST verifier (edit/patch)
  --edit-anchors               Allow unsharing YAML anchors/aliases during edit/patch
  --seq                        Read and write RFC 7464 JSON text sequences
  --stream / --stream-errors   Emit jq [path, leaf] stream events (--jq only)
  --repl                       Interactive cancellable REPL (same as 'stury repl')
  -F/--follow                  Incrementally tail NDJSON/JSON-seq/line files
  --follow-poll-ms N           Poll interval in ms for --follow (default: 25)
  --from-start                 Read followed files from byte 0
  --follow-max-events N        Stop --follow cleanly after N records
  --stdio / --socket PATH      Transport for 'stury serve' (stdio or Unix domain socket)
  --db DIR                     Keep a warm .dbsty/ database open in 'stury serve'
  --max-cache N                Compiled query/schema LRU cap in serve/mcp (default: 128)
  --max-request-bytes N        Max request payload bytes in serve/mcp (default: 4194304)
  --mcp                        Run Model Context Protocol stdio server (same as 'stury mcp')
  -n/--null-input, -R/--raw-input, -s/--slurp, -e/--exit-status
  -c/--compact-output, -r/--raw-output, -j/--join-output, --raw-output0
  -S/--sort-keys, -a/--ascii-output, -C/--color-output, -M/--monochrome-output
  --color auto|always|never, --tab, --unbuffered
  --indent N                   Indent width -1..7 (-1 = tab)
  -f/--from-file FILE, -L/--library-path DIR, --arg, --argjson, --rawfile, --slurpfile
  --args, --jsonargs, --explain, --explain-analyze, -i/--in-place, --check
  --threads N, --max-depth N, --max-steps N, --max-nodes N
  --max-memory N               Memory budget in bytes (plain integer, no suffix)
  -g/--glob PAT, --include PAT, --exclude PAT
                               Filter directory walk with gitignore-style globs
  --no-ignore, --hidden, -r/--recursive, --files-from FILE
                               Directory walk & ignore controls
  --config FILE, --no-config, --explain-config
                               Project stury.toml discovery & policy tracing
  --report/--ci-format FORMAT  CI report: lines, json, sarif, github, gitlab, junit
  --baseline FILE, --update-baseline/--write-baseline FILE, --baseline-root DIR, --no-baseline
                               Baseline drift tracking
  --max-errors N               Cap emitted findings per file
  --quarantine FILE, --skip-bad, --max-bad-rows N, --max-bad-ratio R
                               Quarantine bad rows as NDJSON & circuit-breaker thresholds
  --xinclude, --xinclude-base DIR
                               Safe sandboxed XML XInclude 1.0 expansion
  -h/--help, -V/--version

EXIT CODES:
  0  Success (or documents equal / clean under --check)
  1  Falsy result under -e, differences found (diff/merge conflict), or dirty (--check/--diff)
  2  CLI usage, invalid option, or I/O open error
  3  Query / edit / grammar compile error
  4  No output produced under -e
  5  Runtime, parse, validation, or resource-limit error
  130 Interrupted by SIGINT / Ctrl-C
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
    "config",
    "db",
    "schema",
    "repl",
    "follow",
    "serve",
    "mcp",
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
    Config,
    Db,
    Schema,
    Repl,
    Follow,
    Serve,
    Mcp,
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
    ExitCodes,
    All,
}

pub(super) fn parse_help_topic(s: &str) -> Option<HelpTopic> {
    match s {
        "validate" | "check" => Some(HelpTopic::Validate),
        "edit" => Some(HelpTopic::Edit),
        "patch" => Some(HelpTopic::Patch),
        "rewrite" => Some(HelpTopic::Rewrite),
        "fmt" => Some(HelpTopic::Fmt),
        "diff" => Some(HelpTopic::Diff),
        "merge" => Some(HelpTopic::Merge),
        "inspect" => Some(HelpTopic::Inspect),
        "config" => Some(HelpTopic::Config),
        "db" => Some(HelpTopic::Db),
        "schema" => Some(HelpTopic::Schema),
        "repl" => Some(HelpTopic::Repl),
        "follow" => Some(HelpTopic::Follow),
        "serve" => Some(HelpTopic::Serve),
        "mcp" => Some(HelpTopic::Mcp),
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
        "exit-codes" | "exit_codes" | "exits" => Some(HelpTopic::ExitCodes),
        "all" => Some(HelpTopic::All),
        _ => None,
    }
}

pub(crate) fn subcommand_help(topic: Option<HelpTopic>) -> &'static str {
    match topic {
        None => HELP_TEXT,
        Some(HelpTopic::Validate) => "\
stury validate|check - validate syntax, schemas, or declarative sq checks

USAGE:
  stury validate [OPTIONS] [FILE...]
  stury check [OPTIONS] [FILE...]
  stury check --schema SCHEMA [OPTIONS] [FILE...]
  stury check --sq [OPTIONS] FILTER [FILE...]

OPTIONS:
  --schema PATH       Validate input(s) against JSON Schema, SQL DDL, XSD 1.0, or XML DTD
  --schema-draft VER  JSON Schema draft override: 4, 6, 7, 2019-09, 2020-12
  --dtd               Validate XML against internal <!DOCTYPE [...]> or --schema DTD
  --canonical-jcs     Validate RFC 8785 Canonical JSON byte form
  --allow-files / --no-file-refs
                      Enable or forbid external local $ref file resolution in schemas
  --format-assert / --no-format
                      Force JSON Schema format assertions on or off
  --dups POLICY       Duplicate key handling: default, last, first, all, refuse
  --redact /PTR       Redact offending values at/beneath /PTR in reports/quarantine
  --no-filename       Omit filename prefixes in text diagnostics
  --format text|json  Output format for schema validation diagnostics (default: text)
  --from FORMAT       Force input format (including toml:1.0, csv, ndjson, json-seq, ...)
  --to json           Emit structured JSON findings (with check --sq / --schema)
  -o/--output/--out   Write schema check report to FILE instead of stdout (with --schema)
  --sheet NAME|IDX    Select worksheet (XLSX/ODS)
  --eval-formulas     Re-evaluate spreadsheet formulas
  --header/--no-header, --delimiter, --quote, --all-strings, --comment, --ragged
  --max-depth N, --max-nodes N, --max-memory BYTES, --threads N
  --max-steps N       Step budget for 'check --sq' / 'check --schema'
  -f/--from-file FILE Load sq check script from FILE
  -C/--color-output, -M/--monochrome-output, --color auto|always|never

EXIT CODES:
  0  Valid
  1  Validation or input syntax failure ('check --schema' / 'check --sq')
  2  CLI usage, invalid option, schema parse, or I/O open error
  5  Runtime, parse ('validate'), or resource-limit error
",
        Some(HelpTopic::Edit) => "\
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

SQ UPDATE SYNTAX (--sq, -f file.sq, or auto-detected when not starting with '.', '[', del/add/rename):
  Root document is 'input' (always write 'input.a.b', not '.a.b'). Separate statements with ';' or newlines:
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
  --dups POLICY        Duplicate key handling: default, last, first, all, refuse
  --redact /PTR        Omit raw source snippets from diagnostics (repeatable)
  -i/--in-place        Atomically update file(s) in place (refuses compressed files)
  -o/--output FILE     Write edited output to FILE (atomic on overwrite)
  --check              Exit 1 if any file would change (lists dirty files on stderr)
  --diff               Print unified diff preview without writing (exits 1 if changed)
  --create / --upsert  Create missing parent/leaf keys when setting paths
  --verify             Run post-commit CST verification
  --edit-anchors       Allow unsharing YAML anchors/aliases (required to edit through *alias)
  --facts-policy MODE  preserve, drop, strict, warn
",
        Some(HelpTopic::Patch) => "\
stury patch - apply RFC 6902 JSON Patch losslessly via CST

USAGE:
  stury patch [OPTIONS] PATCH [FILE...]
  stury patch -f PATCH_FILE [OPTIONS] [FILE...]

  PATCH may be an inline JSON Patch array '[{\"op\":...}]' or a path to a JSON Patch file.

OPTIONS:
  --from FORMAT        Force input format
  -f/--from-file FILE  Load the JSON Patch from FILE
  -i/--in-place        Atomically update file(s) in place (refuses compressed files)
  -o/--output FILE     Write patched output to FILE
  --check              Exit 1 if any file would change
  --diff               Print unified diff preview without writing
  --verify             Run post-commit CST verification
  --edit-anchors       Allow unsharing YAML anchors/aliases
  --facts-policy MODE  preserve, drop, strict, warn
",
        Some(HelpTopic::Rewrite) => "\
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
  -i/--in-place             Atomically rewrite file(s) in place
  -o/--output FILE          Write output to FILE
  --encoding ENC, --encoding-lossy, --decompress, --compress CODEC, --compress-level N
",
        Some(HelpTopic::Fmt) => "\
stury fmt - format or convert between structured formats

USAGE:
  stury fmt [OPTIONS] [FILE...]

OPTIONS:
  --from FORMAT        Force input format (e.g. jsonc, toml:1.0, csv, parquet, ...)
  --to FORMAT          Output format (including arrow:stream, parquet, sty, yaml, toml, table, markdown, ...)
  --root NAME          Wrap XML output in root element <NAME>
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
  -c/--compact-output, --indent -1..7, --tab, -S/--sort-keys, -a/--ascii-output
  --facts-policy MODE  preserve, drop, strict, warn
  --binary-format MODE base64, hex
  --show-tags          Surface CBOR/YAML/MsgPack tags in JSON output
  --sheet, --eval-formulas, --expand-env, --delimiter, --header/--no-header, --quote
  --all-strings, --comment CHAR, --ragged
  --threads N, --max-depth N, --max-nodes N, --max-memory BYTES
",
        Some(HelpTopic::Diff) => "\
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
  -C/--color-output, -M/--monochrome-output, --color auto|always|never
  -o/--output FILE     Write diff output to FILE
",
        Some(HelpTopic::Merge) => "\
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
  --key COL            Primary key field for keyed array merging
  -i/--in-place        Atomically write merged output back to OURS (refuses compressed files)
  -o/--output FILE     Write merged output to FILE (atomic on overwrite)
",
        Some(HelpTopic::Inspect) => "\
stury inspect - zero-scan O(1) metadata & schema inspection

USAGE:
  stury inspect [OPTIONS] [FILE...]

  Reads footers/headers only for Parquet, Arrow IPC, STY, .dbsty/ dirs, XLSX/ODS, CSV/TSV,
  and sniffed files.

OPTIONS:
  --from FORMAT        Force input format
  --to FORMAT          Output format: json (default), yaml, toml, csv, table
  --table              Shorthand for --to table
  --header/--no-header, --delimiter, --quote, --all-strings, --comment (CSV/TSV)
  --max-memory BYTES   Memory budget for footer/header reads
  -c/--compact-output, -C/--color-output, -M/--monochrome-output
",
        Some(HelpTopic::Config) => "\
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
",
        Some(HelpTopic::Db) => "\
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
  stury db index create <DB_DIR> <TABLE> <NAME> --cols COL[,COL...] [--unique | --secondary | --search] [--weights W[,W...]]
  stury db index list <DB_DIR> [TABLE]
  stury db index drop <DB_DIR> <NAME>

OPTIONS:
  --key COLS           Primary key column(s) for new tables on import (default: first column)
  --cols COLS          Indexed column(s) for 'db index create' (comma-separated)
  --unique             Create a unique secondary index (default for 'db index create')
  --secondary          Create a non-unique secondary index
  --search             Create a full-text / trigram search index
  --weights W[,W...]   Per-column BM25F weights for 'db index create --search'
  --from FORMAT        Force input format on import (csv, parquet, arrow, ndjson, json, xlsx, sty, ...)
  --header/--no-header, --delimiter, --quote, --all-strings, --comment, --ragged
                       CSV/TSV read options on import
  --sheet NAME|IDX, --eval-formulas
                       XLSX/ODS read options on import
  --threads N          Worker threads for import/export
  -e/--exit-status     Exit 4 if export emitted no rows
  --to FORMAT          Output format on export/status/verify/search/get (json, ndjson, csv, parquet, arrow, sty, xlsx, yaml, toml, table)
  -o/--output FILE     Write output to FILE instead of stdout
  --budget-bytes N     Incremental maintenance byte budget for 'db compact' (default: full compaction)
  --limit N            Maximum ranked hits for 'db search' (default: 20)
  --require-all        Require every query term to match in 'db search'
  --table              Shorthand for --to table
",
        Some(HelpTopic::Schema) => "\
stury schema - schema inference, impact analysis, migration planning, and codegen

USAGE:
  stury schema infer [INPUT...] [--dialect json-schema|sql-ddl] [--two-pass] [--table NAME] [--name NAME] [--out PATH]
  stury schema impact <OLD> <NEW> [--mode backward|forward|full] [--format text|json] [--out PATH]
  stury schema migrate <OLD> <NEW> [--table NAME] [--format text|json] [--out PATH]
  stury schema codegen <SCHEMA> --target rust|ts|typescript|python|sql|json-schema [--name NAME] [--table NAME] [--serde|--no-serde] [--python-style dataclass|typeddict] [--out PATH]

OPTIONS:
  --dialect NAME      Output schema dialect for 'infer': json-schema (default), sql-ddl
  --two-pass          Re-validate inputs and widen constraints in 'infer'
  --mode MODE         Compatibility direction for 'impact': backward (default), forward, full
  --format text|json  Output format for 'impact' and 'migrate' (default: text; overrides --to json)
  --target TARGET     Codegen target: rust, ts|typescript, python, sql, json-schema
  --name NAME         Root type/schema name ('infer', 'codegen')
  --table NAME        SQL table name ('infer', 'migrate', 'codegen')
  --serde/--no-serde  Enable/disable Rust serde derives in 'codegen' (default: off)
  --python-style MODE dataclass (default) or typeddict ('codegen --target python')
  -o/--output/--out   Write output to PATH instead of stdout
  --max-depth N, --max-nodes N, --max-steps N, --max-memory BYTES, --threads N

EXIT CODES:
  0  Success / compatible ('migrate' always exits 0 on valid schemas)
  1  Breaking or review-required evolution ('impact')
  2  CLI usage, invalid option, schema parse, or I/O open error
  5  Runtime, input parse, or resource-limit error
",
        Some(HelpTopic::Repl) => HELP_REPL,
        Some(HelpTopic::Follow) => HELP_FOLLOW,
        Some(HelpTopic::Serve) => HELP_SERVE,
        Some(HelpTopic::Mcp) => HELP_MCP,
        Some(HelpTopic::Completions) => HELP_COMPLETIONS,
        Some(HelpTopic::Formats) => HELP_FORMATS,
        Some(HelpTopic::Languages) => HELP_LANGUAGES,
        Some(HelpTopic::Jq) => "\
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
",
        Some(HelpTopic::Sq) => "\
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
",
        Some(HelpTopic::Sql) => "\
stury help sql - stateless vectorized SQL over any format

USAGE:
  stury --sql [OPTIONS] 'SELECT ... FROM _' [FILE...]

KEY RULES:
  - Primary input file (or stdin) is bound as table '_' (or 'input').
  - Register extra files as named tables with repeatable --with NAME=[FORMAT:]PATH.
  - Expand nested JSON/YAML arrays using FROM/JOIN table-function UNNEST:
    'SELECT u.x FROM _ CROSS JOIN UNNEST(_.items) AS u(x)' (not 'SELECT UNNEST(...)'),
    or use '--sq' ('for x in input.items { ... }').
  - Output renders as JSON objects (use --table / --to markdown for tables, -c or -o out.ndjson for NDJSON,
    or pipe '-c' into 'stury -s --from ndjson \".\"' for a single JSON array).

EXAMPLES:
  stury --sql 'SELECT team, COUNT(*) AS n, SUM(cost) AS total FROM _ GROUP BY team ORDER BY total DESC' --table usage.parquet
  stury --sql --with teams=teams.csv 'SELECT u.service, t.owner FROM _ u JOIN teams t ON u.team = t.team' usage.parquet
  stury --sql 'SUMMARIZE _' --table cities.csv
  stury --sql 'SELECT id, ~jq(payload){.user.name} AS user FROM _' events.ndjson
  stury --skip-bad --quarantine bad.ndjson --sql 'SELECT service, COUNT(*) AS n FROM _ WHERE status >= 500 GROUP BY service' events.ndjson
",
        Some(HelpTopic::JsonPath) => "\
stury help jsonpath - RFC 9535 JSONPath queries

USAGE:
  stury --jsonpath [OPTIONS] '$.path' [FILE...]

NOTES:
  - Supports inline ~lang{...} embeds in filters and trailing chains (e.g. '$.html ~css{a text{}}').

EXAMPLES:
  stury --jsonpath '$.items[?@.score > 90].name' data.json
  stury --jsonpath '$..replicas' services.yaml
",
        Some(HelpTopic::XPath) => "\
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
",
        Some(HelpTopic::Css) => "\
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
",
        Some(HelpTopic::Peg) => "\
stury help peg - cut-bounded PEG grammar extraction

USAGE:
  stury -R --peg 'RULE' [FILE...]

NOTES:
  - Supports field-level embeds inside { ... } and trailing ~lang{...} post-match embeds
    (e.g. trailing ~sql{...} aggregates across all matched -R lines).

EXAMPLE:
  stury -R --peg 'line <- { ip: [0-9.]+, \" \", method: [A-Z]+, \" \", status: [0-9]+ :int }' access.log
",
        Some(HelpTopic::ExitCodes) => HELP_EXIT_CODES,
        Some(HelpTopic::All) => HELP_ALL_TEXT,
    }
}
